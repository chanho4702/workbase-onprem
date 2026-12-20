# syntax=docker/dockerfile:1
# workbase-opensearch — OpenSearch + Nori(한국어 형태소 분석기). 플러그인 설치에 인터넷이 필요하므로 이미지로 굳힌다
# (폐쇄망에서는 이 이미지만 옮기면 된다). Apache-2.0.
# nori 없이 색인하면 "개발환경설정"이 한 토큰이 돼 "환경 설정"으로 검색되지 않는다 — 한국어 검색의 전제 조건.
ARG OPENSEARCH_IMAGE=docker.io/opensearchproject/opensearch:2.19.0
FROM ${OPENSEARCH_IMAGE}
LABEL org.opencontainers.image.title="workbase-opensearch" \
      org.opencontainers.image.source="https://github.com/chanho4702/workbase-onprem" \
      org.opencontainers.image.licenses="Apache-2.0"
RUN /usr/share/opensearch/bin/opensearch-plugin install --batch analysis-nori
