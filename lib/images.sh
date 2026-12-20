#!/usr/bin/env bash
# lib/images.sh — versions.lock 해석·이미지 확보(pull/build)·존재 확인.
# 규칙: compose는 이미지를 스스로 받지 않는다(up --pull never). 무엇을 받을지는 lock만 정한다.

declare -gA LOCK_SRC=() LOCK_IMG=() LOCK_TAG=() LOCK_DIGEST=() LOCK_PROF=()
declare -ga LOCK_KEYS=()

wb_lock_load() {
  local file="${WB_HOME}/versions.lock" key src img tag dig prof extra
  [[ -f "$file" ]] || wb_die "versions.lock이 없습니다: ${file}"
  LOCK_KEYS=()
  while read -r key src img tag dig prof extra; do
    [[ -z "$key" || "$key" == \#* || "$key" == *=* ]] && continue
    [[ -n "$prof" && -z "$extra" ]] || wb_die "versions.lock 형식 오류(열 6개여야 함): ${key}"
    case "$src" in pull|build|base|dist|asset) ;; *) wb_die "versions.lock: ${key} 출처가 틀렸습니다(${src})" ;; esac
    LOCK_KEYS+=("$key")
    LOCK_SRC[$key]="$src"; LOCK_IMG[$key]="$img"; LOCK_TAG[$key]="$tag"; LOCK_DIGEST[$key]="$dig"; LOCK_PROF[$key]="$prof"
  done <"$file"
}

wb_lock_var() { local k="${1//-/_}"; printf '%s_IMAGE' "${k^^}"; }
wb_lock_ref() { printf '%s:%s' "${LOCK_IMG[$1]}" "${LOCK_TAG[$1]}"; }
# digest가 있으면 태그@digest로 고정한 참조(빌드 베이스 이미지용).
wb_lock_pinned_ref() {
  if [[ "${LOCK_DIGEST[$1]}" != - ]]; then printf '%s:%s@%s' "${LOCK_IMG[$1]}" "${LOCK_TAG[$1]}" "${LOCK_DIGEST[$1]}"
  else wb_lock_ref "$1"; fi
}

# 활성 프로필(쉼표)에 비춰 이 키가 필요한가. core는 항상.
wb_lock_needed() {
  local key="$1" active=",core,${2},"
  local p
  IFS=',' read -r -a _profs <<<"${LOCK_PROF[$key]}"
  for p in "${_profs[@]}"; do
    [[ "$active" == *",${p},"* ]] && return 0
  done
  return 1
}

# derived.env에 쓸 <KEY>_IMAGE 줄 — 비활성 프로필 서비스도 compose가 보간하므로 전부 낸다.
wb_lock_image_vars() {
  local k
  for k in "${LOCK_KEYS[@]}"; do
    case "${LOCK_SRC[$k]}" in pull|build) printf '%s=%s\n' "$(wb_lock_var "$k")" "$(wb_lock_ref "$k")" ;; esac
  done
}

wb_active_profiles() { wb_env_get "$WB_DERIVED_FILE" COMPOSE_PROFILES; }

