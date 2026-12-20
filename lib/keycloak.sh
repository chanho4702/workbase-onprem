#!/usr/bin/env bash
# lib/keycloak.sh — realm 렌더·kcadm 래퍼·첫 관리자.
# 로그인은 Keycloak OIDC 리다이렉트(+선택 구글)만 쓴다 — 자체 로그인 폼·ROPC를 만들지 않는다(확정 설계 결정).
# kcadm 스크립트는 컨테이너 안에서 펼쳐져야 하므로 일부러 작은따옴표로 넘긴다.
# shellcheck disable=SC2016

# realm 템플릿 → $WB_RUN_DIR/realm.json. 비밀값은 넣지 않는다 — ${OIDC_CLIENT_SECRET} 같은 자리는
# Keycloak이 import 때 컨테이너 env로 치환한다(소스 운영 realm과 같은 방식). 렌더는 realm 이름과 구글 IdP 포함 여부뿐.
wb_realm_render() {
  local realm google out="${WB_RUN_DIR}/realm.json" tmp
  realm="$(wb_env_get "$WB_CONFIG_FILE" KC_REALM)"
  google="$(wb_env_get "$WB_CONFIG_FILE" GOOGLE_CLIENT_ID)"
  mkdir -p "$WB_RUN_DIR"
  tmp="$(mktemp "${out}.XXXXXX")"
  # 템플릿의 identityProviders는 앞 쉼표 블록(`  ,"identityProviders": [` … 2칸 들여쓴 `  ]`)이라 통째로 빼도 JSON이 유지된다.
  awk -v realm="$realm" -v keep="$([[ -n "$google" ]] && echo 1 || echo 0)" '
    /^  ,"identityProviders": \[/ { if (keep == 0) { skip = 1; next } }
    skip == 1 { if ($0 ~ /^  \]$/) { skip = 0 } ; next }
    { gsub(/__WB_REALM__/, realm); print }
  ' "${WB_HOME}/config/keycloak/realm.json.tmpl" >"$tmp"
  chmod 644 "$tmp"   # 비밀값 없음 — keycloak 컨테이너(uid 1000)가 읽어야 한다
  mv -f "$tmp" "$out"
}

# kcadm 호출 — 비밀값은 argv에 싣지 않는다(P2-02).
#   master 관리자 비밀번호: KC_CLI_PASSWORD env(kcadm이 직접 읽는다) — 호스트·컨테이너 ps 어디에도 보이지 않는다.
#   docker exec -e NAME(값 없음)은 호출한 셸의 env에서 값을 가져온다 — docker 명령행에도 실리지 않는다.
#   (그래서 여기서는 env -i로 비운 wb_docker_clean이 아니라 docker를 직접 부른다 — exec는 compose 보간과 무관하다.)
#   임시 설정 파일은 trap으로 항상 지운다.
# 인수: 스크립트 [WB_ARG1] [WB_ARG2]. 새 임시 비밀번호가 필요하면 호출자가 WB_NEWPW를 env로 준다.
_wb_kcadm() {
  local script="$1" cid
  cid="$(wb_compose ps -q keycloak 2>/dev/null)" || cid=""
  [[ -n "$cid" ]] || { wb_err "keycloak 컨테이너가 실행 중이 아닙니다."; return 1; }
  KCADM_USER="$(wb_env_get "$WB_SECRETS_FILE" KC_ADMIN_USERNAME)" \
  KC_CLI_PASSWORD="$(wb_env_get "$WB_SECRETS_FILE" KC_ADMIN_PASSWORD)" \
  WB_NEWPW="${WB_NEWPW:-}" \
  KCADM_REALM="$(wb_env_get "$WB_CONFIG_FILE" KC_REALM)" \
  WB_ARG1="${2:-}" WB_ARG2="${3:-}" \
    docker exec -e KCADM_USER -e KC_CLI_PASSWORD -e WB_NEWPW -e KCADM_REALM -e WB_ARG1 -e WB_ARG2 \
      "$cid" bash -c '
        set -euo pipefail
        CFG="$(mktemp /tmp/kcadm.XXXXXX)"
        trap "rm -f \"$CFG\" \"$CFG.log\"" EXIT
        K=/opt/keycloak/bin/kcadm.sh
        # 로그인 안내("Logging into …")는 성공 때 숨기고, 실패 때만 보인다.
        if ! $K config credentials --config "$CFG" --server http://127.0.0.1:8080/auth --realm master --user "$KCADM_USER" >"$CFG.log" 2>&1; then
          cat "$CFG.log" >&2; rm -f "$CFG.log"; exit 1
        fi
        rm -f "$CFG.log"
        kc() { $K "$@" --config "$CFG"; }
        '"$script" </dev/null
}

