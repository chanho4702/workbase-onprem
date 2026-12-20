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
    case "$src" in pull|build|dist|asset) ;; *) wb_die "versions.lock: ${key} 출처가 틀렸습니다(${src})" ;; esac
    LOCK_KEYS+=("$key")
    LOCK_SRC[$key]="$src"; LOCK_IMG[$key]="$img"; LOCK_TAG[$key]="$tag"; LOCK_DIGEST[$key]="$dig"; LOCK_PROF[$key]="$prof"
  done <"$file"
}

wb_lock_var() { local k="${1//-/_}"; printf '%s_IMAGE' "${k^^}"; }
wb_lock_ref() { printf '%s:%s' "${LOCK_IMG[$1]}" "${LOCK_TAG[$1]}"; }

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

# 자체 이미지 빌드(M1: 아직 발행 전이라 설치 머신에서 만든다). WB_ALLOW_MISSING_UI=1이면 화면 dist가 없어도 자리 표시로 빌드.
wb_images_build() {
  local active k ref
  active="$(wb_active_profiles)"
  for k in "${LOCK_KEYS[@]}"; do
    [[ "${LOCK_SRC[$k]}" == build ]] || continue
    wb_lock_needed "$k" "$active" || continue
    ref="$(wb_lock_ref "$k")"
    if [[ "${WB_FORCE_BUILD:-0}" != 1 ]] && docker image inspect "$ref" >/dev/null 2>&1; then
      wb_dim "이미 있음: ${ref}"; continue
    fi
    case "$k" in
      web)        _wb_build_web "$ref" "$active" ;;
      keycloak)   _wb_build_keycloak "$ref" ;;
      opensearch) wb_dim "build ${ref}"; DOCKER_BUILDKIT=1 docker build -q -t "$ref" "${WB_HOME}/images/opensearch" >/dev/null ;;
      *) wb_die "빌드 방법을 모르는 자체 이미지: ${k}" ;;
    esac
  done
}

_wb_build_web() {
  local ref="$1" active="$2" missing=() args=() pair k stage
  for pair in "wiki-front-dist:WIKI_DIST" "alm-front-dist:ALM_DIST" "myfront-dist:PORTAL_DIST"; do
    k="${pair%%:*}"; stage="${pair##*:}"
    if ! wb_lock_needed "$k" "$active"; then continue; fi
    if wb_input_available "$k"; then
      args+=(--build-arg "${stage}=$(wb_lock_ref "$k")")
    elif [[ "$k" == myfront-dist ]]; then
      # 포털은 myFront 온프렘 모드(소스 리포 S3)가 나오기 전까지 내장 런처를 쓴다 — 마케팅 사이트를 고객 서버에 싣지 않는다.
      wb_dim "포털: 내장 앱 런처 사용(myFront 온프렘 모드 미발행)"
    else
      missing+=("$k")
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
  wb_dim "build ${ref}"
  DOCKER_BUILDKIT=1 docker build -q -t "$ref" \
    --label "io.workbase.release=$(wb_release_version)" \
    --label "io.workbase.missing-ui=${missing[*]:-none}" \
    "${args[@]}" "${WB_HOME}/images/web" >/dev/null
}

_wb_build_keycloak() {
  local ref="$1" args=()
  if wb_input_available keycloak-theme; then
    args+=(--build-arg "THEME_JAR_URL=${LOCK_IMG[keycloak-theme]}" --build-arg "THEME_JAR_SHA256=${LOCK_DIGEST[keycloak-theme]#sha256:}" --build-arg "LOGIN_THEME=platform-react")
  else
    wb_warn "로그인 테마 jar가 아직 발행되지 않았습니다(S5) — 기본 CSS 테마(platform)로 빌드합니다."
  fi
  wb_dim "build ${ref}"
  DOCKER_BUILDKIT=1 docker build -q -t "$ref" --label "io.workbase.release=$(wb_release_version)" \
    "${args[@]}" "${WB_HOME}/images/keycloak" >/dev/null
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
    elif [[ "${LOCK_SRC[$k]}" == asset ]]; then state="입력"
    elif docker image inspect "$ref" >/dev/null 2>&1; then state="있음"
    else state="없음"; fi
    printf '%-16s %-6s %-8s %s\n' "$k" "${LOCK_SRC[$k]}" "$state" "$ref"
  done
}
