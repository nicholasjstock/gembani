# gembani

gembani is the one program a person installs to use Factory from their machine. It signs the machine in, keeps a
read-only copy of each of your projects' source there, connects Claude Code to Factory, and serves a pull request
or branch on localhost for you to look at.

It is one file of plain Ruby (`bin/gembani`), standard library only, with no secret in it. You need Ruby (a Mac
has it already; 2.6 or newer), git that can read your repositories on GitHub, and the address of a Factory server.

## Install

```sh
curl -fsSL https://<factory>/client/install.sh | sh   # puts gembani in ~/.local/bin (GEMBANI_BIN to change)
gembani setup https://<factory>                       # sign in, fetch the source, connect Claude Code
```

`setup` shows a code. You approve it on the server, signed in with GitHub, and the machine keeps its own token in
`~/.config/gembani/machine.env` (readable by you only). `--no-claude` leaves Claude Code alone.

Or run it from a clone of this repository (`bin/gembani setup https://<factory>`), and update that with `git pull`.

## Update

```sh
gembani status   # your version, and whether the server has a newer one
gembani update   # replace this program with the server's current version
```

A version the server no longer accepts is told to run `gembani update`. A copy inside a git checkout (this
repository) is updated with `git pull` instead.

## Commands

| Command | What it does |
| --- | --- |
| `gembani setup [server-url]` | Sign in, fetch the projects' source, connect Claude Code |
| `gembani login [server-url]` | Sign this machine in (`--name NAME`, `--no-browser`) |
| `gembani logout` | Revoke this machine's token on the server and forget it here |
| `gembani status` | Version, updates, what this machine is connected to and can do |
| `gembani update` | Replace the program with the server's current version |
| `gembani sync [--watch]` | Bring the source copies up to date now (`--watch`: keep doing it) |
| `gembani mcp` | The local MCP server Claude Code runs (stdin/stdout) |
| `gembani preview <project> <pr-number\|branch> [service]` | Serve a PR or branch here and print its `http://localhost:<port>` address (`--timeout SECONDS`) |
| `gembani preview list` | What is being previewed, and whether its head has moved |
| `gembani preview stop [id\|all]` | Stop one: its processes and its copy (the log stays) |
| `gembani preview log <id>` | The end of its log (`--lines N`) |
| `gembani work` | Also run jobs on this machine (optional, see below) |
| `gembani work --install` / `--uninstall` | Run `work` as a login service that starts again when it ends |
| `gembani skill` | Install (or refresh) the gembani skill for Claude Code and Codex |
| `gembani version` | Print the version |

`gembani mcp` passes each message on to the server with the machine's token, which the session never holds, and
adds tools answered on your machine: `source`, `preview`, `preview_list`, `preview_stop` and `preview_log`.

The source copies are under `~/.local/share/gembani/source`, at each project's base branch. A copy you have
changed is left as it is.

`preview` runs what the project's `factory.yml` on its base branch declares, each on the port `$FACTORY_PORT`
(also `$GEMBANI_PORT`):

```yaml
services:
  site:
    setup: bin/setup
    run: bin/rails server -p "$FACTORY_PORT"
```

It runs the PR's code on your machine, as you: preview only changes you would run yourself.

Using Factory from Claude does not need `work`. `work` also needs Paneyard on the machine and a checkout of Lab,
the Factory server's repository, which is private (`GEMBANI_LAB=/path/to/lab`).

### Running jobs: 2.3 to 2.5

- **As a service** (2.3). `gembani work --install` writes a systemd user unit (Linux) or a launchd agent (macOS)
  that starts `work` at login and again 5 seconds after it ends, whatever the reason (a crash, a full disk).
  The unit holds no token: it is read from `machine.env` as `work` starts. `--uninstall` removes it.
- **Its own Paneyard** (2.4). `gembani work --bundled` (kept as `GEMBANI_PANEYARD=bundled`) installs a pinned
  Paneyard (`PANEYARD_COMMIT`, from `nicholasjstock/paneyard`) under `~/.local/share/gembani/paneyard`, runs it
  with state, port and job slots of its own and no herdr, beside the machine agent, and starts each again when
  it ends. It is separate from the operator's own Paneyard, which is never read or changed. `status` says which
  version runs and whether it answers; `update` moves gembani and its Paneyard together.
- **The skill** (2.5). The server serves a skill at `/client/skills/gembani`: how an agent works with Factory.
  `setup` and `skill` install it for Claude Code, and for Codex where Codex is; `update` refreshes it. A copy
  you changed or made is left as it is. The skill's text is Lab's, not in this repository.

## Settings

`GEMBANI_URL` and `GEMBANI_TOKEN` override the machine's file; `GEMBANI_ENV`, `GEMBANI_SOURCE` and
`GEMBANI_PREVIEWS` name other places for the file, the source copies and the previews.

## The old name

gembani was called `factory`. For one version `factory` and `factory-mcp` (`bin/factory`, `bin/factory-mcp`) still
run it, saying so on stderr, `FACTORY_*` settings are read after `GEMBANI_*` ones, and what the old version kept
is moved to gembani's places on the first run.

## Development

The tests run the real program against a fake server and local git repositories: no Factory server, network or
gems. They need Ruby 3.0 or newer with minitest, and git; the preview tests need Linux. The command is
`tests` in `factory.yml`, or one file:

```sh
ruby test/integration/factory_preview_test.rb
```

The server side (the install script, `/client/...`, the sign-in pages) is in Lab and tested there.
