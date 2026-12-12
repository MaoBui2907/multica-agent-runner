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
bash runners/pi/tests/rust_toolchain_test.sh pi-runner:local    # Rust build/test/fmt/clippy + gdb, uid 1000
docker run --rm --entrypoint sh pi-runner:local /usr/local/lib/pi-runner/tests/tts_test.sh
```

Deploying: see [`deploy/k8s/README.md`](deploy/k8s/README.md).

## Runner variants (HYP-455/456/457)

Mỗi image là **một variant** của cùng `runners/pi/Dockerfile` (`--target`). Pod chỉ
mang khối nó cần; tool của variant khác **không có** và gọi vào sẽ exit 127 kèm tên
tool + tên variant (fail-closed), không im lặng trả lời sai.

| Khối | `orchestrator` | `engineer` | `editor` |
| --- | --- | --- | --- |
| node22, git, jq, rsync, python3 (không pip), sqlite3, procps, file, openssh-client, zip/unzip, tini, pi-bolt, multica CLI | ✅ | ✅ | ✅ |
| g++, make, pkg-config (build native) | ❌ | ✅ | ❌ |
| Rust (`rustc`, `cargo`, `clippy`, `rustfmt`; **không** `rust-src`) | ❌ | ✅ | ❌ |
| Playwright **headless shell** | ❌ | ✅ | ✅ |
| Chromium **headed** (mọi variant) | ❌ | ❌ | ❌ |
| TTS (VieNeu vi + Supertonic en) | ❌ | ❌ | ✅ |
| ffmpeg | ❌ | chỉ bản rút gọn của Playwright (record video) | static build |
| gdb / `rust-gdb` | ❌ | ✅ | ❌ |
| Size unpacked / compressed | 662 / 234 MiB | 2144 / 786 MiB | 2360 / 1235 MiB |

Chọn variant theo task:

| Task cần | Variant |
| --- | --- |
| Điều phối, review, sửa file, chạy CLI | `orchestrator` |
| Build/compile native, Rust, test Playwright, debug bằng gdb | `engineer` |
| TTS, transcode/probe ffmpeg, Playwright headless | `editor` |

⚠️ Task cần **headed Chromium**, **Rust** hay **TTS** phải chạy trên đúng variant:
headed Chromium không có ở **bất kỳ** variant nào (tiết kiệm 414 MiB/lần), Rust chỉ có
ở `engineer`, TTS chỉ có ở `editor`. Task media/TTS trên `engineer` sẽ chết ngay với
`RUNNER_VARIANT=engineer ... thiếu tool bắt buộc`. Một pod = một variant; deployment
pin variant nào thì xem bảng digest trong `deploy/k8s/README.md` §5.

Tag: `<variant>`, `<variant>-sha-<12>` (release: `<variant>-vX.Y.Z`). Không có
`latest`/`main` nữa — pin theo digest khi deploy.

## Rust toolchain

`rustc`, `cargo`, `rustfmt` and `clippy` are installed for uid 1000 — build,
test, format, lint and debug from inside a task, no network at run time.

```bash
cargo new demo && cd demo
cargo build && cargo test
cargo fmt --check          # or: cargo fmt
cargo clippy -- -D warnings
RUST_BACKTRACE=1 cargo run -- …    # backtrace with src/…:line frames
gdb -batch -ex run -ex bt --args ./target/debug/demo   # frames with file:line
```

| | |
| --- | --- |
| Version | pinned `RUST_VERSION` in the Dockerfile (**1.100.1**), dist date `2026-11-27` |
| Source | official `static.rust-lang.org/dist` tarballs, **not rustup**; each tarball is sha256-verified per arch at build time |
| Layout | `/usr/local/lib/rust/{bin,lib,…}`, root-owned; agent cannot self-update the toolchain |
| Components | `rustc` (+`rustdoc`, `rust-gdb`), `rust-std`, `cargo`, `clippy`, `rustfmt`, `rust-src` (variant `engineer` **bỏ** `rust-src` để tiết kiệm 83 MiB; image monolithic cũ vẫn có) |
| Not installed | `rust-docs`, `rust-analyzer`, cross targets, `lldb`, `rr` |
| Gated | `cargo`, `rustc` — both go through `build-gate` like `npm`/`ffmpeg` |
| Not gated | `rustfmt`, `clippy-driver` (cheap, always spawned inside a cargo slot already) |
| Debugger | `gdb` from apt; `rust-gdb` is its wrapper |
| Size | ~709 MiB on disk (CI `du` = 708 MiB) — `bin` 71 MiB (cargo 36, clippy-driver 16, rustdoc 13, rustfmt 5.4), `lib` 620 MiB: `libLLVM` 199 MiB, `librustc_driver` 157 MiB, `rustlib/` 265 MiB (std rlibs 161 MiB + `rust-src` 83 MiB) |

Size is measured, not estimated: `du -sm /usr/local/lib/rust` inside the image,
which prints **MiB** (1024-based) — that is the unit of the budget below, not
decimal MB.

The budget for this toolchain was **raised to 750 MiB** (HYP-332 D7, decided
2026-12-03) after measuring: keep `rust-src`, **no strip**, ship 708–711 MiB as is.
The original 500 MiB budget's fallback — `strip --strip-debug` — was tried and
rejected with evidence (see *Changing the version* below): it corrupts
`librustc_driver` (`section .rodata can't be allocated in segment 4`) and
segfaults every tool at `--version`, for 1 MiB saved. Dropping `rust-src` would
only get to ~626 MiB and lose the std sources, which costs more than 80 MiB of disk
is worth here.

