# A gembani machine that is a container: `gembani work` and its bundled Paneyard, as an unprivileged user, so the
# jobs it runs cannot see or touch the host's processes. Pinned like ../Dockerfile: the base by digest, every apt
# package from one day of Ubuntu's archive. Built from the repository root (see compose.yaml).
FROM ubuntu:24.04@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18
ARG SNAPSHOT=20261215T000000Z
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 TZ=Etc/UTC
RUN sed -i -E "s#http://[a-z.]+/(ubuntu|ubuntu-ports)/?\$#https://snapshot.ubuntu.com/ubuntu/$SNAPSHOT/#" /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get -o Acquire::https::Verify-Peer=false update \
    && apt-get -o Acquire::https::Verify-Peer=false install -y --no-install-recommends \
      ruby=1:3.2~ubuntu1 git=1:2.43.0-1ubuntu7.5 curl=8.5.0-2ubuntu10.16 gh=2.45.0-1ubuntu0.3 \
      ca-certificates=20261130ubuntu0.24.04.1 tzdata=2026f-0ubuntu0.24.04.1 \
      tar xz-utils less vim-tiny procps postgresql-client \
    && rm -rf /var/lib/apt/lists/*

# Your project's tools (README: "Extending the image"). EXTRA_PACKAGES: apt packages, by name, from the same snapshot.
# extra/root.sh then extra/user.sh, if present, run as root and as the machine's user. Nothing here is gembani's to know.
ARG EXTRA_PACKAGES=""
# EXTRA_ENV: space-separated NAME=value pairs the two scripts see (e.g. RUBY_VERSION=3.3.6).
ARG EXTRA_ENV=""
COPY sandbox/worker/extra/ /tmp/extra/
RUN if [ -n "$EXTRA_PACKAGES" ]; then apt-get -o Acquire::https::Verify-Peer=false update \
      && apt-get -o Acquire::https::Verify-Peer=false install -y --no-install-recommends $EXTRA_PACKAGES \
      && rm -rf /var/lib/apt/lists/*; fi \
    && if [ -f /tmp/extra/root.sh ]; then apt-get -o Acquire::https::Verify-Peer=false update && env $EXTRA_ENV sh /tmp/extra/root.sh && rm -rf /var/lib/apt/lists/*; fi

RUN userdel -r ubuntu 2>/dev/null || true; useradd -m -u 1000 -s /bin/bash gembani
COPY --chmod=755 sandbox/claude-login /usr/local/bin/claude-login
COPY --chmod=755 sandbox/worker/entrypoint /usr/local/bin/gembani-worker
# The copy `gembani update` replaces lives in the volume; this one only seeds it.
COPY --chmod=755 bin/gembani /opt/gembani/gembani
USER gembani
WORKDIR /home/gembani
ARG WITH_CLAUDE=1
ARG CLAUDE_VERSION=2.1.348
RUN if [ "$WITH_CLAUDE" = 1 ]; then curl -fsSL https://claude.ai/install.sh | bash -s "$CLAUDE_VERSION"; fi
# Codex is optional: WITH_CODEX=1 CODEX_VERSION=<x.y.z> (needs nodejs and npm: add them to EXTRA_PACKAGES).
ARG WITH_CODEX=0
ARG CODEX_VERSION=
RUN if [ "$WITH_CODEX" = 1 ]; then test -n "$CODEX_VERSION" && npm install -g --prefix ~/.local "@openai/codex@$CODEX_VERSION"; fi
RUN if [ -f /tmp/extra/user.sh ]; then env $EXTRA_ENV sh /tmp/extra/user.sh; fi
ENV PATH=/home/gembani/.local/share/gembani/bin:/home/gembani/.local/bin:$PATH \
    CLAUDE_CONFIG_DIR=/home/gembani/.claude
# Mount points exist and belong to the user, so a new named volume starts out writable by it.
RUN mkdir -p ~/.config/gembani ~/.config/gh ~/.local/share/gembani ~/.local/state/gembani ~/.claude
ENTRYPOINT ["gembani-worker"]
CMD ["work"]
