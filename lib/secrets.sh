#!/usr/bin/env bash
# lib/secrets.sh — 비밀값 생성·검사. 값은 절대 출력하지 않는다.
# 재실행 안전: 이미 있는 값은 덮지 않는다(DB 비밀번호 등은 빈 볼륨 최초 초기화 때만 반영되므로 재생성하면 접속이 깨진다).

wb_gen_secret() {
  local rule="$1"
  case "$rule" in
    hex32)  openssl rand -hex 32 || return 1 ;;
    alnum24) # 24자 영숫자 — base64에서 기호를 걸러 길이를 채운다(openssl 실패 시 무한 반복하지 않게 즉시 실패)
      local s="" chunk i=0
      while [[ ${#s} -lt 24 ]]; do
        chunk="$(openssl rand -base64 48)" || return 1
        s+="$(printf '%s' "$chunk" | tr -dc 'A-Za-z0-9')"
        i=$((i + 1)); (( i < 10 )) || return 1
      done
      printf '%s' "${s:0:24}" ;;
    b64-32) local b; b="$(openssl rand -base64 32)" || return 1; printf '%s' "${b//$'\n'/}" ;;
    fixed:*) printf '%s' "${rule#fixed:}" ;;
    none)   printf '' ;;
    *) wb_die "알 수 없는 생성 규칙: ${rule}" ;;
  esac
}

# 기존 설치 데이터가 있는가(DB 볼륨). 도커를 못 부르면 "있다"로 본다(fail-closed).
_wb_existing_data() {
  local out
  out="$(wb_docker_clean volume ls -q --filter "name=^${WB_PROJECT}_db$" 2>/dev/null)" || return 0
  [[ -n "$out" ]]
}

# 빠진 비밀값만 생성해 채운다. 출력은 "생성한 키 이름"뿐.
# 유실 구분(P2-04): 생성한 키 이름을 ${WB_STATE_DIR}/secrets.keys(값 없음)에 기록한다.
#   - 기록에 있던 키가 파일에서 사라짐 → 유실. 새로 만들면 기존 DB·암호문과 어긋나므로 거부.
#   - 기록이 없는데 기존 DB 볼륨이 있음(파일·기록 동시 유실) → 거부.
#   - 기록에 없는 키(새 스키마 키) → 생성.
# 의도한 재생성만 WB_SECRETS_ALLOW_REGEN=1(install --regenerate-missing-secrets)로 허용한다.
wb_secrets_ensure() {
  local k rule v created=0 manifest="${WB_STATE_DIR}/secrets.keys" lost=() known=","
  mkdir -p "$WB_CONFIG_DIR" "$WB_STATE_DIR" || return 1
  chmod 700 "$WB_CONFIG_DIR" 2>/dev/null || true
  if [[ -f "$manifest" ]]; then known=",$(paste -sd, "$manifest"),"; fi
  if [[ "${WB_SECRETS_ALLOW_REGEN:-0}" != 1 ]]; then
    while read -r k; do
      wb_env_has "$WB_SECRETS_FILE" "$k" && continue
      if [[ "$known" == *",${k},"* ]]; then lost+=("$k")
      elif [[ ! -f "$manifest" ]] && _wb_existing_data; then lost+=("$k"); fi
    done < <(wb_schema_keys_of secret)
    if (( ${#lost[@]} > 0 )); then
      wb_err "기존 설치의 비밀값이 없습니다: ${lost[*]}"
      wb_err "  새로 만들면 기존 DB 비밀번호·Keycloak 클라이언트·저장 자격증명 암호화 키와 어긋납니다."
      wb_err "  ${WB_SECRETS_FILE}을 백업에서 복원하세요. 데이터를 버리고 새로 만드는 경우에만 --regenerate-missing-secrets."
      return 1
    fi
  fi
  # 이 함수는 `wb_secrets_ensure || exit 1`처럼 불려 errexit가 꺼진다 — 단계마다 실패를 명시적으로 돌려준다.
  if [[ ! -f "$WB_SECRETS_FILE" ]]; then
    if ! (umask 077
      printf '# workbase 비밀값 — install.sh가 생성했다. 손으로 고치지 말고 백업은 암호화해 보관한다.\n' >"$WB_SECRETS_FILE" &&
      printf '# 빈 볼륨 최초 초기화 때만 반영되는 값(DB·Keycloak·Grafana 관리자)은 바꿔도 적용되지 않는다 — 교체 절차는 docs/operations.md.\n' >>"$WB_SECRETS_FILE"); then
      wb_err "비밀값 파일을 만들지 못했습니다: ${WB_SECRETS_FILE}"; return 1
    fi
  fi
  chmod 600 "$WB_SECRETS_FILE" || { wb_err "비밀값 파일 권한을 600으로 바꾸지 못했습니다"; return 1; }
  while read -r k; do
    rule="${WB_SCHEMA_DEF[$k]}"
    if wb_env_has "$WB_SECRETS_FILE" "$k"; then continue; fi
    v="$(wb_gen_secret "$rule")" || { wb_err "비밀값 생성 실패: ${k}"; return 1; }
    if [[ "$rule" != none && -z "$v" ]]; then wb_err "비밀값 생성 결과가 비었습니다: ${k}(openssl 확인)"; return 1; fi
    wb_env_set "$WB_SECRETS_FILE" "$k" "$v" || { wb_err "비밀값을 쓰지 못했습니다: ${k}"; return 1; }
    [[ "$(wb_env_get "$WB_SECRETS_FILE" "$k")" == "$v" ]] || { wb_err "비밀값을 쓴 뒤 다시 읽은 값이 다릅니다: ${k}"; return 1; }
    [[ "$rule" != none ]] && created=$((created + 1))
  done < <(wb_schema_keys_of secret)
  chmod 600 "$WB_SECRETS_FILE" || { wb_err "비밀값 파일 권한을 600으로 바꾸지 못했습니다"; return 1; }
  # 기록은 실제 파일에 있는 키로만 — 모든 스키마 키가 들어간 뒤에 쓴다.
  while read -r k; do
    wb_env_has "$WB_SECRETS_FILE" "$k" || { wb_err "비밀값 키가 빠졌습니다: ${k}"; return 1; }
  done < <(wb_schema_keys_of secret)
  if ! { wb_env_keys "$WB_SECRETS_FILE" >"${manifest}.tmp" && mv -f "${manifest}.tmp" "$manifest"; }; then
    rm -f "${manifest}.tmp"; wb_err "비밀값 기록(${manifest})을 쓰지 못했습니다"; return 1
  fi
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
