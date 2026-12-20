#!/usr/bin/env bash
# shellcheck disable=SC2015,SC1091  # `조건 && _pf_ok || _pf_*`(_pf_ok는 항상 0) · /etc/os-release는 실행 머신의 파일
# lib/preflight.sh — 설치 전 점검. 하드 점검은 건너뛸 수 없고, 소프트 점검만 --skip-check <이름>으로 건너뛴다.
# 결과: WB_PF_HARD(실패 수), WB_PF_SOFT(경고 수).

WB_PF_HARD=0
WB_PF_SOFT=0
WB_PF_SKIP=",${WB_SKIP_CHECKS:-},"

_pf_hard() { wb_err "[점검:$1] $2"; WB_PF_HARD=$((WB_PF_HARD + 1)); }
_pf_soft() {
  if [[ "$WB_PF_SKIP" == *",$1,"* ]]; then wb_dim "[점검:$1] 건너뜀(--skip-check): $2"; return; fi
  wb_warn "[점검:$1] $2 (건너뛰려면 --skip-check $1)"; WB_PF_SOFT=$((WB_PF_SOFT + 1))
}
_pf_ok()   { wb_ok "[점검:$1] $2"; }
_pf_info() { wb_dim "[점검:$1] $2"; }

# 버전 비교: a >= b ?
_ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" == "$2" ]]; }

# 메모리 상한 기본값(MiB) — compose mem_limit 기본과 같아야 한다(scripts/assert-render.py가 대조한다).
declare -gA WB_MEM_DEFAULT=(
  [postgres]=768 [keycloak]=768 [valkey]=256 [minio]=384 [eureka]=384 [gateway]=640 [auth]=512 [org]=640 [web]=128
  [wiki]=768 [collab]=160 [alm]=768 [board]=448 [agent]=640 [docs]=448
  [opensearch]=1536 [search]=448 [loki]=320 [prometheus]=256 [alloy]=256 [grafana]=192
  [mailrelay]=128 [mail]=1024
)
declare -gA WB_MEM_VAR=(
  [postgres]=POSTGRES [keycloak]=KEYCLOAK [valkey]=VALKEY [minio]=MINIO [eureka]=EUREKA [gateway]=GATEWAY [auth]=AUTH
  [org]=ORG [web]=WEB [wiki]=WIKI [collab]=COLLABORATION [alm]=ALM [board]=BOARD [agent]=AGENT [docs]=DOCS
  [opensearch]=OPENSEARCH [search]=SEARCH [loki]=LOKI [prometheus]=PROMETHEUS [alloy]=ALLOY [grafana]=GRAFANA
  [mailrelay]=MAIL_RELAY [mail]=MAIL
)

_to_mib() {
  local v="${1,,}"
  case "$v" in
    *g) echo $(( ${v%g} * 1024 )) ;;
    *m) echo "${v%m}" ;;
    0|'') echo 0 ;;
    *) echo $(( v / 1048576 )) ;;
  esac
}

# 선택 조합의 mem_limit 합(MiB).
wb_mem_budget() {
  local profiles=",core,${1},"
  local total=0 svc n v
  local -a list=(postgres keycloak valkey minio eureka gateway auth org web)
  [[ "$profiles" == *,wiki,* ]] && list+=(wiki collab)
  [[ "$profiles" == *,alm,* ]] && list+=(alm)
  [[ "$profiles" == *,board,* ]] && list+=(board)
  [[ "$profiles" == *,agent,* ]] && list+=(agent)
  [[ "$profiles" == *,docs,* ]] && list+=(docs)
  [[ "$profiles" == *,search-engine,* ]] && list+=(opensearch)
  [[ "$profiles" == *,search,* ]] && list+=(search)
  [[ "$profiles" == *,obs,* ]] && list+=(loki prometheus alloy grafana)
  [[ "$profiles" == *,mail-relay,* ]] && list+=(mailrelay)
  [[ "$profiles" == *,mail-full,* ]] && list+=(mail)
  for svc in "${list[@]}"; do
    v="$(wb_env_get "$WB_CONFIG_FILE" "${WB_MEM_VAR[$svc]}_MEM_LIMIT")"
    if [[ -n "$v" ]]; then n="$(_to_mib "$v")"; else n="${WB_MEM_DEFAULT[$svc]}"; fi
    local reps=1
    case "$svc" in
      wiki)   reps="$(wb_env_get "$WB_CONFIG_FILE" WIKI_REPLICAS)" ;;
      collab) reps="$(wb_env_get "$WB_CONFIG_FILE" COLLABORATION_REPLICAS)" ;;
    esac
    n=$(( n * ${reps:-1} ))
    total=$(( total + n ))
  done
  echo "$total"
}

