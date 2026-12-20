#!/bin/sh
# db-init — 선택 제품의 DB를 멱등하게 만든다(매 `workbase up`마다 postgres healthy 뒤에 한 번 돈다).
# CREATE DATABASE는 IF NOT EXISTS·트랜잭션을 못 쓰므로 \gexec로 "없을 때만 실행"을 만든다(메타명령이라 -c가 아니라 stdin).
# 각 DB에 pg_stat_statements 확장을 만든다(느린 질의 진단) — 확장 객체는 Flyway "빈 스키마" 판정에서 빠진다.
# 입력: WB_DATABASES(쉼표, CLI 파생), PGHOST·PGUSER·PGPASSWORD.
set -eu
: "${WB_DATABASES:?WB_DATABASES가 비어 있다}"
for db in $(printf '%s' "$WB_DATABASES" | tr ',' ' '); do
  case "$db" in
    ''|*[!a-z0-9_]*) echo "[db-init] 잘못된 DB 이름: $db" >&2; exit 1 ;;
  esac
  printf "SELECT 'CREATE DATABASE %s' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '%s')\\\\gexec\n" "$db" "$db" \
    | psql -X -q -v ON_ERROR_STOP=1 -d postgres -f -
  psql -X -q -v ON_ERROR_STOP=1 -d "$db" -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" >/dev/null
  echo "[db-init] $db 준비"
done
