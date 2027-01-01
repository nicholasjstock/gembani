# The machine wire, as cases

This directory describes, as plain data, what a gembani machine agent (`gembani machine`) does
when a server speaks to it: the commands it takes, the events and files it sends back, and what
it changes in the world meanwhile. Each case is one YAML file. `test/integration/wire_cases_test.rb`
runs every case against the real agent (`Gembani::MachineRole::Agent`), so a case that is wrong
fails, and so does an agent that stops doing what a case says.

Only the wire as gembani speaks it is described here. Names in the cases are examples: a
repository `sim`, branches `main` and `lab/pr-greet`, a GitHub repository `acme/sim`.

* `capabilities.yml`: every capability the agent reports in its `machine` event, each with the
  first gembani version that reports it.
* `cases/<operation>/<behaviour>.yml`: one case per behaviour: a success and the main refusals of
  each operation the agent takes (`queue_job`, `cancel_job`, `push_branch`, `add_to_branch`,
  `run_check`, `stop_check`, `open_pr`, `ready_pr`, `retarget_pr`, `merge_pr`, `edit_pr`, `close_pr`, `answer_operator_request`, `deliver_operator_secret`, `read_session`), and of each kind of
  event it sends (`machine`, `command_result`, `job`, `check`, `refs`, `subscription_usage`, `operator_request`, `operator_request_ended`).
* `cases/calls/<name>.yml`: the calls the client makes to the server that are neither commands
  nor events (the repositories list, previews, signing in and out).
* `cases/client/<name>.yml`: installing and updating the client (`/client/gembani`, the skill at
  `/client/skills/gembani`, `/client/version`, the version header, a server that answers 426 to a
  client older than it supports).
* `cases/mcp/<name>.yml`: `gembani mcp` over stdio: what it passes on to the server's `/mcp` and
  what it answers itself.

## A case

```yaml
says: a named command passes on the commit and its file comes up with the whole log
since: "2.17"            # the first gembani version that behaves so; `until:` for a shape later dropped
needs: [check_output]    # capabilities (names in capabilities.yml) it requires
world:
  commits:               # named by label; each has a parent (or none) and the files it writes
    base: { files: { "README.md": "x\n" } }
    change: { parent: base, files: { "ok.txt": "yes\n" } }
  origin:                # the repository `sim` on origin: its refs, by label
    sim: { main: base, lab/pr-greet: change, factory.yml: { commands: { tests: 'test -f ok.txt' } } }
  workspace: { paneyard/job-1: change }   # where a job worked: branches Paneyard's repository has
command:                 # or `commands: [ ... ]`, a sequence on one world, handed out in one answer
  op: run_check
  arguments: { key: $key, repository: sim, name: tests, commit: change, ... }
then:                    # the events and uploads the agent sent, in the order it sent them
  - event: { kind: check, payload: { key: $key, state: passed, ... } }
leaves: { origin: {}, github: [], paneyard: [], machine: {} }   # what differs in the world afterwards
```

### A job's session on gembani's own Paneyard (2.34)

With gembani's own Paneyard (`bundled`) the agent adds `sessionTools: report` and `extraMcpServers: [request_operator]` to the `queue_run` of every `queue_job`, replacing
whatever `queue_arguments` said of either: the job's session has only `report_idle`, `job_finished` and the permission prompt, and `request_operator` as its only extra MCP
server. A machine on another Paneyard (not `bundled`) queues exactly the arguments it was sent. No capability: `needs: [paneyard.bundled]` says which.

### A job that holds Lab's tools (2.34, capability `lab_tools`)

