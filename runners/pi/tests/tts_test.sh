#!/bin/sh
# Self-check cho đường text → audio (HYP-167). Chạy TRONG image runner:
#   docker run --rm --entrypoint sh <image> /usr/local/lib/pi-runner/tests/tts_test.sh
# Thuần POSIX sh + od (không python, không mạng): assert trên header WAV thật
# thay vì chỉ kiểm "exit 0" — file rỗng/sai sample rate vẫn phải đỏ.
set -eu

TTS=${TTS_BIN:-/usr/local/bin/tts}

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

# Số giây (nguyên, làm tròn xuống) từ kích thước data của WAV PCM 44-byte header.
seconds() {
  bytes=$(( $(wc -c < "$1") - 44 ))
  per_sec=$(( $(u32 "$1" 24) * $(u16 "$1" 22) * $(u16 "$1" 34) / 8 ))
  [ "$per_sec" -gt 0 ] || { echo 0; return; }
  echo $(( bytes / per_sec ))
}

printf '# tts self-check (%s)\n' "$TTS"

# ── 1. VI mặc định: 16 kHz mono 16-bit, > 1s, stdout sạch ────
if "$TTS" -o "$tmp/vi.wav" "Xin chào, đây là bản kiểm tra giọng nói tiếng Việt." \
     > "$tmp/vi.out" 2> "$tmp/vi.err"; then
  ok "VI: exit 0"
else
  bad "VI: exit != 0"
  sed 's/^/     | /' "$tmp/vi.err" >&2 || true
fi
if is_wav "$tmp/vi.wav"; then ok "VI: RIFF/WAVE header"; else bad "VI: không phải WAV"; fi
if [ -f "$tmp/vi.wav" ]; then
  rate=$(u32 "$tmp/vi.wav" 24); ch=$(u16 "$tmp/vi.wav" 22); bits=$(u16 "$tmp/vi.wav" 34)
  [ "$rate" = 16000 ] && ok "VI: 16000 Hz" || bad "VI: sample rate $rate != 16000"
  [ "$ch" = 1 ]       && ok "VI: mono"      || bad "VI: channels $ch != 1"
  [ "$bits" = 16 ]    && ok "VI: 16-bit"    || bad "VI: bits $bits != 16"
  secs=$(seconds "$tmp/vi.wav")
  [ "$secs" -ge 1 ]   && ok "VI: duration ${secs}s (> 1s)" || bad "VI: duration ${secs}s, cần > 1s"
fi
[ -s "$tmp/vi.out" ] && bad "VI: stdout phải rỗng, thấy $(wc -c < "$tmp/vi.out") byte" \
                     || ok "VI: stdout rỗng"

# ── 2. --voice trong 0..64 ──────────────────────────────────
if "$TTS" -o "$tmp/voice.wav" --voice 5 "Giọng số năm." 2> /dev/null; then
  is_wav "$tmp/voice.wav" && ok "--voice 5: sinh được WAV" || bad "--voice 5: không phải WAV"
else
  bad "--voice 5: exit != 0"
fi
"$TTS" -o "$tmp/voice-bad.wav" --voice 99 "x" 2> /dev/null && rc=0 || rc=$?
[ "$rc" = 2 ] && ok "--voice 99: exit 2" || bad "--voice 99: exit $rc, cần 2"
[ -f "$tmp/voice-bad.wav" ] && bad "--voice 99: vẫn tạo file" || true

# ── 3. EN (espeak-ng) ───────────────────────────────────────
if "$TTS" -o "$tmp/en.wav" --lang en "Hello, this is an English check." 2> /dev/null; then
  is_wav "$tmp/en.wav" && ok "EN: RIFF/WAVE header" || bad "EN: không phải WAV"
  secs=$(seconds "$tmp/en.wav")
  [ "$secs" -ge 1 ] && ok "EN: duration ${secs}s (> 1s)" || bad "EN: duration ${secs}s, cần > 1s"
else
  bad "EN: exit != 0"
fi

# ── 4. text rỗng → exit 1, KHÔNG tạo file ───────────────────
printf '  \t \n' | "$TTS" -o "$tmp/empty.wav" 2> /dev/null && rc=0 || rc=$?
[ "$rc" = 1 ] && ok "text rỗng: exit 1" || bad "text rỗng: exit $rc, cần 1"
[ -f "$tmp/empty.wav" ] && bad "text rỗng: vẫn tạo file output" || ok "text rỗng: không tạo file"

# ── 5. thiếu -o → exit 2 + usage ────────────────────────────
"$TTS" "xin chào" > /dev/null 2>&1 && rc=0 || rc=$?
[ "$rc" = 2 ] && ok "thiếu -o: exit 2" || bad "thiếu -o: exit $rc, cần 2"

# ── 6. thiếu model → exit != 0, không để lại file rác ───────
TTS_MODEL=/nonexistent/voice.onnx "$TTS" -o "$tmp/nomodel.wav" "xin chào" 2> /dev/null \
  && rc=0 || rc=$?
[ "$rc" != 0 ] && ok "thiếu model: exit $rc" || bad "thiếu model: exit 0"
[ -f "$tmp/nomodel.wav" ] && bad "thiếu model: vẫn tạo file" || ok "thiếu model: không tạo file"

printf '# %d failure(s)\n' "$fails"
[ "$fails" -eq 0 ]
