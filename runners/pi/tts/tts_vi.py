#!/usr/bin/env python3
"""Text (stdin) → 24 kHz mono WAV via VieNeu-TTS v3 Nano. Called by /usr/local/bin/tts.

Kept deliberately thin: the sh wrapper owns argument parsing, voice validation and
the atomic rename; this file only loads the vendored ONNX graphs and synthesizes.

Exit: 0 ok · 1 empty text · 2 unknown voice · 3 engine/model unavailable.
"""
import argparse
import os
import sys
import time

p = argparse.ArgumentParser()
p.add_argument("--model-dir", required=True)
p.add_argument("--voice", default="Mai Anh")
p.add_argument("--steps", type=int, default=16)
p.add_argument("--out", required=True)
a = p.parse_args()

# Models are vendored into the image: never reach for the Hub, even by accident.
os.environ["HF_HUB_OFFLINE"] = "1"

text = sys.stdin.read().strip()
if not text:
    print("tts_vi: empty text", file=sys.stderr)
    sys.exit(1)

try:
    from vieneu import Vieneu
except Exception as e:  # missing dep / broken install → engine unavailable, not bad input
    print(f"tts_vi: engine unavailable (import vieneu failed): {e}", file=sys.stderr)
    sys.exit(3)

try:
    tts = Vieneu(mode="v3nano", onnx_dir=a.model_dir)
except Exception as e:
    print(f"tts_vi: engine unavailable (cannot load {a.model_dir}): {e}", file=sys.stderr)
    sys.exit(3)

t0 = time.time()
try:
    audio = tts.infer(text, voice=a.voice, steps=a.steps, apply_watermark=False)
except ValueError as e:  # unknown voice name
    print(f"tts_vi: {e}", file=sys.stderr)
    sys.exit(2)
except Exception as e:
    print(f"tts_vi: synthesis failed: {e}", file=sys.stderr)
    sys.exit(3)

dt = time.time() - t0
if audio is None or len(audio) == 0:
    print("tts_vi: engine produced no audio", file=sys.stderr)
    sys.exit(3)

secs = len(audio) / tts.sample_rate
print(
    f"tts_vi: {secs:.1f}s audio @ {tts.sample_rate} Hz in {dt:.1f}s "
    f"(RTF {dt / secs:.2f}, voice={a.voice}, steps={a.steps})",
    file=sys.stderr,
)

# Explicit container/bit depth: the output name may be a temp file without a
# .wav suffix, and the contract is 24 kHz mono 16-bit PCM WAV.
import soundfile as sf

sf.write(a.out, audio, tts.sample_rate, subtype="PCM_16", format="WAV")
