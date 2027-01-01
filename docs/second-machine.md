# A second machine on the same computer, whose jobs run in boxes

One computer, one user, two machines of yours at the server: the one you have (`gembani work`, its jobs' agents run on the
computer), and a second **instance** beside it whose jobs' agents each run in a box its provider makes, never on the computer.
The second shares nothing with the first but the program file (README, "Two instances on one computer"), and is taken
away again without touching the first. The instance is called `box` here; any name of letters, digits, `-` and `_` will do.

Needs gembani 2.33 or later (`gembani version`), a provider of agent boxes (`docker`, built in, or a plug-in program: README,
"Agents in boxes"; `docs/environment-plugins.md`, "Agent boxes"), and a Claude subscription you are signed in to on this computer.

Nothing below changes the first machine: every command names the instance, and a command without `--instance` is the first's.

## 1. Sign the second instance in

```sh
gembani --instance box login https://<factory>
```

It suggests the machine name `<hostname>-box` (`--name NAME` to choose another) and shows a one-time code: approve it on the
server's Machines page, signed in with GitHub as yourself. The server sees one machine per login, so this is a second machine
of the same person; nothing on the wire carries the instance. The login is kept in `~/.config/gembani-box/machine.env`, readable
by you alone.

## 2. Its `machine.env`

