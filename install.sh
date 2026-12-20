#!/usr/bin/env bash
# install.sh — WorkBase 온프렘 설치(온라인, M1).
# 순서: 사전 점검 → 릴리스 배치 → 설정·비밀값 생성 → TLS → 파생·realm 렌더 → 이미지 확보 → 첫 기동
#       → 첫 관리자 Keycloak 계정 → 인수 스모크(doctor) → gRPC monitor 경고 0 확인 → enforce.
# 재실행 안전: 기존 /etc/workbase/*.env는 덮지 않고 빠진 키만 채운다(비밀값 재생성 없음).
set -Eeuo pipefail

SRC_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WB_HOME="$SRC_DIR"   # 배치 전에는 소스 디렉터리에서 lib를 읽는다
export WB_HOME

# shellcheck source=lib/common.sh
. "${WB_HOME}/lib/common.sh"
# shellcheck source=lib/schema.sh
. "${WB_HOME}/lib/schema.sh"
# shellcheck source=lib/secrets.sh
. "${WB_HOME}/lib/secrets.sh"
# shellcheck source=lib/images.sh
. "${WB_HOME}/lib/images.sh"
# shellcheck source=lib/products.sh
. "${WB_HOME}/lib/products.sh"
# shellcheck source=lib/tls.sh
. "${WB_HOME}/lib/tls.sh"
# shellcheck source=lib/keycloak.sh
. "${WB_HOME}/lib/keycloak.sh"
# shellcheck source=lib/compose.sh
. "${WB_HOME}/lib/compose.sh"
# shellcheck source=lib/grpc.sh
. "${WB_HOME}/lib/grpc.sh"
# shellcheck source=lib/doctor.sh
. "${WB_HOME}/lib/doctor.sh"
# shellcheck source=lib/preflight.sh
. "${WB_HOME}/lib/preflight.sh"

usage() {
  cat <<'EOF'
WorkBase 온프렘 설치(온라인)

  sudo ./install.sh                                    # 대화형
  sudo ./install.sh --non-interactive --yes \
       --domain work.example.com --products wiki,alm --tls selfsigned \
       --admin-email ops@example.com

옵션
  --domain <호스트>          브라우저로 여는 주소(필수)
  --products <목록>          wiki,alm,board,agent 중 쉼표(필수). WorkPage=wiki WorkTrack=alm WorkTalk=board WorkMate=agent
  --tls <모드>               provided | selfsigned | external | off   (기본 provided)
  --cert <파일> --key <파일> TLS provided 모드의 인증서(체인 포함)·개인키
  --trusted-proxies <CIDR>   TLS external 모드: 앞단 LB 대역(쉼표)
  --insecure-http            --tls off 를 허용(PoC·CI 전용 — 쿠키 Secure 꺼짐)
  --search <모드>            lite | opensearch | external   (기본 lite)
  --opensearch-uri <URL>     --search external 의 고객 클러스터
  --mail <모드>              none | external | relay | full (기본 none — 그 밖은 설치 뒤 workbase.env에서 MAIL_* 채움)
  --observability on|off     관측 스택(기본 on)
  --docs on|off              공개 문서 인스턴스(기본 off)
  --subnet <a.b.c.0/24>      컨테이너 내부망(기본 172.30.0.0/24)
  --http-port <n> --https-port <n>
  --realm <이름>             Keycloak realm(기본 workbase)
  --admin-email <이메일>     첫 관리자 Keycloak 계정을 만든다(임시 비밀번호는 화면에 한 번)
  --admin-password-file <f>  임시 비밀번호를 TTY 대신 이 파일(600)에 쓴다(자동화·CI)
  --allow-missing-ui         프론트 dist 이미지가 없어도 진행(화면 자리 표시, API만 시험)
  --grpc-enforce             gRPC 경고 0 확인 뒤 묻지 않고 enforce로 올린다(--yes도 같다)
  --no-grpc-enforce          monitor로 두고 끝낸다
  --prefix <dir>             릴리스 배치 위치(기본 /opt/workbase)
  --in-place                 릴리스를 복사하지 않고 이 디렉터리에서 바로 운영(개발·CI)
  --skip-check <이름>        소프트 점검 하나를 건너뛴다(여러 번 가능). 하드 점검은 못 건너뛴다
  --non-interactive          질문하지 않는다 — 필수 값이 없으면 즉시 실패
  --yes                      확인 질문에 모두 예
  --dry-run                  점검과 생성될 설정만 보이고 아무것도 바꾸지 않는다
  --regenerate-missing-secrets
                             기존 설치의 비밀값이 사라졌을 때 새로 만든다(기존 DB·암호문과 어긋남 — 데이터를 버리는 경우만)
  -h, --help

아직 없음(M2·M3): --bundle(폐쇄망) · --registry(사내 미러) · --answers
EOF
}

