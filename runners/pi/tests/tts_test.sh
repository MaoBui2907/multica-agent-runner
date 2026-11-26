#!/bin/sh
# Self-check cho đường text → audio (HYP-167, spec v2). Chạy TRONG image runner:
#   docker run --rm --entrypoint sh <image> /usr/local/lib/pi-runner/tests/tts_test.sh
# Thuần POSIX sh + od (không mạng, không python ngoài chính CLI): assert trên
# header WAV thật, không chỉ "exit 0".
#
# EN hiện có engine (Supertonic 3) ⇒ case EN nghiệm thu WAV thật: exit 0, 44.1kHz,
# mono 16-bit, > 1s. Không-fallback hai chiều vẫn được kiểm bằng case
# TTS_VI_MODEL/TTS_EN_MODEL=/nonexistent (exit 3, không tạo file).
set -eu

TTS=${TTS_BIN:-/usr/local/bin/tts}
TTS_HOME=${TTS_HOME:-/usr/local/lib/pi-runner/tts}
CONF="$TTS_HOME/engines.conf"

fails=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
ok()   { printf 'PASS  %s\n' "$*"; }
skip() { printf 'SKIP  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*" >&2; fails=$((fails + 1)); }

magic() { od -An -c -j "$2" -N 4 "$1" | tr -d ' \n'; }
u16()   { od -An -tu2 -j "$2" -N 2 "$1" | tr -d ' \n'; }
u32()   { od -An -tu4 -j "$2" -N 4 "$1" | tr -d ' \n'; }
is_wav() { [ -f "$1" ] && [ "$(magic "$1" 0)" = RIFF ] && [ "$(magic "$1" 8)" = WAVE ]; }
seconds() {
  _bytes=$(( $(wc -c < "$1") - 44 ))
  _per=$(( $(u32 "$1" 24) * $(u16 "$1" 22) * $(u16 "$1" 34) / 8 ))
  [ "$_per" -gt 0 ] || { echo 0; return; }
  echo $(( _bytes / _per ))
}

# run <log-name> -- <tts args...> ; text từ stdin nếu provided
run() {
  _log=$1; shift
  _rc=0
  "$@" > "$tmp/$_log.out" 2> "$tmp/$_log.err" || _rc=$?
  echo "$_rc"
}

conf_has() { [ -r "$CONF" ] && grep -qE "^[[:space:]]*$1[[:space:]]" "$CONF"; }

printf '# tts self-check (%s, TTS_HOME=%s)\n' "$TTS" "$TTS_HOME"

# engines.conf phải khai cả hai ngôn ngữ: thiếu dòng nào là image thiếu engine đó.
for l in vi en; do
  conf_has "$l" && ok "engines.conf: có dòng '$l'" || bad "engines.conf: thiếu dòng '$l'"
done

# ── 1. VI: WAV thật, 24 kHz mono 16-bit, > 1s, stdout sạch ──
rc=$(printf 'Xin chào, đây là bản kiểm tra giọng đọc tiếng Việt của runner.\n' \
     | run vi "$TTS" --lang vi -o "$tmp/vi.wav")
if [ "$rc" = 0 ] && is_wav "$tmp/vi.wav"; then
  ok "vi: exit 0 + RIFF/WAVE"
  [ "$(u32 "$tmp/vi.wav" 24)" = 24000 ] && ok "vi: 24000 Hz" || bad "vi: sample rate $(u32 "$tmp/vi.wav" 24) != 24000"
  [ "$(u16 "$tmp/vi.wav" 22)" = 1 ]     && ok "vi: mono"      || bad "vi: không mono"
  [ "$(u16 "$tmp/vi.wav" 34)" = 16 ]    && ok "vi: 16-bit"    || bad "vi: không 16-bit"
  secs=$(seconds "$tmp/vi.wav")
  [ "$secs" -ge 1 ] && ok "vi: ${secs}s (> 1s)" || bad "vi: duration ${secs}s, cần > 1s"
  [ -s "$tmp/vi.out" ] && bad "vi: stdout phải rỗng" || ok "vi: stdout rỗng"
else
  bad "vi: exit $rc hoặc output không phải WAV"
  sed 's/^/     | /' "$tmp/vi.err" >&2 || true
fi

# ── 2. EN: Supertonic 3 — WAV thật 44.1 kHz mono 16-bit, > 1s ─
rc=$(printf 'Hello, this is the English check.\n' | run en "$TTS" --lang en -o "$tmp/en.wav")
if [ "$rc" = 0 ] && is_wav "$tmp/en.wav"; then
  ok "en: exit 0 + RIFF/WAVE"
  [ "$(u32 "$tmp/en.wav" 24)" = 44100 ] && ok "en: 44100 Hz" || bad "en: sample rate $(u32 "$tmp/en.wav" 24) != 44100"
  [ "$(u16 "$tmp/en.wav" 22)" = 1 ]     && ok "en: mono"      || bad "en: không mono"
  [ "$(u16 "$tmp/en.wav" 34)" = 16 ]    && ok "en: 16-bit"    || bad "en: không 16-bit"
  secs=$(seconds "$tmp/en.wav")
  [ "$secs" -ge 1 ] && ok "en: ${secs}s (> 1s)" || bad "en: duration ${secs}s, cần > 1s"
  [ -s "$tmp/en.out" ] && bad "en: stdout phải rỗng" || ok "en: stdout rỗng"
else
  bad "en: exit $rc hoặc output không phải WAV"
  sed 's/^/     | /' "$tmp/en.err" >&2 || true
fi

# ── 3. text rỗng → exit 1, KHÔNG tạo file ───────────────────
rc=$(printf '  \t \n' | run empty "$TTS" --lang vi -o "$tmp/empty.wav")
[ "$rc" = 1 ] && ok "text rỗng: exit 1" || bad "text rỗng: exit $rc, cần 1"
[ -f "$tmp/empty.wav" ] && bad "text rỗng: vẫn tạo file" || ok "text rỗng: không tạo file"

# ── 4. lỗi tham số → exit 2 ────────────────────────────────
rc=$(run noout "$TTS" --lang vi "xin chào")
[ "$rc" = 2 ] && ok "thiếu -o: exit 2" || bad "thiếu -o: exit $rc, cần 2"

rc=$(run nolang "$TTS" -o "$tmp/nolang.wav" "xin chào")
[ "$rc" = 2 ] && ok "thiếu --lang: exit 2" || bad "thiếu --lang: exit $rc, cần 2"

rc=$(run fr "$TTS" --lang fr -o "$tmp/fr.wav" "bonjour")
[ "$rc" = 2 ] && ok "--lang fr: exit 2" || bad "--lang fr: exit $rc, cần 2"
[ -f "$tmp/fr.wav" ] && bad "--lang fr: vẫn tạo file" || true

rc=$(run badvoice "$TTS" --lang vi --voice "Không Có Giọng Này" -o "$tmp/badvoice.wav" "xin chào")
[ "$rc" = 2 ] && ok "--voice sai: exit 2" || bad "--voice sai: exit $rc, cần 2"
grep -q "valid voices" "$tmp/badvoice.err" && ok "--voice sai: in danh sách voice" \
                                          || bad "--voice sai: thiếu danh sách voice"
[ -f "$tmp/badvoice.wav" ] && bad "--voice sai: vẫn tạo file" || true

# ── 5. engine VI không khả dụng → exit 3, KHÔNG fallback ────
rc=0
TTS_VI_MODEL=/nonexistent/model-dir "$TTS" --lang vi -o "$tmp/nomodel.wav" "xin chào" \
  > "$tmp/nomodel.out" 2> "$tmp/nomodel.err" || rc=$?
[ "$rc" = 3 ] && ok "thiếu model VI: exit 3" || bad "thiếu model VI: exit $rc, cần 3"
[ -f "$tmp/nomodel.wav" ] && bad "thiếu model VI: vẫn tạo file" || ok "thiếu model VI: không tạo file"

# ── 5b. engine EN không khả dụng → exit 3, KHÔNG fallback sang VI ──
rc=0
TTS_EN_MODEL=/nonexistent/model-dir "$TTS" --lang en -o "$tmp/nomodel-en.wav" "hello" \
  > "$tmp/nomodel-en.out" 2> "$tmp/nomodel-en.err" || rc=$?
[ "$rc" = 3 ] && ok "thiếu model EN: exit 3" || bad "thiếu model EN: exit $rc, cần 3"
[ -f "$tmp/nomodel-en.wav" ] && bad "thiếu model EN: vẫn tạo file" || ok "thiếu model EN: không tạo file"
grep -qi "supertonic3" "$tmp/nomodel-en.err" && bad "thiếu model EN: dùng engine VI để đọc tiếng Anh" \
                                             || ok "thiếu model EN: không fallback engine VI"
# VI vẫn phải chạy sau một lần EN hỏng: hai engine độc lập, không state chung.
rc=$(printf 'Xin chào.\n' | run vi-after-en "$TTS" --lang vi -o "$tmp/vi-after-en.wav")
[ "$rc" = 0 ] && ok "VI sau khi EN hỏng: exit 0" || bad "VI sau khi EN hỏng: exit $rc, cần 0"

# ── 6. không ghi được output → != 0, không rác ──────────────
# root bỏ qua quyền thư mục nên case này chỉ có nghĩa với uid thường (image
# runner và CI đều chạy uid 1000).
if [ "$(id -u)" = 0 ]; then
  skip "thư mục read-only: bỏ qua khi chạy bằng root"
else
  ro="$tmp/ro"
  mkdir -p "$ro"; chmod 500 "$ro"
  rc=$(run nowrite "$TTS" --lang vi -o "$ro/out.wav" "xin chào")
  [ "$rc" != 0 ] && ok "thư mục read-only: exit $rc (!= 0)" || bad "thư mục read-only: exit 0"
  leftover=$(ls -A "$ro" 2>/dev/null | wc -l)
  [ "$leftover" = 0 ] && ok "thư mục read-only: không để lại file rác" \
                      || bad "thư mục read-only: còn $leftover file rác"
  chmod 700 "$ro"
fi

printf '# %d failure(s)\n' "$fails"
[ "$fails" -eq 0 ]
