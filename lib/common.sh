#!/usr/bin/env bash
# lib/common.sh — 로그·확인·경로·env 파일 도우미. 다른 lib 모듈과 install.sh·bin/workbase가 source 한다.
# 원칙: 비밀값은 출력하지 않는다(wb_mask), 실패는 숨기지 않는다(set -Eeuo pipefail은 호출자가 켠다).

# ── 경로 ─────────────────────────────────────────────────────────────
# WB_HOME: 릴리스 파일 루트(이 리포 스냅샷). 호출자가 먼저 정한다.
# 설정·상태 위치는 env로 바꿀 수 있다 — CI 렌더 검증과 비 root 시험용(운영은 기본값).
: "${WB_HOME:?WB_HOME이 정해지지 않았다}"
WB_CONFIG_DIR="${WORKBASE_CONFIG_DIR:-/etc/workbase}"
WB_STATE_DIR="${WORKBASE_STATE_DIR:-/var/lib/workbase}"
WB_RUN_DIR="${WB_STATE_DIR}/run"
WB_CONFIG_FILE="${WB_CONFIG_DIR}/workbase.env"
WB_SECRETS_FILE="${WB_CONFIG_DIR}/secrets.env"
WB_DERIVED_FILE="${WB_RUN_DIR}/derived.env"
# shellcheck disable=SC2034  # 다른 lib 모듈이 쓴다
WB_TLS_DIR="${WB_CONFIG_DIR}/tls"
# shellcheck disable=SC2034
WB_PROJECT="workbase"
WB_ASSUME_YES="${WB_ASSUME_YES:-0}"
WB_NON_INTERACTIVE="${WB_NON_INTERACTIVE:-0}"

# ── 로그 ─────────────────────────────────────────────────────────────
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
  _c_red=$'\033[31m' _c_yel=$'\033[33m' _c_grn=$'\033[32m' _c_dim=$'\033[2m' _c_off=$'\033[0m'
else
  _c_red='' _c_yel='' _c_grn='' _c_dim='' _c_off=''
fi
wb_info() { printf '%s\n' "$*" >&2; }
wb_ok()   { printf '%s[ok]%s %s\n' "$_c_grn" "$_c_off" "$*" >&2; }
wb_warn() { printf '%s[경고]%s %s\n' "$_c_yel" "$_c_off" "$*" >&2; }
wb_err()  { printf '%s[오류]%s %s\n' "$_c_red" "$_c_off" "$*" >&2; }
wb_dim()  { printf '%s%s%s\n' "$_c_dim" "$*" "$_c_off" >&2; }
wb_die()  { wb_err "$*"; exit 1; }
wb_step() { printf '\n%s==>%s %s\n' "$_c_grn" "$_c_off" "$*" >&2; }

# 아직 구현하지 않은 명령 — 성공처럼 보이면 안 된다(종료 코드 3).
wb_not_yet() {
  local what="$1" milestone="$2"
  wb_err "'${what}'은(는) 아직 지원하지 않습니다(${milestone} 예정). 아무것도 바꾸지 않았습니다."
  exit 3
}

wb_mask() {
  local v="$1"
  if [[ -z "$v" ]]; then printf '(비어 있음)'; else printf '****(%d자)' "${#v}"; fi
}

# ── 확인 프롬프트 ────────────────────────────────────────────────────
wb_confirm() {
  local prompt="$1" ans
  if [[ "$WB_ASSUME_YES" == 1 ]]; then return 0; fi
  if [[ "$WB_NON_INTERACTIVE" == 1 ]]; then
    wb_err "확인이 필요한 단계입니다: ${prompt} — 비대화형에서는 --yes로 명시하세요."
    return 1
  fi
  read -r -p "${prompt} [y/N] " ans </dev/tty || return 1
  [[ "$ans" == y || "$ans" == Y || "$ans" == yes ]]
}

# wb_ask <변수명> <질문> [기본값] — 대화형 입력. 비대화형이면 호출하지 않는다.
wb_ask() {
  local __var="$1" prompt="$2" def="${3:-}" ans
  if [[ -n "$def" ]]; then prompt="${prompt} [${def}]"; fi
  read -r -p "${prompt}: " ans </dev/tty || wb_die "입력을 읽지 못했습니다"
  [[ -z "$ans" ]] && ans="$def"
  printf -v "$__var" '%s' "$ans"
}

