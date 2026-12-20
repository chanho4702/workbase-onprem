#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034,SC2317,SC2013
# (시험 파일: ok/bad는 항상 0을 돌려 A && B || C가 안전, 작은따옴표 문자열은 컨테이너 안 스크립트, 모의 함수는 간접 호출)
# scripts/test-cli.sh — 리포 유지용 모의 실행 회귀 시험(사용자 명령 아님). CI(ci.yml)와 로컬이 같은 스크립트를 쓴다.
# docker·컨테이너 없이 lib 함수를 모의 wb_compose/docker로 돌려, 리뷰에서 나온 거짓 성공 경로가 다시 생기지 않게 막는다.
# 필요: bash 4+, openssl, flock(util-linux), python3(없으면 해당 시험만 건너뜀). 비밀값은 임시 디렉터리에만 생긴다.
set -Eeuo pipefail

WB_HOME="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export WB_HOME
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export WORKBASE_CONFIG_DIR="${WORK}/etc" WORKBASE_STATE_DIR="${WORK}/var"
mkdir -p "$WORKBASE_CONFIG_DIR" "$WORKBASE_STATE_DIR/run"

for l in common schema secrets images products tls keycloak compose grpc doctor; do
  # shellcheck source=/dev/null
  . "${WB_HOME}/lib/${l}.sh"
done
set +e +o pipefail   # 시험 본문은 반환 코드를 직접 본다(grep -q 조기 종료의 SIGPIPE를 실패로 보지 않게)
wb_schema_load; wb_lock_load
cp "${WB_HOME}/.env.example" "$WB_CONFIG_FILE"
wb_env_set "$WB_CONFIG_FILE" WORKBASE_DOMAIN work.example.test
wb_env_set "$WB_CONFIG_FILE" WORKBASE_PRODUCTS wiki
wb_env_set "$WB_CONFIG_FILE" OBSERVABILITY off
wb_env_set "$WB_CONFIG_FILE" TLS_MODE selfsigned
# 테스트 안에서만: 도커가 없으니 "기존 DB 볼륨 없음"으로 모의
wb_docker_clean() { if [[ "$1 $2" == "volume ls" ]]; then printf '%s' "${MOCK_VOLUMES:-}"; return 0; fi; echo "unexpected docker $*" >&2; return 99; }
wb_secrets_ensure >/dev/null 2>&1 || { echo "준비 실패: secrets"; exit 1; }
wb_config_validate >/dev/null 2>&1 && wb_derive >/dev/null 2>&1 || { echo "준비 실패: derive"; exit 1; }

pass=0 fail=0
ok()   { echo "PASS  $1"; pass=$((pass + 1)); }
bad()  { echo "FAIL  $1"; fail=$((fail + 1)); }
expect_rc() { # 이름 기대rc 실제rc
  if [[ "$3" == "$2" ]]; then ok "$1"; else bad "$1 (rc=$3, 기대 $2)"; fi
}

# ── 모의 wb_compose ──────────────────────────────────────────────────
# MOCK_PS_RC/MOCK_PS: `ps -a --format …`(상태 표), MOCK_RUN_RC/MOCK_RUN: `ps --status running`, MOCK_LOGS_RC/MOCK_LOGS_<svc>
MOCK_CALLS="${WORK}/calls"
: >"$MOCK_CALLS"
wb_compose() {
  printf '%s\n' "$*" >>"$MOCK_CALLS"
  case "$1" in
    ps)
      if [[ "$*" == *"--status running"* ]]; then printf '%s\n' "${MOCK_RUN:-}"; return "${MOCK_RUN_RC:-0}"; fi
      if [[ "$*" == *"-q"* ]]; then printf '%s\n' "${MOCK_CID:-}"; return 0; fi
      printf '%b\n' "${MOCK_PS:-}"; return "${MOCK_PS_RC:-0}" ;;
    logs)
      local svc="${*: -1}" var
      var="MOCK_LOGS_${svc//-/_}"
      printf '%s\n' "${!var:-}"; return "${MOCK_LOGS_RC:-0}" ;;
    *) return "${MOCK_OTHER_RC:-0}" ;;
  esac
}
export WB_WAIT_INTERVAL=0

