#!/usr/bin/env bash
# lib/grpc.sh — 서비스 간 gRPC 토큰 monitor → enforce 단계 전환(확정 설계 결정).
# 토큰은 설치 때부터 모든 서비스에 있다. monitor로 기동 → 무토큰/불일치 경고 0 확인 → enforce.
# 빈 토큰으로 enforce 하지 않는다(secrets 가드 + 렌더 모델 대조가 막는다).
#
# 실패 원칙(P1-03): 상태·로그를 읽지 못하면 "경고 0건"이 아니라 실패다. 검사 주체가 떠 있지 않아도 실패다.

# common-starter InternalTokenServerInterceptor 문구 — JSON 로그가 한글을 \uXXXX로 내보내도 맞도록 ASCII 부분에 기댄다.
#   기동: "서비스 간 gRPC 토큰(PLATFORM_GRPC_TOKEN)이 설정되지 않았다 — 모드 …"
#   호출: "서비스 간 gRPC 토큰 {missing|mismatch|server-token-unset} — {거부|통과(monitor)} method=…"
#   기동(정상): "서비스 간 gRPC 토큰 검사 모드: {MONITOR|ENFORCE|OFF}"
WB_GRPC_WARN_RE='gRPC[^"]{0,120}\(PLATFORM_GRPC_TOKEN\)|gRPC[^"]{0,120} (missing|mismatch|server-token-unset) [^"]{0,120}method='
WB_GRPC_MODE_RE='gRPC[^"]{0,120}: (MONITOR|ENFORCE|OFF)'

# gRPC 서버를 가진 활성 서비스. org-service가 정본 검사자(모드를 받는 유일한 서비스)이고 wiki·alm 서버도 같은 인터셉터를 쓴다.
wb_grpc_servers() {
  local products
  products="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_PRODUCTS)"
  printf 'org-service\n'
  if wb_has_product "$products" wiki; then printf 'wiki-backend\n'; fi
  if wb_has_product "$products" alm; then printf 'alm-backend\n'; fi
  return 0
}

# 검사 주체가 모두 running인지. 조회 실패·미실행은 1.
_wb_grpc_servers_running() {
  local running svc
  running="$(wb_compose ps --status running --format '{{.Service}}' 2>&1)" || { wb_err "컨테이너 상태를 조회하지 못했습니다: ${running}"; return 1; }
  running=",$(printf '%s\n' "$running" | sort -u | paste -sd, -),"
  while read -r svc; do
    [[ "$running" == *",${svc},"* ]] || { wb_err "gRPC 검사 대상 ${svc}가 실행 중이 아닙니다."; return 1; }
  done < <(wb_grpc_servers)
}

# 최근 since(예: 10m) 동안의 토큰 경고 건수를 출력한다. 조회 실패면 1(출력 없음).
wb_grpc_warnings() {
  local since="${1:-10m}" svc n=0 c logs
  _wb_grpc_servers_running || return 1
  while read -r svc; do
    logs="$(wb_compose logs --no-color --since "$since" "$svc" 2>&1)" || { wb_err "${svc} 로그를 읽지 못했습니다."; return 1; }
    c="$(printf '%s\n' "$logs" | grep -cE "$WB_GRPC_WARN_RE" || true)"
    n=$(( n + ${c:-0} ))
  done < <(wb_grpc_servers)
  printf '%s' "$n"
}

# 서비스의 현재 컨테이너 로그(기동 이후 전부)에서 확인한 검사 모드를 출력한다. 없거나 조회 실패면 1.
wb_grpc_effective_mode() {
  local svc="$1" logs mode
  logs="$(wb_compose logs --no-color "$svc" 2>&1)" || { wb_err "${svc} 로그를 읽지 못했습니다."; return 1; }
  if printf '%s\n' "$logs" | grep -qE 'gRPC[^"]{0,120}\(PLATFORM_GRPC_TOKEN\)'; then
    wb_err "${svc}: 기동 때 gRPC 토큰이 비어 있었습니다(PLATFORM_GRPC_TOKEN)."; return 1
  fi
  mode="$(printf '%s\n' "$logs" | grep -oE "$WB_GRPC_MODE_RE" | tail -n 1 | grep -oE '(MONITOR|ENFORCE|OFF)$' || true)"
  [[ -n "$mode" ]] || { wb_err "${svc}: 기동 로그에서 gRPC 검사 모드를 확인하지 못했습니다(로그 회전 시 'workbase restart ${svc}' 후 다시)."; return 1; }
  printf '%s' "$mode"
}

