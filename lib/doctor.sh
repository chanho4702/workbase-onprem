#!/usr/bin/env bash
# lib/doctor.sh — 런타임 진단·인수 스모크. 비밀값은 출력하지 않는다.
# `조건 && _dr_ok … || _dr_fail …` 꼴을 쓴다 — _dr_ok는 항상 0을 돌려주므로 if-then-else와 같다.
# shellcheck disable=SC2015

WB_DR_FAIL=0
WB_DR_WARN=0
_dr_fail() { wb_err "[doctor] $*"; WB_DR_FAIL=$((WB_DR_FAIL + 1)); }
_dr_warn() { wb_warn "[doctor] $*"; WB_DR_WARN=$((WB_DR_WARN + 1)); }
_dr_ok()   { wb_ok "[doctor] $*"; }

# 공개 URL로 호스트 자신에게 요청한다(DNS가 아직 없어도 되게 --resolve). 인증서 검증은 selfsigned면 내부 CA로, 그 밖은 생략
# (로컬 경로 점검이 목적 — 인증서 자체는 만료 점검이 따로 본다).
_dr_http() {
  local path="$1" domain port scheme tls opts=()
  domain="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_DOMAIN)"
  tls="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  case "$tls" in
    provided|selfsigned) scheme=https; port="$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT)" ;;
    *) scheme=http; port="$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT)" ;;
  esac
  if [[ "$tls" == selfsigned ]]; then opts+=(--cacert "${WB_TLS_DIR}/ca.crt"); elif [[ "$scheme" == https ]]; then opts+=(-k); fi
  # external 모드는 공개 URL이 https(LB)지만 web은 http만 받으므로 로컬 http로 부른다(web이 X-Forwarded-Proto를 https로 고정).
  curl -s -m 15 "${opts[@]}" --resolve "${domain}:${port}:127.0.0.1" "${scheme}://${domain}:${port}${path}" "${@:2}"
}

_dr_code() { _dr_http "$1" -o /dev/null -w '%{http_code}' || echo 000; }

