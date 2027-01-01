# Environment plug-ins: a box provider as a program of its own

A command of `factory.yml` that names an environment runs in a box (README, "Checks in a box"). gembani has one provider
built in, `docker`. Any other provider is a program of its own, which gembani runs the way git runs a credential helper:

```sh
# machine.env
GEMBANI_ENVIRONMENTS=plugin
GEMBANI_ENVIRONMENTS_PLUGIN=/home/me/gembani-cloud/bin/gembani-cloud
```

gembani-cloud (DigitalOcean MicroVMs and droplets) is one. This page says the protocol between gembani and such a
program, precisely enough to write one. gembani's side is `Gembani::MachineRole::Environments::Plugin` in `bin/gembani`;
`test/support/fake_provider` is a small provider written against it (boxes are directories).

What stays gembani's whatever the provider: what `factory.yml` says and what is refused, the queue of boxes (how many at
once, kept idle for the next check, waiting for room, the overflow), a check in a box (staging the scratch clones, the
time limit, `$FACTORY_OUT`, `$FACTORY_IN`, the exit code), shards, and everything the machine tells Factory (the
`environments` capability, the `check` event's `environment: { name, provider, box, ready_seconds, boxes }`). The
program only makes boxes and does what gembani asks of each. The capability and the event say the provider's name as
the program gives it, and the box by the id the program gives it.

## The program

- gembani starts it when it first needs it: the path in `GEMBANI_ENVIRONMENTS_PLUGIN`, no arguments, no shell, in a
  process group of its own, its working directory gembani's. One program serves the whole machine for as long as
  `gembani work` runs.
- Its environment is gembani's, with this machine's `GEMBANI_` settings from `machine.env` added where gembani's own
  environment does not set them already. A setting whose name ends in `TOKEN` is given only from `machine.env`, never
  one gembani inherited; `GEMBANI_URL` and `GEMBANI_TOKEN` (the machine's own credential for Factory) are never given.
  A provider's settings (an API token, a region) are therefore lines of `machine.env`, read by the program from its
  environment.
- stdin and stdout carry the protocol and nothing else. stderr is free: each line goes to the machine's log, and its
  last lines are quoted when the program ends.
- When the program ends (it exits or closes stdout), every request that waits on it fails, saying so and quoting its
  last stderr lines, and the boxes it made are gone for gembani. The next request starts it again (at most once every
  10 seconds; until then requests fail at once with the same words), after which gembani asks the new one to `sweep`
  each provider, so what the one before made is removed. A program that cannot start (not an executable file, no
  answer to `hello` within 30 seconds, another protocol, an error) is said in `unavailable`, and a command that names an
  environment is refused with those words.
- When `gembani work` stops, gembani lets go of every box (`interrupt`, `destroy`), asks each provider to `sweep`,
  then sends `shutdown` and closes stdin. The program answers `shutdown`, then exits. gembani waits 30 seconds for it
  to exit, then sends TERM, then KILL, to its process group. A program whose stdin closes without a `shutdown` (gembani
  died) should let go of what it holds and exit.

## Lines

Each message is one JSON object on one line (UTF-8, `\n`-terminated), in both directions.

gembani asks:

```json
{"id": 7, "op": "make", "provider": "microvm", "spec": {...}, "reserved": true, "spill": false}
```

`id` is a whole number, never reused while the program runs. `op` is the request; the rest are its arguments.
Requests may arrive while others are under way (several checks at once, and an `interrupt` while a `run` of the same box
goes on): the program answers each as it ends, in any order.

The program answers each id exactly once:

```json
{"id": 7, "ok": true, "box": "b3", "box_id": "6c1f...", "prepared": false, "notes": [], "timings": []}
{"id": 7, "ok": false, "error": {"kind": "refused", "message": "an environment with `with:` ..."}}
```

`error.kind` is one of:

| kind | gembani raises | meaning |
|------|----------------|---------|
| `refused` | `Refused` | the environment cannot be used as it is (a size the account lacks, a `with:` it cannot run): the check is refused in these words, nothing is started |
| `failed` | `Failed` | something went wrong (an API that failed, a box that went): the check fails with these words in its log |
| `full` | `Full` | only for `make` of a provider that `counts`: no room in the account now; with an overflow ready, the box is made there instead |
| `cancelled` | `Cancelled` | the work was stopped |

Any other kind is taken as `failed`. `message` is plain words for a person: it goes into the check's log and the
machine's log, so it must never hold a credential.

Two more kinds of line come from the program, never answers:

```json
{"id": 9, "output": "aGVyZQo="}
{"say": "microvm: old checkpoint 123 deleted"}
```

`output` belongs to the `run` of that id while it goes on: the base64 of bytes the command printed (stdout and stderr
together), in the order printed, appended to the check's log as they arrive. Send it as it comes, not only at the end:
the person watches the log. `say` is a line for the machine's log, at any time.

## Requests

`provider` names one of the providers the program offered in `hello`. `box` is the handle `make` gave. A spec is the
environment as gembani read it from `factory.yml`:

```json
{"name": "rails", "path": "factory/environments/rails.Dockerfile", "dockerfile": "<base64>",
 "context": {"Gemfile": "<base64>"}, "with": ["postgres:16"], "cpus": 2, "memory": 4,
 "repository": "acme/lab", "prepare": "bundle install", "prepare_from": {"Gemfile": "<base64>"}, "shards": 5}
```

`dockerfile`, `context` (the files the Dockerfile `COPY`s or `ADD`s by name) and `prepare_from` are the bytes of
repository files, in base64. `cpus`, `memory` (GB), `prepare` and `shards` may be null. Two boxes made from equal specs are
interchangeable: gembani keeps a box idle after a check and gives it to the next check of an equal spec.

| op | arguments | answer (besides `ok`) |
|----|-----------|-----------------------|
| `hello` | `protocol` (1), `owner`, `state`, `check_timeout`, `gembani` (its version) | `protocol`, `providers`, `overflow`, `queue`, and anything else (`program`, `version`) |
| `unavailable` | `provider`, `for` (`"agent"`: for an agent box) | `why`: null when it can make a box now, else why not in plain words |
| `make` | `provider`, `spec`, `reserved`, `spill`; for an agent box `purpose`, `max_age` | `box` (the handle), `box_id` (what the event names it by), `prepared`; for an agent box `user` |
| `reserve` | `provider`, `spec` | `reserved`: whether there is room for one more box, now held for it |
| `boxes_at_once` | `provider`, `spec` | `count`: how many boxes of the spec it runs at once, or null |
| `keep` | `provider`, `box`, `spec` | `kept`: whether the box's prepared state was kept |
| `start_check` | `box`, `key`, `with` | `dir`: the check's directory in the box, as the command sees it |
| `put` | `box`, `local`, `name` | |
| `run` | `box`, `text`, `env`, `chdir` | `code`: the exit code (and `output` lines before it) |
| `interrupt` | `box` | |
| `fetch` | `box`, `name`, `local` | |
| `end_check` | `box` | |
| `reusable` | `box` | `reusable`: whether it can take another check as it is |
| `destroy` | `box` | |
| `exec` | `box`, `argv`, `user`, `dir`, `env` | `command`: the command line gembani runs (agent boxes only) |
| `remove` | `provider`, `box_id` | (agent boxes only) |
| `sweep` | `provider`, `except` (agent boxes: ids to keep) | `removed`: how many boxes it removed |
| `tidy` | `provider` | |
| `status` | `provider` | `status`: what the provider holds now (below); only asked of a provider whose `hello` entry says `"status": true` |
| `shutdown` | | |

Every answer to a request that names a box may carry `notes` and `timings`, lists of lines: `notes` go into the check's
output (a cache that could not be used, a name that could not be given), `timings` into its log when the provider is
`timed`. Send each line once.

- **hello** is the first request, and the only one sent before its answer. `owner` is this machine's own mark (12 hex
  characters): tag what you make with it, and never touch what another owner made. `state` is a directory of gembani's
  own state; keep yours under it, in a directory named for your provider. `check_timeout` is how many seconds gembani
  lets a check's command run. Answer `protocol: 1` and `providers`, a non-empty list, the first being the provider
  gembani uses:

  ```json
  {"name": "microvm", "counts": true, "keeps": false, "timed": true, "shallow_source": true, "local": false, "shards_most": 20, "status": true,
   "agent_boxes": true}
  ```

  `name` (letters, digits, `.`, `_`, `-`) is what the capability and the events say. `counts`: it keeps count of what its
  account holds, and gembani asks `reserve` before each `make` (below). `keeps`: it can keep a box's prepared state
  (`keep`). `timed`: the check's log says how long each part took (staging, packing, the command), with the box's
  `timings`. `shallow_source`: the check's source goes in as the commit's files and a `.git` of only that commit, not the
  whole clone (for a slow link). `local`: its boxes are this machine's own, so no more of a check's shards run at once
  than `GEMBANI_ENVIRONMENTS_MOST`. `shards_most`: the most shards one check may ask for (a check asking more is
  refused). `status`: it answers the `status` request. Missing flags are false; a missing `shards_most` is 10.
  `agent_boxes`: it can make a box for a job's agent as well (below);
  `agent_boxes_why`, when it cannot, says why in plain words (it goes into the machine's log).

  `overflow` may name a second provider of the list: a box that finds `queue` boxes already waiting for the first
  provider's room (null: one wave, as many as `boxes_at_once` says), or that the first refuses as `full`, is made there
  instead, and its log says so. null for none.

- **unavailable** is asked often (each turn of the agent, and before a box is made): answer from what you last found
  for a while rather than calling an API each time. Answering `why` takes the capability away and refuses commands that
  name an environment, with those words.
- **make** answers once the box is ready to take a check (the image built or reused, started, answering). For a
  provider that `counts`, gembani has already reserved room (`reserved: true`); `spill: true` says an overflow is ready,
  so a refusal for room is answered `full` at once rather than waited out. `prepared: true` says the box starts from a
  kept prepared state, so the environment's `prepare` does not run in it.
- **reserve** (only for a provider that `counts`) is asked while gembani holds its queue's lock: answer at once, from
  your own count, without calling an API. Room reserved is held until that box is destroyed or its `make` fails. With no
  room, gembani lets a kept box of another environment go, or the box waits its turn.
- **keep** is asked once a new box's `prepare` passed: keep what the box now holds under the spec's key, so the next
  `make` of an equal spec can start from it.
- **start_check** makes the check's place in the box: a directory of its own (named for `key`) and the `with` images
  running beside the box, each reached from it by its name (`postgres:16` is `postgres`), with databases of this check's
  own. Answer the directory.
- **put** copies `local` (a file or a directory of this machine, by absolute path; the program runs on the same machine
  as the same user) into the check's directory as `name`, owned by the user the box's commands run as.
- **run** runs `text` with `sh -c` in the check's directory's `chdir` (a name there), with `env` added to the box's
  environment (a null value: leave it out), stdin closed. Send its output as `output` lines while it runs; answer its
  exit code (128 + the signal for one killed). It may run for as long as `check_timeout`; gembani's own watchdog sends
  `interrupt` when that passes.
- **interrupt** ends what `run` is running in the box at once (and so that `run` answers); the box is not used again.
  Answer within 30 seconds.
- **fetch** copies what is at `name` in the check's directory into the directory `local`, which exists.
- **end_check** ends the check's place: its `with` images, its network, its files; what the check left running is
  killed (and the box then answers `reusable: false`).
- **destroy** removes the box; gembani asks nothing more of it.
- **sweep** removes what this machine's `owner` made with this provider and the program no longer holds (left by a
  program that died, or a machine that crashed). Answer how many. It may take a while: gembani asks it beside the
  machine's turn.
- **tidy** is asked every turn of the agent: what the provider does now and then of its own (a sweep every few minutes,
  pruning old images). Answer quickly when there is nothing to do.
- **status** (optional; the entry's `status: true` in `hello` says the provider answers it) is what the provider holds now, asked at most every 15
  seconds, never beside a check's way: answer from what you hold and have learned (the sweep, the last calls), with no call of your API that
  costs rate, within 30 seconds. Plain data, every key optional:

  ```json
  {"status": {"provider": "microvm",
              "boxes": [{"id": "6c1f", "state": "ready", "since": "2026-12-31T10:00:00Z", "cpus": 2, "memory": 4, "for": "checkpoint"}],
              "capacity": {"cpus": {"in_use": 6, "limit": 8}, "boxes": {"in_use": 3, "limit": 10}},
              "counts": {"lost": 1, "swept": 2, "rate_refused": 4},
              "last_error": {"message": "one line", "at": "2026-12-31T10:05:00Z"},
              "ready_seconds": [41.5, 38.25]}}
  ```

  `state` is making, ready, running or stopping; `since` and `at` are ISO 8601 times; `memory` is GB. Boxes gembani holds (`id` as `make`
  gave it) are told by gembani what each is for (the check's key, or `idle`); `for` from the program may only be `checkpoint`, for a kept
  prepared state. `counts` since the program started; gembani adds `made`, `reused` and `failed` of its own, and yours win for a key you give.
  Never a token, a credential, an image's registry secret or a file's content: gembani keeps only the keys above and takes long token-like
  words out of `last_error`. A provider that is slow or answers an error gives Lab the last reading with its age, then nothing.
- **shutdown**: answer, then exit (above).

A request the program does not know is answered `failed`.

## A check in a box, as requests

For one check of an environment with `prepare`, on a provider that is neither `counts` nor `keeps`, gembani asks:

```
unavailable(provider)                         -> why: null
make(provider, spec)                          -> box b1, box_id 4711
start_check(b1, key "check-step-9", with)     -> dir /factory/check-step-9
put(b1, <staging>/prepare, "prepare")
run(b1, "bundle install", env, chdir "prepare")  -> output..., code 0
put(b1, <staging>/code, "code"); put(..., "command.sh"); put(..., "out")   (and "in", and each repository beside)
run(b1, "sh ../command.sh", env {BASE, COMMIT, CODE_DIR, FACTORY_OUT, FACTORY_IN, ...}, chdir "code")  -> output..., code 3
fetch(b1, "out", <check>/out)
end_check(b1)
reusable(b1)                                  -> reusable: true   (kept idle for the next check, else destroy)
```

A check whose environment says `shards: N` does the same in N boxes at once, each `start_check` with a key of its own.

## Agent boxes

gembani can also run a job's *agent* (Claude Code, for a job of `gembani work`) in a box instead of on the machine: `GEMBANI_AGENT_BOXES=plugin`
in `machine.env` (with `GEMBANI_CLAUDE_TOKEN` and the same `GEMBANI_ENVIRONMENTS_PLUGIN`; the checks need not run in boxes: `GEMBANI_ENVIRONMENTS`
is the checks' setting, and independent). What stays gembani's: the wrapper that copies the worktree, scratch and brief folders in and the agent's work
out, the relay of the agent's Paneyard calls, the reaper, the setting, the capability. The program only makes and removes the box and says how to run
a command in it. Nothing here is asked of a program that does not say, in its hello, that it can.

**Why `exec` answers a command line.** The agent needs a process that runs for hours with stdin and stdout streamed both ways (a stream of JSON
events each way, tar of the work in and out, a listener's calls). The JSON lines carry a `run`'s output one way, base64, with no stdin and no backpressure, and
every byte would pass through the program. So the program answers `exec` with an **argv** (`["ssh", "-i", "/state/key", "root@203.0.113.7", "docker exec -i ..."]`, say), and gembani
starts it itself as a process of its own, with its stdin and stdout pipes: the program keeps what a provider keeps (a key file, a socket, an address, quoting for its
own shell), gembani never knows what is behind it, and ending the stream is ending the process. The same answer serves every use of the box (a copy in is `exec` of
`tar -xf -`, a copy out `tar -cf -`). Nothing assumes ssh or an address: a box that has neither (a MicroVM, whose every command is a short request of its provider's API) answers
with a client of the program itself (`["ruby", "gembani-cloud", "stream", "--socket", "/state/s.sock", "--ticket", "..."]`, say), which carries the same stdin, stdout, stderr and exit
status over short requests, one polling loop for all of a box's streams, and ends the command when it is killed. Whatever the command line, it never holds a credential of the provider
(a ticket may stand for the command), and the program says in its own README what the provider's API sees of what is streamed.

- **hello**: the first provider's entry has `agent_boxes: true` when the program can do all that follows (making them in the overflow provider it names, when the
  first cannot, counts), else false (or missing), with `agent_boxes_why` in plain words. A hello that does not offer agent boxes means the machine **cannot run
  jobs now**: gembani never runs an agent on the computer when `GEMBANI_AGENT_BOXES` is set. It says so in the machine's log (`Agent boxes: <why>. This machine
  reports that it cannot run jobs now ...`), reports no `agent_boxes` capability and `jobs_unavailable` with the words, and a job whose session reaches it anyway
  fails in those words.
- **owner**: gembani starts a program of its own for agent boxes (one more than the checks' one; several at once: the machine agent's tidy, each job's
  wrapper, each reaper), with an `owner` that begins `agent-` (never the checks' owner), the same `state`, and does **not** have it sweep when it is started again.
  Tag what you make with the owner, and never touch what another owner made. When its stdin closes (the wrapper ended), a program should let go of what it holds,
  as any program should.
- **unavailable** with `for: "agent"`: whether an agent box can be made now (null: yes). Asked each turn of the machine's agent (the capability is
  reported only while it says null) and before each box.
- **make** with `purpose: "agent"` and `max_age` (seconds): a box for one job's agent, built from `spec` (the repository's environment named by
  `GEMBANI_AGENT_ENVIRONMENT`, else gembani's own Dockerfile, with a `claude`, `git`, `ruby` and `tar` in it). gembani never `reserve`s it, `keep`s it or gives
  it to another job; `reserved` and `spill` are false. Answer `user`, "uid:gid" of the user commands run as by default in the box, besides `box`, `box_id`.
  The box **must not outlive `max_age`** whatever gembani does (a droplet that is billed until deleted is deleted by the program's own sweep, and made to power off
  at that age), and it must be taken down by `destroy`, `remove` and `sweep` alone: gembani counts on those. A program that cannot make one answers `refused`, in
  words (one that can make it in a provider beside it, when it has no room or the environment is too big for it, makes it there and says so in the answer's `notes`, which gembani writes
  in the job's log). Answer also `provider`, the name of the provider that really made the box (the overflow's, when it was made there): it is what a job's event says.
  **A box made for an agent holds a person's Claude token while it runs, so the program must never keep it, checkpoint it, prepare it (no `prepare`, no `keep`,
  no `reusable` for it) or hand it to anything else**: gembani never asks `keep`, `reserve`, `reusable` or `prepare` for one and a program must not do any of
  them on its own. The token itself is never given to the program: it goes into the box by gembani, over `exec`, on stdin.
- **status**, when the program answers it, lists the agent boxes too: each in `boxes` with `"for": "agent"` (and counted in `capacity` as any box is).
  gembani adds its own view (the boxes of wrappers alive, from their records) over it, and tells both as `environment_status`.
- **start_check** (key `agent`, `with` the environment's images) follows, as for a check: a new box has no way out until one starts in it, and the agent needs
  Claude's API. Answer the directory as always.
- **exec** (`box`, `argv`, `user`, `dir`, `env`): answer `command`, the argv (an array of strings) that runs `argv` in the box, as `user` (null: the box's own;
  `"0"`: root) in the directory `dir` (null: the box's default) with `env` (names and values, to be added to the box's environment). gembani runs the
  command on this machine with its own stdin, stdout and stderr, as many times as it needs, at the same time; the process ends with the command, and killing it
  must end the command. It runs for as long as the agent does: not bounded by `check_timeout`. The environment may hold a credential (the one the
  agent is given is never in it; it is written to a file of the box by a command whose stdin carries it): never log it.
- **remove** (`box_id`; `provider` may be missing): remove the one agent box of this owner that `make` said was `box_id`, whoever holds it, and whatever sits beside it. Answer
  `ok` also when there is no such box. This is the reaper's, a program of its own that outlives the wrapper that made the box and so does not hold its handle.
- **sweep** with `except` (a list of `box_id`s): also removes the agent boxes of the owner it does not hold, except those in the list, which live wrappers
  hold, and any past `max_age` in any case. asked every two minutes by the machine agent, with the owner `agent-...`.
- **destroy** and **shutdown** as for a check's box. gembani never asks `tidy` of a program of agent boxes: a program's own periodic sweep (which would not know
  which boxes live wrappers hold) is not run, and the `sweep` above is the whole of it.

A program whose providers do not all do this says it for each in its hello (gembani asks the first only; a program whose first provider cannot, and whose overflow
can, says `agent_boxes: true` for the first and makes the box in the overflow). A request of this section to a program that did not offer it
is answered `failed`.