T='|'   # wb_compose_states 형식과 같은 구분자
healthy_core() {
  local s out=""
  for s in postgres valkey minio keycloak eureka gateway auth-server org-service web wiki-backend collaboration-service; do
    out+="${s}${T}running${T}healthy${T}0"$'\n'
  done
  printf '%s' "$out"
}
oneshots_ok="db-init${T}exited${T}${T}0\nminio-init${T}exited${T}${T}0\n"

echo "== P1-02 상태 판정 =="
MOCK_PS="$(healthy_core)\n${oneshots_ok}"
wb_wait_healthy 1 >/dev/null 2>"${WORK}/wait.err"; rc=$?
expect_rc "전부 healthy + 1회성 exit 0 → 준비" 0 $rc
[[ $rc == 0 ]] || sed 's/^/      /' "${WORK}/wait.err"
MOCK_PS_RC=1 MOCK_PS="cannot connect" wb_wait_healthy 1 >/dev/null 2>&1; expect_rc "ps 조회 실패 → 실패" 1 $?
MOCK_PS="$(healthy_core | sed "s/gateway${T}running${T}healthy${T}0/gateway${T}exited${T}${T}1/")\n${oneshots_ok}"
wb_wait_healthy 1 >/dev/null 2>&1; expect_rc "gateway exited → 즉시 실패" 1 $?
MOCK_PS="$(healthy_core | sed "s/^web${T}running${T}healthy/web${T}running${T}unhealthy/")\n${oneshots_ok}"
wb_wait_healthy 0 >/dev/null 2>&1; expect_rc "web unhealthy가 제한 시간 넘김 → 실패" 1 $?
MOCK_PS="$(healthy_core | grep -v '^org-service')\n${oneshots_ok}"
wb_wait_healthy 0 >/dev/null 2>&1; expect_rc "org-service 컨테이너 없음 → 실패" 1 $?
MOCK_PS="$(healthy_core)\ndb-init${T}running${T}${T}\nminio-init${T}exited${T}${T}0\n"
wb_check_oneshots >/dev/null 2>&1; expect_rc "db-init 아직 running → 1회성 실패" 1 $?
MOCK_PS="$(healthy_core)\nminio-init${T}exited${T}${T}0\n"
wb_check_oneshots >/dev/null 2>&1; expect_rc "db-init 컨테이너 없음 → 1회성 실패" 1 $?
MOCK_PS="$(healthy_core)\ndb-init${T}exited${T}${T}3\nminio-init${T}exited${T}${T}0\n"
wb_check_oneshots >/dev/null 2>&1; expect_rc "db-init exit 3 → 1회성 실패" 1 $?
MOCK_PS_RC=1 wb_check_oneshots >/dev/null 2>&1; expect_rc "1회성 조회 실패 → 실패" 1 $?
wb_env_set "$WB_CONFIG_FILE" WIKI_REPLICAS 2
MOCK_PS="$(healthy_core)\n${oneshots_ok}"
wb_wait_healthy 0 >/dev/null 2>&1; expect_rc "WIKI_REPLICAS=2인데 healthy 1개 → 실패" 1 $?
MOCK_PS="$(healthy_core)\nwiki-backend${T}running${T}healthy${T}0\n${oneshots_ok}"
wb_wait_healthy 0 >/dev/null 2>&1; expect_rc "WIKI_REPLICAS=2, healthy 2개 → 준비" 0 $?
wb_env_set "$WB_CONFIG_FILE" WIKI_REPLICAS 1
unset MOCK_PS

