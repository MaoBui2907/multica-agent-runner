#!/usr/bin/env bash
# Behaviour test cho `rust_size_budget.sh` + chống trôi tài liệu (HYP-335 việc 1).
#
# Không cần docker, không cần image: chỉ so sánh số. Chạy trong job
# `entrypoint-contract` để vi phạm lộ ra TRƯỚC khi build image (1–3 phút).
#
# Vì sao test này KHÔNG hardcode ngưỡng: một con số viết thẳng ở đây là nguồn số
# thứ hai, và chính nó sẽ làm budget trôi mà không ai thấy. Mọi con số dưới đây
# suy ra từ `env: RUST_LIBRUST_BUDGET_MB` của workflow, nên đổi budget ở đúng một
# chỗ là cả test lẫn gate chạy theo.
#
# Phần "chống trôi tài liệu" là thứ thay cho việc "nhớ sửa README": test đọc
# ngưỡng từ HAI nguồn thật — `env:` của workflow và con số trong `README.md` —
# rồi assert chúng bằng nhau và bằng đơn vị MiB đã công bố. Lệch ⇒ đỏ ở đây,
# không phải trong đầu người review.
#
# Usage:
#   bash runners/pi/tests/rust_size_budget_test.sh
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
SCRIPT="$REPO_ROOT/runners/pi/tests/rust_size_budget.sh"
WORKFLOW="$REPO_ROOT/.github/workflows/build-pi-runner.yml"
README="$REPO_ROOT/README.md"

