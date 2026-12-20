#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2034,SC2317,SC2013,SC2030,SC2031
# (시험 파일: ok/bad는 항상 0을 돌려 A && B || C가 안전, 작은따옴표 문자열은 컨테이너 안 스크립트, 모의 함수는 간접 호출, 서브셸 안 변수 변경은 의도적 격리)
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
if grep -nE 'wb_compose_check[[:space:]]*&&' "${WB_HOME}/install.sh" "${WB_HOME}/bin/workbase" | grep -vE ':[0-9]+:[[:space:]]*(if|elif)[[:space:]]' >/dev/null; then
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

echo "== 2차 재검증 =="
# R2-P1① CI가 직접 실행하는 스크립트는 실행 비트가 커밋돼 있어야 한다
if command -v git >/dev/null 2>&1 && git -C "$WB_HOME" rev-parse >/dev/null 2>&1; then
  modes="$(git -C "$WB_HOME" ls-files -s -- install.sh bin/workbase 'scripts/*.sh' scripts/assert-render.py | awk '$1 != "100755" {print $4}')"
  [[ -z "$modes" ]] && ok "실행 비트(인덱스 100755): install·bin·scripts" || bad "실행 비트 없음: ${modes}"
else
  nx=""; for f in "$WB_HOME"/install.sh "$WB_HOME"/bin/workbase "$WB_HOME"/scripts/*.sh; do [[ -x "$f" ]] || nx+=" ${f##*/}"; done
  [[ -z "$nx" ]] && ok "실행 비트(-x): install·bin·scripts" || bad "실행 비트 없음:${nx}"
fi
grep -nE 'run: scripts/[a-z-]+\.sh|\$\(scripts/[a-z-]+\.sh' "${WB_HOME}/.github/workflows/"*.yml | sed -E 's/.*(scripts\/[a-z-]+\.sh).*/\1/' | sort -u >"${WORK}/ci-scripts"
nx=""; while read -r f; do
  if command -v git >/dev/null 2>&1 && git -C "$WB_HOME" rev-parse >/dev/null 2>&1; then
    [[ "$(git -C "$WB_HOME" ls-files -s -- "$f" | awk '{print $1}')" == 100755 ]] || nx+=" $f"
  else [[ -x "${WB_HOME}/$f" ]] || nx+=" $f"; fi
done <"${WORK}/ci-scripts"
[[ -z "$nx" ]] && ok "CI가 직접 부르는 스크립트 $(wc -l <"${WORK}/ci-scripts" | tr -d ' ')개 모두 실행 가능" || bad "CI 스크립트 실행 비트 없음:${nx}"

# R2-P1② --force 빌드 뒤 지문 확인은 강제 플래그와 무관
(
  LABEL_FILE="${WORK}/label2"; : >"$LABEL_FILE"; DCALLS="${WORK}/docker2.calls"; : >"$DCALLS"
  docker() {
    printf '%s\n' "$*" >>"$DCALLS"
    case "$1 $2" in
      "image inspect") [[ -s "$LABEL_FILE" ]] || return 1; cat "$LABEL_FILE"; return 0 ;;
      "build -q") local a; for a in "$@"; do [[ "$a" == io.workbase.build-key=* ]] && printf '%s' "${a#*=}" >"$LABEL_FILE"; done; return 0 ;;
    esac
  }
  wb_lock_needed() { [[ "$1" == wiki-front-dist ]]; }
  wb_input_available() { return 0; }
  _wb_build_web workbase-web:t wiki >/dev/null 2>&1
  : >"$DCALLS"
  WB_FORCE_BUILD=1 _wb_build_web workbase-web:t wiki >/dev/null 2>&1; rc=$?
  [[ $rc == 0 ]] && grep -q '^build' "$DCALLS" && ok "--force: 입력 같아도 다시 빌드하고 성공" || bad "--force 빌드 (rc=$rc)"
  printf '%s' "$pass $fail" >"${WORK}/sub.counts"
)
read -r pass fail <"${WORK}/sub.counts"

