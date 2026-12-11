#!/usr/bin/env bash
# image_size_report.sh — đo dung lượng image runner, tái lập được (HYP-448 AC1).
#
# Vì sao có file này: số "image nặng bao nhiêu" trong README là số CŨ, đo ở một
# commit khác sau khi image đã thêm Rust/TTS/Playwright. Muốn nói image nặng bao
# nhiêu thì phải đo trên ĐÚNG image đang được build — lệnh duy nhất in ra nó nằm
# trong CI, không ai chạy lại được bằng tay. Script này là phép đo đó, chạy được
# local, không hardcode con số nào.
#
# Dùng:
#   bash runners/pi/tests/image_size_report.sh --build        # build rồi đo
#   bash runners/pi/tests/image_size_report.sh --image TAG    # đo image có sẵn
#
# Exit: 0 = đo xong, 1 = không đo được (thiếu engine / image / du lỗi).
# Một phép đo hỏng KHÔNG được trả 0: "không biết" phải khác "nhỏ".
set -euo pipefail

IMAGE=""
DO_BUILD=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --build) DO_BUILD=1 ;;
    --image) IMAGE="${2:-}"; shift ;;
    --image=*) IMAGE="${1#*=}" ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "FAIL: tham số lạ: $1" >&2; exit 1 ;;
  esac
  shift
done

ENGINE=""
for e in docker podman; do
  command -v "$e" >/dev/null 2>&1 && { ENGINE="$e"; break; }
done
if [ -z "$ENGINE" ]; then
  echo "FAIL: không có docker/podman ⇒ không đo được. Đây KHÔNG phải 'image nhỏ'." >&2
  exit 1
fi
"$ENGINE" info >/dev/null 2>&1 || { echo "FAIL: $ENGINE không chạy (daemon tắt?)" >&2; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
CTX="$(dirname "$HERE")"          # runners/pi
: "${IMAGE:=pi-runner:size-report}"

if [ "$DO_BUILD" = 1 ]; then
  echo "== build $IMAGE từ $CTX"
  "$ENGINE" build -t "$IMAGE" "$CTX"
fi

mib() { awk -v b="$1" 'BEGIN{printf "%.0f", b/1048576}'; }
BYTES="$("$ENGINE" image inspect --format '{{.Size}}' "$IMAGE")" || {
  echo "FAIL: không inspect được $IMAGE" >&2; exit 1; }
echo
echo "== tổng theo image store (compressed, docker image inspect .Size)"
# ĐƠN VỊ — đừng đổi nhãn này thành "uncompressed". Với image build/pull qua
# buildkit/containerd như ở CI repo này, `.Size` là size ĐÃ NÉN trong store:
# `node:22-bookworm-slim` = 79 981 809 B ở đây, khớp compressed tổng trên Docker
# Hub (79 967 892 B), trong khi unpacked của nó ~240 MiB. Muốn số unpacked thì
# dùng mục `du` bên dưới — đó là tổng trên đĩa.
echo "$IMAGE size = ${BYTES} bytes = $(mib "$BYTES") MiB compressed"

echo
echo "== layer lớn nhất (docker history)"
# 15 dòng đầu theo dung lượng; layer 0 B là metadata.
"$ENGINE" history --format '{{.Size}}\t{{.CreatedBy}}' "$IMAGE" \
  | sort -h -r -k1,1 \
  | head -n 15 \
  | sed 's/\t/  /g'

RUNDIR() { "$ENGINE" run --rm --entrypoint sh "$IMAGE" -c "$1"; }

echo
echo "== TỔNG unpacked của image (du -sm / trong container, đã loại runtime)"
# Đây mới là "image nặng bao nhiêu trên đĩa". Các mục bên dưới chỉ là các khối
# lớn nhất (ngân sách cắt được), KHÔNG phải tổng image — thiếu base rootfs,
# /usr/lib (lib apt), /usr/bin, /usr/share… Mẫu số đúng cho mọi % là số này.
UNPACKED="$(RUNDIR 'du -sm --exclude=/proc --exclude=/sys --exclude=/dev \
     --exclude=/tmp --exclude=/run --exclude=/home/agent / 2>/dev/null | cut -f1')"
case "$UNPACKED" in
  ''|*[!0-9]*) echo "FAIL: không đo được tổng unpacked (du -sm / trả '$UNPACKED')" >&2; exit 1 ;;