FAILS=0
PASSES=0
ok()  { printf 'PASS  %s\n' "$*"; PASSES=$((PASSES + 1)); }
bad() { printf 'FAIL  %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }

# Bắt cả stderr và stdout: annotation `::error` do script in ra stdout (GitHub đọc
# cả hai), còn lý do fail ở stderr. Chỉ bắt một luồng sẽ bỏ sót nửa thông điệp.
# `RUST_LIBRUST_BUDGET_MB` được bỏ khỏi môi trường để test không thừa hưởng env
# của CI rồi vô tình PASS nhờ nó.
run_budget() {
  OUT=$(env -u RUST_LIBRUST_BUDGET_MB bash "$SCRIPT" "$@" 2>&1) && RC=0 || RC=$?
  ERR=$OUT
}
# Như trên nhưng ĐỂ env RUST_LIBRUST_BUDGET_MB đi qua (test nhánh fallback).
run_budget_env() { # run_budget_env <budget-env> <args...>
  local b=$1; shift
  OUT=$(RUST_LIBRUST_BUDGET_MB="$b" bash "$SCRIPT" "$@" 2>&1) && RC=0 || RC=$?
  ERR=$OUT
}

[ -f "$SCRIPT" ]   || { echo "FAIL: không thấy $SCRIPT" >&2; exit 1; }
[ -f "$WORKFLOW" ] || { echo "FAIL: không thấy $WORKFLOW" >&2; exit 1; }
[ -f "$README" ]   || { echo "FAIL: không thấy $README" >&2; exit 1; }

# ── 0. Nguồn số duy nhất phải tồn tại TRƯỚC khi test được gì ───────────────
# Budget phải được khai trong `env:` của job `image-contract` (không phải trong
# `run:`, không phải env cấp workflow để job khác vô tình dùng chung).
if awk '
  /^  [a-z-]+:[[:space:]]*$/ { job=$1 }
  /^[[:space:]]*RUST_LIBRUST_BUDGET_MB:/ && job=="image-contract:" { found=1 }
  END { exit found ? 0 : 1 }
' "$WORKFLOW"; then
  ok "budget khai trong job 'image-contract' (đúng phạm vi), không phải env cấp workflow"
else
  bad "budget phải khai trong env của job 'image-contract', không phải ở chỗ khác"
fi

wf_hits=$(grep -c '^[[:space:]]*RUST_LIBRUST_BUDGET_MB:' "$WORKFLOW" || true)
if [ "$wf_hits" = "1" ]; then
  ok "workflow khai budget đúng MỘT lần (không hardcode rải rác)"
else
  bad "workflow khai RUST_LIBRUST_BUDGET_MB $wf_hits lần, phải đúng 1"
fi

BUDGET=$(sed -n 's/^[[:space:]]*RUST_LIBRUST_BUDGET_MB:[[:space:]]*"\{0,1\}\([0-9]\+\)"\{0,1\}[[:space:]]*$/\1/p' "$WORKFLOW")
if grep -qE '^[0-9]+$' <<<"${BUDGET:-x}" && [ "${BUDGET:-0}" -gt 0 ]; then
  ok "đọc được ngưỡng từ workflow: RUST_LIBRUST_BUDGET_MB = $BUDGET MiB"
else
  bad "workflow không có 'RUST_LIBRUST_BUDGET_MB: \"<số>\"' — không có nguồn số duy nhất"
  echo
  echo "RUST-SIZE-BUDGET: FAIL (không có ngưỡng để test tiếp)" >&2
  exit 1
fi

# Fixture suy ra từ BUDGET — không con số nào ở đây là nguồn số thứ hai.
UNDER=$((BUDGET - 42))          # chắc chắn trong ngưỡng
OVER=$((BUDGET + 1))            # vượt đúng 1 MiB
POW10=1
for _ in $(seq "${#BUDGET}"); do POW10=$((POW10 * 10)); done   # nhiều chữ số hơn ⇒ "nhỏ hơn" khi so chuỗi

# ── 1. Biên và các ca cơ bản ───────────────────────────────────────────────
run_budget "$UNDER" "$BUDGET"
if [ "$RC" = "0" ]; then ok "$UNDER MiB / ngưỡng $BUDGET ⇒ exit 0 (trong ngưỡng)"; else bad "$UNDER/$BUDGET phải exit 0, được $RC (err: $ERR)"; fi

run_budget "$BUDGET" "$BUDGET"
if [ "$RC" = "0" ]; then ok "$BUDGET MiB / ngưỡng $BUDGET ⇒ exit 0 (biên: bằng ngưỡng là ĐẠT)"; else bad "$BUDGET/$BUDGET phải exit 0 (biên <=), được $RC"; fi

run_budget "$OVER" "$BUDGET"
if [ "$RC" = "1" ]; then ok "$OVER MiB / ngưỡng $BUDGET ⇒ exit 1 (vượt 1 MiB)"; else bad "$OVER/$BUDGET phải exit 1, được $RC"; fi
if [ "$RC" = "1" ] && grep -qF "$OVER" <<<"$ERR" && grep -qF "$BUDGET" <<<"$ERR"; then
  ok "thông điệp FAIL nêu cả số đo thật ($OVER) và ngưỡng ($BUDGET)"
else
  bad "thông điệp FAIL phải nêu $OVER và $BUDGET (được: $(head -1 <<<"$ERR"))"
fi
if [ "$RC" = "1" ] && grep -qF '/usr/local/lib/rust' <<<"$ERR"; then
  ok "thông điệp FAIL nêu rõ ĐỐI TƯỢNG đo (/usr/local/lib/rust)"
else
  bad "thông điệp FAIL phải nêu /usr/local/lib/rust"
fi
if [ "$RC" = "1" ] && grep -qF 'MiB' <<<"$ERR"; then
  ok "thông điệp FAIL nêu ĐƠN VỊ (MiB)"
else
  bad "thông điệp FAIL phải nêu đơn vị MiB"
fi
if grep -q '^::error' <<<"$ERR"; then
  ok "phát annotation '::error' để GitHub hiện lỗi trên PR"
else
  bad "thiếu annotation '::error title=Rust size budget::' trong output FAIL"
fi

# Vượt xa ngưỡng vẫn là exit 1 (không tràn số/so sánh chuỗi).
run_budget $((BUDGET * 2)) "$BUDGET"
if [ "$RC" = "1" ]; then ok "$((BUDGET * 2)) MiB / ngưỡng $BUDGET ⇒ exit 1 (số lớn)"; else bad "$((BUDGET * 2))/$BUDGET phải exit 1, được $RC"; fi

# So sánh phải là SỐ, không phải chuỗi: "$POW10" > "$BUDGET" về số nhưng < về
# chuỗi ('1' < '7'). Một script dùng `[ "$a" \> "$b" ]` sẽ PASS oan ở đây.
run_budget "$POW10" "$BUDGET"
if [ "$RC" = "1" ]; then ok "$POW10 MiB / $BUDGET ⇒ exit 1 (so sánh SỐ, không so chuỗi '$POW10'<'$BUDGET')"; else bad "$POW10/$BUDGET phải exit 1 — so sánh đang là chuỗi?"; fi

# ── 2. Input hỏng ⇒ exit 2, KHÔNG được thành PASS ─────────────────────────
for bad_in in "" "abc" "${UNDER}MiB" "${UNDER}M" "1.5" "-1" "0" " $UNDER"; do
  run_budget "$bad_in" "$BUDGET"
  if [ "$RC" = "2" ]; then
    ok "input hỏng '${bad_in}' ⇒ exit 2 (đo hỏng không thành PASS)"
  else
    bad "input hỏng '${bad_in}' phải exit 2, được $RC"
  fi
done

# Ngưỡng hỏng cũng phải exit 2: một ngưỡng rỗng không được biến thành "0 MiB"
# rồi so sánh lung tung.
for bad_budget in "abc" "${BUDGET}MB" "0"; do
  run_budget "$UNDER" "$bad_budget"
  if [ "$RC" = "2" ]; then
    ok "ngưỡng hỏng '$bad_budget' ⇒ exit 2"
  else
    bad "ngưỡng hỏng '$bad_budget' phải exit 2, được $RC"
  fi
done

# Quá nhiều tham số: gọi sai, không phải "đo được 0 MiB".
run_budget "$UNDER" "$BUDGET" 999
if [ "$RC" = "2" ]; then ok "quá nhiều tham số ⇒ exit 2"; else bad "quá nhiều tham số phải exit 2, được $RC"; fi

# Không tham số: thiếu số đo là gọi sai, không phải "đo được 0 MiB".
run_budget
if [ "$RC" = "2" ]; then ok "không có tham số ⇒ exit 2"; else bad "không tham số phải exit 2, được $RC"; fi

# ── 3. Không có ngưỡng mặc định trong script (nguồn số thứ hai) ────────────
# Bỏ tham số thứ 2 VÀ không có env ⇒ phải exit 2. Nếu script giữ một ngưỡng
# mặc định thì budget lại có hai nguồn và có thể lệch khỏi workflow/README.
run_budget "$UNDER"
if [ "$RC" = "2" ]; then
  ok "thiếu ngưỡng (không tham số, không env) ⇒ exit 2 — script không giữ mặc định"
else
  bad "thiếu ngưỡng phải exit 2, được $RC — script đang có ngưỡng mặc định (nguồn số thứ hai)"
fi

# Nhưng khi CI chỉ truyền số đo, ngưỡng phải lấy được từ env (đường CI dùng).
run_budget_env "$BUDGET" "$UNDER"
if [ "$RC" = "0" ]; then ok "env RUST_LIBRUST_BUDGET_MB=$BUDGET + số đo $UNDER ⇒ exit 0 (đường CI dùng)"; else bad "env $BUDGET / số đo $UNDER phải exit 0, được $RC"; fi
run_budget_env "$BUDGET" "$OVER"
if [ "$RC" = "1" ]; then ok "env RUST_LIBRUST_BUDGET_MB=$BUDGET + số đo $OVER ⇒ exit 1 (gate đỏ qua env)"; else bad "env $BUDGET / số đo $OVER phải exit 1, được $RC"; fi

# ── 4. Chống trôi tài liệu: README phải khớp env ──────────────────────────
readme_budget=$(grep -oE 'raised to [0-9]+ MiB' "$README" | grep -oE '[0-9]+' | head -1)
if [ -z "$readme_budget" ]; then
  bad "README.md không nêu budget dạng 'raised to <số> MiB' — tài liệu không nói được ngưỡng"
elif [ "$readme_budget" = "$BUDGET" ]; then
  ok "README.md nêu $readme_budget MiB = env workflow ($BUDGET) — tài liệu không trôi"
else
  bad "README.md nêu $readme_budget MiB nhưng workflow dùng $BUDGET — tài liệu LỆCH ngưỡng"
fi

# Đơn vị: README phải là MiB cho budget, không phải "MB" trần (đơn vị `du -sm`
# in ra là MiB; gọi "MB" là sai 1024 vs 1000 và làm mất nghĩa con số).
if grep -qE 'raised to [0-9]+ MiB' "$README"; then
  ok "README dùng đơn vị 'MiB' cho budget (khớp đơn vị du -sm in ra)"
else
  bad "README phải nêu budget bằng 'MiB' (không dùng 'MB' trần)"
fi

# Đối tượng đo phải được nêu tường minh: chỉ /usr/local/lib/rust, KHÔNG cả image.
if grep -qF 'du -sm /usr/local/lib/rust' "$README"; then
  ok "README nêu đúng lệnh đo được gate: 'du -sm /usr/local/lib/rust'"
else
  bad "README phải nêu 'du -sm /usr/local/lib/rust' (đối tượng được gate, đơn vị MiB)"
fi
if grep -qiE 'not to the whole image|not the whole image|không.*toàn image' "$README"; then
  ok "README nói rõ gate KHÔNG áp cho toàn image (giới hạn đã biết)"
else
  bad "README phải nêu rõ budget chỉ áp cho /usr/local/lib/rust, không áp toàn image"
fi

# ── 5. Nối vào CI thật ────────────────────────────────────────────────────
if grep -q 'rust_size_budget_test.sh' "$WORKFLOW"; then
  ok "workflow có step chạy rust_size_budget_test.sh (gate trước build)"
else
  bad "workflow chưa chạy rust_size_budget_test.sh — test không nằm trong CI là test chết"
fi

# Step đo thật phải vừa ĐO đúng đường dẫn bằng `du -sm`, vừa GATE bằng script.
gate_step=$(awk '
  /- name: Rust size budget/ { inseg=1 }
  inseg && /^      - name:/ && !/Rust size budget/ { inseg=0 }
  inseg { buf = buf $0 "\n" }
  END { printf "%s", buf }
' "$WORKFLOW")
if grep -qF 'du -sm /usr/local/lib/rust' <<<"$gate_step"; then
  ok "step gate đo đúng đường dẫn: du -sm /usr/local/lib/rust (MiB, trong image)"
else
  bad "step gate không đo 'du -sm /usr/local/lib/rust'"
fi
if grep -qF 'runners/pi/tests/rust_size_budget.sh' <<<"$gate_step"; then
  ok "step gate gọi rust_size_budget.sh (budget được THI HÀNH, không chỉ in)"
else
  bad "step gate không gọi rust_size_budget.sh — budget vẫn chỉ là con số trong tài liệu"
fi
if grep -qF '"$RUST_LIBRUST_BUDGET_MB"' <<<"$gate_step"; then
  ok "step gate truyền \"\$RUST_LIBRUST_BUDGET_MB\" (một nguồn số, không hardcode)"
else
  bad "step gate phải truyền \"\$RUST_LIBRUST_BUDGET_MB\", không dùng số literal"
fi

echo
if [ "$FAILS" -ne 0 ]; then
  echo "RUST-SIZE-BUDGET: FAIL ($FAILS/$((PASSES + FAILS)) phép thử fail)" >&2
  exit 1
fi
echo "RUST-SIZE-BUDGET: PASS ($PASSES phép thử)"
