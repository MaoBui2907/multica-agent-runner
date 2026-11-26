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

Offline text-to-speech at `/usr/local/bin/tts`. No network, no API key, no GPU:
model weights are vendored into the image at build time and pinned by sha256, so a
run never downloads anything (`HF_HUB_OFFLINE=1`).

```bash
tts --lang vi -o out.wav "Xin chào, đây là bản tin hôm nay."     # default voice "Mai Anh"
tts --lang vi --voice "Trúc Ly" -o out.wav "..."
tts --lang vi -o out.wav < script.txt                            # text from stdin
tts --lang en -o out.wav "Hello"                                 # not available yet, see below
```

| Flag | Meaning |
| --- | --- |
| `--lang vi\|en` | language of the voice — **required**, no implicit default |
| `-o`, `--out FILE` | output WAV, 24 kHz mono 16-bit PCM — **required** |
| `--voice NAME` | voice of that language's model (see the list per language below) |
| `-h`, `--help` | usage |

Text comes from the arguments, or from stdin when there are none. stdout stays
empty (engine logs and the RTF line go to stderr), so `tts` is safe to pipe and
to use in `$(...)`.

### Exit codes

| Code | Meaning |
| --- | --- |
| `0` | ok, WAV written |
| `1` | empty / whitespace-only text, or the output file cannot be written — **no output file is left behind** |
| `2` | bad arguments: missing `-o`, missing or unknown `--lang`, unknown `--voice` (the valid voices are printed) |
| `3` | the engine for that language is unavailable (missing config line, missing weights, engine crash) |

Exit `3` never falls back to the other language's engine: `vi` audio is never read
by the `en` engine or vice versa.

### Engines and voices

| Lang | Engine | Model | License | Released | Installed at |
| --- | --- | --- | --- | --- | --- |
| `vi` | [VieNeu-TTS](https://huggingface.co/pnnbao-ump/VieNeu-TTS-v3-Nano) `v3nano` (ONNX Runtime, CPU, torch-free) | VieNeu-TTS v3 Nano, 269 MB, 24 kHz | Apache-2.0 | 2026-09-04 | `/usr/local/lib/pi-runner/tts/models/vieneu-v3nano` |
| `en` | — not chosen yet — | — | — | — | — |

English has no engine in this image yet: the engine is still being selected, so
`tts --lang en` exits `3` with a clear message. The engine kind it will use is not
implemented either — see "Changing a voice or an engine" below for exactly what a
new engine costs.

Vietnamese voices (11, all from the model's own preset table —
`/usr/local/lib/pi-runner/tts/voices/vi.txt`): `Adam`, `Ái Hân`, `Mỹ Duyên`,
`Đức Trí`, `Hữu Quân`, `Xuân Tiên`, `Mai Anh` (default), `Trúc Ly`, `Anh Khôi`,
`Minh Quân`, `Mạnh Dũng`.

### Changing a voice or an engine

`/usr/local/lib/pi-runner/tts/engines.conf` is the only place a language is bound
to an engine and a model directory:

```
# lang  engine        model-dir
vi      vieneu-nano   /usr/local/lib/pi-runner/tts/models/vieneu-v3nano
```

What that column buys you, and what it does not:

- **Different model directory or voice for a language** — edit `engines.conf` (or
  point `TTS_VI_MODEL` / `TTS_EN_MODEL` at it). No change to `tts`, no change to
  the tests.
- **A different *engine kind*** (anything other than `vieneu-nano`) — the CLI
  dispatches with `case "$engine"` inside `runners/pi/tts/tts`, so a new kind means
  one new `case` branch there (plus its weights and a `engines.conf` line). The
  argument parsing, validation, exit codes, atomic write and every test stay as
  they are; the branch is small because the CLI owns none of the synthesis logic.
- **A new language** — a new `engines.conf` line, a `voices/<lang>.txt` table, and
  an engine kind that supports it.

`TTS_HOME` relocates the whole tree (engine code, models, `engines.conf`).

### Size added to the image

~269 MB of model weights plus ~265 MB of the python stack (onnxruntime dominates),
i.e. roughly **535 MB** on top of the base image — measured with `du -sh` inside the
tree the image ships, since `docker image ls` is not available on every build host.

### Limits

- Text → audio only. There is **no step that puts the audio into a video** (no
  timeline, muxing or subtitles) — that is a separate issue.
- One voice at a time, no SSML, no per-word timings, preset voices only.
- CPU only; peak RSS ~570 MB per call for `vi`, so it stays under the runner's
  memory brake.
