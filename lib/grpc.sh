#!/usr/bin/env bash
# lib/grpc.sh — 서비스 간 gRPC 토큰 monitor → enforce 단계 전환(확정 설계 결정).
# 토큰은 설치 때부터 모든 서비스에 있다. monitor로 기동 → 무토큰/불일치 경고 0 확인 → enforce.
# 빈 토큰으로 enforce 하지 않는다(secrets 가드가 빈 토큰을 막는다).

# gRPC 서버를 가진 서비스(토큰 검사 주체). org-service가 정본 검사자이고 wiki·alm도 같은 인터셉터를 쓴다.
WB_GRPC_SERVERS=(org-service wiki-backend alm-backend)

# 최근 window(예: 10m) 동안의 토큰 경고 건수 — common-starter InternalTokenServerInterceptor의 경고 문구를 센다.
wb_grpc_warnings() {
  local since="${1:-10m}" svc n=0 c running
  running=",$(wb_compose ps --format '{{.Service}}' 2>/dev/null | paste -sd, -),"
  for svc in "${WB_GRPC_SERVERS[@]}"; do
    [[ "$running" == *",${svc},"* ]] || continue
    c="$(wb_compose logs --no-color --since "$since" "$svc" 2>/dev/null \
      | grep -cE 'gRPC 토큰(이 설정되지 않았다| (missing|mismatch|server-token-unset))' || true)"
    n=$(( n + ${c:-0} ))
  done
  printf '%s' "$n"
}

wb_grpc_set_mode() {
  local mode="$1"
  [[ "$mode" == monitor || "$mode" == enforce ]] || wb_die "모드는 monitor|enforce"
  if [[ "$mode" == enforce && -z "$(wb_env_get "$WB_SECRETS_FILE" PLATFORM_GRPC_TOKEN)" ]]; then
    wb_die "PLATFORM_GRPC_TOKEN이 비어 있어 enforce로 올릴 수 없습니다."
  fi
  wb_env_set "$WB_CONFIG_FILE" PLATFORM_GRPC_AUTH_MODE "$mode"
  wb_derive
  wb_compose up -d --no-build --pull never --no-deps org-service >/dev/null
  wb_wait_healthy 300
  wb_ok "PLATFORM_GRPC_AUTH_MODE=${mode} 적용(org-service 재생성)"
}

# 창(window, 초) 동안 경고가 0인지 본다. 서비스가 그 창보다 짧게 떠 있었으면 그만큼 기다린다.
wb_grpc_check() {
  local window="${1:-120}" n
  wb_info "gRPC 토큰 경고를 ${window}초 동안 관찰합니다…"
  sleep "$window"
  n="$(wb_grpc_warnings "$((window + 60))s")"
  if [[ "$n" == 0 ]]; then
    wb_ok "gRPC 토큰 경고 0건(최근 $((window + 60))초)"
    return 0
  fi
  wb_err "gRPC 토큰 경고 ${n}건 — enforce로 올리지 않습니다. 확인: workbase logs org-service | grep 'gRPC 토큰'"
  return 1
}
