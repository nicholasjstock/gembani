# gembani

gembani is the one program a person installs to use Factory from their machine. It signs the machine in, keeps a
read-only copy of each of your projects' source there, connects Claude Code to Factory, serves a pull request or branch
on localhost for you to look at, copies any change for your agent to run, and runs Factory's jobs where you choose.

It is one file of plain Ruby (`bin/gembani`), standard library only, with no secret in it. It runs on the Ruby runtime that
Paneyard bundles, which the install line downloads once (about 80-130 MB, about 300 MB unpacked), so a machine needs no Ruby
of its own. The install line needs a POSIX shell, curl (or wget), tar and a SHA-256 utility (`sha256sum` or `shasum`); using
gembani also needs git that can read your repositories on GitHub, and the address of a Factory server.

## Install

```sh
curl -fsSL https://<factory>/client/install.sh | sh   # puts gembani in ~/.local/bin (GEMBANI_BIN to change)
gembani setup https://<factory>                       # walk through what this machine needs, sign in, fetch the source, connect Claude Code
```

The launcher goes in `~/.local/bin` (not on a Mac's PATH: the install line prints the line to add) and the runtime in
`~/.local/share/gembani/runtime/<key>/`. `GEMBANI_RUBY=/path/to/ruby curl -fsSL ... | sh` skips the download and uses that
Ruby (3.0 or newer). Or run it from a clone of this repository: `bin/gembani setup https://<factory>`.

Everything about using it is in the Factory server's docs, `https://<factory>/docs/machines` and `https://<factory>/docs/gembani`,
for example https://factory.gembani.com/docs/machines, readable without signing in.

## Two machines

`gembani setup` asks what this computer will do; the flag answers without asking.

- **Sessions** (Claude reaches Factory through `gembani mcp`): `gembani setup https://<factory> --sessions`. Never `gembani work` there.
- **Jobs** (a worker): `gembani setup https://<factory> --jobs`, then `gembani work --install`.
- **Both** (the default): `gembani setup https://<factory> --both`, then `gembani work --install`.

What each needs, and where a run goes, is in the docs (`/docs/machines`, "Two machines").

## How it fits together

- **The Factory server**, a hosted web app, e.g. https://factory.gembani.com. It holds the workflows, runs, results and PRs and
  decides what job comes next; it runs none of your jobs. It also serves gembani (`/client/install.sh`, `/client/gembani`)
  from this repository's main.
- **gembani**, this program, on your own machine.
- **Paneyard**, under gembani: it runs each job as its own coding-agent session (Claude Code or Codex) in its own git
  worktree. `gembani work` runs gembani's own pinned Paneyard beside gembani's own machine agent (`gembani machine`).
- **GitHub** says who may work on what, holds the code, and receives each run's branch and PR.
- **Claude Code** on your machine talks to Factory through `gembani mcp`.

```text
```text
  Claude Code ─stdio─> gembani mcp ──┐
                                     │   HTTPS, always outward
  gembani work ──────────────────────┴──────────> Factory server
    │ queues each job                             workflows, runs, results
    v                                                     │
  Paneyard: one agent session per job,                    │ opens the PR
            each in its own git worktree                  v
    │
    └─── git: clone the base branch, push lab/pr-* ───> GitHub
```
```

Your machine always calls the server, over HTTPS; nothing calls your machine, so it works behind NAT with no open port.

## Commands

| Command | What it does |
| --- | --- |
| `gembani setup [server-url]` | Ask what this computer will do (`--sessions`, `--jobs`, `--both`), walk through what that role needs (installs and sign-ins run on a yes; `--no-ask` asks nothing), sign in, fetch the projects' source, connect Claude Code |
| `gembani login [server-url]` | Sign this machine in (`--name NAME`, `--no-browser`) |
| `gembani logout` | Revoke this machine's token on the server and forget it here |
| `gembani check` | What this machine needs (the Ruby runtime gembani runs on, git, curl, tar, gh and its sign-in, Claude Code and its sign-in, Codex, Factory), all at once, each with its fix; changes nothing |
| `gembani status` | What this machine is running now, then its version, updates and connections (`--lines N`) |
| `gembani dashboard` | The same as a live page on localhost (`--port N`, `--no-browser`, `--bind ADDRESS`, `--allow-host HOST`) |
| `gembani update` | Replace the program with the server's current version |
| `gembani sync [--watch]` | Bring the source copies up to date now (`--watch`: keep doing it) |
| `gembani mcp` | The local MCP server Claude Code runs (stdin/stdout) |
| `gembani preview <project> <pr-number\|branch> [service]` | Serve a PR or branch here and print its `http://localhost:<port>` address (`--timeout SECONDS`) |
| `gembani preview [project] run <number> [service]` / `result <id> [service]` | The same of Factory's work, as `checkout run` / `checkout result` say it: a run's latest result as a whole (else its latest result), or one result, at its exact commit, published to GitHub or not (Factory is asked to have it pushed). Asked again after the run left a newer result, it starts again there |
| `gembani preview list` | What is being previewed, and whether its head has moved |
| `gembani preview stop [id\|all]` | Stop one: its processes and its copy (the log stays) |
| `gembani preview log <id>` | The end of its log (`--lines N`) |
| `gembani checkout <project> <pr-number\|branch\|commit>` | A throwaway copy of that change to run with whatever is here; prints its path |
| `gembani checkout run <number> [step]` | The same of a run's result, or one step's, published or not: exactly the recorded commit |
| `gembani checkout result <id>` | The same of one result, by its id |
| `gembani checkout list` | The copies on this machine, with their sizes when quick to know |
| `gembani checkout remove [id\|all]` | Remove one, with everything installed in it |
| `gembani work` | Also run jobs on this machine (optional) |
| `gembani work --install` / `--uninstall` | Run `work` as a login service that starts again when it ends |
| `gembani skill` | Install (or refresh) the gembani skill for Claude Code and Codex |
| `gembani version` | Print the version |

## Update

```sh
gembani status   # among the rest: your version, and whether the server has a newer one
gembani update   # replace this program with the server's current version
```

A version the server no longer accepts is told to run `gembani update`. A copy inside a git checkout (this repository) is
updated with `git pull` instead.

## Settings

`GEMBANI_URL` and `GEMBANI_TOKEN` override the machine's file; `GEMBANI_ENV`, `GEMBANI_SOURCE`,
`GEMBANI_PREVIEWS` and `GEMBANI_CHECKOUTS` name other places for the file, the source copies, the previews and the
checkouts.

## The old name

gembani was called `factory`. For one version `factory` and `factory-mcp` (`bin/factory`, `bin/factory-mcp`) still
run it, saying so on stderr, `FACTORY_*` settings are read after `GEMBANI_*` ones, and what the old version kept
is moved to gembani's places on the first run.

## Development

The tests run the real program against a fake server and local git repositories: no Factory server, network or
gems. They need Ruby 3.0 or newer with minitest, and git; the preview tests need Linux. The command is
`tests` in `factory.yml` (its syntax checks, then `bin/test`).

```sh
bin/test                                          # every test file, one ruby process each, as many at a time as there are processors
bin/test test/integration/factory_preview_test.rb # only these files (or directories); --seed N is passed to each
GEMBANI_TEST_WORKERS=1 bin/test                   # one after another
GEMBANI_TEST_WORKERS=4 bin/test                   # four at a time
ruby test/integration/factory_preview_test.rb     # one file, as plain minitest
```

- [docs/development.md](docs/development.md): the tests in full, a fresh machine in Docker, recording setup, the smoke tests
- [docs/machine-agent.md](docs/machine-agent.md): how `gembani work` works
- [wire/README.md](wire/README.md): the wire a server speaks to the machine agent, as cases
- [sandbox/worker/README.md](sandbox/worker/README.md): `gembani work` in a container
- [docs/request-operator.md](docs/request-operator.md): a job's agent asking the operator