# R2-P1③ 옛 selfsigned 배치(tls/ 안 ca.key·server.crt·임시 파일) 이전
if command -v openssl >/dev/null 2>&1 && [[ -s "${WB_TLS_DIR}/fullchain.pem" ]]; then
  openssl x509 -in "${WB_TLS_DIR}/fullchain.pem" -out "${WB_TLS_DIR}/server.crt" 2>/dev/null
  cp "${WB_CA_DIR}/ca.key" "${WB_TLS_DIR}/ca.key"
  : >"${WB_TLS_DIR}/server.csr"; : >"${WB_TLS_DIR}/server.ext"; echo 01 >"${WB_TLS_DIR}/ca.srl"
  wb_tls_check >/dev/null 2>&1; rc=$?
  left="$(for f in "$WB_TLS_DIR"/*; do [[ -e "$f" ]] && printf '%s\n' "${f##*/}"; done | sort | paste -sd' ' -)"
  [[ $rc == 0 && "$left" == "ca.crt fullchain.pem privkey.pem" ]] && ok "옛 배치 → 통과, tls/에 세 파일만 남음" || bad "옛 배치 이전 (rc=$rc, 남음: ${left})"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=other" -keyout "${WORK}/o.key" -out "${WB_TLS_DIR}/server.crt" 2>/dev/null
  wb_tls_check >/dev/null 2>&1; rc=$?
  [[ $rc == 1 && -f "${WB_TLS_DIR}/server.crt" ]] && ok "리프와 다른 server.crt → 멈춤(지우지 않음)" || bad "다른 server.crt (rc=$rc)"
  rm -f "${WB_TLS_DIR}/server.crt"
else
  bad "TLS 자재 없음(앞 시험 실패)"
fi

# R2-P1④⑤ 첫 관리자 — 재실행이 기존 비밀번호 파일을 지키는가, 자격증명 조회 실패면 바꾸지 않는가
# 실제 컨테이너 스크립트를 로컬 bash에서 모의 kc로 돌린다.
KC_LOG="${WORK}/kc.log"
mock_kc() {
  case "$*" in
    "get users -r r -q email="*) echo "id1,alice" ;;
    "get users/id1/credentials"*)
      case "${MOCK_KC_CREDS:-}" in FAIL) return 1 ;; password) echo password ;; *) [[ -f "${KC_LOG}.set" ]] && echo password ;; esac ;;
    "update users/id1/reset-password"*) cat >/dev/null; echo RESET >>"$KC_LOG"; : >"${KC_LOG}.set" ;;
    "get users/id1/role-mappings/realm"*) [[ "${MOCK_KC_ROLE:-ADMIN}" == FAIL ]] && return 1; echo "${MOCK_KC_ROLE:-ADMIN}" ;;
  esac
  return 0
}
_wb_kcadm() {
  echo CALL >>"${KC_LOG}.calls"
  KC_LOG="$KC_LOG" MOCK_KC_CREDS="${MOCK_KC_CREDS:-}" MOCK_KC_ROLE="${MOCK_KC_ROLE:-}" WB_NEWPW="${WB_NEWPW:-}" \
  KCADM_REALM=r WB_ARG1="${2:-}" WB_ARG2="${3:-}" \
    bash -c "set -euo pipefail; $(declare -f mock_kc); kc() { mock_kc \"\$@\"; }; $1" </dev/null
}
reset_kc() { rm -f "$KC_LOG" "${KC_LOG}.set" "${KC_LOG}.calls"; printf 'ORIGINAL\n' >"${WORK}/admin.pw"; chmod 600 "${WORK}/admin.pw"; }
reset_kc
MOCK_KC_CREDS=password wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 0 && "$(cat "${WORK}/admin.pw")" == ORIGINAL && ! -s "$KC_LOG" ]] && ok "재실행(KEPT) → 기존 비밀번호 파일 그대로" || bad "KEPT가 파일을 바꿈 (rc=$rc, $(cat "${WORK}/admin.pw" 2>/dev/null || echo 없음))"
[[ -n "$(find "$WORK" -maxdepth 1 -name '*wb-candidate*' -print -quit)" ]] && bad "후보 비밀번호 임시 파일이 남음" || ok "후보 비밀번호 임시 파일 정리"
reset_kc
MOCK_KC_CREDS=FAIL wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && ! -s "$KC_LOG" && "$(cat "${WORK}/admin.pw")" == ORIGINAL ]] && ok "자격증명 조회 실패 → 비밀번호 안 바꾸고 실패" || bad "조회 실패에 재설정 (rc=$rc, log=$(cat "$KC_LOG" 2>/dev/null))"
reset_kc
MOCK_KC_CREDS="" wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 0 && "$(grep -c RESET "$KC_LOG")" == 1 && "$(cat "${WORK}/admin.pw")" != ORIGINAL && "$(stat -c '%a' "${WORK}/admin.pw")" == 600 ]] \
  && ok "비밀번호 없음 → 한 번 설정, 파일 갱신(600)" || bad "새 비밀번호 설정 (rc=$rc)"