**The budget is enforced, not documented** (HYP-335). CI fails when
`du -sm /usr/local/lib/rust` exceeds it; the failure prints the measured value,
the budget, the unit and the path, plus a GitHub `::error` annotation. The single
source of the number is `env: RUST_LIBRUST_BUDGET_MB` on the `image-contract` job
in `.github/workflows/build-pi-runner.yml` — no second copy exists, and
`runners/pi/tests/rust_size_budget_test.sh` asserts this README's number equals
that env value, so the docs cannot drift away from the gate.

Scope — what the gate does **not** cover: it applies to `/usr/local/lib/rust`
only, **not to the whole image**. No budget was ever agreed for the whole image
(the total is printed in CI for tracking, currently ≈1415 MiB), and inventing one
would be false precision. The known consequence: `gdb` (+11.6 MiB, apt) lives
outside `/usr/local/lib/rust` and is therefore **not** gated. A component added
elsewhere in the image can still grow unnoticed — that is a limit of the budget,
not a bug in it.

`PATH` order is `gate-bin` → `/usr/local/lib/rust/bin` → the rest, and
`/etc/profile.d/zz-pi-runner-rust.sh` **appends** the Rust `bin` for login shells
(appendix, not prepend: `/etc/profile` overwrites `PATH` and `gate-bin` must stay
first). So `cargo`/`rustc` resolve to the gate in every shell, and a nested
`cargo`→`rustc` inherits `PI_BUILD_GATE_HELD` and passes through instead of
asking for a second slot — `PI_BUILD_SLOTS=1` is enough to run a full build.

### Cache, egress and disk

- **`CARGO_HOME` is deliberately unset** → `$HOME/.cargo` (PVC-backed), so the
  registry cache survives between runs on the same node. `target/` stays inside
  the project: two concurrent builds of the same crate would otherwise collide.
- **Egress to crates.io is required for any dependency.** There is no vendored
  registry and no mirror in the image, so `cargo build` with deps needs network;
  a dependency-free project (or one already fetched into `$HOME/.cargo`) builds
  with `CARGO_NET_OFFLINE=1`. CI proves egress with a pinned `itoa` fetch.
- **No automatic GC in v1.** Reclaim by hand: `cargo clean` (drops `target/`,
  can be GBs), `rm -rf ~/.cargo/registry/{cache,src}` (registry cache, hundreds
  of MB after a few dependency-heavy builds). The 20 Gi PVC is the only cap.

### Limits

- No rustup, no self-update: the toolchain is root-owned and pinned at build
  time; a `rust-toolchain.toml` in a task's repo cannot pull another version.
- No cross-compilation targets (amd64→arm64 or reverse), no `rust-analyzer`
  (no LSP consumer in the agent), no `rust-docs`, no `lldb`, no `rr`.
- `gdb` needs `ptrace` on its **own child**, which the pod allows, but the
  node's `yama/ptrace_scope` decides: if a cluster blocks it, debugging falls
  back to `RUST_BACKTRACE=1` / `RUST_BACKTRACE=full` in the panic output. The
  image contract asserts both paths, so a pod that loses ptrace turns the
  contract red instead of failing silently in a task.

### Changing the version

