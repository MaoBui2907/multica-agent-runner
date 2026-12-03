#!/usr/bin/env bash
# Behaviour test cho runners/pi/tests/rust_size_budget.sh + chống trôi tài liệu
# giữa ngưỡng trong workflow và ngưỡng trong README (HYP-337, D7 của HYP-332).
#
# Không cần docker, không cần image, không cần mạng: chỉ bash + awk + sed.
#
#   bash runners/pi/tests/rust_size_budget_test.sh
#   bash runners/pi/tests/rust_size_budget_test.sh --mutation   # thêm mutation check
#
# Mutation check (mặc định BẬT, giống statefulset_manifest_test.sh): trên bản
# copy của script, (a) đổi `-le` thành `-lt`, (b) bỏ nhánh `exit 1` — mỗi mutant
# phải làm test này ĐỎ. Xanh ở mutant nghĩa là test hình thức.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$HERE/../../.." && pwd)
SCRIPT="$HERE/rust_size_budget.sh"
WORKFLOW="$REPO_ROOT/.github/workflows/build-pi-runner.yml"
README="$REPO_ROOT/README.md"
MUTATION=1

while [ $# -gt 0 ]; do
  case "$1" in
    --no-mutation) MUTATION=0; shift ;;
    --mutation) MUTATION=1; shift ;;
    # Dùng bởi chính mutation check (chạy lại test trên bản copy đã bị phá).
    --script) SCRIPT=${2:?--script needs a path}; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