wb_doctor() {
  local acceptance="${1:-0}" products public realm code body p path svc state health
  WB_DR_FAIL=0; WB_DR_WARN=0
  products="$(wb_env_get "$WB_DERIVED_FILE" PLATFORM_PRODUCTS)"
  public="$(wb_env_get "$WB_DERIVED_FILE" PLATFORM_PUBLIC_URL)"
  realm="$(wb_env_get "$WB_CONFIG_FILE" KC_REALM)"

  # 1) 렌더
  wb_compose_check && _dr_ok "compose 렌더" || _dr_fail "compose 렌더 실패"

  # 2) 컨테이너 상태
  local running=0
  while IFS=$'\t' read -r svc state health; do
    [[ -z "$svc" ]] && continue
    running=$((running + 1))
    case "$state:$health" in
      running:healthy|running:) ;;
      exited:*) [[ "$svc" == db-init || "$svc" == minio-init ]] || _dr_fail "${svc}: exited" ;;
      *) _dr_fail "${svc}: ${state} ${health}" ;;
    esac
  done < <(wb_compose ps -a --format '{{.Service}}{{"\t"}}{{.State}}{{"\t"}}{{.Health}}' 2>/dev/null)
  (( running > 0 )) && _dr_ok "컨테이너 ${running}개 상태 확인" || _dr_fail "실행 중인 컨테이너가 없습니다(workbase up)"
  wb_check_oneshots || WB_DR_FAIL=$((WB_DR_FAIL + 1))

  # 3) 모드와 실제 컨테이너 일치(다른 모드 잔존은 실패)
  local services; services=",$(wb_compose ps --format '{{.Service}}' 2>/dev/null | sort -u | paste -sd, -),"
  for p in wiki alm board agent; do
    case "$p" in wiki) svc=wiki-backend ;; alm) svc=alm-backend ;; board) svc=board-service ;; agent) svc=agent-service ;; esac
    if wb_has_product "$products" "$p"; then
      [[ "$services" == *",${svc},"* ]] || _dr_fail "설치 제품 ${p}의 ${svc}가 실행 중이 아닙니다"
    else
      [[ "$services" == *",${svc},"* ]] && _dr_fail "미설치 제품 ${p}의 ${svc}가 떠 있습니다(스위치와 불일치)"
    fi
  done
  local search; search="$(wb_env_get "$WB_CONFIG_FILE" SEARCH_MODE)"
  if [[ "$search" == lite && "$services" == *,search-service,* ]]; then _dr_fail "SEARCH_MODE=lite인데 search-service가 떠 있습니다"; fi
  if [[ "$search" != opensearch && "$services" == *,opensearch,* ]]; then _dr_fail "SEARCH_MODE=${search}인데 opensearch가 떠 있습니다"; fi

  # 4) 호스트 포트 게시 — 80/443(+메일 full)만
  local allowed
  allowed=",$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT),$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT),"
  [[ "$(wb_env_get "$WB_CONFIG_FILE" MAIL_MODE)" == full ]] && allowed+="25,465,587,993,"
  local published bad_ports=()
  published="$(docker ps --filter "label=com.docker.compose.project=${WB_PROJECT}" --format '{{.Ports}}' | tr ',' '\n' | grep -oE ':[0-9]+->' | tr -d ':->' | sort -u || true)"
  for p in $published; do [[ "$allowed" == *",${p},"* ]] || bad_ports+=("$p"); done
  [[ ${#bad_ports[@]} -eq 0 ]] && _dr_ok "호스트 게시 포트: ${published//$'\n'/ }" || _dr_fail "허용 밖 호스트 포트 게시: ${bad_ports[*]}"

  # 5) HTTP 경로
  code="$(_dr_code /__nginx_health)"; [[ "$code" == 200 ]] && _dr_ok "web /__nginx_health 200" || _dr_fail "web /__nginx_health ${code}"
  code="$(_dr_code /)"; [[ "$code" == 200 ]] && _dr_ok "포털 / 200" || _dr_fail "포털 / ${code}"
  code="$(_dr_code /.well-known/jwks.json)"; [[ "$code" == 200 ]] && _dr_ok "/.well-known/jwks.json 200" || _dr_fail "/.well-known/jwks.json ${code}"
  body="$(_dr_http "/auth/realms/${realm}/.well-known/openid-configuration" || true)"
  if [[ "$body" == *"\"issuer\":\"${public}/auth/realms/${realm}\""* ]]; then
    _dr_ok "Keycloak issuer = ${public}/auth/realms/${realm}"
  else
    _dr_fail "Keycloak issuer가 공개 URL과 다릅니다(기대: ${public}/auth/realms/${realm}) — KC_HOSTNAME·프록시 헤더 확인"
  fi
  for p in wiki alm board agent; do
    case "$p" in wiki) path=/api/wiki/spaces ;; alm) path=/api/alm/projects ;; board) path=/api/board/posts ;; agent) path=/api/agent/agents ;; esac
    code="$(_dr_code "$path")"
    if wb_has_product "$products" "$p"; then
      [[ "$code" == 401 || "$code" == 403 ]] && _dr_ok "${path} 무인증 ${code}(설치·보호됨)" || _dr_fail "${path} 무인증 ${code}(기대 401)"
    else
      [[ "$code" == 404 ]] && _dr_ok "${path} 404(미설치)" || _dr_fail "${path} ${code}(미설치 제품은 404여야 함)"
    fi
  done
  code="$(_dr_code /auth/admin/)"
  [[ "$code" != 000 ]] && wb_dim "[doctor] /auth/admin/ ${code}(이 호스트에서 — 허용 대역 밖에서는 403이어야 한다)"

  # 6) gRPC 경고
  local n; n="$(wb_grpc_warnings 10m)"
  [[ "$n" == 0 ]] && _dr_ok "gRPC 토큰 경고 0(최근 10분, 모드 $(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE))" || _dr_warn "gRPC 토큰 경고 ${n}건(최근 10분) — workbase grpc check"

  # 7) 자원
  local oom=()
  while read -r svc; do
    [[ -z "$svc" ]] && continue
    [[ "$(docker inspect -f '{{.State.OOMKilled}}' "$svc" 2>/dev/null)" == true ]] && oom+=("$svc")
  done < <(docker ps -a --filter "label=com.docker.compose.project=${WB_PROJECT}" --format '{{.Names}}')
  [[ ${#oom[@]} -eq 0 ]] && _dr_ok "OOMKilled 없음" || _dr_warn "OOMKilled 이력: ${oom[*]} — <SVC>_MEM_LIMIT 조정"
  local droot avail_kb
  droot="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)"
  avail_kb="$(df -Pk "$droot" 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
  (( ${avail_kb:-0} > 10 * 1024 * 1024 )) && _dr_ok "디스크 여유 $(( avail_kb / 1048576 ))GiB" || _dr_warn "디스크 여유 $(( ${avail_kb:-0} / 1048576 ))GiB(10GiB 미만)"
  local exp; exp="$(wb_tls_expiry)"; [[ -n "$exp" ]] && wb_dim "[doctor] 인증서 만료: ${exp}"
  if command -v timedatectl >/dev/null 2>&1 && ! timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -q yes; then
    _dr_warn "NTP 동기화가 확인되지 않습니다"
  fi

  # 8) 화면 dist 누락(S2) 표시
  local missing_ui
  missing_ui="$(docker image inspect -f '{{index .Config.Labels "io.workbase.missing-ui"}}' "$(wb_env_get "$WB_DERIVED_FILE" WEB_IMAGE)" 2>/dev/null || true)"
  [[ -n "$missing_ui" && "$missing_ui" != none ]] && _dr_warn "web 이미지에 화면 dist가 빠져 있습니다: ${missing_ui}(S2)"

  printf '\n' >&2
  if (( WB_DR_FAIL > 0 )); then wb_err "doctor: 실패 ${WB_DR_FAIL}건, 경고 ${WB_DR_WARN}건"; return 1; fi
  wb_ok "doctor: 실패 0건, 경고 ${WB_DR_WARN}건"
  if [[ "$acceptance" == 1 && $WB_DR_WARN -gt 0 ]]; then wb_warn "인수 스모크는 통과했지만 경고가 있습니다."; fi
  return 0
}
