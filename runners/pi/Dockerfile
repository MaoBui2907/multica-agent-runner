FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq tini \
 && rm -rf /var/lib/apt/lists/*

RUN useradd -m -u 1000 -s /bin/bash agent

USER agent
ENV HOME=/home/agent
ENV PATH="/home/agent/.local/bin:/home/agent/.npm-global/bin:${PATH}"
WORKDIR /home/agent

# multica CLI
RUN curl -fsSL https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.sh | bash \
 && multica version

# pi coding agent
RUN curl -fsSL https://pi.dev/install.sh | sh \
 && pi --version

USER root
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

USER agent
ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/entrypoint.sh"]