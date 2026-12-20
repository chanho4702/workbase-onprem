# syntax=docker/dockerfile:1
# workbase-keycloak — 운영 모드 전용 Keycloak(`start --optimized`). start-dev 경로가 없다.
# 빌드 옵션을 이미지에 굳힌다: DB postgres · 헬스 · 경로 /auth(같은 도메인 아래) · 단일 노드 로컬 캐시 · 관리 경로 /.
# 로그인 테마:
#   THEME_JAR_URL·THEME_JAR_SHA256을 주면 React 테마(platform-react) jar를 providers에 넣고 기본 테마로 쓴다(소스 리포 S5 릴리스 자산).
#   주지 않으면 이 리포의 CSS 테마(platform, keycloak.v2 확장)를 쓴다.
# realm은 이미지에 넣지 않는다 — CLI가 도메인·realm 이름·구글 사용 여부로 렌더해 읽기 전용으로 붙인다(비밀값은 import 때 env 치환).
ARG KEYCLOAK_IMAGE=quay.io/keycloak/keycloak:26.0.8@sha256:09a381c715ab0b111835b70f2905955274843a219c6f27efb348e4d9f4086858
ARG FETCH_IMAGE=docker.io/library/alpine:3.20.3

FROM ${FETCH_IMAGE} AS theme
ARG THEME_JAR_URL=""
ARG THEME_JAR_SHA256=""
RUN set -eu; mkdir -p /out; \
    if [ -n "$THEME_JAR_URL" ]; then \
      [ -n "$THEME_JAR_SHA256" ] || { echo "THEME_JAR_SHA256가 필요하다" >&2; exit 1; }; \
      wget -q -O /out/platform-react-keycloak-theme.jar "$THEME_JAR_URL"; \
      echo "$THEME_JAR_SHA256  /out/platform-react-keycloak-theme.jar" | sha256sum -c -; \
    fi

FROM ${KEYCLOAK_IMAGE} AS build
ENV KC_DB=postgres \
    KC_HEALTH_ENABLED=true \
    KC_METRICS_ENABLED=false \
    KC_HTTP_RELATIVE_PATH=/auth \
    KC_HTTP_MANAGEMENT_RELATIVE_PATH=/ \
    KC_CACHE=local
COPY --from=theme /out/ /opt/keycloak/providers/
COPY themes/ /opt/keycloak/themes/
RUN /opt/keycloak/bin/kc.sh build

FROM ${KEYCLOAK_IMAGE}
ARG LOGIN_THEME=platform
LABEL org.opencontainers.image.title="workbase-keycloak" \
      org.opencontainers.image.source="https://github.com/chanho4702/workbase-onprem" \
      org.opencontainers.image.licenses="Apache-2.0 (Keycloak) / MIT (theme, config)" \
      io.workbase.keycloak.login-theme="${LOGIN_THEME}"
COPY --from=build /opt/keycloak/ /opt/keycloak/
# realm 템플릿의 "loginTheme": "${WB_LOGIN_THEME:platform}" 을 import 때 이 값으로 채운다.
ENV KC_DB=postgres \
    KC_HTTP_RELATIVE_PATH=/auth \
    KC_HTTP_MANAGEMENT_RELATIVE_PATH=/ \
    KC_CACHE=local \
    KC_HEALTH_ENABLED=true \
    WB_LOGIN_THEME=${LOGIN_THEME}
ENTRYPOINT ["/opt/keycloak/bin/kc.sh"]
CMD ["start", "--optimized", "--import-realm"]