echo "== P1-03 gRPC 경고·모드 =="
MODE_LINE='{"message":"서비스 간 gRPC 토큰 검사 모드: MONITOR"}'
UNSET_LINE='{"message":"서비스 간 gRPC 토큰(PLATFORM_GRPC_TOKEN)이 설정되지 않았다 — 모드 MONITOR: 검사하지 않는다"}'
WARN_LINE='{"message":"서비스 간 gRPC 토큰 missing — 통과(monitor) method=org.Org/Check remote=/192.0.2.9:5555"}'
ESC_LINE='{"message":"서비스 간 gRPC 토큰 검사 모드: ENFORCE"}'
MOCK_RUN=$'org-service\nwiki-backend'
MOCK_LOGS_org_service="$MODE_LINE" MOCK_LOGS_wiki_backend="$MODE_LINE"
n="$(wb_grpc_warnings 10m 2>/dev/null)"; rc=$?
[[ $rc == 0 && "$n" == 0 ]] && ok "정상 로그 → 경고 0" || bad "정상 로그 → 경고 0 (rc=$rc n=$n)"
MOCK_RUN_RC=1 wb_grpc_warnings 10m >/dev/null 2>&1; expect_rc "ps 조회 실패 → 실패(0건으로 보지 않음)" 1 $?
MOCK_LOGS_RC=1 wb_grpc_warnings 10m >/dev/null 2>&1; expect_rc "logs 조회 실패 → 실패" 1 $?
MOCK_RUN=wiki-backend wb_grpc_warnings 10m >/dev/null 2>&1; expect_rc "org-service가 안 떠 있음 → 실패" 1 $?
MOCK_LOGS_org_service="$UNSET_LINE"
n="$(wb_grpc_warnings 10m 2>/dev/null)"
[[ "$n" -ge 1 ]] && ok "토큰 미설정 기동 메시지 → 경고로 셈" || bad "토큰 미설정 기동 메시지 → 경고로 셈 (n=$n)"
wb_grpc_effective_mode org-service >/dev/null 2>&1; expect_rc "토큰 미설정 기동 → 유효 모드 확인 실패" 1 $?
MOCK_LOGS_org_service="${MODE_LINE}"$'\n'"${WARN_LINE}"
n="$(wb_grpc_warnings 10m 2>/dev/null)"
[[ "$n" == 1 ]] && ok "missing 경고 1건 → 1" || bad "missing 경고 1건 (n=$n)"
MOCK_LOGS_org_service="$ESC_LINE"
m="$(wb_grpc_effective_mode org-service 2>/dev/null)"
[[ "$m" == ENFORCE ]] && ok "JSON 유니코드 이스케이프 로그에서도 모드 인식" || bad "이스케이프 로그 모드 인식 (m=$m)"
MOCK_LOGS_org_service='{"message":"Started OrgServiceApplication"}'
wb_grpc_effective_mode org-service >/dev/null 2>&1; expect_rc "모드 줄 없음 → 확인 실패" 1 $?
MOCK_LOGS_org_service="$MODE_LINE"
wb_grpc_check 0 >/dev/null 2>&1; expect_rc "grpc check: 모드 확인 + 경고 0 → 통과" 0 $?
MOCK_LOGS_org_service="${MODE_LINE}"$'\n'"${WARN_LINE}"
wb_grpc_check 0 >/dev/null 2>&1; expect_rc "grpc check: 경고 있음 → 실패" 1 $?
MOCK_RUN_RC=1 wb_grpc_check 0 >/dev/null 2>&1; expect_rc "grpc check: 조회 실패 → 실패" 1 $?

