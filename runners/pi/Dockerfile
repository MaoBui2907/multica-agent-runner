# syntax=docker/dockerfile:1
FROM node:22-bookworm-slim

ARG MULTICA_VERSION=v0.11.1
ARG TARGETARCH

# ── OS deps ────────────────────────────────────────────────
# git + openssh-client : clone/push (SSH path vẫn dùng được nếu cần)
# tini                 : PID 1, forward SIGTERM để daemon shutdown sạch
# jq                   : tiện debug trong container
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq tini \
 && rm -rf /var/lib/apt/lists/*

# ── non-root user (UID 1000 khớp fsGroup trong StatefulSet) ─
RUN usermod -l agent -d /home/agent -m -s /bin/bash node \
 && groupmod -n agent node

USER agent
ENV HOME=/home/agent
ENV PATH="/home/agent/.local/bin:/home/agent/.npm-global/bin:${PATH}"
WORKDIR /home/agent

# ── multica CLI ────────────────────────────────────────────
RUN curl -fsSL https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.sh | bash \
 && multica version \
 && { multica update --target-version "${MULTICA_VERSION}" || true; }

# ── pi coding agent ────────────────────────────────────────
# node:22 thoả yêu cầu pi (>=22.19) nên installer dùng node hệ thống
RUN curl -fsSL https://pi.dev/install.sh | sh \
 && pi --version

# ── scripts ────────────────────────────────────────────────
USER root
COPY --chmod=0755 entrypoint.sh            /usr/local/bin/entrypoint.sh
COPY --chmod=0755 git-credential-multica   /usr/local/bin/git-credential-multica
USER agent

WORKDIR /home/agent

ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/entrypoint.sh"]