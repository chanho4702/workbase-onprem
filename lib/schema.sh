#!/usr/bin/env bash
# shellcheck disable=SC2034  # WB_SCHEMA_* 배열은 다른 모듈이 읽는다
# lib/schema.sh — env/schema.tsv 를 읽어 기본값·검증·생성 규칙을 제공한다.
# 스키마가 설정 키의 정본이다 — 키를 늘릴 때는 schema.tsv와 .env.example, compose를 함께 고친다.

declare -gA WB_SCHEMA_KIND=() WB_SCHEMA_REQ=() WB_SCHEMA_DEF=() WB_SCHEMA_RE=() WB_SCHEMA_DESC=()
declare -ga WB_SCHEMA_KEYS=()

wb_schema_load() {
  local file="${WB_HOME}/env/schema.tsv" line key kind req def re desc
  [[ -f "$file" ]] || wb_die "스키마 파일이 없습니다: ${file}"
  WB_SCHEMA_KEYS=()
  # 탭은 IFS 공백 문자라 연속 탭(빈 열)이 하나로 합쳐진다 — 공백이 아닌 구분자(0x1F)로 바꿔 빈 열을 보존한다.
  while IFS= read -r line || [[ -n "$line" ]]; do
    IFS=$'\x1f' read -r key kind req def re desc <<<"${line//$'\t'/$'\x1f'}"
    [[ -z "$key" || "$key" == \#* ]] && continue
    WB_SCHEMA_KEYS+=("$key")
    WB_SCHEMA_KIND[$key]="$kind"
    WB_SCHEMA_REQ[$key]="$req"
    WB_SCHEMA_DEF[$key]="$def"
    WB_SCHEMA_RE[$key]="$re"
    WB_SCHEMA_DESC[$key]="$desc"
  done <"$file"
  [[ ${#WB_SCHEMA_KEYS[@]} -gt 0 ]] || wb_die "스키마가 비어 있습니다: ${file}"
}

wb_schema_keys_of() {
  local kind="$1" k
  for k in "${WB_SCHEMA_KEYS[@]}"; do
    [[ "${WB_SCHEMA_KIND[$k]}" == "$kind" ]] && printf '%s\n' "$k"
  done
  return 0
}

# wb_schema_check_value <키> <값> — 정규식이 있으면 검사. 실패면 1.
wb_schema_check_value() {
  local key="$1" val="$2" re="${WB_SCHEMA_RE[$1]:-}"
  [[ -z "$val" ]] && return 0
  if [[ -n "$re" ]] && ! [[ "$val" =~ $re ]]; then return 1; fi
  _wb_semantic_check "$key" "$val"
}

# 정규식으로 못 거르는 의미 검사(P3-03): 포트 범위·IPv4 옥텟·CIDR 길이·예약 realm.
_wb_ipv4_ok() {
  local ip="$1" o
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a _oct <<<"$ip"
  for o in "${_oct[@]}"; do (( 10#$o <= 255 )) || return 1; done
}
_wb_cidr_ok() {
  local c="$1" ip="${1%/*}" len="${1##*/}"
  [[ "$c" == */* && "$len" =~ ^[0-9]{1,3}$ ]] || return 1
  if [[ "$ip" == *:* ]]; then (( 10#$len <= 128 )); return; fi
  _wb_ipv4_ok "$ip" && (( 10#$len <= 32 ))
}
_wb_semantic_check() {
  local key="$1" val="$2" c
  case "$key" in
    *_PORT) [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val >= 1 && 10#$val <= 65535 )) ;;
    TRUSTED_PROXY_CIDRS|ADMIN_ALLOW_CIDRS)
      IFS=, read -r -a _cidrs <<<"$val"
      for c in "${_cidrs[@]}"; do _wb_cidr_ok "$c" || return 1; done ;;
    WORKBASE_SUBNET) _wb_cidr_ok "$val" ;;
    KC_REALM) [[ "$val" != master ]] ;;
    WORKBASE_DOMAIN) if [[ "$val" =~ ^[0-9.]+$ ]]; then _wb_ipv4_ok "$val"; fi ;;
    *) return 0 ;;
  esac
}

# 설정 파일(workbase.env) 검증: 필수 키 존재, 형식, 조합 규칙(products.sh)은 따로.
wb_config_validate() {
  local k v bad=0
  [[ -f "$WB_CONFIG_FILE" ]] || wb_die "설정 파일이 없습니다: ${WB_CONFIG_FILE} (install.sh를 먼저 실행하세요)"
  while read -r k; do
    v="$(wb_env_get "$WB_CONFIG_FILE" "$k")"
    if [[ -z "$v" && "${WB_SCHEMA_REQ[$k]}" == y ]]; then
      wb_err "필수 설정이 비어 있습니다: ${k} — ${WB_SCHEMA_DESC[$k]}"; bad=1; continue
    fi
    if ! wb_schema_check_value "$k" "$v"; then
      wb_err "설정 형식이 틀렸습니다: ${k}=${v} (허용: ${WB_SCHEMA_RE[$k]})"; bad=1
    fi
  done < <(wb_schema_keys_of config)
  # 서비스가 읽지 않는 키를 넣으면 조용히 무시된다 — 오타를 잡는다(메모리 상한 등 compose 통과 키는 허용).
  while read -r k; do
    [[ -n "${WB_SCHEMA_KIND[$k]:-}" ]] && continue
    case "$k" in
      *_MEM_LIMIT|PLATFORM_JAVA_OPTS|DOCKER_LOG_MAX_SIZE|DOCKER_LOG_MAX_FILE|OPENSEARCH_JAVA_OPTS|KC_JAVA_OPTS_HEAP|MINIO_API_STALE_UPLOADS_EXPIRY) ;;
      *) wb_warn "스키마에 없는 설정 키(무시됨): ${k}" ;;
    esac
  done < <(wb_env_keys "$WB_CONFIG_FILE")
  return "$bad"
}