Bump `RUST_VERSION` + `RUST_DIST_DATE` and the `SHA_*` table in the same
Dockerfile block (values from
`https://static.rust-lang.org/dist/<date>/channel-rust-stable.toml`). The build
fails on a hash mismatch, on a missing `bin/` entry, and on a version or release
commit (`20ddd0171` for this release) that does not match the pin.
`bash runners/pi/tests/rust_dist_checksums.sh [amd64|arm64|both]` verifies the
whole table against the real tarballs without docker — the arm64 half is what CI
runs on every PR, since a wrong hash there otherwise only shows up in the
multi-arch publish job.

**Do not strip** `librustc_driver-*.so`: `strip --strip-debug` cannot lay the
file's segments out again ("section `.rodata' can't be allocated in segment 4")
and leaves every tool segfaulting at `--version` — measured 709 MB → 708 MB for
a broken toolchain. Stripping only `bin/*` is safe but saves ~4 MB.

Acceptance on the real image is `runners/pi/tests/rust_toolchain_test.sh`
(23 assertions, `--expect-missing` negative control) — it runs as uid 1000,
holds `PI_BUILD_SLOTS=1` while building, and requires a `src/main.rs:` frame from
both the backtrace and `gdb bt`. The size gate itself is
`runners/pi/tests/rust_size_budget.sh <measured_mib> [budget_mib]` (exit 0 under
budget, 1 over, 2 on a broken measurement — a failed `du` must never look like a
pass), with its behaviour test `rust_size_budget_test.sh` in the fast
`entrypoint-contract` job so a violation shows up before the image is built.

### Gate tests must not pipe into `grep -q`

Every contract test in this repo runs under `set -o pipefail`. `printf … | grep -q`
is a trap there: `grep -q` exits the moment it matches, `printf` gets `SIGPIPE`
(141), and **pipefail** makes the whole pipeline report failure although grep
matched. In a `has`-style assertion that is a flaky false FAIL (measured 13/120
runs with 20 processes in parallel, 6/3000 sequential on this file's 7 KB
payload). In a `lacks`-style assertion — one that asserts the pattern is *absent* —
it is worse: the banned pattern is reported as absent and **a real violation
turns the gate green** (measured 4/1000 on the HYP-319 mutant, 8/1000 by CTO).
The fix is a here-string, which has no writer process to lose: `grep -qE -- "$pat" <<<"$var"`.
`runners/pi/tests/pipefail_grep_guard.sh` (in CI) fails if the pattern returns to
any contract test. It catches that shape only — not every race, and not `SIGPIPE`
hidden inside a helper function.

## Playwright + headless browser

Playwright **and** Chromium are baked into the image (HYP-426): a clean run uses
them immediately — no `npm install`, no `playwright install`, no network.

```bash
node -e 'const {chromium}=require("playwright");(async()=>{const b=await chromium.launch({args:["--disable-dev-shm-usage","--no-sandbox"]});const p=await b.newPage();await p.setContent("<h1>ok</h1>");console.log(await p.title());await b.close();})()'
playwright --version          # CLI, /usr/local/bin/playwright (not gated)
```

| | |
| --- | --- |
| Version | pinned `PLAYWRIGHT_VERSION` in the Dockerfile (**1.65.2**); the Chromium build is the revision that Playwright pins for that version |
| Package | global npm install at `/usr/local/lib/node_modules`, root-owned (agent cannot self-update it) |
| Browsers | `PLAYWRIGHT_BROWSERS_PATH=/usr/local/lib/pi-runner/playwright-browsers` — **outside `$HOME`**, because `/home/agent/.pi` is a PVC subPath in production and would shadow anything baked there |
| `require()` | `NODE_PATH=/usr/local/lib/node_modules`, so `require("playwright")` works from **any** workspace directory. Local `node_modules` still wins — `NODE_PATH` is searched last |
| Installed | **Chromium only** (browser + system libs via `playwright install --with-deps`) |
| Not installed | Firefox, WebKit — deliberately out of scope; add them only if a real need appears |
| Not gated | `playwright` is *not* behind `build-gate`: launching a browser is agent work, not a heavy build, and queueing it behind `npm install` would just stall runs |
| Offline | everything is in the image; `playwright install` at run time is unnecessary and must not be needed |

### Launch flags you must pass

Production pods keep the default `/dev/shm` (64 MiB) and run with
`memory.oom.group=1`, so one runaway browser can take the whole runner down.
Launch with:

```js
chromium.launch({ headless: true, args: ['--disable-dev-shm-usage', '--no-sandbox'] })
```

