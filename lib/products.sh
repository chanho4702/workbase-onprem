#!/usr/bin/env bash
# lib/products.sh — 스위치 하나(WORKBASE_PRODUCTS)와 옵션에서 나머지를 전부 파생한다.
#   사람이 고치는 값: /etc/workbase/workbase.env
#   CLI가 매번 다시 쓰는 값: /var/lib/workbase/run/derived.env (손으로 고치지 않는다)
# 파생 대상: COMPOSE_PROFILES · PLATFORM_PRODUCTS(게이트웨이) · WB_PRODUCTS/WB_OPTIONS(web 경로 게이팅) ·
#           DB 목록 · MinIO 버킷 목록 · 공개 URL·issuer · 쿠키 Secure · trusted-proxies · <KEY>_IMAGE.

WB_ALL_PRODUCTS=(wiki alm board agent)

# 쉼표 목록 정규화: 소문자, 공백 제거, 중복 제거, 고정 순서(wiki,alm,board,agent). 모르는 값·빈 값은 실패.
wb_products_normalize() {
  local raw="$1" p out=() seen=","
  raw="${raw,,}"; raw="${raw// /}"
  [[ -n "$raw" ]] || { wb_err "WORKBASE_PRODUCTS가 비어 있습니다(빈 값을 '전부'로 해석하지 않습니다)."; return 1; }
  IFS=',' read -r -a _in <<<"$raw"
  for p in "${_in[@]}"; do
    [[ -z "$p" ]] && continue
    case "$p" in
      wiki|alm|board|agent) ;;
      workpage) p=wiki ;; worktrack) p=alm ;; worktalk) p=board ;; workmate) p=agent ;;
      *) wb_err "모르는 제품: ${p} (wiki·alm·board·agent 중에서)"; return 1 ;;
    esac
    seen+="${p},"
  done
  for p in "${WB_ALL_PRODUCTS[@]}"; do
    [[ "$seen" == *",${p},"* ]] && out+=("$p")
  done
  [[ ${#out[@]} -gt 0 ]] || { wb_err "WORKBASE_PRODUCTS에 제품이 없습니다."; return 1; }
  local IFS=,; printf '%s' "${out[*]}"
}

wb_has_product() { [[ ",${1}," == *",${2},"* ]]; }

# 조합 규칙 — 설치 전에 막는다(설계 §3.1).
wb_products_validate() {
  local products="$1" search mail docs obs tls bad=0
  search="$(wb_env_get "$WB_CONFIG_FILE" SEARCH_MODE)"; search="${search:-lite}"
  mail="$(wb_env_get "$WB_CONFIG_FILE" MAIL_MODE)"; mail="${mail:-none}"
  docs="$(wb_env_get "$WB_CONFIG_FILE" DOCS)"; docs="${docs:-off}"
  obs="$(wb_env_get "$WB_CONFIG_FILE" OBSERVABILITY)"; obs="${obs:-on}"
  tls="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  if [[ "$search" != lite ]] && ! wb_has_product "$products" wiki; then
    wb_err "SEARCH_MODE=${search}는 wiki(WorkPage)가 필요합니다 — 검색 서비스는 위키만 색인합니다."; bad=1
  fi
  if [[ "$search" == external && -z "$(wb_env_get "$WB_CONFIG_FILE" OPENSEARCH_URI)" ]]; then
    wb_err "SEARCH_MODE=external이면 OPENSEARCH_URI가 필요합니다."; bad=1
  fi
  if [[ "$docs" == on ]] && ! wb_has_product "$products" wiki; then
    wb_err "DOCS=on은 wiki(WorkPage)가 필요합니다(같은 이미지)."; bad=1
  fi
  if [[ "$tls" == external && -z "$(wb_env_get "$WB_CONFIG_FILE" TRUSTED_PROXY_CIDRS)" ]]; then
    wb_err "TLS_MODE=external이면 TRUSTED_PROXY_CIDRS(앞단 LB 대역)가 필요합니다."; bad=1
  fi
  if [[ "$mail" == relay || "$mail" == full ]] && [[ -z "$(wb_env_get "$WB_CONFIG_FILE" MAIL_DOMAIN)" || -z "$(wb_env_get "$WB_CONFIG_FILE" MAIL_HOSTNAME)" ]]; then
    wb_err "MAIL_MODE=${mail}는 MAIL_DOMAIN·MAIL_HOSTNAME이 필요합니다."; bad=1
  fi
  if [[ "$mail" == full ]]; then
    wb_warn "MAIL_MODE=full은 호스트 포트 25·465·587·993을 엽니다."
  fi
  : "$obs"
  return "$bad"
}

# web 고정 IP(서브넷 .10)와 게이트웨이 trusted-proxies(정규식 원문).
wb_subnet_host() { local s="${1%/*}"; printf '%s.%s' "${s%.*}" "$2"; }

# 공개 URL — 표준 포트면 생략.
wb_public_url() {
  local domain tls http https
  domain="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_DOMAIN)"
  tls="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  http="$(wb_env_get "$WB_CONFIG_FILE" HTTP_PORT)"; http="${http:-80}"
  https="$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT)"; https="${https:-443}"
  case "$tls" in
    provided|selfsigned) [[ "$https" == 443 ]] && printf 'https://%s' "$domain" || printf 'https://%s:%s' "$domain" "$https" ;;
    external) printf 'https://%s' "$domain" ;;   # 앞단 LB가 443으로 받는다
    off) [[ "$http" == 80 ]] && printf 'http://%s' "$domain" || printf 'http://%s:%s' "$domain" "$http" ;;
    *) wb_die "TLS_MODE가 틀렸습니다: ${tls}" ;;
  esac
}

