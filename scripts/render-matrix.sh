#!/usr/bin/env bash
# scripts/render-matrix.sh — 리포 유지용(사용자 명령 아님). 제품·옵션 조합마다 설정을 임시로 만들어
# `docker compose config` 렌더 + 단언(scripts/assert-render.py)을 돌린다. CI(ci.yml)와 로컬이 같은 스크립트를 쓴다.
# 이미지를 받지 않고 컨테이너를 띄우지 않는다. 비밀값은 임시 디렉터리에만 생기고 끝나면 지운다.
#
# 사용: scripts/render-matrix.sh [조합…]   조합 형식: "<제품>|<search>|<mail>|<obs>|<docs>|<tls>[|KEY=VAL;KEY=VAL]"
set -Eeuo pipefail

WB_HOME="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export WB_HOME
PY=""
for c in python3 python; do
  # Windows의 python3 별칭(스토어 안내 스텁)은 실행되지 않으므로 실제로 돌려 본다.
  if command -v "$c" >/dev/null 2>&1 && timeout 10 "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi
done
[[ -n "$PY" ]] || { echo "python3이 필요합니다" >&2; exit 2; }

DEFAULT_MATRIX=(
  "wiki|lite|none|on|off|selfsigned"
  "alm|lite|none|off|off|provided"
  "board|lite|none|off|off|off"
  "agent|lite|none|off|off|external"
  "wiki,alm|lite|none|on|off|selfsigned"
  "wiki,board|opensearch|relay|on|on|provided"
  "alm,agent|lite|external|off|off|selfsigned"
  "wiki,alm,board,agent|lite|none|on|off|selfsigned"
  "wiki,alm,board,agent|opensearch|full|on|on|provided"
  "wiki,alm,board,agent|external|relay|off|off|external"
  "board,agent|lite|none|on|off|off"
  "wiki,alm|lite|none|off|off|selfsigned|HTTP_PORT=8080;HTTPS_PORT=8443;PLATFORM_GRPC_AUTH_MODE=enforce;WIKI_REPLICAS=1"
)
# 거부돼야 하는 조합(조합 규칙) — derive가 실패해야 통과.
REJECT_MATRIX=(
  "alm|opensearch|none|on|off|selfsigned"
  "board|lite|none|on|on|selfsigned"
  "|lite|none|on|off|selfsigned"
  "wiki,crm|lite|none|on|off|selfsigned"
)

