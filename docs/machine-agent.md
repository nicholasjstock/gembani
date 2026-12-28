# How `gembani work` works

For a person changing gembani. Using it (what a machine needs, installing the service, watching it) is in the Factory
server's docs: `https://<factory>/docs/machines` and `https://<factory>/docs/gembani`. The wire the machine agent speaks is
in [../wire/README.md](../wire/README.md).

## What `work` runs

`gembani work` supervises two processes and starts either again when it ends (waiting longer each time one ends soon after
starting):

- **gembani's own Paneyard**, pinned by `PANEYARD_COMMIT` in `bin/gembani` to one commit of `nicholasjstock/paneyard`. It is
  installed under `~/.local/share/gembani/paneyard/versions/<commit>`, runs with its state under
  `~/.local/state/gembani/paneyard`, a port and job slots of its own (`GEMBANI_PANEYARD_SLOTS`, default 2), the process backend
  only and no herdr. It is gembani's alone: the operator's own Paneyard is never read or changed. Jobs already queued or
  running in one the machine had before are followed to their end there; new ones go to gembani's. Its Ruby runtime is the
  one gembani already runs on, not downloaded again.
- **the machine agent**, `<ruby> <path>/gembani machine`, part of this same file and a child of `work`. It keeps its state,
  clones and checks in `~/.local/state/factory/machine.json`, `~/.local/share/factory/repos` and
  `~/.local/state/factory/checks`. Nothing of the Factory server's source is needed: `GEMBANI_LAB` (or `FACTORY_LAB`) is
  ignored, and `work` says so once as it starts.

`gembani work --own-paneyard` sends jobs to the machine's own Paneyard instead (`PANEYARD_URL`, else where its herdr plugin
says it is); `gembani work --bundled` goes back to gembani's own, the default. Either is kept in the machine's file as
`GEMBANI_PANEYARD` (`own` or `bundled`), and `GEMBANI_PANEYARD` in the environment wins. Unchosen, every machine gets
gembani's own, one with a Paneyard of its own too. With `--own-paneyard` there is no Paneyard to supervise and the agent runs
in the `work` process itself.

What `work` needs follows: git (the agent's clones and checks; it pushes with the person's git credentials) always; with
gembani's own Paneyard also curl and tar (to install it the first time) and timezone data (`/usr/share/zoneinfo` and the
other places `OwnPaneyard::ZONEINFO` lists), without which Paneyard's Ruby does not start; with the machine's own, a
Paneyard that is there. `gh` signed in is only reported to the server. Using Factory from Claude does not need `work` at all.

## The process and its files

- **pid file.** `~/.local/state/factory/machine.pid` names the agent running now: written as it starts (and again each time it
  is started again), removed as it is stopped. With `--own-paneyard` it names the `work` process.
- **One `work` per machine.** A second `gembani work` refuses to start while one runs, since two would share the machine's
  state and stop each other's Paneyard. The lock is `~/.local/state/factory/work.lock`, holding the pid of the `work` that has
  it, taken with `flock` and let go when that process ends, however it ends. A machine "runs jobs" when the lock is held or
  the service file exists.
- **Stopping.** TERM (or ctrl-c) stops the machine agent first, then Paneyard. The agent sessions Paneyard started, and
  checks that are running, go on.
- **Locale.** With no locale in the environment (`LANG`, `LC_ALL` and `LC_CTYPE` all unset), `work` sets `LANG=C.UTF-8`
  (`en_US.UTF-8` on macOS) for Paneyard, the agent and every job, and says so.
- **The service** (`work --install`) is a systemd user unit or a launchd agent that starts the same `gembani work` and again 5
  seconds after it ends. It holds no token (read from `machine.env` as `work` starts) and passes on none of the shell's
  settings but the shell's PATH and the places `Service::PASSED` lists (paths and Paneyard's address). Reinstalling after
  the PATH or those places change is the person's.
- **Trials.** `work` removes the copies `start_run`'s `factory_file` kept under `~/.local/share/gembani/trials` after 14 days
  (checked hourly).

## Moving to a newer gembani

- **`update`** replaces the program with the server's current one and moves the machine's Paneyard with it: the new gembani
  installs its pinned Paneyard and the service is started again (`systemctl --user restart gembani-work`, or
  `launchctl kickstart -k`). While a job is queued or running in gembani's own Paneyard it is left running and `update` says
  so; the restart then waits for the person (`update` again, or restart `work`, once they ended). Sessions already running go
  on.
- **`work` moves by itself.** Once a minute it asks for the version the program it was started as would run now (an
  installed copy: the server's `/client/gembani`; a clone: what it runs after `git pull`). Once one is found it takes no new
  work, waits until no job or check it started runs and no job is queued or running in gembani's own Paneyard (which the move
  restarts), then replaces the file (installed copy) and starts `work` again in the same process: same pid, lock and pid
  file, and Paneyard's runs are followed as after any restart. Capabilities say `gembani.version` and, while waiting,
  `gembani.moving_to`.

## The skill

The server serves a skill at `/client/skills/gembani`: how an agent works with Factory. `setup` and `skill` install it for
Claude Code (and for Codex where Codex is), `update` refreshes it, and a copy the person changed or made is left as it is.
Its text is in the Factory server's repository, not this one.

## Pins held to what is beside

`factory.yml` says `cross_checks: [ tests ]`, so `tests` also runs in a set's check with the other repositories at
`../<name>`. There `test/integration/paneyard_pin_test.rb` holds `PANEYARD_COMMIT` to `../paneyard`'s HEAD (failing with both
commits and what to set) and to a branch of Paneyard where a clone with branches can be seen; with nothing beside, it passes
saying it was not checked. `wire/cases/queue_job/repositories_three_job_carries_candidates.yml` is a job of three
repositories.
