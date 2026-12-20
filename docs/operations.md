# 운영

## 매일 쓰는 명령

```bash
sudo workbase status                 # 릴리스·제품·모드·컨테이너 상태
sudo workbase doctor                 # 진단(설정·컨테이너·경로·Keycloak issuer·gRPC 경고·OOM·디스크·인증서·시계)
sudo workbase doctor --acceptance    # 인수 기준(설치 직후와 같은 판정 — 경고도 실패로 보는 항목이 있다)
sudo workbase logs gateway -f --since 10m
sudo workbase restart wiki-backend   # 이 설치에서 활성인 서비스만 지정할 수 있다(그 서비스만 healthy 대기)
sudo workbase up postgres            # 부분 기동 — 지정 서비스와 그 depends_on만 기다린다(전체 판정은 인자 없는 up·doctor --acceptance)
```

관리 명령(`up`·`restart`·`config check`·`admin`·`grpc`(status·check 포함)·`images`·`doctor`·`compose`)은 한 번에 하나만 돈다(`/var/lib/workbase/.lock`). `install.sh`가 도는 동안에도 막힌다.

CLI는 `docker compose`를 **깨끗한 환경**으로 부른다(도커 접속·프록시 변수만 남기고 나머지는 지운다 — 값을 프로세스 인수로 옮기지 않으므로 인증 프록시 URL도 `ps`에 보이지 않는다) — 운영자 셸에 남은 `COMPOSE_PROFILES`·`*_IMAGE`·`PLATFORM_GRPC_TOKEN`·`HTTP_PORT` 같은 변수는 무시되고 세 env 파일(`workbase.env`·`secrets.env`·`derived.env`)만 쓰인다. 렌더 결과(서비스 집합·이미지·포트·gRPC 토큰·모드)는 기동 전에 설정과 다시 대조한다. 그래서 `docker compose`를 직접 부르지 말고 `sudo workbase compose …`를 쓴다.

## 설정 바꾸기

1. `/etc/workbase/workbase.env`를 고친다(키 목록은 `.env.example` 주석).
2. `sudo workbase config check`로 검증과 compose 렌더를 확인한다. 비밀값은 출력되지 않는다.
3. `sudo workbase up`으로 바뀐 서비스만 재생성한다.

`doctor`는 기대 서비스 전부(제품·검색·메일·관측·문서, 레플리카 수까지)가 running+healthy인지, 스위치에 없는 서비스가 떠 있지 않은지, 게이트웨이 컨테이너의 `PLATFORM_PRODUCTS`가 스위치와 같은지, 로그인 진입(`/oauth2/authorization/keycloak`)이 공개 URL의 Keycloak 인가 엔드포인트로 가는지 확인한다. 로그인부터 화면·로그아웃까지의 브라우저 E2E는 아직 없다(서비스 이미지 공개 S1·화면 dist S2 이후).

첫 설치 때만 반영되는 값은 `KC_REALM`·`GOOGLE_CLIENT_ID`(realm import)와 `WORKBASE_SUBNET`(네트워크 생성)이다. 도메인을 바꾸면 Keycloak 클라이언트 주소도 바꿔야 한다(`reconfigure domain`, M3).

## gRPC 토큰 검사

```bash
sudo workbase grpc status            # 모드와 최근 10분 경고 수
sudo workbase grpc check             # 2분 관찰, 경고 0이면 성공
sudo workbase grpc enforce           # check 통과 시에만 enforce로 올림
sudo workbase grpc monitor           # 되돌리기
```

판정은 "로그를 못 읽었으니 0건"으로 넘어가지 않는다 — 컨테이너·로그 조회 실패, 검사 대상(org-service, 설치된 wiki-backend·alm-backend)이 안 떠 있음, 기동 때 토큰이 비어 있었다는 메시지는 모두 실패다. 모드는 `workbase.env` 값이 아니라 **org-service 기동 로그의 실제 모드**로 확인한다. 검사 대상 중 하나라도 `OFF`면 경고 0을 믿지 않고 거부한다(OFF는 호출을 보지 않는다). 설치 재실행에서 이미 enforce인 경우도 실제 ENFORCE 기동이 확인돼야 "already"로 보고, 확인 못 하면 `unverified`다.

