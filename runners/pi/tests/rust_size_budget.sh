#!/usr/bin/env bash
# Budget cho dung lượng toolchain Rust trong image pi-runner (HYP-337, D7 của HYP-332).
#
#   bash runners/pi/tests/rust_size_budget.sh <measured_mib> [budget_mib]
#
# Đo cái gì: `du -sm /usr/local/lib/rust` chạy TRONG image (do workflow
# .github/workflows/build-pi-runner.yml gọi). Đơn vị là **MiB** — đúng đơn vị
# `du -m` in ra (1024-based), không phải MB thập phân.
#
# Chỉ gate ĐÚNG đường dẫn /usr/local/lib/rust. Toàn image (~1415 MiB) vẫn được in
# ra trong CI để theo dõi nhưng KHÔNG có ngưỡng: chưa có budget nào được chốt cho
# toàn image, đặt một con số tự nghĩ ra là tạo độ chính xác giả. Hệ quả đã biết:
# `gdb` (+11.6 MiB) nằm ngoài đường dẫn này nên không được gate — xem README.
#
# Exit code là hợp đồng với CI:
#   0  measured <= budget
#   1  measured >  budget   (in số đo thật + ngưỡng + đường dẫn, phát ::error::)
#   2  input không phải số nguyên dương (đo hỏng KHÔNG được thành PASS)
#
# Logic so sánh nằm ở đây (không nhúng trong YAML) để test được mà không cần
# docker: runners/pi/tests/rust_size_budget_test.sh.
set -uo pipefail

MEASURED_PATH=/usr/local/lib/rust
UNIT=MiB

usage() {
  echo "usage: $0 <measured_mib> [budget_mib]" >&2
  echo "  measured_mib: kết quả 'du -sm $MEASURED_PATH | cut -f1' trong image" >&2
}

is_pos_int() { # is_pos_int <string>: số nguyên dương, không dấu, không space
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$1" -gt 0 ]
}

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "::error::rust-size-budget: cần 1 hoặc 2 tham số (đo được, ngưỡng)" >&2
  usage
  exit 2
fi

measured=$1
budget=${2:-${RUST_LIBRUST_BUDGET_MB:-}}

if ! is_pos_int "$measured"; then
  echo "::error::rust-size-budget: số đo không hợp lệ ('$measured') — phải là số nguyên dương $UNIT. Đo hỏng không được coi là PASS." >&2
  usage
  exit 2
fi
if ! is_pos_int "$budget"; then
  echo "::error::rust-size-budget: ngưỡng không hợp lệ ('$budget') — phải là số nguyên dương $UNIT (nguồn: env RUST_LIBRUST_BUDGET_MB của job image-contract)." >&2
  usage
  exit 2
fi

if [ "$measured" -le "$budget" ]; then
  echo "rust-size-budget: OK — $MEASURED_PATH = $measured $UNIT (ngưỡng $budget $UNIT, còn $((budget - measured)) $UNIT)"
  exit 0
fi

over=$((measured - budget))
echo "::error::rust-size-budget: $MEASURED_PATH = $measured $UNIT, vượt ngưỡng $budget $UNIT (thừa $over $UNIT) — đo bằng 'du -sm $MEASURED_PATH' trong image; xem mục Rust trong README.md."
echo "rust-size-budget: FAIL — $MEASURED_PATH = $measured $UNIT > ngưỡng $budget $UNIT (thừa $over $UNIT)" >&2
echo "rust-size-budget: đơn vị $UNIT (1024-based, đúng đơn vị 'du -m'); ngưỡng áp cho $MEASURED_PATH." >&2
exit 1
