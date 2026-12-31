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

    def initialize(checkout, worktree)
      @checkout = checkout
      @worktree = worktree
      @limit = 1
      @queued_status = "queued"
      @agent_status = "working"
      @reported = {}
      @detail = {}
      @lines = [ "older line", "\e[31mred\e[0m line\a", "newest <script>line" ]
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

    def running
      { "runId" => "run-20260101-000001-aaaa", "status" => "running", "driver" => "claude", "model" => "opus", "runner" => "local",
        "clientKey" => LAB_KEY, "task" => "Lab launch #{LAB_KEY}: build: Make the thing", "startedAt" => (Time.now - 600).utc.iso8601,
        "backend" => "process",
        "session" => { "agentStatus" => agent_status, "attach" => { "command" => "paneyard attach run-20260101-000001-aaaa" }, "usage" => usage }
          .merge(reported.fetch("session", {})).compact }.merge(reported.except("session"))
    end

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

    def done
      { "runId" => "run-20260101-000000-eeee", "status" => "completed", "runner" => "local", "task" => "Done before",
        "startedAt" => "2026-01-01T10:00:00Z", "stoppedAt" => "2026-01-01T10:07:00Z",
        "session" => { "outcome" => "done", "usage" => { "costUsd" => 1.5 } } }
    end

    def list_runs(arguments)
      runs = idle ? [] : [ running, queued, waiting, elsewhere ]
      runs += [ done ] if arguments["includeFinished"]
      { "runs" => runs, "capacity" => { "limit" => limit, "inFlight" => 2 } }
    end

    # As Paneyard answers it: from the position asked (clamped; negative counts from the end), at most 500 lines.
    def get_run(arguments)
      run = [ running, queued, waiting ].find { |found| found["runId"] == arguments["runId"] }
      return run unless arguments["transcriptFrom"]
      return { "error" => "transcript_unavailable", "message" => "the transcript is unavailable" } if fail_reads
      return run.merge("worktree" => @worktree) if run["backend"] == "herdr" # a herdr job has no transcript for Paneyard to give

      start = arguments["transcriptFrom"]
      first = [ [ start.negative? ? [ lines.size + start, 0 ].max : start, cut.to_i ].max, lines.size ].min
      shown = lines[first, 500]
      run.merge("worktree" => @worktree, "transcript" => { "from" => first, "next" => first + shown.size, "lines" => shown,
        "agentStatus" => agent_status, "exited" => false }).merge(run["runId"] == running["runId"] ? detail : {})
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

  # A tool call's line as Paneyard renders it: the input as Rails writes JSON, clipped.
  def call(name, **input)
    json = JSON.generate(input).gsub(/[<>&]/) { |char| format("\\u%04x", char.ord) }
    "* #{name} #{json.length > 300 ? "#{json[0, 300]} [...]" : json}"
  end

  def doing(*lines) = Gembani::Doing.line(lines, "/work/tree")

  test "the line says the command a Bash call runs, unescaped and cut" do
    bash = call("Bash", command: %(cd a && bin/rails test 2>&1 | grep "x" \\n\nhead), description: "Run")
    assert_equal %(running `cd a && bin/rails test 2>&1 | grep "x" \\n head`), doing("[claude-sonnet-5 session 0]", bash)
    long = doing(call("Bash", command: "echo #{'>' * 400}"))
    assert_match(/\Arunning `echo >+…`\z/, long)
    assert_operator long.length, :<, 120
    assert_equal "running `bin/test`", doing("$ bin/test", "  -> ok")
  end

  test "the line says what is edited, read or searched for, by its path in the worktree" do
    assert_equal "editing lib/client_source.rb", doing(call("Edit", replace_all: false, file_path: "/work/tree/lib/client_source.rb", old_string: "a" * 400))
    assert_equal "reading app/models/launch.rb", doing(call("Read", file_path: "/work/tree/app/models/launch.rb"), "  -> 1\tclass Launch", "end")
    assert_equal "searching for def <=>", doing(call("Grep", pattern: "def <=>"))
    assert_equal "using get_run", doing(call("mcp__paneyard__get_run", runId: "x"))
  end

  test "the line says thinking, writing or done when the last thing is not a tool call" do
    read = call("Read", file_path: "a.rb")
    assert_equal "thinking", doing("> Do the thing")
    assert_equal "writing its answer", doing("[claude-sonnet-5 session 01234567-0123-0123-0123-0123456789ab]", "Here is what I found.")
    assert_equal "writing its answer", doing(read, "  -> long output [...]", "Now the fix.")
    assert_equal "writing its answer", doing(read, "  -> two", "lines, clipped [...]", "Now the fix.")
    assert_equal "its turn has ended", doing(read, "[turn success, total $0.1000]")
    assert_nil doing
  end

  test "status and the dashboard say what a running job is doing, decoded, and never 0 turns" do
    fake_lab
    @paneyard.lines = [ call("Bash", command: "bin/rails test 2>&1 | tail -15") ]
    @paneyard.usage = { "turns" => 0, "inputTokens" => 0, "outputTokens" => 0 }
    said = status
    assert_match "now: running `bin/rails test 2>&1 | tail -15`  (first turn, 10m so far, tokens and cost not known until it ends)", said
    assert_match %(| * Bash {"command":"bin/rails test 2>&1 | tail -15"}), said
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
    assert_match "| red line", said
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
    assert_no_match(/red line/, said)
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
    assert_equal "newest <script>line", found["running"][0]["tail"].last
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

  # A long job's transcript: each line says its number, and one is longer than the 300 characters the status cuts to.
  def long_transcript(count)
    Array.new(count) { |number| format("line %04d", number) }.tap { |all| all[7] = "line 0007 #{'w' * 400}" }
  end

  # The start positions Paneyard was asked for by the log's reads (the dashboard's own get_run calls are negative).
  def log_reads(calls)
    calls.filter_map { |name, arguments| arguments["transcriptFrom"] if name == "get_run" && arguments.key?("transcriptFrom") && arguments["transcriptFrom"] >= 0 }
  end

  test "a running job's whole log comes in order, in pages from Paneyard, uncut, and the page follows it" do
    @paneyard.lines = long_transcript(1234)
    start_dashboard
    @paneyard.calls.clear
    found = JSON.parse(ask("/log?run=#{RUN}&from=0").body)
    assert_equal @paneyard.lines, found["lines"]
    assert_equal [ 1234, nil, false ], found.values_at("next", "cut", "none")
    assert_equal [ 0, 500, 1000, 1234 ], log_reads(@paneyard.calls)
    assert_equal @paneyard.lines, JSON.parse(ask("/log?run=#{RUN}&from=0").body)["lines"], "another page gets the whole log too"
    page = ask("/?key=#{@key}", headers: {}).body
    assert_match "height: 60vh", page
    assert_match "jump to the end", page
    assert_no_match(/innerHTML/, page)
  end

  test "a later read gives only the lines the page does not have, and reads Paneyard from where the log ends" do
    @paneyard.lines = long_transcript(1234)
    start_dashboard
    ask("/log?run=#{RUN}&from=0")
    @paneyard.lines += [ "new one", "new two" ]
    @paneyard.calls.clear
    found = JSON.parse(ask("/log?run=#{RUN}&from=1234").body)
    assert_equal [ "new one", "new two" ], found["lines"]
    assert_equal 1236, found["next"]
    assert_equal [ 1234, 1236 ], log_reads(@paneyard.calls)
    assert_equal [], JSON.parse(ask("/log?run=#{RUN}&from=1236").body)["lines"]
  end

  test "a log's lines have their escapes and control characters cleaned, as the status does" do
    @paneyard.lines = [ "\e[31mred\e[0m line\a", "tab\there" ]
    start_dashboard
    assert_equal [ "red line", "tab here" ], JSON.parse(ask("/log?run=#{RUN}&from=0").body)["lines"]
  end

  test "a log is refused without the key, with another key, or from another Host, as /data is" do
    start_dashboard
    @paneyard.calls.clear
    path = "/log?run=#{RUN}&from=0"
    assert_equal "403", ask(path, headers: {}).code
    assert_equal "403", ask(path, headers: { "X-Gembani-Key" => "0" * 32 }).code
    assert_equal "403", ask(path, headers: { "X-Gembani-Key" => @key, "Host" => "evil.example" }).code
    assert_equal "403", ask("/log?run=#{RUN}&from=0&key=#{'0' * 32}", headers: {}).code
    assert_empty @paneyard.calls, "the refused requests asked Paneyard for nothing"
    assert_equal "200", ask(path).code
  end

  test "a log's position must be a number, and a job not running has no log" do
    start_dashboard
    assert_equal "422", ask("/log?run=#{RUN}&from=-1").code
    assert_equal "422", ask("/log?run=#{RUN}").code
    assert_equal "422", ask("/log?run=run-20260101-000009-zzzz&from=0").code
  end

  test "/data carries the end of a log, not the whole of it" do
    @paneyard.lines = long_transcript(1234)
    start_dashboard
    body = ask("/data").body
    assert_operator body.bytesize, :<, 20_000
    assert_match "line 1233", body
    assert_no_match "line 0100", body
  end

  test "a herdr job, which Paneyard gives no log for, keeps its note and no log lines" do
    @paneyard.reported = { "backend" => "herdr" }
    start_dashboard
    assert_equal "Paneyard gives no log for a herdr job: see it in herdr.", data["running"][0]["tail_note"]
    found = JSON.parse(ask("/log?run=#{RUN}&from=0").body)
    assert_equal [ true, [] ], [ found["none"], found["lines"] ]
  end

  test "a transcript Paneyard cut at its start says how many lines it left out" do
    @paneyard.lines = long_transcript(30)
    @paneyard.cut = 5
    start_dashboard
    found = JSON.parse(ask("/log?run=#{RUN}&from=0").body)
    assert_equal 5, found["cut"]
    assert_equal @paneyard.lines.drop(5), found["lines"]
    assert_equal 30, found["next"]
  end

  test "a log Paneyard fails to read is said there, and the rest of the dashboard still answers" do
    @paneyard.fail_reads = true
    start_dashboard
    failed = ask("/log?run=#{RUN}&from=0")
    assert_equal "422", failed.code
    assert_match "the transcript is unavailable", failed.body
    assert_equal "200", ask("/data").code
    assert_match "the transcript is unavailable", data["running"][0]["tail_note"]
    assert_equal "200", ask("/?key=#{@key}", headers: {}).code
  end

  test "a job that leaves the Running list is no longer read, and its log is dropped" do
    start_dashboard
    assert_equal "200", ask("/log?run=#{RUN}&from=0").code
    @paneyard.idle = true
    wait_until("the dashboard to re-read Paneyard (it does after 2 seconds)") { data["running"].empty? }
    assert_empty data["running"]
    assert_equal "422", ask("/log?run=#{RUN}&from=0").code
  end
end
