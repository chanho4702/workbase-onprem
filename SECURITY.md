# 보안 정책

## 취약점 신고

공개 이슈로 올리지 말고 GitHub **Security Advisories**(이 리포 → Security → Report a vulnerability)로 비공개 신고한다.
영향 범위(버전·설정·제품 조합), 재현 절차, 가능하면 영향 평가를 함께 적는다. 접수 확인은 영업일 기준 5일 안에 한다.

## 지원 버전

| 버전 | 지원 |
|---|---|
| 0.1.x(M1 미리보기) | 보안 수정만 |

## 범위

- 이 리포의 설치 스크립트, compose, nginx·Keycloak 설정, CLI.
- WorkBase 서비스 자체의 취약점도 여기로 신고하면 해당 서비스 리포로 전달한다.
- 서드파티 구성 요소(Keycloak·PostgreSQL·MinIO 등)의 취약점은 각 업스트림에 신고한다. 그 버전을 `versions.lock`에서 올리는 일은 여기서 한다.

## 운영자 참고

- `/etc/workbase/secrets.env`는 권한 600이어야 한다. 백업에 포함할 때는 암호화한다.
- `workbase doctor`가 비밀값 권한·기본값·인증서 만료·gRPC 토큰 경고를 점검한다.