echo "== P1-04 enforce 전환 확인·되돌림 =="
# 적용은 성공했는데 org-service가 여전히 MONITOR로 떴다 → 실패 + 이전 모드로 되돌림
APPLIED="${WORK}/applied"; : >"$APPLIED"
_wb_grpc_apply() { printf '%s\n' "$1" >>"$APPLIED"; wb_env_set "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE "$1"; }
wb_env_set "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE monitor
MOCK_LOGS_org_service="$MODE_LINE"
wb_grpc_set_mode enforce >/dev/null 2>&1; rc=$?
[[ $rc == 1 && "$(paste -sd, "$APPLIED")" == "enforce,monitor" && "$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE)" == monitor ]] \
  && ok "유효 모드 불일치 → 실패 + monitor로 되돌림" || bad "유효 모드 불일치 되돌림 (rc=$rc applied=$(paste -sd, "$APPLIED"))"
: >"$APPLIED"
MOCK_LOGS_org_service='{"message":"서비스 간 gRPC 토큰 검사 모드: ENFORCE"}'
wb_grpc_set_mode enforce >/dev/null 2>&1; expect_rc "유효 모드 ENFORCE 확인 → 성공" 0 $?
wb_env_set "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE monitor
# install.sh: 요청한 enforce에 못 가면 설치 실패로 끝나는 분기가 있어야 한다
grep -q 'GRPC_RESULT" != enforced' "${WB_HOME}/install.sh" && grep -q '\[\[ "\$INSTALL_OK" == 1 \]\]' "${WB_HOME}/install.sh" \
  && ok "install.sh: enforce 요청 미달 → 종료 코드 1 분기" || bad "install.sh: enforce 요청 미달 분기 없음"
unset -f _wb_grpc_apply
# shellcheck source=../lib/grpc.sh
. "${WB_HOME}/lib/grpc.sh"
unset MOCK_RUN MOCK_LOGS_org_service MOCK_LOGS_wiki_backend

echo "== P1-06 임시 비밀번호 전달 =="
wb_has_tty() { return 1; }
: >"$MOCK_CALLS"
wb_kc_ensure_admin admin@example.test "" "" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && ! -s "$MOCK_CALLS" ]] && ok "TTY·비밀번호 파일 없음 → Keycloak 변경 전에 거부" || bad "TTY 없음 거부 (rc=$rc, 호출=$(wc -l <"$MOCK_CALLS"))"
PWF="${WORK}/pw.txt"; printf 'old\n' >"$PWF"; chmod 644 "$PWF"
_wb_write_secret_file "$PWF" "new-temporary-value" >/dev/null 2>&1
perm="$(stat -c '%a' "$PWF" 2>/dev/null)"
[[ "$perm" == 600 && "$(cat "$PWF")" == new-temporary-value ]] && ok "기존 644 파일 → 600으로 교체" || bad "비밀번호 파일 권한 (perm=$perm)"
# keycloak이 없으면(조회 실패) 비밀번호 파일을 지우고 실패
MOCK_CID="" wb_kc_ensure_admin admin@example.test "" "${WORK}/pw2.txt" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && ! -e "${WORK}/pw2.txt" ]] && ok "Keycloak 실패 → 비밀번호 파일 정리 + 실패" || bad "Keycloak 실패 정리 (rc=$rc)"
grep -q 'wb_has_tty' "${WB_HOME}/install.sh" && ok "install.sh: TTY·파일 없으면 변경 전에 거부" || bad "install.sh 사전 거부 없음"
unset -f wb_has_tty