`--disable-dev-shm-usage` moves Chromium's shared memory off `/dev/shm` (the
usual "page crashes / target closed" cause in containers); `--no-sandbox` is
Playwright's default for `chromiumSandbox: false`, spelled out here because the
pod runs `runAsNonRoot` without extra capabilities. The image contract launches
with exactly these flags, so a flag set that stops working fails CI instead of
failing in a task.

### Limits

- Chromium only; no Firefox/WebKit, no GPU, no `channel: 'chrome'` (that expects
  a system Chrome, which this image does not have).
- No browser is started for you: a script must launch and **close** it. A browser
  left open keeps memory in the cgroup until the memory brake kills it.
- Not a test framework: no `@playwright/test` runner config, no reporters, no
  fixtures — just the library plus one browser.

### Changing the version

Bump `ARG PLAYWRIGHT_VERSION` in `runners/pi/Dockerfile` and re-run the contract:
`bash runners/pi/tests/playwright_toolchain_test.sh pi-runner:local` reads the pin
**from the Dockerfile**, so the test and the image cannot drift apart. Keep
`deploy/k8s/README.md` §3f in sync (the Dockerfile comment points there).

Acceptance on the real image is `runners/pi/tests/playwright_toolchain_test.sh`
(uid 1000, `--network none`, real launch + screenshot, plus an `--expect-missing`
negative control on the bare base image), wired into the `image-contract` job.

## TTS (text → audio)

Offline text-to-speech at `/usr/local/bin/tts`. No network, no API key, no GPU:
model weights are vendored into the image at build time and pinned by sha256, so a
run never downloads anything (`HF_HUB_OFFLINE=1`).

```bash
tts --lang vi -o out.wav "Xin chào, đây là bản tin hôm nay."     # default voice "Mai Anh"
tts --lang vi --voice "Trúc Ly" -o out.wav "..."
tts --lang vi -o out.wav < script.txt                            # text from stdin
tts --lang en -o out.wav "Hello, this is the English voice."     # default voice "M1"
tts --lang en --voice F1 -o out.wav "..."
```

