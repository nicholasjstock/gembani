# A new person's machine as it is before setup: ruby, git, curl and tar, but no gh and no Claude Code (the recording
# installs them on camera). Pinned so it builds the same each time: the base by digest, every
# package from one day of Ubuntu's archive (the apt lists stay, so `sudo apt install gh` gets that day's gh).
# To move it on, change the digest, SNAPSHOT and the versions together.
FROM ubuntu:24.04@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18
ARG SNAPSHOT=20261215T000000Z
# What `sudo apt install gh` gives on this snapshot: the build stops if the snapshot moves it.
ARG GH_VERSION=2.45.0-1ubuntu0.3
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 TZ=Etc/UTC
# The snapshot is https only and the base has no CA certificates yet: apt's signatures still check every package.
RUN sed -i -E "s#http://[a-z.]+/(ubuntu|ubuntu-ports)/?\$#https://snapshot.ubuntu.com/ubuntu/$SNAPSHOT/#" /etc/apt/sources.list.d/ubuntu.sources \
    && apt-get -o Acquire::https::Verify-Peer=false update \
    && apt-get -o Acquire::https::Verify-Peer=false install -y --no-install-recommends \
      ruby=1:3.2~ubuntu1 git=1:2.43.0-1ubuntu7.5 curl=8.5.0-2ubuntu10.16 \
      ca-certificates=20261130ubuntu0.24.04.1 tzdata=2026f-0ubuntu0.24.04.1 \
      tar xz-utils sudo less vim-tiny procps \
    && apt-cache policy gh | grep -q "Candidate: $GH_VERSION\$" \
    && rm -f /etc/apt/apt.conf.d/docker-clean
RUN userdel -r ubuntu 2>/dev/null || true; \
    useradd -m -s /bin/bash tester && echo 'tester ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tester
COPY --chmod=755 claude-login claude-shim /usr/local/bin/
USER tester
WORKDIR /home/tester
# The version the recording installs on camera (script/record-setup reads it); Claude Code is not in the image.
ARG CLAUDE_VERSION=2.1.348
ENV DISABLE_AUTOUPDATER=1
ENV PATH=/home/tester/.local/bin:$PATH
CMD ["bash", "-l"]
