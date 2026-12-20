# 제품과 옵션

## 단일 스위치

`WORKBASE_PRODUCTS`(쉼표, 빈 값 불가)에서 아래 값이 모두 파생된다. 손으로 따로 맞추는 곳은 없다.

| 파생 대상 | 위치 | 예(`wiki,alm`) |
|---|---|---|
| compose 프로필 | `derived.env` `COMPOSE_PROFILES` | `wiki,alm,obs` |
| 게이트웨이 제품 목록 | gateway `PLATFORM_PRODUCTS` → `/api/platform/features` | `wiki,alm` |
| nginx 경로 | web `WB_PRODUCTS`: 설치 제품은 경로, 미설치는 404 | `/api/board/**` → 404 |
| DB | db-init `WB_DATABASES` | `keycloak,authdb,orgdb,wikidb,almdb` |
| 버킷 | minio-init `WB_BUCKETS` | `member-avatars,wiki-attachments,alm-attachments` |
| 포털 런처 | `/workbase-products.json` | WorkPage·WorkTrack 타일 |

별칭 `workpage`·`worktrack`·`worktalk`·`workmate`도 받는다(저장은 `wiki`·`alm`·`board`·`agent`).

## 조합 규칙

| 규칙 | 이유 |
|---|---|
| `SEARCH_MODE`가 `lite`가 아니면 `wiki` 필요 | 검색은 위키만 색인한다 |
| `SEARCH_MODE=external`이면 `OPENSEARCH_URI` 필요 | |
| `DOCS=on`이면 `wiki` 필요 | 같은 이미지의 두 번째 인스턴스 |
| `TLS_MODE=external`이면 `TRUSTED_PROXY_CIDRS` 필요 | X-Forwarded-For 위조 방지 |
| `MAIL_MODE`가 `relay`·`full`이면 `MAIL_DOMAIN`·`MAIL_HOSTNAME` 필요 | |

위반하면 `config check`·`up`이 기동 전에 거부한다.

## 통합 검색 `SEARCH_MODE`

- `lite`(기본): 위키 내장 검색이다. 컨테이너가 늘지 않는다. "검색을 끈다"는 이 모드를 뜻하며, 검색이 없는 상태가 아니다.
- `opensearch`: `search-service`와 `opensearch`(Nori 한국어 분석기)를 추가한다. 약 2GiB가 더 들고 호스트에 `vm.max_map_count>=262144`가 필요하다(사전 점검).
- `external`: 고객 OpenSearch 클러스터를 쓴다. `search-service`만 추가한다.

게이트웨이가 이 값에서 검색 라우트 대상과 헬스 프로브를 정한다. compose에는 `SEARCH_SERVICE_URI` 기본값을 두지 않는다(스위치 무력화 방지).

## 메일 `MAIL_MODE`

- `none`: 메일을 보내지 않는다.
- `external`: 사내 SMTP를 쓴다. `MAIL_SEED_*`는 최초 1회 초기값이고, 이후 정본은 관리 화면이다.
- `relay`: Postfix 발송 전용 릴레이(`mail-relay`). 상위 SMTP가 있으면 `MAIL_RELAY_*`를 채운다.
- `full`: 자체 메일 서버(`mail`, docker-mailserver). 25·465·587·993 포트를 게시하며 DNS(MX·SPF·DKIM) 설정이 필요하다.

## 관측 `OBSERVABILITY`

`on`이면 Loki·Prometheus·Alloy·Grafana가 뜬다(약 1GiB). Grafana는 `https://<도메인>/grafana/`(`ADMIN_ALLOW_CIDRS`만)에 있고, 관리자 비밀번호는 `secrets.env`의 `GRAFANA_ADMIN_PASSWORD`다. 앱은 stdout JSON만 내고 Alloy가 수집한다.

## 공개 문서 `DOCS`

`on`이면 `docs-backend`(위키 이미지의 두 번째 인스턴스)가 뜨고, `/docs/`가 로그인 없이 읽기 전용으로 열린다. 쓰기는 내부 임포터 토큰(`DOCS_IMPORT_TOKEN`)으로만 할 수 있으며, nginx가 바깥에서 온 토큰 헤더를 지운다.

## 첫 릴리스에서 제외

- 이관 엔진(migration-service): `/api/migration/**`은 404다.
- 플랫폼 에이전트 러너(agent-runner): WorkMate는 "내 PC 러너"로 쓴다.
