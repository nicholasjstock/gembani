# gembani

gembani is the one program a person installs to use Factory from their machine. It signs the machine in, keeps a
read-only copy of each of your projects' source there, connects Claude Code to Factory, and serves a pull request
or branch on localhost for you to look at, or copies any change for your agent to run.

It is one file of plain Ruby (`bin/gembani`), standard library only, with no secret in it. It runs on the Ruby
runtime that Paneyard bundles, which the install line downloads once (a download of about 80-130 MB depending on your platform, about 300 MB on disk once unpacked),
so a machine needs no Ruby of its own (a Mac's own is 2.6, too old). You need curl, tar, a SHA-256 utility
(`sha256sum` or `shasum`), git that can read your repositories on GitHub, and the address of a Factory server.

## What this machine needs

| To | You need | If it is missing |
| --- | --- | --- |
| use Factory from Claude | curl, tar, a SHA-256 utility, git, `gh` (GitHub's command line) signed in (`gh auth login`) with git using it (`gh auth setup-git`) or an SSH key on your GitHub account, Claude Code (`curl -fsSL https://claude.ai/install.sh \| bash`) signed in (`claude auth login`), `gembani setup` having connected it, and a Factory server that answers | `gembani check` says it and the step that fixes it |
| run jobs here (`gembani work`) | the same, Claude Code signed in, `gh` signed in; Codex is optional | the same |

`gembani check` looks at all of it at once (each line fine, with the version or login found, or what is wrong and
the command that fixes it, `apt` on Linux and `brew` on macOS), ends with "everything is ready" or "N things to fix",
and exits 1 when something is to fix. It installs, signs in and changes nothing, prints no token and calls no model.
`gembani setup` runs it first (so a fresh machine sees the whole list before anything changes) and again at its end,
and `gembani status` includes it. At a terminal, setup then goes through the list in order (the tools, `gh`'s
sign-in, git's sign-in to GitHub, Claude Code's sign-in, then Factory). For a sign-in it says what is missing and asks
"Do this now? [Y/n]": on yes it runs the real `gh auth login`, `gh auth setup-git` or `claude auth login` in your
terminal, so their own prompts and codes are yours to answer (gembani never sees a token or code), and checks again.
What is missing (`gh`, Claude Code, git, curl, tar) it offers to install: "Install it now (`<command>`)? [Y/n]" with the
command for your system (`sudo apt install gh` on Debian and Ubuntu, `brew install gh` on a Mac with Homebrew, Claude
Code's own `curl -fsSL https://claude.ai/install.sh | bash`). On a yes it runs that command in your terminal (its
output shown; `sudo` may ask for your password, which is yours to type), checks again and goes on to the next step in
the same run. Claude Code's installer puts `claude` in `~/.local/bin`: setup finds it there even if your PATH does not
have it yet, and says once how to add it. `n` or `s` skips; a failed install says what failed and offers to try again,
skip or quit (`q`). Nothing is installed without the yes. Where no command is known (another system, a Mac
without Homebrew) it says the page to read and waits: Enter checks again, `s` skips, `q` quits. Setup ends with its own
summary of what is ready or still to fix, so `gembani check` is not needed after it. Run `gembani setup` again to go on: what is ready is passed over in
a line, and a machine already signed in to Factory is not signed in again. With no terminal, or `--no-ask`, nothing is
asked or run: the report, then the Factory sign-in, as before.

## How it fits together

The parts:

- **The Factory server**, a hosted web app, e.g. https://factory.gembani.com. It holds the workflow:
  projects and their workflows, runs and their steps, what each job is told, results and PRs. It decides what job
  comes next. It runs none of your jobs itself. It also serves gembani (`/client/install.sh`, `/client/gembani`),
  from this repository's main; `gembani update` gets the newest.
- **gembani**, this program, on your own machine.
- **Paneyard**, under gembani: it runs each job as its own coding-agent session (Claude Code or Codex) in its own
  git worktree. `gembani work` runs gembani's own pinned Paneyard, installed under `~/.local/share/gembani/paneyard`
  with its state under `~/.local/state/gembani/paneyard`, beside gembani's own machine agent (part of this same
  file: `gembani work` runs it as `gembani machine`), and starts either again when it ends.
- **GitHub** says who may work on what (you sign in to Factory with GitHub; write access to a repository is what
  counts), holds the code, and receives each run's branch and PR.
- **Claude Code** on your machine talks to Factory through `gembani mcp`.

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

Your machine always calls the server, over HTTPS; nothing calls your machine, so it works behind NAT with no open
port. `gembani work` asks the server for commands for this machine, does them, and reports back what happened as
numbered events; if the server is away the machine carries on and reports later.

`gembani login` (or `setup`) shows a one-time code; you approve the machine in the browser, signed in with GitHub,
and the machine gets a token, kept in `~/.config/gembani/machine.env`. The server keeps only a digest of it. The
machine is yours: only your work runs on it. `gembani mcp` is a local stdio MCP server for Claude Code: it adds
the machine's token and relays to the server's MCP, and answers a few tools itself (source, previews, checkouts). The token is
never put in the agent's own configuration.

The machine does only a fixed set of operations the server may name: queue a job in its Paneyard, cancel it, run a
named check command, stop it, push the run's own branch, add a change to that branch. The server never sends a
command's text: what a check runs is read on the machine from the repository's own `factory.yml` on origin's base
branch.

Code moves through GitHub, not through the server. The machine agent keeps its own clones (under
`~/.local/share/factory/repos`) and gembani's Paneyard its own checkouts (under `~/.local/share/gembani/paneyard/workspaces`);
a job starts from origin's base branch, and only the run's own `lab/pr-*` branch is pushed, never forced, never the
base. Your own checkouts are not touched.

Where the server asks for it (`work_ref` on a push), a run's work is kept on GitHub beside the branches, at
`refs/factory/work/lab/pr-*`: no branch list shows it and no clone fetches it by itself, and every machine reaches it
by that name. The rules are the same there (the run's own name only, never forced). A branch of that name is on GitHub
only once the work is proposed, since a PR needs one, and from then on both are moved together.

**What leaves the machine of what a session did (changed in 2.36; the same words are in `wire/README.md`).**

- **OLD:** the agent's transcript, screen and prompt never leave the machine. The server gets the job's state, its report and handoff, and the files a job or check
  saved. A session is watched on its machine (`gembani status`, `gembani dashboard`).
- **NEW:** the structured events of **one job the server itself started** (a job with the server's key: never any other session, pane or run of the person's own
  Paneyard) leave the machine **only when the server asks for that job by a command** (`read_session`), **page by page**; the server may ask **only on behalf of the
  machine's own person** (the server's side enforces who; `wire/README.md` says that this is the contract). The person can turn it off on the machine.
- **Unchanged:** nothing of it rides on the `job` event or any other event the machine sends unasked (`Worker::PRIVATE`, `transcriptTail lastScreen promptPath transcripts`,
  stays stripped and does not shrink); the raw rendered transcript, the screen and the prompt's path are never sent: raw stays on the machine (`gembani dashboard`, its
  raw route); credentials, tokens and auth state never leave under any reading; the machine always calls out and nothing calls it; no message goes to a session from the server.