# ── 인수 ─────────────────────────────────────────────────────────────
A_DOMAIN="" A_PRODUCTS="" A_TLS="" A_CERT="" A_KEY="" A_PROXIES="" A_INSECURE=0
A_SEARCH="" A_OSURI="" A_MAIL="" A_OBS="" A_DOCS="" A_SUBNET="" A_HTTP="" A_HTTPS="" A_REALM=""
A_ADMIN_EMAIL="" A_ADMIN_PWFILE="" A_GRPC="ask" A_PREFIX="/opt/workbase" A_INPLACE=0 A_DRYRUN=0
SKIPS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain) A_DOMAIN="$2"; shift 2 ;;
    --products) A_PRODUCTS="$2"; shift 2 ;;
    --tls) A_TLS="$2"; shift 2 ;;
    --cert) A_CERT="$2"; shift 2 ;;
    --key) A_KEY="$2"; shift 2 ;;
    --trusted-proxies) A_PROXIES="$2"; shift 2 ;;
    --insecure-http) A_INSECURE=1; shift ;;
    --search) A_SEARCH="$2"; shift 2 ;;
    --opensearch-uri) A_OSURI="$2"; shift 2 ;;
    --mail) A_MAIL="$2"; shift 2 ;;
    --observability) A_OBS="$2"; shift 2 ;;
    --docs) A_DOCS="$2"; shift 2 ;;
    --subnet) A_SUBNET="$2"; shift 2 ;;
    --http-port) A_HTTP="$2"; shift 2 ;;
    --https-port) A_HTTPS="$2"; shift 2 ;;
    --realm) A_REALM="$2"; shift 2 ;;
    --admin-email) A_ADMIN_EMAIL="$2"; shift 2 ;;
    --admin-password-file) A_ADMIN_PWFILE="$2"; shift 2 ;;
    --allow-missing-ui) export WB_ALLOW_MISSING_UI=1; shift ;;
    --grpc-enforce) A_GRPC="yes"; shift ;;
    --no-grpc-enforce) A_GRPC="no"; shift ;;
    --prefix) A_PREFIX="$2"; shift 2 ;;
    --in-place) A_INPLACE=1; shift ;;
    --skip-check) SKIPS+=("$2"); shift 2 ;;
    --non-interactive) WB_NON_INTERACTIVE=1; shift ;;
    --yes|-y) WB_ASSUME_YES=1; shift ;;
    --dry-run) A_DRYRUN=1; shift ;;
    --regenerate-missing-secrets) export WB_SECRETS_ALLOW_REGEN=1; shift ;;
    --bundle|--registry|--answers) wb_not_yet "$1" "M2" ;;
    -h|--help) usage; exit 0 ;;
    *) usage; wb_die "모르는 옵션: $1" ;;
  esac
done
WB_SKIP_CHECKS="$(IFS=,; printf '%s' "${SKIPS[*]:-}")"
WB_PF_SKIP=",${WB_SKIP_CHECKS},"
export WB_NON_INTERACTIVE WB_ASSUME_YES
[[ "$A_GRPC" == ask && "$WB_ASSUME_YES" == 1 ]] && A_GRPC=yes

