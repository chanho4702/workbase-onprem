# AGENTS.md

이 리포의 규약은 [CLAUDE.md](CLAUDE.md)에 있다. 리뷰할 때 특히 다음을 확인한다.

1. 운영 머신 고유값이나 비밀값이 들어가지 않았는가(공개 리포).
2. 이미지 참조가 `versions.lock`에만 있는가.
3. 설정 키 추가가 `env/schema.tsv`·`.env.example`·compose에 함께 반영됐는가.
4. 제품 스위치(`WORKBASE_PRODUCTS`)에서 파생되는 값(프로필·`PLATFORM_PRODUCTS`·nginx 경로)이 어긋나지 않는가.
5. 아직 없는 기능이 거짓 성공을 내지 않는가(종료 코드 3).