echo "== P1-07 CA 개인키 위치 =="
if command -v openssl >/dev/null 2>&1; then
  mkdir -p "$WB_TLS_DIR"
  if wb_tls_selfsigned work.example.test >/dev/null 2>&1; then
    [[ ! -e "${WB_TLS_DIR}/ca.key" && -f "${WB_CA_DIR}/ca.key" ]] && ok "CA 개인키는 ${WB_CA_DIR##*/}/ — web 마운트(tls/)에 없음" || bad "CA 개인키 위치"
    [[ "$(stat -c '%a' "${WB_TLS_DIR}/privkey.pem")" == 600 ]] && ok "서버 개인키 600" || bad "서버 개인키 권한"
    wb_tls_check >/dev/null 2>&1; expect_rc "자체 서명 검증 통과" 0 $?
    printf 'other-key\n' >"${WB_TLS_DIR}/ca.key"
    wb_tls_check >/dev/null 2>&1; rc=$?
    [[ $rc == 1 && -s "${WB_CA_DIR}/ca.key" && "$(head -c 9 "${WB_CA_DIR}/ca.key")" != other-key ]] \
      && ok "tls/에 다른 ca.key → 실패, ca/ 키는 덮지 않음" || bad "tls/ca.key 충돌 (rc=$rc)"
    cp "${WB_CA_DIR}/ca.key" "${WB_TLS_DIR}/ca.key"
    wb_tls_check >/dev/null 2>&1; rc=$?
    [[ $rc == 0 && ! -e "${WB_TLS_DIR}/ca.key" ]] && ok "tls/에 같은 ca.key 사본 → 사본 제거" || bad "같은 사본 제거 (rc=$rc)"
    touch "${WB_TLS_DIR}/stray.pem"
    wb_tls_check >/dev/null 2>&1; expect_rc "tls/에 예상 밖 파일 → 실패" 1 $?
    rm -f "${WB_TLS_DIR}/stray.pem"
    # 옛 배치(tls/ca.key) → ca/로 옮김
    mv "${WB_CA_DIR}/ca.key" "${WB_TLS_DIR}/ca.key"
    wb_tls_check >/dev/null 2>&1; rc=$?
    [[ $rc == 0 && -f "${WB_CA_DIR}/ca.key" && ! -e "${WB_TLS_DIR}/ca.key" ]] && ok "옛 tls/ca.key → ca/로 이전" || bad "옛 CA 키 이전 (rc=$rc)"
    # P2-12: 다른 도메인 인증서는 거부
    wb_env_set "$WB_CONFIG_FILE" WORKBASE_DOMAIN other.example.test
    wb_tls_check >/dev/null 2>&1; expect_rc "도메인과 안 맞는 인증서 → 실패" 1 $?
    wb_env_set "$WB_CONFIG_FILE" WORKBASE_DOMAIN work.example.test
  else
    bad "자체 서명 생성 실패"
  fi
else
  echo "SKIP  openssl 없음"
fi

echo "== P2-04 비밀값 유실 =="
cp "$WB_SECRETS_FILE" "${WORK}/secrets.bak"
sed -i '/^POSTGRES_PASSWORD=/d' "$WB_SECRETS_FILE"
wb_secrets_ensure >/dev/null 2>&1; expect_rc "기록된 키 유실 → 재생성 거부" 1 $?
WB_SECRETS_ALLOW_REGEN=1 wb_secrets_ensure >/dev/null 2>&1; expect_rc "명시 허용(--regenerate-missing-secrets) → 생성" 0 $?
rm -f "$WB_SECRETS_FILE" "${WB_STATE_DIR}/secrets.keys"
MOCK_VOLUMES=workbase_db wb_secrets_ensure >/dev/null 2>&1; expect_rc "파일·기록 동시 유실 + DB 볼륨 있음 → 거부" 1 $?
cp "${WORK}/secrets.bak" "$WB_SECRETS_FILE"; chmod 600 "$WB_SECRETS_FILE"
wb_secrets_ensure >/dev/null 2>&1; expect_rc "복원 후 → 통과" 0 $?

echo "== P2-05·P2-08·P2-09 =="
if grep -nE 'wb_compose_check[[:space:]]*&&' "${WB_HOME}/install.sh" "${WB_HOME}/bin/workbase" | grep -v 'if ! {' >/dev/null; then
  bad "렌더 실패를 삼키는 'wb_compose_check &&' 패턴이 남아 있음"
else
  ok "렌더 실패를 삼키는 패턴 없음(드라이런 포함)"