if [[ "$A_DRYRUN" == 1 ]]; then
  # 드라이런은 임시 위치에 설정을 만들어 렌더까지만 보인다 — 실제 /etc·/var는 건드리지 않는다.
  _dry="$(mktemp -d)"
  WB_CONFIG_DIR="${_dry}/etc"; WB_STATE_DIR="${_dry}/var"; WB_RUN_DIR="${WB_STATE_DIR}/run"
  WB_CONFIG_FILE="${WB_CONFIG_DIR}/workbase.env"; WB_SECRETS_FILE="${WB_CONFIG_DIR}/secrets.env"
  WB_DERIVED_FILE="${WB_RUN_DIR}/derived.env"; WB_TLS_DIR="${WB_CONFIG_DIR}/tls"; WB_CA_DIR="${WB_CONFIG_DIR}/ca"
  export WB_SECRETS_ALLOW_REGEN=1   # 임시 위치의 새 비밀값 — 기존 설치 데이터와 무관
  trap 'rm -rf "$_dry"' EXIT
else
  if ! wb_is_root && [[ -z "${WORKBASE_CONFIG_DIR:-}" ]]; then
    wb_die "root 권한이 필요합니다: sudo ./install.sh …"
  fi
  # 설치 전 과정(설정·비밀값·TLS·릴리스·기동)을 한 잠금 아래서 — 자식 workbase 명령은 이 잠금을 이어받는다.
  wb_lock
fi

wb_schema_load
wb_lock_load
VERSION="$(wb_release_version)"
wb_info "WorkBase 온프렘 설치 ${VERSION}"

# ── 1) 답 모으기 ─────────────────────────────────────────────────────
existing() { wb_env_get "$WB_CONFIG_FILE" "$1"; }

# 플래그 > 기존 설정 > (대화형 질문 | 스키마 기본값). 기존 값과 다른 플래그는 거부 — 조용히 바꾸지 않는다.
resolve() {
  local key="$1" flag="$2" prompt="$3" cur def val
  cur="$(existing "$key")"; def="${WB_SCHEMA_DEF[$key]}"
  if [[ -n "$flag" ]]; then
    if [[ -n "$cur" && "$cur" != "$flag" ]]; then
      wb_die "${key}가 이미 '${cur}'로 설치돼 있습니다 — 설치기는 기존 설정을 바꾸지 않습니다(변경 절차는 docs/operations.md)."
    fi
    val="$flag"
  elif [[ -n "$cur" ]]; then
    val="$cur"
  elif [[ "$WB_NON_INTERACTIVE" == 1 || -z "$prompt" ]]; then
    val="$def"
  else
    wb_ask val "$prompt" "$def"
  fi
  if [[ -z "$val" && "${WB_SCHEMA_REQ[$key]}" == y ]]; then
    wb_die "${key}가 필요합니다 — ${WB_SCHEMA_DESC[$key]}"
  fi
  if ! wb_schema_check_value "$key" "$val"; then wb_die "${key} 값이 틀렸습니다: ${val}"; fi
  printf -v "ANS_${key}" '%s' "$val"
}

resolve WORKBASE_DOMAIN "$A_DOMAIN" "접속 주소(도메인 또는 IP)"
if [[ -n "$A_PRODUCTS" ]]; then A_PRODUCTS="$(wb_products_normalize "$A_PRODUCTS")" || exit 1; fi
resolve WORKBASE_PRODUCTS "$A_PRODUCTS" "설치할 제품(wiki,alm,board,agent 중 쉼표)"
ANS_WORKBASE_PRODUCTS="$(wb_products_normalize "$ANS_WORKBASE_PRODUCTS")" || exit 1
resolve TLS_MODE "$A_TLS" "TLS 모드(provided|selfsigned|external|off)"
resolve SEARCH_MODE "$A_SEARCH" "통합 검색(lite|opensearch|external)"
resolve OPENSEARCH_URI "$A_OSURI" ""
resolve MAIL_MODE "$A_MAIL" ""
resolve OBSERVABILITY "$A_OBS" "관측 스택(on|off)"
resolve DOCS "$A_DOCS" ""
resolve WORKBASE_SUBNET "$A_SUBNET" ""
resolve HTTP_PORT "$A_HTTP" ""
resolve HTTPS_PORT "$A_HTTPS" ""
resolve KC_REALM "$A_REALM" ""
resolve TRUSTED_PROXY_CIDRS "$A_PROXIES" ""

if [[ "$ANS_TLS_MODE" == off && "$A_INSECURE" != 1 && -z "$(existing TLS_MODE)" ]]; then
  wb_die "--tls off는 --insecure-http와 함께일 때만 허용합니다(PoC·CI 전용, 로그인 쿠키가 평문 전송)."
