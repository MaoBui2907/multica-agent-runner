#!/usr/bin/env bash
# Guard tĩnh: không được có `<writer> | grep -q` dưới `set -o pipefail` (HYP-337).
#
# Vì sao: `grep -q` thoát ngay khi khớp ⇒ process ghi ở đầu pipe nhận SIGPIPE
# (exit 141) ⇒ **pipefail** làm CẢ pipeline trả non-zero dù grep đã khớp. Hai
# hướng hỏng, hướng thứ hai nguy hiểm hơn:
#   has_s   → false FAIL (flake ai cũng thấy, ~10% dưới tải song song);
#   lacks_s → false GREEN (một vi phạm contract thật bị coi là OK, ~0,4%).
# Đo trên deploy/k8s/tests/statefulset_manifest_test.sh trước khi sửa (head
# 4ad522e, 14 process): 0/50 lượt tuần tự, 6/112 lượt song song, false-green
# 5/1400 lượt — xem comment bàn giao HYP-337.
#
# Cách sửa đúng: bỏ process ghi khỏi pipe, dùng here-string (không còn process
# nào phải chết vì SIGPIPE):
#   grep -qE -- "$re" <<<"$value"
#
#   bash runners/pi/tests/pipefail_grep_guard.sh               # quét repo
#   bash runners/pi/tests/pipefail_grep_guard.sh --paths a b   # quét đường dẫn chỉ định
#
# Hai mức:
#   CHẶN  writer sinh text (printf/echo/cat): SIGPIPE xảy ra với input chỉ vài KB,
#         đã tái lập được trên chính các test này ⇒ exit 1.
#   NOTE  writer là lệnh hệ thống (ls/find/du/…): cùng lớp lỗi, nhưng đo trên
#         entrypoint_test.sh thật (0/240 lượt dưới tải song song 20 process) và
#         trên input thật của nó thì KHÔNG tái lập được ⇒ không chặn, chỉ in ra
#         để không âm thầm bỏ qua. Sửa hay không là quyết định của CTO.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$HERE/../../.." && pwd)
SELF=$(basename "${BASH_SOURCE[0]}")

PATHS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --paths) shift; while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do PATHS+=("$1"); shift; done ;;
    -h|--help) sed -n '2,28p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [ ${#PATHS[@]} -eq 0 ]; then
  PATHS=("$REPO_ROOT/deploy/k8s/tests" "$REPO_ROOT/runners/pi/tests")
fi

BLOCK_WRITER='(printf|echo|cat)'
NOTE_WRITER='(ls|find|du|df|awk|sed|cut|tr|sort|head|tail)'
GREPQ='grep[[:space:]]+(-[[:alnum:]]*q[[:alnum:]]*|--quiet|-[[:alnum:]]*m[[:space:]]*1)'

tmp=$(mktemp "${TMPDIR:-/tmp}/pipefail-guard.XXXXXX")
trap 'rm -f "$tmp"' EXIT
: >"$tmp"
files=0
while IFS= read -r f; do
  files=$((files + 1))
  # Guard không được tự khớp chính nó (file này chứa pattern như dữ liệu).
  [ "$(basename "$f")" = "$SELF" ] && continue
  # Chỉ có ý nghĩa khi file thật sự bật pipefail; không pipefail thì pipeline lấy
  # rc của grep, SIGPIPE của writer không ảnh hưởng kết luận.
  grep -qE 'set[[:space:]]+-[[:alnum:]]*o[[:space:]]+pipefail' "$f" || continue
  awk -v f="$f" -v block="$BLOCK_WRITER" -v note="$NOTE_WRITER" -v grepq="$GREPQ" '
    {
      code = $0
      sub(/#.*/, "", code)          # bỏ comment cuối dòng
      gsub(/\|\|/, "\001", code)    # "||" là toán tử logic, không phải pipe
      if (!match(code, /\|/)) next
      # Chỉ xét phần sau pipe ĐẦU TIÊN có chứa grep -q (writer nào cũng vậy:
      # rc của pipeline là của process cuối + pipefail bắt SIGPIPE của writer).
      head_ = substr(code, 1, RSTART - 1)
      tail_ = substr(code, RSTART + 1)
      if (tail_ !~ grepq) next
      if (head_ ~ block) printf "BLOCK %s:%d: %s\n", f, NR, $0
      else if (head_ ~ note) printf "NOTE %s:%d: %s\n", f, NR, $0
    }
  ' "$f" >>"$tmp"
done < <(find "${PATHS[@]}" -maxdepth 1 -type f -name '*.sh' 2>/dev/null | sort)

blocks=$(grep -c '^BLOCK ' "$tmp" || true)
notes=$(grep -c '^NOTE ' "$tmp" || true)

while IFS= read -r line; do
  echo "::error::pipefail-grep-guard: ${line#BLOCK } — '<writer> | grep -q' dưới pipefail sẽ SIGPIPE (141); dùng here-string: grep -q … <<<\"\$value\"" >&2
done < <(grep '^BLOCK ' "$tmp" || true)
while IFS= read -r line; do
  echo "NOTE  pipefail-grep-guard: ${line#NOTE } — cùng lớp SIGPIPE; đo trên input thật chưa tái lập được nên chưa sửa (xem HYP-337)." >&2
done < <(grep '^NOTE ' "$tmp" || true)

echo
if [ "$blocks" -ne 0 ]; then
  echo "PIPEFAIL-GREP-GUARD: FAIL ($blocks chỗ '<writer> | grep -q' dưới pipefail trong $files file đã quét; $notes chỗ ghi nhận ở mức NOTE)" >&2
  exit 1
fi
echo "PIPEFAIL-GREP-GUARD: PASS ($files file đã quét, 0 chỗ chặn; $notes chỗ mức NOTE)"