`queue_job` may carry `lab_tools: true` (top level, beside `launch`; not inside `queue_arguments`). With gembani's own Paneyard the agent then queues the job with
`extraMcpServers: [request_operator, lab_tools]` (`sessionTools: report` as ever): `lab_tools` is this machine's own `gembani mcp --job`, started by Paneyard for the job's
session, with the machine's own settings file (the same server and token a person's session uses; nothing is copied or minted) and the job's key (`launch`, queue_run's
`clientKey`) in `PANEYARD_CLIENT_KEY`. Without `lab_tools` the job's `extraMcpServers` is `[request_operator]`: its session config names no such server. A machine reports the
capability `lab_tools: true` only with gembani's own Paneyard (the pinned commit takes `extraMcpServers` and gives each server the job's key); one that does not refuses the
command in plain words (`this machine's jobs do not go to gembani's own Paneyard, so it cannot give a job Lab's tools; nothing was queued`), queuing nothing.
Cases: `cases/queue_job/bundled_lab_tools_names_the_server.yml`, `lab_tools_refused_without_own_paneyard.yml`, `cases/machine/reports_lab_tools.yml`.

`gembani mcp --job` (cases/mcp/job_session_sends_its_key.yml) sends `X-Gembani-Job: <key>` on every request to `/mcp` (initialize, tools/list, tools/call), beside `Authorization`
and `X-Gembani-Client`; without `--job` nothing is added and a person's session is as before. It refuses to start without `PANEYARD_CLIENT_KEY`. What a job's session is given of gembani's
LOCAL tools (`source`, `preview*`, `checkout*`): none. They serve a person at their own machine (this machine's clones, previews on its ports, throwaway copies), and the job
already has a worktree of every repository, so `tools/list` leaves them out, a `tools/call` of one is answered `isError` here (nothing sent to the server), and the session
does not look at the projects. Everything else (the server's own tools, `start_run` with `factory_file` as before) is passed on.

### Several repositories (2.19, capability `repository_sets`)

`queue_job` may carry `repositories` (every repository of the project, the primary first: `{ name, base_branch, base_commit }`; `repository` and `base_commit` stay
the primary's, and `queue_arguments.baseBranch` is the map `{ name: branch }` Paneyard takes, passed on as given). With gembani's own Paneyard (`bundled`) the agent
makes a checkout of each under `workspaces/` (the primary's at `workspaces/<name>`, each other's at `workspaces/.sets/<workspace>/<name>`, the set's own: since 2.26,
so a repository whose own workspace still holds `workspaces/<name>` can join a set, Paneyard giving one checkout to one workspace; a member a set already has where
an older gembani put it stays there), puts each base branch at its base commit (forward only), and registers the workspace with all of them
(`register_workspace`, and `addTo` for each but the first). All or nothing: a repository it cannot prepare is a refusal naming it, with nothing made or queued.
The answer adds `repositories: [names]`. Without `repositories` everything is as before; a machine on another Paneyard refuses it.

The `job` event carries `handoff.candidates: [{ name, branch, commit }]` as Paneyard gives them (`handoff.commit` is the primary's, the files its worktree's); what is
private still never leaves. `push_branch` and `add_to_branch` stay one repository each: `repository` may name any member of the job's workspace (its checkout is
where the commit is brought from), and a name the workspace has not is refused. `run_check` may carry `beside: [{ repository, commit }]`: each a scratch clone at exactly
that commit at `../<name>` from the checkout the command runs in; a repository or commit the machine lacks is a refusal naming it, before the command runs.

In a case's world: `origin` may name other repositories than `sim` (their changes are `leaves.origins.<name>`); `workspaces: { lib: { branch: commit } }` are the job's
workspace's other repositories' own checkouts (non-bundled); `paneyard.queued_run` may say `candidates` and `branches: { repository: { branch: commit } }` (landed in each
registered repository of the workspace).

### Editing a PR's description (2.24, capability `edit_pr`)

`edit_pr` `{repository, number, head, body}` rewrites the whole description of a PR beside `open_pr`, `ready_pr`, `retarget_pr` and `merge_pr`: `head` is the full
commit the server expects the PR to be at, `body` the new description. The capability is its own top-level `edit_pr: true` (not a part of `pull_requests: true`,
which older machines report without it), so Lab asks "can this machine edit a PR's body" by that key alone. The machine reads the PR, refuses (nothing run) when its
head branch is not `lab/pr-*` or its head is another commit (`the head has moved: #7 is at <commit>, not <head>; nothing was edited`), else runs
`gh pr edit <number> -R <repository> --body-file <tmpfile>` with its own gh login, changing nothing else. Result `{number, url, edited: true}`; GitHub's refusal is
the `error` in its words (`gh pr edit: <what gh said>`). Cases: `cases/edit_pr/`.

### Closing a PR (2.25, capability `close_pr`)

`close_pr` `{repository, number, head, comment}` closes a PR of Lab's own branch with a comment: `head` is the full commit the server expects the PR to be at, `comment`
plain text posted on the PR before it is closed. The capability is its own top-level `close_pr: true`. The machine reads the PR and refuses (nothing run) when its head
branch is not `lab/pr-*`, its head is another commit (`the head has moved: #7 is at <commit>, not <head>; nothing was closed`) or it is merged; one already closed is
answered as closed with `already: true`, nothing run. Else it runs `gh pr close <number> -R <repository> --comment <comment>` with its own gh login and never deletes the
branch. Result `{number, url, closed: true, state: "CLOSED"}`; GitHub's refusal is the `error` in its words (`gh pr close: <what gh said>`). Cases: `cases/close_pr/`.

### Checks in a box (2.28, capability `environments`)

A command of `factory.yml` is a string or `{ run, environment }`, and `environments: { name: { image, with, cpus, memory, prepare, prepare_from } }` says what each needs (`prepare`: a command run once in a new box before the commit's source is in it, reading only the repository files `prepare_from` names, read at the check's commit; `image`: a Dockerfile of the
repository, read where factory.yml was read, never from the commit under test). The machine's `refs` event says such a command with its `environment` (and a `problem` for a map that
is wrong). A machine reports `environments: { provider }` only when its person switched it on and the provider answers; there, `run_check` of a command that names an environment runs
it in a box. Elsewhere it is refused in plain words, saying how to switch it on, and never run on the machine itself; so is an environment the file does not declare, a key it does not
know, a missing image or Dockerfile, a check that serves. `run_check`'s arguments are unchanged. The `started` answer adds `environment: { name, provider }`; the `check` event adds
`environment: { name, provider, box, ready_seconds }` (`box` and `ready_seconds` once a box was made; how long it took to be ready, in seconds; a check that ran in several boxes at once, `shards:` of its environment, adds `boxes: [{ box, ready_seconds }]`, one per box, `box` and `ready_seconds` being the first's and the longest). The log and files are the check's as ever.
In a case, `world.environments: test` gives the machine a provider of the tests' own (a directory per box), and `{ answers: false }` one that does not answer. Cases: `cases/run_check/environment*.yml`.

### Agents in boxes (2.33, capability `agent_boxes`)

A machine whose person switched on `GEMBANI_AGENT_BOXES` (`docker`, or `plugin` with a program that offers them) and gave it Claude's token runs each job's agent CLI in a box it makes for that job, and never on the computer; the machine still does every fetch, push and PR write. While it works it reports `agent_boxes: { provider }`, the same shape as `environments: { provider }`.
A machine so switched on that cannot work (the provider does not offer agent boxes or does not answer, the token is missing) reports no `agent_boxes` and `jobs_unavailable: <why, in words>`: Lab places it no job, and a job that reaches it anyway fails its session in those words.
The `job` event of such a job carries `environment: { name, provider, box, ready_seconds }`, where its agent ran, as a check's event does (with an overflow, the provider that really made the box); `environment_status` lists the agents' boxes with `for: "agent"`. In a case, `world.agent_boxes: test` gives the machine the capability,
`{ unavailable: <words> }` gives it `jobs_unavailable`, and `{ provider: test, runs: { <run id>: { name, provider, box, ready_seconds } } }` says where a run's agent ran. Cases: `cases/machine/reports_agent_boxes.yml`, `cases/machine/cannot_run_jobs_in_boxes.yml`, `cases/queue_job/bundled_in_a_box_says_where_it_ran.yml`.

### Operator requests (2.20, capability `operator_requests`; docs/request-operator.md)

A job's agent can call the tool `request_operator` and wait. The agent reports each call as an `operator_request` event
(`launch`: the key `queue_job` gave, `request_id`, `reason`), once, and the operator's answer comes back as the command
`answer_operator_request` (`launch`, `request_id`, `answer`: `answered` or `declined`, `response`: text, at most 4000
characters, no secrets). A request ends once, and the agent says how in an `operator_request_ended` event (`ended`:
`answered`, `declined`, `cancelled` for `cancel_job`, `job_ended` when the run ends in Paneyard, `withdrawn` when the call
went away). The command's result is `{ resolved, state }`: `resolved: false` when the request had already ended (the first
answer is kept); an unknown request, or one of another job, is a refusal.

In a case: `world.operator.running` (`{ run id: job key }`) are runs the agent follows, as `queue_job` made it follow them;
`asks` are calls of `request_operator` made on the machine during the case (`run`, `id`, `reason`, and `withdrawn: true`
when the call goes away); `ends: [run ids]` are runs that reach their end in Paneyard meanwhile; `leaves.operator` is what
each waiting call was handed (`answer` and `response`), by request id (`unknown_job` for a run the agent does not follow).

### Operator requests that take a secret (2.29, capability `operator_secrets`)

`request_operator` may name a `secret_destination`: where the operator's answer, a secret (a one-time sign-in code, say),
is to be written by this machine, never handed to the job's agent. It is `{ kind: container_file, container, path }` (an
absolute path in a Docker container the job started: running, and labelled `gembani.run=<the run's name>`) or
`{ kind: workspace_file, path }` (a file under the job's worktree, which Paneyard's `get_run` names). Nothing else is
taken. A destination that is not one of these, or whose container or path does not check out, is refused when the call is
made: nobody is asked, no `operator_request` event goes up, and the call is told why in words (its answer file says `refused`).

