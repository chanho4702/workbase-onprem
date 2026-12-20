# 메모리 산정

컨테이너마다 `mem_limit`이 있다. 사전 점검(`lib/preflight.sh`)은 활성 서비스의 상한 합(N)을 호스트 메모리와 비교한다 — 메모리가 N보다 작으면 **설치를 멈추고**(하드 점검), N×1.25+2GiB보다 작으면 **경고**만 한다(OS·도커·페이지 캐시 여유). 서비스별 상한은 `workbase.env`의 `<서비스>_MEM_LIMIT`(예: `WIKI_MEM_LIMIT=1g`)로 바꾼다. Java 서비스 힙은 상한의 50%다.

| 묶음 | 서비스(기본 상한) | 합계 |
|---|---|---|
| 코어(항상) | postgres 768m · keycloak 768m · valkey 256m · minio 384m · eureka 384m · gateway 640m · auth-server 512m · org-service 640m · web 128m | 약 4.4GiB |
| WorkPage | wiki-backend 768m × `WIKI_REPLICAS` · collaboration-service 160m × `COLLABORATION_REPLICAS` | 약 0.9GiB |
| WorkTrack | alm-backend 768m | 0.75GiB |
| WorkTalk | board-service 448m | 0.44GiB |
| WorkMate | agent-service 640m | 0.63GiB |
| 검색 opensearch | opensearch 1536m · search-service 448m | 약 1.9GiB |
| 검색 external | search-service 448m | 0.44GiB |
| 관측 | loki 320m · prometheus 256m · alloy 256m · grafana 192m | 약 1GiB |
| 공개 문서 | docs-backend 448m | 0.44GiB |
| 메일 | relay 128m / full 1g | |

예를 들어 네 제품을 모두 넣고 lite 검색과 관측을 켜면 상한 합이 약 8.1GiB다 — 8.1GiB 미만이면 설치가 멈추고, 경고 없이 쓰려면 약 12.2GiB(8.1×1.25+2)가 필요하므로 16GiB 서버를 권장한다.
