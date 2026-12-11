#!/usr/bin/env bash
# Contract nghiệm thu HYP-165 trên IMAGE THẬT: agent (uid 1000) dùng được
# ffmpeg/ffprobe, ffmpeg đi qua gate, ffprobe thì không.
#
# Vì sao ffmpeg gated còn ffprobe không: pod chạy memory.oom.group=1 +
# swap.max=0 nên một encode chạy tự do giết *toàn bộ* task trên pod; gate giới
# hạn còn PI_BUILD_SLOTS encode đồng thời và làm process group của nó killable
# bởi memory-brake. ffprobe rẻ, gọi liên tục — gate nó chỉ làm probe xếp hàng
# sau build.
#
# Dùng:
#   bash runners/pi/tests/media_toolchain_test.sh <image>                  # phải có đủ
#   bash runners/pi/tests/media_toolchain_test.sh <image> --expect-missing # negative control
#
# --expect-missing dùng cho image KHÔNG có ffmpeg (CI dùng node:22-bookworm-slim,
# base của pi-runner): trả 0 chỉ khi TẤT CẢ phép thử về tool đều fail — chứng
# minh assertion không xanh-giả. Cần docker (chạy trong job image-contract).
set -euo pipefail

IMAGE=${1:?usage: $0 <image> [--expect-missing]}
MODE=${2:-present}
case "$MODE" in
  present|--expect-missing) ;;
  *) echo "unknown mode: $MODE" >&2; exit 2 ;;
esac

GATE=/usr/local/lib/pi-runner/gate-bin

command -v docker >/dev/null 2>&1 || {
  echo "MEDIA-TOOLCHAIN: FAIL (không có docker trên máy này — phải chạy trong CI)" >&2
  exit 1
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "MEDIA-TOOLCHAIN: FAIL (không thấy image $IMAGE)" >&2
  exit 1
}

# Một container, mỗi fact một dòng key=value. --user 1000:1000 vì chạy bằng root
# thì phép thử vô nghĩa (root luôn "thấy" tool, và gate/uid là thứ đang kiểm).
probe=$(docker run --rm --user 1000:1000 -e HOME=/home/agent --entrypoint sh "$IMAGE" -ec '
  printf "uid=%s\n" "$(id -u)"
  printf "ffmpeg_path=%s\n" "$(command -v ffmpeg)"
  printf "ffmpeg_login=%s\n" "$(bash -lc "command -v ffmpeg" 2>/dev/null)"
  printf "ffmpeg_shlogin=%s\n" "$(sh -lc "command -v ffmpeg" 2>/dev/null)"
  if ffmpeg -version >/dev/null 2>&1; then echo ffmpeg_rc=0; else echo ffmpeg_rc=1; fi
  printf "ffprobe_path=%s\n" "$(command -v ffprobe)"
  if ffprobe -version >/dev/null 2>&1; then echo ffprobe_rc=0; else echo ffprobe_rc=1; fi
  # HYP-456: variant không có ffmpeg vẫn có thể resolve được `ffprobe` qua
  # variant-guard (symlink ⇒ exit 127). "Có đường dẫn" không phải "có tool", nên
  # phân loại tại đây thay vì so đường dẫn tuyệt đối (editor dùng static ffmpeg ở
  # /usr/local/bin, không phải /usr/bin).
  case "$(command -v ffprobe 2>/dev/null)" in
    "/usr/local/lib/pi-runner/gate-bin/"*) echo ffprobe_kind=gated ;;
    "") echo ffprobe_kind=missing ;;
    *) if ffprobe -version >/dev/null 2>&1; then echo ffprobe_kind=real; else echo ffprobe_kind=broken; fi ;;
  esac
' 2>/dev/null) || {
  echo "MEDIA-TOOLCHAIN: FAIL (docker run thất bại với $IMAGE)" >&2
  exit 1
}

field() { printf '%s\n' "$probe" | sed -n "s/^$1=//p"; }

# Bắt buộc ở cả hai mode: chạy root thì "không có ffmpeg" không chứng minh gì.
UID_IN_IMAGE=$(field uid)
if [ "$UID_IN_IMAGE" != "1000" ]; then
  echo "FAIL  container chạy uid '$UID_IN_IMAGE', cần 1000 — phép thử dưới root là vô nghĩa" >&2
  echo "MEDIA-TOOLCHAIN: FAIL" >&2
  exit 1
fi
echo "PASS  container chạy uid 1000"

PASSES=0
FAILS=0
PASSED_DESC=""
check() { # check <mô tả> <giá trị thật> <giá trị đúng>
  if [ "$2" = "$3" ]; then
    printf 'PASS  %s (%s)\n' "$1" "$2"
    PASSES=$((PASSES + 1))
    PASSED_DESC="$PASSED_DESC [$1]"
  else
    printf 'FAIL  %s (got %s, want %s)\n' "$1" "${2:-<empty>}" "$3" >&2
    FAILS=$((FAILS + 1))
  fi
}

check "ffmpeg resolve qua gate"                     "$(field ffmpeg_path)"    "$GATE/ffmpeg"
check "ffmpeg resolve qua gate trong bash -lc"      "$(field ffmpeg_login)"   "$GATE/ffmpeg"
check "ffmpeg resolve qua gate trong sh -lc"        "$(field ffmpeg_shlogin)" "$GATE/ffmpeg"
check "ffmpeg -version exit 0"                      "$(field ffmpeg_rc)"      "0"
# HYP-456: editor dùng static ffmpeg ⇒ ffprobe nằm ở /usr/local/bin (apt ffmpeg
# đã bỏ). Bất biến cần kiểm là "ffprobe là binary THẬT và không bị gate" — so
# đường dẫn tuyệt đối sẽ đỏ oan trên editor, còn "không nằm dưới gate-bin" sẽ
# XANH-GIẢ trên variant không có ffmpeg (variant-guard cũng không nằm dưới gate).
check "ffprobe là binary thật, KHÔNG bị gate"        "$(field ffprobe_kind)"  "real"
check "ffprobe -version exit 0"                     "$(field ffprobe_rc)"     "0"

echo
if [ "$MODE" = "present" ]; then
  if [ "$FAILS" -ne 0 ]; then
    echo "MEDIA-TOOLCHAIN: FAIL ($FAILS/$((PASSES + FAILS)) phép thử fail)" >&2
    exit 1
  fi
  echo "MEDIA-TOOLCHAIN: PASS ($PASSES phép thử)"
else
  # Control xanh = mọi phép thử trên đã fail. Có cái nào pass nghĩa là nó xanh-giả.
  if [ "$PASSES" -ne 0 ]; then
    echo "MEDIA-TOOLCHAIN: FAIL (negative control: $PASSES phép thử vẫn PASS trên image không có ffmpeg — assertion xanh-giả:$PASSED_DESC)" >&2
    exit 1
  fi
  echo "MEDIA-TOOLCHAIN: PASS (negative control: cả $FAILS phép thử đều fail trên $IMAGE, đúng như mong đợi)"
fi
