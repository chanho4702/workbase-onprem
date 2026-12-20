#!/usr/bin/env bash
# scripts/lock-ref.sh <키> — versions.lock의 고정 참조(digest 있으면 tag@digest)를 출력한다. CI·리포 유지용.
set -Eeuo pipefail
WB_HOME="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export WB_HOME WORKBASE_CONFIG_DIR="${WORKBASE_CONFIG_DIR:-/nonexistent}" WORKBASE_STATE_DIR="${WORKBASE_STATE_DIR:-/nonexistent}"
# shellcheck source=../lib/common.sh
. "${WB_HOME}/lib/common.sh"
# shellcheck source=../lib/images.sh
. "${WB_HOME}/lib/images.sh"
wb_lock_load
[[ -n "${LOCK_SRC[${1:?키}]:-}" ]] || { echo "versions.lock에 없는 키: $1" >&2; exit 1; }
wb_lock_pinned_ref "$1"
echo