fi
( wb_require_active_services mail ) >/dev/null 2>&1; expect_rc "비활성 서비스(mail) 이름 지정 → 거부" 1 $?
( wb_require_active_services --profile ) >/dev/null 2>&1; expect_rc "서비스 자리에 옵션 → 거부" 1 $?
( wb_require_active_services gateway wiki-backend ) >/dev/null 2>&1; expect_rc "활성 서비스 → 허용" 0 $?
if command -v flock >/dev/null 2>&1; then
  ( wb_lock; sleep 6 ) & holder=$!
  sleep 1
  ( unset WB_LOCK_HELD; wb_lock ) >/dev/null 2>&1; expect_rc "다른 명령이 잠금 보유 중 → 거부" 1 $?
  ( WB_LOCK_HELD=1; wb_lock ) >/dev/null 2>&1; expect_rc "조상 아닌 pid를 사칭한 WB_LOCK_HELD → 거부" 1 $?
  wait "$holder"
  ( wb_lock; bash -c ". '${WB_HOME}/lib/common.sh'; wb_lock && echo inherited" ) 2>/dev/null | grep -q inherited \
    && ok "자식 CLI는 부모 잠금을 이어받음" || bad "자식 잠금 상속"
  for c in "cmd_up()" "cmd_restart()" "cmd_admin()" "cmd_images()"; do
    sed -n "/^${c%()}() {/,/^}/p" "${WB_HOME}/bin/workbase" | grep -q 'wb_lock' && ok "잠금: ${c}" || bad "잠금 없음: ${c}"
  done
  grep -A1 -E '^    check\)$' "${WB_HOME}/bin/workbase" | grep -q 'wb_lock' && ok "잠금: config check" || bad "잠금 없음: config check"
  grep -q '^  wb_lock$' "${WB_HOME}/install.sh" && ok "잠금: install.sh 전 과정" || bad "잠금 없음: install.sh"
else
  echo "SKIP  flock 없음"
fi

echo "== P1-01 깨끗한 docker 환경 =="
unset -f wb_docker_clean
# shellcheck source=../lib/compose.sh
. "${WB_HOME}/lib/compose.sh"
FAKEBIN="${WORK}/bin"; mkdir -p "$FAKEBIN"
printf '#!/bin/sh\nenv\n' >"${FAKEBIN}/docker"; chmod +x "${FAKEBIN}/docker"
envout="$(PATH="${FAKEBIN}:${PATH}" PLATFORM_GRPC_TOKEN=x COMPOSE_PROFILES=mail-full WEB_IMAGE=evil HTTP_PORT=1 wb_docker_clean ps)"
if printf '%s\n' "$envout" | grep -qE '^(PLATFORM_GRPC_TOKEN|COMPOSE_PROFILES|WEB_IMAGE|HTTP_PORT)='; then
  bad "호출 셸 변수가 docker로 샘"
else
  ok "호출 셸 변수(토큰·프로필·이미지·포트)가 docker compose로 넘어가지 않음"
fi

echo "== P2-06·P2-07 자체 이미지 지문·화면 누락 =="
(
  DCALLS="${WORK}/docker.calls"; : >"$DCALLS"
  LABEL_FILE="${WORK}/label"; : >"$LABEL_FILE"
  docker() {
    printf '%s\n' "$*" >>"$DCALLS"
    case "$1 $2" in
      "image inspect") [[ -s "$LABEL_FILE" ]] || return 1; cat "$LABEL_FILE"; return 0 ;;
      "build -q") local a; for a in "$@"; do [[ "$a" == io.workbase.build-key=* ]] && printf '%s' "${a#*=}" >"$LABEL_FILE"; done; return 0 ;;
    esac
    return 0
  }
  wb_lock_needed() { [[ "$1" == wiki-front-dist ]]; }
  wb_input_available() { return 1; }
  _wb_build_web workbase-web:t wiki >/dev/null 2>&1; rc=$?
  [[ $rc == 1 ]] && ! grep -q '^build' "$DCALLS" && ok "화면 dist 없음 → 빌드 안 하고 실패(기존 이미지 재사용 안 함)" || bad "화면 누락 (rc=$rc)"
  printf 'stale-key' >"$LABEL_FILE"
  _wb_build_web workbase-web:t wiki >/dev/null 2>&1; rc=$?
  [[ $rc == 1 ]] && ok "기존 이미지가 있어도 화면 dist 없음 → 실패" || bad "기존 이미지로 화면 누락 통과 (rc=$rc)"
  : >"$LABEL_FILE"; : >"$DCALLS"
  WB_ALLOW_MISSING_UI=1 _wb_build_web workbase-web:t wiki >/dev/null 2>&1; rc=$?
  [[ $rc == 0 ]] && grep -q 'io.workbase.missing-ui=wiki-front-dist' "$DCALLS" && ok "--allow-missing-ui → 빌드 + missing-ui 라벨" || bad "allow-missing-ui (rc=$rc)"
  : >"$DCALLS"
  WB_ALLOW_MISSING_UI=1 _wb_build_web workbase-web:t wiki >/dev/null 2>&1
  ! grep -q '^build' "$DCALLS" && ok "입력 같음 → 재사용" || bad "입력 같은데 다시 빌드"
  wb_input_available() { return 0; }
  : >"$DCALLS"
  _wb_build_web workbase-web:t wiki >/dev/null 2>&1; rc=$?
  [[ $rc == 0 ]] && grep -q '^build' "$DCALLS" && ok "입력(dist) 바뀜 → 다시 빌드" || bad "입력 바뀌었는데 재사용 (rc=$rc)"
  # 반복 중간 실패가 다음 성공에 덮이지 않는다(web 실패 + keycloak 성공 → 1)
  _wb_build_web() { return 1; }
  _wb_build_keycloak() { return 0; }
  _wb_build_simple() { return 0; }
  wb_lock_needed() { return 0; }
  wb_images_build >/dev/null 2>&1; expect_rc "web 빌드 실패 + keycloak 성공 → 전체 실패" 1 $?
  _wb_build_web() { return 0; }
  wb_images_build >/dev/null 2>&1; expect_rc "전부 성공 → 성공" 0 $?
  printf '%s' "$pass $fail" >"${WORK}/sub.counts"
)
read -r pass fail <"${WORK}/sub.counts"