| Flag | Meaning |
| --- | --- |
| `--lang vi\|en` | language of the voice — **required**, no implicit default |
| `-o`, `--out FILE` | output WAV, mono 16-bit PCM (24 kHz for `vi`, 44.1 kHz for `en`) — **required** |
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
| `en` | [Supertonic 3](https://huggingface.co/Supertone/supertonic-3) `supertonic3` (ONNX Runtime, CPU, `supertonic` SDK) | Supertonic 3, 381 MB, 44.1 kHz | code MIT, weights OpenRAIL-M | 2026-05-06 | `/usr/local/lib/pi-runner/tts/models/supertonic3` |

The two engines are independent: `vi` text is never read by the English model and
vice versa, and a missing engine for one language exits `3` instead of falling
back to the other.

**`en` sample rate is 44.1 kHz** — the model's native output rate
(`ae.sample_rate` in `onnx/tts.json`), written without resampling. `tts_test.sh`
asserts `44100` for `en` and `24000` for `vi`, so a resample added later has to
change the test and this line together.

### English licence and conditions of use

Supertonic 3 ships as **code under MIT** (the `supertonic` SDK and
[supertone-inc/supertonic](https://github.com/supertone-inc/supertonic) examples)
and **weights under OpenRAIL-M** ([LICENSE](https://huggingface.co/Supertone/supertonic-3/blob/main/LICENSE),
released 2026-05-06). What that means here:

- **Allowed**: commercial use of the generated audio, including voiceover for a
  product demo video — OpenRAIL-M has no non-commercial restriction.
- **Not allowed**: impersonating a real person, cloning someone's voice without
  consent, or any deceptive / fraudulent use of the output.
- **Redistribution**: shipping the weights (e.g. in a derived image) keeps this
  licence attached; the OpenRAIL-M terms and the original licence file travel
  with the weights.

`vi` (Apache-2.0) has no such conditions beyond its own licence.

English voices (10, all from the model's own preset table —
`/usr/local/lib/pi-runner/tts/voices/en.txt`): `M1` (default), `M2`–`M5`,
`F1`–`F5`. Synthesis uses 4 flow-matching steps (`tts_en.py --steps`), enough to
land RTF ≈ 1 on a 4-vCPU runner; the model card benchmarks 2 steps.

### Fallback for `en` (not installed)

If Supertonic 3 ever blows the runner budget measured on the real image
(**warm RTF > 2 or peak RSS > 900 MB**), the documented plan B is piper
`en_US-libritts_r` — **conditional only**, never a silent swap: the numbers go to
the issue first, and a piper `en` engine would be a new `case` plus weights, not
a config edit.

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
en      supertonic3   /usr/local/lib/pi-runner/tts/models/supertonic3
```

What that column buys you, and what it does not:

- **Different model directory or voice for a language** — edit `engines.conf` (or
  point `TTS_VI_MODEL` / `TTS_EN_MODEL` at it). No change to `tts`, no change to
  the tests.
- **A different *engine kind*** (anything other than `vieneu-nano` / `supertonic3`)
  — the CLI dispatches on that column inside `runners/pi/tts/tts`, so a new kind
  means one new `case` branch mapping it to a python driver (plus its weights and
  an `engines.conf` line). The argument parsing, validation, exit codes, atomic
  write and every test stay as they are; the branch is small because the CLI owns
  none of the synthesis logic.
- **A new language** — a new `engines.conf` line, a `voices/<lang>.txt` table, and
  an engine kind that supports it.

`TTS_HOME` relocates the whole tree (engine code, models, `engines.conf`).

### Size added to the image

~650 MB of model weights (269 MB `vi` + 381 MB `en`) plus ~265 MB of the python
stack (onnxruntime dominates), i.e. roughly **915 MB** on top of the base image —
measured with `du -sh` inside the image, since `docker image ls` is not available
on every build host.

### Limits

- Text → audio only. There is **no step that puts the audio into a video** (no
  timeline, muxing or subtitles) — that is a separate issue.
- One voice at a time, no SSML, no per-word timings, preset voices only.
- CPU only; peak RSS ~570 MB per call for `vi` and ~600 MB for `en`, so both stay
  under the runner's memory brake.

## Context mode: large tool output → SQLite FTS5 (HYP-439)

`runners/pi/pi-extensions/context-mode.ts` is baked into the image and copied by
`entrypoint.sh` block `0d`, like the other two extensions. It is **ON by default**
and writes `bash`/`grep` output larger than `CONTEXT_MODE_MIN_BYTES` (default
`16384`) to a local SQLite **FTS5** store outside the workdir, returning a summary
plus a handle instead of the whole payload; `ctx_search` and `ctx_fetch` read it
back (`ctx_fetch` is byte-identical). `read` results, and output of commands
matching `CONTEXT_MODE_EXCLUDE_COMMANDS` (default `multica|git diff|git show`),
are never rewritten, and no tool call is ever blocked.

`CONTEXT_MODE_MAX_DB_MB` is a **hard cap, re-checked after every write**: oldest
entries are evicted (never the one just written) until the file is under the cap,
and an output bigger than the whole cap is not stored at all (the tool result is
returned untouched, one WARN). Only the first **20,000 non-empty lines** of an
entry are indexed for `ctx_search` (`MAX_INDEX_LINES`); `ctx_fetch` always
returns the full raw output.

**Emergency off** (pod level only — there is no per-agent switch):

```bash
# /run/secrets/env/runner.env, or the `env:` block of the manifest
CONTEXT_MODE_ENABLED=false
kubectl -n multica rollout restart statefulset/multica-agent
```

| Env | Default |
| --- | --- |
| `CONTEXT_MODE_ENABLED` | ON (off only for `false` / `0` / `off`) |
| `CONTEXT_MODE_MIN_BYTES` | `16384` |
| `CONTEXT_MODE_EXCLUDE_COMMANDS` | `multica\|git diff\|git show` |
| `CONTEXT_MODE_DATA_DIR` | `/home/agent/.context-mode` (dir `0700`, DB `0600`) |
| `CONTEXT_MODE_TTL_HOURS` / `CONTEXT_MODE_MAX_DB_MB` / `CONTEXT_MODE_MAX_FETCH_BYTES` | `24` / `256` / `1048576` |
| `CONTEXT_MODE_SELFTEST` | unset — `=1` only to prove `node:sqlite` + FTS5 in this runtime (AC8 diagnostic) |

```bash
bash runners/pi/tests/context_mode_extension_test.sh                    # offline behaviour + mutation checks
bash runners/pi/tests/context_mode_image_test.sh pi-runner:local         # node:sqlite + FTS5 inside the real image
```

Operational notes (log lines, rollback caveat, risks): §3e-1c of
[`deploy/k8s/README.md`](deploy/k8s/README.md).
