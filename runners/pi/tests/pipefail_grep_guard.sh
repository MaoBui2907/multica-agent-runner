#!/usr/bin/env bash
# Guard tĩnh cho MỘT lớp lỗi cụ thể: `<producer> | grep -q …` dưới `set -o pipefail`
# (HYP-335 việc 2).
#
# Cơ chế: `grep -q` thoát ngay khi khớp ⇒ process ghi (printf/ls/find/cat…) nhận
# SIGPIPE (141) ⇒ **pipefail** làm CẢ pipeline trả non-zero dù grep đã khớp.
# Hai hướng hỏng, và hướng thứ hai mới là thứ nghiêm trọng:
#   * producer là `has_s`-kiểu ⇒ false FAIL, chạy song song là thấy;
#   * producer là `lacks_s`-kiểu (assert "KHÔNG khớp") ⇒ **false GREEN**: vi phạm
#     thật bị coi là OK. Đo trên mutant HYP-319: 8/1000 lượt, 4/1000 ở lần đo lại.
#
# PHẠM VI — nói rõ để không hứa quá: guard này bắt đúng *hình dạng* `producer |
# grep -q`. Nó KHÔNG bắt mọi race, không phân tích được SIGPIPE ẩn trong hàm hay
# trong pipeline 3 tầng, và nó chỉ quét các contract test của repo này. Đó là lý
# do nó rẻ và đáng có, không phải lý do để tin nó là đủ.
#
# Cách sửa đúng: here-string — `grep -qE -- "$pat" <<<"$var"`, không còn process
# ghi nào để nhận SIGPIPE.
#
# Usage:
#   bash runners/pi/tests/pipefail_grep_guard.sh [--verbose]
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
VERBOSE=0
case "${1:-}" in
  --verbose) VERBOSE=1 ;;
  '') ;;
  *) echo "unknown argument: $1" >&2; exit 2 ;;
esac

# File được quét: các contract test có `set -o pipefail`. Chỉ những file này —
# quét cả repo sẽ bắt cả code không chạy dưới pipefail và làm guard ồn.
mapfile -t TARGETS < <(
  cd "$REPO_ROOT" || exit 1
  for f in deploy/k8s/tests/*.sh runners/pi/tests/*.sh; do
    [ -f "$f" ] || continue
    # Bỏ chính guard này: nó chứa pattern trong regex/comment, tự khớp là vô dụng.
    [ "$(cd "$(dirname "$f")" && pwd)/$(basename "$f")" = "$REPO_ROOT/runners/pi/tests/pipefail_grep_guard.sh" ] && continue
    grep -qE '^[[:space:]]*set[[:space:]]+-[a-z]*o[[:space:]]+pipefail|^[[:space:]]*set[[:space:]]+-[a-z]*euo[[:space:]]*pipefail' "$f" || continue
    printf '%s\n' "$f"
  done
)

if [ "${#TARGETS[@]}" -eq 0 ]; then
  echo "pipefail-grep-guard: KHÔNG tìm thấy file nào để quét — guard không kiểm gì (coi là FAIL)" >&2
  echo "PIPEFAIL-GREP-GUARD: FAIL" >&2
  exit 1
fi

# Pattern: producer (printf/ls/find/cat/echo/awk/sed/grep) theo sau bởi `|`
# (hoặc `|&`) rồi tới `grep` có một trong các cờ quiet (-q, -qE, -Eq, --quiet,
# -qF…). Cho phép khoảng trắng tuỳ ý quanh `|`.
PATTERN='(^|[^[:alnum:]_-])(printf|echo|ls|find|cat|awk|sed|grep|tr|cut|sort|dpkg-query)[^|]*\|[[:space:]]*&?[[:space:]]*grep[[:space:]]+([^|]*[[:space:]])?--?(quiet|[a-zA-Z]*q[a-zA-Z]*)'

HITS=0
cd "$REPO_ROOT" || { echo "PIPEFAIL-GREP-GUARD: FAIL (không vào được REPO_ROOT)" >&2; exit 1; }
for rel in "${TARGETS[@]}"; do
  # Nếu không mở được file thì guard KHÔNG được im lặng coi là sạch: một guard
  # quét hụt toàn bộ (path sai, file biến mất) là guard xanh-giả.
  if [ ! -r "$rel" ]; then
    echo "PIPEFAIL-GREP-GUARD: FAIL (không đọc được $rel — guard không kiểm gì)" >&2
    exit 1
  fi
  # Bỏ comment (#...) trước khi khớp: comment giải thích pattern cũ không phải
  # là vi phạm, và chính file này/statefulset test có comment như vậy.
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    HITS=$((HITS + 1))
    printf 'VI PHẠM %s\n  %s\n' "$rel" "$hit" >&2
  done < <(
    awk '{ line=$0; sub(/(^|[^\\])#.*/, "\\1", line); if (line ~ /[^[:space:]]/) printf "%d:%s\n", NR, line }' "$rel" \
      | grep -E "$PATTERN" || true
  )
  if [ "$VERBOSE" = "1" ]; then
    printf 'quét %s\n' "$rel"
  fi
done

if [ "$HITS" -ne 0 ]; then
  echo >&2
  echo "pipefail-grep-guard: $HITS chỗ còn '<producer> | grep -q' dưới pipefail." >&2
  echo "  grep -q thoát ngay khi khớp ⇒ producer nhận SIGPIPE (141) ⇒ pipefail làm" >&2
  echo "  pipeline non-zero: false FAIL (has) hoặc false GREEN (lacks — nguy hiểm hơn)." >&2
  echo "  Sửa: grep -qE -- \"\$pat\" <<<\"\$var\"  (here-string, không còn pipe)." >&2
  echo "PIPEFAIL-GREP-GUARD: FAIL ($HITS vi phạm / ${#TARGETS[@]} file)" >&2
  exit 1
fi

echo "PIPEFAIL-GREP-GUARD: PASS (${#TARGETS[@]} file contract test, 0 '<producer> | grep -q' dưới pipefail)"