wb_require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || wb_die "필요한 명령이 없습니다: ${c}"
  done
}

# ── env 파일 ────────────────────────────────────────────────────────
# 형식: KEY=VALUE(따옴표 없음, 한 줄). docker compose --env-file 과 같은 해석을 전제로 값에 따옴표·공백을 쓰지 않는다.
wb_env_get() {
  local file="$1" key="$2" line
  [[ -f "$file" ]] || return 0
  line="$(grep -E "^${key}=" "$file" | tail -n 1 || true)"
  printf '%s' "${line#*=}"
}

wb_env_has() {
  local file="$1" key="$2"
  [[ -f "$file" ]] && grep -qE "^${key}=" "$file"
}

# wb_env_set <파일> <키> <값> — 있으면 그 줄을 바꾸고 없으면 끝에 붙인다. 권한은 유지한다(새 파일은 umask 077).
wb_env_set() {
  local file="$1" key="$2" val="$3" tmp
  if [[ "$val" == *$'\n'* ]]; then wb_err "${key}: 값에 줄바꿈을 넣을 수 없습니다"; return 1; fi
  # 호출부가 `|| …` 문맥이면 errexit가 꺼지므로 단계마다 실패를 돌려준다(쓰다 만 파일로 교체하지 않음).
  if [[ ! -f "$file" ]]; then (umask 077; : >"$file") || return 1; fi
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  if grep -qE "^${key}=" "$file"; then
    # 값은 ENVIRON으로 넘긴다 — awk -v는 역슬래시를 해석해 정규식 값(GATEWAY_TRUSTED_PROXIES 등)을 망가뜨린다.
    K="$key" V="$val" awk 'index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; next } { print }' "$file" >"$tmp" \
      || { rm -f "$tmp"; return 1; }
  else
    { cat "$file" >"$tmp" && printf '%s=%s\n' "$key" "$val" >>"$tmp"; } || { rm -f "$tmp"; return 1; }
  fi
  chmod --reference="$file" "$tmp" 2>/dev/null || chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

# 파일 하나를 셸 변수로 읽지 않고(평가 금지) 키만 내보낸다.
wb_env_keys() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  grep -E '^[A-Z][A-Z0-9_]*=' "$file" | cut -d= -f1
}

# 설정·비밀·파생값을 한 번에 조회(뒤 파일이 이긴다 — compose --env-file 순서와 같다).
wb_get() {
  local key="$1" v=""
  local f
  for f in "$WB_CONFIG_FILE" "$WB_SECRETS_FILE" "$WB_DERIVED_FILE"; do
    if wb_env_has "$f" "$key"; then v="$(wb_env_get "$f" "$key")"; fi
  done
  printf '%s' "$v"
}

wb_release_version() {
  awk -F= '/^release=/{print $2; exit}' "${WB_HOME}/versions.lock"
}

wb_is_root() { [[ "$(id -u)" -eq 0 ]]; }

# pid가 이 프로세스의 조상인가(잠금 상속 판정 — 환경변수만 복사해 잠금을 우회하지 못하게).
_wb_is_ancestor() {
  local p="$PPID" target="$1"
  while [[ -n "$p" && "$p" -gt 1 ]]; do
    [[ "$p" == "$target" ]] && return 0
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
  done
  return 1
}

# 한 번에 하나의 관리 명령만(P2-08) — 설정·비밀값·TLS·파생값·컨테이너를 바꾸는 명령은 전부 이 잠금 아래서 돈다.
# 설치기가 잡은 잠금은 자식 CLI(install → workbase up 등)가 이어받는다(WB_LOCK_HELD). flock이 없으면 진행하지 않는다.
wb_lock() {
  if [[ -n "${WB_LOCK_HELD:-}" ]] && { [[ "$WB_LOCK_HELD" == "$$" ]] || _wb_is_ancestor "$WB_LOCK_HELD"; }; then return 0; fi
  command -v flock >/dev/null 2>&1 || wb_die "flock이 필요합니다(util-linux)."
  mkdir -p "$WB_STATE_DIR"
  exec 9>"${WB_STATE_DIR}/.lock"
  flock -n 9 || wb_die "다른 workbase 명령(또는 install.sh)이 실행 중입니다(${WB_STATE_DIR}/.lock)."
  WB_LOCK_HELD="$$"
  export WB_LOCK_HELD
}
