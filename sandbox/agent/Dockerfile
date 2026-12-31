# A box an agent's CLI runs in: the tools a session needs and Claude Code, as an unprivileged user. No credential.
FROM ubuntu:24.04@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 TZ=Etc/UTC
RUN apt-get update && apt-get install -y --no-install-recommends ruby git curl ca-certificates tzdata tar xz-utils less procps \
    && rm -rf /var/lib/apt/lists/*
RUN userdel -r ubuntu 2>/dev/null || true; useradd -m -u 1000 -s /bin/bash gembani
USER gembani
WORKDIR /home/gembani
ARG CLAUDE_VERSION=2.1.348
RUN curl -fsSL https://claude.ai/install.sh | bash -s "$CLAUDE_VERSION"
ENV PATH=/home/gembani/.local/bin:$PATH CLAUDE_CONFIG_DIR=/home/gembani/.claude
RUN mkdir -p ~/.claude
