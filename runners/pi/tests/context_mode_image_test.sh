#!/usr/bin/env bash
# HYP-439 AC8 trên IMAGE THẬT — chạy trong CI (job `image-contract`), không cần k8s.
#
# Trả lời đúng câu hỏi mà test offline trên host không trả lời được: trong image
# đã build, chạy bằng uid 1000 (đúng identity runtime),
#   1. `node:sqlite` + FTS5 có dùng được với node CỦA IMAGE không (base image là
#      tag động `node:22-bookworm-slim`, nên không thể suy từ máy khác);
#   2. extension `context-mode.ts` có load được trong binary `pi` THẬT của image
#      không (typebox + registerTool resolve, không "Failed to load extension");
#   3. bật ⇒ có DB mode 600; tắt bằng `CONTEXT_MODE_ENABLED=false` ⇒ không handler,
#      không tool, KHÔNG file DB (AC1).
#
# Dùng: bash runners/pi/tests/context_mode_image_test.sh [image-tag]
set -euo pipefail

IMAGE="${1:-pi-runner:contract}"

command -v docker >/dev/null 2>&1 || {
  echo "CONTEXT-MODE-IMAGE: FAIL (không có docker trên máy này — job phải chạy trên runner có Docker)" >&2
  exit 1
}
docker image inspect "$IMAGE" >/dev/null 2>&1 || {
  echo "CONTEXT-MODE-IMAGE: FAIL (không thấy image $IMAGE — build 'docker build -t $IMAGE runners/pi' trước)" >&2
  exit 1
}

docker run --rm -i --user 1000:1000 --entrypoint sh "$IMAGE" -s <<'EOS'
set -eu

ENGINE=/usr/local/lib/pi-runner/pi-extensions/context-mode.ts
fail() { printf 'FAIL  %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS  %s\n' "$*"; }

# Không có extension trong image thì mọi thứ bên dưới vô nghĩa.
[ -r "$ENGINE" ] || fail "image không có $ENGINE đọc được bởi uid 1000"
pass "extension context-mode.ts có trong image, uid 1000 đọc được"
# Bất biến hình dạng image: /home/agent/.pi là subPath của PVC nên file bake ở
# đó không bao giờ tới runtime.
[ ! -e /home/agent/.pi ] || fail "image bake vào /home/agent/.pi — nội dung đó bị PVC che mất"
pass "image không bake gì vào \$HOME/.pi"

# ── 1. node:sqlite + FTS5 với node của image ────────────────────────────────
node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync(":memory:");
db.exec("CREATE VIRTUAL TABLE t USING fts5(body)");
db.prepare("INSERT INTO t(body) VALUES (?)").run("hello world");
const r = db.prepare("SELECT count(*) c FROM t WHERE t MATCH ?").get("hello");
if (Number(r.c) !== 1) { console.error("fts5 rows=" + r.c); process.exit(1); }
console.log("node " + process.version + ": node:sqlite + fts5 OK");
' || fail "node của image không có node:sqlite + FTS5"
pass "node:sqlite + FTS5 chạy được bằng node của image"

# ── 2. Load extension trong binary pi THẬT của image ───────────────────────
T=$(mktemp -d "${TMPDIR:-/tmp}/cm-image.XXXXXX")
mkdir -p "$T/home/.pi/agent/extensions" "$T/data"
cp "$ENGINE" "$T/home/.pi/agent/extensions/context-mode.ts"

out=$(env -i HOME="$T/home" PATH=/usr/local/bin:/usr/bin:/bin \
      CONTEXT_MODE_SELFTEST=1 CONTEXT_MODE_DATA_DIR="$T/data" \
      timeout 120 pi --list-models 2>&1 || true)
printf '%s\n' "$out" | grep -F 'context_mode' || true

case "$out" in
  *"Failed to load extension"*) fail "pi báo 'Failed to load extension' — typebox/registerTool không resolve trong binary" ;;
esac
pass "pi (binary thật trong image) load extension không lỗi"
case "$out" in
  *"context_mode = enabled"*) pass "log có 'context_mode = enabled'" ;;
  *) fail "không thấy log 'context_mode = enabled'" ;;
esac
case "$out" in
  *"context_mode selftest = ok"*) pass "AC8: node:sqlite + FTS5 chạy được trong chính binary pi của image" ;;
  *) fail "AC8: selftest không ok trong binary pi của image" ;;
esac
[ -f "$T/data/context-mode.sqlite" ] || fail "bật nhưng không có file DB"
[ "$(stat -c '%a' "$T/data/context-mode.sqlite")" = 600 ] || fail "DB không có mode 600"
[ "$(stat -c '%a' "$T/data")" = 700 ] || fail "thư mục data không có mode 700"
pass "AC9: DB mode 600 trong thư mục 700 (ngoài workdir)"

# ── 3. AC1: tắt ⇒ không handler, không tool, KHÔNG file DB ─────────────────
T_OFF=$(mktemp -d "${TMPDIR:-/tmp}/cm-image-off.XXXXXX")
mkdir -p "$T_OFF/home/.pi/agent/extensions" "$T_OFF/data"
cp "$ENGINE" "$T_OFF/home/.pi/agent/extensions/context-mode.ts"
out_off=$(env -i HOME="$T_OFF/home" PATH=/usr/local/bin:/usr/bin:/bin \
          CONTEXT_MODE_ENABLED=false CONTEXT_MODE_DATA_DIR="$T_OFF/data" \
          timeout 120 pi --list-models 2>&1 || true)
case "$out_off" in
  *"context_mode = disabled"*) pass "AC1: log có 'context_mode = disabled'" ;;
  *) fail "AC1: tắt nhưng không có log 'context_mode = disabled'" ;;
esac
[ ! -e "$T_OFF/data/context-mode.sqlite" ] || fail "AC1: tắt mà vẫn tạo file DB"
pass "AC1: tắt ⇒ KHÔNG tạo file DB"

rm -rf "$T" "$T_OFF"
echo "CONTEXT-MODE-IMAGE: PASS"
EOS
