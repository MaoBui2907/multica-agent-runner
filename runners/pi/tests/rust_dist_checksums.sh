#!/usr/bin/env bash
# Verify the per-arch sha256 table in runners/pi/Dockerfile against the real
# static.rust-lang.org tarballs (HYP-332 AC7).
#
#   bash runners/pi/tests/rust_dist_checksums.sh                 # cả 2 arch
#   bash runners/pi/tests/rust_dist_checksums.sh arm64           # như CI (arm64)
#   bash runners/pi/tests/rust_dist_checksums.sh amd64 /tmp/dir  # dùng lại tarball đã tải
#
# Không cần docker: chỉ đọc bảng sha trong Dockerfile rồi `sha256sum -c`. Nhờ
# đọc TỪ Dockerfile (không chép lại lần 2), một chữ số sai trong bảng sha của
# Dockerfile sẽ đỏ ở đây chứ không phải ở job build arm64 (nơi lỗi chỉ hiện sau
# ~20 phút và chỉ khi push main/tag).
#
# `arm64` ở đây thay cho build arm64 đầy đủ trong PR: QEMU build cả image vượt
# 30 phút của job, còn hash + tarball thật là thứ dễ sai nhất.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
DOCKERFILE="$here/../Dockerfile"
ARCH_ARG=${1:-both}
CACHE=${2:-}
[ -r "$DOCKERFILE" ] || { echo "không đọc được $DOCKERFILE" >&2; exit 1; }

case "$ARCH_ARG" in
  amd64|arm64) ARCHES=$(printf '%s\n' "$ARCH_ARG") ;;
  both)        ARCHES=$(printf 'amd64\narm64\n') ;;
  *) echo "usage: $0 [amd64|arm64|both] [cache-dir]" >&2; exit 2 ;;
esac

VER=$(sed -n 's/^ARG RUST_VERSION=//p' "$DOCKERFILE" | head -n 1)
DATE=$(sed -n 's/^ARG RUST_DIST_DATE=//p' "$DOCKERFILE" | head -n 1)
[ -n "$VER" ] && [ -n "$DATE" ] || { echo "Dockerfile thiếu ARG RUST_VERSION/RUST_DIST_DATE" >&2; exit 1; }

# Bảng sha nằm trong `case "${TARGETARCH}"`, mỗi arch một nhánh:
#   amd64) RUST_ARCH=x86_64-unknown-linux-gnu; \
#          SHA_RUSTC=…; SHA_RUST_STD=…; … ;;
arch_block() { # arch_block <amd64|arm64>
  sed -n "/^ *$1) RUST_ARCH=/,/;; *\\\\\$/p" "$DOCKERFILE"
}
sha_for() { # sha_for <block> <SHA_KEY>
  printf '%s\n' "$1" | sed -n "s/.*$2=\([0-9a-f]\{64\}\).*/\1/p" | head -n 1
}
# rust-src là component arch-independent: một dòng, nằm ngoài case.
SHA_SRC=$(sed -n 's/.*SHA_RUST_SRC=\([0-9a-f]\{64\}\).*/\1/p' "$DOCKERFILE" | head -n 1)
[ -n "$SHA_SRC" ] || { echo "Dockerfile thiếu SHA_RUST_SRC" >&2; exit 1; }

DIST="https://static.rust-lang.org/dist/$DATE"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
[ -n "$CACHE" ] && { mkdir -p "$CACHE"; WORK="$CACHE"; trap - EXIT; }

fails=0
ok=0
total=0
for arch in $ARCHES; do
  block=$(arch_block "$arch")
  [ -n "$block" ] || { echo "FAIL  không thấy nhánh '$arch) RUST_ARCH=…' trong Dockerfile" >&2; exit 1; }
  rust_arch=$(printf '%s\n' "$block" | sed -n 's/.*RUST_ARCH=\([^;]*\);.*/\1/p' | head -n 1)
  [ -n "$rust_arch" ] || { echo "FAIL  nhánh $arch thiếu RUST_ARCH" >&2; exit 1; }

  # key trong Dockerfile → tên component trong tên file dist
  for pair in "SHA_RUSTC rustc" "SHA_RUST_STD rust-std" "SHA_CARGO cargo" \
              "SHA_CLIPPY clippy" "SHA_RUSTFMT rustfmt"; do
    key=${pair% *}; comp=${pair#* }
    sha=$(sha_for "$block" "$key")
    file="$comp-$VER-$rust_arch.tar.xz"
    total=$((total + 1))
    if [ -z "$sha" ]; then
      echo "FAIL  $arch: thiếu $key trong Dockerfile" >&2; fails=$((fails + 1)); continue
    fi
    [ -s "$WORK/$file" ] || curl -fsSL -o "$WORK/$file" "$DIST/$file"
    if echo "$sha  $WORK/$file" | sha256sum -c - >/dev/null 2>&1; then
      echo "PASS  $arch: $file"; ok=$((ok + 1))
    else
      echo "FAIL  $arch: $file — sha256 không khớp bảng trong Dockerfile" >&2
      fails=$((fails + 1))
    fi
  done
  # rust-src: một file cho mọi arch, chỉ kiểm một lần mỗi arch được yêu cầu
  file="rust-src-$VER.tar.xz"
  total=$((total + 1))
  [ -s "$WORK/$file" ] || curl -fsSL -o "$WORK/$file" "$DIST/$file"
  if echo "$SHA_SRC  $WORK/$file" | sha256sum -c - >/dev/null 2>&1; then
    echo "PASS  $arch: $file (arch-independent)"; ok=$((ok + 1))
  else
    echo "FAIL  $arch: $file — sha256 không khớp SHA_RUST_SRC" >&2
    fails=$((fails + 1))
  fi
done

echo
if [ "$fails" -ne 0 ]; then
  echo "RUST-DIST-CHECKSUM: FAIL ($fails/$total) — Rust $VER, dist $DATE" >&2
  exit 1
fi
echo "RUST-DIST-CHECKSUM: PASS ($ok/$total tarball, Rust $VER, dist $DATE)"