fi
if [[ "$ANS_TLS_MODE" == provided && -z "$A_CERT" && ! -f "${WB_TLS_DIR}/fullchain.pem" ]]; then
  if [[ "$WB_NON_INTERACTIVE" == 1 ]]; then wb_die "--tls provided는 --cert·--key가 필요합니다(또는 --tls selfsigned)."; fi
  wb_ask A_CERT "인증서 파일(fullchain.pem) 경로"
  wb_ask A_KEY "개인키 파일(privkey.pem) 경로"
fi
if [[ -z "$A_ADMIN_EMAIL" && "$WB_NON_INTERACTIVE" != 1 && -z "$(existing PLATFORM_BOOTSTRAP_ADMIN_ID)" ]]; then
  wb_ask A_ADMIN_EMAIL "첫 관리자 이메일(비우면 나중에 workbase admin create)" ""
fi

# 첫 관리자 임시 비밀번호는 제어 터미널 또는 --admin-password-file로만 전달한다 — 둘 다 없으면 아무것도 바꾸기 전에 멈춘다.
if [[ -n "$A_ADMIN_EMAIL" && -z "$A_ADMIN_PWFILE" && "$A_DRYRUN" != 1 ]] && ! wb_has_tty; then
  wb_die "제어 터미널이 없습니다 — --admin-password-file <경로>를 주세요(임시 비밀번호를 표준출력으로 내보내지 않습니다)."
fi

# ── 2) 설정 파일 ─────────────────────────────────────────────────────
wb_step "설정 파일"
mkdir -p "$WB_CONFIG_DIR"; chmod 700 "$WB_CONFIG_DIR"
if [[ ! -f "$WB_CONFIG_FILE" ]]; then
  (umask 027; cp "${SRC_DIR}/.env.example" "$WB_CONFIG_FILE")
  chmod 640 "$WB_CONFIG_FILE"
  wb_ok "새 설정: ${WB_CONFIG_FILE}"
else
  wb_dim "기존 설정 유지: ${WB_CONFIG_FILE}(빠진 키만 채움)"
fi
for key in WORKBASE_DOMAIN WORKBASE_PRODUCTS TLS_MODE SEARCH_MODE OPENSEARCH_URI MAIL_MODE OBSERVABILITY DOCS \
           WORKBASE_SUBNET HTTP_PORT HTTPS_PORT KC_REALM TRUSTED_PROXY_CIDRS; do
  var="ANS_${key}"
  if [[ "$(existing "$key")" != "${!var}" ]]; then wb_env_set "$WB_CONFIG_FILE" "$key" "${!var}"; fi
done
# 그 밖의 설정 키 중 빠진 것은 스키마 기본값으로(빈 값 포함 — 키가 있어야 compose 보간이 예측 가능하다).
while read -r key; do
  wb_env_has "$WB_CONFIG_FILE" "$key" || wb_env_set "$WB_CONFIG_FILE" "$key" "${WB_SCHEMA_DEF[$key]}"
done < <(wb_schema_keys_of config)
wb_config_validate || wb_die "설정 검증 실패: ${WB_CONFIG_FILE}"
wb_secrets_ensure || exit 1

# ── 3) TLS ───────────────────────────────────────────────────────────
wb_step "TLS(${ANS_TLS_MODE})"
case "$ANS_TLS_MODE" in
  provided) if [[ -n "$A_CERT" ]]; then wb_tls_install_provided "$A_CERT" "$A_KEY" || exit 1; fi ;;
  selfsigned) wb_tls_selfsigned "$ANS_WORKBASE_DOMAIN" || exit 1 ;;
  external) wb_info "앞단 LB가 TLS를 종단합니다 — LB에서 http://<이 서버>:${ANS_HTTP_PORT} 로 보내고 X-Forwarded-For를 붙이세요." ;;
  off) wb_warn "HTTP 전용(TLS off) — PoC·CI 전용입니다. 쿠키 Secure가 꺼집니다." ;;
esac
wb_tls_check || exit 1