echo "== P2-01 전달 헤더 =="
PH="${WB_HOME}/images/web/conf/snippets/proxy-headers.conf"
if grep -rq "proxy_add_x_forwarded_for" "${WB_HOME}/images/web/conf"; then
  bad "클라이언트가 보낸 X-Forwarded-For를 이어 붙임"
else
  ok "X-Forwarded-For를 이어 붙이지 않음"
fi
for h in 'X-Forwarded-For $remote_addr' 'Forwarded ""' 'X-Forwarded-Port ""' 'X-Real-IP $remote_addr'; do
  grep -qF "proxy_set_header ${h};" "$PH" && ok "proxy_set_header ${h}" || bad "proxy_set_header ${h} 없음"
done

echo "== P3-02 베이스 이미지 기본값 없음 =="
if grep -nE '^ARG [A-Z_]+=.*(docker\.io|quay\.io|ghcr\.io|/)' "${WB_HOME}"/images/*/Dockerfile; then
  bad "Dockerfile ARG 기본값에 이미지 참조가 있음"
else
  ok "Dockerfile ARG에 이미지 기본값 없음(versions.lock이 정본)"
fi

echo "== P3-03 설정 검증 =="
for kv in HTTP_PORT=70000 KC_REALM=master WORKBASE_SUBNET=172.300.1.0/24 ADMIN_ALLOW_CIDRS=192.0.2.0/40; do
  wb_schema_check_value "${kv%%=*}" "${kv#*=}"; expect_rc "거부: ${kv}" 1 $?
done
# compose가 읽는 키는 스키마·파생·고급 튜닝 목록 중 하나에 있어야 한다
missing=""
for v in $(grep -ohE '\$\{[A-Z][A-Z0-9_]*' "${WB_HOME}"/compose/*.yml "${WB_HOME}"/compose/options/*.yml | sed 's/\${//' | sort -u); do
  [[ -n "${WB_SCHEMA_KIND[$v]:-}" ]] && continue
  [[ "$v" =~ _IMAGE$|_MEM_LIMIT$|^HEALTH_URL_ ]] && continue
  grep -qE "printf '${v}=" "${WB_HOME}/lib/products.sh" && continue
  grep -qE "^# .*\\b${v}\\b" "${WB_HOME}/.env.example" && continue
  missing+=" $v"
done
[[ -z "$missing" ]] && ok "compose 보간 키가 모두 스키마·파생·문서화 목록에 있음" || bad "스키마 밖 compose 키:${missing}"

echo "test-cli: pass=${pass} fail=${fail}"
[[ $fail -eq 0 ]]
