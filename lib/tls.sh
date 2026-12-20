#!/usr/bin/env bash
# lib/tls.sh — TLS_MODE 스위치 하나: provided · selfsigned · external · off.
# 자재 위치:
#   /etc/workbase/tls/{fullchain.pem,privkey.pem}  — web 컨테이너에 읽기 전용으로 붙는 것은 이 디렉터리뿐(+ 공개 ca.crt)
#   /etc/workbase/ca/{ca.key,ca.crt}               — selfsigned 내부 CA. 호스트 전용(700), 컨테이너에 붙지 않는다(P1-07)
WB_CA_DIR="${WB_CONFIG_DIR}/ca"

# 공개키 지문(인증서·개인키 짝 검사용).
_wb_pub_fp_cert() { openssl x509 -in "$1" -noout -pubkey 2>/dev/null | openssl sha256 2>/dev/null; }
_wb_pub_fp_key()  { openssl pkey -in "$1" -pubout 2>/dev/null | openssl sha256 2>/dev/null; }

# 인증서가 도메인(또는 IP)에 맞는가 — SAN 대조(openssl -checkhost/-checkip).
wb_tls_cert_matches() {
  local cert="$1" domain="$2" out
  if [[ "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    out="$(openssl x509 -in "$cert" -noout -checkip "$domain" 2>/dev/null)" || return 1
  else
    out="$(openssl x509 -in "$cert" -noout -checkhost "$domain" 2>/dev/null)" || return 1
  fi
  [[ "$out" == *"does match"* && "$out" != *"NOT match"* ]]
}

# 인증서 자재 검증(설치·매 기동 공통): 읽기·짝·만료·도메인.
_wb_tls_validate() {
  local cert="$1" key="$2" domain="$3" a b
  a="$(_wb_pub_fp_cert "$cert")"; [[ -n "$a" ]] || { wb_err "인증서를 읽지 못했습니다: ${cert}"; return 1; }
  b="$(_wb_pub_fp_key "$key")"; [[ -n "$b" ]] || { wb_err "개인키를 읽지 못했습니다(암호 걸린 키는 지원하지 않습니다): ${key}"; return 1; }
  [[ "$a" == "$b" ]] || { wb_err "인증서와 개인키가 짝이 아닙니다: ${cert} / ${key}"; return 1; }
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || { wb_err "인증서가 만료됐습니다: ${cert}"; return 1; }
  wb_tls_cert_matches "$cert" "$domain" || { wb_err "인증서 SAN에 접속 주소(${domain})가 없습니다: ${cert}"; return 1; }
}

# 운영자가 준 인증서·키를 설치한다(짝·만료·도메인 확인 후).
wb_tls_install_provided() {
  local cert="$1" key="$2" domain
  domain="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_DOMAIN)"
  [[ -f "$cert" && -f "$key" ]] || { wb_err "인증서/키 파일이 없습니다: ${cert} / ${key}"; return 1; }
  _wb_tls_validate "$cert" "$key" "$domain" || return 1
  mkdir -p "$WB_TLS_DIR" && chmod 700 "$WB_TLS_DIR" || return 1
  install -m 644 "$cert" "${WB_TLS_DIR}/fullchain.pem" || return 1
  install -m 600 "$key" "${WB_TLS_DIR}/privkey.pem" || return 1
  wb_ok "인증서를 설치했습니다(${WB_TLS_DIR})"
}

# 예전(0.1.0 첫 커밋) selfsigned 배치를 정리한다 — 그때는 tls/ 안에 ca.key·server.crt를 두었고,
# 실패한 실행은 server.csr·server.ext·ca.srl을 남길 수 있었다.
#   ca.key     → ca/로 이동(ca/에 같은 키면 사본 삭제, 다른 키면 멈춤)
#   server.crt → fullchain.pem의 첫(리프) 인증서와 같으면 삭제(fullchain에 이미 들어 있음), 다르면 멈춤
#   server.csr·server.ext·ca.srl → 비밀 아님·재사용 안 함, 삭제
_wb_tls_migrate_ca() {
  local d="$WB_TLS_DIR" leaf_a leaf_b
  if [[ -f "${d}/ca.key" ]]; then
    mkdir -p "$WB_CA_DIR" && chmod 700 "$WB_CA_DIR" || return 1
    if [[ -f "${WB_CA_DIR}/ca.key" ]]; then
      if cmp -s "${d}/ca.key" "${WB_CA_DIR}/ca.key"; then
        rm -f "${d}/ca.key" || return 1
        wb_warn "web에 붙는 디렉터리의 CA 개인키 사본을 지웠습니다(${WB_CA_DIR}에 같은 키)."
      else
        wb_err "${d}/ca.key가 ${WB_CA_DIR}/ca.key와 다릅니다 — 어느 CA를 쓸지 정해 하나를 옮기거나 지우세요(web 컨테이너에 개인키가 보입니다)."
        return 1
      fi
    else
      mv -f "${d}/ca.key" "${WB_CA_DIR}/ca.key" || return 1
      if [[ ! -f "${WB_CA_DIR}/ca.crt" && -f "${d}/ca.crt" ]]; then cp "${d}/ca.crt" "${WB_CA_DIR}/ca.crt" || return 1; fi
      wb_warn "내부 CA 개인키를 web에 붙는 디렉터리 밖(${WB_CA_DIR})으로 옮겼습니다."
    fi
  fi
  if [[ -f "${d}/server.crt" ]]; then
    leaf_a="$(openssl x509 -in "${d}/server.crt" -noout -fingerprint -sha256 2>/dev/null)" || leaf_a=""
    leaf_b="$(openssl x509 -in "${d}/fullchain.pem" -noout -fingerprint -sha256 2>/dev/null)" || leaf_b=""
    if [[ -n "$leaf_a" && "$leaf_a" == "$leaf_b" ]]; then
      rm -f "${d}/server.crt" || return 1
      wb_dim "옛 배치의 server.crt를 정리했습니다(fullchain.pem의 리프 인증서와 같음)."
    else
      wb_err "${d}/server.crt가 fullchain.pem의 서버 인증서와 다릅니다 — 어느 인증서를 쓸지 정해 옮기거나 지우세요."
      return 1
    fi
  fi
  rm -f "${d}/server.csr" "${d}/server.ext" "${d}/ca.srl" || return 1
  return 0
}

# 내부 CA(10년, 호스트 전용) + 서버 인증서(825일, SAN=도메인). 이미 있으면 다시 만들지 않는다(CA는 서버 인증서를 다시 만들 때도 유지).
wb_tls_selfsigned() {
  local domain="$1" san log
  mkdir -p "$WB_TLS_DIR" "$WB_CA_DIR" && chmod 700 "$WB_TLS_DIR" "$WB_CA_DIR" || return 1
  _wb_tls_migrate_ca || return 1
  if [[ -s "${WB_TLS_DIR}/fullchain.pem" && -s "${WB_TLS_DIR}/privkey.pem" ]]; then
    wb_dim "기존 인증서를 유지합니다(${WB_TLS_DIR})"; return 0
  fi
  if [[ "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then san="IP:${domain}"; else san="DNS:${domain}"; fi
  log="$(mktemp)"
  # `if !` 안에서는 set -e가 꺼지므로(서브셸 안에서 다시 켜도) 단계마다 명시적으로 실패를 돌려준다.
  if ! (
    umask 077
    ca="$WB_CA_DIR"; out="$WB_TLS_DIR"
    if [[ ! -s "$ca/ca.key" || ! -s "$ca/ca.crt" ]]; then
      openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 -keyout "$ca/ca.key" -out "$ca/ca.crt" \
        -subj "/CN=WorkBase Internal CA (${domain})" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" || exit 1
    fi
    work="$(mktemp -d)" || exit 1
    trap 'rm -rf "$work"' EXIT
    openssl req -newkey rsa:2048 -sha256 -nodes -keyout "$work/privkey.pem" -out "$work/server.csr" -subj "/CN=${domain}" || exit 1
    printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "$san" >"$work/server.ext" || exit 1
    openssl x509 -req -in "$work/server.csr" -CA "$ca/ca.crt" -CAkey "$ca/ca.key" -CAcreateserial -CAserial "$work/ca.srl" \
      -days 825 -sha256 -extfile "$work/server.ext" -out "$work/server.crt" || exit 1
    openssl verify -CAfile "$ca/ca.crt" "$work/server.crt" || exit 1
    cat "$work/server.crt" "$ca/ca.crt" >"$out/fullchain.pem" || exit 1
    install -m 600 "$work/privkey.pem" "$out/privkey.pem" || exit 1
    install -m 644 "$ca/ca.crt" "$out/ca.crt" || exit 1     # 공개 인증서 — 사용자 PC 배포용
    chmod 644 "$out/fullchain.pem" && chmod 600 "$ca/ca.key"
  ) >"$log" 2>&1; then
    wb_err "자체 서명 인증서 생성 실패:"; sed 's/^/    /' "$log" >&2; rm -f "$log"
    rm -f "${WB_TLS_DIR}/fullchain.pem" "${WB_TLS_DIR}/privkey.pem"
    return 1
  fi
  rm -f "$log"
  wb_ok "내부 CA와 서버 인증서를 만들었습니다 — 브라우저·PC에 ${WB_TLS_DIR}/ca.crt 를 신뢰 루트로 배포하세요(CA 개인키: ${WB_CA_DIR}, 백업 필수)."
}

# up 전에 매번 — 모드에 맞는 자재가 있고, 짝·만료·도메인이 맞는가. web에 붙는 디렉터리에 개인키가 privkey.pem 하나뿐인가.
wb_tls_check() {
  local mode domain f
  mode="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  domain="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_DOMAIN)"
  mkdir -p "$WB_TLS_DIR" || return 1
  _wb_tls_migrate_ca || return 1
  for f in "$WB_TLS_DIR"/*; do
    [[ -e "$f" ]] || continue
    case "$(basename "$f")" in
      fullchain.pem|privkey.pem|ca.crt) ;;
      *) wb_err "web 컨테이너에 붙는 ${WB_TLS_DIR}에 예상 밖 파일이 있습니다: $(basename "$f") — 옮기거나 지우세요."; return 1 ;;
    esac
  done
  case "$mode" in
    provided|selfsigned)
      [[ -s "${WB_TLS_DIR}/fullchain.pem" && -s "${WB_TLS_DIR}/privkey.pem" ]] || {
        wb_err "TLS_MODE=${mode}인데 인증서가 없습니다: ${WB_TLS_DIR}/fullchain.pem, privkey.pem"; return 1; }
      _wb_tls_validate "${WB_TLS_DIR}/fullchain.pem" "${WB_TLS_DIR}/privkey.pem" "$domain" || return 1
      if ! openssl x509 -in "${WB_TLS_DIR}/fullchain.pem" -noout -checkend $((30*86400)) >/dev/null 2>&1; then
        wb_warn "인증서가 30일 안에 만료됩니다: ${WB_TLS_DIR}/fullchain.pem"
      fi ;;
    external|off) ;;
    *) wb_err "TLS_MODE가 틀렸습니다: ${mode}"; return 1 ;;
  esac
}

wb_tls_expiry() {
  [[ -f "${WB_TLS_DIR}/fullchain.pem" ]] || return 0
  openssl x509 -in "${WB_TLS_DIR}/fullchain.pem" -noout -enddate | cut -d= -f2
}