# wb_preflight <활성 프로필 쉼표> <online:1|0>
wb_preflight() {
  local profiles="$1" online="${2:-1}"
  WB_PF_HARD=0; WB_PF_SOFT=0

  # OS
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    local id ver; id="$(. /etc/os-release; echo "${ID:-}")"; ver="$(. /etc/os-release; echo "${VERSION_ID:-}")"
    case "${id}:${ver%%.*}" in
      ubuntu:22|ubuntu:24|rhel:9|rocky:9|almalinux:9) _pf_ok os "${id} ${ver}" ;;
      *) _pf_soft os "지원 매트릭스 밖의 OS입니다: ${id} ${ver} (지원: Ubuntu 22.04/24.04, RHEL·Rocky·Alma 9)" ;;
    esac
  else
    _pf_soft os "/etc/os-release가 없습니다 — Linux가 아니면 지원하지 않습니다"
  fi

  # 아키텍처
  local arch; arch="$(uname -m)"
  [[ "$arch" == x86_64 || "$arch" == amd64 ]] && _pf_ok arch "$arch" || _pf_hard arch "x86_64만 지원합니다(이미지가 linux/amd64 단일): ${arch}"

  # 커널·cgroup
  local kver; kver="$(uname -r | cut -d- -f1)"
  _ver_ge "$kver" 5.4 && _pf_ok kernel "$kver" || _pf_soft kernel "커널 5.4 이상을 권장합니다: ${kver}"
  if [[ -f /sys/fs/cgroup/cgroup.controllers ]]; then
    grep -qw memory /sys/fs/cgroup/cgroup.controllers && _pf_ok cgroup "cgroup v2 (memory)" || _pf_hard cgroup "cgroup v2 memory 컨트롤러가 없습니다 — mem_limit가 동작하지 않습니다"
  elif [[ -d /sys/fs/cgroup/memory ]]; then
    _pf_soft cgroup "cgroup v1입니다 — v2를 권장합니다"
  else
    _pf_hard cgroup "cgroup memory 컨트롤러를 찾지 못했습니다"
  fi

  # 도구
  local t missing=()
  for t in openssl tar sha256sum flock curl awk ss; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  [[ ${#missing[@]} -eq 0 ]] && _pf_ok tools "openssl tar sha256sum flock curl awk ss" || _pf_hard tools "필요한 명령이 없습니다: ${missing[*]}"

  # Docker · Compose
  if ! command -v docker >/dev/null 2>&1; then
    _pf_hard docker "docker가 없습니다(Docker Engine 24 이상)"
  elif ! docker info >/dev/null 2>&1; then
    _pf_hard docker "docker 데몬에 접근할 수 없습니다(root 또는 docker 그룹, 데몬 동작 확인)"
  else
    local dv cv
    dv="$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 0)"
    _ver_ge "$dv" 24.0 && _pf_ok docker "Docker ${dv}" || _pf_hard docker "Docker Engine 24.0 이상이 필요합니다: ${dv}"
    cv="$(docker compose version --short 2>/dev/null | sed 's/^v//' || echo 0)"
    _ver_ge "${cv%%-*}" 2.24 && _pf_ok compose "Compose ${cv}" || _pf_hard compose "Docker Compose v2.24 이상이 필요합니다(include·다중 env-file): ${cv:-없음}"
    if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
      _pf_soft rootless "rootless Docker입니다 — 80/443 게시·TLS 키 읽기 권한을 별도로 맞춰야 합니다"
    fi
  fi

  # 메모리
  local need total_kb total_mib
  need="$(wb_mem_budget "$profiles")"
  total_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
  total_mib=$(( total_kb / 1024 ))
  local want=$(( need * 125 / 100 + 2048 ))
  if (( total_mib < need )); then
    _pf_hard memory "메모리 ${total_mib}MiB < 선택 조합 상한 합 ${need}MiB"
  elif (( total_mib < want )); then
    _pf_soft memory "메모리 ${total_mib}MiB — 권장 ${want}MiB(상한 합 ${need}MiB×1.25+2GiB)"
  else
    _pf_ok memory "${total_mib}MiB (상한 합 ${need}MiB)"
  fi

  # 디스크(Docker 루트)
  local droot avail_kb
  droot="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)"
  avail_kb="$(df -Pk "$droot" 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
  if (( ${avail_kb:-0} < 40 * 1024 * 1024 )); then
    _pf_hard disk "Docker 루트(${droot}) 여유 $(( ${avail_kb:-0} / 1024 / 1024 ))GiB < 40GiB(이미지 ~10GiB + 데이터 시작분 30GiB)"
  else
    _pf_ok disk "${droot} 여유 $(( avail_kb / 1024 / 1024 ))GiB"
  fi

  # 포트
  local http https p busy=()
  http="$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT)"; https="$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT)"
  local ports=("${http:-80}" "${https:-443}")
  [[ ",${profiles}," == *,mail-full,* ]] && ports+=(25 465 587 993)
  for p in "${ports[@]}"; do
    if ss -ltnH "( sport = :${p} )" 2>/dev/null | grep -q .; then
      # 이미 workbase web이 잡고 있으면 재실행이므로 통과
      if docker ps --filter "label=com.docker.compose.project=${WB_PROJECT}" --format '{{.Ports}}' 2>/dev/null | grep -q ":${p}->"; then continue; fi
      busy+=("$p")
    fi
  done
  [[ ${#busy[@]} -eq 0 ]] && _pf_ok ports "${ports[*]} 사용 가능" || _pf_hard ports "이미 사용 중인 포트: ${busy[*]}"

  # 서브넷 충돌
  local subnet net24
  subnet="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_SUBNET)"; net24="${subnet%.*}."
  if ip -4 route 2>/dev/null | awk '{print $1}' | grep -v '^default$' | grep -q "^${net24//./\\.}"; then
    if ! docker network inspect "${WB_PROJECT}_default" >/dev/null 2>&1; then
      _pf_hard subnet "WORKBASE_SUBNET(${subnet})이 호스트 라우팅과 겹칩니다 — 다른 /24로 바꾸세요"
    else
      _pf_ok subnet "${subnet} (기존 workbase 네트워크)"
    fi
  else
    _pf_ok subnet "$subnet"
  fi

  # sysctl — OpenSearch
  if [[ ",${profiles}," == *,search-engine,* ]]; then
    local mmc; mmc="$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)"
    (( mmc >= 262144 )) && _pf_ok sysctl "vm.max_map_count=${mmc}" || _pf_hard sysctl "vm.max_map_count=${mmc} < 262144 (OpenSearch). 적용: echo 'vm.max_map_count=262144' | sudo tee /etc/sysctl.d/99-workbase.conf && sudo sysctl --system"
  fi

  # 시간 동기화
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -q yes && _pf_ok time "NTP 동기화됨" || _pf_soft time "NTP 동기화가 확인되지 않습니다 — JWT 만료·Keycloak 세션이 시계에 민감합니다"
  fi

  # 정보성
  if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" == Enforcing ]]; then
    _pf_info selinux "SELinux Enforcing — 설정 바인드는 :z 레이블로 붙입니다"
  fi
  if systemctl is-active -q firewalld 2>/dev/null || { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q active; }; then
    _pf_info firewall "방화벽이 켜져 있습니다 — ${http:-80}/${https:-443} 개방은 직접 하세요(설치기가 열지 않습니다)"
  fi

  # 온라인: 레지스트리 도달
  if [[ "$online" == 1 ]]; then
    local code
    code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' https://ghcr.io/v2/ || echo 000)"
    [[ "$code" == 401 || "$code" == 200 ]] && _pf_ok registry "ghcr.io 도달" || _pf_hard registry "ghcr.io에 닿지 않습니다(HTTP ${code}) — 프록시·방화벽 확인. 폐쇄망 설치(번들)는 M2 예정"
  fi

  if (( WB_PF_HARD > 0 )); then
    wb_err "사전 점검 실패 ${WB_PF_HARD}건(건너뛸 수 없음), 경고 ${WB_PF_SOFT}건"
    return 1
  fi
  if (( WB_PF_SOFT > 0 )); then
    wb_warn "사전 점검 경고 ${WB_PF_SOFT}건"
    [[ "$WB_ASSUME_YES" == 1 ]] || wb_confirm "경고를 무시하고 진행할까요?" || return 1
  fi
  return 0
}