`enforce`는 경고 0 확인 → 전환 → org-service가 ENFORCE로 떴는지 확인(아니면 이전 모드로 되돌림) → 전환 직후 경고 0(아니면 monitor로 되돌림) → 인수 스모크 순으로 진행하고, 하나라도 실패하면 종료 코드 1이다. `install.sh --grpc-enforce`(또는 `--yes`)로 요청했는데 enforce에 도달하지 못하면 설치도 실패로 끝난다.

## 이미지

```bash
sudo workbase images list            # 이 설치가 쓰는 이미지와 로컬 존재 여부
sudo workbase images pull            # versions.lock대로 다시 받기
sudo workbase images build --force   # web·keycloak(·opensearch) 다시 빌드
```

## 장애 대응

| 증상 | 확인 |
|---|---|
| 설치가 `images pull`에서 `unauthorized` | 알려진 제약 S1(서비스 이미지 비공개) |
| web 빌드 실패 "화면 dist 이미지를 쓸 수 없습니다" | S2. 시험이면 `--allow-missing-ui` |
| 로그인 후 `/auth/...`에서 오류·리다이렉트 반복 | `doctor`의 Keycloak issuer 행. 공개 URL과 issuer가 같아야 한다 |
| 모든 API가 502 | `workbase status`로 gateway를 확인한다. nginx는 업스트림 주소를 5초마다 다시 찾는다 |
| `OOMKilled` | `doctor`가 표시한다. `<서비스>_MEM_LIMIT`을 올리고 `workbase up` |
| db-init·minio-init 실패 | `workbase logs db-init`. 멱등이므로 원인을 고친 뒤 `workbase up` |
| `install.sh`가 "기존 설치의 비밀값이 없습니다"로 멈춤 | `secrets.env`가 지워졌거나 키가 빠졌다. 새로 만들면 기존 DB 비밀번호·암호문과 어긋나므로 백업에서 복원한다. 데이터를 버리는 경우에만 `--regenerate-missing-secrets` |

## 아직 없는 것(M2·M3)

`upgrade`·`rollback`·`backup`·`restore`·`bundle`·`load`·`products add|remove`·`reconfigure`·`secrets rotate`·`tls renew`·`uninstall`·`license`는 종료 코드 3과 함께 "아직"을 알린다.

## 비밀값

`/etc/workbase/secrets.env`(600)는 설치 때 생성된다. 어떤 키를 만들었는지는 값 없이 `/var/lib/workbase/secrets.keys`에 기록한다 — 나중에 키가 사라지면(파일 유실·손 편집) 조용히 새 값을 만들지 않고 멈추기 위해서다. 비밀값 파일은 **암호화해서 따로 백업**한다(DB 덤프만으로는 복원할 수 없다).

비밀값은 프로세스 인수로 넘기지 않는다: Valkey 비밀번호는 컨테이너 안 600 설정 파일로, MinIO 초기화는 `MC_HOST_*` 환경변수로, Keycloak 관리 명령은 `KC_CLI_PASSWORD` 환경변수 패스스루로 넘긴다(호스트 `ps`에 보이지 않는다).

## 관측(OBSERVABILITY=on)

Alloy는 compose 프로젝트 `workbase`의 컨테이너만 수집한다(같은 호스트의 다른 컨테이너 로그·메트릭은 모으지 않는다). 다만 컨테이너 발견을 위해 도커 소켓을 붙이며, **`:ro` 마운트는 도커 API 권한을 줄이지 못한다** — Alloy 컨테이너가 침해되면 호스트 도커를 제어할 수 있다는 뜻이다. 이 위험을 받아들이기 어려우면 `OBSERVABILITY=off`로 두고 사내 수집기를 쓴다.

그때까지 데이터를 보호하려면 PostgreSQL 덤프와 볼륨 스냅숏을 직접 받는다.

```bash
sudo workbase compose exec -T postgres pg_dumpall -U workbase | gzip > workbase-$(date +%F).sql.gz
```
