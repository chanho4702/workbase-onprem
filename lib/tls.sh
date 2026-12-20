#!/usr/bin/env bash
# lib/tls.sh — TLS_MODE 스위치 하나: provided · selfsigned · external · off.
# 자재 위치: /etc/workbase/tls/{fullchain.pem,privkey.pem} (+ selfsigned면 ca.crt·ca.key). web 컨테이너에 읽기 전용으로 붙는다.

# 운영자가 준 인증서·키를 설치한다(키·인증서 짝, 만료 확인).
wb_tls_install_provided() {
  local cert="$1" key="$2"
  [[ -f "$cert" && -f "$key" ]] || wb_die "인증서/키 파일이 없습니다: ${cert} / ${key}"
  local a b
  a="$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | openssl sha256)" || wb_die "인증서를 읽지 못했습니다: ${cert}"
  b="$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256)" || wb_die "개인키를 읽지 못했습니다(암호 걸린 키는 지원하지 않습니다): ${key}"
  [[ "$a" == "$b" ]] || wb_die "인증서와 개인키가 짝이 아닙니다."
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null || wb_die "인증서가 이미 만료됐습니다: ${cert}"
  mkdir -p "$WB_TLS_DIR"; chmod 700 "$WB_TLS_DIR"
  install -m 644 "$cert" "${WB_TLS_DIR}/fullchain.pem"
  install -m 600 "$key" "${WB_TLS_DIR}/privkey.pem"
  wb_ok "인증서를 설치했습니다(${WB_TLS_DIR})"
}

# 내부 CA(10년) + 서버 인증서(825일, SAN=도메인). 이미 있으면 다시 만들지 않는다(CA는 서버 인증서를 다시 만들 때도 유지).
wb_tls_selfsigned() {
  local domain="$1" san log
  mkdir -p "$WB_TLS_DIR"; chmod 700 "$WB_TLS_DIR"
  if [[ -s "${WB_TLS_DIR}/fullchain.pem" && -s "${WB_TLS_DIR}/privkey.pem" ]]; then
    wb_dim "기존 인증서를 유지합니다(${WB_TLS_DIR})"; return 0
  fi
  if [[ "$domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then san="IP:${domain}"; else san="DNS:${domain}"; fi
  log="$(mktemp)"
  # `if !` 안에서는 set -e가 꺼지므로(서브셸 안에서 다시 켜도) 단계마다 명시적으로 실패를 돌려준다.
  if ! (
    umask 077
    cd "$WB_TLS_DIR" || exit 1
    if [[ ! -s ca.key || ! -s ca.crt ]]; then
      openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 -keyout ca.key -out ca.crt \
        -subj "/CN=WorkBase Internal CA (${domain})" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" || exit 1
    fi
    openssl req -newkey rsa:2048 -sha256 -nodes -keyout privkey.pem -out server.csr -subj "/CN=${domain}" || exit 1
    printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "$san" >server.ext || exit 1
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -sha256 -extfile server.ext -out server.crt || exit 1
    openssl verify -CAfile ca.crt server.crt || exit 1
    cat server.crt ca.crt >fullchain.pem || exit 1
    rm -f server.csr server.ext ca.srl
    chmod 600 privkey.pem ca.key && chmod 644 fullchain.pem ca.crt server.crt
  ) >"$log" 2>&1; then
    wb_err "자체 서명 인증서 생성 실패:"; sed 's/^/    /' "$log" >&2; rm -f "$log"
    rm -f "${WB_TLS_DIR}/fullchain.pem" "${WB_TLS_DIR}/server.crt"
    return 1
  fi
  rm -f "$log"
  wb_ok "내부 CA와 서버 인증서를 만들었습니다 — 브라우저·PC에 ${WB_TLS_DIR}/ca.crt 를 신뢰 루트로 배포하세요."
}

# up 전에 매번 — 모드에 맞는 자재가 있는가.
wb_tls_check() {
  local mode
  mode="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  case "$mode" in
    provided|selfsigned)
      [[ -s "${WB_TLS_DIR}/fullchain.pem" && -s "${WB_TLS_DIR}/privkey.pem" ]] || {
        wb_err "TLS_MODE=${mode}인데 인증서가 없습니다: ${WB_TLS_DIR}/fullchain.pem, privkey.pem"; return 1; }
      if ! openssl x509 -in "${WB_TLS_DIR}/fullchain.pem" -noout -checkend 0 >/dev/null 2>&1; then
        wb_err "인증서를 읽을 수 없거나 만료됐습니다: ${WB_TLS_DIR}/fullchain.pem"; return 1
      fi
      if ! openssl x509 -in "${WB_TLS_DIR}/fullchain.pem" -noout -checkend $((30*86400)) >/dev/null 2>&1; then
        wb_warn "인증서가 30일 안에 만료됩니다: ${WB_TLS_DIR}/fullchain.pem"
      fi ;;
    external|off) mkdir -p "$WB_TLS_DIR" ;;
    *) wb_err "TLS_MODE가 틀렸습니다: ${mode}"; return 1 ;;
  esac
}

wb_tls_expiry() {
  [[ -f "${WB_TLS_DIR}/fullchain.pem" ]] || return 0
  openssl x509 -in "${WB_TLS_DIR}/fullchain.pem" -noout -enddate | cut -d= -f2
}
