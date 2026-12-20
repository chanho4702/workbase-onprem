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

# kcadm 호출 — master 관리자 비밀번호는 argv가 아니라 env로 넘긴다(호스트 ps에 보이지 않게).
_wb_kcadm() {
  local script="$1" cid
  cid="$(wb_compose ps -q keycloak)"
  [[ -n "$cid" ]] || wb_die "keycloak 컨테이너가 실행 중이 아닙니다."
  # docker exec -e NAME(값 없음)은 호출한 셸의 env에서 값을 가져온다 — argv에 비밀값이 실리지 않는다.
  KCADM_USER="$(wb_env_get "$WB_SECRETS_FILE" KC_ADMIN_USERNAME)" \
  KCADM_PASS="$(wb_env_get "$WB_SECRETS_FILE" KC_ADMIN_PASSWORD)" \
  WB_ARG3="${4:-}" \
    docker exec -i -e KCADM_USER -e KCADM_PASS -e WB_ARG3 -e KCADM_REALM="$(wb_env_get "$WB_CONFIG_FILE" KC_REALM)" \
      -e WB_ARG1="${2:-}" -e WB_ARG2="${3:-}" \
      "$cid" bash -c '
        set -euo pipefail
        K=/opt/keycloak/bin/kcadm.sh
        $K config credentials --config /tmp/kcadm.config --server http://127.0.0.1:8080/auth --realm master \
          --user "$KCADM_USER" --password "$KCADM_PASS" >/dev/null
        kc() { $K "$@" --config /tmp/kcadm.config; }
        '"$script"'
        rm -f /tmp/kcadm.config'
}

wb_kc_realm_exists() {
  _wb_kcadm 'kc get "realms/$KCADM_REALM" --fields realm >/dev/null'
}

# 첫 관리자 Keycloak 계정 — 있으면 건드리지 않는다(비밀번호를 다시 만들지 않는다).
# 임시 비밀번호(최초 로그인 때 변경 강제)는 호출자에게 표준출력으로만 돌려준다 — 파일·로그에 남기지 않는다.
wb_kc_create_admin() {
  local email="$1" username="${2:-}" pw
  [[ "$email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || wb_die "이메일 형식이 틀렸습니다: ${email}"
  [[ -n "$username" ]] || username="${email%%@*}"
  username="${username,,}"
  # 정책: 12자 이상·사용자명/이메일 불포함 — 20자 영숫자 + 기호 하나
  pw="$(wb_gen_secret alnum24)"; pw="${pw:0:20}-Wb"
  local out
  out="$(_wb_kcadm '
    if [ -n "$(kc get users -r "$KCADM_REALM" -q "username=$WB_ARG1" -q exact=true --fields id --format csv --noquotes)" ]; then
      echo EXISTS; exit 0
    fi
    kc create users -r "$KCADM_REALM" -s "username=$WB_ARG1" -s "email=$WB_ARG2" -s enabled=true -s emailVerified=true >/dev/null
    kc set-password -r "$KCADM_REALM" --username "$WB_ARG1" --new-password "$WB_ARG3" --temporary >/dev/null
    kc add-roles -r "$KCADM_REALM" --uusername "$WB_ARG1" --rolename ADMIN >/dev/null
    echo CREATED' "$username" "$email" "$pw")" || wb_die "Keycloak 관리자 계정을 만들지 못했습니다(keycloak 로그 확인: workbase logs keycloak)."
  case "$out" in
    *EXISTS*)  wb_warn "Keycloak 사용자 '${username}'가 이미 있습니다 — 비밀번호를 바꾸지 않았습니다."; return 2 ;;
    *CREATED*) printf '%s\t%s\n' "$username" "$pw" ;;
    *) wb_die "알 수 없는 kcadm 결과" ;;
  esac
}

# auth 사용자 id 조회 — 관리자가 한 번 로그인해야 authdb.users에 행이 생긴다.
wb_auth_user_id_by_email() {
  local email="$1"
  [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || wb_die "이메일 형식이 틀렸습니다: ${email}"
  wb_compose exec -T postgres psql -X -At -U workbase -d authdb -v ON_ERROR_STOP=1 \
    -c "SELECT id FROM users WHERE lower(email) = lower('${email}') ORDER BY id LIMIT 1"
}
