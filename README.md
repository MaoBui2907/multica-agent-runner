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

Offline text-to-speech CLI, installed in the image at `/usr/local/bin/tts` — no
network, no API key, no GPU at runtime. Intended for voiceover on short video
demos.

```bash
tts -o out.wav --lang vi "Xin chào, đây là bản tin hôm nay."
tts -o out.wav --lang en "Hello, this is an English voice."
tts -o out.wav --lang vi --voice 3 "Giọng khác."
tts -o out.wav --lang vi < script.txt          # text from stdin
```

| Flag | Meaning |
| --- | --- |
| `-o`, `--out FILE` | output WAV — **required** |
| `--lang vi\|en` | language of the voice — **required**, `vi` or `en` |
| `--voice N` | speaker id of that language's model (default `0`) |
| `-h`, `--help` | usage |

There is no implicit default language and no fallback: `--lang` must be given,
and a language whose engine is missing fails instead of being read by the other
language's voice.

Text comes from the remaining arguments, or from stdin when there are none.
stdout stays empty (engine logs go to stderr), so `tts` is pipe- and
`$(...)`-safe.

Exit codes: `0` ok · `1` empty text, no engine for that language, missing model,
or write failure (no output file is left behind — a failed run never leaves a
truncated WAV) · `2` bad usage (missing `-o`, missing/unknown `--lang`).

### Which engine and voice each language uses

Both are data, not code, in `/usr/local/lib/pi-runner/tts/engines.conf`:

```
# lang  engine  model                                   extra args
vi      piper   /usr/local/lib/pi-runner/tts/vi.onnx
en      piper   /usr/local/lib/pi-runner/tts/en.onnx
```

One line per language: language, engine, model path, then optional extra flags.
Each language gets its own language-specific voice model — a multilingual model
or a second language's voice is not used as a stand-in. Adding a voice or
swapping a model is an edit to this file plus the model file; the CLI and the
tests do not change.

`TTS_HOME` relocates the whole install (engine binaries, models, `engines.conf`);
it is what the test suite uses to point at a stub config.

Spec status: the engine + models for `vi` and `en` are being finalised, so an
image built from this commit has the CLI and the contract but no voice yet —
`tts` exits `1` with `no engine configured for --lang …` until they land.

### Limits

- Text → audio only. There is **no video pipeline** here: no timeline, no
  subtitles, no muxing. Build the video elsewhere and use these WAVs as audio
  tracks.
- One voice at a time, no SSML, no per-word timings.
- CPU only.
