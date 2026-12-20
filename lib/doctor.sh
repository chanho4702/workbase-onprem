#!/usr/bin/env bash
# lib/doctor.sh — 런타임 진단·인수 스모크. 비밀값은 출력하지 않는다.
# `조건 && _dr_ok … || _dr_fail …` 꼴을 쓴다 — _dr_ok는 항상 0을 돌려주므로 if-then-else와 같다.
# shellcheck disable=SC2015

WB_DR_FAIL=0
WB_DR_WARN=0
_dr_fail() { wb_err "[doctor] $*"; WB_DR_FAIL=$((WB_DR_FAIL + 1)); }
_dr_warn() { wb_warn "[doctor] $*"; WB_DR_WARN=$((WB_DR_WARN + 1)); }
_dr_ok()   { wb_ok "[doctor] $*"; }

# 공개 URL로 호스트 자신에게 요청한다(DNS가 아직 없어도 되게 --resolve).
# 인증서 검증(P2-12): selfsigned는 내부 CA로, provided는 시스템 신뢰 저장소로 검증한다(-k 없음).
# provided에서 체인 검증이 실패하면(서버 호스트가 사내 CA를 모르는 경우 등) 경고 한 번 남기고 경로 점검만 -k로 이어 간다.
# 도메인·짝·만료는 wb_tls_check가 따로 실패로 본다.
WB_DR_INSECURE=0
_dr_http() {
  local path="$1" domain port scheme tls opts=()
  domain="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_DOMAIN)"
  tls="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  case "$tls" in
    provided|selfsigned) scheme=https; port="$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT)" ;;
    *) scheme=http; port="$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT)" ;;
  esac
  if [[ "$tls" == selfsigned ]]; then opts+=(--cacert "${WB_TLS_DIR}/ca.crt")
  elif [[ "$tls" == provided && "$WB_DR_INSECURE" == 1 ]]; then opts+=(-k); fi
  # external 모드는 공개 URL이 https(LB)지만 web은 http만 받으므로 로컬 http로 부른다(web이 X-Forwarded-Proto를 https로 고정).
  curl -s -m 15 "${opts[@]}" --resolve "${domain}:${port}:127.0.0.1" "${scheme}://${domain}:${port}${path}" "${@:2}"
}

_dr_code() { _dr_http "$1" -o /dev/null -w '%{http_code}' || echo 000; }

# provided 모드 체인 검증 — 실패면 경고하고 이후 요청은 -k.
_dr_tls_chain() {
  local rc=0
  [[ "$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)" == provided ]] || return 0
  _dr_http /__nginx_health -o /dev/null || rc=$?
  if [[ $rc == 60 || $rc == 35 || $rc == 51 ]]; then
    _dr_warn "인증서 체인을 이 호스트의 신뢰 저장소로 검증하지 못했습니다(curl ${rc}) — 사내 CA면 정상일 수 있습니다. 사용자 PC에서 확인하세요."
    WB_DR_INSECURE=1
  elif [[ $rc == 0 ]]; then
    _dr_ok "인증서 체인 검증(시스템 신뢰 저장소)"
  fi
}

