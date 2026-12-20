#!/usr/bin/env bash
# lib/compose.sh — docker compose를 항상 같은 파일·env-file·프로젝트·깨끗한 환경으로 부른다.
# 순서: workbase.env(사람) → secrets.env(생성) → derived.env(파생). 뒤가 이긴다 — 파생값을 사람이 덮을 수 없다.
#
# 환경 격리(P1-01): Compose 보간은 호출 셸의 환경변수를 env 파일보다 우선한다. 셸에 COMPOSE_PROFILES·WEB_IMAGE·
# PLATFORM_GRPC_TOKEN 같은 값이 남아 있으면 스위치·lock·비밀값을 조용히 덮는다. 그래서 compose는
# 도커 접속에 필요한 변수만 남긴 환경(허용 목록 밖은 unset)에서 실행하고, 렌더 결과를 기대 모델과 대조한다(wb_compose_verify_model).

# 도커 CLI가 접속·프록시에 쓰는 변수만 통과시킨다. 이 중 어느 것도 compose 파일에서 보간되지 않는다.
WB_DOCKER_ENV_KEEP=(PATH HOME USER LANG LC_ALL TERM TMPDIR XDG_RUNTIME_DIR
  DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG DOCKER_CERT_PATH DOCKER_TLS_VERIFY DOCKER_API_VERSION
  HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy)

# 깨끗한 환경에서 docker 실행. 서브셸에서 허용 목록 밖의 내보낸 변수를 지우고 exec한다 —
# 값을 `env -i NAME=값` 인수로 옮기지 않으므로 인증 프록시 URL(사용자:비밀번호) 같은 값이 프로세스 인수에 보이지 않는다.
wb_docker_clean() {
  (
    keep=" ${WB_DOCKER_ENV_KEEP[*]} "
    while IFS= read -r v; do
      [[ "$keep" == *" ${v} "* ]] || unset "$v" 2>/dev/null || true
    done < <(compgen -e)
    exec docker "$@"
  )
}

wb_compose() {
  wb_docker_clean compose -p "$WB_PROJECT" \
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

# 기대 서비스 목록: "<서비스> <레플리카> <long|oneshot>" 한 줄씩. 스위치·옵션에서만 계산한다(compose 출력을 믿지 않는다).
wb_expected_services() {
  local products search mail obs docs wr cr
  products="$(wb_products_normalize "$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_PRODUCTS)")" || return 1
  search="$(wb_env_get "$WB_CONFIG_FILE" SEARCH_MODE)"
  mail="$(wb_env_get "$WB_CONFIG_FILE" MAIL_MODE)"
  obs="$(wb_env_get "$WB_CONFIG_FILE" OBSERVABILITY)"
  docs="$(wb_env_get "$WB_CONFIG_FILE" DOCS)"
  wr="$(wb_env_get "$WB_CONFIG_FILE" WIKI_REPLICAS)"; wr="${wr:-1}"
  cr="$(wb_env_get "$WB_CONFIG_FILE" COLLABORATION_REPLICAS)"; cr="${cr:-1}"
  printf '%s 1 long\n' postgres valkey minio keycloak eureka gateway auth-server org-service web
  printf '%s 1 oneshot\n' db-init minio-init
  if wb_has_product "$products" wiki; then printf 'wiki-backend %s long\ncollaboration-service %s long\n' "$wr" "$cr"; fi
  if wb_has_product "$products" alm; then printf 'alm-backend 1 long\n'; fi
  if wb_has_product "$products" board; then printf 'board-service 1 long\n'; fi
  if wb_has_product "$products" agent; then printf 'agent-service 1 long\n'; fi
  case "$search" in
    opensearch) printf 'search-service 1 long\nopensearch 1 long\n' ;;
    external)   printf 'search-service 1 long\n' ;;
  esac
  case "$mail" in relay) printf 'mail-relay 1 long\n' ;; full) printf 'mail 1 long\n' ;; esac
  if [[ "$obs" == on ]]; then printf '%s 1 long\n' loki prometheus alloy grafana; fi
  if [[ "$docs" == on ]]; then printf 'docs-backend 1 long\n'; fi
  return 0
}

