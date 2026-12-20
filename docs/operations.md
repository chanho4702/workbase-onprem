# 운영

## 매일 쓰는 명령

```bash
sudo workbase status                 # 릴리스·제품·모드·컨테이너 상태
sudo workbase doctor                 # 진단(설정·컨테이너·경로·Keycloak issuer·gRPC 경고·OOM·디스크·인증서·시계)
sudo workbase logs gateway -f --since 10m
sudo workbase restart wiki-backend
```

## 설정 바꾸기

1. `/etc/workbase/workbase.env`를 고친다(키 목록은 `.env.example` 주석).
2. `sudo workbase config check`로 검증과 compose 렌더를 확인한다. 비밀값은 출력되지 않는다.
3. `sudo workbase up`으로 바뀐 서비스만 재생성한다.

첫 설치 때만 반영되는 값은 `KC_REALM`·`GOOGLE_CLIENT_ID`(realm import)와 `WORKBASE_SUBNET`(네트워크 생성)이다. 도메인을 바꾸면 Keycloak 클라이언트 주소도 바꿔야 한다(`reconfigure domain`, M3).

## gRPC 토큰 검사

```bash
sudo workbase grpc status            # 모드와 최근 10분 경고 수
sudo workbase grpc check             # 2분 관찰, 경고 0이면 성공
sudo workbase grpc enforce           # check 통과 시에만 enforce로 올림
sudo workbase grpc monitor           # 되돌리기
```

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

## 아직 없는 것(M2·M3)

`upgrade`·`rollback`·`backup`·`restore`·`bundle`·`load`·`products add|remove`·`reconfigure`·`secrets rotate`·`tls renew`·`uninstall`·`license`는 종료 코드 3과 함께 "아직"을 알린다.

그때까지 데이터를 보호하려면 PostgreSQL 덤프와 볼륨 스냅숏을 직접 받는다.

```bash
sudo workbase compose exec -T postgres pg_dumpall -U workbase | gzip > workbase-$(date +%F).sql.gz
```
