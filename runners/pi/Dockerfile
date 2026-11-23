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
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq tini openssl xz-utils \
 && rm -rf /var/lib/apt/lists/*

# ── non-root user (UID 1000 khớp fsGroup trong StatefulSet) ─
RUN usermod -l agent -d /home/agent -m -s /bin/bash node \
 && groupmod -n agent node

USER agent
ENV HOME=/home/agent
ENV PATH="/home/agent/.local/bin:/home/agent/.npm-global/bin:${PATH}"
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

# ── scripts ────────────────────────────────────────────────
COPY --chmod=0755 entrypoint.sh            /usr/local/bin/entrypoint.sh
COPY --chmod=0755 git-credential-multica   /usr/local/bin/git-credential-multica
USER agent

WORKDIR /home/agent

ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/entrypoint.sh"]
