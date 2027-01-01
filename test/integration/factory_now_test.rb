require_relative "../test_helper"

# `gembani status` and `gembani dashboard`, run as programs against a stand-in Paneyard,
# with a stand-in Lab, none at all, or one that never answers.
class FactoryNowTest < ClientTest
  LAB_KEY = "lab-20260101-000000-aaaa".freeze

  # Paneyard's /mcp/admin tools, from a fixed picture of a machine.
  class FakePaneyard
    attr_reader :calls, :heads, :server
    attr_accessor :limit, :queued_status, :lines, :usage, :agent_status, :idle
    # Laid over the running job: what list_runs and get_run say, and what only get_run does.
    attr_accessor :reported, :detail
    # A fresh Paneyard has no workspace; list_runners says the capacity then (or, older, nothing).
    attr_accessor :fresh, :capacity
    # The transcript as Paneyard holds it: `cut` lines it left out at the start, `fail_reads` an error for every read.
    attr_accessor :cut, :fail_reads
    # The session's structured events (Paneyard's `eventsFrom`: schema 1) of every run, `exited` once over, `source` of them,
    # `many` running jobs in all (the first is the usual one) and `finished_many` finished ones (default: the one).
    attr_accessor :events, :exited, :source, :many, :finished_many

    def initialize(checkout, worktree)
      @checkout = checkout
      @worktree = worktree
      @limit = 1
      @queued_status = "queued"
      @agent_status = "working"
      @reported = {}
      @detail = {}
      @lines = [ "older line", "\e[31mred\e[0m line\a", "newest <script>line" ]
      @events = [ { "kind" => "input", "text" => "Do the thing" }, { "kind" => "message", "text" => "newest <script>line" } ]
      @source = "process_stream"
      @many = 1
      @finished_many = 1
      @calls = []
      @heads = []
      @server = FakeServer.new do |_, path, head, body|
        @heads << head
        next [ 404, {} ] unless path == "/mcp/admin"

        params = JSON.parse(body)["params"]
        @calls << [ params["name"], params["arguments"] ]
        said = send(params["name"], params["arguments"])
        [ 200, { "jsonrpc" => "2.0", "id" => 1, "result" => { "structuredContent" => said, "isError" => said.key?("error") } } ]
      end
    end

    def url = server.url
    def changes = calls.map(&:first) & %w[cancel_run close_session queue_run send_session_message]

    private

    def list_workspaces(_) = { "workspaces" => fresh ? [] : [ { "name" => "sim", "repositoryPath" => @checkout } ] }
    def list_runners(_) = { "runners" => [ { "name" => "local", "kind" => "local" }, { "name" => "laptop", "kind" => "remote" } ], "capacity" => capacity }.compact
    def cancel_run(_) = {}
    def close_session(_) = {}

    def get_subscription_usage(arguments)
      return { "error" => "subscription_usage_unavailable", "message" => "no codex here" } if arguments["driver"] == "codex"

      { "observedAt" => Time.now.utc.iso8601, "windows" => [ { "id" => "weekly", "usedFraction" => 0.25, "resetAt" => (Time.now + 7200).utc.iso8601 } ] }
    end

    def running(number = 1)
      return running_more(number) if number > 1

      { "runId" => "run-20260101-000001-aaaa", "status" => "running", "driver" => "claude", "model" => "opus", "runner" => "local",
        "clientKey" => LAB_KEY, "task" => "Lab launch #{LAB_KEY}: build: Make the thing", "startedAt" => (Time.now - 600).utc.iso8601,
        "backend" => "process",
        "session" => { "agentStatus" => agent_status, "attach" => { "command" => "paneyard attach run-20260101-000001-aaaa" }, "usage" => usage }
          .merge(reported.fetch("session", {})).compact }.merge(reported.except("session"))
    end

    # The job number `number` of `many`: as the first, with a run id and title of its own.
    def running_more(number)
      running.merge("runId" => format("run-20260101-0001%02d-aaaa", number), "clientKey" => nil, "task" => "Job number #{number}",
        "startedAt" => (Time.now - 600 + number).utc.iso8601, "session" => { "agentStatus" => agent_status })
    end

    def all_running = (1..many).map { |number| running(number) }

    def queued
      { "runId" => "run-20260101-000002-bbbb", "status" => queued_status, "driver" => "codex", "runner" => "local", "task" => "Wait your turn" }
    end

    def waiting
      { "runId" => "run-20260101-000003-cccc", "status" => "queued", "driver" => "claude", "task" => "After the thing",
        "dependencies" => { "state" => "waiting", "reason" => "Waiting for run-20260101-000001-aaaa to be merged into `main`." } }
    end

    def elsewhere
      { "runId" => "run-20260101-000004-dddd", "status" => "running", "runner" => "laptop", "task" => "On the laptop" }
    end

    def done(number = 0)
      { "runId" => format("run-20260101-0000%02d-eeee", number), "status" => "completed", "runner" => "local", "task" => number.zero? ? "Done before" : "Done before #{number}",
        "startedAt" => "2026-01-01T10:00:00Z", "stoppedAt" => format("2026-01-01T10:%02d:00Z", 7 + number),
        "session" => { "outcome" => "done", "usage" => { "costUsd" => 1.5 } } }
    end

    def all_done = (0...finished_many).map { |number| done(number) }

    def list_runs(arguments)
      runs = idle ? [] : [ *all_running, queued, waiting, elsewhere ]
      runs += all_done if arguments["includeFinished"]
      # As Paneyard: the newest first (those in flight are newer than the finished), at most `limit` of them (20 when none is given).
      { "runs" => runs.first((arguments["limit"] || 20).to_i.clamp(1, 100)), "capacity" => { "limit" => limit, "inFlight" => 2 } }
    end

    # As Paneyard answers it: from the position asked (clamped; negative counts from the end), at most 500 lines.
    def get_run(arguments)
      run = [ *all_running, queued, waiting, *all_done ].find { |found| found["runId"] == arguments["runId"] }
      return events_of(run, arguments["eventsFrom"]) if arguments["eventsFrom"]
      return run unless arguments["transcriptFrom"]
      return { "error" => "transcript_unavailable", "message" => "the transcript is unavailable" } if fail_reads
      return run.merge("worktree" => @worktree) if run["backend"] == "herdr" # a herdr job has no transcript for Paneyard to give

      start = arguments["transcriptFrom"]
      first = [ [ start.negative? ? [ lines.size + start, 0 ].max : start, cut.to_i ].max, lines.size ].min
      shown = lines[first, 500]
      run.merge("worktree" => @worktree, "transcript" => { "from" => first, "next" => first + shown.size, "lines" => shown,
        "agentStatus" => agent_status, "exited" => run["status"] == "completed" }).merge(run["runId"] == running["runId"] ? detail : {})
    end

    # As Paneyard answers `eventsFrom`: from the position (clamped; negative counts from the end), at most 500 events, each with its seq.
    def events_of(run, start)
      return { "error" => "events_unavailable", "message" => "the events are unavailable" } if fail_reads

      all = events.each_with_index.map { |event, seq| { "seq" => seq, "at" => nil }.merge(event) }
      first = [ [ start.negative? ? [ all.size + start, 0 ].max : start, 0 ].max, all.size ].min
      shown = source ? all[first, 500] : []
      found = { "schema" => 1, "from" => first, "next" => first + shown.size, "events" => shown, "agentStatus" => agent_status,
                "exited" => exited || run["status"] == "completed", "source" => source }
      found["reason"] = "the CLI has no log file" unless source
      run.merge("worktree" => @worktree, "events" => found).merge(run["runId"] == running["runId"] ? detail : {})
    end
  end

  def setup
    checkout = File.join(@sandbox, "checkout")
    @worktree = File.join(@sandbox, "worktree")
    git = [ "git", "-c", "user.name=t", "-c", "user.email=t@example.invalid" ]
    system(*git, "init", "--quiet", checkout, exception: true)
    system(*git, "-C", checkout, "commit", "--quiet", "--allow-empty", "-m", "x", exception: true)
    system(*git, "-C", checkout, "worktree", "add", "--quiet", "--detach", @worktree, exception: true)
    system(*git, "-C", checkout, "worktree", "add", "--quiet", "--detach", "#{@worktree}-left-behind", exception: true)
    @paneyard = FakePaneyard.new(checkout, @worktree)
    # A PATH of a bare machine: Ruby, git and df, and no gh, claude, codex or version-manager shim for
    # `status` to ask (each is a process, and a shim for node starts a shell script of dozens more).
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    { "ruby" => RbConfig.ruby }.merge(%w[git df].to_h { |name| [ name, ENV["PATH"].split(File::PATH_SEPARATOR).map { |dir| File.join(dir, name) }.find { |path| File.executable?(path) } ] })
      .each { |name, path| File.symlink(path, File.join(tools, name)) }
    @env = { "PANEYARD_URL" => @paneyard.url, "GEMBANI_PANEYARD" => "own", "PATH" => tools }
    closed = TCPServer.new("127.0.0.1", 0)
    @nowhere = "http://127.0.0.1:#{closed.addr[1]}"
    closed.close
  end

  def teardown
    if @dashboard
      Process.kill("TERM", @dashboard.pid)
      @dashboard.close
    end
    @paneyard.server.stop
    @lab&.stop
    @deaf&.close
  end

  # Paneyard's events (schema 1) for a tool call, and for the other kinds the line reads.
  def call(name, **input) = { "kind" => "tool_call", "id" => "t1", "name" => name, "input" => JSON.parse(JSON.generate(input)) }
  def said(text) = { "kind" => "message", "text" => text }
  def result(text = "ok") = { "kind" => "tool_result", "id" => "t1", "ok" => true, "text" => text }
  def turn_end = { "kind" => "status", "state" => "turn_end" }

  def doing(*events) = Gembani::Doing.line(events, "/work/tree")

  test "the line says the command a Bash call runs, cut" do
    bash = call("Bash", command: %(cd a && bin/rails test 2>&1 | grep "x" \\n\nhead), description: "Run")
    assert_equal %(running `cd a && bin/rails test 2>&1 | grep "x" \\n head`), doing({ "kind" => "status", "state" => "session" }, bash)
    long = doing(call("Bash", command: "echo #{'>' * 400}"))
    assert_match(/\Arunning `echo >+…`\z/, long)
    assert_operator long.length, :<, 120
    assert_equal "running `bin/test`", doing(call("command_execution", command: "bin/test"), result)
  end

  test "the line says what is edited, read or searched for, by its path in the worktree" do
    assert_equal "editing lib/client_source.rb", doing(call("Edit", replace_all: false, file_path: "/work/tree/lib/client_source.rb", old_string: "a" * 400))
    assert_equal "reading app/models/launch.rb", doing(call("Read", file_path: "/work/tree/app/models/launch.rb"), result("1\tclass Launch"))
    assert_equal "searching for def <=>", doing(call("Grep", pattern: "def <=>"))
    assert_equal "editing a/b.rb", doing(call("file_change", changes: [ { "path" => "/work/tree/a/b.rb", "kind" => "update" } ]))
    assert_equal "using get_run", doing(call("mcp__paneyard__get_run", runId: "x"))
    assert_equal "using search", doing(call("docs.search", query: "x"))
    assert_equal "using Bash", doing({ "kind" => "tool_call", "id" => "t", "name" => "Bash", "input" => "{\"command\":\"#{'x' * 20}" }), "a clipped input (a string) says the name only"
  end

  test "the line says thinking, writing or done when the last thing is not a tool call" do
    read = call("Read", file_path: "a.rb")
    assert_equal "thinking", doing({ "kind" => "input", "text" => "Do the thing" })
    assert_equal "thinking", doing(read, { "kind" => "thinking", "text" => "hm" })
    assert_equal "writing its answer", doing({ "kind" => "status", "state" => "session" }, said("Here is what I found."))
    assert_equal "writing its answer", doing(read, result("long output"), said("Now the fix."))
    assert_equal "reading a.rb", doing(said("First I read it."), read, result)
    assert_equal "its turn has ended", doing(read, result, turn_end)
    assert_nil doing
    assert_nil doing({ "kind" => "status", "state" => "session" }, result, { "kind" => "note", "topic" => "raw", "text" => "x" })
  end

  test "status and the dashboard say what a running job is doing, decoded, and never 0 turns" do
    fake_lab
    @paneyard.events = [ call("Bash", command: "bin/rails test 2>&1 | tail -15") ]
    @paneyard.usage = { "turns" => 0, "inputTokens" => 0, "outputTokens" => 0 }
    said = status
    assert_match "now: running `bin/rails test 2>&1 | tail -15`  (first turn, 10m so far, tokens and cost not known until it ends)", said
    assert_match "| running `bin/rails test 2>&1 | tail -15`", said
    assert_no_match(/u003e|0 turns/, said)

    @paneyard.usage = { "turns" => 2, "costUsd" => 0.4 }
    said = status
    assert_match(/working  for 10m  \$0\.40\n/, said)
    assert_no_match(/first turn/, said)
  end

  def lab_at(url) = @env.merge!("GEMBANI_URL" => url, "GEMBANI_TOKEN" => "secret-token")

  def status(*arguments)
    said, status = Open3.capture2e(@env, "ruby", PROGRAM, "status", *arguments)
    assert status.success?, said
    said
  end

  # A Lab whose `get` and `lab_overview` answer as LabTools does.
  def fake_lab(waits: [], overview_error: nil, budget: nil, graph: nil, runs: {})
    @budget = budget
    @graph = graph
    @runs = runs
    @asked = []
    @waits = waits
    @lab = FakeServer.new do |_, path, _, body|
      case path
      when "/client/version" then [ 200, { "version" => Gembani::VERSION, "oldest" => "1.0" } ]
      when "/machine/repositories" then [ 200, { "machine" => "box", "repositories" => [ { "name" => "sim", "base_branch" => "main", "origin" => "" } ] } ]
      when "/mcp"
        params = JSON.parse(body)["params"]
        arguments = params["arguments"]
        overview = params["name"] == "lab_overview"
        @asked << (overview ? { "kind" => "lab_overview" } : arguments)
        next [ 200, { "jsonrpc" => "2.0", "id" => 1, "result" => { "content" => [ { "type" => "text", "text" => overview_error } ], "isError" => true } } ] if overview && overview_error

        said = overview ? { "waits_on_you" => @waits } : lab_get(arguments)
        [ 200, { "jsonrpc" => "2.0", "id" => 1, "result" => { "structuredContent" => said, "isError" => false } } ]
      else [ 404, {} ]
      end
    end
    lab_at(@lab.url)
  end

  def lab_get(arguments)
    case arguments["kind"]
    when "execution_budget"
      @budget || { "pools" => [ { "pool" => "max", "active_concurrency" => 1, "target_concurrency" => 2, "windows" => [ { "id" => "weekly", "used_fraction" => 0.4 } ] } ],
        "budget_blocked" => [ { "key" => "lab-mine", "title" => "Needs budget", "run_id" => 8, "pool" => "max" },
          { "key" => "lab-theirs", "title" => "Another machine's", "run_id" => 9, "pool" => "max" } ] }
    when "launch"
      { "key" => arguments["key"], "title" => "t", "state" => "running", "url" => "https://lab.example/launches/#{arguments['key']}",
        "machine" => arguments["key"] == "lab-theirs" ? "other" : "box", "spent" => "0 turns",
        "then" => (arguments["key"] == LAB_KEY ? [ { "key" => "lab-after", "title" => "Then check it", "state" => "held" } ] : nil) }
    when "work_graph" then { "work" => @graph || [ { "run_id" => 7, "standing" => "running" } ] }
    when "workflow_run" then @runs[arguments["run_id"]] || { "run_id" => arguments["run_id"], "last_change_at" => (Time.now - 7200).utc.iso8601, "title" => "The thing", "url" => "https://lab.example/workflows/runs/7", "steps" => [ { "piece" => "make", "key" => LAB_KEY } ] }
    end
  end

  test "status shows Paneyard's side alone when Lab cannot be reached" do
    lab_at(@nowhere)
    said = status
    assert_match "Lab: Factory could not be reached at #{@nowhere}", said
    assert_match "Paneyard's side alone", said
    assert_match "Slots: 2 of 1 in use (1 on other machines)", said
    assert_match(/Running \(1\):\n  sim  build: Make the thing\n.*claude\/opus  working  for 10m/, said)
    assert_match "| > Do the thing", said
    assert_no_match(/[\e\a]/, said)
    assert_match "attach: paneyard attach run-20260101-000001-aaaa", said
    assert_match(/Wait your turn\n.*no slot: 2 of 1 in use/, said)
    assert_match(/After the thing\n.*after another job: Waiting for run-20260101-000001-aaaa/, said)
    assert_no_match(/On the laptop/, said)
    assert_match "Subscription, claude: weekly 25% (resets in 1h", said
    assert_match "No codex subscription window", said
    assert_match "Worktrees: sim 2 (1 with no live job)", said
    assert_match(/done  sim  Done before\n.*took 7m, cost \$1.50/, said)
    assert_match "Factory's projects are not known", said
    assert_empty @paneyard.changes, "status only reads"
    assert_no_match(/secret-token|Authorization/i, @paneyard.heads.join, "the Lab token never goes to Paneyard")
  end

  test "status says the slots of a Paneyard with no workspace yet, or that it does not know them" do
    lab_at(@nowhere)
    @paneyard.fresh = true
    @paneyard.capacity = { "limit" => 2, "inFlight" => 0 }
    assert_match "Slots: 0 of 2 in use\n", status
    @paneyard.capacity = nil
    assert_match "Slots: not known (Paneyard did not say).", status
  end

  test "status says which log lines it was asked for, and why a job is queued when slots are free" do
    @paneyard.limit = 10
    said = status("--lines", "1")
    assert_match "| newest <script>line", said
    assert_no_match(/Do the thing/, said)
    assert_match(/Wait your turn\n.*next for a free slot/, said)
    assert_match "Lab: not signed in to Factory", said
  end

  test "status lays Lab's run, piece, pool and held jobs over Paneyard's" do
    fake_lab
    said = status
    assert_match "Lab run #7 The thing, piece make: https://lab.example/workflows/runs/7", said
    assert_match "Budget pool max: 1 active of 2 allowed now; weekly 40%", said
    assert_match(/Needs budget\n    pool max has a slot: it starts at Lab's next look  https:\/\/lab\.example\/launches\/lab-mine/, said)
    assert_match(/Then check it\n.*held to start after #{LAB_KEY}/, said)
    assert_no_match(/Another machine's/, said)
    assert_match "Waiting (4)", said
    assert_equal %w[execution_budget lab_overview launch work_graph workflow_run], @asked.map { |asked| asked["kind"] }.uniq.sort, "reads only"
  end

  def budget_words(pool, **job)
    Gembani::Waits.budget({ "pool" => "max" }.merge(job.transform_keys(&:to_s)), pool && JSON.parse(JSON.generate(pool)))
  end

  def later(seconds) = (Time.now + seconds).utc.iso8601

  def window(concurrency, used: 0.6, resets_in: 7200, next_in: nil)
    { id: "weekly", concurrency:, used_fraction: used, resets_at: later(resets_in), next_start_at: next_in && later(next_in) }
  end

  test "a queued job waiting for a fresh usage reading says so" do
    pool = { admitted_concurrency: 0, target_concurrency: 0, windows: [], target_reason: "no fresh usage reading since 2026-12-15 10:00 UTC, so no jobs are admitted" }
    assert_equal "waiting for a fresh usage reading for pool max: no fresh usage reading since 2026-12-15 10:00 UTC, so no jobs are admitted", budget_words(pool)
  end

  test "a full pool says N of M, and when the next can start where Lab says" do
    full = { admitted_concurrency: 2, target_concurrency: 2, windows: [ window(2) ] }
    assert_equal "pool max is full: 2 of 2 places taken (the weekly window allows 2 at 60% used)", budget_words(full)
    paced = { admitted_concurrency: 1, target_concurrency: 1, windows: [ window(1, next_in: 630) ] }
    assert_match(/\Apool max is full: 1 of 1 places taken; the next job can start in 10m \(.*\d\d:\d\d\)\z/, budget_words(paced))
    assert_match(/\Apool max is pacing its usage window: nothing can start yet; the next job can start in 10m /,
      budget_words({ admitted_concurrency: 0, target_concurrency: 0, windows: [ window(0, next_in: 630) ] }))
    assert_equal "pool max is full: 4 of 4 places taken", budget_words({ admitted_concurrency: 4, target_concurrency: 4 })
  end

  test "a window used up says which, how much and when it resets" do
    pool = { admitted_concurrency: 0, target_concurrency: 0, reserved_fraction: 0.2, windows: [ window(0, used: 0.85, resets_in: 7230) ] }
    assert_match(/\Athe weekly window of pool max is used up \(85% used, 20% kept in reserve\); it resets in 2h 0m \(.*\d\d:\d\d\)\z/, budget_words(pool))
  end

  test "a spending limit reached says which and when it resets" do
    pool = { admitted_concurrency: 0, target_concurrency: 0,
      spending_windows: [ { id: "daily", available_slots: 0, remaining_usd: 0.5, limit_usd: 10, resets_at: later(3630) } ] }
    assert_match(/\Athe daily spending limit of pool max is reached \(\$0\.50 left of \$10\.00, too little for another job\); it resets in 1h 0m /, budget_words(pool))
  end

  test "what only Lab knows is said in Lab's words, and a job behind others says so" do
    assert_equal "Lab cannot start it: machine 3 (box) is revoked", budget_words({}, waiting_because: "machine 3 (box) is revoked")
    assert_equal "behind jobs ahead of it in the queue for pool max",
      budget_words({ admitted_concurrency: 0, target_concurrency: 1 }, waiting_because: "the pool is at its target: 1 admitted of 1")
    assert_equal "waiting for the execution budget: its pool is elsewhere", budget_words(nil, waiting_because: "its pool is elsewhere")
  end

  test "a held run says what it is held until" do
    held = ->(takes, where: "held: not yet", standing: "waiting for results") { Gembani::Waits.run("standing" => standing, "where" => where, "takes" => takes) }
    assert_equal "held until run #300 finishes", held.([ { "run_id" => 300, "result" => "complete", "state" => "to come" }, { "run_id" => 2, "state" => "consumed" } ])
    assert_equal "held until run #12's tests passes", held.([ { "run_id" => 12, "result" => "tests", "state" => "to come", "stacked" => true } ])
    assert_equal "blocked: run #3 stopped", held.([], where: "held: blocked: run #3 stopped", standing: "blocked")
    assert_equal "held: not yet", held.([])
  end

  HELD = [ { "run_id" => 301, "title" => "Integrate the two", "standing" => "waiting for results", "where" => "held: run #300's result has not passed yet",
    "takes" => [ { "run_id" => 300, "result" => "complete", "state" => "to come" } ] },
    { "run_id" => 302, "title" => "On another machine", "standing" => "waiting for results", "where" => "held: x" } ].freeze

  test "runs held for another run are listed, this machine's only, and no job without a Lab key hides them" do
    fake_lab(budget: { "pools" => [], "budget_blocked" => [] }, graph: HELD,
      runs: { 301 => { "run_id" => 301, "machine" => "box", "url" => "https://lab.example/workflows/runs/301" }, 302 => { "run_id" => 302, "machine" => "other" } })
    said = status
    assert_match "  Lab  Integrate the two\n    held until run #300 finishes  https://lab.example/workflows/runs/301\n", said
    assert_no_match(/On another machine/, said)
  end

  test "with nothing running, what waits takes its place, and with nothing at all it says so" do
    @paneyard.idle = true
    fake_lab
    said = status
    assert_no_match(/Running \(|Nothing running/, said)
    assert_match "Waiting (1):\n  Lab  Needs budget\n", said

    @lab.stop
    fake_lab(budget: { "pools" => [], "budget_blocked" => [] })
    said = status
    assert_match "Nothing running and nothing waiting.\n", said
    assert_no_match(/Waiting \(/, said)

    lab_at(@nowhere)
    said = status
    assert_match "Nothing running, and nothing waiting in Paneyard. What waits in Lab is not all known.", said
  end

  WAITS = [
    { "title" => "Add the thing", "run_id" => 21, "badge" => "merge", "line" => "sim · every piece passed", "url" => "https://lab.example/workflows/runs/21" },
    { "title" => "Fix the other", "badge" => "stopped", "line" => "sim · stopped: tests failed\nremote: more of it", "url" => "https://lab.example/workflows/runs/22" },
    { "title" => "A quiet machine is low", "badge" => "low on disk", "line" => "machine box", "url" => "https://lab.example/machines" }
  ].freeze

  test "status lists what needs the operator first, with what it waits for, its age and its page" do
    fake_lab(waits: WAITS)
    said = status
    assert_match "Needs you (2):\n  Add the thing\n    merge waits for your yes  2h 0m  https://lab.example/workflows/runs/21\n" \
      "  A quiet machine is low\n    low on disk  https://lab.example/machines\n" \
      "Stopped (1):\n  Fix the other\n    stopped: tests failed  2h 0m  https://lab.example/workflows/runs/22\n", said
    assert_operator said.index("Needs you"), :<, said.index("Stopped (1)")
    assert_operator said.index("Stopped (1)"), :<, said.index("Slots:")
    assert_no_match(/more of it/, said)
  end

  test "only stopped runs give a Stopped heading, and Needs you is empty" do
    fake_lab(waits: [ WAITS[1] ])
    said = status
    assert_match "Needs you:\n  Nothing.\nStopped (1):\n  Fix the other\n", said
    assert_no_match(/Needs you \(/, said)
  end

  test "a wait with no badge from an older Lab stays under Needs you, and there is no Stopped heading" do
    fake_lab(waits: WAITS.map { |item| item.reject { |key, _| key == "badge" } })
    said = status
    assert_match "Needs you (3):\n  Add the thing\n    every piece passed  2h 0m  https://lab.example/workflows/runs/21\n" \
      "  Fix the other\n    stopped: tests failed  2h 0m  https://lab.example/workflows/runs/22\n", said
    assert_no_match(/Stopped \(/, said)
  end

  test "a job of this machine whose agent waits for an answer needs the operator, once" do
    fake_lab
    @paneyard.agent_status = "blocked"
    assert_match "Needs you (1):\n  build: Make the thing\n    its agent waits for an answer  10m  https://lab.example/launches/#{LAB_KEY}\n", status

    @waits = [ { "title" => "Make the thing", "badge" => "needs you", "line" => "sim · its agent is waiting",
      "url" => "https://lab.example/jobs/run-20260101-000001-aaaa/screen" } ]
    assert_match "Needs you (1):\n  Make the thing\n    its agent waits for an answer  https://lab.example/jobs/", status
  end

  test "the dashboard's title counts what needs the operator, and has no count when nothing does" do
    fake_lab(waits: WAITS)
    start_dashboard
    found = data
    wait_until("the dashboard to have read the waits") { found = data; !found["needs_you_unread"] }
    assert_equal "(2) gembani: this machine", found["title"]
    assert_equal [ "Add the thing", "A quiet machine is low" ], found["needs_you"].map { |item| item["title"] }
    assert_equal [ "Fix the other" ], found["stopped"].map { |item| item["title"] }
    page = ask("/?key=#{@key}", headers: {}).body
    assert_match "document.title = data.title", page
    assert_operator page.index('"Needs you"'), :<, page.index('"Stopped ("')
    assert_operator page.index('"Stopped ("'), :<, page.index('"Running ("')
    assert_empty @paneyard.changes
  end

  test "nothing needing the operator says so, with no count" do
    fake_lab
    assert_match "Needs you:\n  Nothing.\n", status
    start_dashboard
    found = data
    wait_until("the dashboard to have read the waits") { found = data; !found["needs_you_unread"] }
    assert_equal "gembani: this machine", found["title"]
    assert_empty found["needs_you"]
    assert_empty found["stopped"]
  end

  test "the dashboard draws Stopped under Needs you, with its own count, and only stopped runs leave Needs you empty" do
    fake_lab(waits: [ WAITS[1] ])
    start_dashboard
    found = data
    wait_until("the dashboard to have read the waits") { found = data; !found["needs_you_unread"] }
    assert_equal "gembani: this machine", found["title"]
    assert_empty found["needs_you"]
    assert_equal [ "Fix the other" ], found["stopped"].map { |item| item["title"] }
    page = ask("/?key=#{@key}", headers: {}).body
    assert_match %q{stopped = data.stopped || []}, page
    assert_match %q{out.push(el("h2", null, "Stopped (" + stopped.length + ")")}, page
    assert_operator page.index('"Needs you"'), :<, page.index('"Stopped ("')
  end

  test "Lab unreadable is one line, and the rest is still drawn" do
    lab_at(@nowhere)
    @paneyard.agent_status = "blocked"
    said = status
    assert_match "Needs you (1):\n  build: Make the thing\n    its agent waits for an answer  10m\n  Lab could not be read: Factory could not be reached at #{@nowhere}", said
    assert_no_match(/Nothing\./, said)
    assert_match "Running (1):", said
  end

  test "a lab_overview that fails leaves the rest of Lab's side read" do
    fake_lab(overview_error: "overview broke\nbadly")
    said = status
    assert_match "Needs you:\n  Lab could not be read: overview broke badly\n", said
    assert_no_match(/Nothing\./, said)
    assert_match "Lab run #7 The thing", said
  end

  # As Paneyard has a job that reported: its run awaiting_review, its agent still "working".
  def report(policy, requested: nil, commit: nil)
    session = { "outcome" => "done", "finalizationRequestedAt" => requested && (Time.now - requested).utc.iso8601 }
    @paneyard.reported = { "status" => "awaiting_review", "finishPolicy" => policy, "session" => session }
    @paneyard.detail = commit ? { "handoff" => { "commit" => commit } } : {}
  end

  test "a local_handoff job that called job_finished is finishing, with its commit and outcome" do
    fake_lab
    report("local_handoff", requested: 3, commit: "abc1234def5678")
    said = status
    assert_match "now: finishing: handing over its commit abc1234 (outcome: done)", said
    assert_match "claude/opus  finishing  started 10m ago", said
    assert_match "Needs you:\n  Nothing.\n", said
    assert_no_match(/awaiting_review|  working  |not closed it/, said)
  end

  test "a job still finishing after a minute says Paneyard has not closed it" do
    report("local_handoff", requested: 190, commit: "abc1234def5678")
    assert_match "now: finishing: handing over its commit abc1234 (outcome: done); finishing for 3m: Paneyard has not closed it yet", status
  end

  test "an operator_review job awaiting review waits for its person, needs them, and keeps attach" do
    fake_lab
    report("operator_review")
    @paneyard.detail = { "checkpoints" => [ { "at" => (Time.now - 300).utc.iso8601 } ] }
    said = status
    assert_match "Needs you (1):\n  build: Make the thing\n    waits for you to end it  5m  https://lab.example/launches/#{LAB_KEY}\n", said
    assert_match "now: waits for you to end it", said
    assert_match "attach: paneyard attach run-20260101-000001-aaaa", said
    assert_no_match(/awaiting_review|finishing/, said)
    start_dashboard
    job = data["running"][0]
    assert_equal [ "waits for you to end it", "awaiting_review", "paneyard attach run-20260101-000001-aaaa" ], job.values_at("state", "status", "attach")
    assert_match '"Paneyard status: " + job.status', ask("/?key=#{@key}", headers: {}).body
  end

  test "a local_handoff job that only reported progress is running, not finishing" do
    report("local_handoff")
    said = status
    assert_match "claude/opus  working  for 10m", said
    assert_no_match(/awaiting_review|finishing|waits for you/, said)
  end

  test "status without Paneyard or a sign-in still asks to sign in" do
    said, status = Open3.capture2e(@env.merge("PANEYARD_URL" => ""), "ruby", PROGRAM, "status")
    assert_not status.success?
    assert_match "not signed in", said
  end

  test "status with a Paneyard that is down says so" do
    @env["PANEYARD_URL"] = @nowhere
    assert_match "Paneyard: Paneyard could not be asked at #{@nowhere}", status
  end

  def start_dashboard(*flags, env: {})
    @dashboard = IO.popen(@env.merge(env), [ "ruby", PROGRAM, "dashboard", "--no-browser", *flags ], err: [ :child, :out ])
    line = @dashboard.gets until line.to_s.include?("http://")
    @address = URI(line.strip)
    @key = @address.query[/key=(\h+)/, 1]
  end

  def ask(path, post: nil, headers: { "X-Gembani-Key" => @key })
    request = post ? Net::HTTP::Post.new(path, headers) : Net::HTTP::Get.new(path, headers)
    request.body = JSON.generate(post) if post
    Net::HTTP.start(@address.host, @address.port, read_timeout: 10) { |http| http.request(request) }
  end

  def data = JSON.parse(ask("/data").body)

  test "the dashboard answers on localhost, with its key only, and does not wait for a deaf Lab" do
    @deaf = TCPServer.new("127.0.0.1", 0) # takes connections and never answers
    lab_at("http://127.0.0.1:#{@deaf.addr[1]}")
    start_dashboard
    assert_equal "127.0.0.1", @address.host
    page = ask("/?key=#{@key}", headers: {})
    assert_equal "200", page.code
    assert_match "script-src 'nonce-", page["content-security-policy"]
    assert_no_match(/innerHTML/, page.body)
    started = Time.now
    found = data
    assert_operator Time.now - started, :<, 4
    assert_equal [ "build: Make the thing" ], found["running"].map { |job| job["title"] }
    assert_equal [ "> Do the thing", "newest <script>line" ], found["running"][0]["tail"]
    assert_equal "writing its answer", found["running"][0]["doing"]
    assert_equal 2, found["queued"].size
    assert found["lab"]["problem"]
    assert_equal "403", ask("/data", headers: {}).code
    assert_equal "403", ask("/data", headers: { "X-Gembani-Key" => "0" * 32 }).code
    assert_equal "403", ask("/data", headers: { "X-Gembani-Key" => @key, "Host" => "evil.example" }).code
    # A form on another page can carry the key in the address only, never the header.
    assert_equal "403", ask("/cancel?key=#{@key}", post: { "run_id" => "run-20260101-000002-bbbb", "queued" => true }, headers: {}).code
    assert_empty @paneyard.changes
  end

  def code(path, host, key: @key) = ask(path, headers: { "X-Gembani-Key" => key, "Host" => host }.compact).code

  test "the dashboard refuses a foreign Host by default, and --allow-host localhost accepts a tunnel on any port" do
    start_dashboard
    assert_equal "403", code("/data", "localhost:4301")
    assert_equal "200", code("/data", "localhost:#{@address.port}")
    Process.kill("TERM", @dashboard.pid)
    @dashboard.close
    start_dashboard("--allow-host", "LocalHost")
    assert_equal "200", code("/data", "localhost:4301")
    assert_equal "403", code("/data", "localhost:4301", key: "0" * 32)
    assert_equal "403", code("/data", "localhost:4301", key: nil)
    assert_equal "403", code("/data", "evil.example:4301")
  end

  test "an allowed host with a port matches only that port, from the environment" do
    start_dashboard(env: { "GEMBANI_DASHBOARD_HOSTS" => "Box.Example:4301, other.example" })
    assert_equal "200", code("/data", "box.example:4301")
    assert_equal "403", code("/data", "box.example:4302")
    assert_equal "200", code("/data", "other.example:9")
    assert_equal "403", code("/data", "box.example:4301", key: nil)
  end

  test "--bind serves there, accepts that address and this hostname, says so, and still wants the key" do
    start_dashboard("--bind", "0.0.0.0")
    assert_equal "0.0.0.0", @address.host
    assert_equal "200", code("/data", "0.0.0.0:#{@address.port}")
    assert_equal "200", code("/data", "#{Socket.gethostname.downcase}:#{@address.port}")
    assert_equal "403", code("/data", "0.0.0.0:#{@address.port + 1}")
    assert_equal "403", code("/data", "0.0.0.0:#{@address.port}", key: nil)
    assert_match "guarded only by its key", @dashboard.gets.to_s + @dashboard.gets.to_s + @dashboard.gets.to_s
  end

  test "the dashboard's default port is GEMBANI_DASHBOARD_PORT, and --port wins" do
    free = TCPServer.new("127.0.0.1", 0)
    one, two = free.addr[1], nil
    free.close
    start_dashboard(env: { "GEMBANI_DASHBOARD_PORT" => one.to_s })
    assert_equal one, @address.port
    Process.kill("TERM", @dashboard.pid)
    @dashboard.close
    other = TCPServer.new("127.0.0.1", 0)
    two = other.addr[1]
    other.close
    start_dashboard("--port", two.to_s, env: { "GEMBANI_DASHBOARD_PORT" => one.to_s })
    assert_equal two, @address.port
  end

  test "the dashboard's buttons cancel a queued job, close a running one and attach to it" do
    bin = File.join(@sandbox, "bin")
    FileUtils.mkdir_p(bin)
    opened = File.join(@sandbox, "opened")
    File.write(File.join(bin, "paneyard"), "#!/bin/sh\n", perm: 0o755)
    File.write(File.join(bin, "terminal"), "#!/bin/sh\necho \"$@\" > #{opened}\n", perm: 0o755)
    @env.merge!("PATH" => "#{bin}:#{@env['PATH']}", "GEMBANI_TERMINAL" => "terminal -e")
    start_dashboard

    said = JSON.parse(ask("/attach", post: { "run_id" => "run-20260101-000001-aaaa" }).body)
    assert said["opened"], said.inspect
    wait_until("the terminal to be opened") { File.size?(opened) }
    assert_equal "-e #{bin}/paneyard attach run-20260101-000001-aaaa\n", File.read(opened)

    assert_equal "422", ask("/cancel", post: { "run_id" => "run-20260101-000001-aaaa", "queued" => true }).code, "it started since"
    assert_equal "422", ask("/cancel", post: { "run_id" => "run-20260101-000004-dddd", "queued" => false }).code, "another machine's"
    assert_empty @paneyard.changes

    assert_equal "200", ask("/cancel", post: { "run_id" => "run-20260101-000002-bbbb", "queued" => true }).code
    assert_equal "200", ask("/cancel", post: { "run_id" => "run-20260101-000001-aaaa", "queued" => false }).code
    assert_equal [ [ "cancel_run", "run-20260101-000002-bbbb" ], [ "close_session", "run-20260101-000001-aaaa" ] ],
      @paneyard.calls.select { |name, _| %w[cancel_run close_session].include?(name) }.map { |name, arguments| [ name, arguments["runId"] ] }
  end

  RUN = "run-20260101-000001-aaaa".freeze
  DONE = "run-20260101-000000-eeee".freeze
  REAL_HOME = Dir.home
  NODE = ENV["PATH"].split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "node") }.find { |path| File.executable?(path) && !File.directory?(path) }

  # A long session: each event says its number.
  def many_events(count)
    Array.new(count) { |number| number.even? ? { "kind" => "message", "text" => "event #{number}" } : call("Read", file_path: "f#{number}.rb") }
  end

  # A long job's transcript: each line says its number.
  def long_transcript(count) = Array.new(count) { |number| format("line %04d", number) }

  # The positions the viewer asked Paneyard for (the list's own reads are negative: the end of the session).
  def event_reads(calls) = calls.filter_map { |name, arguments| arguments["eventsFrom"] if name == "get_run" && arguments["eventsFrom"].to_i >= 0 && arguments.key?("eventsFrom") }

  def raw_reads(calls) = calls.filter_map { |name, arguments| arguments["transcriptFrom"] if name == "get_run" && arguments.key?("transcriptFrom") }

  test "a running job's events come through as Paneyard gives them, in pages, and the viewer pages by next" do
    @paneyard.events = many_events(1234)
    start_dashboard
    @paneyard.calls.clear
    pages = []
    from = 0
    loop do
      found = JSON.parse(ask("/events?run=#{RUN}&from=#{from}").body)
      pages << found
      break if found["events"].empty?

      assert_equal from, found["events"].first["seq"]
      from = found["next"]
    end
    assert_equal [ 500, 500, 234, 0 ], pages.map { |page| page["events"].size }
    assert_equal [ 0, 500, 1000, 1234 ], pages.map { |page| page["from"] }
    assert_equal [ 0, 500, 1000, 1234 ], event_reads(@paneyard.calls), "one Paneyard call per page, nothing kept or read ahead here"
    assert_equal [ 1, "process_stream", false ], pages.first.values_at("schema", "source", "exited")
    assert_equal (0...1234).to_a, pages.flat_map { |page| page["events"].map { |event| event["seq"] } }, "no event lost or repeated"
    assert_equal %w[message tool_call], pages.first["events"].first(2).map { |event| event["kind"] }
    assert_empty raw_reads(@paneyard.calls)
  end

  test "a finished job's events come through too, ended, and its raw lines" do
    @paneyard.events = many_events(7)
    start_dashboard
    assert_equal [ DONE ], data["finished"].map { |job| job["run_id"] }
    found = JSON.parse(ask("/events?run=#{DONE}&from=3").body)
    assert_equal [ 3, 7, true ], found.values_at("from", "next", "exited")
    assert_equal (3...7).to_a, found["events"].map { |event| event["seq"] }
    raw = JSON.parse(ask("/raw?run=#{DONE}&from=1").body)
    assert_equal [ 1, 3, [ "red line", "newest <script>line" ], true ], raw.values_at("from", "next", "lines", "exited"), "the finished run's raw transcript is reachable"
  end

  test "the raw route gives the rendered lines cleaned, as JSON or as text, for a running job" do
    @paneyard.lines = [ "\e[31mred\e[0m line\a", "tab\there", *long_transcript(3) ]
    start_dashboard
    raw = JSON.parse(ask("/raw?run=#{RUN}&from=0").body)
    assert_equal [ "red line", "tab here", "line 0000", "line 0001", "line 0002" ], raw["lines"]
    assert_equal [ 0, 5, false, false ], raw.values_at("from", "next", "exited", "none")
    assert_equal [ "line 0001", "line 0002" ], JSON.parse(ask("/raw?run=#{RUN}&from=3").body)["lines"]
    text = ask("/raw?run=#{RUN}&from=0&format=text")
    assert_equal "text/plain; charset=utf-8", text["content-type"]
    assert_equal "red line\ntab here\nline 0000\nline 0001\nline 0002\n", text.body
  end

  test "the raw text reads Paneyard page by page, at most 20 pages, and says where it stopped" do
    @paneyard.lines = long_transcript(1234)
    start_dashboard
    @paneyard.calls.clear
    text = ask("/raw?run=#{RUN}&from=0&format=text").body
    assert_equal @paneyard.lines.map { |line| "#{line}\n" }.join, text
    assert_equal [ 0, 500, 1000, 1234 ], raw_reads(@paneyard.calls)
    @paneyard.lines = long_transcript(12_000)
    @paneyard.calls.clear
    text = ask("/raw?run=#{RUN}&from=0&format=text").body
    assert_equal 20, raw_reads(@paneyard.calls).size
    assert_match "[more lines follow: ask again from 10000]\n", text.lines.last
  end

  test "events and raw lines are refused without the key, from another Host, and for a run the page does not list" do
    start_dashboard
    @paneyard.calls.clear
    %w[events raw].each do |route|
      path = "/#{route}?run=#{RUN}&from=0"
      assert_equal "403", ask(path, headers: {}).code
      assert_equal "403", ask(path, headers: { "X-Gembani-Key" => "0" * 32 }).code
      assert_equal "403", ask(path, headers: { "X-Gembani-Key" => @key, "Host" => "evil.example" }).code
      assert_equal "403", ask("#{path}&key=#{'0' * 32}", headers: {}).code
      assert_equal "422", ask("/#{route}?run=#{RUN}&from=-1").code
      assert_equal "422", ask("/#{route}?run=#{RUN}").code
      assert_equal "422", ask("/#{route}?run=run-20260101-000002-bbbb&from=0").code, "a queued job has no session"
      assert_equal "422", ask("/#{route}?run=run-20260101-000009-zzzz&from=0").code
      assert_equal "200", ask(path).code
      assert_equal "200", ask("#{path}&key=#{@key}", headers: {}).code, "the key in the address, as a link to the raw text needs"
    end
    assert_equal [ 0, 0 ], event_reads(@paneyard.calls), "only the allowed requests read events"
    assert_equal [ 0, 0 ], raw_reads(@paneyard.calls), "and raw lines"
  end

  test "/data says what a job is doing from its events, reading the latest ones and no transcript lines" do
    @paneyard.events = many_events(100) + [ call("Bash", command: "bin/test") ]
    @paneyard.lines = [ "* Bash {\"command\":\"not read\"}" ]
    start_dashboard
    job = data["running"][0]
    assert_equal "running `bin/test`", job["doing"]
    assert_equal 5, job["tail"].size
    assert_equal "running `bin/test`", job["tail"].last
    reads = @paneyard.calls.select { |name, arguments| name == "get_run" && arguments["runId"] == RUN }.map(&:last)
    assert_equal [ -12 ], reads.map { |arguments| arguments["eventsFrom"] }.uniq
    assert_empty raw_reads(@paneyard.calls)
    assert_operator ask("/data").body.bytesize, :<, 20_000
  end

  test "a job Paneyard has no events for keeps its note and answers the viewer with the reason" do
    @paneyard.source = nil
    @paneyard.events = []
    start_dashboard
    assert_equal "Paneyard has no events for this process job: the CLI has no log file.", data["running"][0]["tail_note"]
    assert_equal "what it is doing is not known", data["running"][0]["doing"]
    found = JSON.parse(ask("/events?run=#{RUN}&from=0").body)
    assert_equal [ [], nil, "the CLI has no log file" ], found.values_at("events", "source", "reason")
  end

  test "an older Paneyard with no events is answered as not available, not as a failure" do
    start_dashboard
    @paneyard.define_singleton_method(:events_of) { |run, _| run.merge("worktree" => @worktree) }
    found = JSON.parse(ask("/events?run=#{RUN}&from=0").body)
    assert_equal [ [], nil, 0 ], found.values_at("events", "source", "next")
    assert_match "older", found["reason"]
  end

  test "events Paneyard fails to read are said there, and the rest of the dashboard still answers" do
    @paneyard.fail_reads = true
    start_dashboard
    failed = ask("/events?run=#{RUN}&from=0")
    assert_equal "422", failed.code
    assert_match "the events are unavailable", failed.body
    assert_equal "200", ask("/data").code
    assert_match "the events are unavailable", data["running"][0]["tail_note"]
    assert_equal "200", ask("/?key=#{@key}", headers: {}).code
  end

  test "a job that leaves the Running list and is not finished is no longer asked about" do
    start_dashboard
    assert_equal "200", ask("/events?run=#{RUN}&from=0").code
    @paneyard.idle = true
    wait_until("the dashboard to re-read Paneyard (it does after 2 seconds)") { data["running"].empty? }
    assert_equal "422", ask("/events?run=#{RUN}&from=0").code
    assert_equal "422", ask("/raw?run=#{RUN}&from=0").code
  end

  # Calls to Paneyard by one /data read, by tool, and the ones the viewer's own reads make.
  def counts(calls) = calls.map(&:first).tally

  test "twelve running and ten finished jobs: a poll asks Paneyard for their list, and a job once per detail read, never a transcript or the viewer's events" do
    @paneyard.many = 12
    @paneyard.finished_many = 10
    start_dashboard
    @paneyard.calls.clear
    @paneyard.calls.clear
    first = data
    assert_equal 12, first["running"].size
    assert_equal 10, first["finished"].size
    calls = @paneyard.calls.dup
    by = counts(calls)
    assert_equal 12, by["get_run"], "one detail read per running job"
    assert_equal({ "list_workspaces" => 1, "list_runners" => 1, "list_runs" => 2, "get_subscription_usage" => 2, "get_run" => 12 }, by,
      "the first poll: the lists, what is read once a minute, and one detail read per running job")
    assert_empty raw_reads(calls)
    assert_empty event_reads(calls)
    File.write(File.join(@sandbox, "measured-first-poll"), by.inspect)
    @paneyard.calls.clear
    sleep 2.1 # the page's next poll, after the view is older than two seconds
    data
    by = counts(@paneyard.calls)
    assert_equal({ "list_workspaces" => 1, "list_runs" => 1 }, by, "between detail reads a poll asks for the lists only")
    assert_empty event_reads(@paneyard.calls)
    File.write(File.join(@sandbox, "measured-later-poll"), by.inspect)
    @paneyard.calls.clear
    JSON.parse(ask("/events?run=run-20260101-000105-aaaa&from=0").body)
    assert_equal({ "get_run" => 1 }, counts(@paneyard.calls), "a viewer that is open costs one call per page, for its own job")
    puts "\n12 running + 10 finished: first poll #{File.read(File.join(@sandbox, 'measured-first-poll'))}, later poll #{File.read(File.join(@sandbox, 'measured-later-poll'))}"
  end

  test "the detail of a job is read again once it is older than the detail seconds, and dropped with the job" do
    start_dashboard(env: { "GEMBANI_DASHBOARD_DETAIL_SECONDS" => "0" })
    @paneyard.calls.clear
    data
    sleep 2.1
    data
    assert_operator counts(@paneyard.calls)["get_run"], :>=, 2
  end

  test "the page has rows that open to the viewer, and the viewer script and style are the block's own" do
    start_dashboard
    page = ask("/?key=#{@key}", headers: {}).body
    assert_includes page, Gembani::AgentView::SCRIPT
    assert_includes page, Gembani::AgentView::STYLE
    assert_match "AgentView.mount(row.viewer", page
    assert_match '"/events?run="', page
    assert_match '"/raw?format=text', page
    assert_no_match(/innerHTML|transcriptFrom|\/log\b/, page)
    assert_no_match(/VIEW_SCRIPT_HERE|VIEW_STYLE_HERE/, page)
    assert_equal 2, page.scan("<script nonce=").size
  end

  test "a job whose agent runs in a box says which one, in status and on the page" do
    records = File.join(@sandbox, "state", "agent-boxes")
    FileUtils.mkdir_p(records)
    File.write(File.join(records, "1-abc.json"), JSON.generate("run" => RUN, "id" => "box-77", "provider" => "docker", "name" => "agent", "pid" => 1, "made_at" => Time.now.to_i))
    @env["GEMBANI_STATE"] = File.join(@sandbox, "state", "machine.json")
    assert_match(/claude\/opus  working  for 10m  in box box-77\n/, status)
    start_dashboard
    assert_equal "box-77", data["running"][0]["box"]
    assert_match '"in box " + job.box', ask("/?key=#{@key}", headers: {}).body
    assert_match "Its agent ran in box ", ask("/?key=#{@key}", headers: {}).body
  end

  # ---- the viewer block -------------------------------------------------------------------------------------------------------

  BLOCK = /^  # ==== AGENT VIEW BEGIN ====\n(.*?)^  # ==== AGENT VIEW END ====\n/m

  test "the viewer is one block between markers that another program can cut out, run alone and serve" do
    text = File.read(PROGRAM)
    assert_equal 1, text.scan("AGENT VIEW BEGIN").size
    block = text[BLOCK, 0]
    assert block, "the markers are in the program"
    out, status = Open3.capture2e(RbConfig.ruby, "-I", ".", "-e", 'eval(STDIN.read); print JSON.generate(v: AgentView::VIEW_VERSION, s: AgentView::SCRIPT, c: AgentView::STYLE)', stdin_data: "require \"json\"\n#{block}")
    assert status.success?, out
    found = JSON.parse(out)
    assert_equal [ 1, Gembani::AgentView::SCRIPT, Gembani::AgentView::STYLE ], found.values_at("v", "s", "c"), "alone, the block defines the same script and style"
    assert_equal Gembani::AgentView::SCRIPT, block[/<<'AGENT_VIEW_SCRIPT'\n(.*?)^AGENT_VIEW_SCRIPT\n/m, 1], "its bytes in the file are the script's"
    assert_equal Gembani::AgentView::STYLE, block[/<<'AGENT_VIEW_STYLE'\n(.*?)^AGENT_VIEW_STYLE\n/m, 1]
    assert_equal 1, Gembani::AgentView::VIEW_VERSION
    assert_no_match(/\b(Gembani|Dashboard|Doing|Now|PROGRAM)\b/, block.gsub(/^\s*#.*$/, ""), "no reference outside the block in its code")
  end

  test "the viewer names no route, key, header or global of the dashboard" do
    script = Gembani::AgentView::SCRIPT + Gembani::AgentView::STYLE
    [ %r{/events}, %r{/raw}, %r{/data}, %r{/log\b}, %r{/cancel}, %r{/attach}, /gembani/i, /dashboard/i, /\bkey\b/, /X-Gembani/, /innerHTML|outerHTML|insertAdjacentHTML|document\.write|eval\(/,
      /localStorage|sessionStorage|location\./, /\brefresh\(true\)|\bboxes\b|\blogs\b/ ].each do |pattern|
      assert_no_match(pattern, script)
    end
    assert_match(/\AAgentView/, Gembani::AgentView::SCRIPT[/AgentView/].to_s)
    assert_no_match(/<\/script/i, script)
  end

  # What only loading the page shows: the DOM the functions build (the rows, open and closed, the keyboard, the look). Node runs the pure ones.
  test "the viewer's pure functions: grouping tool runs, pairing results, phrases, summaries, clipping" do
    skip "node is not installed here: the viewer's pure functions (grouping, pairing, phrases, summary, clipping) were not run; only loading the page shows them" unless NODE
    file = File.join(@sandbox, "agent_view.js")
    File.write(file, Gembani::AgentView::SCRIPT)
    check = File.join(@sandbox, "check.js")
    File.write(check, <<~JS)
      const view = require(#{file.to_json});
      const p = view.pure;
      const call = (id, name, input) => ({kind: "tool_call", id, name, input});
      const result = (id, ok, text) => ({kind: "tool_result", id, ok, text});
      const events = [
        {kind: "input", text: "do it"}, {kind: "message", text: "Starting."},
        call("a", "Read", {file_path: "lib/a.rb"}), call("b", "Bash", {command: "npm test"}), result("b", false, "boom\\nsecond line"),
        {kind: "thinking", text: "hm"}, result("a", true, "contents"), call("c", "Bash", {command: "ls"}),
        {kind: "message", text: "Done."}, {kind: "status", state: "turn_end", usage: {input: 1200, output: 300}, cost: 0.1234},
        result("c", true, "late result for an earlier block"), result("zzz", true, "orphan")
      ];
      const blocks = p.groupEvents(events);
      const out = {};
      out.types = blocks.map((b) => b.type);
      const tools = blocks[2];
      out.pairs = tools.items.filter((i) => i.call).map((i) => [i.call.id, i.result && i.result.text]);
      out.summary = p.summarize(tools.items);
      out.thoughts = tools.items.filter((i) => i.thought).length;
      out.late = blocks[5].items.map((i) => [i.call && i.call.id, i.result && i.result.text]);
      // incremental: the same events in three batches make the same blocks, and say which changed
      const model = p.newModel();
      const touched = [p.addEvents(model, events.slice(0, 3)), p.addEvents(model, events.slice(3, 7)), p.addEvents(model, events.slice(7))];
      out.touched = touched;
      out.sameTypes = JSON.stringify(model.blocks.map((b) => b.type)) === JSON.stringify(out.types);
      out.phrases = [
        p.phrase(call("1", "Bash", {command: "bin/test " + "x".repeat(300)})), p.phrase(call("1", "Read", {file_path: "a/b.rb"})),
        p.phrase(call("1", "Edit", {file_path: "a/b.rb"})), p.phrase(call("1", "command_execution", {command: "ls"})),
        p.phrase(call("1", "mcp__paneyard__get_run", {})), p.phrase(call("1", "Grep", {pattern: "def x"})), p.phrase(call("1", "Bash", "{\\"command\\":\\"clip")),
        p.phrase(call("1", "file_change", {changes: [{path: "x.rb"}, {path: "y.rb"}]})), p.phrase(call("1", "Whatever", {}))
      ];
      const many = []; for (let i = 0; i < 5; i++) many.push({call: call("r" + i, "Read", {file_path: "f"}), result: null});
      for (let i = 0; i < 3; i++) many.push({call: call("b" + i, "Bash", {command: "x"}), result: null});
      many.push({call: call("t", "mcp__x__y", {}), result: null});
      out.many = p.summarize(many);
      out.one = p.summarize([{call: call("r", "Read", {file_path: "f"}), result: null}]);
      out.clip = p.clipText("x".repeat(5000), 2000);
      out.clip.shown = out.clip.shown.length;
      out.short = p.clipText("abc", 2000);
      out.status = p.statusText(events[9]);
      out.exit = [p.statusText({kind: "status", state: "exit", code: 2}), p.statusText({kind: "status", state: "launch", attempt: 2}), p.statusText({kind: "status", state: "session", model: "opus"})];
      out.unknown = p.groupEvents([{kind: "surprise"}, null]).map((b) => b.type);
      console.log(JSON.stringify(out));
    JS
    said, status = Open3.capture2e({ "HOME" => REAL_HOME }, NODE, check)
    assert status.success?, said
    out = JSON.parse(said)
    assert_equal %w[input message tools message status tools], out["types"]
    assert_equal [ [ "a", "contents" ], [ "b", "boom\nsecond line" ], [ "c", "late result for an earlier block" ] ], out["pairs"].sort, "results are paired by id, whatever their order and read"
    assert_equal "3 tool calls: read 1 file, ran 2 commands, 1 thought", out["summary"]
    assert_equal 1, out["thoughts"]
    assert_equal [ [ nil, "orphan" ] ], out["late"], "a result with no call is its own item"
    assert_equal [ [ 0, 1, 2 ], [ 2 ], [ 2, 3, 4, 5 ] ], out["touched"], "each read says which blocks it made or changed"
    assert out["sameTypes"], "batches make the same blocks as one read"
    assert_equal [ "ran `bin/test " + "x" * 90 + "…`", "read a/b.rb", "edited a/b.rb", "ran `ls`", "used get_run", "searched for def x", "ran a command", "edited x.rb, y.rb", "used Whatever" ], out["phrases"].itself
    assert_equal "9 tool calls: read 5 files, ran 3 commands, used 1 other tool", out["many"]
    assert_equal "1 tool call: read 1 file", out["one"]
    assert_equal [ 2000, 5000, "… 3,000 more characters not shown (5,000 in all)" ], out["clip"].values_at("shown", "size", "note")
    assert_nil out["short"]["note"]
    assert_equal "turn ended \u00b7 1.2k in, 300 out \u00b7 $0.12", out["status"]
    assert_equal [ "exited with code 2", "attempt 2 started", "session started (opus)" ], out["exit"]
    assert_equal %w[other other], out["unknown"], "a kind it does not know is a plain line, never an error"
  end
end
