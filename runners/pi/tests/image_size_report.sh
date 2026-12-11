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
echo "== tổng (uncompressed, docker inspect .Size)"
echo "$IMAGE size = ${BYTES} bytes = $(mib "$BYTES") MiB"

echo
echo "== layer lớn nhất (docker history, compressed=false)"
# 15 dòng đầu theo dung lượng; layer 0 B là metadata.
"$ENGINE" history --format '{{.Size}}\t{{.CreatedBy}}' "$IMAGE" \
  | sort -h -r -k1,1 \
  | head -n 15 \
  | sed 's/\t/  /g'

echo
echo "== du theo đường dẫn tốn chỗ (đo TRONG image, uid 1000 đọc được)"
RUNDIR() { "$ENGINE" run --rm --entrypoint sh "$IMAGE" -c "$1"; }
RUNDIR '
  sum=0
  for p in /usr/local/lib/rust /usr/local/lib/pi-runner/tts \
           /usr/local/lib/pi-runner/playwright-browsers /usr/local/lib/node_modules \
           /usr/local/lib/pi-bolt /usr/local/lib/rust/lib /usr/lib/python3/dist-packages; do
    [ -e "$p" ] || continue
    v=$(du -sm "$p" | cut -f1); sum=$((sum + v))
    printf "%6d MiB  %s\n" "$v" "$p"
  done
  # Tổng các đường dẫn đo được so với `inspect .Size` ở trên: hai số này phải
  # xấp xỉ nhau. Lệch nhiều nghĩa là còn chỗ tốn dung lượng chưa được liệt kê
  # (hoặc layer/du đang đếm khác nhau) — in ra để không ai phải cộng tay.
  printf "%6d MiB  TỔNG các đường dẫn trên\n" "$sum"
' || { echo "FAIL: du trong image lỗi" >&2; exit 1; }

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
