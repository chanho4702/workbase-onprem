#!/usr/bin/env bash
# lib/compose.sh — docker compose를 항상 같은 파일·env-file·프로젝트로 부른다.
# 순서: workbase.env(사람) → secrets.env(생성) → derived.env(파생). 뒤가 이긴다 — 파생값을 사람이 덮을 수 없다.

wb_compose() {
  docker compose -p "$WB_PROJECT" \
    -f "${WB_HOME}/compose/docker-compose.yml" \
    --env-file "$WB_CONFIG_FILE" \
    --env-file "$WB_SECRETS_FILE" \
    --env-file "$WB_DERIVED_FILE" \
    "$@"
}

# 설정을 다시 읽고 검증한 뒤 파생값을 쓴다 — up·config check·doctor 전에 매번.
wb_prepare() {
  wb_schema_load
  wb_lock_load
  wb_config_validate || wb_die "설정 검증 실패: ${WB_CONFIG_FILE}"
  wb_secrets_check || wb_die "비밀값 검사 실패: ${WB_SECRETS_FILE}"
  wb_tls_check || wb_die "TLS 자재 검사 실패"
  wb_derive || wb_die "파생값 계산 실패"
  wb_realm_render
}

# 렌더 검증 — 값(비밀 포함)을 출력하지 않는다.
wb_compose_check() {
  local err
  if ! err="$(wb_compose config --quiet 2>&1)"; then
    printf '%s\n' "$err" >&2
    return 1
  fi
  [[ -n "$err" ]] && printf '%s\n' "$err" >&2
  return 0
}

# 실행 중인 서비스가 전부 healthy(헬스체크 없는 1회성은 exited 0)가 될 때까지 기다린다.
wb_wait_healthy() {
  local timeout="${1:-900}" start now line svc state health pending
  start="$(date +%s)"
  while :; do
    pending=()
    while IFS=$'\t' read -r svc state health; do
      [[ -z "$svc" ]] && continue
      case "$state" in
        running) [[ -z "$health" || "$health" == healthy ]] || pending+=("${svc}(${health})") ;;
        exited)  ;;  # 1회성(db-init·minio-init) — 실패면 의존 서비스가 뜨지 않아 아래에서 잡힌다
        *)       pending+=("${svc}(${state})") ;;
      esac
    done < <(wb_compose ps -a --format '{{.Service}}{{"\t"}}{{.State}}{{"\t"}}{{.Health}}' 2>/dev/null)
    if [[ ${#pending[@]} -eq 0 ]]; then return 0; fi
    now="$(date +%s)"
    if (( now - start > timeout )); then
      wb_err "제한 시간(${timeout}s) 안에 준비되지 않은 서비스: ${pending[*]}"
      return 1
    fi
    for line in "${pending[@]}"; do
      if [[ "$line" == *"(unhealthy)" ]]; then wb_warn "unhealthy: ${line} — 'workbase logs ${line%%(*}' 로 확인"; fi
    done
    sleep 5
  done
}

# 1회성 컨테이너가 0이 아닌 코드로 끝났으면 실패로 본다.
wb_check_oneshots() {
  local svc code bad=0
  for svc in db-init minio-init; do
    code="$(docker inspect -f '{{.State.ExitCode}}' "$(wb_compose ps -a -q "$svc" 2>/dev/null | head -n 1)" 2>/dev/null || echo "")"
    if [[ -n "$code" && "$code" != 0 ]]; then
      wb_err "${svc}가 실패했습니다(exit ${code}) — workbase logs ${svc}"; bad=1
    fi
  done
  return "$bad"
}
