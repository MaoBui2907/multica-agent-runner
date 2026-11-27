#!/usr/bin/env python3
"""Text (stdin) → 44.1 kHz mono WAV via Supertonic 3. Called by /usr/local/bin/tts.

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
p.add_argument("--voice", default="M1")
p.add_argument("--steps", type=int, default=4)
p.add_argument("--speed", type=float, default=1.05)
p.add_argument("--out", required=True)
a = p.parse_args()

# Models are vendored into the image: never reach for the Hub, even by accident.
os.environ["HF_HUB_OFFLINE"] = "1"

text = sys.stdin.read().strip()
if not text:
    print("tts_en: empty text", file=sys.stderr)
    sys.exit(1)

try:
    from supertonic.loader import load_model, load_voice_style_from_name
except Exception as e:  # missing dep / broken install → engine unavailable, not bad input
    print(f"tts_en: engine unavailable (import supertonic failed): {e}", file=sys.stderr)
    sys.exit(3)

# auto_download=False: a missing file is a broken image, never a download.
try:
    model = load_model(a.model_dir, auto_download=False)
except Exception as e:
    print(f"tts_en: engine unavailable (cannot load {a.model_dir}): {e}", file=sys.stderr)
    sys.exit(3)

try:
    style = load_voice_style_from_name(a.model_dir, a.voice)
except FileNotFoundError as e:  # unknown voice name
    print(f"tts_en: {e}", file=sys.stderr)
    sys.exit(2)
except Exception as e:
    print(f"tts_en: engine unavailable (cannot load voice {a.voice}): {e}", file=sys.stderr)
    sys.exit(3)

t0 = time.time()
try:
    # lang is hard-coded: this engine is the English one, the wrapper only routes
    # `--lang en` here, and Supertonic 3 must never read VI text.
    wav, _ = model([text], style, a.steps, a.speed, "en")
except Exception as e:
    print(f"tts_en: synthesis failed: {e}", file=sys.stderr)
    sys.exit(3)

dt = time.time() - t0
if wav is None or wav.shape[1] == 0:
    print("tts_en: engine produced no audio", file=sys.stderr)
    sys.exit(3)

secs = wav.shape[1] / model.sample_rate
print(
    f"tts_en: {secs:.1f}s audio @ {model.sample_rate} Hz in {dt:.1f}s "
    f"(RTF {dt / secs:.2f}, voice={a.voice}, steps={a.steps})",
    file=sys.stderr,
)

# Explicit container/bit depth: the output name may be a temp file without a
# .wav suffix, and the contract is 44.1 kHz mono 16-bit PCM WAV.
import soundfile as sf

sf.write(a.out, wav.squeeze(), model.sample_rate, subtype="PCM_16", format="WAV")
