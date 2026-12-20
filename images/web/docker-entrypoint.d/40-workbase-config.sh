#!/bin/sh
# shellcheck disable=SC2016  # FWD_PROTO에 nginx 변수 $scheme을 글자 그대로 넣는다
# workbase-web 기동 렌더 — 공식 nginx 이미지 엔트리포인트가 nginx 시작 전에 실행한다(실패하면 컨테이너가 뜨지 않는다).
# 입력(env): WB_DOMAIN · WB_TLS_MODE(provided|selfsigned|external|off) · WB_PRODUCTS(wiki,alm,board,agent 부분집합)
#            WB_OPTIONS(docs,obs 부분집합) · WB_ADMIN_ALLOW_CIDRS · WB_TRUSTED_PROXY_CIDRS(external 필수) · WB_HSTS(on|off) · WB_HTTPS_PORT
# 출력: /etc/nginx/conf.d/workbase.conf + /etc/nginx/workbase/** → `nginx -t` 통과해야 기동.
set -eu

SRC=/opt/workbase-web/conf
OUT=/etc/nginx/workbase
die() { echo "[workbase-web] 오류: $*" >&2; exit 1; }

: "${WB_DOMAIN:?WB_DOMAIN이 비어 있다}"
: "${WB_TLS_MODE:?WB_TLS_MODE가 비어 있다}"
: "${WB_PRODUCTS:?WB_PRODUCTS가 비어 있다 — 빈 값을 전부로 해석하지 않는다}"
WB_OPTIONS="${WB_OPTIONS:-}"
WB_ADMIN_ALLOW_CIDRS="${WB_ADMIN_ALLOW_CIDRS:-127.0.0.1/32}"
WB_TRUSTED_PROXY_CIDRS="${WB_TRUSTED_PROXY_CIDRS:-}"
WB_HSTS="${WB_HSTS:-off}"
WB_HTTPS_PORT="${WB_HTTPS_PORT:-443}"

printf '%s' "$WB_DOMAIN" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$' || die "WB_DOMAIN 형식: $WB_DOMAIN"
printf '%s' "$WB_HTTPS_PORT" | grep -Eq '^[0-9]{1,5}$' || die "WB_HTTPS_PORT 형식: $WB_HTTPS_PORT"
cidr_ok() { printf '%s' "$1" | grep -Eq '^[0-9a-fA-F:.]+/[0-9]{1,3}$'; }