wb_kc_realm_exists() {
  _wb_kcadm 'kc get "realms/$KCADM_REALM" --fields realm >/dev/null'
}

# 제어 터미널이 실제로 있는가 — /dev/tty를 열 수 있어야 한다(쓰기 권한 비트만으로는 판정하지 않는다).
wb_has_tty() { { : >/dev/tty; } 2>/dev/null; }

# 임시 비밀번호 파일을 먼저 안전하게 쓴다(같은 디렉터리 임시 파일 → 600 → 교체). 기존 파일 권한을 물려받지 않는다.
_wb_write_secret_file() {
  local path="$1" val="$2" dir tmp
  dir="$(dirname "$path")"
  [[ -d "$dir" ]] || { wb_err "비밀번호 파일 디렉터리가 없습니다: ${dir}"; return 1; }
  [[ ! -d "$path" ]] || { wb_err "비밀번호 파일 경로가 디렉터리입니다: ${path}"; return 1; }
  tmp="$(umask 077; mktemp "${dir}/.wb-admin-pw.XXXXXX")" || { wb_err "비밀번호 파일을 만들 수 없습니다: ${dir}"; return 1; }
  if ! { printf '%s\n' "$val" >"$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$path"; }; then
    rm -f "$tmp"; wb_err "비밀번호 파일을 쓰지 못했습니다: ${path}"; return 1
  fi
}

