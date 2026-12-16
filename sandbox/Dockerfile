FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      ruby git curl ca-certificates tar xz-utils sudo less vim-tiny procps \
    && rm -rf /var/lib/apt/lists/*
RUN userdel -r ubuntu 2>/dev/null || true; \
    useradd -m -s /bin/bash tester && echo 'tester ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tester
USER tester
WORKDIR /home/tester
ARG WITH_CLAUDE=1
RUN if [ "$WITH_CLAUDE" = 1 ]; then curl -fsSL https://claude.ai/install.sh | bash; fi
ENV PATH=/home/tester/.local/bin:$PATH
CMD ["bash", "-l"]
