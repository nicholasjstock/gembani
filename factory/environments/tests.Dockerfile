# The box gembani's `tests` command runs in (factory.yml, environments: tests): Ruby 4.0.1 and git, which the suite makes many repositories with.
# The suite uses no gems and the source is put in by the provider, so there is nothing to COPY and no entrypoint. The image already has what the
# tests call (setsid, nohup, tar, ps, timeout, script, curl); ffmpeg is left out, its one test skips saying so.
# A box has no Docker daemon, so the Docker test file skips here and its own command (`docker_tests`) runs it on the machine.
FROM ruby:4.0.1
RUN apt-get update \
 && apt-get install -y --no-install-recommends git curl ca-certificates procps bsdextrautils util-linux \
 && rm -rf /var/lib/apt/lists/*
