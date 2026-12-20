# CLAUDE.md — workbase-onprem

WorkBase 고객 온프렘 설치기(공개 리포). bash(install.sh·bin/workbase·lib/) + Docker Compose + nginx/Keycloak 이미지 정의.

## 규칙
- **공개 리포다.** 운영 머신 고유값(로컬 경로·개발 포트·사설 IP·사용자명·실제 비밀번호)을 넣지 않는다. `scripts/forbidden-patterns.sh`와 gitleaks가 CI에서 막는다.
- 비밀값은 커밋하지 않는다. `.env.example`에는 비밀 키가 없고, 비밀값은 설치 때 생성된다(`env/schema.tsv`의 `secret` 행).
- 이미지 참조는 `versions.lock`에만 둔다. compose 파일에 이미지 리터럴·`latest`를 쓰지 않는다(렌더 단언이 막는다).
- 설정 키를 추가하면 `env/schema.tsv`·`.env.example`(config 키)·compose를 함께 고친다.
- 셸은 `set -Eeuo pipefail`, shellcheck 경고 0. 비밀값을 argv·로그로 흘리지 않는다(`docker exec -e VAR` 패스스루).
- 확정 설계 결정(되돌리지 않음): 로그인은 Keycloak OIDC 리다이렉트, 앱 로그는 stdout JSON → Alloy → Loki, DB는 PostgreSQL, 이벤트는 Redis Streams(고객판 Valkey), 검색·메일은 모드 스위치 하나, gRPC 토큰은 monitor → enforce, `SEARCH_SERVICE_URI`를 compose 기본값으로 두지 않는다.

## 검증
```bash
for f in install.sh bin/workbase lib/*.sh scripts/*.sh; do bash -n "$f"; done
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x install.sh bin/workbase lib/*.sh scripts/*.sh
scripts/render-matrix.sh          # 제품·옵션 조합 렌더 + 단언
scripts/forbidden-patterns.sh     # 운영 머신 값 0건
```