reset_kc
MOCK_KC_CREDS="" MOCK_KC_ROLE=none wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && "$(cat "${WORK}/admin.pw")" != ORIGINAL ]] && ok "설정 뒤 검증 실패 → 실패하되 새 비밀번호는 전달" || bad "설정 뒤 실패 시 전달 (rc=$rc)"
# 3차: 이전 실행이 남긴 복구 파일(mv 실패 등)은 재실행이 덮거나 지우지 않는다
reset_kc; printf 'RECOVERY\n' >"${WORK}/.admin.pw.wb-candidate.prev01"
MOCK_KC_CREDS=password wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 0 && "$(cat "${WORK}/.admin.pw.wb-candidate.prev01" 2>/dev/null)" == RECOVERY ]] && ok "재실행이 이전 복구 파일을 보존" || bad "이전 복구 파일 손실 (rc=$rc)"
reset_kc; printf 'RECOVERY\n' >"${WORK}/.admin.pw.wb-candidate"
MOCK_KC_CREDS="" wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 0 && "$(cat "${WORK}/.admin.pw.wb-candidate")" == RECOVERY && "$(cat "${WORK}/admin.pw")" != RECOVERY ]] && ok "옛 형식 복구 파일도 보존, 새 비밀번호는 고유 임시 파일 경유" || bad "옛 형식 복구 파일 (rc=$rc)"
rm -f "${WORK}/.admin.pw.wb-candidate"*
# 3차: 디렉터리 대상·비밀번호 생성 실패는 Keycloak에 닿기 전에 거부
reset_kc; mkdir -p "${WORK}/pwdir"
MOCK_KC_CREDS="" wb_kc_ensure_admin alice@example.test alice "${WORK}/pwdir" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && ! -e "${KC_LOG}.calls" && -z "$(ls -A "${WORK}/pwdir")" ]] && ok "--password-file이 디렉터리 → Keycloak 호출 전 거부" || bad "디렉터리 대상 (rc=$rc)"
ln -sf "${WORK}/admin.pw" "${WORK}/pwlink"
reset_kc; MOCK_KC_CREDS="" wb_kc_ensure_admin alice@example.test alice "${WORK}/pwlink" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && ! -e "${KC_LOG}.calls" ]] && ok "--password-file이 링크 → 거부" || bad "링크 대상 (rc=$rc)"
rm -f "${WORK}/pwlink"
mkdir -p "${WORK}/nossl"; printf '#!/bin/sh\nexit 1\n' >"${WORK}/nossl/openssl"; chmod +x "${WORK}/nossl/openssl"
reset_kc; PATH="${WORK}/nossl:${PATH}" MOCK_KC_CREDS="" wb_kc_ensure_admin alice@example.test alice "${WORK}/admin.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && ! -e "${KC_LOG}.calls" && "$(cat "${WORK}/admin.pw")" == ORIGINAL ]] && ok "비밀번호 생성 실패 → Keycloak 호출 전 실패" || bad "생성 실패 전파 (rc=$rc)"
unset -f _wb_kcadm mock_kc
# shellcheck source=../lib/keycloak.sh
. "${WB_HOME}/lib/keycloak.sh"

