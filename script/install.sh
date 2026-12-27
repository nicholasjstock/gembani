#!/bin/sh
# Installs gembani, Factory's client, on the Ruby that Paneyard bundles, so that nothing but a POSIX shell, curl
# (or wget), tar and a SHA-256 utility (sha256sum or shasum) is needed: a stock Mac has Ruby 2.6, which gembani
# cannot run on, and no system Ruby is looked at.
#
# This file is the TEMPLATE of what Factory serves at /client/install.sh. The server replaces
#   @URL@   with its own address, and
#   @SHIM@  (the one line of that name, inside the heredoc below) with bin/factory, the old name's shim.
# Run by hand (tests do), set GEMBANI_URL, and GEMBANI_SHIM to a file for the shim.
#
#   curl -fsSL <factory>/client/install.sh | sh
#
# What it does:
#  1. fetches the program (<factory>/client/gembani), and reads from it PANEYARD_REPOSITORY and PANEYARD_COMMIT:
#     the Paneyard commit that gembani works with.
#  2. gets the Ruby runtime of that commit for this platform. It does not choose a release itself: it fetches
#     Paneyard's own script/install_plugin_runtime and the four files its release key is the SHA-256 of
#     (.ruby-version, Gemfile, Gemfile.lock, script/build_plugin_runtime) at that commit from
#     raw.githubusercontent.com, and runs it, so the platform mapping, the release name, the checksum and the
#     unpacking are Paneyard's, in one place (a runtime tag computed at build time would be a second copy).
#     The runtime is kept in ~/.local/share/gembani/runtime/<runtime-key>/, which `gembani work` reuses for its
#     Paneyard when the release is the same (one download), and which is kept when gembani moves to another key.
#  3. puts the program in ~/.local/share/gembani/client/gembani and a launcher, $GEMBANI_BIN/gembani (default
#     ~/.local/bin), that runs it on that Ruby. A launcher rather than a shebang because `gembani update` replaces
#     the program's file with the server's, shebang and all; the launcher is not touched by it.
#
# GEMBANI_RUBY=/path/to/ruby skips the download: that Ruby (3.0 or newer) runs gembani.
# GEMBANI_BIN (or FACTORY_BIN) chooses where the launcher goes. Nothing here holds a secret:
# `gembani setup` signs this machine in afterwards.
set -eu

url="${GEMBANI_URL:-${FACTORY_URL:-@URL@}}"
bin="${GEMBANI_BIN:-${FACTORY_BIN:-$HOME/.local/bin}}"
share="${GEMBANI_SHARE:-$HOME/.local/share/gembani}"
runtimes="${GEMBANI_RUNTIME_HOME:-$share/runtime}"
program="$share/client/gembani"
floor="3.0"

say() { echo "$*"; }
die() { echo "gembani: $*" >&2; exit 1; }

if command -v curl >/dev/null 2>&1; then
  fetch() { curl -fsSL --retry 3 --connect-timeout 15 "$1" -o "$2"; }
elif command -v wget >/dev/null 2>&1; then
  fetch() { wget -q -O "$2" "$1"; }
else
  die "this needs curl (or wget) to download gembani: install one, then run this again."
fi

scratch=$(mktemp -d "${TMPDIR:-/tmp}/gembani-install.XXXXXX")
staging=""
cleanup() { rm -rf "$scratch"; [ -z "$staging" ] || rm -rf "$staging"; }
trap cleanup EXIT HUP INT TERM

new="$scratch/gembani"
fetch "$url/client/gembani" "$new" || die "could not download gembani from $url/client/gembani."
grep -q '^ *PROGRAM = "gembani"' "$new" || die "what $url sent is not gembani."

