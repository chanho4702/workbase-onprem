# WorkBase 온프렘 설치기

WorkBase(위키 **WorkPage**, 이슈 **WorkTrack**, 게시판 **WorkTalk**, AI 에이전트 **WorkMate**)를 고객 서버 한 대에 설치·운영하는 배포판이다. Docker Compose 기반이며 `install.sh` 한 번과 `workbase` CLI로 다룬다.

> **상태: M1(온라인 최소 기동) — 미리보기.** 인터넷이 되는 서버에서 설치·기동·진단까지 된다. 폐쇄망 번들, 업그레이드, 백업·복원은 아직 없다(아래 [로드맵](#로드맵)). 지금 그대로는 끝까지 설치되지 않는다. [알려진 제약](#알려진-제약)의 선행 작업이 먼저 끝나야 한다.

[English summary](#english-summary)

## 빠른 시작

```bash
git clone https://github.com/chanho4702/workbase-onprem.git
cd workbase-onprem
sudo ./install.sh                       # 대화형: 도메인·제품·TLS를 묻는다
```

비대화형(자동화·CI):

```bash
sudo ./install.sh --non-interactive --yes \
  --domain work.example.com \
  --products wiki,alm \
  --tls selfsigned \
  --admin-email ops@example.com
```

설치가 끝나면 다음 순서로 진행한다.

1. `https://<도메인>/wiki/`(또는 `/alm/`)에서 첫 관리자로 로그인한다. 임시 비밀번호를 바꾸고 "승인 대기" 화면이 보이면 정상이다.
2. `sudo workbase admin bootstrap --email <관리자 이메일>`를 실행해 조직 전역 관리자를 지정한다.
3. 언제든 `sudo workbase doctor`로 진단한다.

설치 화면과 플래그 전체는 [docs/install.md](docs/install.md)에 있다.

## 요구 사항

| 항목 | 최소 | 비고 |
|---|---|---|
| OS | Ubuntu 22.04/24.04 LTS, RHEL/Rocky/Alma 9 | x86_64(linux/amd64)만 지원 |
| 커널·cgroup | 5.4 이상, cgroup v2 | 메모리 상한 동작의 전제 |
| Docker | Engine 24 이상, Compose v2.24 이상 | rootful 권장(rootless는 경고) |
| 메모리 | 선택 조합의 상한 합 이상(미만이면 설치 중단), 상한 합×1.25+2GiB 권장(미만이면 경고) — 코어만 약 4.4GiB | 표: [docs/sizing.md](docs/sizing.md) |
| 디스크 | `/var/lib/docker`에 40GiB 이상 여유 | |
| 포트 | 80, 443 | 메일 full 모드만 25·465·587·993 추가 |
| 네트워크 | `ghcr.io`·`docker.io`·`quay.io`에 HTTPS 접근 | 폐쇄망 설치는 M2 |

설치기가 이 항목을 모두 사전 점검한다. 하드 실패는 건너뛸 수 없고, 소프트 경고는 `--skip-check <이름>`으로 넘길 수 있다.

## 제품과 옵션: 스위치 하나

`/etc/workbase/workbase.env`의 `WORKBASE_PRODUCTS` 한 값에서 compose 프로필, 게이트웨이 `PLATFORM_PRODUCTS`, nginx 경로(미설치 제품은 404), DB와 버킷이 모두 파생된다. 제품끼리 하드 의존은 없다.

| 값 | 제품 | 컨테이너 |
|---|---|---|
| `wiki` | WorkPage(위키) | wiki-backend, collaboration-service |
| `alm` | WorkTrack(이슈) | alm-backend |
| `board` | WorkTalk(게시판) | board-service |
| `agent` | WorkMate(AI 에이전트) | agent-service |

| 옵션 | 값 | 기본 |
|---|---|---|
| 통합 검색 `SEARCH_MODE` | `lite`(위키 내장) · `opensearch`(전용 엔진) · `external`(고객 클러스터) | `lite` |
| 메일 `MAIL_MODE` | `none` · `external` · `relay` · `full` | `none` |
| 관측 `OBSERVABILITY` | Loki·Prometheus·Alloy·Grafana(`/grafana/`) | `on` |
| 공개 문서 `DOCS` | `/docs/` 익명 읽기 인스턴스 | `off` |

코어(항상 설치): PostgreSQL, Valkey, MinIO, Keycloak, eureka, gateway, auth-server, org-service, web(nginx).

상세 설명은 [docs/products.md](docs/products.md)에 있다.

## 파일 배치

| 경로 | 내용 | 누가 고치나 |
|---|---|---|
| `/opt/workbase/releases/<버전>/` | 이 리포 스냅샷(compose·스크립트·lock) | 설치기만 |
| `/opt/workbase/current` | 현재 릴리스 심볼릭 링크 | 설치기만 |
| `/usr/local/bin/workbase` | CLI | |
| `/etc/workbase/workbase.env` | 사람이 고치는 설정. 비밀값은 없다 | 운영자 |
| `/etc/workbase/secrets.env` | 생성된 비밀값(권한 600) | 설치기, 교체는 M3 |
| `/etc/workbase/tls/` | 인증서 | 운영자·설치기 |
| `/var/lib/workbase/run/derived.env` | 파생값(공개 URL·issuer·프로필·이미지) | CLI가 매번 다시 씀 |

## CLI

```text
workbase up | down | restart <svc…> | status | logs [svc] [-f]
workbase doctor [--acceptance]        런타임 진단
workbase config check | show          설정 검증·compose 렌더 / 비밀 아닌 값 보기
workbase admin create | bootstrap     첫 관리자
workbase grpc status | check | monitor | enforce
workbase images pull | build | list
workbase version
```

`upgrade`·`rollback`·`backup`·`restore`·`bundle`·`load` 같은 아직 없는 명령은 거짓 성공 없이 종료 코드 3으로 "아직"이라고 알린다. 운영 절차는 [docs/operations.md](docs/operations.md)에 있다.

## 보안 기본값

- 호스트에 게시하는 포트는 80과 443뿐이다(메일 full 모드만 예외). 백엔드, DB, MinIO 콘솔, Grafana는 내부망에만 있다. Grafana는 `/grafana/`로 열리며 `ADMIN_ALLOW_CIDRS` 대역에서만 접근된다.
- 모든 비밀값은 설치 때 `openssl`로 생성하고 권한 600으로 둔다. 알려진 기본값이나 짧은 값이 있으면 기동을 거부한다.
- Keycloak은 같은 도메인의 `/auth`에 있다. 관리 콘솔과 master realm은 `ADMIN_ALLOW_CIDRS`에서만 열린다.
- 서비스 간 gRPC 토큰 검사는 `monitor`로 시작해 경고 0건을 확인한 뒤 `enforce`로 올린다. 빈 토큰으로 바로 enforce하지 않는다.
- 이미지 태그는 `versions.lock`으로 고정한다. `latest` 태그는 쓰지 않는다.

취약점 신고 방법은 [SECURITY.md](SECURITY.md)에 있다.

## 알려진 제약

이 리포는 M1이다. 아래 선행 작업은 이 리포 밖(원본 서비스 리포·패키지 설정)에서 끝나야 한다. 끝나기 전에 설치하면 표의 증상이 나타난다.

| ID | 선행 작업 | 끝나기 전 증상 | 우회 |
|---|---|---|---|
| **S1** | 서비스 이미지 패키지 7종(`eureka-server`·`gateway-server`·`auth-server`·`org-service`·`backend-server`·`search-service`·`agent-service`)을 GHCR **공개**로 전환 | `images pull` 단계에서 `unauthorized`·`denied`로 설치가 멈춘다. 설치기가 S1을 안내한다 | 없음(인증 pull은 지원하지 않음) |
| **S2** | 프론트 dist 운반 이미지(`ghcr.io/chanho4702/{wiki-front,alm-front,myfront}-dist:<tag>`) 발행 | web 이미지 빌드가 실패한다. `--allow-missing-ui`를 주면 위키·ALM 경로에 "화면 미포함" 안내가 뜨고 API만 동작한다. `doctor`는 경고, `doctor --acceptance`(설치 인수 스모크)는 실패로 본다 | `--allow-missing-ui`(시험용) |
| **S3** | 포털(myFront) 온프렘 모드 | 포털 `/`은 내장 임시 앱 런처다. WorkTalk·WorkMate는 화면 없이 API만 동작한다 | 없음 |
| **S5** | Keycloak React 테마 jar를 릴리스 자산으로 발행(`versions.lock`의 `keycloak-theme`) | 로그인 화면이 이 리포의 CSS 테마(`platform`)로 나온다. 기능 차이는 없다 | 자동 폴백 |
| **S7** | agent-service의 하네스 경로 기본값이 개발 머신 경로다 | compose가 빈 값으로 덮는다. 하네스 번들 기능은 비활성(WARN 로그 1줄)이다 | 적용됨 |
| **S8** | `versions.lock`의 digest가 아직 비어 있다(M2에서 채움) | pull이 태그 기준이다. 태그를 다시 밀면 내용이 바뀔 수 있다 | M2 |

그 밖의 제약은 다음과 같다.

- **첫 릴리스에서 빠진 것:** 이관 엔진(migration-service, 경로는 404), 플랫폼 에이전트 러너(agent-runner). WorkMate는 "내 PC 러너"만 쓸 수 있다.
- **Keycloak `/auth` 경로:** E2E에서 같은 도메인 경로 방식이 막히면 서브도메인(`auth.<도메인>`)으로 폴백한다. 절차는 [docs/tls.md](docs/tls.md#keycloak-서브도메인-폴백)에 있다.
- **realm 이름 `workbase`:** 앱이 realm 이름을 가정하는 곳이 발견되면 원본 realm 이름 `sso-demo`로 폴백한다(`KC_REALM=sso-demo`, 첫 설치 전에만 가능).
- **자체 빌드 이미지:** `workbase-web`·`workbase-keycloak`·`workbase-opensearch`는 M1에서 설치 서버가 직접 빌드한다(인터넷 필요). M2부터는 서명된 사전 빌드 이미지로 바꾼다.
- **단일 아키텍처:** linux/amd64만 지원한다.

## 로드맵

| 단계 | 내용 |
|---|---|
| **M1(지금)** | 온라인 최소 기동: 제품·옵션 스위치, 비밀값 생성, TLS 4모드, 첫 관리자, gRPC monitor→enforce, doctor, CI(shellcheck·렌더 매트릭스·gitleaks) |
| M2 | 폐쇄망 번들(`bundle`/`load`), digest 고정·서명(cosign), SBOM, 사전 빌드 web/keycloak 이미지, 사내 레지스트리 미러 |
| M3 | `upgrade`/`rollback`, `backup`/`restore`, `products add/remove`, `reconfigure`, 비밀값 교체, 라이선스 키 |

변경 이력은 [CHANGELOG.md](CHANGELOG.md)에 있다.

## 라이선스

이 리포(설치 스크립트·compose·설정)는 [MIT](LICENSE)다. 설치되는 서드파티 구성 요소와 그 라이선스(MinIO·Grafana·Loki의 AGPL-3.0 포함)는 [NOTICE.md](NOTICE.md)에 있다.

---

## English summary

**WorkBase on-prem installer**: a Docker Compose distribution that installs WorkBase (WorkPage wiki, WorkTrack issue tracking, WorkTalk board, WorkMate AI agents) on a single customer server.

- **Status:** M1 preview (online install only). It does not complete end to end until the prerequisites in *Known constraints* are done: S1 public service images and S2 frontend dist images.
- **Install:** `sudo ./install.sh --non-interactive --yes --domain <host> --products wiki,alm --tls selfsigned --admin-email <email>`
- **One switch:** `WORKBASE_PRODUCTS` (`wiki`,`alm`,`board`,`agent`) drives compose profiles, the gateway `PLATFORM_PRODUCTS`, nginx routes (uninstalled products return 404), databases and buckets. Options: `SEARCH_MODE`, `MAIL_MODE`, `OBSERVABILITY`, `DOCS`.
- **Security defaults:** only ports 80/443 are published. Secrets are generated with `openssl` (mode 600) and known defaults are refused. Keycloak runs under `/auth` with its admin console restricted to `ADMIN_ALLOW_CIDRS`. Service-to-service gRPC tokens roll out monitor → enforce. Image tags are pinned in `versions.lock`.
- **CLI:** `workbase up|down|status|logs|doctor|config|admin|grpc|images|version`. Commands that do not exist yet (`upgrade`, `backup`, `restore`, `bundle`, `load`) exit with code 3 and a "not yet" message.
- **License:** MIT for this repository. Third-party components keep their own licenses (see NOTICE.md; MinIO, Grafana and Loki are AGPL-3.0 and run as unmodified upstream images).
