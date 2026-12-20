#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016
# (시험 파일: ok/bad는 항상 0을 돌려 A && B || C가 안전, 작은따옴표 문자열은 Keycloak 컨테이너 안에서 도는 스크립트)
# scripts/test-keycloak-admin.sh — 리포 유지용 통합 시험(사용자 명령 아님). 실제 Keycloak(versions.lock의 keycloak-base)을
# start-dev로 잠깐 띄워 첫 관리자 계정 함수(wb_kc_ensure_admin·wb_bootstrap_target_id)를 검증한다. CI(ci.yml)가 돌린다.
#   P1-08: 재실행 수렴(이미 있으면 ADMIN·자격증명 보장, 비밀번호는 안 바꿈), 사용자명 충돌·불일치 거부
#   P1-05: 지정 대상은 이메일이 아니라 Keycloak subject로 authdb를 찾는다(psql은 모의 — 인수로 넘어간 sub를 대조)
# 관리자 비밀번호는 실행 때 생성해 컨테이너 env로만 넘긴다. 끝나면 컨테이너를 지운다.
set -Eeuo pipefail

WB_HOME="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export WB_HOME
WORK="$(mktemp -d)"
NAME="wb-kc-test-$$"
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
export WORKBASE_CONFIG_DIR="${WORK}/etc" WORKBASE_STATE_DIR="${WORK}/var"
mkdir -p "$WORKBASE_CONFIG_DIR" "$WORKBASE_STATE_DIR/run"

for l in common schema secrets images products keycloak compose; do
  # shellcheck source=/dev/null
  . "${WB_HOME}/lib/${l}.sh"
done
wb_schema_load; wb_lock_load
KC_REF="$(wb_lock_pinned_ref keycloak-base)"
ADMIN_PW="$(openssl rand -hex 16)"
REALM=wbtest
(umask 077; printf 'KC_ADMIN_USERNAME=tmpadmin\nKC_ADMIN_PASSWORD=%s\n' "$ADMIN_PW" >"$WB_SECRETS_FILE")
printf 'KC_REALM=%s\n' "$REALM" >"$WB_CONFIG_FILE"

echo "Keycloak 기동: ${KC_REF}"
KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PW" docker run -d --name "$NAME" \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=tmpadmin -e KC_BOOTSTRAP_ADMIN_PASSWORD \
  -e KC_HTTP_RELATIVE_PATH=/auth -e KC_HEALTH_ENABLED=true \
  "$KC_REF" start-dev >/dev/null
for _ in $(seq 1 90); do
  if docker exec "$NAME" bash -c 'exec 3<>/dev/tcp/127.0.0.1/9000 && printf "GET /auth/health/ready HTTP/1.0\r\n\r\n" >&3 && grep -q UP <&3' 2>/dev/null; then break; fi
  sleep 2
done
CID="$(docker ps -q -f "name=^${NAME}$")"
[[ -n "$CID" ]] || { echo "Keycloak 컨테이너가 없습니다"; docker logs "$NAME" 2>&1 | tail -20; exit 1; }

# 모의 wb_compose: keycloak 컨테이너 id, authdb psql(넘어온 sub를 기록하고 MOCK_PSQL을 돌려준다)
PSQL_ARGS="${WORK}/psql.args"
wb_compose() {
  case "$1" in
    ps) [[ "$*" == *keycloak* ]] && printf '%s\n' "$CID"; return 0 ;;
    exec) printf '%s\n' "$*" >"$PSQL_ARGS"; cat >/dev/null; printf '%s' "${MOCK_PSQL:-}"; return "${MOCK_PSQL_RC:-0}" ;;
  esac
  return 1
}
wb_has_tty() { return 1; }

# 시험용 realm + ADMIN 역할
_wb_kcadm '
  kc create realms -s realm="$KCADM_REALM" -s enabled=true >/dev/null
  kc create roles -r "$KCADM_REALM" -s name=ADMIN >/dev/null' || { echo "realm 준비 실패"; exit 1; }
kc_q() { _wb_kcadm "$1" "${2:-}" "${3:-}"; }
user_id() { kc_q 'kc get users -r "$KCADM_REALM" -q "username=$WB_ARG1" -q exact=true --fields id --format csv --noquotes' "$1"; }
has_admin() { kc_q 'kc get "users/$WB_ARG1/role-mappings/realm" -r "$KCADM_REALM" --fields name --format csv --noquotes' "$1" | grep -qx ADMIN; }
has_pw() { kc_q 'kc get "users/$WB_ARG1/credentials" -r "$KCADM_REALM" --fields type --format csv --noquotes' "$1" | grep -qx password; }
cred_id() { kc_q 'kc get "users/$WB_ARG1/credentials" -r "$KCADM_REALM" --fields id --format csv --noquotes' "$1"; }

