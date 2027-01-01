# request_operator: a job's agent asks the operator and waits

A job's agent (Claude Code or Codex, on this machine's Paneyard) can call one tool, `request_operator(reason, secret_destination?)`, when it
cannot go on without a person: signing in to a real service, an MFA step, a decision that is theirs. The call stays
open; the operator answers or declines wherever Factory shows the request; the answer is the tool's result and the
agent carries on, in the same conversation, workspace and process. Nothing is specific to signing in.

It is an execution capability, not a workflow step: no workflow verb, `ask` is untouched, the job and the workflow keep
their normal lifecycle, and Paneyard is not changed and knows nothing but "the agent is waiting for a tool result".
The machine always calls out; nothing calls the machine. Credentials, sessions, browser state and transcripts stay here.

## What was built (gembani 2.20, capability `operator_requests`; claude jobs reach the tool since 2.22)

```
agent ──stdio──> gembani operator-mcp ──files──> gembani machine ──HTTPS (events)──> Factory
                 (OperatorMcp: blocks)   spool   (OperatorRequests)  <── command answer_operator_request
```

* `gembani operator-mcp` (`Gembani::OperatorMcp`): a stdio MCP server, plain Ruby, one tool. It writes
  `requests/<id>.json` into a spool directory (`~/.local/state/factory/operator`, `GEMBANI_OPERATOR_DIR`), then polls
  for `answers/<id>.json`. It never touches the network. A client cancellation (`notifications/cancelled`) or its input
  closing leaves `withdrawn/<id>.json`.
* `Gembani::MachineRole::OperatorRequests`: the agent's side. Each turn, before it takes commands, it collects new
  requests: a request of a run the agent follows (`State#watching`, which holds the job key Lab gave in `queue_job`)
  becomes an `operator_request` event; one of any other run is answered at once as `unknown_job`, so the agent is not
  left waiting for nobody. Requests are kept in the agent's state file, so a restart loses none and resolves none twice.
* The answer comes in through the command channel the machine already polls: `answer_operator_request`. The agent
  writes `answers/<id>.json`; the blocked call returns it.
* Ending: `cancel_job` (both branches), the run reaching an end in Paneyard, and a withdrawn call each end the job's
  open requests (`cancelled`, `job_ended`, `withdrawn`), which are said as `operator_request_ended`.

The wire is in `wire/` (cases `operator_request/*`, `answer_operator_request/*`; capability in `wire/capabilities.yml`).

## A request that takes a secret (gembani 2.29, capability `operator_secrets`)

`request_operator(reason, secret_destination?)`. With a destination the answer is a secret that this machine writes
for the job, so that the secret never passes through the job's agent and Factory does not keep it. The destination says
where, never a value:

* `{ kind: container_file, container, path }`: an absolute path in a Docker container the job started.
* `{ kind: workspace_file, path }`: a path in the job's own worktree (relative to it, or absolute under it), written with
  mode 0600. A path that leaves the worktree, by `..` or a symlink, is refused.

