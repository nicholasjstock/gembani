#!/bin/sh
# Example (extra/user.sh, as the machine's user): Ruby $RUBY_VERSION with rbenv, and Bundler. Set
# EXTRA_ENV=RUBY_VERSION=3.3.6 in .env.
set -eu
: "${RUBY_VERSION:?set RUBY_VERSION in .env}"
git clone --depth 1 https://github.com/rbenv/rbenv.git ~/.rbenv
git clone --depth 1 https://github.com/rbenv/ruby-build.git ~/.rbenv/plugins/ruby-build
export PATH=$HOME/.rbenv/bin:$HOME/.rbenv/shims:$PATH
rbenv install "$RUBY_VERSION" && rbenv global "$RUBY_VERSION"
gem install bundler --no-document
printf 'export PATH=$HOME/.rbenv/bin:$HOME/.rbenv/shims:$PATH\n' >> ~/.profile
