#!/bin/sh
# Example (extra/root.sh, as root): what building Ruby and the pg gem needs. Names nothing of any project.
set -eu
apt-get -o Acquire::https::Verify-Peer=false install -y --no-install-recommends \
  build-essential libpq-dev libssl-dev libyaml-dev zlib1g-dev libffi-dev libreadline-dev libgmp-dev nodejs npm
