# NOTICE / THIRD-PARTY

이 리포의 설치 스크립트·compose·설정 파일은 MIT 라이선스다([LICENSE](LICENSE)).
설치기는 아래 서드파티 구성 요소를 **각자의 업스트림 이미지 그대로**(수정 없이) 받아 별도 컨테이너로 실행한다. 이 리포는 그 바이너리를 재배포하지 않는다(M2 오프라인 번들은 이미지를 그대로 담는다).
정확한 버전은 [versions.lock](versions.lock)에 있다.

| 구성 요소 | 용도 | 라이선스 | 비고 |
|---|---|---|---|
| PostgreSQL | 데이터베이스 | PostgreSQL License | |
| Valkey | 캐시·Redis Streams 이벤트 | BSD-3-Clause | Redis 7.2 호환 포크. Redis(RSALv2/SSPL) 대신 고객 배포판에 사용 |
| MinIO / mc | 첨부·아바타 객체 저장 | **AGPL-3.0** | 수정 없는 업스트림 이미지를 별도 프로세스로 실행. 내부망 전용, 콘솔 비공개 |
| Keycloak | 인증(OIDC) | Apache-2.0 | `images/keycloak`에서 빌드 옵션만 굳힌 파생 이미지(코드 수정 없음) |
| nginx | 웹 진입점 | BSD-2-Clause | `images/web`에서 설정·정적 파일만 추가 |
| OpenSearch + analysis-nori | 통합 검색(선택) | Apache-2.0 | `images/opensearch`에서 공식 플러그인만 설치 |
| Grafana | 관측 대시보드(선택) | **AGPL-3.0** | 수정 없는 업스트림 이미지 |
| Grafana Loki | 로그 저장(선택) | **AGPL-3.0** | 수정 없는 업스트림 이미지 |
| Grafana Alloy | 로그·메트릭 수집(선택) | Apache-2.0 | |
| Prometheus | 메트릭 저장(선택) | Apache-2.0 | |
| boky/postfix | 메일 발송 릴레이(선택) | MIT | |
| docker-mailserver | 자체 메일 서버(선택) | MIT | 포함된 Postfix·Dovecot 등은 각자의 라이선스 |
| Eclipse Temurin(JRE) | WorkBase Java 서비스 런타임 | GPL-2.0 with Classpath Exception | WorkBase 서비스 이미지의 베이스 |
| Node.js | collaboration-service 런타임 | MIT | |

## AGPL-3.0 구성 요소에 대해

MinIO·Grafana·Loki는 AGPL-3.0이다. WorkBase는 이들을 **수정하지 않고** 네트워크 프로토콜(S3 API·HTTP)로만 사용한다. 각 구성 요소의 소스는 업스트림에서 받을 수 있다.

- MinIO: https://github.com/minio/minio
- Grafana: https://github.com/grafana/grafana
- Loki: https://github.com/grafana/loki

관측 스택은 `OBSERVABILITY=off`로 설치하지 않을 수 있다.

## 상표

WorkBase, WorkPage, WorkTrack, WorkTalk, WorkMate는 이 프로젝트의 제품명이다. 위 표의 이름과 로고는 각 소유자의 상표이며, 여기 표기는 출처 고지 목적이다. 제휴나 보증을 뜻하지 않는다.