The `operator_request` event of such a request adds `secret_to: { kind, container?, path, says }`: `says` is the
destination in words for the person; there is no value anywhere. The operator's secret comes as the command
`deliver_operator_secret` (`launch`, `request_id`, `secret`: text of 1 to 8192 characters). It is a command of its own,
and not a field of `answer_operator_request`, so that `answer_operator_request`'s `response` (stored, echoed in the answer
file and shown) stays free of secrets: `answer_operator_request` with `answered` for a request that wants a secret is
refused (declining it is still the way to say no). The secret is a private field: it is written once (a container file by
`docker exec -i <container> sh -c 'umask 077; cat > "$1"' sh <path>` with the secret on stdin; a workspace file created with
mode 0600), and is never in an argument, an environment variable, a log, the agent's state, an event, an upload or a
result. The result is `{ delivered: true, state: delivered }`, or `{ delivered: false, state: undeliverable, why }` when it
could not be written (the container is gone, the file cannot be made): the destination is checked again at delivery. A
request that does not take a secret, one of another job, an unknown request, a malformed `secret`, and a second delivery
(the request is no longer open) are refusals. The request then ends once, as `delivered` or `undeliverable`, in an
`operator_request_ended` event; the job's call is told the same, and never a value.

In a case: `world.operator.docker` is `{ name: { label, running, gone_after } }`, the containers a stand-in `docker` has
(`gone_after`: it is there for that many `inspect`s); `world.paneyard.runs.<run>.worktree` is the job's worktree (`<sandbox>`
stands for the case's directory); `asks[].secret_destination` is the destination of the call; `never: [text]` says that
text is in no event, upload, state, spool file, log or `docker` argument; `leaves.containers` and `leaves.worktrees` are the
files that were written (`mode`, `text`). Cases: `cases/deliver_operator_secret/*`, `cases/operator_request/secret_destination_refused.yml`.