# 렌더 모델 검증 — 서비스 집합·이미지·게시 포트·gRPC 토큰/모드가 설정 파일과 같은가. 값(비밀 포함)은 출력하지 않는다.
wb_compose_verify_model() {
  local yaml services images expected bad=0 img k p allowed published want_token want_mode v n_tok=0
  expected="$(wb_expected_services | awk '{print $1}' | sort)" || return 1
  services="$(wb_compose config --services 2>/dev/null | sort)" || { wb_err "compose 서비스 목록을 읽지 못했습니다"; return 1; }
  if [[ "$services" != "$expected" ]]; then
    wb_err "렌더된 서비스 집합이 스위치와 다릅니다."
    wb_err "  기대: $(printf '%s' "$expected" | paste -sd' ' -)"
    wb_err "  렌더: $(printf '%s' "$services" | paste -sd' ' -)"
    bad=1
  fi
  # 이미지 — lock의 pull·build 참조만.
  local lock_refs=","
  for k in "${LOCK_KEYS[@]}"; do
    case "${LOCK_SRC[$k]}" in pull|build) lock_refs+="$(wb_lock_ref "$k"),";; esac
  done
  images="$(wb_compose config --images 2>/dev/null)" || { wb_err "compose 이미지 목록을 읽지 못했습니다"; return 1; }
  while read -r img; do
    [[ -z "$img" ]] && continue
    [[ "$lock_refs" == *",${img},"* ]] || { wb_err "versions.lock 밖의 이미지가 렌더됐습니다: ${img}"; bad=1; }
  done <<<"$images"
  yaml="$(wb_compose config 2>/dev/null)" || { wb_err "compose 렌더 실패"; return 1; }
  # 게시 포트
  allowed=",$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT),$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT),"
  [[ "$(wb_env_get "$WB_CONFIG_FILE" MAIL_MODE)" == full ]] && allowed+="25,465,587,993,"
  published="$(printf '%s\n' "$yaml" | grep -oE 'published: "?[0-9]+' | grep -oE '[0-9]+$' | sort -u || true)"
  for p in $published; do
    [[ "$allowed" == *",${p},"* ]] || { wb_err "허용 밖 호스트 포트가 렌더됐습니다: ${p}"; bad=1; }
  done
  [[ "$published" == *"$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT)"* ]] || { wb_err "HTTP_PORT가 렌더되지 않았습니다"; bad=1; }
  # gRPC 토큰·모드 — 렌더된 모든 PLATFORM_GRPC_TOKEN이 비밀값 파일과 같아야 한다(공백 토큰 enforce 방지).
  want_token="$(wb_env_get "$WB_SECRETS_FILE" PLATFORM_GRPC_TOKEN)"
  want_mode="$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE)"
  [[ -n "$want_token" ]] || { wb_err "PLATFORM_GRPC_TOKEN이 비어 있습니다"; bad=1; }
  while IFS= read -r v; do
    n_tok=$((n_tok + 1))
    [[ "$v" == "$want_token" ]] || { wb_err "렌더된 PLATFORM_GRPC_TOKEN이 비밀값 파일과 다릅니다(셸 환경변수 개입 의심)"; bad=1; break; }
  done < <(printf '%s\n' "$yaml" | sed -n 's/^ *PLATFORM_GRPC_TOKEN: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')
  (( n_tok > 0 )) || { wb_err "PLATFORM_GRPC_TOKEN이 렌더되지 않았습니다"; bad=1; }
  while IFS= read -r v; do
    [[ "$v" == "$want_mode" ]] || { wb_err "렌더된 PLATFORM_GRPC_AUTH_MODE(${v})가 설정(${want_mode})과 다릅니다"; bad=1; }
  done < <(printf '%s\n' "$yaml" | sed -n 's/^ *PLATFORM_GRPC_AUTH_MODE: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p')
  return "$bad"
}

# 렌더 검증 — compose 문법 + 모델 대조. 값(비밀 포함)을 출력하지 않는다.
wb_compose_check() {
  local err
  if ! err="$(wb_compose config --quiet 2>&1)"; then
    printf '%s\n' "$err" >&2
    return 1
  fi
  [[ -n "$err" ]] && printf '%s\n' "$err" >&2
  wb_compose_verify_model || return 1
  return 0
}

# 컨테이너 상태: "<서비스>\t<state>\t<health>\t<exitcode>". 조회 실패면 1(빈 목록으로 바꾸지 않는다).
wb_compose_states() {
  local out
  # 구분자는 '|' — 탭은 IFS 공백이라 빈 Health(1회성 작업) 칸이 접혀 ExitCode가 Health 자리로 밀린다.
  out="$(wb_compose ps -a --format '{{.Service}}|{{.State}}|{{.Health}}|{{.ExitCode}}' 2>&1)" || {
    wb_err "컨테이너 상태를 조회하지 못했습니다: ${out}"; return 1; }
  printf '%s\n' "$out"
}

