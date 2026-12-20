# 변경 이력

형식은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/), 버전은 [SemVer](https://semver.org/lang/ko/)를 따른다.

## [Unreleased]

## [0.1.0] — M1 미리보기(미발행)

### 추가
- `install.sh`: 사전 점검(OS·커널·cgroup v2·메모리·디스크·포트·서브넷·Docker/Compose 버전), 대화형·비대화형 설치, 비밀값 생성(권한 600), TLS 4모드(provided·selfsigned·external·off), realm 렌더, 첫 기동, 첫 관리자, 인수 스모크, gRPC monitor 경고 0 확인 후 enforce.
- `workbase` CLI: `up`·`down`·`restart`·`status`·`logs`·`doctor [--acceptance]`·`config check|show`·`admin create|bootstrap`·`grpc`·`images`·`version`. 아직 없는 명령은 종료 코드 3.
- compose: 상위 파일 + include 분할, 제품 프로필 4종(wiki·alm·board·agent), 옵션 프로필(search·search-engine·mail-relay·mail-full·obs·docs), 단일 스위치 `WORKBASE_PRODUCTS`에서 프로필·`PLATFORM_PRODUCTS`·nginx 경로·DB·버킷 파생, 서비스별 mem_limit·healthcheck, 호스트 포트 80/443만, 고정 서브넷, 멱등 db-init.
- `images/web`: nginx + 프론트 dist, 기동 때 도메인·TLS·제품 게이팅 렌더, 보안 헤더, 내장 임시 앱 런처.
- `images/keycloak`: `start --optimized` 전용, `/auth` 경로, 테마 주입 자리(React 테마 jar 또는 CSS 테마 폴백).
- `versions.lock`: 이미지 태그 고정(digest는 M2).
- CI: shellcheck, compose 렌더 매트릭스(조합 11 + 거부 4), gitleaks·금지 패턴, E2E(수동 실행 전용).
- 고객 배포판의 Redis를 Valkey(BSD)로 대체.
