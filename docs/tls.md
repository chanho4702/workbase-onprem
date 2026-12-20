# TLS와 공개 주소

공개 URL은 `TLS_MODE`·`WORKBASE_DOMAIN`·`HTTPS_PORT`에서 파생된다. 표준 포트면 포트를 생략한다. Keycloak의 `KC_HOSTNAME`, issuer, 앱의 리다이렉트 주소가 모두 이 한 값을 따른다.

| 모드 | web 동작 | 공개 URL | 쿠키 Secure |
|---|---|---|---|
| `provided` | 443 TLS(`/etc/workbase/tls/fullchain.pem`·`privkey.pem`), 80은 301 | `https://도메인` | 켬 |
| `selfsigned` | 같음. 설치기가 내부 CA(10년)와 서버 인증서(825일)를 생성 | `https://도메인` | 켬 |
| `external` | 80만, 앞단 LB가 TLS 종단. `TRUSTED_PROXY_CIDRS`의 X-Forwarded-For만 신뢰 | `https://도메인` | 켬 |
| `off` | 80만(PoC·CI) | `http://도메인` | 끔 |

`external`·`off` 모드에서 443은 루프백(127.0.0.1)에만 묶인다.

## 인증서 교체(provided)

```bash
sudo cp new-fullchain.pem /etc/workbase/tls/fullchain.pem
sudo cp new-privkey.pem  /etc/workbase/tls/privkey.pem && sudo chmod 600 /etc/workbase/tls/privkey.pem
sudo workbase restart web
```

`workbase tls renew`(키 쌍 검증 포함)는 M3에 들어간다. `doctor`가 만료 30일 전부터 경고한다.

## selfsigned: 사용자 PC 신뢰

`/etc/workbase/tls/ca.crt`를 사용자 PC나 사내 GPO로 신뢰 루트에 배포한다. 서버 인증서는 825일마다 다시 만들어야 하며, 기존 파일을 지우고 `install.sh`를 다시 실행하면 된다(CA는 유지된다).

## HSTS

`HSTS=on`이면 1년짜리 `Strict-Transport-Security`를 붙인다. 브라우저가 1년 동안 HTTPS만 쓰게 되므로 인증서 운영이 안정된 뒤에 켠다.

## Keycloak 서브도메인 폴백

기본값은 같은 도메인의 `/auth` 경로다(SSO 쿠키·CSP·리다이렉트가 단순하다). 고객 환경(WAF·LB 경로 규칙 등)에서 경로 방식이 막히면 서브도메인으로 바꾼다. M1에서는 수동 절차이고, M3에 `reconfigure`로 들어간다.

1. `auth.<도메인>` DNS와 인증서(SAN)를 준비한다.
2. Keycloak 이미지를 `KC_HTTP_RELATIVE_PATH=/`로 다시 빌드한다(`images/keycloak/Dockerfile`).
3. web에 `server_name auth.<도메인>` 서버 블록을 추가해 `keycloak:8080`으로 프록시한다.
4. `KC_HOSTNAME`·`KEYCLOAK_FRONT_ISSUER`·`KEYCLOAK_ISSUER_URI`의 `/auth`를 뺀 값으로 덮는다(`compose/core.yml`).

이 폴백은 E2E에서 경로 방식이 실패할 때만 쓴다. 기본 경로로 되돌릴 이유가 없으면 바꾸지 않는다.