esac
echo "TỔNG unpacked của image = ${UNPACKED} MiB"

echo
echo "== các khối lớn nhất (ngân sách cắt được — KHÔNG phải tổng image)"
RUNDIR '
  sum=0
  # Chỉ liệt kê ở đây những đường dẫn KHÔNG lồng nhau: /usr/local/lib/rust/lib
  # nằm trong /usr/local/lib/rust nên nếu để cả hai thì tổng bị cộng đôi.
  for p in /usr/local/lib/rust /usr/local/lib/pi-runner/tts \
           /usr/local/lib/pi-runner/playwright-browsers /usr/local/lib/node_modules \
           /usr/local/lib/pi-bolt /usr/lib/python3/dist-packages; do
    [ -e "$p" ] || continue
    v=$(du -sm "$p" | cut -f1); sum=$((sum + v))
    printf "%6d MiB  %s\n" "$v" "$p"
  done
  printf "%6d MiB  TỔNG các khối trên (ngân sách cắt được, không phải tổng image)\n" "$sum"
' || { echo "FAIL: du trong image lỗi" >&2; exit 1; }

echo
echo "== chromium: bản đầy đủ vs headless-only (chọn cái nào cũng là một phương án)"
# Playwright cài 2 build: `chromium-*` (headed) và `chromium_headless_shell-*`
# (headless). Runner chỉ chạy headless thì `playwright install --only-shell`
# bỏ được build headed — in ra để biết chính xác bỏ được bao nhiêu MiB.
# Guard: thiếu ENV thì `du "$VAR"/*` thành `du /*` và in số rác trông như thật.
RUNDIR '[ -n "$PLAYWRIGHT_BROWSERS_PATH" ] || { echo "FAIL: thiếu ENV PLAYWRIGHT_BROWSERS_PATH" >&2; exit 1; }
        du -sm "$PLAYWRIGHT_BROWSERS_PATH"/* 2>/dev/null | awk "{printf \"%6d MiB  %s\\n\", \$1, \$2}"' \
  || { echo "FAIL: không đo được playwright-browsers" >&2; exit 1; }

echo
echo "== chuỗi GL/LLVM (chỉ apt kéo vào, runner headless không dùng)"
# ffmpeg -> libavdevice -> libgl1 -> libglx0 -> libglx-mesa0 -> libgl1-mesa-dri ->
# libllvm15. Chỉ in để quyết định phương án; vắng mặt là hợp lệ (0 MiB).
RUNDIR "dpkg-query -W -f='\${Installed-Size}\t\${Package}\n' libllvm15 libgl1-mesa-dri libglx-mesa0 2>/dev/null \
        | awk -F'\t' '{printf \"%6.1f MiB  %s\\n\", \$1/1024, \$2}' || true" \
  || { echo "FAIL: không kiểm được chuỗi GL/LLVM" >&2; exit 1; }

echo
echo "== apt package tốn chỗ nhất (Installed-Size, đo trong image)"
RUNDIR "dpkg-query -W -f='\${Installed-Size}\t\${Package}\n' \
        | sort -rn | head -n 15 | awk -F'\t' '{printf \"%6.1f MiB  %s\n\", \$1/1024, \$2}'" \
  || { echo "FAIL: dpkg-query lỗi" >&2; exit 1; }

echo
echo "OK: số trên là số thật của $IMAGE; dán vào issue/README thay cho số cũ."