# R2-P1⑥ gRPC 검사가 OFF면 경고 0을 인정하지 않는다(앞 절이 compose.sh를 다시 불러 모의를 지웠으므로 여기서 다시 정의)
wb_compose() {
  case "$1" in
    ps) printf '%s\n' "${MOCK_RUN:-}"; return 0 ;;
    logs) local svc="${*: -1}" var; var="MOCK_LOGS_${svc//-/_}"; printf '%s\n' "${!var:-}"; return 0 ;;
  esac
  return 0
}
MOCK_RUN=$'org-service\nwiki-backend'
MOCK_LOGS_wiki_backend='{"message":"서비스 간 gRPC 토큰 검사 모드: MONITOR"}'
MOCK_LOGS_org_service='{"message":"서비스 간 gRPC 토큰 검사 모드: OFF"}'
wb_grpc_check 0 >/dev/null 2>&1; expect_rc "org-service 검사 OFF → grpc check 거부" 1 $?
MOCK_LOGS_org_service='{"message":"서비스 간 gRPC 토큰 검사 모드: ENFORCE"}'
wb_grpc_check 0 >/dev/null 2>&1; expect_rc "ENFORCE·MONITOR → 통과" 0 $?
unset MOCK_RUN MOCK_LOGS_org_service MOCK_LOGS_wiki_backend

# R2-P2 부분 기동은 지정 서비스 + 의존 폐포만 기다린다
MOCK_CONFIG='services:
  auth-server:
    depends_on:
      db-init:
        condition: service_completed_successfully
        required: true
      keycloak:
        condition: service_healthy
    image: x
  db-init:
    depends_on:
      postgres:
        condition: service_healthy
    image: y
  keycloak:
    image: z
  postgres:
    image: p
networks:
  default: {}'
wb_compose() {
  case "$1" in
    config) printf '%s\n' "$MOCK_CONFIG"; return 0 ;;
    ps) printf '%b\n' "${MOCK_PS:-}"; return "${MOCK_PS_RC:-0}" ;;
  esac
  return 0
}
cl="$(wb_service_closure auth-server)"
for want in auth-server db-init keycloak postgres; do [[ " $cl " == *" $want "* ]] || cl="MISSING:$want $cl"; done
[[ "$cl" != MISSING* ]] && ok "의존 폐포(auth-server → db-init·keycloak·postgres)" || bad "의존 폐포: $cl"
[[ "$(wb_service_closure postgres)" == "postgres " || "$(wb_service_closure postgres)" == postgres* ]] && ok "의존 없는 서비스 → 자신만" || bad "postgres 폐포"
MOCK_PS="postgres|running|healthy|0"
wb_wait_healthy 0 postgres >/dev/null 2>&1; expect_rc "up postgres(나머지 정지) → postgres만 보고 준비" 0 $?
wb_check_oneshots postgres >/dev/null 2>&1; expect_rc "up postgres → 1회성 작업은 범위 밖" 0 $?
wb_wait_healthy 0 >/dev/null 2>&1; expect_rc "범위 없는 판정(전체 up·acceptance)은 그대로 전체" 1 $?
( export WB_STATE_SCOPE=postgres; wb_wait_healthy 0 ) >/dev/null 2>&1; expect_rc "상속된 WB_STATE_SCOPE=postgres가 전체 판정을 좁히지 못함" 1 $?
( export WB_STATE_SCOPE=nonexistent; wb_check_oneshots ) >/dev/null 2>&1; expect_rc "상속된 알 수 없는 scope가 1회성 판정을 건너뛰게 하지 못함" 1 $?
unset MOCK_PS

