# multica-agent-runner

Custom runner image for a self-hosted Multica install: the `multica` CLI plus the
pi coding agent, built and published as
`ghcr.io/<owner>/multica-agent-runner/pi`.

| Path | What |
| --- | --- |
| `runners/pi/` | Dockerfile, entrypoint, heavy-work gate, helper CLIs and tests |
| `deploy/k8s/` | Reference StatefulSet manifest + deploy notes (CI never applies it) |
| `.github/workflows/build-pi-runner.yml` | Contract jobs on PRs, build/push on `main` and `v*` tags |

```bash
docker build -t pi-runner:local runners/pi
bash runners/pi/tests/image_contract_test.sh pi-runner:local   # env file → daemon start
docker run --rm --entrypoint sh pi-runner:local /usr/local/lib/pi-runner/tests/tts_test.sh
```

Deploying: see [`deploy/k8s/README.md`](deploy/k8s/README.md).

## TTS (text → audio)

Offline text-to-speech, installed in the image — no network, no API key, no GPU,
nothing downloaded at runtime. Useful for voiceover on short video demos.

```bash
tts -o out.wav "Xin chào, đây là bản tin hôm nay."       # Vietnamese, default voice
tts -o out.wav --voice 12 "Giọng khác."                  # speaker 0..64
tts -o out.wav --lang en "Hello, this is English."       # English
tts -o out.wav < script.txt                               # text from stdin
```

| Flag | Meaning |
| --- | --- |
| `-o`, `--out FILE` | output WAV — **required** |
| `--voice N` | speaker id of the `vi` model, `0..64` (default `0`; ignored for `en`) |
| `--lang vi\|en` | `vi` (default, piper) or `en` (espeak-ng) |
| `-h`, `--help` | usage |

Text is taken from the remaining arguments, or from stdin when there are none.
stdout stays empty (piper/espeak-ng logs go to stderr), so `tts` is safe to pipe
or to capture in `$(...)`.

Exit codes: `0` ok, `1` empty text / missing model / write failure (no output file
is left behind — stdout of `tts` is never a half-written WAV), `2` bad usage.

### Output format

- `--lang vi`: piper, **16 kHz mono 16-bit PCM** WAV.
- `--lang en`: espeak-ng, **22.05 kHz mono 16-bit PCM** WAV. espeak-ng cannot
  change its sample rate, so resample EN audio if you need it to match VI.

### Model

Default voice: **`vi_VN-vivos-x_low`** from
[`rhasspy/piper-voices`](https://huggingface.co/rhasspy/piper-voices) (26.5 MB,
65 speakers), at `/usr/local/lib/pi-runner/tts/vi_VN-vivos-x_low.onnx`. Engine is
[piper](https://github.com/rhasspy/piper) `2023.11.14-2`, extracted to
`/usr/local/lib/pi-runner/tts/piper`. Both are pinned by sha256 at build time.

Another piper voice can be used without rebuilding, as long as it is a `.onnx`
plus its `.onnx.json` sitting next to each other:

```bash
tts -o out.wav --voice 0 "..."                                    # still the default model
TTS_MODEL=/models/vi_VN-other.onnx tts -o out.wav "..."           # override the voice
```

`TTS_HOME` moves the whole install directory (engine + data); `TTS_MODEL` moves
just the voice. Voices for other languages stay limited to `en` via `espeak-ng`
unless they are installed the same way.

### Limits

- Text → audio only. There is **no video pipeline** here: no timeline, no
  subtitles, no muxing. Build the video elsewhere and use these WAVs as audio
  tracks.
- One voice at a time, no SSML, no per-word timings.
- CPU only; real-time factor of the default voice on the runner is well below 1
  (≈0.4), so a 30 s clip takes ~3 s including model load.
- The `vi` model is `x_low` quality — fine for short-form voiceover, not for
  narration-grade audio.