matrix=("$@"); [[ ${#matrix[@]} -gt 0 ]] || matrix=("${DEFAULT_MATRIX[@]}")
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0 fail=0

setup_env() {
  local dir="$1" products="$2" search="$3" mail="$4" obs="$5" docs="$6" tls="$7" extra="${8:-}" kv
  export WORKBASE_CONFIG_DIR="${dir}/etc" WORKBASE_STATE_DIR="${dir}/var"
  mkdir -p "$WORKBASE_CONFIG_DIR/tls"
  (
    # shellcheck source=../lib/common.sh
    . "${WB_HOME}/lib/common.sh"
    # shellcheck source=../lib/schema.sh
    . "${WB_HOME}/lib/schema.sh"
    # shellcheck source=../lib/secrets.sh
    . "${WB_HOME}/lib/secrets.sh"
    # shellcheck source=../lib/images.sh
    . "${WB_HOME}/lib/images.sh"
    # shellcheck source=../lib/products.sh
    . "${WB_HOME}/lib/products.sh"
    # shellcheck source=../lib/keycloak.sh
    . "${WB_HOME}/lib/keycloak.sh"
    wb_schema_load; wb_lock_load
    cp "${WB_HOME}/.env.example" "$WB_CONFIG_FILE"
    wb_env_set "$WB_CONFIG_FILE" WORKBASE_DOMAIN work.example.test
    wb_env_set "$WB_CONFIG_FILE" WORKBASE_PRODUCTS "$products"
    wb_env_set "$WB_CONFIG_FILE" SEARCH_MODE "$search"
    wb_env_set "$WB_CONFIG_FILE" MAIL_MODE "$mail"
    wb_env_set "$WB_CONFIG_FILE" OBSERVABILITY "$obs"
    wb_env_set "$WB_CONFIG_FILE" DOCS "$docs"
    wb_env_set "$WB_CONFIG_FILE" TLS_MODE "$tls"
    [[ "$search" == external ]] && wb_env_set "$WB_CONFIG_FILE" OPENSEARCH_URI http://search.example.test:9200
    [[ "$tls" == external ]] && wb_env_set "$WB_CONFIG_FILE" TRUSTED_PROXY_CIDRS 192.0.2.0/24
    if [[ "$mail" == relay || "$mail" == full ]]; then
      wb_env_set "$WB_CONFIG_FILE" MAIL_DOMAIN example.test
      wb_env_set "$WB_CONFIG_FILE" MAIL_HOSTNAME mail.example.test
    fi
    # 7번째 필드: 추가 설정 "KEY=VAL,KEY=VAL"(포트·gRPC 모드 등 비기본값 조합)
    if [[ -n "$extra" ]]; then
      IFS=';' read -r -a _kvs <<<"$extra"
      for kv in "${_kvs[@]}"; do wb_env_set "$WB_CONFIG_FILE" "${kv%%=*}" "${kv#*=}"; done
    fi
    export WB_SECRETS_ALLOW_REGEN=1
    wb_secrets_ensure 2>/dev/null
    wb_config_validate && wb_derive && wb_realm_render
  )
}

# 렌더는 설치기와 같은 경로(lib/compose.sh wb_compose: 깨끗한 환경 + env 파일 3개)로 한다.
# 그리고 호출 셸에 적대적 값을 깔아 둔다 — 운영자 셸에 남은 변수가 렌더를 바꾸면(P1-01) 단언이 잡는다.
compose() {
  (
    export COMPOSE_PROFILES=board,mail-full,obs,docs,search COMPOSE_FILE=/nonexistent.yml COMPOSE_PROJECT_NAME=hijack
    export WEB_IMAGE=synthetic/web:evil GATEWAY_IMAGE=synthetic/gw:evil KEYCLOAK_IMAGE=synthetic/kc:evil
    export PLATFORM_GRPC_TOKEN=" " PLATFORM_GRPC_AUTH_MODE=off HTTP_PORT=8081 HTTPS_PORT=8443
    export PLATFORM_PRODUCTS=wiki,alm,board,agent SEARCH_SERVICE_URI=http://evil:1 WIKI_REPLICAS=9
    HIJACK=hijack-value
    # shellcheck disable=SC2031  # 서브셸 안에서만 쓰는 적대 값
    export HEALTH_URL_MIGRATION_SERVICE=http://evil:1 POSTGRES_PASSWORD="$HIJACK" WB_TLS_DIR=/
    # shellcheck source=../lib/common.sh
    . "${WB_HOME}/lib/common.sh"
    # shellcheck source=../lib/schema.sh
    . "${WB_HOME}/lib/schema.sh"
    # shellcheck source=../lib/images.sh
    . "${WB_HOME}/lib/images.sh"
    # shellcheck source=../lib/products.sh
    . "${WB_HOME}/lib/products.sh"
    # shellcheck source=../lib/compose.sh
    . "${WB_HOME}/lib/compose.sh"
    wb_schema_load; wb_lock_load
    if [[ "${1:-}" == --verify-model ]]; then wb_compose_verify_model; else wb_compose "$@"; fi
  )
}

for combo in "${matrix[@]}"; do
  IFS='|' read -r products search mail obs docs tls extra <<<"$combo"
  dir="${WORK}/$(printf '%s' "$combo" | tr '|,:=' '____')"
  mkdir -p "$dir"
  if ! setup_env "$dir" "$products" "$search" "$mail" "$obs" "$docs" "$tls" "${extra:-}" 2>"${dir}/setup.err"; then
    echo "FAIL  ${combo}  (설정·파생 실패)"; sed 's/^/      /' "${dir}/setup.err"; fail=$((fail + 1)); continue
  fi
  if ! compose config --quiet 2>"${dir}/render.err"; then
    echo "FAIL  ${combo}  (compose config)"; sed 's/^/      /' "${dir}/render.err"; fail=$((fail + 1)); continue
  fi
  # 설치기의 렌더 모델 대조(wb_compose_verify_model)도 같은 적대 환경에서 통과해야 한다.
  if ! compose --verify-model >"${dir}/verify.err" 2>&1; then
    echo "FAIL  ${combo}  (wb_compose_verify_model)"; sed 's/^/      /' "${dir}/verify.err"; fail=$((fail + 1)); continue
  fi
  compose config --format json >"${dir}/model.json" 2>/dev/null
  compose config --services >"${dir}/services.txt" 2>/dev/null
  if "$PY" "${WB_HOME}/scripts/assert-render.py" "${dir}/model.json" "${dir}/services.txt" \
       "$products" "$search" "$mail" "$obs" "$docs" "$tls" "${WORKBASE_STATE_DIR}/run/derived.env" "${WB_HOME}/versions.lock" \
       "${WORKBASE_CONFIG_DIR}/secrets.env" "${WORKBASE_CONFIG_DIR}/workbase.env" >"${dir}/assert.out" 2>&1; then
    echo "PASS  ${combo}  ($(wc -l <"${dir}/services.txt" | tr -d ' ') services)"; pass=$((pass + 1))
  else
    echo "FAIL  ${combo}  (단언)"; sed 's/^/      /' "${dir}/assert.out"; fail=$((fail + 1))
  fi
done

if [[ $# -eq 0 ]]; then
  for combo in "${REJECT_MATRIX[@]}"; do
    IFS='|' read -r products search mail obs docs tls <<<"$combo"
    dir="${WORK}/reject_$(printf '%s' "$combo" | tr '|,' '__')"
    mkdir -p "$dir"
    if setup_env "$dir" "$products" "$search" "$mail" "$obs" "$docs" "$tls" >/dev/null 2>&1; then
      echo "FAIL  reject ${combo}  (거부돼야 할 조합이 통과)"; fail=$((fail + 1))
    else
      echo "PASS  reject ${combo}"; pass=$((pass + 1))
    fi
  done
fi

echo "render matrix: pass=${pass} fail=${fail}"
[[ $fail -eq 0 ]]
