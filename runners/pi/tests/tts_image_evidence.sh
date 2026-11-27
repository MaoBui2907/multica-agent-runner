#!/bin/sh
# Bằng chứng TTS sinh TỪ IMAGE (HYP-187): mỗi ngôn ngữ một WAV 20–30s + wall/RTF/
# peak RSS, đo trong chính container, không mạng. CI gọi:
#
#   mkdir -p tts-evidence
#   docker run --rm --network none -v "$PWD/tts-evidence:/out" \
#     <image> /usr/local/lib/pi-runner/tests/tts_image_evidence.sh
#
# WAV + metrics-<lang>.json ghi ra $1 (mặc định /out) để upload artifact.
# Câu mẫu: /usr/local/lib/pi-runner/tests/tts_samples/<lang>.txt (cùng một nội
# dung voiceover demo, VI và EN), để lần chạy sau tái lập được y hệt.
set -eu

OUT=${1:-/out}
SAMPLES=${TTS_SAMPLES:-/usr/local/lib/pi-runner/tests/tts_samples}
mkdir -p "$OUT"

for lang in vi en; do
  txt="$SAMPLES/$lang.txt"
  [ -r "$txt" ] || { echo "missing sample text: $txt" >&2; exit 1; }
  python3 - "$lang" "$txt" "$OUT" <<'PY'
import json, os, resource, subprocess, sys, time, wave

lang, txt, out = sys.argv[1:4]
text = open(txt, encoding="utf-8").read().strip()
wav = os.path.join(out, f"sample-{lang}.wav")
runs = []
# Lần 1 = cold (model load tính vào wall), lần 2 = cache nóng: spec lấy lần 2.
for i in (1, 2):
    t0 = time.time()
    r = subprocess.run(["tts", "--lang", lang, "-o", wav, text], capture_output=True, text=True)
    wall = time.time() - t0
    if r.returncode != 0:
        sys.stderr.write(r.stderr)
        sys.exit(f"tts --lang {lang} failed (exit {r.returncode})")
    with wave.open(wav) as w:
        secs = w.getnframes() / w.getframerate()
        sr, ch, width = w.getframerate(), w.getnchannels(), w.getsampwidth()
    runs.append({"run": i, "wall_s": round(wall, 2), "audio_s": round(secs, 2),
                 "rtf": round(wall / secs, 2), "sample_rate": sr,
                 "channels": ch, "bits": width * 8})

peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss // 1024
last = runs[-1]
print(f"{lang}: {last['audio_s']}s @ {sr} Hz, {ch}ch {width*8}bit | "
      f"cold wall {runs[0]['wall_s']}s rtf {runs[0]['rtf']} | "
      f"warm wall {last['wall_s']}s rtf {last['rtf']} | peak RSS {peak}MB")
json.dump({"lang": lang, "runs": runs, "peak_rss_mb": peak,
           "wav_bytes": os.path.getsize(wav)},
          open(os.path.join(out, f"metrics-{lang}.json"), "w"), indent=2)

if not 20 <= last["audio_s"] <= 30:
    sys.exit(f"sample-{lang}.wav is {last['audio_s']}s, expected 20-30s")
# Ngân sách runner chỉ báo, không tự hạ chuẩn: vượt là số liệu cho CTO quyết.
if peak > 900:
    print(f"WARN {lang}: peak RSS {peak}MB over the 900MB budget")
if last["rtf"] > 2:
    print(f"WARN {lang}: warm RTF {last['rtf']} over the RTF<=2 budget")
PY
done

du -sh /usr/local/lib/pi-runner/tts/models/* | tee "$OUT/model-sizes.txt"
echo "evidence written to $OUT: $(ls "$OUT" | tr '\n' ' ')"