# 화면 포함 여부는 태그가 아니라 실제로 돌고 있는 web 컨테이너의 이미지로 판정한다(P2-07).
# 증거를 못 얻으면(컨테이너·이미지 조회 실패, 라벨 없음) 인수 스모크는 실패.
_dr_web_ui() {
  local acceptance="${1:-0}"
  local web_cid2 run_img tag_img missing_ui="" ui_err=""
  web_cid2="$(wb_compose ps -q web 2>/dev/null | head -n 1)" || web_cid2=""
  if [[ -z "$web_cid2" ]]; then ui_err="web 컨테이너를 찾지 못했습니다"
  elif ! run_img="$(docker inspect -f '{{.Image}}' "$web_cid2" 2>/dev/null)" || [[ -z "$run_img" ]]; then ui_err="web 컨테이너 이미지를 조회하지 못했습니다"
  elif ! missing_ui="$(docker image inspect -f '{{index .Config.Labels "io.workbase.missing-ui"}}' "$run_img" 2>/dev/null)" || [[ -z "$missing_ui" ]]; then
    ui_err="실행 중 web 이미지에 화면 포함 라벨(io.workbase.missing-ui)이 없습니다"
  fi
  if [[ -n "$ui_err" ]]; then
    if [[ "$acceptance" == 1 ]]; then _dr_fail "화면 포함 여부를 판정하지 못했습니다: ${ui_err}"; else _dr_warn "화면 포함 여부를 판정하지 못했습니다: ${ui_err}"; fi
  else
    tag_img="$(docker image inspect -f '{{.Id}}' "$(wb_env_get "$WB_DERIVED_FILE" WEB_IMAGE)" 2>/dev/null || true)"
    if [[ "$tag_img" != "$run_img" ]]; then
      _dr_warn "web 컨테이너가 최신 web 이미지가 아닙니다(이미지를 다시 만든 뒤 재생성 안 함) — workbase up"
    fi
    if [[ "$missing_ui" != none ]]; then
      # 인수 스모크는 화면 누락을 실패로 본다 — --allow-missing-ui로 명시한 실행만 경고로 내린다.
      if [[ "$acceptance" == 1 && "${WB_ALLOW_MISSING_UI:-0}" != 1 ]]; then _dr_fail "실행 중 web에 화면 dist가 빠져 있습니다: ${missing_ui}(S2)"
      else _dr_warn "실행 중 web에 화면 dist가 빠져 있습니다: ${missing_ui}(S2)"; fi
    else
      _dr_ok "실행 중 web 이미지에 화면 포함"
    fi
  fi
}

