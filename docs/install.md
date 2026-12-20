# 설치

## 1. 준비

- 요구 사항은 [README](../README.md#요구-사항)를 본다. 설치기가 모두 점검하므로 먼저 `--dry-run`으로 확인하면 편하다.
- DNS: `WORKBASE_DOMAIN`이 이 서버를 가리켜야 한다. 사용자 PC에서 그 이름으로 접속한다. IP로 써도 되지만 TLS는 `selfsigned`로 해야 한다.
- 인증서(`--tls provided`): 체인을 포함한 `fullchain.pem`과 `privkey.pem`. 설치기가 키 쌍 일치와 만료를 확인한다.

```bash
sudo ./install.sh --dry-run --non-interactive \
  --domain work.example.com --products wiki,alm --tls selfsigned
```

드라이런은 임시 디렉터리에 설정을 만들어 사전 점검과 compose 렌더까지만 하고, `/etc`·`/var`·도커는 건드리지 않는다.

## 2. 설치 흐름

| 단계 | 하는 일 | 실패하면 |
|---|---|---|
| 답 모으기 | 플래그 > 기존 설정 > 질문(대화형) > 기본값 | 필수 값 누락·형식 오류에서 즉시 종료 |
| 설정 파일 | `/etc/workbase/workbase.env`(없으면 `.env.example` 복사), 빠진 키만 채움 | 기존 값과 다른 플래그는 거부(조용히 바꾸지 않음) |
| 비밀값 | `/etc/workbase/secrets.env` 빠진 키만 생성(600) | |
| TLS | 모드별 설치·생성·검증 | 키 불일치·만료 |
| 파생·렌더 | `derived.env`, realm 렌더 | 조합 규칙 위반(예: wiki 없이 opensearch) |
| 사전 점검 | 하드·소프트 점검 | 하드 실패는 종료, 소프트는 확인(또는 `--yes`) |
| 릴리스 배치 | `/opt/workbase/releases/<버전>` + `current` + `/usr/local/bin/workbase` | |
| 이미지 | `versions.lock`대로 pull, 자체 이미지 빌드 | S1·S2 안내([알려진 제약](../README.md#알려진-제약)) |
| 첫 기동 | `workbase up`(전 서비스 healthy 대기, 기본 15분) | 실패한 서비스와 일회성 작업 종료 코드 표시 |
| 첫 관리자 | `--admin-email`이 있으면 Keycloak 계정 생성(임시 비밀번호) | |
| 인수 스모크 | `workbase doctor --acceptance` | 설치는 남기고 실패 보고 |
| gRPC | monitor 경고 0(2분 관찰)이면 enforce | 경고가 있으면 monitor 유지 + 안내 |

재실행은 안전하다. 기존 설정과 비밀값은 다시 만들지 않으며, 같은 명령을 다시 돌리면 빠진 단계만 이어 간다.

## 3. 플래그

`./install.sh --help`가 정본이다. 자주 쓰는 조합은 다음과 같다.

```bash
# 사내 CA 인증서
sudo ./install.sh --domain work.example.com --products wiki,alm,board,agent \
  --tls provided --cert ./fullchain.pem --key ./privkey.pem --admin-email ops@example.com

# 앞단 L7 로드밸런서가 TLS 종단
sudo ./install.sh --domain work.example.com --products wiki \
  --tls external --trusted-proxies 10.10.0.0/24

# PoC(HTTP 전용 — 로그인 쿠키 Secure 꺼짐)
sudo ./install.sh --domain 192.0.2.10 --products wiki --tls off --insecure-http
```

자동화에서는 `--non-interactive --yes`를 함께 쓰고, 임시 비밀번호를 받을 파일을 `--admin-password-file`로 준다.

## 4. 첫 관리자

1. `workbase admin create --email ops@example.com`을 실행하면 Keycloak realm에 사용자가 생긴다(realm 역할 `ADMIN`, 임시 비밀번호).
   - 임시 비밀번호는 **제어 터미널에만** 보이거나 `--password-file <경로>`(권한 600, 계정을 바꾸기 전에 먼저 씀)로 받는다. 둘 다 없으면(CI·`nohup` 등) 아무것도 바꾸지 않고 멈춘다 — 표준출력·로그로는 내보내지 않는다.
   - 다시 실행해도 안전하다: 이미 있으면 ADMIN 역할·활성 상태를 보장하고 **기존 비밀번호는 바꾸지 않는다**(같은 `--password-file`의 기존 내용도 그대로 둔다 — 새 비밀번호를 실제로 설정했을 때만 파일을 바꾼다). 자격증명 조회가 실패하면 비밀번호를 건드리지 않고 멈춘다. 같은 이메일이 다른 사용자명에 묶여 있거나 사용자명이 다른 이메일로 이미 있으면 멈춘다.
2. 그 사람이 로그인한다 — 설치 안내에 나온 주소(`/wiki/`·`/alm/`, 화면이 없는 조합이면 `/oauth2/authorization/keycloak`). 이때 WorkBase 계정(auth)이 생기고, 조직 미등록이라 "승인 대기" 화면이 보인다.
3. `workbase admin bootstrap --email ops@example.com`을 실행하면 지정 대상을 확인한다 — Keycloak에서 그 이메일 사용자가 정확히 1명이고 활성·ADMIN 역할인지 보고, 그 **Keycloak subject**(토큰 `sub`)로 auth 계정을 찾는다(이메일로 찾지 않는다 — auth의 이메일은 유일하지 않고 다른 로그인 경로로 같은 이메일이 생길 수 있다). 확인되면 `PLATFORM_BOOTSTRAP_ADMIN_ID`로 지정하고 org-service를 재생성한다. org-service가 준비되지 않으면 설정과 실행 중 컨테이너를 이전 값으로 되돌린다 — 다만 새 값으로 잠시 기동했다면 전역 관리자 부여가 이미 DB에 기록됐을 수 있어 그 사실을 따로 알린다(되돌림은 설정·컨테이너만). org-service가 전역 관리자를 부여하고 승인 대기를 푼다.
4. 다시 로그인하면 관리 화면이 열린다.

## 5. 제거

`workbase uninstall`은 M3다. 지금은 수동으로 지운다(데이터가 지워지니 주의).

```bash
sudo workbase compose down -v                 # 컨테이너·볼륨(데이터)까지 삭제 — 설치기와 같은 프로젝트·env 파일로
sudo rm -rf /opt/workbase /etc/workbase /var/lib/workbase /usr/local/bin/workbase
```