# 첫 관리자 Keycloak 계정 보장(P1-06·P1-08). 재실행해도 같은 결과로 수렴한다.
#   - 이메일로 찾는다(정확 일치). 2명 이상이면 거부. 사용자명이 주어졌는데 다르면 거부.
#   - 이메일 사용자가 없는데 사용자명이 다른 이메일로 이미 있으면 거부.
#   - 없으면 만든다. 있든 만들었든: enabled·emailVerified, realm 역할 ADMIN을 보장한다.
#   - 비밀번호 자격증명이 없을 때만 임시 비밀번호를 설정한다(있으면 바꾸지 않는다).
#   - 끝에 ADMIN 역할과 비밀번호 자격증명을 다시 읽어 확인한다.
# 비밀번호 전달: --password-file(600, 계정 변경 전에 먼저 씀) 또는 제어 터미널. 둘 다 없으면 아무것도 바꾸지 않고 실패.
# 출력(stdout): 없음. 반환: 0 성공.
wb_kc_ensure_admin() {
  local email="$1" username="${2:-}" pwfile="${3:-}" pw out status uname stage="" kc_rc=0 pwset=0
  [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || { wb_err "이메일 형식이 틀렸습니다: ${email}"; return 1; }
  if [[ -n "$username" ]]; then
    username="${username,,}"
    [[ "$username" =~ ^[a-z0-9._-]{1,64}$ ]] || { wb_err "사용자명 형식이 틀렸습니다: ${username}"; return 1; }
  fi
  if [[ -z "$pwfile" ]] && ! wb_has_tty; then
    wb_err "임시 비밀번호를 전달할 제어 터미널이 없습니다 — --password-file <경로>를 주세요(표준출력으로는 내보내지 않습니다)."
    return 1
  fi
  # 대상 파일 검사는 Keycloak을 건드리기 전에 — 디렉터리·특수 파일·없는 디렉터리는 거부.
  if [[ -n "$pwfile" ]]; then
    if [[ -d "$pwfile" ]]; then wb_err "--password-file이 디렉터리입니다: ${pwfile}"; return 1; fi
    if [[ -e "$pwfile" && ! -f "$pwfile" ]] || [[ -L "$pwfile" ]]; then wb_err "--password-file이 일반 파일이 아닙니다(링크·장치 등): ${pwfile}"; return 1; fi
    [[ -d "$(dirname "$pwfile")" ]] || { wb_err "--password-file 디렉터리가 없습니다: $(dirname "$pwfile")"; return 1; }
  fi
  # 정책: 12자 이상·사용자명/이메일 불포함 — 20자 영숫자 + 기호 하나. 생성 실패면 Keycloak에 닿기 전에 멈춘다.
  pw="$(wb_gen_secret alnum24)" || { wb_err "임시 비밀번호를 만들지 못했습니다(openssl 확인)."; return 1; }
  [[ "$pw" =~ ^[A-Za-z0-9]{24}$ ]] || { wb_err "임시 비밀번호 생성 결과가 올바르지 않습니다(openssl 확인)."; return 1; }
  pw="${pw:0:20}-Wb"
  # 후보 비밀번호는 호출마다 고유한 임시 파일(600, 대상과 같은 디렉터리)에 먼저 쓴다 — 전달 경로를 Keycloak 변경 전에
  # 확보하되 실제로 설정됐을 때만 대상으로 옮긴다. 이전 실행이 남긴 복구 파일(mv 실패 등)은 건드리지 않는다.
  if [[ -n "$pwfile" ]]; then
    local old
    for old in "$(dirname "$pwfile")/.$(basename "$pwfile").wb-candidate"*; do
      [[ -e "$old" ]] && wb_warn "이전 실행이 남긴 임시 비밀번호 복구 파일이 있습니다(지우지 않음): ${old}"
    done
    stage="$(umask 077; mktemp "$(dirname "$pwfile")/.$(basename "$pwfile").wb-candidate.XXXXXX")" \
      || { wb_err "임시 비밀번호 파일을 만들 수 없습니다: $(dirname "$pwfile")"; return 1; }
    if ! { printf '%s\n' "$pw" >"$stage" && chmod 600 "$stage"; }; then
      rm -f "$stage"; wb_err "임시 비밀번호 파일을 쓰지 못했습니다: ${stage}"; return 1
    fi
  fi
  out="$(WB_NEWPW="$pw" _wb_kcadm '
    R="$KCADM_REALM"; EMAIL="$WB_ARG1"; WANT_USER="$WB_ARG2"
    rows="$(kc get users -r "$R" -q "email=$EMAIL" -q exact=true --fields id,username --format csv --noquotes)"
    n="$(printf "%s\n" "$rows" | grep -c . || true)"
    if [ "$n" -gt 1 ]; then echo "RESULT AMBIGUOUS -"; exit 0; fi
    if [ "$n" -eq 1 ]; then
      ID="${rows%%,*}"; UNAME="${rows#*,}"
      if [ -n "$WANT_USER" ] && [ "$WANT_USER" != "$UNAME" ]; then echo "RESULT USERNAME_MISMATCH $UNAME"; exit 0; fi
    else
      UNAME="${WANT_USER:-${EMAIL%%@*}}"; UNAME="$(printf "%s" "$UNAME" | tr "[:upper:]" "[:lower:]")"
      if [ -n "$(kc get users -r "$R" -q "username=$UNAME" -q exact=true --fields id --format csv --noquotes)" ]; then
        echo "RESULT USERNAME_TAKEN $UNAME"; exit 0
      fi
      kc create users -r "$R" -s "username=$UNAME" -s "email=$EMAIL" -s enabled=true -s emailVerified=true >/dev/null
      ID="$(kc get users -r "$R" -q "username=$UNAME" -q exact=true --fields id --format csv --noquotes)"
    fi
    kc update "users/$ID" -r "$R" -s enabled=true -s emailVerified=true >/dev/null
    kc add-roles -r "$R" --uid "$ID" --rolename ADMIN >/dev/null
    STATUS=KEPT
    # 자격증명 조회 실패는 "비밀번호 없음"이 아니다 — set -e로 여기서 중단된다(기존 비밀번호를 바꾸지 않는다).
    CREDS="$(kc get "users/$ID/credentials" -r "$R" --fields type --format csv --noquotes)"
    if ! printf "%s\n" "$CREDS" | grep -qx password; then
      printf "{\"type\":\"password\",\"value\":\"%s\",\"temporary\":true}" "$WB_NEWPW" | kc update "users/$ID/reset-password" -r "$R" -f - >/dev/null
      echo "PWSET"
      STATUS=PASSWORD_SET
    fi
    kc get "users/$ID/role-mappings/realm" -r "$R" --fields name --format csv --noquotes | grep -qx ADMIN || { echo "RESULT VERIFY_ROLE $UNAME"; exit 0; }
    kc get "users/$ID/credentials" -r "$R" --fields type --format csv --noquotes | grep -qx password || { echo "RESULT VERIFY_PASSWORD $UNAME"; exit 0; }
    echo "RESULT $STATUS $UNAME"' "$email" "$username")" || kc_rc=$?
  # 비밀번호를 실제로 설정했는지는 중간 실패와 무관하게 PWSET 줄로 판단한다(설정 뒤 검증 실패에도 전달해야 한다).
  printf '%s\n' "$out" | grep -qx PWSET && pwset=1
  out="$(printf '%s\n' "$out" | grep '^RESULT ' | tail -n 1)"
  [[ $kc_rc == 0 ]] || out=""
  status="$(printf '%s' "$out" | awk '{print $2}')"; uname="$(printf '%s' "$out" | awk '{print $3}')"
  if [[ $pwset == 1 ]]; then
    # 새 임시 비밀번호가 Keycloak에 들어갔다 — 이후 단계가 실패했어도 반드시 전달한다.
    if [[ -n "$stage" ]]; then
      # -T: 대상을 항상 파일로 본다(그 사이 디렉터리가 생겨도 안으로 옮기지 않음).
      if [[ -d "$pwfile" ]] || ! mv -fT "$stage" "$pwfile"; then
        wb_err "임시 비밀번호를 설정했지만 ${pwfile}로 옮기지 못했습니다 — 비밀번호는 ${stage}(600)에 있습니다."
        return 1
      fi
      wb_ok "Keycloak 관리자 '${uname:-?}' 임시 비밀번호를 ${pwfile}(권한 600)에 썼습니다. 확인 후 지우세요."
    else
      printf '\n  Keycloak 관리자 계정: %s\n  임시 비밀번호(한 번만 표시, 최초 로그인 때 변경): %s\n\n' "${uname:-?}" "$pw" >/dev/tty
      wb_ok "Keycloak 관리자 '${uname:-?}' 임시 비밀번호를 터미널에 표시했습니다"
    fi
    [[ "$status" == PASSWORD_SET ]] && return 0
  else
    [[ -n "$stage" ]] && rm -f "$stage"
    if [[ "$status" == KEPT ]]; then
      wb_ok "Keycloak 관리자 '${uname}'가 이미 있습니다 — ADMIN 역할을 확인했고 기존 비밀번호는 바꾸지 않았습니다${pwfile:+(기존 ${pwfile}은 그대로 둡니다)}."
      return 0
    fi
  fi
  case "$status" in
    AMBIGUOUS)         wb_err "이메일 ${email}을 쓰는 Keycloak 사용자가 여럿입니다 — 관리 콘솔에서 정리한 뒤 다시 실행하세요." ;;
    USERNAME_MISMATCH) wb_err "이메일 ${email}은 사용자 '${uname}'의 것입니다(요청한 사용자명과 다름)." ;;
    USERNAME_TAKEN)    wb_err "사용자명 '${uname}'은 다른 이메일로 이미 있습니다 — --username으로 다른 이름을 주세요." ;;
    VERIFY_ROLE|VERIFY_PASSWORD) wb_err "계정 '${uname}' 검증 실패(${status}) — 다시 실행하면 이어서 고칩니다." ;;
    *)                 wb_err "Keycloak 관리자 계정을 준비하지 못했습니다(keycloak 로그 확인: workbase logs keycloak)." ;;
  esac
  return 1
}

