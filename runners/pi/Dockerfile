FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq tini \
 && rm -rf /var/lib/apt/lists/*

# node:22-bookworm-slim already ships uid/gid 1000 as user "node";
# "useradd -u 1000" fails with a duplicate-id error, so rename it instead.
RUN usermod -l agent -d /home/agent -m -s /bin/bash node \
 && groupmod -n agent node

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