### Reading a job's session (2.36, capability `session_view`, optional)

**The rule, OLD and NEW** (also in README.md):

* **OLD:** the agent's transcript, screen and prompt never leave the machine; a session is watched on its machine.
* **NEW:** the structured events of **one job the server itself started** (a job with the server's key: never any other session, pane or run of the person's own Paneyard)
  leave the machine **only when the server asks for that job by a command**, **page by page**; the server may ask **only on behalf of the machine's own person**.
  **That is the contract, and the server's side enforces it**: the machine cannot tell who is asking, so a server must send `read_session` only for the person whose machine it is
  and whose job it is, and must show the events to nobody else. The machine checks what it can: the key is one of the jobs the server started here.
* **Unchanged:** nothing of it rides on the `job` event or any other event sent unasked (`Worker::PRIVATE`, `transcriptTail lastScreen promptPath transcripts`, is still stripped
  in `observe`, and its list does not shrink; `cases/read_session/job_event_carries_none_of_it.yml`); the raw rendered transcript, the screen and the prompt's path are never sent
  (raw stays on the machine: `gembani dashboard`); credentials, tokens and auth state never leave under any reading; the machine always calls out and nothing calls it; no message
  goes to a session from the server.

**The capability** `session_view` (since 2.36; `optional`): reported as `true` while the person on the machine leaves session view on (**the default**). It is optional in the strict
sense: it adds nothing the server must have, and it does not raise the oldest version a server accepts. The person turns it off with `gembani session-view off`
(`GEMBANI_SESSION_VIEW=off` in machine.env; `gembani status` shows it). Off, it is not reported, and a `read_session` that arrives anyway is refused with
`the person on this machine switched session view off (`gembani session-view on` turns it on): no session is read from here`.