Add to `~/.config/gembani-box/machine.env` (never to the first's, `~/.config/gembani/machine.env`):

```sh
GEMBANI_AGENT_BOXES=plugin                      # the switch: each job's agent runs in a box, never on this computer (docker: a container here, built in)
GEMBANI_CLAUDE_TOKEN=...                        # what `claude setup-token` prints, run signed in to the SAME Claude account as this computer's `claude`
GEMBANI_ENVIRONMENTS=plugin                     # its checks run in boxes too (a separate switch: leave it out and its checks that name an environment are refused)
GEMBANI_ENVIRONMENTS_PLUGIN=/absolute/path/to/the/provider/program
GEMBANI_PANEYARD_SLOTS=2                        # jobs at once in this instance (default 2): each is one box; the first instance has its own
GEMBANI_DASHBOARD_PORT=4712                     # only if the first's machine.env fixes a port too: each instance needs its own
```

and the provider program's own lines (which provider, its token, its region, where a box goes when there is no room): they are in
that program's README, and go in this same file. gembani gives the program every `GEMBANI_` line of this file except
`GEMBANI_CLAUDE_TOKEN`, which no plug-in program is ever given. These settings are read from `machine.env` alone, never from the
environment of a process.

The token is your own subscription: whoever holds it can do with Claude what you can, until you revoke it. It is written into each
box (a file of the box's user, mode 0600, from stdin), and is in no image, log, event or argument. With a provider whose boxes are
reached only through its API, the token passes through that API to reach the box: its README says so.

## 3. Start it as a service

```sh
gembani --instance box work --install
```

writes a second unit, `~/.config/systemd/user/gembani-work-box.service` on Linux (`journalctl --user -u gembani-work-box` is its log)
or `~/Library/LaunchAgents/com.gembani.work.box.plist` on a Mac (log: `~/Library/Logs/gembani-work-box.log`). The first's unit
(`gembani-work.service`, `com.gembani.work`) is not read or written. Run it by hand instead with `gembani --instance box work`.

## 4. What `gembani --instance box status` must say

```sh
gembani --instance box status
```

- its first line ends `, instance box`;
- `Agent boxes: each job's agent runs in a <provider> box made for it (...); this machine does every fetch, push and PR write as before.`
  If it says instead `Agent boxes: <why>. This machine reports that it cannot run jobs now ...`, put right what it names (the
  token, the program's path, the provider's own settings) and start the service again: a machine set to boxes never runs an agent
  on the computer instead;
- `Agent boxes: the boxes this machine makes carry the owner `agent-<12 characters>` (...)`: note it, it is what to look for at the
  provider when the machine is taken away (step 10);
- under `Other instances on this computer`, the unnamed instance with `its `work` holds its lock (it runs)`: the first is untouched.

`gembani status` (the first) names `instance box` the same way.

## 5. What to check on the server's Machines page

- two machines of one person: the first, and `<hostname>-box`, both green ("Can run work now");
- in the second's section: `Its jobs run in boxes its provider makes (<provider>), never on the computer.` and what such a machine
  does not do (codex or opencode jobs above all);
- under it, the provider's reading once it answers: how many boxes it holds, its vCPUs against the limit where the provider tells
  one, its counts and last error. An agent's box is named there by its job, with a link;
- a machine that cannot make boxes says `It cannot run jobs now: <why>` there, amber, and is handed no job until it can.

## 6. One Claude subscription, one line

On Settings → Execution budgets, add the second machine as a source of the **same** pool as the first, with the same driver
(`claude`), and change nothing else. The page then says the two are `paced as one account`. This holds only if
`GEMBANI_CLAUDE_TOKEN` (step 2) is of the same Claude account as this computer's `claude` login: a box's agent spends the token's
subscription, while the usage the machine reports is what its own Paneyard reads of this computer's `claude` login, which both
instances share. In no pool, the second's jobs start unpaced and the first's pool does not count them; in a pool of its own, the
one subscription is paced twice (the page warns).

## 7. Send one run to it

- the Start form: choose `<hostname>-box` in **Machine** (the first choice, "chosen for you", is the rule's: your machine with the
  fewest unfinished jobs);
- or `start_run` with `machine: "<hostname>-box"` (by its name as the Machines page shows it, or its id as `"#12"`).

The run says `runs on <hostname>-box`; every job, check and later run of it stays there. Its job's page then shows, under "Ran
on", `its agent ran in a box: environment <name> (<provider>), box <id>, ready in N s`, with the provider that really made the box
(an overflow provider's, when the first had no room), and the run's step line says the same. While the job runs, the Machines page
lists its box under the second machine.

A run told to go to a machine that takes no new job now (it waits to move to a newer gembani, or cannot run jobs now) is started
and waits there, saying why. Left to the rule, such a machine is passed over while another of yours takes the run. A job whose
agent is not `claude` is refused on a machine of boxes, in words.

## 8. How updates reach both

There is one program file (`~/.local/share/gembani/client/gembani`) and two instances.

- By themselves: each `work` asks once a minute whether the server has a newer gembani, and on finding one takes no new job or
  check, keeps calling in, and moves once nothing of **its own** runs. The Machines page says `waits to move to gembani X: N jobs,
  M checks still running` for it meanwhile, and new runs go to the other. The first to move replaces the file; the other finds the
  file newer than the code it runs and moves by the same rule.
- By hand: `gembani update` (from either) replaces the file and starts the other instances' services again, or says why not
  (a job queued or running in that instance's Paneyard), naming each.

## 9. What is in a box, and what the computer still carries

**In a box, while its job runs:** the job's repositories as worktrees (each from a bundle, no remote), its brief, brief files and
input files, the operator's secrets delivered to that job, and the one Claude token. No `gh`, no GitHub login, no machine token,
no provider token. A box is one job's: never kept, checkpointed after anything was put in it, or given to another job.

**How it is destroyed:** when the job's wrapper ends, however it ends, a reaper process has the provider remove the box; the
machine's agent asks every two minutes for every box of its owner that no live job holds to be removed; and no box outlives
`GEMBANI_AGENT_BOXES_MAX_AGE` (6 hours unless set) whatever holds it. If the computer never comes back, a box ends at that age by
the provider's own means (README, "How a box is destroyed").

**On the computer, still:** the machine agent and the instance's own Paneyard (two processes, and a wrapper and a reaper for each
running job), the plug-in program (one for the checks, one for the agents' tidy, and one more for each running job's box), and **the disk**: the instance's bare
clones of every project (`~/.local/share/factory-box/repos/`), its Paneyard workspaces with a worktree of each repository for each
job (`~/.local/share/gembani-box/paneyard/workspaces/`), each job's scratch and brief folders and logs
(`~/.local/state/gembani-box/paneyard/`), and the input files of the results its runs take. The agent's CPU and memory are the
box's; fetching, bundling, copying work in and out, pushing and every PR write are the computer's.

## 10. Taking it away again

With no run on it (`gembani --instance box status` lists none; stop or wait for what it has):

```sh
gembani --instance box work --uninstall     # stops and removes only gembani-work-box.service / com.gembani.work.box
gembani --instance box logout               # revokes the machine at the server and forgets its token here (or Revoke on the Machines page)
```

Then its boxes: each was removed when its job ended, and nothing of this instance sweeps once its `work` is stopped. Look at the
provider for anything carrying the owner that step 4 noted (`agent-<12 characters>`; at a provider with tags, the tag
`gembani-owner-agent-<12 characters>`, and for its checks' boxes `gembani-owner-<12 characters>`), and delete what is there;
`~/.local/state/factory-box/agent-boxes/` holds a record (the box's id) of each one not yet known to be gone. With `docker`:
`docker ps -a --filter label=io.gembani.machine=agent-<12 characters>`.

On Settings → Execution budgets, take the machine out of the pool's sources.

Then its directories, these five and nothing else:

```sh
rm -rf ~/.config/gembani-box \
       ~/.local/state/factory-box ~/.local/state/gembani-box \
       ~/.local/share/factory-box ~/.local/share/gembani-box
```

(and `claude mcp remove gembani-box` if Claude Code was ever connected through this instance with `setup`). Left as they are,
because the first machine uses them: `~/.config/gembani`, `~/.local/state/factory`, `~/.local/state/gembani`,
`~/.local/share/factory`, `~/.local/share/gembani` (the program, the launcher `~/.local/bin/gembani`, Paneyard's `versions/` and
`runtime/`), `~/.config/factory/commands.yml` and the skill. `gembani status` then names no other instance.