To see what jobs are doing, use `gembani status` or `gembani dashboard` on the machine (or the server's own page, when the person has left session view on). `gembani preview` runs a repository's `services:` from `factory.yml` on your own machine at a PR's
head, a branch's or a run's work (`gembani preview run 310`); it is not part of a workflow, and the server runs nothing for it.

One piece of work, end to end:

1. You ask for it in Claude Code (or on the server's page).
2. The server saves a workflow run, and a command for your machine.
3. `gembani work` picks the command up and queues the job in Paneyard.
4. The agent works in its worktree and commits.
5. The machine runs the checks, adds the change to the run's branch and pushes it.
6. The server records the result and, where the workflow publishes, opens the PR. Merging it is yours.

## Install

```sh
curl -fsSL https://<factory>/client/install.sh | sh   # puts gembani in ~/.local/bin (GEMBANI_BIN to change)
gembani setup https://<factory>                       # walk through what this machine needs, sign in, fetch the source, connect Claude Code
```

The install line needs only a POSIX shell, curl (or wget), tar and a SHA-256 utility (`sha256sum` or `shasum`); no
system Ruby is used (a stock Mac has 2.6, which is too old). It downloads, once, the Ruby runtime of the Paneyard
release gembani pins (a download of about 80-130 MB depending on your platform, about 300 MB on disk once unpacked, from github.com/nicholasjstock/paneyard
releases, its SHA-256 checked) into `~/.local/share/gembani/runtime/<key>/`, and puts a small launcher at
`~/.local/bin/gembani` that runs gembani on it (`gembani update` follows the pin to a new runtime, and keeps the
old). `gembani work` uses that same runtime for its Paneyard when the release is the same, so it is not downloaded
twice. `~/.local/bin` is not on a Mac's PATH: the install line prints the line to add to your shell's file.
`GEMBANI_RUBY=/path/to/ruby curl -fsSL ... | sh` skips the download and uses that Ruby instead (3.0 or newer,
or it is refused).

`setup` signs the machine in as described above; `machine.env` is readable by you only. `--no-claude` leaves
Claude Code alone.

Before cloning, `setup` checks that this machine's git can read your projects' repositories (only private ones
show it). When it cannot, it says so once, clones what it can, and ends by saying which projects are missing.
Sign git in and fetch them (gembani installs nothing here and never handles a GitHub token):

```sh
sudo apt install gh        # or: brew install gh, https://cli.github.com
gh auth login
gh auth setup-git          # so git itself uses that sign-in; an SSH key on your GitHub account works too
gembani sync
```

`gembani status` says the same while clones are missing.

Or run it from a clone of this repository (`bin/gembani setup https://<factory>`), and update that with `git pull`.

## Two machines

People use gembani on two computers: one where their Claude sessions run, one that runs the jobs. `gembani setup`
starts by asking "What will this computer do?" and checks and walks through only what that needs
(`--sessions`, `--jobs` or `--both` answer without asking; with no terminal and no flag it uses the answer
remembered from last time, else both). The answer is kept beside `machine.env` and shown by `gembani status`;
run setup again with another answer to change it.

- **Sessions** (Claude reaches Factory through `gembani mcp`): `gembani setup https://<factory> --sessions` and
  nothing more once `gembani check` is green. Never `gembani work` there, and no Paneyard.
- **Jobs** (a worker): the same install line and `gembani setup https://<factory> --jobs`; once everything is
  ready setup offers `gembani work --install` (a service; `gembani work` by hand), with its own Paneyard.
- **Both** (the default): one computer doing everything; a second machine is optional.

Factory sends a run to the machine it is told at the start (the Start form's Machine, `start_run`'s `machine`), else to
your machine that runs jobs with the fewest unfinished jobs (a tie: the asking machine, then your default, then the oldest);
with none, a run is refused. The client cannot see which machine that is, so
`gembani status` says only that your runs go to a machine of yours that runs jobs. `gembani setup` ends with what this machine does now and the steps for the other one (with this server's address), and `gembani status` says which role this machine has: sessions only,
runs jobs, or both. Neither registers a machine or makes it the default.

## Try it on a fresh machine

`sandbox/` is a fresh Ubuntu 24.04 machine in Docker (Ruby, git, curl, CA certificates, timezone data, tar and
the Claude CLI and `gh`), pinned so it builds the same each time, to see what a new person sees:

```sh
sandbox/sandbox build      # WITH_CLAUDE=0 sandbox/sandbox build leaves the Claude CLI out
sandbox/sandbox fresh      # a throwaway machine, gone when you leave it
sandbox/sandbox shell      # a kept one, the container gembani-sandbox
sandbox/sandbox reset      # remove the kept one
```

Inside, install and set up as above, with `$GEMBANI_URL` (default https://factory.gembani.com; set it before
`fresh`, or before the first `shell`). Signing in there registers a real machine on that server: revoke it with
`gembani logout` before you throw it away, or on the Machines page. `gembani work --install` does not work there
(no systemd).

### Run it as a container

`sandbox/worker/` runs `gembani work` in a container under Docker Compose, with its own PostgreSQL, so jobs cannot touch the
host's processes or services. See `sandbox/worker/README.md`.

### Record it

```sh
script/record-setup            # --factory URL, --out DIR (default ./recording), --dry-run
```

This writes `recording/gembani-setup.mp4` (the full recording, its index in front so it plays while it downloads) and `.gif` (light: 10 fps, 800 px wide, still stretches cut to 2 s; `sandbox/make-gif`): a new person's first minutes, on a fresh machine with Ruby, git,
curl and tar but neither `gh` nor Claude Code. The video is the install line and one `gembani setup`, answering what
setup asks, in this order:

1. The install line (`curl -fsSL <factory>/client/install.sh | sh`), then `gembani setup <factory>`. Setup asks
   "What will this computer do?" and the video takes the default, Both. (Jobs would then be offered as a service,
   `gembani work --install`; the container has no systemd, so setup says so and asks nothing.)
2. Setup says `gh` is missing and offers `sudo apt install gh` (the machine's apt is pinned to one day of Ubuntu, so
   the same `gh` each time); the video says yes, then yes to `gh auth login` and answers gh's prompts.
   **You approve GitHub's code.**
3. Setup offers Claude Code's install line, pinned to `CLAUDE_VERSION` (set in `sandbox/Dockerfile`; the download is
   hidden, the question is not), and its sign-in. **You approve Claude's page and paste its code into the script's
   terminal.**
4. Setup signs in to Factory. **You approve its code.** Then it clones, connects Claude Code and ends with its own
   summary that everything is ready.
5. One short `claude -p` asking what Factory projects Claude sees through the gembani MCP.

It needs only Docker (on a Mac, `brew install colima docker && colima start`); vhs runs in its own image. The sign-ins
run inside setup, so the machine must be served a gembani that has the walk (`setup` asking, 2.21 or newer).

Three approvals wait for you, each up to 10 minutes, each left out of the video (it is hidden while you wait). The
script prints **WAITING FOR YOUR APPROVAL** with what to do:

- **GitHub**: open https://github.com/login/device and enter the code shown. Leaves a GitHub CLI token on the machine.
- **Claude**: open the address shown, sign in, and paste the code the page gives into the script's terminal. It is
  not echoed, and reaches the machine without going on camera or into any log. Leaves a Claude login on the machine.
  Run from a session with no terminal, the script says so and prints the one command that delivers the code
  (`docker exec -i <machine> sh -c 'umask 077; cat > /tmp/claude-login.code'`), and goes on waiting.
- **Factory**: open the address shown and approve the code. Leaves a registered machine (`fresh-machine`).

`WITH_CLAUDE=0` records without Claude at all (setup runs with `--no-claude`: no install, no sign-in, no final
`claude -p`). The script exits non-zero unless the machine ended signed in to Factory and GitHub (`gh auth status`)
and Claude. Whatever happens it then runs `gembani logout`, `gh auth logout` and `claude auth logout` on the machine and
removes it. GitHub's and Claude's tokens are only removed from that throwaway machine: to have them gone at once,
revoke GitHub under Settings > Applications > Authorized OAuth Apps > GitHub CLI, and Claude in its account settings.

To have a Paneyard agent record it and ask you for each sign-in through `request_operator`
(docs/request-operator.md), start the Factory workflow `record-setup` (`start_run` workflow `record-setup`): it needs
Docker and vhs on that machine, leaves `out.mp4` and `out.gif` in the job's `out/`, and sets `RECORD_SETUP_NO_TTY=1` so
the Claude code is always delivered by the printed `docker exec` command, never read from a terminal.

The video shows your project names and, in `status`, the load, memory and disk of the computer Docker runs on:
watch it before you publish it. `--dry-run` stops at the first code, GitHub's (after `gh` is installed on camera), with nothing to approve.

## Two instances on one computer (2.32)

The steps for a second machine on the same computer whose jobs run in boxes, from its login to taking it away again, are in
[docs/second-machine.md](docs/second-machine.md).

Everything gembani keeps is keyed by the home directory, so a second `gembani work` on the same computer and
user would share (and corrupt) the first's. A **named instance** has its own of everything:
`GEMBANI_INSTANCE=box`, or the global `--instance box` before or after the subcommand (`gembani --instance box work`;
it only sets the instance, which `work` passes on to Paneyard's agent and to its jobs). Letters, digits, `-` and `_`;
anything else is refused in words. Unset or empty is the unnamed instance: every path, name, port and unit exactly as
before, nothing moves for anyone with one machine. `login --name` is still the machine's display name; the one
`login` suggests for an instance is `<hostname>-<instance>`.

One rule for the places: the directory `gembani` or `factory` right under `~/.config`, `~/.local/share` or
`~/.local/state` becomes `gembani-<instance>` or `factory-<instance>`, beside today's. An explicit `GEMBANI_STATE`,
`GEMBANI_ENV`, `GEMBANI_REPOS`, ... still names a place and wins.

| | unnamed | instance `box` |
|---|---|---|
| login (token), role | `~/.config/gembani/machine.env`, `role` | `~/.config/gembani-box/` |
| state: `machine.json`, `work.lock`, `machine.pid`, `checks/`, `operator/` | `~/.local/state/factory/` | `~/.local/state/factory-box/` |
| bare clones and inputs | `~/.local/share/factory/repos/` | `~/.local/share/factory-box/repos/` |
| Paneyard's state (port, `paneyard.pid`, `running.json`, secret, storage, sessions, log) | `~/.local/state/gembani/paneyard/` | `~/.local/state/gembani-box/paneyard/` |
| Paneyard's workspaces | `~/.local/share/gembani/paneyard/workspaces/` | `~/.local/share/gembani-box/paneyard/workspaces/` |
| source copies, previews, checkouts, trials | `~/.local/share/gembani/{source,previews,checkouts,trials}/` | `~/.local/share/gembani-box/...` |
| service (Linux unit, macOS label, log) | `gembani-work.service`, `com.gembani.work`, `gembani-work.log` | `gembani-work-box.service`, `com.gembani.work.box`, `gembani-work-box.log` |
| Claude Code's MCP entry | `gembani` (tools `mcp__gembani__*`) | `gembani-box` (`mcp__gembani-box__*`), run as `gembani --instance box mcp` |
| boxes a provider makes: their owner | of the checks directory | of the checks directory and the instance |
| **shared** | the program and launcher (`~/.local/share/gembani/client/gembani`, `~/.local/bin/gembani`), Paneyard's `versions/` and the `runtime/` (installed once, under a lock: an instance downloads nothing again), the skill, `~/.config/factory/commands.yml` | the same |

- `gembani --instance box work --install` writes a second unit (its environment carries `GEMBANI_INSTANCE`, and the
  places named in the environment); `--uninstall` removes only that one. The service passes the `GEMBANI_` spellings
  of `STATE`, `REPOS`, `COMMANDS`, `CHECKS` as well as `FACTORY_`'s.
- **Two logins.** The server sees one machine per token: `gembani --instance box login` (or `setup`) signs the instance in
  as a machine of its own, `<hostname>-box`. Nothing on the wire carries the instance.
- Two `work` of one instance refuse, naming the state they would share. So do two that share only Paneyard's state.
  `gembani status` says which instance it is (its first line) and names the other instances it finds here, by their
  directories, each with whether its `work` holds its lock; it never opens their tokens.
- **Paneyard's slots are per instance**: each runs its own Paneyard, `GEMBANI_PANEYARD_SLOTS` (default 2) jobs at once;
  two instances run up to twice that. Each also has its own dashboard (its title says the instance); give each its own
  `GEMBANI_DASHBOARD_PORT` in its `machine.env`, a fixed one taken by the other is said in words.
- Checks run with `GEMBANI_*` removed: a `gembani` a check runs is the unnamed instance. Nothing a check runs needs the instance.
- **One program file, two instances.** `gembani update` (from either) replaces the file, then starts the other
  instances' services again, or says why not (a job queued or running in that instance's Paneyard), naming each. An
  instance whose own code is older than the file on disk moves to it by the waiting rule of a newer server version: it keeps
  calling in, says it waits (`gembani X is there (this is Y)`), and moves once nothing of its own runs. That holds when the
  agent started again first and runs the new code under an older `work`: `work` tells its agent which version it is
  (`GEMBANI_WORK_VERSION`), and the agent moves it. (An instance on 2.31 or older cannot: restart it once.)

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
| `gembani work` | Also run jobs on this machine (optional, see below) |
| `gembani work --install` / `--uninstall` | Run `work` as a login service that starts again when it ends |
| `gembani skill` | Install (or refresh) the gembani skill for Claude Code and Codex |
| `gembani version` | Print the version |

The tools `gembani mcp` answers on your machine are `source`, `preview`, `preview_list`, `preview_stop`, `preview_log`, `checkout`,
`checkout_list` and `checkout_remove`. Lab's `start_run` takes one more argument here, `factory_file`: a `factory.yml` on this machine, as it is on disk, to try the run's workflow and commands from without committing it (a copy is kept under `~/.local/share/gembani/trials` and removed by `work` after 14 days). The agent files beside it, every `factory/agents/<name>.md` in its directory except `README.md`, are read and kept with it the same way, committed or not, and sent to Lab as `workflow_from.agents: { "<name>": "<text>" }` beside the factory.yml's `text` (none sent when there are none). A file that is not UTF-8 text, or more than 100 agent files or 1,000,000 bytes in all, is refused and nothing is sent; a symlink that leaves `factory/agents` is not followed.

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

It runs the PR's (or the run's) code on your machine, as you: preview only changes you would run yourself. The services
are still read from the base branch, never from the run's commit. `project` is only needed for a run or a result that
spans several repositories. The `preview` tool takes the same targets (`run 310`, `result 512`) as `checkout`.

### Source, preview or checkout

- To **read** code: `source`, a read-only copy at the base branch.
- To **look at a web service** the project declares in `factory.yml`: `preview`, which sets it up and serves it.
- To **run** anything else (a CLI, a mobile or desktop app, a migration, a repository with no `factory.yml`), reproduce
  a bug at an exact commit, or compare two attempts: `checkout`.

`checkout` takes a PR number, a branch on origin or a commit, and makes a new copy each time under
`~/.local/share/gembani/checkouts`, detached at that commit, with no remote (nothing can be pushed from it) and the base
branch as a local branch to diff against. It runs nothing: your agent reads the repository's guide files and runs it
with what is installed here. That is unmerged code running as you, so look before you let it reach outside the copy (a
shared database, containers, ports). The copy is throwaway: a fix goes back through a workflow run, and what you see
there is not a check's result. Copies stay until you remove them.

#### A run or a result

Most work here is not a PR. `checkout` (command and tool, `target`) also takes what Factory calls it, on any machine
signed in to the server, with or without `work`:

```sh
gembani checkout run 310          # the run's result as a whole
gembani checkout run 310 make     # one step's result
gembani checkout result 512       # that result, always at the same commit
```

The server is asked (as you, with this machine's token) which commit that is; the code comes from GitHub with your own
git access. Exactly the recorded commit is checked out, never a branch head or a newer result. The answer and the
copy's record say the run, the result id and the commit; for `run N`, that is the result it was at that moment, so ask
again by result id. A result across several repositories gets a copy of each. No copy is made, and the reason is
said, when the run has no such result, its result is not complete yet, a commit cannot be fetched from GitHub, or the
server does not show you the run.

A commit that is not on GitHub yet (work is often unpublished) is asked for: the client posts to the Factory server
(`POST /machine/results/:id/push`), which has the machine that holds it push it to a `lab/pr-*` branch (`work` on that
machine does this, as for any push the server asks for: never forced, never the base). Nothing is pushed from the
machine you check out on. It waits 45 seconds (`GEMBANI_PUSH_WAIT`), then fetches the branch and checks out exactly
the recorded commit, not the branch's head. Not there in time, it says whom it waits on and stops; run it again to ask
again. No copy is made, and why is said, when the server says it cannot be pushed, or is an older one that cannot yet
be asked.

The server has no look up by result id: `result <id>` searches the runs it lists to you (what is open, the last two
weeks, and a year of finished work), and it lists only the newest result of each name in a run. A result that a newer
one replaced (a `make` that passed again after a fix) therefore cannot be asked for by id, and is refused. A list the server
fails to give for a project is left out of the search, and the refusal names it.

Using Factory from Claude does not need `work`. To run jobs, `work` needs the same runtime gembani runs on (nothing of the Factory
server's source, gems or Rails), git (the agent's own clones and checks; it
pushes with your git credentials), curl and tar (to install gembani's own Paneyard the first time; its Ruby runtime is the one gembani already runs on, not downloaded again), timezone data for that Paneyard
(`/usr/share/zoneinfo`; on a minimal server or container, `sudo apt install tzdata`), and the coding
agents the jobs run (`claude`, `codex`) on the PATH; `gh` signed in is reported to the server where it is.

### Running jobs: 2.12, the files of the results a job or a check takes

A result of a run is commits and files (what a command left in `$FACTORY_OUT`, what a job left as artifacts). Files
went up from a machine already (`POST /machine/artifacts`, `POST /machine/check_artifacts`); from 2.12 the machine
agent also brings them down, for a later job or check that takes the result. This is the wire, as the server must
speak it:

- **The capability.** The agent reports `capabilities.input_files: true` (in its `machine` event). The server sends
  `files` only to a machine that says so; an older agent ignores the key.
- **What the server sends.** `queue_job`'s `arguments.inputs` (`key`, `checkouts`) may also hold `files`, and
  `run_check`'s `arguments` may hold `inputs` with `key` and `files` (a check's `checkouts` are not read). `key` is the
  run's, `run-<number>`, for both. `files` is a list, one entry per result taken, plain data and never a command:

  ```json
  { "result": 512, "directory": "make-512",
    "files": [ { "path": "notes/a.txt", "bytes": 4, "sha256": "<64 lowercase hex>" } ] }
  ```

  `result` is a positive integer, `bytes` a non-negative integer, `directory` one path segment the server chose.
- **What the agent asks.** For each file, `GET /machine/results/<result>/files?path=<path>` (the path URL-encoded as
  a form value) with `Authorization: Bearer <the machine's token>`, as its other calls. The answer is `200` with the
  file's bytes as the body and `X-Sha256`; anything else is a refusal, whose JSON `error` is passed on in the agent's
  words. A server that does not answer (or answers 5xx) is asked 3 times.
- **Where they go.** `<inputs directory>/<directory>/<path>`, where the inputs directory is the run's own
  (`<repos>/inputs/<key>`, beside any checkouts). `directory` and every `path` are checked before anything is
  fetched: relative, no empty, `.` or `..` segment; one that fails is refused, not cleaned up. Nothing is written
  through a symlink. A file is written to `<its place>.partial`, a piece at a time, and moved into place only when its
  size and SHA-256 are what `files` said (what is verified is what was written, not the `X-Sha256` header); it is
  made read-only (`0444`). A file already there with that size and SHA-256 is not fetched again.
- **How the job or check is told.** A job: `{{LAB_INPUTS}}` in its instructions is replaced with the inputs
  directory, whether the inputs hold checkouts, files or both. A check: its command is given `$FACTORY_IN`, the inputs
  directory, beside `$FACTORY_OUT`, and only when the check has `inputs`.
- **All or nothing.** If any file cannot be fetched or does not match, nothing is queued or run: the command's
  `command_result` is `"ok": false, "class": "refused"`, as for any job or check that could not start, and its
  `error` names the file and why, for example `result 512's file b.txt is not what was said: its SHA-256 is ..., not
  ...`, `result 512's file d.txt could not be fetched: <the server's error>`, or `result 512's file "../x" is not a
  relative path inside the inputs (no empty, . or .. segment)`. Files that were verified before the one that failed
  stay in the inputs directory.
- **How long it is kept.** As an inputs directory with checkouts: the agent makes it and does not remove it.

### Running jobs: 2.8, the machine agent is gembani's own

`gembani work` runs gembani's own Paneyard and gembani's own machine agent, each started again when it ends.
Nothing of Lab is needed: `GEMBANI_LAB` (or `FACTORY_LAB`) is ignored, and `work` says so once as it starts.
The agent keeps the state, clones and checks it kept as Lab's `bin/machine` (`~/.local/state/factory/machine.json`,
`~/.local/share/factory/repos`, `~/.local/state/factory/checks`), so runs it was following are followed to the end.

- **The process.** The agent is `<ruby> <path>/gembani machine`, a child of `gembani work`; there is no
  `ruby .../bin/machine` any more. `~/.local/state/factory/machine.pid` names the agent running now: written as
  it starts (and again each time it is started again), removed as it is stopped. With `--own-paneyard` there is
  no Paneyard to supervise, and the agent runs in the `gembani work` process itself, which the pid file names.
- **One `work` on a machine.** A second `gembani work` refuses to start while one runs (two would share the
  machine's state and stop each other's Paneyard). The lock is `~/.local/state/factory/work.lock`, holding the pid
  of the `work` that has it; it is let go when that process ends, however it ends.
- **Stopping.** TERM (or ctrl-c) stops the machine agent first, then Paneyard; the agent sessions it started, and
  checks that are running, go on.
- **Locale.** With no locale in the environment (`LANG`, `LC_ALL` and `LC_CTYPE` all unset), `work` sets
  `LANG=C.UTF-8` (`en_US.UTF-8` on macOS) for Paneyard, the agent and every job, and says so.
- **The service** (`work --install`) starts the same `gembani work`; it passes on no Lab setting.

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
  version runs and whether it answers; `update` moves gembani and its Paneyard together, and (2.13) leaves the Paneyard running while a job is queued or
  running in it, saying so: the restart then waits for you (`update` again, or restart `work`, once they ended).
  (2.34) Every job the machine agent queues there asks for a session with only what it needs to report (`report_idle`, `job_finished`, the permission prompt:
  no queueing, listing or reading of jobs, no messages to other sessions) and `request_operator` as its only extra MCP server, whatever the server sent in
  the job's `queue_arguments`: the server cannot ask for more. A machine on another Paneyard (`--own-paneyard`) is unchanged: its jobs are queued with the arguments the server sent.
  (2.34) A job queued with `lab_tools: true` also gets `lab_tools`, this machine's own `gembani mcp --job` (its settings, so the same server and token a person's session uses), told the job's key
  by Paneyard (`PANEYARD_CLIENT_KEY`) and sending it as `X-Gembani-Job` with every request to the server's `/mcp`; it has none of the local tools (`source`, `preview*`, `checkout*`). The machine reports the
  capability `lab_tools` only on its own Paneyard; elsewhere such a job is refused, nothing queued. See wire/README.md.
  (2.15) `work` moves to a newer gembani by itself: once a minute it asks for the version the program it was started as would run now (an installed copy: the
  server's `/client/gembani`; Lab's `bin/gembani`: what it runs after fetching), and once found it takes no new work, waits until no job or check it started runs
  and no job is queued or running in gembani's own Paneyard (which the move restarts, as `update` waits for),
  then replaces the file (installed copy) and starts `work` again in the same process (same pid, lock, pid file; Paneyard's runs are followed as after any restart).
  Capabilities say `gembani.version` and, while waiting, `gembani.moving_to`. (2.31) While it waits it keeps calling in every turn, and the call says `waits` (the version, and how many jobs and checks it still follows),
  so a cancel, an answer or a stop that ends what it waits for still reaches it; the server hands it no new job or check, and the agent leaves one an older server hands it queued (wire/README.md).
- **A check's whole output** (2.16). Whenever a check ends (passed, failed, stopped, or one that serves), the machine uploads its whole log, streamed from disk, to
  `POST /machine/check_artifacts` at the reserved path `.gembani/check-output.log` (with `X-Sha256`), before the `check` event. The event keeps its 4,000-character
  `log` and adds `output_file: {path, bytes, sha256}` (absent if the upload failed, which is said in the machine's log); `files` still counts only $FACTORY_OUT's.
  Capabilities say `check_output: true`.
- **A run's files commit, made by the agent** (2.18). `queue_job`'s `arguments` may hold `files_commit` beside `base_commit`:
  `{parent, files: {path => text}, message, date, author: {name, email}}`, where `base_commit` is the hash of that commit. The agent makes it in its own
  clone with no working tree (the parent's tree plus the files; author and committer both the `author`, at `date`, an ISO 8601 time), and only if its hash
  is `base_commit` does it go on, the workspace then starting from it as from any base commit. A different hash is refused saying both; a path that is
  not inside the repository (absolute, `..`, `.git`) or a file that is not text is refused; nothing is queued. The result adds `files_commit` (the hash).
  Capabilities say `files_commit: true`.
- **A job across several repositories** (2.19). `queue_job`'s `arguments` may hold `repositories` beside `repository`, `base_commit` and `queue_arguments`:
  `[{name, base_branch, base_commit}]`, every repository of the project, the primary first (it is `repository` at `base_commit`; `queue_arguments.baseBranch`
  is then the map `{name => branch}` Paneyard takes, passed on as given and refused if it disagrees). With gembani's own Paneyard the agent makes a checkout of each
  under its workspaces directory (from its clone of each), puts each base branch at its base commit (forward only) and registers the workspace with all of them
  (`register_workspace`, then `addTo` for the others). All of them or nothing: one it cannot prepare is a refusal that names it, and no checkout, branch, workspace
  or run is left. The result adds `repositories: [names]`. The `job` event passes on Paneyard's `handoff.candidates: [{name, branch, commit}]`. `push_branch` and
  `add_to_branch` take any repository of the job's workspace as `repository` (the commit is brought from that repository's checkout; every branch rule holds per repository),
  and `run_check` may name `beside: [{repository, commit}]`: a scratch clone of each at exactly that commit at `../<name>` from the code, gone when the check ends (2.27: they, and the code, keep origin's branches as `refs/remotes/origin/*`, so a check can tell whether a commit is on its base).
  A repository or commit the machine lacks is a refusal naming it. Capabilities say `repository_sets: true`; see `wire/README.md`.
- **Pins held to what is beside** (2.23). gembani's `factory.yml` says `cross_checks: [ tests ]`, so `tests` also runs in a set's check with the other
  repositories at `../<name>`. There `test/integration/paneyard_pin_test.rb` holds `PANEYARD_COMMIT` to `../paneyard`'s HEAD when that is the set's own commit, on no base branch of its origin (failing with both commits and what to set)
  and to a branch of Paneyard where a clone with branches can be seen; with nothing beside, or a Paneyard that is on its base (the set did not change paneyard), it passes saying it was not checked. `wire/cases/queue_job/repositories_three_job_carries_candidates.yml` is a job of three repositories.
- **A person's PRs, with the machine's own `gh` login** (2.17). Four more operations the server may name, each given plain data; the agent runs `gh` once,
  as the login `gh` is signed in as on that machine, against `-R owner/name`, from no checkout (the root directory), with `GH_PROMPT_DISABLED=1`. It never tries
  a write again and never forces anything (no `--admin`, `--auto`, squash, rebase or branch deletion). Each answers as any operation does, in its `command_result`
  event (`{key, ok: true, result}`, or `{key, ok: false, class: "refused", error}`; `class: "no_answer"` when a write did not end in 120 seconds, so it may have happened):
  - `open_pr` `{repository, head, base, title, body, draft}`: `head` a `lab/pr-*` branch only and never `base`; `draft` false (true adds `--draft`). It asks
    `gh pr list -R <repository> --head <head> --state open --json ...` and answers with a PR already open for that head, else runs
    `gh pr create -R <repository> --head <head> --base <base> --title <title> --body <body>`. Result: `{number, url, opened, base, draft}`; `opened` is false
    for one already open, whose own `base` and `draft` are said.
  - `ready_pr` `{repository, number}`: `gh pr ready <number> -R <repository>`. Result: `{number, url, ready: true}`.
  - `retarget_pr` `{repository, number, base}`: `gh pr edit <number> -R <repository> --base <base>`, only when it is open against another base. Result:
    `{number, url, base, retargeted}`; `retargeted` is false when it was against that base already; one that is not open is refused.
  - `edit_pr` (2.24, capability `edit_pr: true`) `{repository, number, head, body}`: replaces the whole description of a `lab/pr-*` PR, only while it is at `head`
    (the full commit), with `gh pr edit <number> -R <repository> --body-file <tmpfile>`; nothing else of the PR changes. Result: `{number, url, edited: true}`; see `wire/README.md`.
  - `close_pr` (2.25, capability `close_pr: true`) `{repository, number, head, comment}`: closes a `lab/pr-*` PR, only while it is at `head` (the full commit), posting `comment`
    (plain text) first: `gh pr close <number> -R <repository> --comment <comment>`; the branch is never deleted. A merged PR is refused; one already closed is answered, nothing run.
    Result: `{number, url, closed: true, state: "CLOSED"}`, with `already: true` when it was closed before; see `wire/README.md`.
  - `merge_pr` `{repository, number, head}`: `head` the full commit. `gh pr merge <number> -R <repository> --merge --match-head-commit <head>`. Refused, with
    nothing run, when the PR's head is another commit (`the head has moved: #7 is at <commit>, not <head>; nothing was merged`), and by GitHub when it moves
    under it. Result: `{number, url, merged: true, merge_commit}`, with `already: true` when it was merged at that head before (nothing is merged twice);
    `merge_commit` is null if GitHub could not be read after the merge.

  `repository` is `owner/name`, `number` a positive integer. Before each write it reads the PR (`gh pr view <number> -R <repository> --json ...`), for its URL
  and state. What GitHub refuses is the `error`, in its words after the command: `gh pr merge: <what gh said>`. Capabilities say `pull_requests: true` and
  `gh.login` (`gh api user --jq .login`, read each time capabilities are; null when `gh` is not signed in or GitHub does not say). Whether that login is the
  person's own is the server's check: the agent only reports it.
- **A check in a box** (2.28, not yet generally available). A command in `factory.yml` may name an environment, and its check then runs in a box a provider makes for it
  instead of on the machine, next to others that do not share it:

  ```yaml
  environments:
    rails:
      image: factory/environments/rails.Dockerfile   # a Dockerfile of the repository, read where factory.yml is read (origin's base branch, or a trial's source)
      with: [ postgres:16 ]                          # images that run beside it, reached from it by their names (postgres)
      cpus: 8
      memory: 16                                     # GB
      shards: 8                                      # optional, 1 by default: the check's command runs in this many boxes at once
      prepare: bundle install                        # run once in a new box, after the image is up and `with` answers, before the commit's source is in it
      prepare_from: [ Gemfile, Gemfile.lock ]        # the files it may read (at the check's commit): the only ones of the repository in the box then
  commands:
    tests: { run: bin/rails test, environment: rails }
    deploy: bin/deploy                               # a string, as ever: no environment, runs on the machine
  ```

  **`prepare`** (a command, a string like `run`) is what a box needs done that does not depend on the commit under test: `bundle install` from the Gemfile.lock, warming caches. It runs in a
  new box with the files `prepare_from` names (paths of the repository, read at the check's commit) and nothing else of the repository, before the source is put in and before any credential is on the box (the registry login is gone before anything of the
  project runs); the check's command then no longer does it. Its output is the start of the check's log. A prepare that fails ends the check ("prepare failed: its exit status was N", with its output), keeps nothing and lets the box go: it is the
  environment's problem, the check's command never ran. The key of a prepared state is a digest of the image's Dockerfile and build context, the `with:` images, `prepare`, the content of the `prepare_from` files, `cpus`, `memory` and the provider's name.
  A provider that can keep a prepared state (the optional `keep(spec, box)` of `Provider`; `make` then starts a new box for the same key from it) reuses it, so `prepare` is not run again: the `docker` provider commits the prepared container as a local image
  `gembani-prepared:<key>` (the newest 3 of an environment are kept); a plug-in's provider says whether it keeps one (gembani-cloud's keep none, running `prepare` in each new box; a box kept idle for the same key is reused as before). The `check` event is unchanged: `ready_seconds` includes the prepare.

  A command is a string or a map with `run` and `environment`. An environment the file does not declare, a key it does not know or a missing Dockerfile refuses that check in plain
  words, and nothing is started. The file names no provider, price, token or host: the machine does. It is only for a machine that switches it on, `GEMBANI_ENVIRONMENTS=docker` in
  `machine.env` (off by default; `GEMBANI_ENVIRONMENTS_IDLE` seconds a box is kept for the next check of the same environment, 300; `GEMBANI_ENVIRONMENTS_MOST` boxes at once, 2: more
  checks wait their turn). Then, and while Docker answers, the machine reports the capability `environments` (`{provider: "docker"}`); on any other machine a `run_check` for such a
  command is refused, saying how to switch it on, and never runs on the machine itself. A command with no environment runs as before everywhere.

  **`GEMBANI_ENVIRONMENTS=plugin`** gives the boxes to a provider that is a program of its own: `GEMBANI_ENVIRONMENTS_PLUGIN` is its path (an executable file
  on this machine). gembani starts it once, the way git runs a credential helper, as a child in a process group of its own, and speaks JSON lines with it over its stdin and
  stdout: it asks the program for boxes and for what each box does, and the program answers; everything above the provider (what factory.yml says, the queue of boxes, a check
  in a box, its shards, the `check` event) is gembani's as for `docker`. The program is given this machine's `GEMBANI_` settings from `machine.env` in its environment
  (where gembani's own environment does not set them already; a setting whose name ends in `TOKEN` only from `machine.env`, never one gembani inherited), and never the
  machine's own `GEMBANI_URL` and `GEMBANI_TOKEN`. The capability and each check's event say the name the program gives its provider. A program that ends is started again at the
  next ask (at most once every 10 s), what it was doing fails in plain words, and what it had made is swept by the next one; `gembani work` stopping asks it to stop. The protocol,
  precisely enough to write a provider, is [docs/environment-plugins.md](docs/environment-plugins.md).

  Providers that make boxes in a cloud account are such programs, kept out of gembani: **gembani-cloud** (a private repository) holds the DigitalOcean providers that were
  gembani's own up to 2.29 (`microvm`, DigitalOcean MicroVMs; `digitalocean`, droplets running Docker over ssh; the registry cache), unchanged. A machine runs them with
  `GEMBANI_ENVIRONMENTS=plugin`, `GEMBANI_ENVIRONMENTS_PLUGIN=<path of gembani-cloud's bin/gembani-cloud>` and `GEMBANI_CLOUD_PROVIDER=microvm` (or `digitalocean`), the
  `GEMBANI_DIGITALOCEAN_*` and `GEMBANI_MICROVM_*` settings as they were; its README says each. A `machine.env` that still says `GEMBANI_ENVIRONMENTS=microvm` or
  `digitalocean` is told so in the machine's log, naming those settings, and environments stay off (a check that names one is refused) until it says `plugin`: nothing falls back to another provider.

  The boundary is `MachineRole::Environments::Provider` and `Box`: make a box for an environment (the image built or reused, keyed by the Dockerfile's SHA-256; started, answering),
  `start_check` (its `with` images beside it, one network of the check's own), `put` the scratch clones and `$FACTORY_IN` in, `run` the command (`$FACTORY_OUT`, the exit code and the
  timeout as on the machine), `fetch` `$FACTORY_OUT` back, `end_check`, `destroy`. Everything above it is the same for every provider; `docker` is built in, and `Plugin` is any
  provider a program of its own answers for (above). The
  `docker` provider runs a container per box (cpus and memory as limits), publishes nothing, shares no host PID namespace, docker socket or directory, and builds an image from the
  Dockerfile alone (no build context). Its containers and networks are named `gembani-box-`, `gembani-with-`, `gembani-net-`, `gembani-idle-` and labelled
  `io.gembani.machine=<owner>`; they are removed when let go, when `gembani work` stops and when it starts and finds some of its own, and nothing else (no other container, network or
  image) is touched. A `with` image gets `POSTGRES_HOST_AUTH_METHOD=trust` (its network is the check's own and nothing is published). The `check` event, and what `started` answers,
  say `environment: {name, provider}`, and the event also `box` and `ready_seconds` (the box made or found kept, and the check's own place up); see `wire/README.md`.

  **Shards.** An environment that says `shards: N` (a whole number, 1 by default) runs a command that names it in N boxes at once, each made from the same image (and, on
  a provider that keeps a prepared state, from the same one), each given the check's source at its commit, `FACTORY_SHARD` (1..N), `FACTORY_SHARDS` (N) and an `$FACTORY_OUT` of
  its own. The project says how many boxes and how to split its work (the command reads the two variables); the machine starts them, feeds them and gathers them. The check
  passes only when every shard exits 0 (otherwise it ends with the first failed shard's code, 124 if that one took too long). A shard that fails does not stop the others:
  the report wants every failure. Each shard's `$FACTORY_OUT` comes back under `$FACTORY_OUT/shard-<i>/`; the whole log uploaded is every shard's output, each block headed
  `== shard <i> of <N>: passed|failed, exit status <c> ... ==`, the failed ones first; the `check` event's `environment` adds `boxes: [{box, ready_seconds}]`, one per shard.
  Stopping the check stops every shard. A box that is lost (cannot be made, or goes while the check is in it) ends the check, as it does for one box: the other shards are stopped, the
  log says which box, and the check fails with exit status 2. `shards` more than the provider allows at once (`docker` 32; a plug-in's provider says its own `shards_most`) refuses
  the check in plain words. On `docker`, boxes are this machine's own, so no more than `GEMBANI_ENVIRONMENTS_MOST` shards run at once and the rest follow; another provider runs
  every shard at once (in waves, where it says how many boxes it runs at once). Nothing about shards is in `run_check` or `started`.
- **The skill** (2.5). The server serves a skill at `/client/skills/gembani`: how an agent works with Factory.
  `setup` and `skill` install it for Claude Code, and for Codex where Codex is; `update` refreshes it. A copy
  you changed or made is left as it is. The skill's text is in the Factory server's repository (Lab), not in this one.

## What this machine is running (2.6)

On a machine with [Paneyard](https://github.com/nicholasjstock/paneyard), `gembani status` and `gembani dashboard`
show what it is doing:

- first, **Needs you**: what waits on you, as Factory lists it (a merge or another ask, a run that waits for a yes
  past the event budget, ...) this machine's jobs whose agent waits for an answer and its interactive jobs that wait
  for you to end them, each with what it waits for, its age where Factory gives one, and its page. The dashboard's
  tab title starts with their count
- then, **Stopped**: the runs that stopped by themselves (Factory's "stopped" badge, as its Runs page lists them), each
  with why and its page, under a heading of its own with its own count; it is not counted in Needs you
- jobs running: workspace, title, driver and model, for how long, in one line what its agent is doing now (the
  command it runs, the file it edits or reads: from Paneyard's structured session events, the latest tool call or
  message), where its agent runs when that is a box (`in box <id>`), and the last few steps (`status`). On the dashboard each is one
  compact row that opens in place to the agent viewer (below). A job that
  ended itself (`job_finished`) says it is finishing, with the commit it hands over, and after a minute that Paneyard
  has not closed it yet
- under them (or in their place), what waits, each with why in plain words: a queued job (another job first, no free
  slot), a job in Factory's execution queue (no fresh usage reading, the pool full, a window used up or a spending
  limit, with when the next can start where Factory says) and a run held until another run's result, each with its
  page. With neither, "Nothing running and nothing waiting."
- slots in use, the 5-hour and weekly subscription windows, and Factory's budget pools
- load, memory, disk, and the worktrees each repository has, with how many no live job is using
- what finished lately: outcome, how long it took, what it cost; on the dashboard each finished job opens to the same viewer, for its ended session

The machine agent also tells Lab, with each check-in (2.27, capability `host_load`), its CPUs, its 1, 5 and 15 minute load averages, its memory (total, available) and its swap (total, used), in bytes: read from /proc on Linux, from sysctl and vm_stat on macOS. What it cannot read is left out, never guessed.

A machine that switched environments on also tells Lab what its provider holds, with each check-in (2.30, capability `environment_status`, optional: only when the provider answers the status question; the built-in `docker` provider does). The key is `environment_status` (not `environments`, which is the capability that says a provider runs here; this is a reading of it, as `host` is of `host_load`): `provider`; `boxes` (`id`, `environment`, `state` of making, ready, running or stopping, `since`, `cpus`, `memory` in GB, and `for`: the key of the check running in it, `idle` while kept for the next check, or `checkpoint`); `capacity` (`cpus` and `boxes`, each `in_use` and `limit`) where the provider knows it; `counts` since the agent started (`made`, `reused` from a kept prepared state, `failed`, `lost`, `swept`, `rate_refused`); `last_error` (`message` in one line, `at`); `ready_seconds` of the last few boxes; and `age`, the seconds since it was read. The agent asks at its own pace (every 15 seconds at most, in a thread of its own, so a slow or failing provider never holds a check or the call in): it sends the last reading with its age, and nothing once that is older than two minutes. gembani keeps only those keys, cuts the words, and never asks for a token, a credential or a file's content.

`status` prints it once (`--lines N` of each job's latest steps, 3 by default). `dashboard` serves the same as a page that
updates itself, until ctrl-c. It listens on 127.0.0.1 only, and its address carries a key made for that run: use
the address the command prints.

### Session view: the server reads one job's events (2.36)

**On by default.** A machine that runs jobs announces the optional capability `session_view`; the server may then send it the command `read_session` for a job it
started here, and the machine answers with one page of that job's structured events (Paneyard's `eventsFrom`), with secrets removed. The person on the machine turns
it off with one command and one setting, and `gembani status` shows which it is:

```
gembani session-view          # says: "Session view: on (the default). ..."
gembani session-view off      # GEMBANI_SESSION_VIEW=off in machine.env; `on` turns it back on
```

Off, the capability is not announced (within a turn of the change, no restart), and a `read_session` that arrives anyway is refused with the reason. The operator who
installs this is asked to confirm the default.

What is read: only a job this machine started for the server (its key, the `launch` of the `queue_job`, is remembered here, so a job that has ended and is no longer
followed can still be read while Paneyard keeps its session record); a run id, a session or a pane of the person's own Paneyard is not a key and is refused.
One page is at most **256 KB** (`262144` bytes of JSON); a bigger one is cut **at an event boundary** and `next` says where to go on (one event alone over the bound has its
long texts cut, with the size said). It is uploaded as a file checked by SHA-256 (the way job artifacts are), and the answer names it. Asking again changes nothing
and answers the same page (the agent says its first answer again and reads nothing). Fields and the reasons for a refusal are in `wire/README.md`.

**Redaction.** Before anything is sent, one function (`SessionView::Redaction`) replaces with `[redacted]`, wherever it is in an event (its text, a tool call's input, a
result): every value the machine knows to be secret (its own token for the server; the values of settings and environment variables whose names say secret, such as
`GEMBANI_CLAUDE_TOKEN`; the token `gh` holds; an operator's secret it delivered to a job's file, for as long as the process runs) and the well-known credential shapes
(private key blocks, `Authorization:` headers and `Bearer` tokens, common token prefixes such as `ghp_`, `github_pat_`, `sk-ant-`, `AKIA`, `xox`, JWTs, and `NAME=value` where
the name says token or secret). **What it cannot catch:** a secret the machine never knew that matches no shape (a password a person typed into a prompt, a key
printed in some private format), a known secret that Paneyard cut in the middle (a clip that leaves half of it), and one that was transformed (encoded, split over two
events). A job's agent can still print what it can read: the person should not leave session view on for work whose agent handles secrets the machine does not hold. A secret an
operator delivered is forgotten when the process restarts, so a restart forgets to redact it (the shapes still apply).

While a person is watching (a `read_session` was answered in the last 30 seconds) the agent calls in every 0.5 s instead of every 2 s, so the next page is held
by the server in about half a second; idle, a first page takes up to the 2 s pause. The answer goes up as soon as it is made, before the turn's look at the jobs
the machine follows, so a slow Paneyard call for another job does not hold it back. A turn answers at most 6 reads, at the same time (a turn waits for the slowest, not for
each: Paneyard is asked with a 5 s wait), at most one per job; the rest are handed out again and answered the next turn.

### The agent viewer (2.35)

A session is shown by **one viewer**, plain browser JavaScript and CSS with no build and no dependency, kept in `bin/gembani` as one block
between the marker comments `# ==== AGENT VIEW BEGIN ====` and `# ==== AGENT VIEW END ====`: `AgentView::VIEW_VERSION`, `AgentView::SCRIPT` and
`AgentView::STYLE` (two heredocs, not indented, so their bytes in the file are the script and the style). The block is self-contained Ruby: a program
that holds this file's text (for instance from a git object) cuts the lines between the markers, evals them alone and serves the same script
and style; a test holds it to that, and to naming nothing of the dashboard (no route, key or global). The dashboard uses it, and a server's page can.

The script defines one global. **`AgentView.mount(element, options)`** fills `element` and returns a `view`:

| option | |
| --- | --- |
| `eventsUrl` (required) | a URL that answers Paneyard's `get_run` `events` shape for `from=<n>` (the viewer adds the query) |
| `rawUrl` | a link to the raw transcript (new tab); none, no link |
| `headers` | request headers for each read (default none) |
| `interval` | ms between reads while active, visible and not ended (default 3000; 0: only when asked) |
| `active` | reads at all (default true) |
| `label` | a line under the head, for example where the session ran |
| `fetch` | a function with `fetch`'s signature (default the page's) |

`view.refresh()` reads now, `view.setActive(on)` starts or stops reading, `view.destroy()` stops for good and empties the element, `view.state()` says
`{ status, next, events }` (`loading`, `empty`, `unavailable`, `error`, `running`, `ended`). A view that is not active, or on a hidden page, makes no request.

It expects JSON `{ "schema": 1, "from": n, "next": m, "events": [...], "exited": bool, "source": string|null, "reason": string }`, each event
`{ "seq", "at", "kind" }` with its kind's fields as Paneyard's `docs/session-events.md` gives them (`message`, `thinking`, `input`, `tool_call`
`{id, name, input}`, `tool_result` `{id, ok, text, code}`, `status` `{state: launch|session|turn_end|exit ...}`, `note`, and `clipped` for a field Paneyard cut). It pages by
`next` until a read has no events; `exited: true` ends it; `source: null` with a `reason` and no events says "Not available: <reason>"; a body
with an `error` says it could not read. It shows the agent's messages as readable text in order, what the session was told apart from them, a run of
consecutive tool calls and results as one folded line (`12 tool calls: read 5 files, ran 3 commands, ...`) that opens to each call (a short phrase, its input,
its result paired by id, long results clipped with their size said), failed calls without opening, status events as thin markers with their times, and a link to the raw
transcript. Everything is set as text, never as markup; it works with the keyboard (`details`/`summary` and buttons) and in a narrow column.

On the dashboard a running or finished job's row opens the viewer in place. Its routes, each needing the key like `/data`: `/events?run=ID&from=N` answers
Paneyard's events for a running **or lately finished** run as they are (one `get_run`, at most 500 events; the viewer pages), and `/raw?run=ID&from=N` its rendered transcript lines
cleaned (`{from, next, lines, exited}`; `&format=text` as plain text, up to 20 pages, which is what the viewer's raw link opens). Events are asked for
only by a viewer that is open on a visible page, and the server keeps nothing of them. The one thing kept per running job is its doing line, read from the
latest events (`eventsFrom` -12) at most every 10 seconds (`GEMBANI_DASHBOARD_DETAIL_SECONDS`), one entry per running job, gone with it. With 12 running and 10 finished jobs the first poll is
18 calls to Paneyard (the lists, the subscription and runners once, 12 for the jobs) and a later one 2, before 42 and 26 with the page's 12 open logs; an open viewer adds one call per page of 500 events.
The transcript reads are Paneyard's `eventsFrom` and `transcriptFrom` (Paneyard at or after the commit `PANEYARD_COMMIT` names).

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
Factory started also gets its Factory run, piece and links, and the budget pools and held jobs are added. When
Factory cannot be reached, or you are not signed in, Paneyard's side is shown alone, and says so. Nothing of
Factory's is sent to Paneyard. Workflows, PRs and decisions stay in Factory. Jobs on other machines are only counted.

Not shown: a terminal for a herdr job (Paneyard gives a log for process jobs only), which budget pool is this
machine's (every pool Factory shows you is listed), and the Factory run of an older job or one acting on a PR (its job
page is linked instead).

### Smoke test of checkout, with a real agent (spends tokens)

```sh
script/smoke_checkout                  # --model NAME (haiku), --budget USD (0.50), --timeout SECONDS (300)
```

Only a person runs it: `tests` and nothing else automatic does, and it says first that it spends tokens. It needs
Claude Code on the PATH, signed in (your own sign-in, or `ANTHROPIC_API_KEY`), Ruby and git, and no Factory server.
It makes a throwaway project with a change on a branch, and starts a headless agent with `gembani mcp` to take a
checkout and run it. It passes only if the agent called `checkout`, a copy was made at the branch's commit, the changed
program ran in that copy, and the agent's answer has the code the program prints (100,000 rounds of SHA-256 over a
random salt, so reading does not give it). The agent's word that it worked counts for nothing.

**Cost:** an estimate, not yet measured: a few US cents with the default `haiku`, more with a larger `--model`. Claude
Code stops at `--budget` (50 cents unless you say). Each run ends by saying what it spent, as Claude Code counts it;
on a subscription that is the equivalent price, taken from your usage limits.

The agent gets gembani's `checkout` and `checkout_list`, reading inside its throwaway folders, and `cd` and `ruby` in
the shell (which is still code running as you); your settings, hooks, `CLAUDE.md` and other MCP servers are not loaded.
A sign-in that comes from your settings file (`apiKeyHelper`) is therefore not seen. Afterwards it removes the
checkouts, temporary files, processes and what Claude Code kept for that folder, also when it fails or you press
ctrl-c. Claude Code's own general bookkeeping under `~/.claude` (and backups of `~/.claude.json`) stays.

### Smoke test of checkout from a machine without the work, with real GitHub (spends tokens, writes a branch)

```sh
script/smoke_checkout_push --github owner/name   # --model, --budget, --timeout, --claude as above
```

Only a person runs it: `tests` and nothing else automatic does. `--github` names a repository you can push to and is
required; a small scratch one is best (it is cloned three times, and its CI may run on the new branch). Before
anything it says that it spends tokens and writes a branch to GitHub.

It makes two machines on this one, each with its own HOME, gembani directories, token and clones. Of your git settings
each gets only those for reaching GitHub (credential helpers, `url.*`, `http.*`, `core.sshCommand`); `gh`'s sign-in and
your SSH keys are used where those point to them. Machine A commits a new change and does not push it; machine B's
clone does not have it. Both facts, and that GitHub does not have it, are checked first. A runs gembani's real machine
agent (`gembani machine`). On B a headless agent, told only a result id, uses `checkout`, which asks for the push
(`POST /machine/results/:id/push`); A's agent pushes, and B fetches that commit from GitHub and runs it.

**The Factory server is a stand-in inside the script** (as is A's Paneyard, which only says where A's repository is):
a pass says nothing about the real Factory server's side of that endpoint.

It passes only if the commit was not on GitHub before and is after, A's agent said it pushed, B's copy of the result
is at exactly that commit, the changed program ran in that copy, and the agent's answer has the code it prints.

The only thing written to GitHub is a new branch `lab/pr-smoke-<time>-<random>`: never forced, never the default
branch, no PR. It is deleted afterwards, also when the test fails or you press ctrl-c, if it is still at the test's
commit; when it cannot be, the run says `LEFT BEHIND` and how to delete it. A script killed outright (`kill -9`, power
loss) cleans up nothing: delete any `lab/pr-smoke-*` branch yourself. GitHub may keep the unreferenced commit (a tiny
program and a random string) for a while after.

**Cost:** an estimate, not yet measured: a few US cents with the default `haiku`, capped by `--budget` (50 cents). Each
run ends by saying what it spent. The agent has the same tools and limits as in the test above; B's gembani has its own
HOME, but the agent itself and its shell run as you.

## Advanced: the worker on another server

Skip this unless jobs should run on a different machine from the server: say, the Factory server on one and
`gembani work` on another that stays on.

### What runs where

| Machine | What it runs | What it needs to reach |
| --- | --- | --- |
| Server | The Factory server (from its own repository, Lab; installing it is not covered here) | GitHub |
| Worker | `gembani work`: the machine agent, gembani's own Paneyard, the coding agents and the checks | The server, and GitHub |
| Where you sit | A browser; with gembani set up, also Claude Code. It need not run `work`, and may be the worker itself | The server, and GitHub for `checkout` |

The worker always calls the server; the server never calls the worker. So the worker needs no open port, public
address or inbound SSH, but the server's address must be reachable **from the worker** and from the browser you
approve it in (`localhost` on the server is not). Use `https://`: every request carries the machine's token.

### 1. Prepare the worker

On Linux or macOS, as the ordinary user that will run the jobs (they run as that user, with its files and sign-ins):

- **Programs on the PATH:** git, curl, tar and a SHA-256 utility (Ruby is not needed: gembani brings its own), plus whatever your projects' checks and jobs use.
- **Timezone data** in `/usr/share/zoneinfo` (`sudo apt install tzdata`). Minimal servers and containers often lack it.
- **GitHub access for git, without prompts.** The worker clones your repositories and pushes `lab/pr-*` branches, so
  it needs read and write. Sign in with `gh auth login` then `gh auth setup-git`. gembani runs its own git with
  prompts off, so a password or passphrase question is a failure. The machine agent's clones use the address the
  server names and, unlike `sync`, do not fall back to SSH: with only an SSH key and `https://` addresses, clones of
  private repositories fail.
- **A git identity** (`git config --global user.name ...` and `user.email ...`): commits and merges are made here.
- **A coding agent** (`claude` for Claude Code, `codex` for Codex) on the PATH and signed in as this user, whichever
  your workflows' jobs use. Sign in the way that program documents, and start it once by hand to see that it answers.
  gembani does not sign agents in.

`setup` and `work` check only part of this. `setup` checks that git can **read** the projects' repositories and whether
`claude` is there to connect. `work` refuses to start without git, curl, tar or timezone data. Neither checks push
access, the git identity or an agent's sign-in; a gap there shows when a job first needs it.

### 2. Install and sign in

On the worker, for example over SSH:

```sh
curl -fsSL https://<factory>/client/install.sh | sh   # to ~/.local/bin: put that on your PATH
gembani login https://<factory> --name <worker-name> --no-browser
```

`login` prints an address and a one-time code, and waits. Open the address in a browser on **any** machine, sign in
with GitHub, check the code and name, and approve. The code expires (`login` says in how many minutes); run it again
for a new one. The token is then in `~/.config/gembani/machine.env` on the worker, readable by that user only. Do not
copy it to another machine: each signs in for itself. `--name` defaults to the hostname.

Then `gembani sync`, which fetches the projects' source and says which repositories git cannot read.
(`gembani setup https://<factory> --no-browser` does the sign-in and that check in one step, and also connects Claude
Code to Factory on the worker; `--no-claude` leaves it alone.)

### 3. Start it

```sh
gembani work      # in the foreground; ctrl-c stops it
```

The first start downloads gembani's own Paneyard. Run it by hand like this once, until it says Paneyard answers and
no error follows.

### 4. Keep it running after logout and reboot

Stop the one you started by hand, then, from a shell where `claude` or `codex` are on the PATH:

```sh
gembani work --install     # gembani work --uninstall removes it
```

- **Linux** (systemd): writes `~/.config/systemd/user/gembani-work.service`, a user service that starts again whenever
  it ends. A user service stops when you log out and starts only when you log in, until you also run the command
  `--install` prints: `loginctl enable-linger <user>`. gembani does not run that for you. With it, `work` also starts
  at boot. Read it with `journalctl --user -u gembani-work.service -f`.
- **macOS** (launchd): writes `~/Library/LaunchAgents/com.gembani.work.plist`, which starts at that user's login and
  starts again whenever it ends; its log is `~/Library/Logs/gembani-work.log`. **Nothing is provided to run it with
  nobody logged in**, so after a reboot it waits for a login.
- **Anything else** (no systemd, most containers): no service is provided. Run `gembani work` under your own
  supervisor, as that user.

The service keeps the PATH of the shell that installed it, so run `--install` again after moving an agent or a tool.
It does not pass on that shell's other variables (an API key or `SSH_AUTH_SOCK` set there, for instance), so
sign-ins must work without them.

### 5. Check it is connected and can run work

On the worker:

```sh
gembani status
```

Look for `This machine can: use Factory from Claude, and run jobs`, and under Paneyard, `it answers`. That line about
jobs means only that git, curl, tar and timezone data are there. It does not prove the server is being reached: for
that, read what `work` says (`server away: ...` or `server refused: ...` when it is not, `server is back` when it
recovers), and see the worker on the server's Machines page. The only full test is a real one: ask for a small piece
of work from Claude, then watch it in `gembani status` or `gembani dashboard` on the worker, through to its `lab/pr-*`
branch on GitHub. That spends agent tokens. To see the dashboard from where you sit, see the SSH tunnel settings
under [What this machine is running](#what-this-machine-is-running-26).

### Where work lives

A job stays on the machine it started on: nothing moves its session or worktree to another. The worker uses its own
clones (`~/.local/share/factory/repos`) and its own Paneyard (`~/.local/share/gembani/paneyard`, state in
`~/.local/state/gembani/paneyard`), not your checkouts and not any other Paneyard on that machine. Transcripts and
screens stay there. Code leaves it only as `lab/pr-*` branches on GitHub.

To run another machine's work, on any machine signed in to the server:

```sh
gembani checkout <project> <pr-number|branch>   # published: a PR, or a branch already on origin
gembani checkout run <number> [step]            # a run's or a step's result, published or not
gembani checkout result <id>
```

For a result not on GitHub yet, the server asks the worker to push it, so `work` must be running there. See
[Source, preview or checkout](#source-preview-or-checkout). Work a job has not finished as a result cannot be fetched
this way.

### When something is wrong

| What you see | What to do |
| --- | --- |
| `gembani: command not found` | Put `~/.local/bin` on the PATH. |
| `Factory could not be reached at ...` or `server away: ...` | From the worker, check the address, DNS, firewall and certificate. A running `work` keeps trying and reports what happened once the server is back. |
| `Nobody approved the code in time` | Run `gembani login` again and approve within the time it gives. |
| `Factory refused this machine's token` or `server refused: ...` | If the machine was revoked, `gembani login` again, then restart `work`. |
| The server no longer accepts this version | `gembani update` (it restarts the service; restart a hand-run `work` yourself). |
| `This machine does not run jobs: it needs ...` | Install what it lists. |
| `this machine's git cannot read ...`, or a clone or push fails | `gh auth login`, `gh auth setup-git`; check that account has write access. Then `gembani sync`. |
| A commit fails for want of a name or email | Set the git identity (step 1). |
| Jobs fail or sit waiting at an agent | On the worker, check the agent is on the service's PATH and signed in; `gembani status` shows what a job is waiting on. |
| `Another gembani work (process ...) already runs` | One per machine. Stop the other (a service: `gembani work --uninstall`). |
| `Paneyard ... ended as it started` or did not answer | Read the log it names, `~/.local/state/gembani/paneyard/log/paneyard.log`. |
| It stops when you log out, or is gone after a reboot | Step 4: `loginctl enable-linger` on Linux; a login on macOS. |
| `the disk is low` | Free space: clones, worktrees, installed dependencies and `gembani checkout remove` copies. |
| `checkout` says the commit was not pushed in time | Check `work` runs on the machine that holds it, then ask again (`GEMBANI_PUSH_WAIT` waits longer). |

## Agents in boxes (2.33)

With `GEMBANI_AGENT_BOXES` set in `machine.env`, `gembani work` runs each job's agent CLI (`claude`) in a box its provider makes for that job, and **never on the computer**. The machine stays the
standing machine: it keeps the clones, the `gh` login and the machine token, and does every fetch, push and PR write. It says so as a capability, `agent_boxes: { provider: "<name>" }` (the shape of
`environments`), reported only while it works, and each job's event says where its agent ran: `environment: { name, provider, box, ready_seconds }`, as a check's event does (`environment_status` lists the
agents' boxes with `for: "agent"`).

The wrapper passes the CLI's stream through unchanged (a test holds it), so Paneyard on the standing machine reads the same session events as for an agent on the computer, and `status` and the dashboard name the box on the job's row (`in box <id>`, the viewer says it too).

**Never on the machine.** A machine whose `machine.env` says `GEMBANI_AGENT_BOXES` never runs an agent on the computer. If its provider does not offer agent boxes, does not answer, the token is missing or
the setting is wrong, the machine reports `jobs_unavailable` with the reason in words (so Lab places it no job and hands it none, a job for it waiting there until it can, and its Machines page says the words), `gembani work` and `gembani status` say it, and a job that
reaches it anyway fails its session in those words. Only a machine whose `machine.env` does not say `GEMBANI_AGENT_BOXES` runs agents as before.

**Settings.** Read from `machine.env` alone, never from the environment of a process:

| Setting | |
| --- | --- |
| `GEMBANI_AGENT_BOXES` | **The switch.** `docker` (a container on this machine, built in) or `plugin` (the program `GEMBANI_ENVIRONMENTS_PLUGIN` names, which makes the boxes: gembani-cloud's MicroVMs or droplets, say). Unset, empty or `off`: agents run on the machine as before. Anything else is said in words. |
| `GEMBANI_CLAUDE_TOKEN` | **Required with it:** the one credential the box gets, a token from `claude setup-token`. It is never given to a plug-in program. |
| `GEMBANI_ENVIRONMENTS_PLUGIN` | With `plugin`: the program's path (the same setting as for checks; `GEMBANI_ENVIRONMENTS` need not be `plugin`: boxes for agents and boxes for checks are independent). |
| `GEMBANI_AGENT_ENVIRONMENT` | The name of an environment of the job's **primary** repository's `factory.yml` (`environments:`, read from origin's base in the machine's clone, as a check's is). Default `agent`; none declared, gembani's own image. |
| `GEMBANI_AGENT_BOXES_MAX_AGE` | Seconds after which a box is removed whatever its wrapper does (default 21600, at least 600). A provider that bills by the second (a droplet) is told it, with each box. |

The provider's own settings (a token, a region) are lines of `machine.env` for the provider's program, as for checks (gembani-cloud's README has them). gembani holds nothing of any one cloud: a provider other
than `docker` is a program that speaks the protocol of `docs/environment-plugins.md` ("Agent boxes"). The agents' program is started with an owner of its own (`agent-...`) that follows the instance as well as the
checks directory, so two instances (`GEMBANI_INSTANCE`) on one computer never sweep each other's agent boxes.

**The token, once.** On a machine where you are signed in to Claude, run `claude setup-token`, copy the token it prints and put `GEMBANI_CLAUDE_TOKEN=<it>` in this machine's `machine.env` (which gembani keeps
readable by you alone), then restart `gembani work`.

**The image.** If the job's primary repository declares the environment (`environments: agent: { image: <Dockerfile>, with: [postgres:16] }`) that Dockerfile is the box, with its `with` images beside it; else
gembani's own image (`sandbox/agent/Dockerfile`: Ubuntu, ruby, git, Claude Code, an unprivileged user) is used, and the session's log says which. Either way the image must have `claude`, `git`, `ruby` and
`tar`: that is checked in the box before anything is copied, and the job fails naming what is missing.

**What a job in a box gets, as on a machine.**

- Its repositories at the right commits and branches: one worktree, or, for a job of a project of several repositories, a worktree of each in the job directory, each at the same path, each made in the box from
  a bundle of its own branch (no `.git` is copied) and each with its own commits and files brought home.
- The brief and brief files, and the input files and checkouts of earlier results the brief names (`<repos>/inputs/<key>`, copied in at that path; a checkout without its `.git`; none of it comes home).
- Its files home: before every `tools/call` that is not `permission_prompt`, the box's new commits, changed, untracked and deleted files and small files git ignores (`out/` among them) are brought into each
  worktree on the machine, then the scratch and brief folders; and once more after the agent's last message, so what it wrote last comes home too (not when Paneyard has already removed the worktree).
- Its report (`job_finished`, `report_idle`): Paneyard's address in the job's MCP config becomes a listener on 127.0.0.1 in the box, each request carried over a stream and made of Paneyard on the machine, so
  the box needs no network path to the machine.
- `request_operator`, and the operator's secret: `deliver_operator_secret` writes it from the machine, over the provider's `exec`, to the file the request asked for in the job's workspace (a
  `container_file` destination is refused: a job in a box started no container of the machine's). It is never given to the job's agent, and is in no log, record or argument.
- Cancel: the session's process group is ended, the reaper has the provider remove the box, no record is left.
- Every other MCP server of the job's config that is a command of this machine (gembani's own `mcp`, `PANEYARD_EXTRA_MCP_SERVERS`) is carried the way `request_operator` is: it runs on the machine and its stdio is
  joined to a small stdio server of the same name in the box. A server that is not a command (a URL) is left out, and said.

**What it does not get.** Said to the run too: in the job's own log, and in a line added to what the agent is told at the start (`--append-system-prompt`).

- No `gh`, and no GitHub login or token: the machine does every fetch, push and PR write (a private repository's source arrives as a bundle, so none is needed).
- No machine token, no provider token, and no remote on the box's repositories.
- A reopened session starts without the earlier conversation (`--resume` is left out: the conversation was in the earlier box).
- Only `claude` runs in a box: a codex or opencode job is refused in words, and is not run on the computer either.
- Ignored files over 64 MiB stay behind (the log says how many bytes).
- Agent boxes need gembani's own Paneyard (`gembani work`): another Paneyard would run the agent on the computer, so the machine says it runs no job.

**Credentials.** What is in a box while it runs: the job's source and briefs, the operator's secrets delivered to that job, and one Claude token (`CLAUDE_CODE_OAUTH_TOKEN`, a mode 0600 file of the box's user,
written from stdin: never an argument, a log or a request to a plug-in program). The token is the person's **own subscription token**: whoever gets hold of it can do with Claude whatever that person can, until it is
revoked (`claude` → account settings). So: one person's machine, one person's boxes. A box is never given to a second job or to another person, never kept or reused; `MachineProtocol::PRIVATE` stands: transcripts stay
on the machine and in the box, never at the server. The token is never in an image, a kept or prepared state, a checkpoint, an event, or a log; a provider must not keep, checkpoint or reuse an agent's box
(the plug-in contract says so, and gembani never asks `keep`, `reserve`, `reusable` or `prepare` for one).
With a provider whose boxes have no ssh and no address (a MicroVM), every command of the box is a request of the provider's API, so the token's file is written by one: **with microvm, the token passes through DigitalOcean's API to reach the box** (the body of an exec or a file upload, over TLS: the provider's own API, unavoidable there); **it is in no checkpoint, image, tag, log or event**.

**How a box is destroyed.** (1) A separate reaper process (clean environment, directory `/`, so Paneyard does not take it for something the job left running) waits for the wrapper to be gone, however it ended, and has the
provider remove the box. (2) The provider's program makes a droplet-like box to end at the box's own age (`GEMBANI_AGENT_BOXES_MAX_AGE`): it powers off at it, and is deleted by its sweep. (3) Each box has a record in
the state directory (`agent-boxes/`: its id, the wrapper's pid, when); the machine agent's tidy, every two minutes, asks the provider to remove what carries the agents' owner mark except the boxes of live wrappers,
and past the age limit whatever holds it. If the computer never comes back: the reaper and the tidy are gone with it, so what is left is a box that ends at its maximum age (a docker container on the computer
goes with it; a droplet powers off at its age and is deleted by the next sweep from any machine of that account, or by hand: it carries the owner `agent-...` and `gembani-maxage-N` tags). Billing stops at the power-off only for
what the provider stops billing for when off; a droplet is billed until deleted, so look at the account after a machine is lost.

**Problems.** With boxes switched on and no token, a provider that does not answer, or a name this version does not have, `gembani work` and `gembani status` say so in words. Both also say the owner
the machine's agent boxes carry (`agent-...`) and where their records are: what to look for at the provider once the machine is taken away (docs/second-machine.md has the steps for a second machine of boxes on one computer).

## Settings

`GEMBANI_URL` and `GEMBANI_TOKEN` override the machine's file; `GEMBANI_ENV`, `GEMBANI_SOURCE`,
`GEMBANI_PREVIEWS` and `GEMBANI_CHECKOUTS` name other places for the file, the source copies, the previews and the
checkouts; `GEMBANI_INSTANCE` names an instance (above). `GEMBANI_ENVIRONMENTS` (`docker` or `plugin`), `GEMBANI_ENVIRONMENTS_PLUGIN`, `GEMBANI_ENVIRONMENTS_IDLE` and `GEMBANI_ENVIRONMENTS_MOST` (2.28) are read from the environment or `machine.env`; a plug-in program reads its own settings (gembani-cloud's `GEMBANI_CLOUD_PROVIDER`, `GEMBANI_DIGITALOCEAN_*` and `GEMBANI_MICROVM_*`) from the environment gembani gives it, `machine.env`'s `GEMBANI_` settings. `GEMBANI_AGENT_BOXES`, `GEMBANI_CLAUDE_TOKEN`, `GEMBANI_AGENT_ENVIRONMENT` and `GEMBANI_AGENT_BOXES_MAX_AGE` (2.33) are read from `machine.env` only (see Agents in boxes); the Claude token is never given to a plug-in program.

## The old name

gembani was called `factory`. For one version `factory` and `factory-mcp` (`bin/factory`, `bin/factory-mcp`) still
run it, saying so on stderr, `FACTORY_*` settings are read after `GEMBANI_*` ones, and what the old version kept
is moved to gembani's places on the first run.

## Development

The tests run the real program against a fake server and local git repositories: no Factory server, network or
gems. They need Ruby 3.0 or newer with minitest, and git; the preview tests need Linux. The command is
`tests` in `factory.yml` (its syntax checks, then `bin/test`).

`tests` runs in boxes (an environment of `factory.yml`, image `factory/environments/tests.Dockerfile`: Ruby 4.0.1 and git; 2 vCPU,
4 GB, 3 shards), where a machine provides them; each shard's report is in `shard-<i>/test-report/`. A box has no Docker daemon, so
`test/integration/docker_environment_test.rb` skips there, and the command `docker_tests`
(`GEMBANI_TEST_DOCKER=1 bin/test test/integration/docker_environment_test.rb`, no environment, so on the machine) runs it after `test` in the
workflows that check a change.

```sh
bin/test                                          # every test file, one ruby process each, as many at a time as there are processors
bin/test test/integration/factory_preview_test.rb # only these files (or directories); --seed N is passed to each
GEMBANI_TEST_WORKERS=1 bin/test                   # one after another
GEMBANI_TEST_WORKERS=4 bin/test                   # four at a time
ruby test/integration/factory_preview_test.rb     # one file, as plain minitest
FACTORY_SHARD=2 FACTORY_SHARDS=4 bin/test         # only the second of four shares of the files, balanced by test/shard-times.json
FACTORY_SHARD=2 FACTORY_SHARDS=4 bin/test --list  # which files that is
bin/test --write-times shard1/test-report.json shard2/test-report.json ...   # rewrite test/shard-times.json from one run's reports
```

Workers default to the box's cpus (the cgroup's `cpu.max` quota where there is one, else the processors). With
`FACTORY_SHARD` and `FACTORY_SHARDS` and no file named, a shard holds each file once: longest first, each to the shard with
the fewest seconds so far, by the seconds in `test/shard-times.json` (a file it lacks counts as the median); a test file that
loads another (`require_relative "some_other_test"`) goes in the same shard as it. A shard given no file reports
no tests and exits 0.

Every run writes `test-report.json` and `test-report.md` into `$FACTORY_OUT/test-report/` when `FACTORY_OUT` is set, else
`tmp/test-report/` (git-ignored): the commit, when, command, seed, workers, totals (runs, assertions, failures, errors,
skips, seconds), the seconds of each file, and every test (class, name, file, line, seconds, result `pass`, `fail`, `error`
or `skip`, and for the last three the whole message, with the backtrace of a failure or error). A file that dies without a
result is an error in it. The `.md` has the totals in one line, every failure and error whole with the command that runs it
alone, and the slowest tests and files. Each test file writes its own tests (`test/support/test_report.rb`, loaded by
test_helper.rb, where `bin/test` says by `GEMBANI_TEST_REPORT_FILE`); `bin/test` gathers them.

Each file's output is printed whole when it ends, in file order, then one summary line and the slowest files; the exit
status is non-zero if any file failed or crashed. The slowest files start first, by the times of the last full run
(kept in `test/.last-times.json`, not committed). A test waits for what it expects with `wait_until` (test_helper.rb)
and sleeps only where the test is about time passing.

The server side (the install script, `/client/...`, the sign-in pages) is in the Factory server's repository (Lab) and tested there.