# 상태 평가 — 0: 전부 준비, 1: 실패 확정, 2: 아직 진행 중. 결과 설명은 WB_STATE_PENDING / WB_STATE_FAILED 배열.
# 상시 서비스는 running+healthy가 레플리카 수만큼, 1회성은 exited+0만 통과. exited·dead 상시 서비스는 즉시 실패.
# only: "oneshot"이면 1회성만 본다.
# 인수: 상태표 [only(oneshot|빈 값)] [scope(공백 구분 서비스 이름)]. scope는 호출자가 명시적으로만 넘긴다 —
# 상속 환경변수를 읽지 않으므로 전체 판정(인자 없는 up·doctor --acceptance)이 우연히 부분 판정이 되지 않는다.
wb_evaluate_states() {
  local states="$1" only="${2:-}" scope="${3:-}" svc reps kind s st h ec ok done_ok
  WB_STATE_PENDING=(); WB_STATE_FAILED=()
  while read -r svc reps kind; do
    [[ -z "$svc" ]] && continue
    [[ -n "$only" && "$kind" != "$only" ]] && continue
    [[ -n "$scope" && " ${scope} " != *" ${svc} "* ]] && continue
    ok=0; done_ok=0
    local seen=0
    while IFS='|' read -r s st h ec; do
      [[ "$s" == "$svc" ]] || continue
      seen=$((seen + 1))
      if [[ "$kind" == oneshot ]]; then
        case "$st" in
          exited) if [[ "$ec" == 0 ]]; then done_ok=1; else WB_STATE_FAILED+=("${svc}(exit ${ec:-?})"); fi ;;
          dead)   WB_STATE_FAILED+=("${svc}(dead)") ;;
        esac
      else
        case "$st" in
          running)  [[ "$h" == healthy ]] && ok=$((ok + 1)) ;;
          exited|dead) WB_STATE_FAILED+=("${svc}(${st}${ec:+ exit ${ec}})") ;;
        esac
      fi
    done <<<"$states"
    if [[ "$kind" == oneshot ]]; then
      [[ $done_ok == 1 ]] || [[ " ${WB_STATE_FAILED[*]} " == *" ${svc}("* ]] || WB_STATE_PENDING+=("${svc}(미완료, 컨테이너 ${seen}개)")
    else
      (( ok >= reps )) || WB_STATE_PENDING+=("${svc}(healthy ${ok}/${reps})")
    fi
  done < <(wb_expected_services)
  if (( ${#WB_STATE_FAILED[@]} > 0 )); then return 1; fi
  if (( ${#WB_STATE_PENDING[@]} > 0 )); then return 2; fi
  return 0
}

# 기대 서비스(또는 명시한 scope)가 준비될 때까지 기다린다. 인수: 제한초 [scope]. 조회 실패·실패 확정은 즉시 1.
wb_wait_healthy() {
  local timeout="${1:-900}" scope="${2:-}" start states rc
  start="$(date +%s)"
  while :; do
    states="$(wb_compose_states)" || return 1
    rc=0; wb_evaluate_states "$states" "" "$scope" || rc=$?
    case "$rc" in
      0) return 0 ;;
      1) wb_err "실패한 서비스: ${WB_STATE_FAILED[*]} — 'workbase logs <서비스>'로 확인"; return 1 ;;
    esac
    if (( $(date +%s) - start > timeout )); then
      wb_err "제한 시간(${timeout}s) 안에 준비되지 않은 서비스: ${WB_STATE_PENDING[*]}"
      return 1
    fi
    sleep "${WB_WAIT_INTERVAL:-5}"
  done
}

# 1회성 작업(db-init·minio-init)이 exited 0으로 끝났는가(인수: [scope]). 조회 실패·컨테이너 없음·미완료도 실패.
wb_check_oneshots() {
  local scope="${1:-}" states rc=0
  states="$(wb_compose_states)" || return 1
  wb_evaluate_states "$states" oneshot "$scope" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) wb_err "1회성 작업 실패: ${WB_STATE_FAILED[*]} — workbase logs <작업>" ;;
    *) wb_err "1회성 작업이 끝나지 않았거나 컨테이너가 없습니다: ${WB_STATE_PENDING[*]}" ;;
  esac
  return 1
}

# 서비스들과 그 depends_on 전이 폐포(렌더된 compose 기준). `up <서비스>`가 실제로 띄우는 집합과 같다.
wb_service_closure() {
  local yaml graph out next s
  yaml="$(wb_compose config 2>/dev/null)" || { wb_err "compose 렌더 실패(의존 관계 계산)"; return 1; }
  # "서비스 의존" 쌍 — 정규화된 config 출력: 서비스 2칸, depends_on 4칸, 의존 대상 6칸 들여쓰기.
  graph="$(printf '%s\n' "$yaml" | awk '
    /^services:/ {in_s=1; next}
    in_s && /^[^ ]/ {in_s=0}
    in_s && /^  [A-Za-z0-9._-]+:$/ {svc=$1; sub(":","",svc); dep=0; next}
    in_s && /^    depends_on:/ {dep=1; next}
    in_s && dep && /^      [A-Za-z0-9._-]+:$/ {d=$1; sub(":","",d); print svc, d; next}
    in_s && /^    [^ ]/ {dep=0}')"
  out=" $* "
  while :; do
    next="$out"
    for s in $out; do
      while read -r a b; do [[ "$a" == "$s" && "$next" != *" ${b} "* ]] && next+="${b} "; done <<<"$graph"
    done
    [[ "$next" == "$out" ]] && break
    out="$next"
  done
  printf '%s' "${out# }"
}

# 명시한 서비스 이름이 이 설치의 활성 서비스인가(P2-09 — 비활성 프로필 서비스를 이름으로 띄우지 않는다).
wb_require_active_services() {
  local s active
  active=" $(wb_expected_services | awk '{print $1}' | paste -sd' ' -) "
  for s in "$@"; do
    [[ "$s" == -* ]] && wb_die "서비스 이름 자리에 옵션을 줄 수 없습니다: ${s}"
    [[ "$active" == *" ${s} "* ]] || wb_die "이 설치에서 활성화되지 않은 서비스입니다: ${s} (활성: ${active# })"
  done
}
