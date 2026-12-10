# syntax=docker/dockerfile:1
FROM node:22-bookworm-slim

ARG TARGETARCH
# pi-bolt release to pin. Keep in sync with deploy/k8s/README.md.
ARG PIBOLT_VERSION=bolt-v1.3.0

# ── OS deps ────────────────────────────────────────────────
# git + openssh-client : clone/push (SSH path vẫn dùng được nếu cần)
# tini                 : PID 1, forward SIGTERM để daemon shutdown sạch
# jq                   : tiện debug trong container
# openssl              : pi-bolt installer verify chữ ký Ed25519 (fail-closed)
# xz-utils             : giải nén release pi-bolt
# python3/pip, make, g++, pkg-config, unzip/zip, rsync, file, procps, sqlite3,
# git-lfs              : toolchain hệ thống cho agent builds (HYP-98). Deliberately
#                        NO docker/kubectl/cmake (out of scope). Rust KHÔNG cài qua
#                        apt: xem block "Rust toolchain" bên dưới (HYP-332).
# ffmpeg               : media probe/transcode/cắt/đóng gói (HYP-165); `ffprobe`
#                        đi kèm trong cùng package Debian. Không pin version
#                        (bản vá codec tới qua bookworm-security). Deliberately
#                        NO ffmpeg-full, no GPU encode, no imagemagick.
# gdb                  : debug binary/test Rust (HYP-332 D4); `rust-gdb` của
#                        toolchain chỉ là wrapper gọi `gdb` này. Cùng chính sách
#                        với ffmpeg: apt + không pin (bản vá đi qua
#                        bookworm-security). Deliberately NO lldb, no rr.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq tini openssl xz-utils \
      python3 python3-pip make g++ pkg-config unzip zip rsync file procps sqlite3 git-lfs \
      ffmpeg gdb \
 && rm -rf /var/lib/apt/lists/*

# ── non-root user (UID 1000 khớp fsGroup trong StatefulSet) ─
RUN usermod -l agent -d /home/agent -m -s /bin/bash node \
 && groupmod -n agent node

USER agent
ENV HOME=/home/agent
# gate-bin first: heavy build/install tools resolve to build-gate there (HYP-48).
# /usr/local/lib/rust/bin sits right after it so `cargo`/`rustc` still hit the
# gate first (HYP-332), while the cheap tools that are deliberately NOT gated
# (`rustfmt`, `clippy-driver`) are reachable by name.
ENV PATH="/usr/local/lib/pi-runner/gate-bin:/usr/local/lib/rust/bin:/home/agent/.local/bin:/home/agent/.npm-global/bin:${PATH}"
WORKDIR /home/agent

# ── multica CLI ────────────────────────────────────────────
# No --target-version: that flag does not exist (it was silently swallowed by
# `|| true`). multica is installed at whatever `latest` the installer serves.
RUN curl -fsSL https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.sh | bash \
 && multica version

# ── pi-bolt (real binary outside $HOME) ────────────────────
# Installed as root so /usr/local is writable and the binary is root-owned:
# the agent (uid 1000) can run it but cannot self-update it. This removes the
# $HOME-dependent symlink chain that caused `pi=MISSING` at runtime.
USER root
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) PIBOLT_VARIANT=x64-baseline ;; \
      arm64) PIBOLT_VARIANT=arm64 ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL https://pi-bolt.opensec.in/install.sh -o /tmp/pi-bolt-install.sh; \
    # Install with a throwaway HOME: the installer runs `pi list`, which creates
    # $HOME/.pi and $HOME/.pi/agent. If HOME pointed at /home/agent those dirs
    # would be created by root (0755) and uid 1000 could never write
    # ~/.pi/agent/sessions or ~/.pi/agent/trust.json.lock at runtime (EACCES).
    mkdir -p /tmp/pi-bolt-install; \
    env PIBOLT_VERSION="${PIBOLT_VERSION}" \
        PIBOLT_VARIANT="${PIBOLT_VARIANT}" \
        PIBOLT_CHANNEL=stable \
        PIBOLT_INSTALL=/usr/local/lib/pi-bolt \
        PIBOLT_BIN_DIR=/usr/local/bin \
        PIBOLT_EXTENSIONS=no \
        PIBOLT_NO_START=1 \
        HOME=/tmp/pi-bolt-install \
        sh /tmp/pi-bolt-install.sh </dev/null; \
    rm -rf /tmp/pi-bolt-install /tmp/pi-bolt-install.sh; \
    ln -sfn pi-bolt /usr/local/bin/pi; \
    # Build-time gate: reproduce the failing runtime condition (no usable HOME),
    # so an image without a working `pi` can never be pushed again.
    env -i HOME=/nonexistent PATH=/usr/local/bin:/usr/bin:/bin sh -c \
      'command -v pi && command -v pi-bolt && pi --version && pi-bolt --version'; \
    pi --version | grep -F "Pi-Bolt 1.3.0"; \
    # Defensive: no root-owned ~/.pi may be left behind in the agent's HOME.
    test ! -e /home/agent/.pi

# ── gh (GitHub CLI), pinned + checksum-verified ─────────────
# Installed from the official cli/cli release tarball (bookworm has no gh).
# Binary lands at /usr/local/bin/gh-real (root-owned); /usr/local/bin/gh is a
# thin wrapper that reads the token from the mounted secret at call time —
# the token never enters the daemon env, hosts.yml, or logs.
ARG GH_VERSION=2.105.0
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) GH_ARCH=amd64; GH_SHA256=79e7ab5db738c48777b696e374f8b428f0647debfb424f44d2f426370407fe2f ;; \
      arm64) GH_ARCH=arm64; GH_SHA256=b1278c75107423d818f1937fd92cafc9e5e9b606631568f68d7fb816f5885a02 ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${GH_ARCH}.tar.gz" -o /tmp/gh.tgz; \
    echo "${GH_SHA256}  /tmp/gh.tgz" | sha256sum -c -; \
    mkdir -p /tmp/gh-extract; \
    tar -xzf /tmp/gh.tgz -C /tmp/gh-extract --strip-components=1; \
    install -m 0755 /tmp/gh-extract/bin/gh /usr/local/bin/gh-real; \
    rm -rf /tmp/gh.tgz /tmp/gh-extract; \
    /usr/local/bin/gh-real --version

# ── Rust toolchain (HYP-332) ───────────────────────────────
# Official dist tarballs, NOT rustup — same precedent as pi-bolt/gh: the
# binaries are root-owned under /usr/local, so uid 1000 runs them but cannot
# self-update the toolchain. There is also no rustup shim in front of the gate
# (the gate sees the real `cargo`/`rustc`) and no `rust-toolchain.toml` can pull
# an unpinned toolchain at run time.
#
# Version + per-arch sha256 come straight from channel-rust-stable.toml (dist
# date below), so re-pinning is one ARG plus this table — never "latest".
# sha256sum -c runs on every tarball; a hash mismatch fails the build.
#
# Components: rustc (ships rustdoc, rust-gdb), rust-std, cargo, clippy,
# rustfmt, rust-src. NOT installed on purpose: rust-docs (nặng, không dùng),
# rust-analyzer (pi-bolt không có consumer LSP), cross-targets (follow-up, không
# phải v1). Debug = chạy binary/test dưới `gdb` (apt, ở trên) hoặc `rust-gdb`;
# lldb/rr/remote-debug nằm ngoài phạm vi.
ARG RUST_VERSION=1.100.1
ARG RUST_DIST_DATE=2026-11-27
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) RUST_ARCH=x86_64-unknown-linux-gnu; \
             SHA_RUSTC=e8e8f0a79da23a7526aea34f2da59e96ea8f51e4ef5e5a3831f71f41e63a495e; \
             SHA_RUST_STD=27c6ff8ce7d6a968dc98c74e0c214a92a1e7b61d7c2b027189040bc649a4bdc1; \
             SHA_CARGO=f0a81f7ea2e3238e85fadb3b9f5bc03111ed368697a04dd350567f6ed836d638; \
             SHA_CLIPPY=b52b5e99cefde12a46f861c39f335a4fc441e5c56bddf1f4884536ebf29a6fd7; \
             SHA_RUSTFMT=26c96dbf9253c9be9c340233d91ca9e385095335fd8a97a2698373e188620461 ;; \
      arm64) RUST_ARCH=aarch64-unknown-linux-gnu; \
             SHA_RUSTC=1c195c642704e29d908f784e4df6b3fd90bc792f8ac8a1b222b1dfa36c8f9e40; \
             SHA_RUST_STD=0d3133492cb063e54073458f05dc59d7ec05a944f6942f47854b6aef74b6ec26; \
             SHA_CARGO=c1996df187de68a3b637a211424ad17988c78eed483199067333081f38989ee9; \
             SHA_CLIPPY=36a39a923464d01444ec50b61704abbeefff2f226ad1b0b12e3081f6852aad9c; \
             SHA_RUSTFMT=c6a64e6b7fd254fb1aa30c64dc41df583f55a3366f42831b1a2d3103701eeea4 ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    # rust-src là component arch-independent: cùng một file cho cả 2 kiến trúc.
    SHA_RUST_SRC=7fa2b6310c255785f6567c5745b38a7c75070703f777d0c8c53a867019b31128; \
    PREFIX=/usr/local/lib/rust; \
    DIST="https://static.rust-lang.org/dist/${RUST_DIST_DATE}"; \
    mkdir -p /tmp/rust-dist "$PREFIX"; \
    for spec in \
      "rustc ${SHA_RUSTC} -${RUST_ARCH}" \
      "rust-std ${SHA_RUST_STD} -${RUST_ARCH}" \
      "cargo ${SHA_CARGO} -${RUST_ARCH}" \
      "clippy ${SHA_CLIPPY} -${RUST_ARCH}" \
      "rustfmt ${SHA_RUSTFMT} -${RUST_ARCH}" \
      "rust-src ${SHA_RUST_SRC}"; do \
      set -- $spec; \
      comp=$1; sha=$2; suffix=${3:-}; \
      file="${comp}-${RUST_VERSION}${suffix}.tar.xz"; \
      curl -fsSL -o "/tmp/rust-dist/${file}" "${DIST}/${file}"; \
      echo "${sha}  /tmp/rust-dist/${file}" | sha256sum -c -; \
      tar -xJf "/tmp/rust-dist/${file}" -C /tmp/rust-dist; \
      sh "/tmp/rust-dist/${file%.tar.xz}/install.sh" --prefix="$PREFIX" --disable-ldconfig; \
    done; \
    rm -rf /tmp/rust-dist; \
    # Build-time assertions: the pinned version is the one that runs, the bin/ set
    # promised by the issue exists, and every component comes from the same
    # release commit (rustfmt/clippy report their own version numbers, so the
    # commit id is the pin that actually covers them).
    export PATH="$PREFIX/bin:$PATH"; \
    for b in rustc rustdoc cargo rustfmt cargo-fmt cargo-clippy clippy-driver rust-gdb; do \
      test -x "$PREFIX/bin/$b"; \
    done; \
    rustc --version | grep -F "${RUST_VERSION}"; \
    rustdoc --version | grep -F "${RUST_VERSION}"; \
    cargo --version | grep -F "${RUST_VERSION}"; \
    rustfmt --version | grep -F 20ddd0171; \
    clippy-driver --version | grep -F 20ddd0171; \
    # rust-gdb chỉ là wrapper của gdb (apt, cùng image) — assert cả hai có mặt.
    rust-gdb --version | head -n 1 | grep -F "GNU gdb"; \
    # Defensive: cài bằng root nhưng không được để lại state root-owned trong
    # HOME của agent (uid 1000 sẽ không ghi được ở runtime).
    test ! -e /home/agent/.cargo; \
    du -sh "$PREFIX"; du -sh "$PREFIX/lib"; \
    # Login shells: /etc/profile overwrite PATH trong image này (xem
    # gate-profile.sh), nên gate-bin được re-prepend ở đó nhưng
    # /usr/local/lib/rust/bin sẽ rơi khỏi PATH — `cargo` khi đó vẫn resolve qua
    # gate, còn gate thì resolve tool thật từ PATH và sẽ exit 127. Append (không
    # prepend: gate-bin phải đứng đầu) thư mục Rust cho login shell.
    printf '%s\n' \
      '# /etc/profile.d/zz-pi-runner-rust.sh — giữ /usr/local/lib/rust/bin trên' \
      '# PATH của login shell (HYP-332). Append, không prepend: gate-bin phải' \
      '# đứng đầu để cargo/rustc vẫn đi qua heavy-work gate.' \
      'case ":${PATH}:" in' \
      '  *:/usr/local/lib/rust/bin:*) ;;' \
      '  *) PATH="${PATH}:/usr/local/lib/rust/bin" ;;' \
      'esac' \
      'export PATH' \
      > /etc/profile.d/zz-pi-runner-rust.sh; \
    chmod 0644 /etc/profile.d/zz-pi-runner-rust.sh; \
    bash -lc 'command -v rustfmt' | grep -qx "$PREFIX/bin/rustfmt"

# ── Playwright + Chromium headless (HYP-426) ───────────────
# Lý do tồn tại: agent phải `npm i playwright` + `playwright install` ở TỪNG run
# (HYP-360/363/369/391) — vừa tốn thời gian vừa là nguồn treo run. Browser nằm sẵn
# trong image ⇒ một run sạch dùng được ngay, không mạng.
#
# Phạm vi: CHỈ Chromium (đã chốt). Firefox/WebKit KHÔNG cài — thêm sau nếu có
# nhu cầu thật, đừng thêm "cho đủ bộ".
#
# Vì sao browser nằm NGOÀI $HOME: /home/agent/.pi là subPath của PVC trong
# production nên mọi thứ bake ở đó bị volume che mất; /home/agent/.cache cũng
# không bền. PLAYWRIGHT_BROWSERS_PATH trỏ vào /usr/local/lib/pi-runner (root-owned,
# uid 1000 chỉ đọc/chạy ⇒ agent không tự ý tải browser khác đè lên pin).
#
# NODE_PATH=/usr/local/lib/node_modules: để `require('playwright')` chạy được từ
# BẤT KỲ thư mục workspace nào mà không cần `npm install` — đó chính là toàn bộ
# điểm của issue. Nó chỉ được tra SAU node_modules cục bộ nên không che gói của
# project, và thư mục này chỉ chứa playwright + dependency của nó.
ARG PLAYWRIGHT_VERSION=1.65.2
ENV PLAYWRIGHT_BROWSERS_PATH=/usr/local/lib/pi-runner/playwright-browsers
ENV NODE_PATH=/usr/local/lib/node_modules
RUN set -eux; \
    # Gọi đường dẫn THẬT của npm: block gate-bin được tạo ở cuối file, nhưng dùng
    # đường dẫn tuyệt đối thì thứ tự layer không bao giờ làm build đi qua gate.
    # PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 để npm KHÔNG tự tải browser vào cache của
    # root; browser được tải tường minh ở lệnh dưới vào PLAYWRIGHT_BROWSERS_PATH.
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 /usr/local/bin/npm install -g \
      --no-fund --no-audit --cache /tmp/npm-cache "playwright@${PLAYWRIGHT_VERSION}"; \
    rm -rf /tmp/npm-cache /root/.npm; \
    test "$(command -v playwright)" = /usr/local/bin/playwright; \
    playwright --version | grep -F "Version ${PLAYWRIGHT_VERSION}"; \
    # --with-deps: apt cài đủ shared lib + font mà Chromium headless cần. Chạy
    # root ở đây nên hợp lệ; không dùng `install-deps` rời rạc để khỏi lệch phiên bản.
    playwright install --with-deps chromium; \
    rm -rf /var/lib/apt/lists/*; \
    test -d "$PLAYWRIGHT_BROWSERS_PATH"; \
    ls -1 "$PLAYWRIGHT_BROWSERS_PATH"; \
    # Build-time assertion bằng chính đường agent sẽ dùng (node + NODE_PATH):
    # executablePath() phải trỏ tới file CÓ THẬT và chạy được bằng uid 1000.
    node -e 'const {chromium}=require("playwright");process.stdout.write(chromium.executablePath())' > /tmp/chromium-path; \
    test -x "$(cat /tmp/chromium-path)"; \
    rm -f /tmp/chromium-path; \
    # uid 1000 phải đọc/traverse được cả browser lẫn node_modules (cài bằng root).
    chmod -R a+rX "$PLAYWRIGHT_BROWSERS_PATH" /usr/local/lib/node_modules; \
    # Không được để lại browser cache ngầm trong HOME của agent: nếu có, nghĩa là
    # PLAYWRIGHT_BROWSERS_PATH không được tôn trọng và runtime sẽ tải lại ở run đầu.
    test ! -e /home/agent/.cache/ms-playwright; \
    du -sh "$PLAYWRIGHT_BROWSERS_PATH" /usr/local/lib/node_modules

# ── TTS: python stack cho 2 engine (HYP-167 VI, HYP-187 EN) ──
# Một engine cho mỗi ngôn ngữ, không fallback; engine + model dir nằm trong
# engines.conf (xem tts/tts). VI = VieNeu-TTS v3 Nano (Apache-2.0; ONNX/CPU,
# torch-free). EN = Supertonic 3 (code MIT + weights OpenRAIL-M; ONNX/CPU).
# Model vendor lúc build + pin sha256 ⇒ runtime không tải gì.
ARG VIENEU_VERSION=3.8.5
ARG SUPERTONIC_VERSION=1.3.1
# Không bao giờ chạm Hub lúc chạy: model đã nằm trong image.
ENV HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1
COPY tts/requirements.txt /tmp/tts-requirements.txt
RUN set -eux; \
    # --no-deps cho vieneu và supertonic: metadata của chúng kéo gradio/librosa/
    # pandas (vieneu) và sounddevice/fastapi (supertonic extras), cả hai đường
    # infer đều không import gói nào trong số đó (requirements.txt ghi rõ cái
    # nào thật sự cần).
    pip3 install --no-cache-dir --break-system-packages --no-deps \
      "vieneu==${VIENEU_VERSION}" "supertonic==${SUPERTONIC_VERSION}"; \
    pip3 install --no-cache-dir --break-system-packages -r /tmp/tts-requirements.txt; \
    rm -f /tmp/tts-requirements.txt; \
    python3 -c 'import vieneu, supertonic, onnxruntime, soundfile, soxr, sea_g2p; print("tts: python deps ok")'

# ── scripts ────────────────────────────────────────────────
COPY --chmod=0755 entrypoint.sh            /usr/local/bin/entrypoint.sh
COPY --chmod=0755 git-credential-multica   /usr/local/bin/git-credential-multica
COPY --chmod=0755 gh                       /usr/local/bin/gh
COPY --chmod=0755 build-gate memory-brake  /usr/local/lib/pi-runner/
# Shared slot-record contract (durable build pointer + /proc helpers). Both
# build-gate and memory-brake source it, so a missing copy would silently
# degrade the gate to flock-only and the brake to "never kill": assert here.
COPY --chmod=0644 slot-record.sh           /usr/local/lib/pi-runner/
COPY --chmod=0755 test-build-gate.sh gate-profile.sh /usr/local/lib/pi-runner/
COPY --chmod=0755 verify-runner.sh         /usr/local/lib/pi-runner/verify-runner
# ── classifier engine (HYP-389) ────────────────────────────
# The extension is CODE, so it ships in the image (reviewed, versioned) — but it
# lands OUTSIDE $HOME: /home/agent/.pi is a subPath of the PVC in production, so
# anything the image puts there is shadowed by the volume. `entrypoint.sh` (block
# 0d) copies these files into $HOME/.pi/agent/extensions/ as uid 1000, which is
# the location Pi auto-discovers. The config (classifiers.json) is NOT here: it is
# a ConfigMap key, so adding or repricing a model needs no image rebuild.
COPY --chmod=0755 pi-extensions/           /usr/local/lib/pi-runner/pi-extensions/
# `--chmod` applies to EVERY entry a COPY produces, directories included. Copying
# the folder with 0644 therefore creates the directory itself as `drw-r--r--`:
# the `r` bit survives, so `*`/`*.ts` still expands, but the missing `x` (search)
# bit makes every `stat` on a child fail — `[ -f "$f" ]` is false for the real
# file, the entrypoint counts `0 file(s)` and the extension is never installed.
# Root bypasses that check (CAP_DAC_OVERRIDE), which is why a build-time
# `test -r` running as root stayed green while CI's uid-1000 test failed.
# Measured on this class of bug: dir 644 ⇒ `listdir` ok but `stat` on the child
# = EACCES; dir 755 ⇒ stat ok. Keep the directory traversable, files read-only.
RUN set -eux; \
    find /usr/local/lib/pi-runner/pi-extensions -type f -name '*.ts' -exec chmod 0644 {} +
# /etc/profile overwrites PATH in this image, which would drop the gate for
# login shells (`bash -lc`). Re-prepend it there too.
COPY --chmod=0644 gate-profile.sh          /etc/profile.d/zz-pi-runner-gate.sh
# TTS CLI + self-check (engine của từng ngôn ngữ: xem engines.conf).
COPY --chmod=0755 tts/tts                  /usr/local/bin/tts
COPY --chmod=0755 tts/tts_vi.py            /usr/local/lib/pi-runner/tts/tts_vi.py
COPY --chmod=0755 tts/tts_en.py            /usr/local/lib/pi-runner/tts/tts_en.py
COPY --chmod=0755 tests/tts_test.sh        /usr/local/lib/pi-runner/tests/tts_test.sh
COPY --chmod=0755 tests/tts_image_evidence.sh /usr/local/lib/pi-runner/tests/tts_image_evidence.sh
# Câu mẫu 20-30s của bằng chứng CI (cùng một nội dung voiceover demo, VI + EN).
COPY tests/tts_samples/ /usr/local/lib/pi-runner/tests/tts_samples/
# ── TTS: model weights vendor + pin sha256 + config ───────
ARG VIENEU_REPO=pnnbao-ump/VieNeu-TTS-v3-Nano
ARG SUPERTONIC_REPO=Supertone/supertonic-3
RUN set -eux; \
    TTS_DIR=/usr/local/lib/pi-runner/tts; \
    MODEL_DIR="$TTS_DIR/models/vieneu-v3nano"; \
    mkdir -p "$MODEL_DIR" "$TTS_DIR/voices"; \
    # Chỉ 6 file của đường infer (preset voice). Các graph cloning
    # (speaker/codec/reference encoder + denoiser) không dùng ⇒ không vendor.
    for spec in \
      "text_encoder.onnx 204f02cccae1f16ccb2d3840f05721a37fe250b82cbd456337a0ccb49615e4bf" \
      "duration_predictor.onnx 20fd7fa60006d0a48ee82e0451b3f920d2052588c083c756cce669f3947c0a68" \
      "vector_estimator.onnx c6c1d4398ca35d3ad1bd3f0459413d1b975d09e7f2f3a2b4493a7b92bbf6ce93" \
      "codec_decoder.onnx b0ab15e7828a39d53679e25b1ba4ba415a61311307202a6323130b9e1cc3029d" \
      "config.json 3762f1716fd8d7a1451ddf2e051c03b0a341e8adda4f1dbd0db0ae9777514e56" \
      "constants.npz 7c011938effe41687a9af85107a31a040dfcf0fb3d0f048ec10f4fb65c1a8829"; do \
      set -- $spec; \
      curl -fsSL -o "$MODEL_DIR/$1" "https://huggingface.co/${VIENEU_REPO}/resolve/main/$1"; \
      echo "$2  $MODEL_DIR/$1" | sha256sum -c -; \
    done; \
    # Voice table lấy từ chính wheel vieneu (nguồn duy nhất) để CLI validate
    # --voice bằng sh, không phải import engine.
    python3 -c "import json,pathlib,vieneu; a=pathlib.Path(vieneu.__file__).parent/'assets'/'voices_v3_nano.json'; d=json.loads(a.read_text(encoding='utf-8')); pathlib.Path('$TTS_DIR/voices/vi.txt').write_text('\\n'.join(d['presets'])+'\\n', encoding='utf-8'); print('tts: vi voices', len(d['presets']))"; \
    # EN = Supertonic 3 (HYP-187): 4 graph ONNX + config + preset voices, ~381MB.
    # Output 44.1kHz NATIVE của model (ae.sample_rate trong onnx/tts.json), không
    # resample — README và tts_test.sh assert đúng 44100.
    EN_MODEL_DIR="$TTS_DIR/models/supertonic3"; \
    mkdir -p "$EN_MODEL_DIR/onnx" "$EN_MODEL_DIR/voice_styles"; \
    for spec in \
      "onnx/duration_predictor.onnx c3eb91414d5ff8a7a239b7fe9e34e7e2bf8a8140d8375ffb14718b1c639325db" \
      "onnx/text_encoder.onnx c7befd5ea8c3119769e8a6c1486c4edc6a3bc8365c67621c881bbb774b9902ff" \
      "onnx/vector_estimator.onnx 883ac868ea0275ef0e991524dc64f16b3c0376efd7c320af6b53f5b780d7c61c" \
      "onnx/vocoder.onnx 085de76dd8e8d5836d6ca66826601f615939218f90e519f70ee8a36ed2a4c4ba" \
      "onnx/tts.json 42078d3aef1cd43ab43021f3c54f47d2d75ceb4e75f627f118890128b06a0d09" \
      "onnx/unicode_indexer.json 9bf7346e43883a81f8645c81224f786d43c5b57f3641f6e7671a7d6c493cb24f"; do \
      set -- $spec; \
      curl -fsSL -o "$EN_MODEL_DIR/$1" "https://huggingface.co/${SUPERTONIC_REPO}/resolve/main/$1"; \
      echo "$2  $EN_MODEL_DIR/$1" | sha256sum -c -; \
    done; \
    # 10 preset voice (M1-M5, F1-F5): voice embedding cũng là weights ⇒ pin sha256.
    for spec in \
      "M1 e35604687f5d23694b8e91593a93eec0e4eca6c0b02bb8ed69139ab2ea6b0a5b" \
      "M2 b76cbf62bac707c710cf0ae5aba5e31eea1a6339a9734bfae33ab98499534a50" \
      "M3 ea1ac35ccb91b0d7ecad533a2fbd0eec10c91513d8951e3b25fbba99954e159b" \
      "M4 ca8eefad4fcd989c9379032ff3e50738adc547eeb5e221b82593a6d7b3bac303" \
      "M5 dd22b92740314321f8ae11c5e87f8dd60d060f15dd3a632b5adf77f471f77af2" \
      "F1 bbdec6ee00231c2c742ad05483df5334cab3b52fda3ba38e6a07059c4563dbc2" \
      "F2 7c722c6a72707b1a77f035d67f0d1351ba187738e06f7683e8c72b1df3477fc6" \
      "F3 12f6ef2573baa2defa1128069cb59f203e3ab67c92af77b42df8a0e3a2f7c6ab" \
      "F4 c2fa764c1225a76dfc3e2c73e8aa4f70d9ee48793860eb34c295fff01c2e032b" \
      "F5 45966e73316415626cf41a7d1c6f3b4c70dbc1ba2bee5c1978ef0ce33244fc8d"; do \
      set -- $spec; \
      curl -fsSL -o "$EN_MODEL_DIR/voice_styles/$1.json" "https://huggingface.co/${SUPERTONIC_REPO}/resolve/main/voice_styles/$1.json"; \
      echo "$2  $EN_MODEL_DIR/voice_styles/$1.json" | sha256sum -c -; \
    done; \
    ls "$EN_MODEL_DIR/voice_styles" | sed 's/\.json$//' > "$TTS_DIR/voices/en.txt"; \
    # Config là chỗ duy nhất khai báo engine/model của từng ngôn ngữ.
    { \
      echo '# lang  engine        model-dir'; \
      echo "vi      vieneu-nano   $MODEL_DIR"; \
      echo "en      supertonic3   $EN_MODEL_DIR"; \
    } > "$TTS_DIR/engines.conf"; \
    # Smoke build-time: import + tổng hợp thật, offline, trong chính image.
    printf 'Xin chào.\n' | python3 "$TTS_DIR/tts_vi.py" --model-dir "$MODEL_DIR" --out /tmp/tts-smoke.wav; \
    head -c 4 /tmp/tts-smoke.wav | grep -q RIFF; \
    printf 'Smoke test.\n' | python3 "$TTS_DIR/tts_en.py" --model-dir "$EN_MODEL_DIR" --out /tmp/tts-smoke-en.wav; \
    head -c 4 /tmp/tts-smoke-en.wav | grep -q RIFF; \
    rm -f /tmp/tts-smoke.wav /tmp/tts-smoke-en.wav; \
    du -sh "$MODEL_DIR" "$EN_MODEL_DIR"



# ── heavy-work gate (HYP-48) ───────────────────────────────
# Symlink only tools that actually exist in this image, so adding a toolchain
# later does not silently ship a gate that points at nothing: the list is the
# whole contract, and `build-gate` is not linked (it stays reachable by name).
RUN set -eux; \
    mkdir -p /usr/local/lib/pi-runner/gate-bin; \
    # Resolve each candidate with gate-bin removed from PATH: once the first
    # symlink exists, `command -v` would otherwise find the gate again and
    # "discover" tools that are not really installed.
    # The list is a superset on purpose: npm/npx/yarn/corepack ship with the
    # base image; make/gcc/g++/cc are apt-installed above (HYP-98) and get gated
    # automatically (cargo/rustc come from the Rust block above, HYP-332).
    # go/cmake/pnpm/node-gyp stay uninstalled and are skipped by the loop.
    # ffmpeg is gated on purpose (HYP-165): the pod runs memory.oom.group=1 with
    # swap.max=0, so one runaway encode kills every task on the pod; the gate
    # caps it at PI_BUILD_SLOTS concurrent encodes and hands its process group
    # to memory-brake. `ffprobe` stays UNGATED (cheap, called per probe).
    test -r /usr/local/lib/pi-runner/slot-record.sh; \
    clean_path=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v 'pi-runner/gate-bin' | paste -sd:); \
    for t in npm npx yarn corepack pnpm node-gyp make gcc g++ cc go cargo rustc cmake ffmpeg; do \
      PATH=$clean_path command -v "$t" >/dev/null 2>&1 || continue; \
      ln -sfn /usr/local/lib/pi-runner/build-gate "/usr/local/lib/pi-runner/gate-bin/$t"; \
    done; \
    ls -l /usr/local/lib/pi-runner/gate-bin; \
    # Build-time assertions: a gated tool must resolve through the gate in a
    # non-login shell AND in a login shell (which is where /etc/profile wipes
    # PATH — the reason gate-profile.sh exists). An image where either path
    # escapes the gate is not shippable.
    for t in npm ffmpeg cargo rustc; do \
      command -v "$t" | grep -qx "/usr/local/lib/pi-runner/gate-bin/$t"; \
      bash -lc "command -v $t" | grep -qx "/usr/local/lib/pi-runner/gate-bin/$t"; \
      sh -lc "command -v $t" | grep -qx "/usr/local/lib/pi-runner/gate-bin/$t"; \
    done; \
    # ffprobe must NOT be gated (HYP-165): it still resolves to the real binary.
    test "$(command -v ffprobe)" = /usr/bin/ffprobe; \
    # rustfmt/clippy-driver must NOT be gated (HYP-332 D5): they are cheap and
    # are spawned by `cargo fmt`/`cargo clippy` inside the cargo slot already.
    # Gating them would only queue formatting behind builds.
    for t in rustfmt clippy-driver; do \
      test ! -e "/usr/local/lib/pi-runner/gate-bin/$t"; \
      test "$(command -v "$t")" = "/usr/local/lib/rust/bin/$t"; \
      test "$(bash -lc "command -v $t")" = "/usr/local/lib/rust/bin/$t"; \
    done; \
    # A login shell must still be able to *run* a gated tool: the gate resolves
    # the real binary from PATH, which only works because zz-pi-runner-rust.sh
    # put /usr/local/lib/rust/bin back after /etc/profile reset PATH.
    # The gate keeps its slot state under $HOME/.pi-runner, and this RUN is root
    # with HOME=/home/agent — so redirect it, or these two lines create a
    # root-owned /home/agent/.pi-runner and the guard at the end of this block
    # (correctly) fails the build. Redirect the gate's own state, not HOME: it is
    # the tool that writes state, and HOME must stay the agent's real login HOME
    # for the assertion to mean anything.
    GATE_STATE=/tmp/login-shell-gate; \
    PI_BUILD_SLOT_DIR="$GATE_STATE/slots" PI_BUILD_GATE_LOG="$GATE_STATE/log" \
      bash -lc 'rustc --version' | grep -F 1.100.1; \
    PI_BUILD_SLOT_DIR="$GATE_STATE/slots" PI_BUILD_GATE_LOG="$GATE_STATE/log" \
      sh -lc 'cargo --version' | grep -F 1.100.1; \
    rm -rf "$GATE_STATE"; \
    du -sh /usr/local/lib/rust; \
    # Build-time gate self-check: the test suite must pass in the image, not
    # only on a laptop (it is the only proof the semaphore really caps). HOME is
    # redirected so the root-run tests cannot leave root-owned state under
    # /home/agent, which uid 1000 could then not write at runtime.
    env HOME=/tmp/gate-build-test /usr/local/lib/pi-runner/test-build-gate.sh; \
    rm -rf /tmp/gate-build-test; \
    test ! -e /home/agent/.pi-runner; \
    # ── pi extensions: classifier engine + bash timeout guard + context-mode (HYP-389, HYP-392, HYP-439) ──
    # The tests above do not need the extensions to load; these assertions do: each
    # extension must exist outside $HOME (readable by uid 1000 at runtime), and
    # nothing may be baked into $HOME/.pi — that path is a subPath of the PVC in
    # production, so files there are shadowed by the volume and only mislead.
    # `test -r` is NOT a usable assertion here: this RUN is root, and root
    # bypasses the permission check (CAP_DAC_OVERRIDE). The runtime runs as uid
    # 1000, so the property that decides whether the extension can be installed
    # is the mode of the directory (search bit ⇒ stat/traversal of children)
    # plus the mode of the file. Assert those numbers, which is exactly what
    # broke: a 0644 *directory* was unreadable for uid 1000 while every root-run
    # check passed.
    # Every extension is asserted one by one, not just "some .ts file exists":
    # a missing bash-timeout-guard.ts is a silent regression to hung runs (HYP-390),
    # and it must break the build, not the cluster.
    ENGINE_DIR=/usr/local/lib/pi-runner/pi-extensions; \
    test "$(stat -c '%a' "$ENGINE_DIR")" = 755; \
    test "$(stat -c '%U:%G' "$ENGINE_DIR")" = root:root; \
    test -f "$ENGINE_DIR/router-classifier.ts"; \
    test "$(stat -c '%a' "$ENGINE_DIR/router-classifier.ts")" = 644; \
    test -f "$ENGINE_DIR/bash-timeout-guard.ts"; \
    test "$(stat -c '%a' "$ENGINE_DIR/bash-timeout-guard.ts")" = 644; \
    test -f "$ENGINE_DIR/context-mode.ts"; \
    test "$(stat -c '%a' "$ENGINE_DIR/context-mode.ts")" = 644; \
    # HYP-439 AC8: context-mode chạy in-process trên `node:sqlite` + FTS5. Đây là
    # primitive duy nhất có thể hỏng theo phiên bản node của base image (tag
    # `node:22-bookworm-slim` là tag động), nên assert ngay lúc build: image không
    # có FTS5 thì đỏ ở CI chứ không đỏ giữa một run của agent.
    node -e 'const {DatabaseSync}=require("node:sqlite");const db=new DatabaseSync(":memory:");db.exec("CREATE VIRTUAL TABLE t USING fts5(body)");db.prepare("INSERT INTO t(body) VALUES (?)").run("hello world");const r=db.prepare("SELECT count(*) c FROM t WHERE t MATCH ?").get("hello");if(Number(r.c)!==1){console.error("fts5 rows="+r.c);process.exit(1)}console.log("node:sqlite + fts5 OK")'; \
    # Belt and braces: the same lookup the entrypoint does, executed as uid 1000
    # (the real runtime identity). `setpriv` ships in util-linux; if a future base
    # image drops it the mode assertions above still stand, so say so instead of
    # failing the build for a missing helper.
    if command -v setpriv >/dev/null 2>&1; then \
      setpriv --reuid=1000 --regid=1000 --clear-groups \
        sh -c "test -n \"\$(find '$ENGINE_DIR' -maxdepth 1 -name '*.ts' -print -quit)\" && test -r '$ENGINE_DIR/router-classifier.ts' && test -r '$ENGINE_DIR/bash-timeout-guard.ts' && test -r '$ENGINE_DIR/context-mode.ts'"; \
    else \
      echo 'note: setpriv không có — chỉ kiểm mode bit cho đường dẫn engine'; \
    fi; \
    test ! -e /home/agent/.pi/extensions; \
    test ! -e /home/agent/.pi

USER agent

WORKDIR /home/agent

ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/entrypoint.sh"]