# ── 4) 파생·렌더·점검 ────────────────────────────────────────────────
wb_step "파생값·realm 렌더"
wb_derive || exit 1
wb_realm_render
PROFILES="$(wb_env_get "$WB_DERIVED_FILE" COMPOSE_PROFILES)"
wb_ok "제품 ${ANS_WORKBASE_PRODUCTS} → 프로필 ${PROFILES}"
wb_ok "공개 URL $(wb_env_get "$WB_DERIVED_FILE" PLATFORM_PUBLIC_URL)"

wb_step "사전 점검"
wb_preflight "$PROFILES" 1 || exit 1

if [[ "$A_DRYRUN" == 1 ]]; then
  wb_step "드라이런 — compose 렌더 검사"
  wb_compose_check || { wb_err "드라이런: compose 렌더·모델 대조 실패"; exit 1; }
  wb_ok "렌더 정상. 실제 설치는 --dry-run 없이 다시 실행하세요."
  wb_info "생성될 설정(비밀값 제외):"
  grep -E '^[A-Z][A-Z0-9_]*=' "$WB_CONFIG_FILE" >&2
  exit 0
fi

# ── 5) 릴리스 배치 ───────────────────────────────────────────────────
wb_step "릴리스 배치"
if [[ "$A_INPLACE" == 1 ]]; then
  REL_DIR="$SRC_DIR"
  wb_dim "--in-place: ${REL_DIR}에서 바로 운영"
else
  REL_DIR="${A_PREFIX}/releases/${VERSION}"
  if [[ "$REL_DIR" != "$SRC_DIR" ]]; then
    mkdir -p "$REL_DIR"
    tar -C "$SRC_DIR" --exclude=.git --exclude='./tests/render/out' -cf - . | tar -C "$REL_DIR" -xf -
    chown -R root:root "$REL_DIR" 2>/dev/null || true
  fi
  ln -sfn "$REL_DIR" "${A_PREFIX}/current"
  ln -sfn "${A_PREFIX}/current/bin/workbase" /usr/local/bin/workbase
  wb_ok "릴리스 ${VERSION} → ${REL_DIR} (CLI: /usr/local/bin/workbase)"
fi
chmod 755 "${REL_DIR}/bin/workbase" "${REL_DIR}/install.sh" "${REL_DIR}/config/postgres/db-init.sh" 2>/dev/null || true
WB_HOME="$REL_DIR"; export WB_HOME
CLI="${REL_DIR}/bin/workbase"

# ── 6) 이미지 ────────────────────────────────────────────────────────
wb_step "이미지 확보(versions.lock)"
wb_lock_load
wb_images_pull || wb_die "이미지를 모두 받지 못했습니다 — 위 오류 확인(README '알려진 제약')."
wb_images_build || wb_die "자체 이미지 빌드 실패"
wb_images_verify || exit 1

# ── 7) 기동 ──────────────────────────────────────────────────────────
wb_step "첫 기동(수 분 걸립니다 — DB 마이그레이션·Keycloak 최초 빌드)"
"$CLI" up

# ── 8) 첫 관리자 ─────────────────────────────────────────────────────
if [[ -n "$A_ADMIN_EMAIL" ]]; then
  wb_step "첫 관리자 Keycloak 계정"
  admin_args=(admin create --email "$A_ADMIN_EMAIL")
  [[ -n "$A_ADMIN_PWFILE" ]] && admin_args+=(--password-file "$A_ADMIN_PWFILE")
  "$CLI" "${admin_args[@]}"
fi

# ── 9) 인수 스모크 ───────────────────────────────────────────────────
wb_step "인수 스모크(doctor --acceptance)"
SMOKE=ok
"$CLI" doctor --acceptance || SMOKE=fail

# ── 10) gRPC monitor → enforce ───────────────────────────────────────
# GRPC_RESULT: enforced | already(실효 ENFORCE 확인) | unverified | declined | skipped | warnings | failed. --grpc-enforce(또는 --yes)를 줬는데 enforced가
# 아니면 설치는 실패(종료 코드 1)로 끝난다 — 요청한 보안 상태에 도달하지 못한 설치를 완료로 보고하지 않는다(P1-04).
GRPC_MODE="$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE)"
GRPC_RESULT=skipped
if [[ "$GRPC_MODE" == enforce ]]; then
  # 설정값만으로 "이미 enforce"라 하지 않는다 — org-service 기동 로그의 실제 모드가 ENFORCE여야 한다.
  if [[ "$(wb_grpc_effective_mode org-service 2>/dev/null || true)" == ENFORCE ]]; then
    GRPC_RESULT=already
  else
    GRPC_RESULT=unverified
    wb_err "PLATFORM_GRPC_AUTH_MODE=enforce지만 org-service가 ENFORCE로 기동했는지 확인하지 못했습니다 — 'workbase restart org-service' 후 'workbase doctor'."
  fi