# R2-P2 doctor 화면 판정은 실행 중 web 컨테이너 이미지로, 증거 없으면 인수 실패
(
  wb_compose() { [[ "$*" == *"ps -q web"* ]] && printf '%s\n' "${MOCK_WEB_CID:-}"; return 0; }
  docker() {
    case "$1" in
      inspect) [[ "${MOCK_INSPECT:-ok}" == fail ]] && return 1; echo sha256:run ;;
      image) [[ "$*" == *"{{.Id}}"* ]] && { echo sha256:run; return 0; }
             [[ "${MOCK_LABEL_RC:-0}" != 0 ]] && return 1; printf '%s\n' "${MOCK_LABEL-none}" ;;
    esac
  }
  t() { WB_DR_FAIL=0; WB_DR_WARN=0; _dr_web_ui "$1" >/dev/null 2>&1; echo "$WB_DR_FAIL"; }
  [[ "$(MOCK_WEB_CID=c1 MOCK_LABEL=none t 1)" == 0 ]] && ok "실행 중 이미지 라벨 none → 통과" || bad "라벨 none"
  [[ "$(MOCK_WEB_CID=c1 MOCK_LABEL=wiki-front-dist t 1)" == 1 ]] && ok "실행 중 이미지 화면 누락 → 인수 실패" || bad "화면 누락"
  [[ "$(MOCK_WEB_CID='' t 1)" == 1 ]] && ok "web 컨테이너 없음 → 인수 실패" || bad "web 없음"
  [[ "$(MOCK_WEB_CID=c1 MOCK_INSPECT=fail t 1)" == 1 ]] && ok "컨테이너 조회 실패 → 인수 실패" || bad "조회 실패"
  [[ "$(MOCK_WEB_CID=c1 MOCK_LABEL='' t 1)" == 1 ]] && ok "라벨 없음 → 인수 실패" || bad "라벨 없음"
  [[ "$(MOCK_WEB_CID=c1 MOCK_LABEL_RC=1 t 1)" == 1 ]] && ok "이미지 조회 실패 → 인수 실패" || bad "이미지 조회 실패"
  printf '%s' "$pass $fail" >"${WORK}/sub.counts"
)
read -r pass fail <"${WORK}/sub.counts"

# R2-P2 프록시 값을 프로세스 인수로 옮기지 않는다
FAKEBIN2="${WORK}/bin2"; mkdir -p "$FAKEBIN2"
printf '#!/bin/sh\necho "ARGV:$*"\nenv | grep -E "^(HTTPS_PROXY|PLATFORM_GRPC_TOKEN)=" || true\n' >"${FAKEBIN2}/docker"; chmod +x "${FAKEBIN2}/docker"
out="$(PATH="${FAKEBIN2}:${PATH}" HTTPS_PROXY='http://u:pw-in-proxy@proxy.example.test:3128' PLATFORM_GRPC_TOKEN=x wb_docker_clean ps)"
[[ "$out" == *"ARGV:ps"* && "$out" == *"HTTPS_PROXY=http://u:pw-in-proxy@"* && "$out" != *PLATFORM_GRPC_TOKEN* ]] \
  && ok "프록시는 환경으로만 전달, 그 밖 변수는 제거" || bad "프록시·환경 정리: $out"
if sed -n '/^wb_docker_clean/,/^}/p' "${WB_HOME}/lib/compose.sh" | grep -qE '^[^#]*env -i'; then bad "wb_docker_clean이 env -i 인수로 값을 넘김"; else ok "wb_docker_clean에 env -i 인수 없음"; fi

