# A new person's machine, pinned so it builds the same each time: the base by digest, every
# package from one day of Ubuntu's archive. To move it on, change the digest, SNAPSHOT and the versions together.
FROM ubuntu:24.04@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18
ARG SNAPSHOT=20261215T000000Z
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 TZ=Etc/UTC
# The snapshot is https only and the base has no CA certificates yet: apt's signatures still check every package.
RUN sed -i -E "s#http://[a-z.]+/(ubuntu|ubuntu-ports)/?\$#https://snapshot.ubuntu.com/ubuntu/$SNAPSHOT/#" /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get -o Acquire::https::Verify-Peer=false update \
    && apt-get -o Acquire::https::Verify-Peer=false install -y --no-install-recommends \
      ruby=1:3.2~ubuntu1 git=1:2.43.0-1ubuntu7.5 curl=8.5.0-2ubuntu10.16 gh=2.45.0-1ubuntu0.3 \
      ca-certificates=20261130ubuntu0.24.04.1 tzdata=2026f-0ubuntu0.24.04.1 \
      tar xz-utils sudo less vim-tiny procps \
    && rm -rf /var/lib/apt/lists/*
RUN userdel -r ubuntu 2>/dev/null || true; \
    useradd -m -s /bin/bash tester && echo 'tester ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tester
COPY --chmod=755 claude-login /usr/local/bin/claude-login
USER tester
WORKDIR /home/tester
ARG WITH_CLAUDE=1
ARG CLAUDE_VERSION=2.1.348
RUN if [ "$WITH_CLAUDE" = 1 ]; then curl -fsSL https://claude.ai/install.sh | bash -s "$CLAUDE_VERSION"; fi
ENV PATH=/home/tester/.local/bin:$PATH
CMD ["bash", "-l"]