# 모드 전환 — org-service 재생성 → healthy → 기동 로그의 모드가 요청과 같아야 성공. 실패하면 이전 모드로 되돌린다.
wb_grpc_set_mode() {
  local mode="$1" prev eff
  [[ "$mode" == monitor || "$mode" == enforce ]] || { wb_err "모드는 monitor|enforce"; return 1; }
  if [[ "$mode" == enforce && -z "$(wb_env_get "$WB_SECRETS_FILE" PLATFORM_GRPC_TOKEN)" ]]; then
    wb_err "PLATFORM_GRPC_TOKEN이 비어 있어 enforce로 올릴 수 없습니다."; return 1
  fi
  prev="$(wb_env_get "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE)"
  if _wb_grpc_apply "$mode"; then
    eff="$(wb_grpc_effective_mode org-service)" || eff=""
    if [[ "$eff" == "${mode^^}" ]]; then
      wb_ok "PLATFORM_GRPC_AUTH_MODE=${mode} 적용(org-service 기동 로그로 확인)"
      return 0
    fi
    wb_err "org-service가 ${mode} 모드로 기동했는지 확인하지 못했습니다(확인된 모드: ${eff:-없음})."
  fi
  if [[ "$prev" != "$mode" ]]; then
    wb_warn "이전 모드(${prev})로 되돌립니다."
    _wb_grpc_apply "$prev" || wb_err "되돌리기도 실패했습니다 — 'workbase status'·'workbase logs org-service' 확인 후 'workbase grpc ${prev}'"
  fi
  return 1
}

_wb_grpc_apply() {
  local mode="$1"
  wb_env_set "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE "$mode" || return 1
  wb_derive || return 1
  wb_compose_check || return 1
  wb_compose up -d --no-build --pull never --no-deps --force-recreate org-service >/dev/null || { wb_err "org-service 재생성 실패"; return 1; }
  WB_STATE_SCOPE=org-service wb_wait_healthy 300 || return 1   # 재생성한 org-service만 — 무관한 서비스로 전환을 되돌리지 않게
}

# 창(window, 초) 동안 경고가 0인지 본다. 조회 실패도 실패.
wb_grpc_check() {
  local window="${1:-120}" n svc mode
  # 경고 0은 검사가 실제로 켜져 있을 때만 의미가 있다 — OFF는 호출을 보지 않으므로 경고가 생길 수 없다.
  while read -r svc; do
    mode="$(wb_grpc_effective_mode "$svc")" || return 1
    case "$mode" in
      MONITOR|ENFORCE) wb_dim "${svc}: gRPC 검사 모드 ${mode}" ;;
      *) wb_err "${svc}: gRPC 검사 모드가 ${mode}입니다 — 검사가 꺼져 있어 경고 0을 믿을 수 없습니다(monitor로 먼저: workbase grpc monitor)."; return 1 ;;
    esac
  done < <(wb_grpc_servers)
  wb_info "gRPC 토큰 경고를 ${window}초 동안 관찰합니다…"
  sleep "$window"
  n="$(wb_grpc_warnings "$((window + 60))s")" || { wb_err "gRPC 경고를 조회하지 못했습니다 — enforce로 올리지 않습니다."; return 1; }
  if [[ "$n" == 0 ]]; then
    wb_ok "gRPC 토큰 경고 0건(최근 $((window + 60))초)"
    return 0
  fi
  wb_err "gRPC 토큰 경고 ${n}건 — enforce로 올리지 않습니다. 확인: workbase logs org-service | grep 'gRPC'"
  return 1
}
