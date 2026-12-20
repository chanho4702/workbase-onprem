# 메모리 산정

컨테이너마다 `mem_limit`이 있다. 사전 점검은 활성 서비스의 상한 합에 여유 1GiB를 더한 값을 호스트 메모리와 비교한다. 서비스별 상한은 `workbase.env`의 `<서비스>_MEM_LIMIT`(예: `WIKI_MEM_LIMIT=1g`)로 바꾼다. Java 서비스 힙은 상한의 50%다.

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

예를 들어 네 제품을 모두 넣고 lite 검색과 관측을 켜면 약 8.1GiB이므로 10GiB 이상 서버를 권장한다.
