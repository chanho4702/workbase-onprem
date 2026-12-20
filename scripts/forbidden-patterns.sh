#!/usr/bin/env bash
# scripts/forbidden-patterns.sh — 공개 리포 금지 패턴 검사(리포 유지용, CI secrets.yml과 로컬 공용).
# 추적 대상 파일(git ls-files, 없으면 find)에서 .github/forbidden-patterns.txt를 찾는다. 0건이어야 통과.
# 공개하면 그 자체가 노출인 패턴(개인 계정명·사내 호스트명 등)은 파일에 두지 않고 환경변수
# WB_EXTRA_FORBIDDEN_PATTERNS(줄바꿈 구분, CI에서는 리포 시크릿)로 넘긴다. 매치된 줄은 그대로 보이지만 패턴 자체는 출력하지 않는다.
set -Eeuo pipefail
ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
PAT_FILE=".github/forbidden-patterns.txt"
ALLOW_FILE=".github/forbidden-patterns.allow"

if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && [[ -n "$(git ls-files | head -1)" ]]; then
  mapfile -t files < <(git ls-files --cached --others --exclude-standard)
else
  mapfile -t files < <(find . -type f -not -path './.git/*' | sed 's|^\./||')
fi
# 패턴 목록 자체와 예외 목록은 검사하지 않는다.
mapfile -t files < <(printf '%s\n' "${files[@]}" | grep -vxF -e "$PAT_FILE" -e "$ALLOW_FILE" | while read -r f; do [[ -f "$f" ]] && echo "$f"; done)

hits=0
scan() { # 패턴 표시이름
  local pat="$1" label="$2" line file
  while IFS= read -r line; do
    file="${line%%:*}"
    if [[ -f "$ALLOW_FILE" ]] && grep -qxF "${file}"$'\t'"${pat}" "$ALLOW_FILE"; then continue; fi
    echo "금지 패턴 ${label} → ${line}"
    hits=$((hits + 1))
  done < <(grep -nIiE -- "$pat" "${files[@]}" 2>/dev/null || true)
}
while IFS= read -r pat; do
  [[ -z "$pat" || "$pat" == \#* ]] && continue
  scan "$pat" "/${pat}/"
done <"$PAT_FILE"
extra=0
while IFS= read -r pat; do
  pat="${pat%$'\r'}"
  [[ -z "$pat" || "$pat" == \#* ]] && continue
  extra=$((extra + 1))
  scan "$pat" "(비공개 패턴 #${extra})"
done <<<"${WB_EXTRA_FORBIDDEN_PATTERNS:-}"

echo "forbidden patterns: ${hits} hit(s) in ${#files[@]} files (비공개 패턴 ${extra}개 포함)"
[[ $hits -eq 0 ]]