wb_doctor() {
  local acceptance="${1:-0}" products public realm code body p path svc states rc
  WB_DR_FAIL=0; WB_DR_WARN=0; WB_DR_INSECURE=0
  products="$(wb_env_get "$WB_DERIVED_FILE" PLATFORM_PRODUCTS)"
  public="$(wb_env_get "$WB_DERIVED_FILE" PLATFORM_PUBLIC_URL)"
  realm="$(wb_env_get "$WB_CONFIG_FILE" KC_REALM)"

  # 1) 렌더 + 모델 대조
  wb_compose_check && _dr_ok "compose 렌더·모델 대조" || _dr_fail "compose 렌더·모델 대조 실패"

  # 2) 기대 서비스 전부(제품·검색·메일·관측·문서·레플리카)가 running+healthy, 1회성은 exited 0
  if states="$(wb_compose_states)"; then
    rc=0; wb_evaluate_states "$states" || rc=$?
    case "$rc" in
      0) _dr_ok "기대 서비스 $(wb_expected_services | wc -l | tr -d ' ')종 모두 준비" ;;
      1) _dr_fail "실패한 서비스: ${WB_STATE_FAILED[*]}" ;;
      *) _dr_fail "준비되지 않은 서비스: ${WB_STATE_PENDING[*]}" ;;
    esac
  else
    _dr_fail "컨테이너 상태를 조회하지 못했습니다"
  fi

  # 3) 스위치 밖 서비스가 떠 있지 않은가(비활성 프로필 서비스를 이름으로 띄운 경우 등)
  local running expected extra=()
  expected=" $(wb_expected_services | awk '{print $1}' | paste -sd' ' -) "
  if running="$(wb_compose ps --status running --format '{{.Service}}' 2>/dev/null)"; then
    for svc in $(printf '%s\n' "$running" | sort -u); do
      [[ "$expected" == *" ${svc} "* ]] || extra+=("$svc")
    done
    [[ ${#extra[@]} -eq 0 ]] && _dr_ok "스위치 밖 서비스 없음" || _dr_fail "스위치에 없는 서비스가 떠 있습니다: ${extra[*]}"
  else
    _dr_fail "실행 중 서비스 목록을 조회하지 못했습니다"
  fi

  # 3b) 실제 게이트웨이 컨테이너의 제품 목록 = 스위치(/api/platform/features는 로그인이 필요해 컨테이너 env로 대조)
  local gw_products
  gw_products="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(wb_compose ps -q gateway 2>/dev/null | head -n 1)" 2>/dev/null \
    | sed -n 's/^PLATFORM_PRODUCTS=//p')" || gw_products=""
  [[ "$gw_products" == "$products" ]] && _dr_ok "게이트웨이 PLATFORM_PRODUCTS=${gw_products}" \
    || _dr_fail "게이트웨이 컨테이너의 PLATFORM_PRODUCTS(${gw_products:-읽지 못함})가 스위치(${products})와 다릅니다 — workbase up"

  # 3c) web 컨테이너에 CA 개인키가 보이지 않는가(P1-07)
  local web_cid; web_cid="$(wb_compose ps -q web 2>/dev/null | head -n 1)"
  if [[ -n "$web_cid" ]] && docker exec "$web_cid" sh -c 'ls /etc/workbase/tls/ | grep -v -x -e fullchain.pem -e privkey.pem -e ca.crt' >/dev/null 2>&1; then
    _dr_fail "web 컨테이너의 /etc/workbase/tls에 예상 밖 파일이 있습니다(개인키 노출 위험)"
  fi

  # 4) 호스트 포트 게시 — 80/443(+메일 full)만
  local allowed
  allowed=",$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT),$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT),"
  [[ "$(wb_env_get "$WB_CONFIG_FILE" MAIL_MODE)" == full ]] && allowed+="25,465,587,993,"
  local published bad_ports=()
  published="$(docker ps --filter "label=com.docker.compose.project=${WB_PROJECT}" --format '{{.Ports}}' | tr ',' '\n' | grep -oE ':[0-9]+->' | tr -d ':->' | sort -u || true)"
  for p in $published; do [[ "$allowed" == *",${p},"* ]] || bad_ports+=("$p"); done
  [[ ${#bad_ports[@]} -eq 0 ]] && _dr_ok "호스트 게시 포트: ${published//$'\n'/ }" || _dr_fail "허용 밖 호스트 포트 게시: ${bad_ports[*]}"

  # 5) HTTP 경로
  _dr_tls_chain
  code="$(_dr_code /__nginx_health)"; [[ "$code" == 200 ]] && _dr_ok "web /__nginx_health 200" || _dr_fail "web /__nginx_health ${code}"
  code="$(_dr_code /)"; [[ "$code" == 200 ]] && _dr_ok "포털 / 200" || _dr_fail "포털 / ${code}"
  code="$(_dr_code /.well-known/jwks.json)"; [[ "$code" == 200 ]] && _dr_ok "/.well-known/jwks.json 200" || _dr_fail "/.well-known/jwks.json ${code}"
  body="$(_dr_http "/auth/realms/${realm}/.well-known/openid-configuration" || true)"
  if [[ "$body" == *"\"issuer\":\"${public}/auth/realms/${realm}\""* ]]; then
    _dr_ok "Keycloak issuer = ${public}/auth/realms/${realm}"
  else
    _dr_fail "Keycloak issuer가 공개 URL과 다릅니다(기대: ${public}/auth/realms/${realm}) — KC_HOSTNAME·프록시 헤더 확인"
  fi
  local anon_board; anon_board="$(wb_env_get "$WB_CONFIG_FILE" BOARD_ANONYMOUS_READ)"
  for p in wiki alm board agent; do
    case "$p" in wiki) path=/api/wiki/spaces ;; alm) path=/api/alm/projects ;; board) path=/api/board/posts ;; agent) path=/api/agent/agents ;; esac
    code="$(_dr_code "$path")"
    if wb_has_product "$products" "$p"; then
      if [[ "$p" == board && "$anon_board" == true ]]; then
        # BOARD_ANONYMOUS_READ=true면 게시글 GET은 익명 허용(게이트웨이·board 보안 설정)
        [[ "$code" == 200 ]] && _dr_ok "${path} 익명 200(BOARD_ANONYMOUS_READ=true)" || _dr_fail "${path} 익명 ${code}(BOARD_ANONYMOUS_READ=true면 200)"
        continue
      fi
      [[ "$code" == 401 || "$code" == 403 ]] && _dr_ok "${path} 무인증 ${code}(설치·보호됨)" || _dr_fail "${path} 무인증 ${code}(기대 401)"
    else
      [[ "$code" == 404 ]] && _dr_ok "${path} 404(미설치)" || _dr_fail "${path} ${code}(미설치 제품은 404여야 함)"
    fi
  done
  # 로그인 진입(OIDC 리다이렉트 사슬): auth-server → Keycloak 인가 엔드포인트(공개 URL) → 로그인 화면 200
  local loc
  loc="$(_dr_http /oauth2/authorization/keycloak -o /dev/null -w '%{redirect_url}' || true)"
  if [[ "$loc" == "${public}/auth/realms/${realm}/protocol/openid-connect/auth?"* ]]; then
    _dr_ok "로그인 진입 → Keycloak 인가 엔드포인트(${public}/auth/realms/${realm})"
    code="$(_dr_code "${loc#"${public}"}")"
    [[ "$code" == 200 ]] && _dr_ok "Keycloak 로그인 화면 200" || _dr_fail "Keycloak 로그인 화면 ${code}"
  else
    _dr_fail "로그인 진입 리다이렉트가 기대와 다릅니다: ${loc:-없음}(기대: ${public}/auth/realms/${realm}/protocol/openid-connect/auth?…)"
  fi
  code="$(_dr_code /auth/admin/)"
  [[ "$code" != 000 ]] && wb_dim "[doctor] /auth/admin/ ${code}(이 호스트에서 — 허용 대역 밖에서는 403이어야 한다)"

  # 6) gRPC 경고
  local n gmode
  gmode="$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE)"
  if n="$(wb_grpc_warnings 10m)"; then
    if [[ "$n" == 0 ]]; then _dr_ok "gRPC 토큰 경고 0(최근 10분, 모드 ${gmode})"
    elif [[ "$acceptance" == 1 ]]; then _dr_fail "gRPC 토큰 경고 ${n}건(최근 10분) — workbase grpc check"
    else _dr_warn "gRPC 토큰 경고 ${n}건(최근 10분) — workbase grpc check"; fi
  else
    _dr_fail "gRPC 토큰 경고를 조회하지 못했습니다"
  fi
  local eff
  if eff="$(wb_grpc_effective_mode org-service 2>/dev/null)"; then
    [[ "$eff" == "${gmode^^}" ]] && _dr_ok "org-service gRPC 검사 모드 ${eff}(설정과 같음)" || _dr_fail "org-service gRPC 검사 모드 ${eff} ≠ 설정 ${gmode}"
  elif [[ "$acceptance" == 1 ]]; then
    _dr_fail "org-service 기동 로그에서 gRPC 검사 모드를 확인하지 못했습니다(로그 회전이면 'workbase restart org-service' 후 다시)"
  else
    _dr_warn "org-service 기동 로그에서 gRPC 검사 모드를 확인하지 못했습니다"
  fi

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
  _dr_web_ui "$acceptance"

  printf '\n' >&2
  if (( WB_DR_FAIL > 0 )); then wb_err "doctor: 실패 ${WB_DR_FAIL}건, 경고 ${WB_DR_WARN}건"; return 1; fi
  wb_ok "doctor: 실패 0건, 경고 ${WB_DR_WARN}건"
  if [[ "$acceptance" == 1 && $WB_DR_WARN -gt 0 ]]; then wb_warn "인수 스모크는 통과했지만 경고가 있습니다."; fi
  return 0
}