**The command** `read_session`, arguments `launch` (the job's key: the `launch` the server gave its `queue_job`) and `from` (a whole number, 0 or the `next` of the page before).
A machine answers it in the turn that brings it. **One per job per turn, at most six a turn**, each read with a 5 s wait on Paneyard and all at the same time, so twelve commands cost one
wait, not twelve; the ones not taken are not answered, and handed out again. While a read was answered in the last 30 s the agent calls in every 0.5 s (else every 2 s), so a watching person gets the next page in about half a second (measured: README.md).

**The carrier: an upload, not `command_result`.** The page goes up first as `POST /machine/session_pages?key=<the command's key>`, body the page's JSON bytes (`application/octet-stream`),
header `X-Sha256` the bytes' SHA-256 (422 when it is not); 2xx says the server holds it. Then the event `command_result` names it. Why: a page is up to 256 KB, and a `command_result` is kept in the
agent's state file (every result, rewritten at every save, five hundred of them), sent in a batch of events and said again whenever the command is handed out again; a page there would make
every save and every replay carry it. An upload is the way this wire already carries bulk (`/machine/artifacts`), checked by SHA-256, and the answer stays a few hundred bytes. The server holds the page
under the command's key (and must accept it only for a `read_session` it handed out and not yet had answered).

**The page** (the uploaded JSON): `schema` 1, `from`, `next` (pass it as the next `from`), `events` (Paneyard's events as `docs/session-events.md` of Paneyard says them, redacted),
`more` (true when the page was cut and `next` is not the end of what Paneyard has), `exited` (the session's process is over), `agent_status` (the job's agent: `working`, `idle`, ...),
`source` (`process_stream`, `cli_log`, `saved_transcript`). A job that has not started writing yet answers an empty page (`next` = `from`). The page is at most **262144 bytes**: cut at an event boundary; `next` is the
`seq` of the first event left out.

**The answer** (`command_result` `result`): `from`, `next`, `events` (how many), `more`, `exited`, `agent_status`, `bytes`, `sha256` (of the page), `redacted` (how many values were replaced). A reader is at
the end when `more` is false; the session is over when `exited` is true and `more` is false.

**Refusals** (`ok: false`, `class: refused`, words the server can show): `this machine did not start a job with the key ...` (not this machine's: the key is not one of the jobs the server started here; a run
id is not a key), `unknown job: Paneyard here has no run ... any more`, `session record gone: <Paneyard's reason>` (a finished job whose session Paneyard no longer has), `the person on this machine
switched session view off ...`, `this machine's Paneyard is too old to give a session's events ...`, `from is a position: ...`, `Paneyard did not answer in time ...; ask again`, and `the server did not take the page` (its upload was refused).
A `no_answer` is never the answer to this command. Replaying the command changes nothing, reads nothing, sends nothing and answers the same page (the wire's own rule; `cases/read_session/replay_after_growth.yml`).

**Redaction** is done on the machine before anything is sent (README.md says what it replaces and what it cannot catch). The cases: `cases/read_session/`.
In a case: `world.running: { run: job key }` is a job the agent follows, `world.launched: { job key: run }` one it started and no longer follows, `world.session_view: "off"` the switch,
`world.paneyard.runs.<run>.session_events` the run's events (`{ list, agent_status, exited }`, or `{ gone: true, reason }` when its record is gone; a run without it is a Paneyard that gives none),
`grows: { run: [events] }` what the session does between the command and its replay; the upload is `{ upload: { session: <command key>, page } }` in `then`.

### The world

* `commits`: made with real git, in a temporary directory. A commit is named by its label
  everywhere: in `world`, in a command's arguments and in what the agent sent (a commit's full
  hash, and its short forms, are shown as its label). Do not give a commit a label that is also
  some other value in the case.
* `origin.sim`: origin's refs: a branch name, or a full ref (`refs/factory/work/lab/pr-greet`), and
  the commit it is at. `factory.yml` is the file origin's base branch holds, which says what
  `run_check` names run; it is part of the commit `main` names. The server names the `lab/pr-*`
  branches of `origin` to the agent (as it names those of open PRs); `server.branches` says
  otherwise.
* `workspace`: branches of the repository the job worked in, where its commits are until pushed.
* `github`: the stand-in `gh`: `prs` (rows `number`, `headRefName`, `headRefOid` and, when
  they differ from the defaults, `state` OPEN, `isDraft` false, `baseRefName` main, `mergeCommit` null,
  `title`, `body`), `merges_as` (the commit a merge makes), `fails` (a `gh` subcommand such as
  `pr create`, and what it says when it fails), `login`, `signed_in`.
* `paneyard`: `runs` (runs it already has, by id), `queued_run` (what a run queued there becomes:
  `files` it ends with, saved as its artifacts, and the `commit` it ends at), `subscription_usage`, and `takes_files: false` (its `queue_run` takes no `files`, which a job's `brief` needs).
  Runs queued there are named `run-new-1`, `run-new-2`, ...
* `server.budget_drivers`: drivers the server asks the budget of. `server.result_files`: the files of
  results the server holds, `{ "512": { "notes/a.txt": "text" } }`, which a job's or a check's `inputs` name. A status number in place of the text (`409`) is the server refusing that file with it.
* `disk`: `{ free, size }`, the room the machine's disk has, in bytes (none: it cannot measure it).
* `host`: what the machine reads of itself, `{ cpus, load1, load5, load15, memory_total, memory_available, swap_total, swap_used }` (loads as numbers, the rest in bytes). Only the keys it can read are sent; `{}` says it can read none.
* `bundled: true`: Paneyard is gembani's own, which knows no workspace but those `paneyard.workspaces`
  names (`[ { name, repositoryPath } ]`) and whose workspaces the agent makes itself, under `workspaces/`.
* `agent: fresh`: the agent has not run before the case, so what it says on starting (its
  capabilities, where origin stands) is in `then`. Otherwise it has run one turn with no commands.

### A machine that waits to move (2.31)

Once the agent sees a newer gembani it waits to move (exit 75, the supervisor starts the new one) until nothing it started runs. Meanwhile it **keeps calling in every
turn** (disk, host and environment_status as ever) and the call says it waits: `waits: { moving_to, jobs, checks }`, the version it moves to and how many jobs and checks it
still follows. The commands that end what it waits for (`cancel_job`, `stop_check`, `answer_operator_request`, `deliver_operator_secret`, the PR operations of running work) are
therefore handed out as ever. It takes no new work, enforced in both places: the **server** hands a call that says `waits` no `queue_job` and no `run_check` (and every other command), and the
**agent** leaves a `queue_job` or `run_check` that a server hands it anyway (an older one, which ignores `waits`) unanswered: it stays queued there, is not failed, and is handed out to the new version.
A server that does not know `waits` still works. `world.moving_to` makes a case's agent wait for that version; `server: { older: true }` makes the stand-in server ignore `waits`.
Cases: `cases/waits_to_move/`.

### What a case checks

The agent takes turns until one sends nothing and no check is still running. Then:

1. **`then`** is exactly what the agent sent and asked, in order. An event is
   `{ kind, payload }` (its sequence number is only checked to count up by one). An upload is
   `{ launch, path, content }` for a job's file and `{ check, path, content }` for a check's. A
   `{ fetch: <path> }` is a file of a result it fetched from the server for `inputs`, and a
   `{ claim: { disk, host, environment_status, waits } }` is a call in that told the server how much room the disk has, what the machine
   reads of its load, memory and swap, what its environments hold, and that it waits to move (each only when it can say).
2. **`leaves`** is exactly what differs from `world`: `origin` maps a ref to the commit it is now
   at (`null` when it is gone; a commit no label names is `{ is, parents, files }`, the files
   being those it changes against its first parent); `github` lists the PR rows that changed (`number` and the
   fields that differ, every field for a new PR); `paneyard` lists the calls that change
   something there (`queue_run`, `cancel_run`, `close_session`, ...), each `{ call, arguments }`.
   A commit that no label names is also given its `subject`.
   **`machine`** is what differs on the agent's own disk, and is compared only when a case has the
   key (`machine: {}` says nothing was left). It has up to three parts, each only when something
   differs: `files`, a path under the sandbox (`repos/`, `workspaces/`, and a check's `checks/<key>/code/`;
   git's own directories left out) and what is there now, `{ content }` (or `{ sha256 }` when it is
   not text) and `mode: "0444"` when it is not writable, or `null` when it is gone; `refs`, for each
   git repository there (and the developer's checkout), its refs by full name and the commit each is
   at (`HEAD: detached` for a checkout with no branch), `null` when gone; and `remotes`, the URL of each
   remote it has. What the agent only holds while it works (a check's scratch clone) is shown by the
   check's own command writing it (`pwd`, `git rev-parse HEAD` into `$FACTORY_OUT`), and its being
   gone, by `machine` having no file of it.
3. The same commands handed out a second time change nothing, on origin or on its own disk, and
   send and fetch nothing new: the agent says each `command_result` again, as it was, and does
   nothing again.
4. Changing any one field of `then` or `leaves` (a value, a key, an element, the order) makes
   the comparison fail. A case that cannot fail is not a case.

### Rules

* Exact by default: every key and every element is in the case. No wildcard but a binding.
* A `$name` binds the first value seen and must match after. In a command's arguments a binding
  is given a value of the runner's own; `$client_version` is the version of the client under test.
* A command's own key is `key:` beside `op` (default `cmd-1`, `cmd-2`, ...).
* Every key of a command's arguments is in the case: a command with a key no case of its
  operation has matches none.
* `<sandbox>` stands for the directory the world is built in.

### Call cases

`kind: call`: the real client program is run (`run.argv`) against a stand-in server, signed in
(`world.signed_in`) as `fm_example`. `calls` lists, in order, each `request` the client makes
(method, path, the `authorization`, `content-type` and `x-gembani-client` headers when sent, and
the JSON body) and the `answer` the server gives. `then` is the program's `exit` status, its
`output`, and the `settings` it keeps (`GEMBANI_URL`, `GEMBANI_TOKEN`). `<server>` stands for the stand-in's URL.

A call case may also say, under `run`: `program: copy` (the program runs from a copy of its own,
which `update` may replace) and `stdin` (messages, one JSON line each). An answer is a JSON `body`,
a `text` file, or `program: { version }`, the client itself as the server serves it. In `output`,
`<client_version>` stands for the version under test; a case whose program also says things about
the machine gives `output_lines` instead: the lines it names, which must be among those said.
Each call case is run twice: against a scripted stand-in that gives the case's answers, and (those
that describe the server's own behaviour) against `FakeFactory`, which answers as the server does,
so a server that holds its half against these files answers what `FakeFactory` answers.
