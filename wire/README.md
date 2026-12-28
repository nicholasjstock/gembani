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
  `run_check`, `stop_check`, `open_pr`, `ready_pr`, `retarget_pr`, `merge_pr`, `edit_pr`, `close_pr`, `answer_operator_request`), and of each kind of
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

### Files of the results a job or check takes (2.12, capability `input_files`)

A result of a run is commits and files (what a command left in `$FACTORY_OUT`, what a job left as artifacts). The agent also brings them down, for a later job or
check that takes the result. The server sends `files` only to a machine that reports `input_files: true`.

* **What the server sends.** `queue_job`'s `arguments.inputs` (`key`, `checkouts`) may also hold `files`, and `run_check`'s `arguments` may hold `inputs` with `key` and
  `files` (a check's `checkouts` are not read). `key` is the run's, `run-<number>`, for both. `files` is a list, one entry per result taken, plain data and never a command:
  `{ result: 512, directory: "make-512", files: [ { path: "notes/a.txt", bytes: 4, sha256: "<64 lowercase hex>" } ] }`. `result` is a positive integer, `bytes` a
  non-negative one, `directory` one path segment the server chose.
* **What the agent asks.** For each file, `GET /machine/results/<result>/files?path=<path>` (the path URL-encoded as a form value) with `Authorization: Bearer <the
  machine's token>`. The answer is `200` with the file's bytes as the body and `X-Sha256`; anything else is a refusal, whose JSON `error` is passed on. A server that
  does not answer (or answers 5xx) is asked 3 times.
* **Where they go.** `<inputs directory>/<directory>/<path>`, the inputs directory being the run's own (`<repos>/inputs/<key>`, beside any checkouts, made by the agent
  and not removed). `directory` and every `path` are checked before anything is fetched: relative, no empty, `.` or `..` segment; one that fails is refused, not cleaned
  up. Nothing is written through a symlink. A file is written to `<its place>.partial` and moved into place only when its size and SHA-256 are what `files` said (what is
  verified is what was written, not the `X-Sha256` header); it is made read-only (`0444`). A file already there with that size and SHA-256 is not fetched again.
* **How the job or check is told.** A job: `{{LAB_INPUTS}}` in its instructions is replaced with the inputs directory, whether it holds checkouts, files or both. A
  check: its command is given `$FACTORY_IN`, the inputs directory, beside `$FACTORY_OUT`, only when the check has `inputs`.
* **All or nothing.** If any file cannot be fetched or does not match, nothing is queued or run: the `command_result` is `ok: false, class: "refused"` and its `error` names
  the file and why (`result 512's file b.txt is not what was said: its SHA-256 is ..., not ...`, `result 512's file d.txt could not be fetched: <the server's error>`,
  `result 512's file "../x" is not a relative path inside the inputs (no empty, . or .. segment)`). Files verified before the one that failed stay in the inputs directory.

Cases: `cases/queue_job/inputs_*.yml`, `cases/run_check/inputs_*.yml`.

### A check's whole output (2.16, capability `check_output`)