rm -rf "$OUT"
mkdir -p "$OUT/products" "$OUT/snippets"
cp "$SRC"/snippets/*.conf "$OUT/snippets/"

# 제품·옵션 게이팅 — 목록에 있으면 on 조각, 없으면 off(404) 조각.
in_list() { case ",$2," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
for p in $(printf '%s' "$WB_PRODUCTS" | tr ',' ' '); do
  case "$p" in wiki|alm|board|agent) ;; *) die "모르는 제품: $p" ;; esac
done
for p in wiki alm board agent; do
  if in_list "$p" "$WB_PRODUCTS"; then cp "$SRC/on/$p.conf" "$OUT/products/$p.conf"; else cp "$SRC/off/$p.conf" "$OUT/products/$p.conf"; fi
done
for o in docs obs; do
  if in_list "$o" "$WB_OPTIONS"; then cp "$SRC/on/$o.conf" "$OUT/products/$o.conf"; else cp "$SRC/off/$o.conf" "$OUT/products/$o.conf"; fi
done
if in_list docs "$WB_OPTIONS" && ! in_list wiki "$WB_PRODUCTS"; then die "docs 옵션은 wiki가 필요하다"; fi

# 관리 경로 허용 대역(Keycloak 관리 콘솔·master realm·Grafana).
: >"$OUT/admin-allow.conf"
for c in $(printf '%s' "$WB_ADMIN_ALLOW_CIDRS" | tr ',' ' '); do
  cidr_ok "$c" || die "WB_ADMIN_ALLOW_CIDRS 형식: $c"
  echo "allow $c;" >>"$OUT/admin-allow.conf"
done
echo "deny all;" >>"$OUT/admin-allow.conf"

# TLS 모드
: >"$OUT/realip.conf"
: >"$OUT/http-redirect.conf"
: >"$OUT/snippets/hsts.conf"
HTTPS_SUFFIX=""
[ "$WB_HTTPS_PORT" = 443 ] || HTTPS_SUFFIX=":$WB_HTTPS_PORT"
case "$WB_TLS_MODE" in
  provided|selfsigned)
    if [ ! -s /etc/workbase/tls/fullchain.pem ] || [ ! -s /etc/workbase/tls/privkey.pem ]; then
      die "TLS_MODE=$WB_TLS_MODE인데 /etc/workbase/tls/{fullchain.pem,privkey.pem}이 없다"
    fi
    cat >"$OUT/listen.conf" <<'EOF'
listen 443 ssl;
http2 on;
ssl_certificate /etc/workbase/tls/fullchain.pem;
ssl_certificate_key /etc/workbase/tls/privkey.pem;
ssl_protocols TLSv1.2 TLSv1.3;
ssl_prefer_server_ciphers off;
ssl_session_cache shared:wb_ssl:10m;
ssl_session_timeout 1d;
ssl_session_tickets off;
EOF
    DEFAULT_TLS_LISTEN="listen 443 ssl default_server; ssl_reject_handshake on;"
    cat >"$OUT/http-redirect.conf" <<EOF
server {
    listen 80;
    server_name $WB_DOMAIN;
    location = /__nginx_health { access_log off; default_type text/plain; return 200 "ok\\n"; }
    location / { return 301 https://$WB_DOMAIN$HTTPS_SUFFIX\$request_uri; }
}
EOF
    if [ "$WB_HSTS" = on ]; then
      echo 'add_header Strict-Transport-Security "max-age=31536000" always;' >"$OUT/snippets/hsts.conf"
    fi
    FWD_PROTO='$scheme'
    ;;
  external)
    [ -n "$WB_TRUSTED_PROXY_CIDRS" ] || die "TLS_MODE=external이면 WB_TRUSTED_PROXY_CIDRS가 필요하다"
    echo "listen 80;" >"$OUT/listen.conf"
    for c in $(printf '%s' "$WB_TRUSTED_PROXY_CIDRS" | tr ',' ' '); do
      cidr_ok "$c" || die "WB_TRUSTED_PROXY_CIDRS 형식: $c"
      echo "set_real_ip_from $c;" >>"$OUT/realip.conf"
    done
    printf 'real_ip_header X-Forwarded-For;\nreal_ip_recursive on;\n' >>"$OUT/realip.conf"
    DEFAULT_TLS_LISTEN=""
    # 앞단 LB가 TLS를 종단한다 — 앱에는 항상 https로 알린다(공개 URL과 같게).
    FWD_PROTO='https'
    ;;
  off)
    echo "listen 80;" >"$OUT/listen.conf"
    DEFAULT_TLS_LISTEN=""
    FWD_PROTO='$scheme'
    ;;
  *) die "WB_TLS_MODE: $WB_TLS_MODE" ;;
esac

# 토큰 치환(값은 위에서 형식 검증됨).
sed -e "s#@WB_DOMAIN@#${WB_DOMAIN}#g" \
    -e "s#@DEFAULT_TLS_LISTEN@#${DEFAULT_TLS_LISTEN}#g" \
    "$SRC/workbase.conf.tmpl" >/etc/nginx/conf.d/workbase.conf
for f in "$OUT"/snippets/*.conf "$OUT"/products/*.conf; do
  sed -i -e "s#@FWD_PROTO@#${FWD_PROTO}#g" "$f"
done
rm -f /etc/nginx/conf.d/default.conf

# 내장 앱 런처(포털)가 읽는 설치 제품 목록 — 비밀값 없음.
json_list() { printf '%s' "$1" | awk -F, '{ for (i = 1; i <= NF; i++) if ($i != "") { printf "%s\"%s\"", (n++ ? "," : ""), $i } }'; }
printf '{"products":[%s],"options":[%s]}\n' "$(json_list "$WB_PRODUCTS")" "$(json_list "$WB_OPTIONS")" >/srv/portal/workbase-products.json

if grep -R '@[A-Z_]*@' /etc/nginx/conf.d/workbase.conf "$OUT" >/dev/null 2>&1; then
  die "치환되지 않은 토큰이 남았다: $(grep -Rho '@[A-Z_]*@' /etc/nginx/conf.d/workbase.conf "$OUT" | sort -u | tr '\n' ' ')"
fi
nginx -t -q || die "nginx 설정 검사 실패"
echo "[workbase-web] 렌더 완료: domain=$WB_DOMAIN tls=$WB_TLS_MODE products=$WB_PRODUCTS options=${WB_OPTIONS:-없음}"