pass=0 fail=0
ok()  { printf 'ok   %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf 'FAIL %s\n' "$*"; fail=$((fail + 1)); }

[ -f "$SCRIPT" ] || { echo "FAIL: không thấy $SCRIPT" >&2; echo "RUST-SIZE-BUDGET: FAIL" >&2; exit 1; }
[ -f "$WORKFLOW" ] || { echo "FAIL: không thấy $WORKFLOW" >&2; echo "RUST-SIZE-BUDGET: FAIL" >&2; exit 1; }
[ -f "$README" ] || { echo "FAIL: không thấy $README" >&2; echo "RUST-SIZE-BUDGET: FAIL" >&2; exit 1; }

# ── 1. Nguồn số duy nhất: RUST_LIBRUST_BUDGET_MB trong `env:` của workflow ──
# Giá trị phải là một chuỗi NGUYÊN (không nới lỏng sang biểu thức ${{ }}): CI so
# sánh số học với nó, một biểu thức sẽ làm script exit 2 — đúng ý (đo hỏng không
# được PASS) nhưng lộ ra ở đây sớm hơn.
budget_workflow=$(
  awk '
    /^[[:space:]]*RUST_LIBRUST_BUDGET_MB:/ {
      line = $0
      sub(/^[[:space:]]*RUST_LIBRUST_BUDGET_MB:[[:space:]]*/, "", line)
      gsub(/["'"'"'[:space:]]/, "", line)
      print line
      exit
    }
  ' "$WORKFLOW"
)
if [ -n "$budget_workflow" ]; then
  ok "workflow có RUST_LIBRUST_BUDGET_MB='$budget_workflow' (một nguồn số)"
else
  bad "workflow không có env RUST_LIBRUST_BUDGET_MB — budget không có nguồn duy nhất"
fi

# Xuất hiện đúng MỘT lần trong workflow (không hardcode lần hai ở step).
n_workflow=$(grep -cE '^[[:space:]]*RUST_LIBRUST_BUDGET_MB:' "$WORKFLOW" || true)
if [ "$n_workflow" = "1" ]; then
  ok "RUST_LIBRUST_BUDGET_MB khai báo đúng 1 lần trong workflow (không hardcode rải rác)"
else
  bad "RUST_LIBRUST_BUDGET_MB khai báo $n_workflow lần trong workflow, cần đúng 1"
fi

# ── 2. Chống trôi tài liệu: số trong README phải BẰNG số trong workflow ─────
# README là thứ user đọc; budget trong CI lệch README là tài liệu nói sai.
readme_budget=$(
  grep -oE 'budget for the toolchain is \*\*[0-9]+ MiB\*\*' "$README" \
    | head -n 1 | grep -oE '[0-9]+' || true
)
if [ -n "$readme_budget" ]; then
  ok "README nêu budget '${readme_budget} MiB'"
else
  bad "README không nêu budget dạng 'budget for the toolchain is **N MiB**' — tài liệu không nói rõ ngưỡng"
fi
if [ -n "$budget_workflow" ] && [ -n "$readme_budget" ]; then
  if [ "$budget_workflow" = "$readme_budget" ]; then
    ok "budget README ($readme_budget) = budget workflow ($budget_workflow) — tài liệu không trôi"
  else
    bad "budget LỆCH: workflow=$budget_workflow nhưng README=$readme_budget (sửa cả hai hoặc sửa một)"
  fi
fi

# README phải nói rõ đơn vị MiB + đối tượng đo, và giới hạn (không áp toàn image).
if grep -qF 'du -sm /usr/local/lib/rust' "$README"; then
  ok "README ghi rõ cách đo: du -sm /usr/local/lib/rust"
else
  bad "README thiếu 'du -sm /usr/local/lib/rust' — không nói rõ đối tượng + cách đo"
fi
if grep -qE 'MiB' "$README"; then
  ok "README dùng đơn vị MiB (không gọi sai là MB)"
else
  bad "README không nêu đơn vị MiB"
fi
# Phải nói rõ CÁI GÌ được đo và rằng toàn image KHÔNG bị gate, kèm lý do — nếu
# không, người đọc tưởng ngưỡng của toolchain là ngưỡng của cả image.
if grep -qF 'only `/usr/local/lib/rust`' "$README"; then
  ok "README nêu rõ chỉ /usr/local/lib/rust được đo"
else
  bad "README không nêu rõ chỉ /usr/local/lib/rust được đo — dễ bị hiểu là gate cả image"
fi
if grep -qE 'whole image .*has \*\*no\*\*|no\*\* threshold' "$README"; then
  ok "README nêu giới hạn: toàn image không có ngưỡng (và vì sao)"
else
  bad "README không nêu giới hạn 'toàn image không có ngưỡng' — dễ bị hiểu là gate cả image"
fi
# Cạm bẫy đã đo: gdb nằm ngoài đường dẫn được gate.
if grep -qE '`?gdb`? \(\+11\.6 MiB\) lives outside' "$README"; then
  ok "README nêu cạm bẫy: gdb +11.6 MiB nằm ngoài đường dẫn được gate"
else
  bad "README không nêu cạm bẫy 'gdb nằm ngoài /usr/local/lib/rust'"
fi

# ── 3. Hành vi của script ─────────────────────────────────────────────────
# rc_of <script> <args...>: in ra exit code
rc_of() {
  local s=$1; shift
  bash "$s" "$@" >/dev/null 2>&1
  echo $?
}
expect_rc() { # expect_rc <mô tả> <rc-mong-đợi> <script> <args...>
  local desc=$1 want=$2 s=$3; shift 3
  local got; got=$(rc_of "$s" "$@")
  if [ "$got" = "$want" ]; then ok "$desc → exit $want"
  else bad "$desc → exit $got, cần $want (args: $*)"; fi
}

# KHÔNG có giá trị mặc định ở đây: một default là nguồn số thứ hai, đúng thứ
# HYP-337 cấm. Workflow thiếu env ⇒ BUDGET rỗng ⇒ các case dưới đây đỏ.
BUDGET=$budget_workflow
# Số đo trong các case dưới đây KHÔNG phải số đo thật của image: chúng kiểm tra
# hành vi của phép so sánh, nên phải đúng với BẤT KỲ ngưỡng đang cấu hình — nhờ
# vậy khi hạ ngưỡng tạm thời để chứng minh CI đỏ, test vẫn phân biệt được "tài
# liệu trôi" với "dung lượng thật vượt".
UNDER=$((BUDGET - 42))
OVER=$((BUDGET + 1))
expect_rc "$UNDER $BUDGET (dưới ngưỡng)"              0 "$SCRIPT" "$UNDER" "$BUDGET"
expect_rc "$BUDGET $BUDGET (đúng biên, phải PASS)"    0 "$SCRIPT" "$BUDGET" "$BUDGET"
expect_rc "$OVER $BUDGET (vượt ngưỡng, phải FAIL)"    1 "$SCRIPT" "$OVER" "$BUDGET"
expect_rc "abc $BUDGET (đo hỏng, phải exit 2)"        2 "$SCRIPT" abc "$BUDGET"
expect_rc "'' $BUDGET (rỗng, phải exit 2)"            2 "$SCRIPT" "" "$BUDGET"
expect_rc "-5 $BUDGET (âm, phải exit 2)"              2 "$SCRIPT" -5 "$BUDGET"
expect_rc "$UNDER 0 (ngưỡng 0, phải exit 2)"          2 "$SCRIPT" "$UNDER" 0
expect_rc "$UNDER abc (ngưỡng hỏng, phải exit 2)"     2 "$SCRIPT" "$UNDER" abc
expect_rc "không tham số (phải exit 2)"               2 "$SCRIPT"

# ── 4. Thông điệp khi FAIL phải nêu số đo thật + ngưỡng + đường dẫn ────────
msg=$(bash "$SCRIPT" "$OVER" "$BUDGET" 2>&1) || true
for probe in "$OVER" "$BUDGET" /usr/local/lib/rust MiB '::error::'; do
  if grep -qF -- "$probe" <<<"$msg"; then
    ok "thông điệp FAIL nêu '$probe'"
  else
    bad "thông điệp FAIL thiếu '$probe' (thứ user cần để tự xử lý)"
  fi
done
# Thông điệp phải nói về ĐƯỜNG DẪN, không phải một số của toàn image (gate cả
# image bằng một con số tự nghĩ ra là thứ D7 của HYP-332 đã loại).
if grep -qE 'size[[:space:]]*=|bytes' <<<"$msg"; then
  bad "thông điệp FAIL dẫn số của toàn image — ngưỡng này chỉ áp cho /usr/local/lib/rust"
else
  ok "thông điệp FAIL chỉ nói về /usr/local/lib/rust, không dẫn số toàn image"
fi

# ── 5. Mutation check: test này phải ĐỎ khi logic so sánh bị phá ────────────
if [ "$MUTATION" = "1" ]; then
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/rust-budget.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT

  run_mutation() { # run_mutation <mô tả> <biểu-thức-sed>
    local desc=$1 expr=$2 mutant="$tmp/rust_size_budget.$((++mi)).sh"
    sed -E "$expr" "$SCRIPT" > "$mutant"
    chmod +x "$mutant"
    if cmp -s "$SCRIPT" "$mutant"; then
      bad "mutation '$desc': không sửa được bản copy (pattern không khớp) — phép thử không chứng minh gì"
      return
    fi
    # Chạy lại CHÍNH test này với SCRIPT trỏ vào mutant: nó phải đỏ.
    if bash "${BASH_SOURCE[0]}" --no-mutation --script "$mutant" >/dev/null 2>&1; then
      bad "mutation '$desc': logic đã hỏng mà test vẫn PASS — assertion xanh-giả"
    else
      ok "mutation '$desc' ⇒ test FAIL (không xanh-giả)"
    fi
  }
  mi=0
  run_mutation "đổi -le thành -lt (số đo = ngưỡng phải còn PASS)" 's/\[ "\$measured" -le "\$budget" \]/[ "$measured" -lt "$budget" ]/'
  run_mutation "bỏ nhánh exit 1 (mọi số đo thành OK)" 's/^exit 1$/exit 0/'
fi

echo
if [ "$fail" -ne 0 ]; then
  echo "RUST-SIZE-BUDGET: FAIL ($fail/$((pass + fail)) phép thử fail)" >&2
  exit 1
fi
echo "RUST-SIZE-BUDGET: PASS ($pass phép thử)"