Whenever a check ends (passed, failed, stopped, or one that serves), the machine uploads its whole log, streamed from disk, to `POST /machine/check_artifacts` at the
reserved path `.gembani/check-output.log` (with `X-Sha256`), before the `check` event. The event keeps its 4,000-character `log` and adds `output_file: { path, bytes,
sha256 }` (absent if the upload failed, which is said in the machine's log); `files` still counts only `$FACTORY_OUT`'s. Cases: `cases/run_check/`.

### A run's files commit (2.18, capability `files_commit`)

`queue_job`'s `arguments` may hold `files_commit` beside `base_commit`: `{ parent, files: { path => text }, message, date, author: { name, email } }`, where `base_commit`
is the hash of that commit. The agent makes it in its own clone with no working tree (the parent's tree plus the files; author and committer both the `author`, at `date`,
an ISO 8601 time), and only if its hash is `base_commit` does it go on, the workspace then starting from it as from any base commit. A different hash is refused saying
both; a path that is not inside the repository (absolute, `..`, `.git`) or a file that is not text is refused; nothing is queued. The result adds `files_commit` (the
hash). Cases: `cases/queue_job/files_commit_*.yml`.

### A person's PRs, with the machine's own `gh` login (2.17, capability `pull_requests`)

`open_pr`, `ready_pr`, `retarget_pr` and `merge_pr` (and later `edit_pr` and `close_pr`, below), each given plain data. The agent runs `gh` once, as the login `gh` is
signed in as on that machine, against `-R owner/name`, from no checkout (the root directory), with `GH_PROMPT_DISABLED=1`. It never tries a write again and never forces
anything (no `--admin`, `--auto`, squash, rebase or branch deletion). Each answers in its `command_result` event (`{ key, ok: true, result }`, or `{ key, ok: false, class:
"refused", error }`; `class: "no_answer"` when a write did not end in 120 seconds, so it may have happened). `repository` is `owner/name`, `number` a positive integer.
Before each write it reads the PR (`gh pr view <number> -R <repository> --json ...`), for its URL and state. What GitHub refuses is the `error`, in its words after the
command: `gh pr merge: <what gh said>`.

* `open_pr` `{ repository, head, base, title, body, draft }`: `head` a `lab/pr-*` branch only and never `base`; `draft` false (true adds `--draft`). It asks `gh pr list
  -R <repository> --head <head> --state open --json ...` and answers with a PR already open for that head, else runs `gh pr create -R <repository> --head <head> --base
  <base> --title <title> --body <body>`. Result `{ number, url, opened, base, draft }`; `opened` is false for one already open, whose own `base` and `draft` are said.
* `ready_pr` `{ repository, number }`: `gh pr ready <number> -R <repository>`. Result `{ number, url, ready: true }`.
* `retarget_pr` `{ repository, number, base }`: `gh pr edit <number> -R <repository> --base <base>`, only when it is open against another base. Result `{ number, url,
  base, retargeted }`; `retargeted` is false when it was against that base already; one that is not open is refused.
* `merge_pr` `{ repository, number, head }`: `head` the full commit. `gh pr merge <number> -R <repository> --merge --match-head-commit <head>`. Refused, with nothing run,
  when the PR's head is another commit (`the head has moved: #7 is at <commit>, not <head>; nothing was merged`), and by GitHub when it moves under it. Result `{ number,
  url, merged: true, merge_commit }`, with `already: true` when it was merged at that head before (nothing is merged twice); `merge_commit` is null if GitHub could not be
  read after the merge.

`gh.login` (`gh api user --jq .login`, read each time capabilities are; null when `gh` is not signed in or GitHub does not say) is reported with them. Whether that login is
the person's own is the server's check: the agent only reports it. Cases: `cases/open_pr/`, `cases/ready_pr/`, `cases/retarget_pr/`, `cases/merge_pr/`.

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
* `bundled: true`: Paneyard is gembani's own, which knows no workspace but those `paneyard.workspaces`
  names (`[ { name, repositoryPath } ]`) and whose workspaces the agent makes itself, under `workspaces/`.
* `agent: fresh`: the agent has not run before the case, so what it says on starting (its
  capabilities, where origin stands) is in `then`. Otherwise it has run one turn with no commands.

### What a case checks

The agent takes turns until one sends nothing and no check is still running. Then:

1. **`then`** is exactly what the agent sent and asked, in order. An event is
   `{ kind, payload }` (its sequence number is only checked to count up by one). An upload is
   `{ launch, path, content }` for a job's file and `{ check, path, content }` for a check's. A
   `{ fetch: <path> }` is a file of a result it fetched from the server for `inputs`, and a
   `{ claim: { disk } }` is a call in that told the server how much room the disk has (only when it
   can say).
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
