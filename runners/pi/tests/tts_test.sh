#!/bin/sh
# Self-check cho đường text → audio (HYP-167). Chạy TRONG image runner:
#   docker run --rm --entrypoint sh <image> /usr/local/lib/pi-runner/tests/tts_test.sh
# Thuần POSIX sh + od (không mạng): assert trên header WAV thật, không chỉ "exit 0".
#
# Hai case VI/EN là nghiệm thu THẬT của engine/model từng ngôn ngữ: chưa cấu
# hình engine cho `vi`/`en` trong engines.conf thì chúng đỏ, đúng như mong đợi —
# không có skip, không có PASS giả.
set -eu

TTS=${TTS_BIN:-/usr/local/bin/tts}
TTS_HOME=${TTS_HOME:-/usr/local/lib/pi-runner/tts}

fails=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
ok()  { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*" >&2; fails=$((fails + 1)); }

# magic <file> <offset> → 4 ký tự, vd RIFF
magic() { od -An -c -j "$2" -N 4 "$1" | tr -d ' \n'; }
u16()   { od -An -tu2 -j "$2" -N 2 "$1" | tr -d ' \n'; }
u32()   { od -An -tu4 -j "$2" -N 4 "$1" | tr -d ' \n'; }

is_wav() { [ -f "$1" ] && [ "$(magic "$1" 0)" = RIFF ] && [ "$(magic "$1" 8)" = WAVE ]; }

# Số giây (làm tròn xuống) từ kích thước data của WAV PCM 44-byte header.
seconds() {
  bytes=$(( $(wc -c < "$1") - 44 ))
  per_sec=$(( $(u32 "$1" 24) * $(u16 "$1" 22) * $(u16 "$1" 34) / 8 ))
  [ "$per_sec" -gt 0 ] || { echo 0; return; }
  echo $(( bytes / per_sec ))
}

# audio_case <lang> <file> — sinh + assert khung WAV tối thiểu cho một ngôn ngữ.
audio_case() {
  _lang=$1; _wav=$2
  if "$TTS" -o "$_wav" --lang "$_lang" "Xin chào, đây là bản kiểm tra giọng nói." \
       > "$tmp/$_lang.out" 2> "$tmp/$_lang.err"; then
    ok "$_lang: exit 0"
  else
    bad "$_lang: exit != 0"
    sed 's/^/     | /' "$tmp/$_lang.err" >&2 || true
    return 0
  fi
  is_wav "$_wav" && ok "$_lang: RIFF/WAVE header" || bad "$_lang: không phải WAV"
  [ -s "$tmp/$_lang.out" ] && bad "$_lang: stdout phải rỗng" || ok "$_lang: stdout rỗng"
  if [ -f "$_wav" ]; then
    rate=$(u32 "$_wav" 24); ch=$(u16 "$_wav" 22); bits=$(u16 "$_wav" 34); secs=$(seconds "$_wav")
    [ "$ch" = 1 ]    && ok "$_lang: mono"       || bad "$_lang: channels $ch != 1"
    [ "$bits" = 16 ] && ok "$_lang: 16-bit"     || bad "$_lang: bits $bits != 16"
    [ "$secs" -ge 1 ] && ok "$_lang: ${secs}s @ ${rate} Hz (> 1s)" \
                      || bad "$_lang: duration ${secs}s, cần > 1s"
  fi
}

printf '# tts self-check (%s, TTS_HOME=%s)\n' "$TTS" "$TTS_HOME"

# ── 1. từng ngôn ngữ có engine/model riêng ──────────────────
audio_case vi "$tmp/vi.wav"
audio_case en "$tmp/en.wav"

# ── 2. --voice dùng được ────────────────────────────────────
if "$TTS" -o "$tmp/voice.wav" --lang vi --voice 1 "Giọng số một." 2> /dev/null; then
  is_wav "$tmp/voice.wav" && ok "--voice 1: sinh được WAV" || bad "--voice 1: không phải WAV"
else
  bad "--voice 1: exit != 0"
fi

# ── 3. text rỗng → exit 1, KHÔNG tạo file ───────────────────
printf '  \t \n' | "$TTS" -o "$tmp/empty.wav" --lang vi 2> /dev/null && rc=0 || rc=$?
[ "$rc" = 1 ] && ok "text rỗng: exit 1" || bad "text rỗng: exit $rc, cần 1"
[ -f "$tmp/empty.wav" ] && bad "text rỗng: vẫn tạo file output" || ok "text rỗng: không tạo file"

# ── 4. thiếu -o → exit 2, thiếu --lang → exit 2 ─────────────
"$TTS" --lang vi "xin chào" > /dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" = 2 ] && ok "thiếu -o: exit 2" || bad "thiếu -o: exit $rc, cần 2"

"$TTS" -o "$tmp/nolang.wav" "xin chào" > /dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" = 2 ] && ok "thiếu --lang: exit 2" || bad "thiếu --lang: exit $rc, cần 2"

# ── 5. --lang lạ → exit 2 ───────────────────────────────────
"$TTS" -o "$tmp/xx.wav" --lang xx "hello" > /dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" = 2 ] && ok "--lang xx: exit 2" || bad "--lang xx: exit $rc, cần 2"
[ -f "$tmp/xx.wav" ] && bad "--lang xx: vẫn tạo file" || true

# ── 6. ngôn ngữ không có engine → exit 1, KHÔNG fallback ────
# Conf tạm chỉ có `vi`: hỏi `en` phải đỏ, không được mượn giọng vi.
stub="$tmp/stubhome"
mkdir -p "$stub"
printf 'vi piper %s\n' "$tmp/does-not-exist.onnx" > "$stub/engines.conf"
TTS_HOME="$stub" "$TTS" -o "$tmp/noengine.wav" --lang en "hello" 2> "$tmp/noengine.err" \
  && rc=0 || rc=$?
[ "$rc" = 1 ] && ok "lang không có engine: exit 1" || bad "lang không có engine: exit $rc, cần 1"
grep -q "no engine configured" "$tmp/noengine.err" \
  && ok "lang không có engine: thông điệp rõ" || bad "lang không có engine: thiếu thông điệp"
[ -f "$tmp/noengine.wav" ] && bad "lang không có engine: vẫn tạo file" || true

# ── 7. model khai báo nhưng thiếu file → exit 1 ─────────────
TTS_HOME="$stub" "$TTS" -o "$tmp/nomodel.wav" --lang vi "xin chào" 2> /dev/null && rc=0 || rc=$?
[ "$rc" = 1 ] && ok "thiếu model: exit 1" || bad "thiếu model: exit $rc, cần 1"
[ -f "$tmp/nomodel.wav" ] && bad "thiếu model: vẫn tạo file" || ok "thiếu model: không tạo file"

printf '# %d failure(s)\n' "$fails"
[ "$fails" -eq 0 ]