custom=""
if [ -n "${GEMBANI_RUBY:-}" ]; then
  # An own Ruby: checked, and used. Nothing is downloaded.
  case "$GEMBANI_RUBY" in /*) ;; *) die "GEMBANI_RUBY=$GEMBANI_RUBY: give the full path of the ruby program." ;; esac
  case "$GEMBANI_RUBY" in *"'"*) die "GEMBANI_RUBY=$GEMBANI_RUBY: a ' in the path is not supported." ;; esac
  [ -x "$GEMBANI_RUBY" ] || die "GEMBANI_RUBY=$GEMBANI_RUBY is not a program that can run."
  found=$("$GEMBANI_RUBY" -e 'print RUBY_VERSION' 2>/dev/null) || die "GEMBANI_RUBY=$GEMBANI_RUBY did not run as Ruby."
  "$GEMBANI_RUBY" -e "exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('$floor') ? 0 : 1)" 2>/dev/null ||
    die "GEMBANI_RUBY=$GEMBANI_RUBY is Ruby $found: gembani needs Ruby $floor or later. Point it at a newer one, or leave it unset to use the runtime gembani downloads."
  ruby="$GEMBANI_RUBY"
  custom="yes"
  say "Using $ruby (Ruby $found) from GEMBANI_RUBY."
else
  repository=$(sed -n 's/^ *PANEYARD_REPOSITORY = "\([^"]*\)".*/\1/p' "$new" | head -n 1)
  commit=$(sed -n 's/^ *PANEYARD_COMMIT = "\([0-9a-f]*\)".*/\1/p' "$new" | head -n 1)
  [ -n "$repository" ] && [ -n "$commit" ] || die "this gembani does not say which Paneyard it works with (PANEYARD_COMMIT)."
  command -v tar >/dev/null 2>&1 || die "this needs tar: install it, then run this again."
  command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || die "this needs sha256sum or shasum to check what it downloads: install one, then run this again."
  command -v curl >/dev/null 2>&1 || die "this needs curl to download the runtime (Paneyard's installer uses it): install it, then run this again."

  mkdir -p "$runtimes"
  staging="$runtimes/.staging.$$"
  rm -rf "$staging"
  mkdir -p "$staging/script"
  raw="${GEMBANI_PANEYARD_RAW:-https://raw.githubusercontent.com/$repository}/$commit"
  for file in .ruby-version Gemfile Gemfile.lock script/build_plugin_runtime script/install_plugin_runtime; do
    fetch "$raw/$file" "$staging/$file" || die "could not read $file of Paneyard $(echo "$commit" | cut -c1-12) at $raw."
  done

  # Already here: a runtime whose key files are these (same release, so nothing to download).
  have=""
  for each in "$runtimes"/*/; do
    [ -f "$each/.gembani-runtime" ] || continue
    same="yes"
    for file in .ruby-version Gemfile Gemfile.lock script/build_plugin_runtime; do
      cmp -s "$staging/$file" "$each/$file" || same=""
    done
    if [ -n "$same" ]; then have="${each%/}"; break; fi
  done

  if [ -z "$have" ]; then
    say "Downloading the Ruby runtime gembani runs on (Paneyard $(echo "$commit" | cut -c1-12), a download of about 80-130 MB depending on your platform, about 300 MB on disk once unpacked) from github.com/$repository releases."
    (cd "$staging" && PANEYARD_RUNTIME_REPOSITORY="$repository" sh script/install_plugin_runtime) >"$scratch/runtime.log" 2>&1 || {
      cat "$scratch/runtime.log" >&2
      die "the runtime could not be installed (above). Nothing was kept. Or use a Ruby $floor or later you have: GEMBANI_RUBY=/path/to/ruby."
    }
    grep '^paneyard build:' "$scratch/runtime.log" || true
    key=$(cat "$staging/.paneyard/runtime-key")
    [ -n "$key" ] || die "the runtime did not say which release it is."
    rm -rf "$runtimes/$key"
    mv "$staging" "$runtimes/$key"
    staging=""
    : > "$runtimes/$key/.gembani-runtime"
    have="$runtimes/$key"
  else
    say "The runtime for Paneyard $(echo "$commit" | cut -c1-12) is already installed ($have): nothing to download."
  fi
  ruby="$have/.paneyard/runtime/bin/ruby"
  [ -x "$ruby" ] || die "$ruby is missing."
  case "$ruby" in *"'"*) die "$ruby has a ' in it, which is not supported: set GEMBANI_RUNTIME_HOME elsewhere." ;; esac
  found=$("$ruby" -e 'print RUBY_VERSION') || die "the runtime's Ruby ($ruby) does not run on this machine."
  say "Ruby $found ($ruby)."
fi

"$ruby" -c "$new" >/dev/null || die "gembani does not run on $ruby."

mkdir -p "$bin" "$share/client"
cp "$new" "$share/client/.gembani.$$"
chmod 755 "$share/client/.gembani.$$"
mv "$share/client/.gembani.$$" "$program"

# The launcher: what is run as `gembani`. `gembani update` rewrites it when the runtime moves.
launcher="$bin/.gembani.$$"
shim="$bin/.factory.$$"
trap 'cleanup; rm -f "$launcher" "$shim"' EXIT HUP INT TERM
{
  echo '#!/bin/sh'
  echo "# gembani's launcher: runs the program on the Ruby it is installed with. Written by install.sh; do not edit."
  [ -z "$custom" ] || echo "# custom-ruby: GEMBANI_RUBY chose this Ruby."
  echo 'GEMBANI_LAUNCHER="$0"; export GEMBANI_LAUNCHER'
  echo "exec '$ruby' '$program' \"\$@\""
} > "$launcher"
chmod 755 "$launcher"
mv "$launcher" "$bin/gembani"
say "Installed $bin/gembani ($("$bin/gembani" version))."

old="$bin/factory"
if [ ! -e "$old" ] || grep -q 'GEMBANI_CALLED_AS\|^ *PROGRAM = ' "$old"; then
  if [ -n "${GEMBANI_SHIM:-}" ]; then cp "$GEMBANI_SHIM" "$shim"; else
    cat > "$shim" <<'SHIM'
@SHIM@
SHIM
  fi
  chmod 755 "$shim"
  mv "$shim" "$old"
  say "$old is its old name: it runs gembani, for one version."
else
  say "$old is not Factory's client: it was left as it is."
fi

case ":$PATH:" in
  *":$bin:"*) ;;
  *) say "$bin is not on your PATH: add it (e.g. echo 'export PATH=\"$bin:\$PATH\"' >> ~/.zshrc), or run $bin/gembani." ;;
esac
say "Next: gembani setup $url"