elif [[ "$SMOKE" == ok && "$A_GRPC" != no ]]; then
  wb_step "서비스 간 gRPC 토큰 — monitor 경고 확인"
  if wb_grpc_check 120; then
    if [[ "$A_GRPC" == yes ]] || wb_confirm "경고 0건 — enforce(토큰 없는 호출 거부)로 올릴까요?"; then
      # grpc enforce는 경고 재확인 → 전환(실패 시 자동 되돌림) → 직후 경고 0 → 인수 스모크 재실행까지 한다.
      if "$CLI" grpc enforce 30; then GRPC_RESULT=enforced; else GRPC_RESULT=failed; fi
    else
      GRPC_RESULT=declined
    fi
  else
    GRPC_RESULT=warnings
  fi
fi
GRPC_MODE="$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE)"
INSTALL_OK=1
[[ "$SMOKE" == ok ]] || INSTALL_OK=0
if [[ "$A_GRPC" == yes && "$GRPC_RESULT" != enforced && "$GRPC_RESULT" != already ]]; then
  wb_err "gRPC enforce 전환을 요청했지만 완료하지 못했습니다(${GRPC_RESULT}) — 현재 모드 ${GRPC_MODE}."
  INSTALL_OK=0
fi

# ── 11) 기록·안내 ────────────────────────────────────────────────────
mkdir -p "$WB_STATE_DIR"
cat >"${WB_STATE_DIR}/install-record.json" <<EOF
{
  "release": "${VERSION}",
  "installedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "products": "${ANS_WORKBASE_PRODUCTS}",
  "profiles": "${PROFILES}",
  "tlsMode": "${ANS_TLS_MODE}",
  "grpcAuthMode": "${GRPC_MODE}",
  "grpcResult": "${GRPC_RESULT}",
  "acceptanceSmoke": "${SMOKE}",
  "lockSha256": "$(sha256sum "${REL_DIR}/versions.lock" | cut -d' ' -f1)",
  "license": null
}
EOF
chmod 600 "${WB_STATE_DIR}/install-record.json"

PUBLIC="$(wb_env_get "$WB_DERIVED_FILE" PLATFORM_PUBLIC_URL)"
printf '\n' >&2
if [[ "$INSTALL_OK" == 1 ]]; then wb_ok "설치 완료 — ${PUBLIC}"
elif [[ "$SMOKE" != ok ]]; then wb_err "기동은 했지만 인수 스모크가 실패했습니다 — 'workbase doctor' 결과를 확인하세요."
else wb_err "설치는 끝났지만 요청한 gRPC enforce에 도달하지 못했습니다 — 'workbase grpc check' 후 'workbase grpc enforce'."; fi
LOGIN_PATH="$(wb_login_path)"
cat >&2 <<EOF

다음 단계
  1. ${PUBLIC}${LOGIN_PATH} 에서 첫 관리자로 로그인 → 임시 비밀번호 변경 → "승인 대기" 화면이 보이면 정상
  2. sudo workbase admin bootstrap --email ${A_ADMIN_EMAIL:-<관리자 이메일>}   # org 전역 관리자 지정
  3. sudo workbase doctor                                                    # 언제든 진단
$( [[ "$ANS_TLS_MODE" == selfsigned ]] && printf '  4. 사용자 PC에 내부 CA 배포: %s/ca.crt\n' "$WB_TLS_DIR" )
$( [[ "$GRPC_MODE" == monitor ]] && printf '  ※ gRPC 토큰 검사는 아직 monitor입니다. 경고 0을 확인한 뒤: sudo workbase grpc enforce\n' )
  Keycloak 관리 콘솔: ${PUBLIC}/auth/admin/ (ADMIN_ALLOW_CIDRS 대역에서만, master 관리자 계정은 ${WB_SECRETS_FILE})
EOF
[[ "$INSTALL_OK" == 1 ]]