Anything else (a host path outside the workspace, an environment variable, a command line, another job's container) is
refused when the call is made, in plain words: the call returns an error, nobody is asked.

**Which containers are the job's own.** What this machine can verify is the label: the container must be running and
carry `gembani.run=<name of the folder in $PANEYARD_SCRATCH>` (the tool's description tells the agent so; start it with
`docker run --label gembani.run=...`). The process tree cannot be used (a container's processes are children of the Docker
daemon, not of the job) and a job need not mount its workspace. The label is checked at the request and again at the
delivery. It stops a mistake (another job's container, one nobody labelled); it does not stop a job that labels
another job's container on purpose, which any process of the machine's user could do anyway.

**The wire: a command of its own.** The operator's secret arrives as `deliver_operator_secret`, not as a field of
`answer_operator_request`. That op's `response` is stored in the state, written to the answer file and returned to the agent;
a second op lets the secret be an argument that nothing else touches, and lets `answer_operator_request` refuse a secret
request answered with text. The agent writes it once (`docker exec -i <container> sh -c 'umask 077; cat > "$1"' sh <path>`,
the secret on stdin; or a 0600 file), forgets it, and says `delivered` or `undeliverable` with why, with no value, in the
command's result, the `operator_request_ended` event and the call's answer. The `operator_request` event names the
destination in words (`secret_to.says`). Details and cases: `wire/README.md`.

The tool tells the job's agent: delivered (it did not see the value), declined, refused (with why), or undeliverable (with
why, and that it may call again with another destination).

What this does not do: the value is in the command's arguments while it travels from Factory to this machine, and Factory's
side must not keep them (Lab's half); a secret written to a file is as safe as that file.

## Findings

### How a job's worker gets a job-scoped MCP config (Paneyard at 651414a, read, not changed)

Read in `app/services/orchestrator/runner/session_args.rb`, `runner/process.rb`, `docs/process-backend.md`.

* **claude** is started as `claude -p --input-format stream-json ... --mcp-config <runtime>/<run id>/mcp.json
  --strict-mcp-config`. `--strict-mcp-config` makes it ignore every other MCP configuration: the workspace's
  `.mcp.json`, the user's `claude mcp add -s user`, plugins. The only file it reads is Paneyard's own `mcp.json`,
  which holds just the `paneyard` server and is written by Paneyard at `open`, then read by claude at start.
* **codex** is started as `codex exec --json ... -c mcp_servers.paneyard.url=... -C <worktree>`. Codex does not have a
  strict mode, so its own `~/.codex/config.toml` `[mcp_servers.*]` is honoured (and, where the folder is trusted, which Paneyard arranges through `CodexTrust`, a project's `.codex/config.toml`: not tried;
  a worktree is made fresh from the base branch anyway). Codex is believed to give its MCP servers a filtered environment, so
  `PANEYARD_SCRATCH` is forwarded explicitly (`env_vars = ["PANEYARD_SCRATCH"]`); that and the registration below were not run
  against a real Codex.
* (When this was written there was no job argument for extra MCP servers; there now is: `queue_run`'s `extraMcpServers`, which gembani 2.34 sets to `["request_operator"]` for every job on its own Paneyard.) Paneyard's
  environment variables that bear on it (`PANEYARD_PROCESS_AGENT`) replace the agent command altogether. Paneyard's own
  variables are also dropped from what gembani passes it. A `claude` earlier on `PATH` is not a way either: Paneyard
  puts the operator's login-shell `PATH` (`ShellEnvironment`) before its own.
* **Conclusion: for claude, a Paneyard change is necessary; for codex it is not.** Made in 2.22. See
  "What Paneyard needed" below. Before that `gembani operator-mcp` is wired into a job only where the agent's CLI
  reads a config gembani can write without Paneyard: Codex, by registering the server once
  (`codex mcp add request_operator --env GEMBANI_OPERATOR_DIR=... -- gembani operator-mcp`, plus
  `tool_timeout_sec` below). The machine's half (events, command, capability) is complete and tested with the tool as it
  will be called.

### How the tool identifies its job

Paneyard gives every job's agent `PANEYARD_SCRATCH` (and `TMPDIR`): `<runtime root>/scratch/<run id>`, the run id
sanitized with `gsub(/[^A-Za-z0-9._-]/, "_")`. The tool sends that name as `run`. It cannot know Lab's job key, but the
agent can: `queue_job` records `State#watching[run_id] = { launch: <the key Lab gave>, workspace, via }`, and the agent
matches the sanitized names. So a request is tied to exactly one job and, by being reported over this machine's own token,
one machine. A request from a run the agent does not follow gets no event. `GEMBANI_OPERATOR_RUN` overrides the run
(for a wrapper, and for tests). The worktree path is the fallback if ever needed (Paneyard's `get_run` shows it).
Not verified live: that Claude Code passes `PANEYARD_SCRATCH` through to a stdio MCP server (it passes its environment
by default; this is the documented behaviour, not exercised here).

### Long-running tool calls

Both CLIs time out MCP tool calls, so the request must be configured for this server only:

* **Claude Code 2.1.358**: `MCP_TOOL_TIMEOUT` (ms) is the global default; the binary's own text for a per-server limit says
  it "overrides the MCP_TOOL_TIMEOUT environment variable for this server. Hard wall-clock limit per call; progress
  notifications do not extend it", read as the `timeout` (ms) key of the server's entry in the MCP config. Set it above
  the job's `timeoutMinutes` (below), e.g. `"timeout": 14400000`. Not exercised live.
* **Codex 0.171**: `tool_timeout_sec` per server in `[mcp_servers.<name>]` (documented default 60 s), e.g.
  `tool_timeout_sec = 14400`. Not exercised live.
* If the client gives up anyway, it sends `notifications/cancelled`; the tool withdraws the request (`withdrawn`), so the
  operator is not left with a request nobody waits for.

### Paneyard's job timeouts and idle detection

A process-backend job gets `timeoutMinutes` 240 by default (`JobConfig`, max 7 days), a wall-clock limit on the session's
slot, not an idle limit. The agent blocked in a tool call is, to Paneyard, a stream-json turn with no `result` yet,
which it reports as `working` (docs/process-backend.md, "agent status"): nothing times out except the job's own limit.
So the wait counts against `timeoutMinutes`; a caller who expects to wait long should queue the job with a larger
one. The slot is held while waiting (accepted by the task). Read from the source, not run.

### The wire

Everything is in `wire/cases`; names are plain:

* event `operator_request`: `{ launch, request_id, reason }`. `launch` is the key Lab gave in `queue_job`;
  `request_id` is `req-` and 16 hex digits, made by the tool, stable and unique per call; sent once.
* event `operator_request_ended`: `{ launch, request_id, ended }`, `ended` one of `answered`, `declined`, `cancelled`,
  `job_ended`, `withdrawn`. Sent once, after the end. For `answered` and `declined` it follows the command's result.
* command `answer_operator_request`: `{ launch, request_id, answer, response }`; `answer` is `answered` or `declined`;
  `response` is text of at most 4000 characters (may be empty). Result `{ resolved, state }`: `resolved: true` the first time
  (and when the very same command is handed out again), `resolved: false` with the `state` it was already ended in when
  it is a second, different answer or comes after the request ended. A request the machine never had, or one of another
  job, or a malformed argument, is a refusal. At-most-once: only an open request takes an answer.
* cancellation: Lab already sends `cancel_job` for the run; the machine ends the job's open requests itself, so Lab need
  send nothing more. A job that ends by itself does the same.
* capability `operator_requests`, since 2.20, in the `machine` event. Reporting it says the wire above works; it does not
  say the job's agent has the tool (see below).
* machine-initiated throughout: events go up with the existing numbered, retried outbox (the server being away delays
  them, and a lost answer re-sends them), and the answer arrives with the existing command poll.

Lab's rules, not gembani's, but the cases assume them: no secret in `response`; show `reason` as the machine's agent's
words, not Factory's.

### The dashboard

`gembani dashboard` could list `OperatorRequests#open` and answer by calling `answer` directly (same state file and
spool, so the blocked call returns the same way). Not built: it is optional, and it would write the state file from a
second process, which needs a lock the file does not have.

## What Paneyard needed (done: Paneyard 2661532, run 713)

Claude's `--strict-mcp-config` keeps every server but Paneyard's own out of a job. Paneyard now takes extra MCP servers
for its jobs: the Paneyard process's `PANEYARD_EXTRA_MCP_SERVERS` names a JSON file `{"mcpServers": {...}}`, merged into
each job's `mcp.json` (claude; `paneyard` wins a name clash) and added as `-c mcp_servers.<name>...` (codex), with
`PANEYARD_SCRATCH` given to each server. A bad file is logged and ignored. An older Paneyard ignores the variable.

## How a claude job gets the tool (gembani 2.22)

gembani's own Paneyard (`OwnPaneyard`, pinned at 2661532) is started with `PANEYARD_EXTRA_MCP_SERVERS` set to
`<state>/extra_mcp_servers.json` (default `~/.local/state/gembani/paneyard/`), which `gembani work` writes at each start:

```json
{"mcpServers":{"request_operator":{"command":"<this gembani>","args":["operator-mcp"],
  "env":{"GEMBANI_OPERATOR_DIR":"<the machine agent's spool>"},"timeout":14400000}}}
```

From 2.34 the machine agent also queues every job with `extraMcpServers: ["request_operator"]` (and `sessionTools: report`), so `request_operator` is the only extra server a job gets, whatever the server asked.

So every job of that Paneyard, claude or codex, can call `request_operator`; the 4 h `timeout` matches the default
`timeoutMinutes`. Not exercised against a real claude. A machine on its own Paneyard (`--own-paneyard`) is not given this:
use the Codex note below, or set the variable for that Paneyard yourself.

## Use

On gembani's own Paneyard nothing is needed (above). On a machine whose jobs run Codex on another Paneyard: `codex mcp add request_operator -- <path to gembani> operator-mcp`, then in
`~/.codex/config.toml` under `[mcp_servers.request_operator]`: `tool_timeout_sec = 14400` and
`env_vars = ["PANEYARD_SCRATCH"]`. Any job started by `gembani machine` can then call `request_operator`; one started by
hand gets an error result saying there is no operator to ask.