wb_images_pull() {
  local active k ref dig failed=0
  active="$(wb_active_profiles)"
  for k in "${LOCK_KEYS[@]}"; do
    [[ "${LOCK_SRC[$k]}" == pull ]] || continue
    wb_lock_needed "$k" "$active" || continue
    ref="$(wb_lock_ref "$k")"; dig="${LOCK_DIGEST[$k]}"
    if [[ "$dig" != - ]]; then
      wb_dim "pull ${LOCK_IMG[$k]}@${dig}"
      if docker pull -q "${LOCK_IMG[$k]}@${dig}" >/dev/null && docker tag "${LOCK_IMG[$k]}@${dig}" "$ref"; then continue; fi
    else
      wb_dim "pull ${ref}"
      if docker pull -q "$ref" >/dev/null; then continue; fi
    fi
    wb_err "이미지를 받지 못했습니다: ${ref}"
    if [[ "${LOCK_IMG[$k]}" == ghcr.io/chanho4702/* ]]; then
      wb_err "  → GHCR 패키지가 비공개면 익명 pull이 거부됩니다(README '알려진 제약' S1)."
    fi
    failed=1
  done
  return "$failed"
}

# dist/asset 입력을 쓸 수 있는지(TBD면 아직 없음, 아니면 manifest 확인).
wb_input_available() {
  local k="$1"
  [[ "${LOCK_TAG[$k]}" == TBD ]] && return 1
  if [[ "${LOCK_SRC[$k]}" == dist ]]; then
    docker image inspect "$(wb_lock_ref "$k")" >/dev/null 2>&1 && return 0
    docker pull -q "$(wb_lock_ref "$k")" >/dev/null 2>&1
  else
    return 0
  fi
}

# 자체 이미지 빌드(M1: 아직 발행 전이라 설치 머신에서 만든다).
# 빌드 입력(베이스 이미지·dist·테마·빌드 컨텍스트 내용·릴리스)의 지문을 라벨 io.workbase.build-key에 남기고,
# 기존 이미지의 지문이 지금 입력과 같을 때만 재사용한다(P2-07 — 화면 누락본·다른 제품 조합 이미지를 재사용하지 않는다).
# 하나라도 실패하면 1(P2-06 — 호출자가 `||`로 받아도 중간 실패가 묻히지 않게 단계마다 명시적으로 돌려준다).
wb_images_build() {
  local active k ref rc=0
  active="$(wb_active_profiles)"
  for k in "${LOCK_KEYS[@]}"; do
    [[ "${LOCK_SRC[$k]}" == build ]] || continue
    wb_lock_needed "$k" "$active" || continue
    ref="$(wb_lock_ref "$k")"
    case "$k" in
      web)        _wb_build_web "$ref" "$active" || rc=1 ;;
      keycloak)   _wb_build_keycloak "$ref" || rc=1 ;;
      opensearch) _wb_build_simple "$ref" opensearch "OPENSEARCH_IMAGE=$(wb_lock_pinned_ref opensearch-base)" || rc=1 ;;
      *) wb_err "빌드 방법을 모르는 자체 이미지: ${k}"; rc=1 ;;
    esac
  done
  return "$rc"
}

# 빌드 컨텍스트 내용 지문.
_wb_context_hash() {
  (cd "${WB_HOME}/images/$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
}

# 이미지의 지문 라벨이 key와 같은가(강제 빌드와 무관 — 빌드 뒤 확인에도 쓴다).
_wb_build_key_matches() {
  local ref="$1" key="$2" have
  have="$(docker image inspect -f '{{index .Config.Labels "io.workbase.build-key"}}' "$ref" 2>/dev/null)" || return 1
  [[ "$have" == "$key" ]]
}

# 빌드 전 재사용 판단 — 강제 빌드(--force)가 아니고 지문이 같을 때만.
_wb_build_reusable() {
  [[ "${WB_FORCE_BUILD:-0}" == 1 ]] && return 1
  _wb_build_key_matches "$1" "$2"
}

# docker build 실행 + 라벨 확인. 인수: ref 디렉터리 지문 [--build-arg …].
_wb_docker_build() {
  local ref="$1" dir="$2" key="$3"; shift 3
  wb_dim "build ${ref}"
  if ! DOCKER_BUILDKIT=1 docker build -q -t "$ref" \
      --label "io.workbase.release=$(wb_release_version)" --label "io.workbase.build-key=${key}" \
      "$@" "${WB_HOME}/images/${dir}" >/dev/null; then
    wb_err "이미지 빌드 실패: ${ref}"; return 1
  fi
  _wb_build_key_matches "$ref" "$key" || { wb_err "빌드한 이미지의 지문이 맞지 않습니다: ${ref}"; return 1; }
}

_wb_build_simple() {
  local ref="$1" dir="$2" arg="$3" key
  key="$(printf '%s|%s|%s' "$(wb_release_version)" "$arg" "$(_wb_context_hash "$dir")" | sha256sum | cut -c1-32)"
  if _wb_build_reusable "$ref" "$key"; then wb_dim "이미 있음(입력 동일): ${ref}"; return 0; fi
  _wb_docker_build "$ref" "$dir" "$key" --build-arg "$arg"
}

_wb_build_web() {
  local ref="$1" active="$2" missing=() args=() pair k stage key inputs
  args+=(--build-arg "NGINX_IMAGE=$(wb_lock_pinned_ref nginx-base)")
  inputs="nginx=$(wb_lock_pinned_ref nginx-base)"
  for pair in "wiki-front-dist:WIKI_DIST" "alm-front-dist:ALM_DIST" "myfront-dist:PORTAL_DIST"; do
    k="${pair%%:*}"; stage="${pair##*:}"
    if ! wb_lock_needed "$k" "$active"; then inputs+="|${k}=unused"; continue; fi
    if wb_input_available "$k"; then
      # 지문에는 digest까지 넣는다 — 같은 태그를 다시 발행해도 lock digest가 바뀌면 다시 빌드한다.
      args+=(--build-arg "${stage}=$(wb_lock_ref "$k")"); inputs+="|${k}=$(wb_lock_pinned_ref "$k")"
    elif [[ "$k" == myfront-dist ]]; then
      # 포털은 myFront 온프렘 모드(소스 리포 S3)가 나오기 전까지 내장 런처를 쓴다 — 마케팅 사이트를 고객 서버에 싣지 않는다.
      wb_dim "포털: 내장 앱 런처 사용(myFront 온프렘 모드 미발행)"; inputs+="|${k}=builtin"
    else
      missing+=("$k"); inputs+="|${k}=missing"
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    if [[ "${WB_ALLOW_MISSING_UI:-0}" == 1 ]]; then
      wb_warn "화면 dist 이미지가 없습니다: ${missing[*]} — 해당 경로는 '화면 미포함' 안내 페이지를 냅니다(--allow-missing-ui)."
    else
      wb_err "화면 dist 이미지를 쓸 수 없습니다: ${missing[*]}"
      wb_err "  → 프론트 dist 운반 이미지가 아직 발행되지 않았습니다(README '알려진 제약' S2). API만 시험하려면 --allow-missing-ui."
      return 1
    fi
  fi
  key="$(printf '%s|%s|%s' "$(wb_release_version)" "$inputs" "$(_wb_context_hash web)" | sha256sum | cut -c1-32)"
  if _wb_build_reusable "$ref" "$key"; then wb_dim "이미 있음(입력 동일): ${ref}"; return 0; fi
  _wb_docker_build "$ref" web "$key" --label "io.workbase.missing-ui=${missing[*]:-none}" "${args[@]}"
}

_wb_build_keycloak() {
  local ref="$1" args=() inputs key
  args+=(--build-arg "KEYCLOAK_IMAGE=$(wb_lock_pinned_ref keycloak-base)" --build-arg "FETCH_IMAGE=$(wb_lock_pinned_ref alpine-base)")
  inputs="kc=$(wb_lock_pinned_ref keycloak-base)|fetch=$(wb_lock_pinned_ref alpine-base)"
  if wb_input_available keycloak-theme; then
    args+=(--build-arg "THEME_JAR_URL=${LOCK_IMG[keycloak-theme]}" --build-arg "THEME_JAR_SHA256=${LOCK_DIGEST[keycloak-theme]#sha256:}" --build-arg "LOGIN_THEME=platform-react")
    inputs+="|theme=${LOCK_IMG[keycloak-theme]}@${LOCK_DIGEST[keycloak-theme]}"
  else
    wb_warn "로그인 테마 jar가 아직 발행되지 않았습니다(S5) — 기본 CSS 테마(platform)로 빌드합니다."
    inputs+="|theme=builtin"
  fi
  key="$(printf '%s|%s|%s' "$(wb_release_version)" "$inputs" "$(_wb_context_hash keycloak)" | sha256sum | cut -c1-32)"
  if _wb_build_reusable "$ref" "$key"; then wb_dim "이미 있음(입력 동일): ${ref}"; return 0; fi
  _wb_docker_build "$ref" keycloak "$key" "${args[@]}"
}

# 필요한 이미지가 로컬에 전부 있는가(up 직전). 없으면 받는 명령을 안내하고 실패 — 자동 pull 하지 않는다.
wb_images_verify() {
  local active k ref absent=0
  active="$(wb_active_profiles)"
  for k in "${LOCK_KEYS[@]}"; do
    case "${LOCK_SRC[$k]}" in pull|build) ;; *) continue ;; esac
    wb_lock_needed "$k" "$active" || continue
    ref="$(wb_lock_ref "$k")"
    if ! docker image inspect "$ref" >/dev/null 2>&1; then
      wb_err "이미지가 없습니다: ${ref}"; absent=1
    fi
  done
  if [[ $absent -ne 0 ]]; then
    wb_err "→ 'workbase images pull' 과 'workbase images build' 로 확보한 뒤 다시 실행하세요."
    return 1
  fi
}

wb_images_list() {
  local active k ref state
  active="$(wb_active_profiles)"
  printf '%-16s %-6s %-8s %s\n' KEY SOURCE STATE REF
  for k in "${LOCK_KEYS[@]}"; do
    ref="$(wb_lock_ref "$k")"
    if ! wb_lock_needed "$k" "$active"; then state="미사용"
    elif [[ "${LOCK_TAG[$k]}" == TBD ]]; then state="미발행"
    elif [[ "${LOCK_SRC[$k]}" == asset || "${LOCK_SRC[$k]}" == base ]]; then state="빌드입력"
    elif docker image inspect "$ref" >/dev/null 2>&1; then state="있음"
    else state="없음"; fi
    printf '%-16s %-6s %-8s %s\n' "$k" "${LOCK_SRC[$k]}" "$state" "$ref"
  done
}
