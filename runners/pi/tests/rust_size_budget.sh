#!/usr/bin/env bash
# Ngưỡng dung lượng toolchain Rust — LOGIC SO SÁNH, không cần docker, không cần
# image (HYP-335, việc 1; budget chốt ở HYP-332 D7).
#
# Vì sao tách ra file riêng: step `Measure image size` trước đây chỉ IN số đo.
# Một budget không có gì fail khi vượt là một con số trong tài liệu, không phải
# một gate — và đúng loại trôi đó đã xảy ra ở HYP-98. Tách logic ra đây để
# `rust_size_budget_test.sh` kiểm được biên (bằng/qua ngưỡng) và input hỏng mà
# không phải build image 1–3 phút mỗi lần.
#
# ĐỐI TƯỢNG ĐO: chỉ `/usr/local/lib/rust` — đường dẫn toolchain Rust trong image.
# ĐƠN VỊ: MiB (1 MiB = 1024×1024 B). `du -sm` in ra đúng đơn vị này, và đây là
# đơn vị README dùng, nên không có phép đổi nào ở giữa để sai.
#
# KHÔNG gate toàn image: chưa có budget nào được chốt cho toàn image, nên đặt
# một ngưỡng cho nó là tạo độ chính xác giả. Hệ quả đã biết: `gdb` (+11.6 MiB)
# nằm ngoài `/usr/local/lib/rust` nên KHÔNG được bảo vệ bởi gate này.
#
# Usage:
#   bash runners/pi/tests/rust_size_budget.sh <measured_mib> [budget_mib]
#
# `budget_mib` bỏ trống ⇒ lấy từ env `RUST_LIBRUST_BUDGET_MB`. CẢ HAI đều không
# có ⇒ exit 2: script này KHÔNG giữ một ngưỡng mặc định nào. Một ngưỡng mặc định
# trong code là nguồn số thứ hai, và nguồn số thứ hai chính là thứ làm budget
# trôi mà không ai thấy.
#
# Exit:
#   0  measured <= budget
#   1  measured >  budget  (in số đo thật + ngưỡng + đường dẫn, phát ::error::)
#   2  input không phải số nguyên dương — "đo hỏng" KHÔNG được thành PASS
set -euo pipefail

MEASURED_PATH=/usr/local/lib/rust

usage() {
  cat >&2 <<EOF
usage: $(basename "$0") <measured_mib> [budget_mib]

  <measured_mib>   kết quả \`du -sm $MEASURED_PATH\` trong image (số nguyên, MiB)
  [budget_mib]     ngưỡng; bỏ trống thì đọc env RUST_LIBRUST_BUDGET_MB.
                   Nguồn số duy nhất của ngưỡng là env đó ở job `image-contract`
                   trong .github/workflows/build-pi-runner.yml (khớp README.md).

Exit: 0 = trong ngưỡng, 1 = vượt ngưỡng, 2 = input hỏng.
EOF
}

# Số nguyên dương, không dấu, không rỗng. `du` in số nguyên nên mọi thứ khác
# ("708MiB", "1.5", "708M", "-1", "") đều là đo hỏng hoặc gọi sai.
is_positive_int() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
    0) return 1 ;;
    *) return 0 ;;
  esac
}

measured=${1-}
budget=${2:-${RUST_LIBRUST_BUDGET_MB:-}}

if [ "$#" -gt 2 ]; then
  echo "rust-size-budget: quá nhiều tham số ($#)" >&2
  usage
  exit 2
fi
if ! is_positive_int "$measured"; then
  echo "rust-size-budget: số đo không hợp lệ: '${measured}' (cần số nguyên dương, MiB)" >&2
  echo "rust-size-budget: đo hỏng KHÔNG được coi là PASS — kiểm lại lệnh 'du -sm $MEASURED_PATH' trong image" >&2
  usage
  exit 2
fi
if [ -z "$budget" ]; then
  echo "rust-size-budget: thiếu ngưỡng — không có tham số thứ 2 và env RUST_LIBRUST_BUDGET_MB rỗng" >&2
  echo "rust-size-budget: script cố ý KHÔNG có ngưỡng mặc định (mặc định = nguồn số thứ hai)" >&2
  usage
  exit 2
fi
if ! is_positive_int "$budget"; then
  echo "rust-size-budget: ngưỡng không hợp lệ: '${budget}' (cần số nguyên dương, MiB)" >&2
  usage
  exit 2
fi

if [ "$measured" -le "$budget" ]; then
  printf 'rust-size-budget: OK — %s = %s MiB (ngưỡng %s MiB, còn %s MiB)\n' \
    "$MEASURED_PATH" "$measured" "$budget" "$((budget - measured))"
  exit 0
fi

# Thông điệp FAIL phải tự đủ để sửa: số đo thật, ngưỡng, đơn vị, đường dẫn, và
# lệnh đo lại. Annotation `::error::` để GitHub hiện lỗi ngay trên PR/commit.
over=$((measured - budget))
echo "rust-size-budget: VƯỢT NGƯỠNG — $MEASURED_PATH = $measured MiB > ngưỡng $budget MiB (vượt ${over} MiB)" >&2
echo "rust-size-budget: đơn vị MiB (1024-based), đo bằng 'du -sm $MEASURED_PATH' trong image" >&2
echo "rust-size-budget: ngưỡng lấy từ env RUST_LIBRUST_BUDGET_MB ở job 'image-contract' (.github/workflows/build-pi-runner.yml) và phải khớp README.md" >&2
echo "rust-size-budget: nếu việc tăng là CÓ CHỦ Ý, tăng RUST_LIBRUST_BUDGET_MB + số trong README trong CÙNG PR (test assert hai số bằng nhau)" >&2
echo "::error title=Rust size budget:: $MEASURED_PATH = $measured MiB vượt ngưỡng $budget MiB (đơn vị MiB, đo bằng du -sm)"
exit 1