# R2-P2 비밀값 생성·기록 실패 전파
(
  cp "$WB_SECRETS_FILE" "${WORK}/s.bak"; cp "${WB_STATE_DIR}/secrets.keys" "${WORK}/k.bak"
  sed -i '/^DOCS_IMPORT_TOKEN=/d' "$WB_SECRETS_FILE"; sed -i '/^DOCS_IMPORT_TOKEN$/d' "${WB_STATE_DIR}/secrets.keys"
  wb_env_set() { return 1; }
  wb_secrets_ensure >/dev/null 2>&1; rc=$?
  [[ $rc == 1 ]] && ! grep -qx DOCS_IMPORT_TOKEN "${WB_STATE_DIR}/secrets.keys" && ok "비밀값 쓰기 실패 → 실패, 기록에 넣지 않음" || bad "쓰기 실패 전파 (rc=$rc)"
  unset -f wb_env_set
  # shellcheck source=../lib/common.sh
  . "${WB_HOME}/lib/common.sh"
  printf '#!/bin/sh\nexit 1\n' >"${FAKEBIN2}/openssl"; chmod +x "${FAKEBIN2}/openssl"
  PATH="${FAKEBIN2}:${PATH}" timeout 10 bash -c ". '${WB_HOME}/lib/common.sh'; . '${WB_HOME}/lib/secrets.sh'; wb_gen_secret alnum24" >/dev/null 2>&1; rc=$?
  [[ $rc == 1 ]] && ok "openssl 실패 → 생성 즉시 실패(무한 반복 없음)" || bad "openssl 실패 (rc=$rc)"
  PATH="${FAKEBIN2}:${PATH}" wb_secrets_ensure >/dev/null 2>&1; rc=$?
  [[ $rc == 1 ]] && ok "openssl 실패 → wb_secrets_ensure 실패" || bad "openssl 실패 전파 (rc=$rc)"
  rm -f "${FAKEBIN2}/openssl"
  cp "${WORK}/s.bak" "$WB_SECRETS_FILE"; cp "${WORK}/k.bak" "${WB_STATE_DIR}/secrets.keys"
  printf '%s' "$pass $fail" >"${WORK}/sub.counts"
)
read -r pass fail <"${WORK}/sub.counts"

