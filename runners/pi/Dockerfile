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
#                        NO docker/kubectl/cmake (out of scope).
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq tini openssl xz-utils \
      python3 python3-pip make g++ pkg-config unzip zip rsync file procps sqlite3 git-lfs \
 && rm -rf /var/lib/apt/lists/*

# ── non-root user (UID 1000 khớp fsGroup trong StatefulSet) ─
RUN usermod -l agent -d /home/agent -m -s /bin/bash node \
 && groupmod -n agent node

USER agent
ENV HOME=/home/agent
# gate-bin first: heavy build/install tools resolve to build-gate there (HYP-48).
ENV PATH="/usr/local/lib/pi-runner/gate-bin:/home/agent/.local/bin:/home/agent/.npm-global/bin:${PATH}"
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

# ── TTS: piper + giọng tiếng Việt (HYP-167) ─────────────────
# Prebuilt release tarball ⇒ không pip, không python runtime mới. Root-owned
# ngoài $HOME như pi-bolt: uid 1000 chạy được nhưng không tự sửa được binary
# hay model. Không tải gì lúc runtime — mọi thứ pin sha256 ở đây.
ARG PIPER_VERSION=2023.11.14-2
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) PIPER_ARCH=x86_64;  PIPER_SHA256=a50cb45f355b7af1f6d758c1b360717877ba0a398cc8cbe6d2a7a3a26e225992 ;; \
      arm64) PIPER_ARCH=aarch64; PIPER_SHA256=fea0fd2d87c54dbc7078d0f878289f404bd4d6eea6e7444a77835d1537ab88eb ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    TTS_DIR=/usr/local/lib/pi-runner/tts; \
    mkdir -p "$TTS_DIR"; \
    curl -fsSL "https://github.com/rhasspy/piper/releases/download/${PIPER_VERSION}/piper_linux_${PIPER_ARCH}.tar.gz" -o /tmp/piper.tgz; \
    echo "${PIPER_SHA256}  /tmp/piper.tgz" | sha256sum -c -; \
    tar -xzf /tmp/piper.tgz -C "$TTS_DIR"; \
    rm -f /tmp/piper.tgz; \
    # espeak-ng đi kèm ở mode 0644: thiếu +x thì chỉ hỏng LÚC CHẠY (`--lang en`
    # → Permission denied), build vẫn xanh nếu không sửa ở đây.
    chmod 0755 "$TTS_DIR/piper/espeak-ng"; \
    # Giọng mặc định: vi_VN-vivos-x_low (x_low = bản vi nhỏ nhất, 65 speaker).
    VOICES=https://huggingface.co/rhasspy/piper-voices/resolve/main/vi/vi_VN/vivos/x_low; \
    curl -fsSL -o "$TTS_DIR/vi_VN-vivos-x_low.onnx"      "${VOICES}/vi_VN-vivos-x_low.onnx"; \
    curl -fsSL -o "$TTS_DIR/vi_VN-vivos-x_low.onnx.json" "${VOICES}/vi_VN-vivos-x_low.onnx.json"; \
    echo "6ab13374eb0862021a545befe7727aef59e16117f1c075aa9e0362237ecc98ae  $TTS_DIR/vi_VN-vivos-x_low.onnx"      | sha256sum -c -; \
    echo "9dc373d69b0e4f39d864cb8ac9fe42cee49817a0f02d831e57a9ce6e944e234a  $TTS_DIR/vi_VN-vivos-x_low.onnx.json" | sha256sum -c -; \
    # Trần dung lượng model mặc định (ràng buộc của task HYP-167).
    test "$(stat -c%s "$TTS_DIR/vi_VN-vivos-x_low.onnx")" -le 67108864; \
    # Smoke build-time: image mà piper không load nổi model thì không được ship.
    printf 'Xin chào\n' | "$TTS_DIR/piper/piper" \
      --model "$TTS_DIR/vi_VN-vivos-x_low.onnx" \
      --output_file /tmp/tts-smoke.wav \
      --espeak_data "$TTS_DIR/piper/espeak-ng-data" >/dev/null 2>&1; \
    head -c 4 /tmp/tts-smoke.wav | grep -q RIFF; \
    rm -f /tmp/tts-smoke.wav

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
COPY --chmod=0755 tts                      /usr/local/bin/tts
COPY --chmod=0755 tests/tts_test.sh        /usr/local/lib/pi-runner/tests/tts_test.sh
# /etc/profile overwrites PATH in this image, which would drop the gate for
# login shells (`bash -lc`). Re-prepend it there too.
COPY --chmod=0644 gate-profile.sh          /etc/profile.d/zz-pi-runner-gate.sh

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
    # automatically. cargo/go/cmake/pnpm/node-gyp stay uninstalled and are
    # skipped by the loop.
    test -r /usr/local/lib/pi-runner/slot-record.sh; \
    clean_path=$(printf '%s' "$PATH" | tr ':' '\n' | grep -v 'pi-runner/gate-bin' | paste -sd:); \
    for t in npm npx yarn corepack pnpm node-gyp make gcc g++ cc go cargo rustc cmake; do \
      PATH=$clean_path command -v "$t" >/dev/null 2>&1 || continue; \
      ln -sfn /usr/local/lib/pi-runner/build-gate "/usr/local/lib/pi-runner/gate-bin/$t"; \
    done; \
    ls -l /usr/local/lib/pi-runner/gate-bin; \
    # Build-time assertions: a heavy tool must resolve through the gate in a
    # non-login shell AND in a login shell (which is where /etc/profile wipes
    # PATH — the reason gate-profile.sh exists). An image where either path
    # escapes the gate is not shippable.
    command -v npm | grep -qx /usr/local/lib/pi-runner/gate-bin/npm; \
    bash -lc 'command -v npm' | grep -qx /usr/local/lib/pi-runner/gate-bin/npm; \
    sh -lc 'command -v npm' | grep -qx /usr/local/lib/pi-runner/gate-bin/npm; \
    # Build-time gate self-check: the test suite must pass in the image, not
    # only on a laptop (it is the only proof the semaphore really caps). HOME is
    # redirected so the root-run tests cannot leave root-owned state under
    # /home/agent, which uid 1000 could then not write at runtime.
    env HOME=/tmp/gate-build-test /usr/local/lib/pi-runner/test-build-gate.sh; \
    rm -rf /tmp/gate-build-test; \
    test ! -e /home/agent/.pi-runner

# ── TTS self-check inside the image ────────────────────────
# Cùng kiểu với test-build-gate.sh: hợp đồng text → audio phải PASS ngay trong
# image build ra, không chỉ trên máy dev. CI chạy lại script này trên image
# như uid 1000 (job image-contract).
RUN /usr/local/lib/pi-runner/tests/tts_test.sh

USER agent

WORKDIR /home/agent

ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/entrypoint.sh"]