# 첫 관리자 지정 대상 확인(P1-05) — 이메일이 아니라 Keycloak subject로 auth 계정을 찾는다.
#   Keycloak: 이메일 정확 일치 사용자가 정확히 1명, enabled, realm 역할 ADMIN 보유 → 그 id(= 토큰 sub).
#   authdb:   keycloak_sub = 그 id인 행이 정확히 1개, enabled.
# 출력: auth 사용자 id. 확인 못 하면 1.
wb_bootstrap_target_id() {
  local email="$1" out sub rows id enabled
  [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || { wb_err "이메일 형식이 틀렸습니다: ${email}"; return 1; }
  out="$(_wb_kcadm '
    R="$KCADM_REALM"
    rows="$(kc get users -r "$R" -q "email=$WB_ARG1" -q exact=true --fields id,enabled --format csv --noquotes)"
    n="$(printf "%s\n" "$rows" | grep -c . || true)"
    [ "$n" -eq 1 ] || { echo "RESULT COUNT $n"; exit 0; }
    ID="${rows%%,*}"; EN="${rows#*,}"
    [ "$EN" = true ] || { echo "RESULT DISABLED -"; exit 0; }
    kc get "users/$ID/role-mappings/realm" -r "$R" --fields name --format csv --noquotes | grep -qx ADMIN || { echo "RESULT NOT_ADMIN -"; exit 0; }
    echo "RESULT OK $ID"' "$email")" || out=""
  out="$(printf '%s\n' "$out" | grep '^RESULT ' | tail -n 1)"
  case "$(printf '%s' "$out" | awk '{print $2}')" in
    OK) sub="$(printf '%s' "$out" | awk '{print $3}')" ;;
    COUNT) wb_err "Keycloak에서 이메일 ${email} 사용자가 정확히 1명이 아닙니다($(printf '%s' "$out" | awk '{print $3}')명)."; return 1 ;;
    DISABLED) wb_err "Keycloak 사용자 ${email}가 비활성입니다."; return 1 ;;
    NOT_ADMIN) wb_err "Keycloak 사용자 ${email}에게 realm 역할 ADMIN이 없습니다 — 먼저 'workbase admin create --email ${email}'."; return 1 ;;
    *) wb_err "Keycloak 사용자를 조회하지 못했습니다."; return 1 ;;
  esac
  [[ "$sub" =~ ^[A-Za-z0-9-]{1,64}$ ]] || { wb_err "예상하지 못한 Keycloak 사용자 id 형식"; return 1; }
  rows="$(printf "SELECT id::text || '|' || enabled::text FROM users WHERE keycloak_sub = :'sub';\n" \
    | wb_compose exec -T postgres psql -X -At -U workbase -d authdb -v ON_ERROR_STOP=1 -v "sub=${sub}" 2>&1)" \
    || { wb_err "authdb 조회 실패: ${rows}"; return 1; }
  [[ "$(printf '%s\n' "$rows" | grep -c '|')" == 1 ]] || {
    wb_err "auth 계정이 아직 없습니다 — ${email}로 먼저 한 번 로그인하세요(승인 대기 화면이 보이면 정상)."; return 1; }
  id="${rows%%|*}"; enabled="${rows#*|}"
  [[ "$enabled" == true ]] || { wb_err "auth 계정(id ${id})이 비활성입니다."; return 1; }
  [[ "$id" =~ ^[0-9]+$ ]] || { wb_err "예상하지 못한 auth id 형식"; return 1; }
  printf '%s' "$id"
}