# R2-P2 bin/workbase — 첫 관리자 지정 실패 시 실행 중 org-service도 이전 값으로, grpc status/check 잠금
(
  # shellcheck source=../bin/workbase
  . "${WB_HOME}/bin/workbase"
  set +e +o pipefail
  UPS="${WORK}/ups"; : >"$UPS"
  need_root() { :; }; wb_lock() { :; }; wb_prepare() { :; }; wb_derive() { :; }; wb_compose_check() { :; }
  wb_bootstrap_target_id() { echo 77; }
  wb_compose() { [[ "$1" == up ]] && echo "up:$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_BOOTSTRAP_ADMIN_ID)" >>"$UPS"; return 0; }
  n_wait=0
  wb_wait_healthy() { n_wait=$((n_wait + 1)); [[ $n_wait -gt 1 ]]; }   # 첫 대기(새 값) 실패, 되돌린 뒤 성공
  wb_env_set "$WB_CONFIG_FILE" PLATFORM_BOOTSTRAP_ADMIN_ID 5
  ( cmd_admin bootstrap --email a@example.test ) >"${WORK}/boot.out" 2>&1; rc=$?
  [[ $rc == 1 && "$(paste -sd, "$UPS")" == "up:77,up:5" && "$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_BOOTSTRAP_ADMIN_ID)" == 5 ]] \
    && ok "부트스트랩 대기 실패 → 설정·실행 중 org-service 모두 이전 값(5)으로" || bad "부트스트랩 되돌림 (rc=$rc ups=$(paste -sd, "$UPS"))"
  grep -q '기록됐을 수 있습니다' "${WORK}/boot.out" && ok "이미 기동했을 때 DB 부여 가능성을 따로 알림" || bad "DB 변경 구분 안내 없음"
  # 3차: compose up 자체가 비정상 종료(옛 컨테이너가 지워졌을 수 있음) → 이전 값으로 다시 띄움
  : >"$UPS"; n_up=0
  wb_compose() { [[ "$1" == up ]] || return 0; n_up=$((n_up + 1)); echo "up:$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_BOOTSTRAP_ADMIN_ID)" >>"$UPS"; [[ $n_up -gt 1 ]]; }
  wb_wait_healthy() { return 0; }
  ( cmd_admin bootstrap --email a@example.test ) >"${WORK}/boot.out" 2>&1; rc=$?
  [[ $rc == 1 && "$(paste -sd, "$UPS")" == "up:77,up:5" ]] && ! grep -q '바뀌지 않았습니다' "${WORK}/boot.out" \
    && ok "재생성 시도 실패 → 이전 값으로 재생성, '변경 없음'이라 하지 않음" || bad "재생성 시도 실패 (rc=$rc ups=$(paste -sd, "$UPS"))"
  # 3차: 렌더 실패(재생성 시도 전) → 컨테이너 안 건드리고 변경 없음 안내
  : >"$UPS"; wb_compose_check() { return 1; }
  ( cmd_admin bootstrap --email a@example.test ) >"${WORK}/boot.out" 2>&1; rc=$?
  [[ $rc == 1 && ! -s "$UPS" && "$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_BOOTSTRAP_ADMIN_ID)" == 5 ]] && grep -q '시도하지 않았습니다' "${WORK}/boot.out" \
    && ok "렌더 실패 → 재생성 없음, 설정 복원, 변경 없음 안내" || bad "렌더 실패 경로 (rc=$rc)"
  wb_compose_check() { :; }
  # 3차: 설정 복원 실패 → 실패한 id로 org-service를 다시 띄우지 않음
  : >"$UPS"
  eval "$(declare -f wb_env_set | sed '1s/^wb_env_set/_orig_env_set/')"
  wb_env_set() { [[ "$2" == PLATFORM_BOOTSTRAP_ADMIN_ID && "$3" == 5 ]] && return 1; _orig_env_set "$@"; }
  wb_compose() { [[ "$1" == up ]] && echo "up:$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_BOOTSTRAP_ADMIN_ID)" >>"$UPS"; return 0; }
  n_wait=0; wb_wait_healthy() { n_wait=$((n_wait + 1)); [[ $n_wait -gt 1 ]]; }
  ( cmd_admin bootstrap --email a@example.test ) >"${WORK}/boot.out" 2>&1; rc=$?
  [[ $rc == 1 && "$(paste -sd, "$UPS")" == "up:77" ]] && grep -q '설정 되돌리기 실패' "${WORK}/boot.out" && ! grep -q '이전 값(.*)으로 다시 띄웠습니다' "${WORK}/boot.out" \
    && ok "설정 복원 실패 → 재생성·'복원' 보고 없이 실패" || bad "설정 복원 실패 경로 (rc=$rc ups=$(paste -sd, "$UPS"))"
  # 4차: 재생성을 시도한 뒤 설정 복원까지 실패해도 DB 부여 가능성·회수 안내는 빠뜨리지 않는다
  grep -q '기록됐을 수 있습니다' "${WORK}/boot.out" \
    && ok "설정 복원 실패 경로에서도 DB 부여 가능성·회수 안내" || bad "설정 복원 실패 경로에 DB 부여 안내 없음"
  for sub in status check; do
    sed -n '/^cmd_grpc/,/^}/p' "${WB_HOME}/bin/workbase" | grep -A2 -E "^    ${sub}\)" | grep -q 'wb_lock' && ok "잠금: grpc ${sub}" || bad "잠금 없음: grpc ${sub}"
  done
  printf '%s' "$pass $fail" >"${WORK}/sub.counts"
)
read -r pass fail <"${WORK}/sub.counts"

# R2-P2 재실행 시 enforce 'already'는 실효 ENFORCE 확인 필수, doctor 인수는 모드 미확인을 실패로
grep -B1 -A2 'GRPC_RESULT=already' "${WB_HOME}/install.sh" | grep -q 'wb_grpc_effective_mode org-service' && ok "install: already는 실효 ENFORCE 확인 후" || bad "install: already 확인 없음"
grep -q 'GRPC_RESULT=unverified' "${WB_HOME}/install.sh" && ok "install: 확인 못 하면 unverified(요청 시 실패)" || bad "unverified 없음"
grep -A1 'elif \[\[ "$acceptance" == 1 \]\]; then' "${WB_HOME}/lib/doctor.sh" | grep -q 'gRPC 검사 모드를 확인하지 못했습니다' && ok "doctor 인수: gRPC 모드 미확인 → 실패" || bad "doctor 모드 미확인 실패 처리 없음"

echo "test-cli: pass=${pass} fail=${fail}"
[[ $fail -eq 0 ]]
