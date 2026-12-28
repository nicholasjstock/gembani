# Developing gembani

What a person changing gembani needs. Using it is in the Factory server's docs (`https://<factory>/docs/machines`, `/docs/gembani`);
how `gembani work` is built is in [machine-agent.md](machine-agent.md); the wire a server speaks to the machine agent is in
[../wire/README.md](../wire/README.md).

## Tests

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

Each file's output is printed whole when it ends, in file order, then one summary line and the slowest files; the exit
status is non-zero if any file failed or crashed. The slowest files start first, by the times of the last full run
(kept in `test/.last-times.json`, not committed). A test waits for what it expects with `wait_until` (test_helper.rb)
and sleeps only where the test is about time passing.

The server side (the install script, `/client/...`, the sign-in pages) is in the Factory server's repository and tested there.

## Try it on a fresh machine

`sandbox/` is a fresh Ubuntu 24.04 machine in Docker (Ruby, git, curl, CA certificates, timezone data, tar and
the Claude CLI and `gh`), pinned so it builds the same each time, to see what a new person sees:

```sh
sandbox/sandbox build      # WITH_CLAUDE=0 sandbox/sandbox build leaves the Claude CLI out
sandbox/sandbox fresh      # a throwaway machine, gone when you leave it
sandbox/sandbox shell      # a kept one, the container gembani-sandbox
sandbox/sandbox reset      # remove the kept one
```

Inside, install and set up as the README says, with `$GEMBANI_URL` (default https://factory.gembani.com; set it before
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

This writes `recording/gembani-setup.mp4` and `.gif`: a new person's first minutes, on a fresh machine with Ruby, git,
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

## Smoke tests of checkout

### With a real agent (spends tokens)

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

### From a machine without the work, with real GitHub (spends tokens, writes a branch)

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