# derived.env 생성 — 매 명령마다 다시 쓴다(사람이 고친 값은 workbase.env에만 있다).
wb_derive() {
  local products search mail obs docs tls realm subnet web_ip public profiles=() dbs buckets tmp
  products="$(wb_products_normalize "$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_PRODUCTS)")" || return 1
  wb_products_validate "$products" || return 1
  search="$(wb_env_get "$WB_CONFIG_FILE" SEARCH_MODE)"
  mail="$(wb_env_get "$WB_CONFIG_FILE" MAIL_MODE)"
  obs="$(wb_env_get "$WB_CONFIG_FILE" OBSERVABILITY)"
  docs="$(wb_env_get "$WB_CONFIG_FILE" DOCS)"
  tls="$(wb_env_get "$WB_CONFIG_FILE" TLS_MODE)"
  realm="$(wb_env_get "$WB_CONFIG_FILE" KC_REALM)"
  subnet="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_SUBNET)"
  web_ip="$(wb_subnet_host "$subnet" 10)"
  public="$(wb_public_url)"

  IFS=',' read -r -a profiles <<<"$products"
  case "$search" in
    opensearch) profiles+=(search search-engine) ;;
    external)   profiles+=(search) ;;
  esac
  case "$mail" in relay) profiles+=(mail-relay) ;; full) profiles+=(mail-full) ;; esac
  [[ "$obs" == on ]] && profiles+=(obs)
  [[ "$docs" == on ]] && profiles+=(docs)

  # DB: 코어 + 선택 제품. wikidb는 wiki-backend·collaboration-service 공용.
  dbs="keycloak,authdb,orgdb"
  wb_has_product "$products" wiki  && dbs+=",wikidb"
  wb_has_product "$products" alm   && dbs+=",almdb"
  wb_has_product "$products" board && dbs+=",boarddb"
  wb_has_product "$products" agent && dbs+=",agentdb"
  [[ "$docs" == on ]] && dbs+=",docsdb"
  # 버킷: 멤버 아바타(org, 코어) + 제품 첨부.
  buckets="member-avatars"
  wb_has_product "$products" wiki && buckets+=",wiki-attachments"
  wb_has_product "$products" alm  && buckets+=",alm-attachments"

  local opts=() IFS_SAVE="$IFS"
  [[ "$docs" == on ]] && opts+=(docs)
  [[ "$obs" == on ]] && opts+=(obs)

  mkdir -p "$WB_RUN_DIR" "$WB_TLS_DIR"
  chmod 700 "$WB_STATE_DIR" "$WB_RUN_DIR" 2>/dev/null || true
  tmp="$(mktemp "${WB_DERIVED_FILE}.XXXXXX")"
  {
    printf '# 파생값 — workbase CLI가 매번 다시 쓴다. 손으로 고치지 말고 %s 를 고친다.\n' "$WB_CONFIG_FILE"
    printf 'COMPOSE_PROJECT_NAME=%s\n' "$WB_PROJECT"
    IFS=,; printf 'COMPOSE_PROFILES=%s\n' "${profiles[*]}"; IFS="$IFS_SAVE"
    printf 'PLATFORM_PRODUCTS=%s\n' "$products"
    printf 'WB_PRODUCTS=%s\n' "$products"
    IFS=,; printf 'WB_OPTIONS=%s\n' "${opts[*]:-}"; IFS="$IFS_SAVE"
    printf 'WB_DATABASES=%s\n' "$dbs"
    printf 'WB_BUCKETS=%s\n' "$buckets"
    printf 'WB_WEB_IP=%s\n' "$web_ip"
    printf 'GATEWAY_TRUSTED_PROXIES=%s\n' "${web_ip//./\\.}"
    printf 'PLATFORM_PUBLIC_URL=%s\n' "$public"
    printf 'FRONTEND_URL=%s\n' "$public"
    printf 'WIKI_PUBLIC_URL=%s/wiki\n' "$public"
    printf 'ALM_PUBLIC_URL=%s/alm\n' "$public"
    printf 'DOCS_PUBLIC_URL=%s/docs\n' "$public"
    printf 'KC_HOSTNAME=%s/auth\n' "$public"
    printf 'KEYCLOAK_FRONT_ISSUER=%s/auth/realms/%s\n' "$public" "$realm"
    printf 'KEYCLOAK_ISSUER_URI=http://keycloak:8080/auth/realms/%s\n' "$realm"
    printf 'GRAFANA_ROOT_URL=%s/grafana/\n' "$public"
    if [[ "$tls" == off ]]; then printf 'COOKIE_SECURE=false\n'; else printf 'COOKIE_SECURE=true\n'; fi
    # TLS를 web이 종단하지 않는 모드는 443을 루프백에만 묶는다(바깥에 닫힌 포트를 열어 두지 않는다).
    case "$tls" in
      provided|selfsigned) printf 'WB_HTTPS_PUBLISH=%s\n' "$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT)" ;;
      *) printf 'WB_HTTPS_PUBLISH=127.0.0.1:%s\n' "$(wb_env_get "$WB_CONFIG_FILE" HTTPS_PORT)" ;;
    esac
    printf 'WB_TLS_DIR=%s\n' "$WB_TLS_DIR"
    # 게이트웨이 관리자 헬스 표 — 설치된 것만 주소, 나머지는 빈 값(행 제외).
    _wb_health() { if [[ "$2" == 1 ]]; then printf 'HEALTH_URL_%s=%s\n' "$1" "$3"; else printf 'HEALTH_URL_%s=\n' "$1"; fi; }
    local has
    has=0; wb_has_product "$products" wiki && has=1
    _wb_health WIKI_BACKEND "$has" http://wiki-backend:9110/actuator/health
    _wb_health COLLABORATION_SERVICE "$has" http://collaboration-service:9150/health
    has=0; wb_has_product "$products" alm && has=1;   _wb_health ALM_BACKEND "$has" http://alm-backend:9120/actuator/health
    has=0; wb_has_product "$products" board && has=1; _wb_health BOARD_SERVICE "$has" http://board-service:9100/actuator/health
    has=0; wb_has_product "$products" agent && has=1; _wb_health AGENT_SERVICE "$has" http://agent-service:9160/actuator/health
    has=0; [[ "$docs" == on ]] && has=1;               _wb_health DOCS_BACKEND "$has" http://docs-backend:9110/actuator/health
    has=0; [[ "$obs" == on ]] && has=1
    _wb_health LOKI "$has" http://loki:3100/ready
    _wb_health GRAFANA "$has" http://grafana:3000/grafana/api/health
    printf 'WB_REALM_FILE=%s/realm.json\n' "$WB_RUN_DIR"
    wb_lock_image_vars
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$WB_DERIVED_FILE"
}

# 첫 로그인 진입 경로(P3-05) — 화면이 있는 제품이 있으면 그 화면, 없으면(WorkTalk·WorkMate 단독) OIDC 로그인 진입점.
wb_login_path() {
  local products
  products="$(wb_env_get "$WB_CONFIG_FILE" WORKBASE_PRODUCTS)"
  if wb_has_product "$products" wiki; then printf '/wiki/'
  elif wb_has_product "$products" alm; then printf '/alm/'
  else printf '/oauth2/authorization/keycloak'; fi
}
