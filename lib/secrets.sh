#!/usr/bin/env bash
# lib/secrets.sh — 비밀값 생성·검사. 값은 절대 출력하지 않는다.
# 재실행 안전: 이미 있는 값은 덮지 않는다(DB 비밀번호 등은 빈 볼륨 최초 초기화 때만 반영되므로 재생성하면 접속이 깨진다).

wb_gen_secret() {
  local rule="$1"
  case "$rule" in
    hex32)  openssl rand -hex 32 ;;
    alnum24) # 24자 영숫자 — base64에서 기호를 걸러 길이를 채운다
      local s=""
      while [[ ${#s} -lt 24 ]]; do s+="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"; done
      printf '%s' "${s:0:24}" ;;
    b64-32) openssl rand -base64 32 | tr -d '\n' ;;
    fixed:*) printf '%s' "${rule#fixed:}" ;;
    none)   printf '' ;;
    *) wb_die "알 수 없는 생성 규칙: ${rule}" ;;
  esac
}

# 빠진 비밀값만 생성해 채운다. 출력은 "생성한 키 이름"뿐.
wb_secrets_ensure() {
  local k rule v created=0
  mkdir -p "$WB_CONFIG_DIR"
  chmod 700 "$WB_CONFIG_DIR" 2>/dev/null || true
  if [[ ! -f "$WB_SECRETS_FILE" ]]; then
    (umask 077
     printf '# workbase 비밀값 — install.sh가 생성했다. 손으로 고치지 말고 백업은 암호화해 보관한다.\n' >"$WB_SECRETS_FILE"
     printf '# 빈 볼륨 최초 초기화 때만 반영되는 값(DB·Keycloak·Grafana 관리자)은 바꿔도 적용되지 않는다 — 교체 절차는 docs/operations.md.\n' >>"$WB_SECRETS_FILE")
  fi
  chmod 600 "$WB_SECRETS_FILE"
  while read -r k; do
    rule="${WB_SCHEMA_DEF[$k]}"
    if wb_env_has "$WB_SECRETS_FILE" "$k"; then continue; fi
    v="$(wb_gen_secret "$rule")"
    wb_env_set "$WB_SECRETS_FILE" "$k" "$v"
    [[ "$rule" != none ]] && created=$((created + 1))
  done < <(wb_schema_keys_of secret)
  chmod 600 "$WB_SECRETS_FILE"
  if [[ $created -gt 0 ]]; then wb_ok "비밀값 ${created}개를 생성했습니다(${WB_SECRETS_FILE}, 권한 600)"; fi
}

# 비밀값 가드 — 없음·알려진 기본값/예시값·짧음·형식 위반이면 실패. 값은 출력하지 않는다.
wb_secrets_check() {
  local k v bad=0 perm
  [[ -f "$WB_SECRETS_FILE" ]] || wb_die "비밀값 파일이 없습니다: ${WB_SECRETS_FILE} (install.sh를 먼저 실행하세요)"
  perm="$(stat -c '%a' "$WB_SECRETS_FILE" 2>/dev/null || echo 600)"
  if [[ "$perm" != 600 && "$perm" != 400 ]]; then
    wb_err "비밀값 파일 권한이 ${perm}입니다 — 600이어야 합니다: chmod 600 ${WB_SECRETS_FILE}"; bad=1
  fi
  while read -r k; do
    v="$(wb_env_get "$WB_SECRETS_FILE" "$k")"
    if [[ "${WB_SCHEMA_REQ[$k]}" != y ]]; then continue; fi
    if [[ -z "$v" ]]; then wb_err "비밀값이 비어 있습니다: ${k}"; bad=1; continue; fi
    case "$v" in
      keycloak|admin|password|changeme|change-me|secret|local-dev|local-dev-secret|platform-bff-secret|platform-admin-secret|example*|CHANGE*)
        wb_err "비밀값이 알려진 기본값/예시값입니다: ${k}"; bad=1; continue ;;
    esac
    if [[ "${WB_SCHEMA_DEF[$k]}" != fixed:* && ${#v} -lt 12 ]]; then
      wb_err "비밀값이 12자보다 짧습니다: ${k}"; bad=1; continue
    fi
    if ! wb_schema_check_value "$k" "$v"; then
      wb_err "비밀값 형식이 틀렸습니다: ${k} (규칙: ${WB_SCHEMA_DEF[$k]})"; bad=1
    fi
  done < <(wb_schema_keys_of secret)
  # 분리 변수와 옛 공용 변수가 같은 값이면 분리 의미가 없다.
  local a b
  for a in AUTH_PAT_EXCHANGE_SECRET AUTH_AGENT_ADMIN_SECRET; do
    b="$(wb_env_get "$WB_SECRETS_FILE" AGENT_INTERNAL_SECRET)"
    [[ -n "$b" && "$(wb_env_get "$WB_SECRETS_FILE" "$a")" == "$b" ]] && { wb_err "${a}가 AGENT_INTERNAL_SECRET과 같습니다"; bad=1; }
  done
  return "$bad"
}
