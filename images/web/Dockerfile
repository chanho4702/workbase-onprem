# syntax=docker/dockerfile:1
# workbase-web — nginx + 프론트 dist 내장. 런타임 설정(도메인·TLS·제품 게이팅)은 env로(재빌드 없이 고객별).
#
# 프론트 dist는 각 프론트 리포가 발행하는 "dist 운반 이미지"(FROM scratch + /dist, 위키는 /dist-docs도)에서 가져온다:
#   ghcr.io/chanho4702/wiki-front-dist · alm-front-dist · myfront-dist   (versions.lock의 dist 항목)
# 빌드 인자를 주지 않으면 아래 자리 표시 스테이지를 쓴다 — 포털은 내장 앱 런처, 위키·ALM은 "화면 미포함" 안내.
# (BuildKit은 FROM의 인자가 앞선 스테이지 이름이면 그 스테이지를 쓴다.)
ARG NGINX_IMAGE=docker.io/library/nginx:1.27.5-alpine@sha256:65645c7bb6a0661892a8b03b89d0743208a18dd2f3f17a54ef4b76fb8e2f2a10
ARG PORTAL_DIST=builtin-portal
ARG WIKI_DIST=missing-ui
ARG ALM_DIST=missing-ui

FROM scratch AS builtin-portal
COPY portal/ /dist/

FROM scratch AS missing-ui
COPY placeholder/missing-ui/ /dist/
COPY placeholder/missing-ui/ /dist-docs/

FROM ${PORTAL_DIST} AS portal
FROM ${WIKI_DIST} AS wiki
FROM ${ALM_DIST} AS alm

FROM ${NGINX_IMAGE}
LABEL org.opencontainers.image.title="workbase-web" \
      org.opencontainers.image.description="WorkBase on-prem web entry (nginx + frontend dist)" \
      org.opencontainers.image.source="https://github.com/chanho4702/workbase-onprem" \
      org.opencontainers.image.licenses="MIT"
COPY --from=portal /dist/ /srv/portal/
COPY --from=wiki /dist/ /srv/apps/wiki/
COPY --from=wiki /dist-docs/ /srv/apps/docs/
COPY --from=alm /dist/ /srv/apps/alm/
COPY conf/ /opt/workbase-web/conf/
COPY --chmod=0755 docker-entrypoint.d/40-workbase-config.sh /docker-entrypoint.d/40-workbase-config.sh
RUN rm -f /etc/nginx/conf.d/default.conf
EXPOSE 80 443
