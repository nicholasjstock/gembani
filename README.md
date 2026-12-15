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
gembani status   # among the rest: your version, and whether the server has a newer one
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
| `gembani status` | What this machine is running now, then its version, updates and connections (`--lines N`) |
| `gembani dashboard` | The same as a live page on localhost (`--port N`, `--no-browser`, `--bind ADDRESS`, `--allow-host HOST`) |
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
- **Its own Paneyard** (2.4). `gembani work` runs it by default, on every machine, including one that has a Paneyard of its own
  (`--bundled` is still accepted and keeps the choice as `GEMBANI_PANEYARD=bundled`). It installs a pinned
  Paneyard (`PANEYARD_COMMIT`, from `nicholasjstock/paneyard`) under `~/.local/share/gembani/paneyard`, runs it
  with state, port and job slots of its own and no herdr, beside the machine agent, and starts each again when
  it ends. It is separate from the operator's own Paneyard, which is never read or changed: jobs already queued or running there are followed to the end, and new ones go to
  gembani's. `gembani work --own-paneyard` (kept as `GEMBANI_PANEYARD=own`) uses the machine's own instead. `status` says which
  version runs and whether it answers; `update` moves gembani and its Paneyard together.
- **The skill** (2.5). The server serves a skill at `/client/skills/gembani`: how an agent works with Factory.
  `setup` and `skill` install it for Claude Code, and for Codex where Codex is; `update` refreshes it. A copy
  you changed or made is left as it is. The skill's text is Lab's, not in this repository.

## What this machine is running (2.6)

On a machine with [Paneyard](https://github.com/nicholasjstock/paneyard), `gembani status` and `gembani dashboard`
show what it is doing:

- jobs running: workspace, title, driver and model, for how long, and the end of each one's terminal
- jobs queued and held, each with why: another job first, no free slot, or Lab's execution budget
- slots in use, the 5-hour and weekly subscription windows, and Lab's budget pools
- load, memory, disk, and the worktrees each repository has, with how many no live job is using
- what finished lately: outcome, how long it took, what it cost

`status` prints it once (`--lines N` of each terminal, 3 by default). `dashboard` serves the same as a page that
updates itself, until ctrl-c. It listens on 127.0.0.1 only, and its address carries a key made for that run: use
the address the command prints.

To reach it through an SSH tunnel or over Tailscale, set (environment or `machine.env`; a flag wins):

- `GEMBANI_DASHBOARD_HOSTS` / `--allow-host HOST` (repeatable; the variable is comma-separated): Host values accepted
  besides `127.0.0.1:<port>` and `localhost:<port>`. A name alone matches any port (`localhost` lets a tunnel on any
  local port in); `host:port` matches only that. Case is ignored.
- `GEMBANI_DASHBOARD_BIND` / `--bind ADDRESS`: where to listen (default 127.0.0.1). A non-loopback address, e.g. a
  Tailscale one, is accepted as a Host with the port, as is this machine's hostname, the printed URL uses it, and a
  note says the dashboard is reachable beyond this machine and guarded only by its key.
- `GEMBANI_DASHBOARD_PORT`: the default port, so a tunnel can be set up once (`--port` wins).

An allowed host never bypasses the key. The page only reads, but for two buttons:

- **attach** opens a terminal here on the command Paneyard gives for the job (`GEMBANI_TERMINAL="xterm -e"` names
  the terminal). With no screen to open one on, it shows the command.
- **cancel** takes a queued job out of the queue, or, after asking, closes a running one's session.

Paneyard supplies the jobs: gembani's own bundled Paneyard when `work` runs one (it reads that one, not the operator's), else `PANEYARD_URL`, else where its herdr plugin says it is. Signed in to Factory, each job
Lab started also gets its Lab run, piece and links, and the budget pools and held jobs are added. When Lab cannot
be reached, or you are not signed in, Paneyard's side is shown alone, and says so. Nothing of Lab's is sent to
Paneyard. Workflows, PRs and decisions stay in Lab. Jobs on other machines are only counted.

Not shown: a terminal for a herdr job (Paneyard gives a log for process jobs only), which budget pool is this
machine's (every pool Lab shows you is listed), and the Lab run of an older job or one acting on a PR (its job
page is linked instead).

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