set +e +o pipefail
pass=0 fail=0
ok()  { echo "PASS  $1"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1"; fail=$((fail + 1)); }

echo "== P1-08 첫 관리자 계정 수렴 =="
PWF="${WORK}/alice.pw"
wb_kc_ensure_admin alice@example.test alice "$PWF" >/dev/null 2>&1; rc=$?
AID="$(user_id alice)"
[[ $rc == 0 && -n "$AID" ]] && ok "새 계정 생성" || bad "새 계정 생성 (rc=$rc)"
[[ -s "$PWF" && "$(stat -c '%a' "$PWF")" == 600 ]] && ok "임시 비밀번호 파일 600" || bad "임시 비밀번호 파일"
has_admin "$AID" && ok "ADMIN 역할" || bad "ADMIN 역할 없음"
has_pw "$AID" && ok "비밀번호 자격증명" || bad "비밀번호 자격증명 없음"
C1="$(cred_id "$AID")"
PW_BEFORE="$(cat "$PWF")"
wb_kc_ensure_admin alice@example.test alice "$PWF" >/dev/null 2>&1; rc=$?
[[ $rc == 0 && -f "$PWF" && "$(cat "$PWF")" == "$PW_BEFORE" && "$(cred_id "$AID")" == "$C1" ]] \
  && ok "같은 --password-file로 재실행 → 파일·비밀번호 그대로(첫 로그인 전 재시도 안전)" || bad "재실행이 비밀번호 파일을 바꾸거나 지움 (rc=$rc)"
wb_kc_ensure_admin alice@example.test alice "${WORK}/alice2.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 0 && "$(cred_id "$AID")" == "$C1" && ! -e "${WORK}/alice2.pw" ]] && ok "다른 파일로 재실행 → 성공, 비밀번호 안 바꿈, 파일 안 만듦" || bad "재실행 수렴 (rc=$rc)"
wb_kc_ensure_admin alice@example.test bob "${WORK}/x.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 1 ]] && ok "같은 이메일·다른 사용자명 → 거부" || bad "사용자명 불일치 허용 (rc=$rc)"
wb_kc_ensure_admin other@example.test alice "${WORK}/y.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 1 && -z "$(kc_q 'kc get users -r "$KCADM_REALM" -q "email=$WB_ARG1" -q exact=true --fields id --format csv --noquotes' other@example.test)" ]] \
  && ok "사용자명이 다른 이메일로 이미 있음 → 거부(계정 안 만듦)" || bad "사용자명 충돌 (rc=$rc)"
# 반쯤 만들어진 계정(역할·비밀번호 없음, 비활성) → 다시 실행하면 수렴
kc_q 'kc create users -r "$KCADM_REALM" -s username=carol -s email=carol@example.test -s enabled=false >/dev/null' >/dev/null
CID_CAROL="$(user_id carol)"
wb_kc_ensure_admin carol@example.test "" "${WORK}/carol.pw" >/dev/null 2>&1; rc=$?
[[ $rc == 0 ]] && has_admin "$CID_CAROL" && has_pw "$CID_CAROL" && ok "반쯤 만든 계정 → ADMIN·비밀번호·활성으로 수렴" || bad "반쯤 만든 계정 수렴 (rc=$rc)"

echo "== P1-05 첫 관리자 지정 대상(subject 대조) =="
MOCK_PSQL="42|true" id="$(MOCK_PSQL="42|true" wb_bootstrap_target_id alice@example.test 2>/dev/null)"; rc=$?
[[ $rc == 0 && "$id" == 42 ]] && ok "Keycloak subject → auth id" || bad "subject 대조 (rc=$rc id=$id)"
grep -q -- "sub=${AID}" "$PSQL_ARGS" && ok "authdb 조회 키 = Keycloak subject(${AID:0:8}…), 이메일 아님" || bad "psql에 sub가 넘어가지 않음"
MOCK_PSQL="" wb_bootstrap_target_id alice@example.test >/dev/null 2>&1; [[ $? == 1 ]] && ok "auth 행 없음(아직 로그인 안 함) → 거부" || bad "auth 행 없음 허용"
MOCK_PSQL="7|false" wb_bootstrap_target_id alice@example.test >/dev/null 2>&1; [[ $? == 1 ]] && ok "auth 계정 비활성 → 거부" || bad "비활성 auth 허용"
MOCK_PSQL=$'7|true\n8|true' wb_bootstrap_target_id alice@example.test >/dev/null 2>&1; [[ $? == 1 ]] && ok "auth 행 2개 → 거부" || bad "중복 auth 허용"
kc_q 'kc create users -r "$KCADM_REALM" -s username=dave -s email=dave@example.test -s enabled=true >/dev/null' >/dev/null
MOCK_PSQL="9|true" wb_bootstrap_target_id dave@example.test >/dev/null 2>&1; [[ $? == 1 ]] && ok "ADMIN 역할 없는 사용자 → 거부" || bad "비관리자 지정 허용"
kc_q 'kc update "users/$WB_ARG1" -r "$KCADM_REALM" -s enabled=false >/dev/null' "$AID" >/dev/null
MOCK_PSQL="42|true" wb_bootstrap_target_id alice@example.test >/dev/null 2>&1; [[ $? == 1 ]] && ok "Keycloak 사용자 비활성 → 거부" || bad "비활성 KC 사용자 허용"
MOCK_PSQL="1|true" wb_bootstrap_target_id nobody@example.test >/dev/null 2>&1; [[ $? == 1 ]] && ok "Keycloak에 없는 이메일 → 거부" || bad "없는 이메일 허용"

echo "test-keycloak-admin: pass=${pass} fail=${fail}"
[[ $fail -eq 0 ]]
