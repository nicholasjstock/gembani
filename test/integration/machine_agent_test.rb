require_relative "../test_helper"
require_relative "../support/machine_fakes"

# The machine agent, now gembani's own (Gembani::MachineRole, `gembani machine`): run a
# turn at a time against a stand-in Factory server and a stand-in Paneyard over real HTTP.
# The cases are Lab's machine tests (machine_test, machine_keeps_running_test, the
# agent's part of machine_checks_test and bundled_paneyard_test) for what this piece
# moves: the server client, the state file, capabilities, the disk, the Paneyard client,
# the loop and the operations that need no clones.
class MachineAgentTest < ClientTest
  Role = Gembani::MachineRole
  GB = 1024**3

  def setup
    @server = FakeFactory.new
    @paneyard = FakeMachinePaneyard.new(File.join(@sandbox, "paneyard"))
    @state_file = File.join(@sandbox, "state", "machine.json")
    @said = []
    @disk = { "free" => 500 * GB, "size" => 1000 * GB }
  end

  def teardown
    @server.stop
    @paneyard.stop
  end

  # `busy`: jobs queued or running in gembani's own Paneyard (Movement#busy).
  Newer = Struct.new(:found, :busy) do
    def newer
      found
    end

    def busy
      self[:busy].to_i
    end
  end

  test "a newer gembani found while gembani's own Paneyard has a job queued or running, one this agent does not follow, waits until it has none" do
    newer = Newer.new("9.9", 1)
    moving = agent(movement: newer)
    moving.turn
    moving.turn
    assert_equal({ "moving_to" => "9.9", "jobs" => 0, "checks" => 0 }, @server.claims.last["waits"], "it keeps calling in, and says it waits")
    assert_nil moving.instance_variable_get(:@move_ready), "a job is in Paneyard: moving would restart it"
    assert_equal 1, @said.count { |line| line.include?("1 job queued or running in Paneyard: it moves once they have ended") }, "said once"

    newer.busy = 0
    assert_equal :move, moving.run(interval: 0)
  end

  test "a newer gembani found while a job runs takes nothing new and moves once the job has ended; found while idle it moves at once" do
    queue_command("queue-lab-1")
    agent.turn
    run_id = only(@server.results).dig("result", "run_id")
    @paneyard.update(run_id, "status" => "running", "session" => { "live" => true })

    moving = agent(state: Role::State.new(@state_file, log: ->(line) { @said << line }), movement: Newer.new("9.9"))
    claims = @server.claims.size
    queue_command("queue-lab-2")
    moving.turn
    moving.turn
    assert_operator @server.claims.size, :>, claims, "it keeps calling in once it will move"
    assert_equal({ "moving_to" => "9.9", "jobs" => 1, "checks" => 0 }, @server.claims.last["waits"], "and says what it waits for")
    assert_equal 1, @paneyard.queued.size, "what was queued meanwhile waits"
    assert_empty @server.results.select { |result| result["key"] == "queue-lab-2" }, "a queue_job an older server hands it is left queued, not answered, not failed"
    assert_nil moving.instance_variable_get(:@move_ready), "the job still runs"
    assert(@said.any? { |line| line.include?("gembani 9.9 is there") && line.include?("taking no new work") })
    assert_equal "9.9", @server.events.select { |event| event["kind"] == "machine" }.last.dig("payload", "capabilities", "gembani", "moving_to")

    @paneyard.finish(run_id, files: {})
    assert_equal :move, moving.run(interval: 0)
    assert_equal "completed", @server.events.select { |event| event["kind"] == "job" }.last.dig("payload", "run", "status"), "its end was said before it moved"
    assert_equal 1, @paneyard.queued.size

    idle = agent(state: Role::State.new(File.join(@sandbox, "idle.json"), log: ->(line) { @said << line }), movement: Newer.new("9.9"))
    assert_equal :move, idle.run(interval: 0)
    before = @server.claims.size
    nothing = agent(state: Role::State.new(File.join(@sandbox, "none.json"), log: ->(line) { @said << line }), movement: Newer.new(nil))
    nothing.turn
    assert_operator @server.claims.size, :>, before, "no newer one: it works as before"
  end

  test "a machine that waits to move calls in every turn, takes a cancel, takes no new job or check, and moves once nothing runs" do
    queue_command("queue-lab-1")
    agent.turn
    run_id = only(@server.results).dig("result", "run_id")
    @paneyard.update(run_id, "status" => "running", "session" => { "live" => true })

    moving = agent(state: Role::State.new(@state_file, log: ->(line) { @said << line }), movement: Newer.new("9.9"))
    queue_command("queue-lab-2")
    @server.add_command("check-1", "run_check", { "key" => "check-1" })
    @server.add_command("cancel-1", "cancel_job", { "run_id" => run_id, "workspace" => "sim" })
    claims = @server.claims.size
    queued = @paneyard.queued.size
    moving.turn
    assert_equal claims + 1, @server.claims.size, "it called in"
    assert_equal({ "moving_to" => "9.9", "jobs" => 1, "checks" => 0 }, @server.claims.last["waits"])
    assert(@server.results.any? { |result| result["key"] == "cancel-1" && result["ok"] }, "the cancel of what it waits for was taken")
    assert_equal %w[cancel-1 queue-lab-1], @server.results.map { |result| result["key"] }.sort, "no new job and no check was taken or answered"
    assert_equal queued, @paneyard.queued.size, "nothing was queued in Paneyard"

    assert_equal :move, moving.run(interval: 0)
    assert_equal({ "moving_to" => "9.9", "jobs" => 0, "checks" => 0 }, @server.claims.last["waits"])
  end

  test "a job is queued once from its command, and its end and its files come back as numbered events; what the session shows stays here" do
    queue_command("queue-lab-1")
    agent.turn
    result = only(@server.results)
    assert_equal [ "queue-lab-1", true, "queued", "sim" ], [ result["key"], result["ok"], result.dig("result", "status"), result.dig("result", "workspace") ]
    sent = only(@paneyard.queued)
    assert_equal [ "lab-1", "process", "Write one line." ], sent.values_at("clientKey", "backend", "instructions")
    run_id = result.dig("result", "run_id")
    assert_equal [ run_id ], @paneyard.runs.keys

    @paneyard.update(run_id, "status" => "running", "transcriptTail" => "assistant: a private thought", "lastScreen" => "private too",
                             "promptPath" => "/private/prompt", "transcripts" => [ "private" ], "jobConfig" => { "x" => 1 },
                             "checkpoints" => [ { "n" => 1 }, { "n" => 2 } ], "session" => { "live" => true, "agentStatus" => "working" })
    agent.turn
    job = @server.events.select { |event| event["kind"] == "job" }.last["payload"]["run"]
    assert_equal "running", job["status"]
    assert_equal [ { "n" => 2 } ], job["checkpoints"], "only the last checkpoint"
    assert_no_match(/private|jobConfig|"task"/, JSON.generate(@server.events), "what the session shows or was told stays on the machine")

    @paneyard.finish(run_id, files: { "runs/lab/lab-1/report.md" => "done on the laptop" })
    agent.turn
    upload = only(@server.uploads)
    assert_equal [ "lab-1", "runs/lab/lab-1/report.md", "done on the laptop" ], upload.values_at("launch", "path", "bytes")
    upload_at = @server.requests.index { |request| request["path"].start_with?("/machine/artifacts") }
    last_job_at = @server.requests.rindex { |request| request["path"] == "/machine/events" && request["body"].include?("completed") }
    assert_operator upload_at, :<, last_job_at, "its files go up before the server hears it finished"

    assert_equal (1..@server.events.size).to_a, @server.events.map { |event| event["seq"] }
    assert_equal %w[machine command_result job job job], @server.kinds
    before = [ @server.events.size, @paneyard.queued.size ]
    3.times { agent.turn }
    assert_equal before, [ @server.events.size, @paneyard.queued.size ], "nothing changed, so nothing more is said or done"
    assert_empty JSON.parse(File.read(@state_file))["watching"]
  end

  test "every request carries the machine's token and nothing else of the client's; uploads carry their SHA-256" do
    queue_command("queue-lab-1")
    agent.turn
    run_id = @paneyard.runs.keys.first
    @paneyard.finish(run_id, files: { "a.txt" => "x" })
    agent.turn
    assert(@server.requests.all? { |request| request["headers"]["authorization"] == "Bearer #{FakeFactory::TOKEN}" })
    assert(@server.requests.none? { |request| request["headers"].key?("x-gembani-client") }, "as bin/machine: no version header")
    paths = @server.requests.map { |request| request["path"].split("?").first }.uniq
    assert_equal %w[/machine/events /machine/commands /machine/artifacts], paths
    upload = @server.requests.find { |request| request["path"].start_with?("/machine/artifacts") }
    assert_equal [ "application/octet-stream", Digest::SHA256.hexdigest("x") ], upload["headers"].values_at("content-type", "x-sha256")
    claim = @server.claims.first
    assert_equal({ "looked" => {}, "disk" => { "free" => 500 * GB, "size" => 1000 * GB } }, claim, "a machine with no clones looked at none")
  end

  test "with the server away the machine carries on, and the server catches up once, in order" do
    queue_command("queue-lab-1")
    machine = agent
    machine.turn
    run_id = @paneyard.runs.keys.first
    @server.down = true
    @paneyard.update(run_id, "status" => "running", "session" => { "live" => true })
    machine.turn
    @paneyard.finish(run_id, files: { "report.md" => "r" })
    machine.turn
    assert_equal 1, @said.grep(/server away: .* answered HTTP 503/).size, @said.join("\n")
    assert_empty @server.uploads, "nothing reached it"
    assert_equal %w[machine command_result job], @server.kinds

    @server.down = false
    machine.turn
    # As bin/machine: a turn that cannot reach the server stops there, so the run is looked at
    # again once it is back, and said as it is then.
    assert_equal %w[machine command_result job job], @server.kinds
    assert_equal "completed", @server.events.last["payload"]["run"]["status"]
    assert_equal "report.md", only(@server.uploads)["path"]
    assert_equal (1..4).to_a, @server.events.map { |event| event["seq"] }
    assert_match(/server is back/, @said.join("\n"))
  end

  test "a server that is not there at all, or never answers, is away; a refusal is said in its own words" do
    gone = Role::ServerClient.new(url: "http://127.0.0.1:#{free_port}", token: "t")
    assert_raises(Role::ServerClient::Unreachable) { gone.claim }
    silent = TCPServer.new("127.0.0.1", 0)
    slow = Role::ServerClient.new(url: "http://127.0.0.1:#{silent.addr[1]}", token: "t", timeout: 0.5)
    assert_raises(Role::ServerClient::Unreachable) { slow.events([]) }
    silent.close
    wrong = Role::ServerClient.new(url: @server.url, token: "fm_wrong")
    error = assert_raises(Role::ServerClient::Refused) { wrong.claim }
    assert_equal "unknown machine token", error.message
    error = assert_raises(Role::ServerClient::Refused) { server_client.upload("lab-1", "a.txt", "x", "0" * 64) }
    assert_match(/SHA-256/, error.message)
  end

  test "an answer the server took but the machine never heard of is sent again, and taken once" do
    queue_command("queue-lab-1")
    @server.deaf = "command_result"
    agent.turn
    assert_equal 1, @server.results.size, "the server did take it"
    count = @server.events.size

    @server.deaf = nil
    agent.turn
    assert_equal count, @server.events.size
    sent_again = @server.requests.select { |request| request["path"] == "/machine/events" }.last(2).first
    assert_includes sent_again["body"], "command_result", "the same events, with their numbers, again"
    assert_equal 1, @paneyard.queued.size
  end

  test "a machine that lost what it kept is handed the command again, and Paneyard queues nothing more" do
    queue_command("queue-lab-1")
    @server.deaf = "command_result"
    agent.turn
    @server.events.clear # as if the server had never heard
    File.delete(@state_file)

    @server.deaf = nil
    agent.turn
    assert_equal 2, @paneyard.queued.size, "asked twice, with one key"
    assert_equal 1, @paneyard.runs.size, "queued once"
    assert_equal @paneyard.runs.keys.first, @server.results.last.dig("result", "run_id")
  end

  test "Paneyard refusing a job is the command refused, with its reason; one that does not answer is asked again, then said to be unanswered" do
    queue_command("queue-lab-1", workspace: "elsewhere")
    agent.turn
    assert_equal [ false, "refused", "queue_run: no such workspace" ], @server.results.last.values_at("ok", "class", "error")

    @paneyard.style = :drop
    queue_command("queue-lab-2")
    agent.turn
    assert_equal [ false, "no_answer" ], @server.results.last.values_at("ok", "class")
    assert_equal Role::Worker::ATTEMPTS, @paneyard.queued.count { |sent| sent["clientKey"] == "lab-2" }, "asking again is safe: the key goes with it"

    @paneyard.style = :sse
    queue_command("queue-lab-3")
    agent.turn
    assert @server.results.last["ok"], "an answer as an event stream is read too"
  end

  test "instructions past what Paneyard takes are refused here, and nothing is sent" do
    queue_command("queue-lab-1", instructions: "x" * 20_001)
    agent.turn
    assert_match(/Its brief is 20001 characters; Paneyard takes at most 20000/, @server.results.last["error"])
    assert_empty @paneyard.queued
  end

  test "a job's brief files go to a Paneyard that takes them, and stay in the instructions for one that does not" do
    brief = { "instructions" => "Read inputs/1-run-7.md.", "files" => { "inputs/1-run-7.md" => "One, the whole of it." } }
    queue_command("queue-lab-1", brief: brief)
    agent.turn
    sent = @paneyard.queued.last
    assert_equal [ "Read inputs/1-run-7.md.", { "inputs/1-run-7.md" => "One, the whole of it." } ], sent.values_at("instructions", "files")
    assert_equal [ "inputs/1-run-7.md" ], @server.results.last.dig("result", "files")

    @paneyard.takes_files = false
    Role::Paneyard.forget_schemas
    queue_command("queue-lab-2", brief: brief)
    agent.turn
    sent = @paneyard.queued.last
    assert_not sent.key?("files")
    assert_equal "Write one line.", sent["instructions"]
  end

  test "calling a job off takes a queued run out of Paneyard's queue and closes a running one's session" do
    queue_command("queue-lab-1")
    queue_command("queue-lab-2")
    agent.turn
    first, second = @paneyard.runs.keys
    @paneyard.update(second, "status" => "running", "session" => { "live" => true })
    @server.add_command("cancel-1", "cancel_job", { "run_id" => first, "workspace" => "sim" })
    @server.add_command("cancel-2", "cancel_job", { "run_id" => second, "workspace" => "sim" })
    agent.turn
    said = @server.results.last(2).map { |result| result.dig("result", "said") }
    assert_equal [ "Taken out of Paneyard's queue before it started.", "Its session was closed: the agent quit and its worktree was kept." ], said
    assert_equal %w[cancel_run close_session], @paneyard.names.grep(/cancel|close/)
    assert_equal %w[stopped failed], @paneyard.runs.values.map { |run| run["status"] }
  end

  test "the server can name only the fixed operations; those that need the machine's clones are refused, as a machine with none refuses them" do
    assert_equal %w[queue_job cancel_job run_check stop_check push_branch add_to_branch open_pr ready_pr retarget_pr merge_pr edit_pr close_pr answer_operator_request deliver_operator_secret read_session], Role::Worker::OPS
    @server.add_command("x-1", "rm_rf", { "path" => "/" })
    @server.add_command("x-2", "run_check", { "key" => "c", "repository" => "sim", "name" => "tests", "commit" => "a" * 40 })
    @server.add_command("x-3", "stop_check", { "key" => "c" })
    @server.add_command("x-4", "push_branch", { "repository" => "sim", "branch" => "lab/pr-x" })
    @server.add_command("x-5", "add_to_branch", { "repository" => "sim", "branch" => "lab/pr-x" })
    queue_command("queue-lab-1", inputs: { "key" => "run-7", "checkouts" => [] })
    agent.turn
    errors = @server.results.map { |result| [ result["ok"], result["class"], result["error"] ] }
    assert_equal [
      [ false, "refused", "this machine does not know how to \"rm_rf\"; it knows queue_job, cancel_job, run_check, stop_check, push_branch, add_to_branch, open_pr, ready_pr, retarget_pr, merge_pr, edit_pr, close_pr, answer_operator_request, deliver_operator_secret, read_session" ],
      [ false, "refused", "this machine keeps no clones, so it runs no checks" ],
      [ false, "refused", "this machine runs no checks" ],
      [ false, "refused", "this machine keeps no clones, so it pushes nothing" ],
      [ false, "refused", "this machine keeps no clones, so it changes no branch" ],
      [ false, "refused", "this machine keeps no clones, so it has none of the other project's work to give the job" ]
    ], errors
    assert_empty @paneyard.calls, "nothing was asked of Paneyard"
    assert_nil JSON.parse(File.read(@state_file))["checks"]
  end

  test "what a session shows or was told is a fixed list, and never in what the machine reports" do
    assert_equal %w[transcriptTail lastScreen promptPath transcripts], Role::Worker::PRIVATE
    @paneyard.runs["run-1"] = { "runId" => "run-1", "status" => "running", "task" => "the task", "jobConfig" => {}, "transcriptTail" => "t",
                                "lastScreen" => "s", "promptPath" => "p", "transcripts" => [ "x" ], "checkpoints" => [ 1, 2, 3 ], "arguments" => { "workspace" => "sim" } }
    seen = Role::Worker.new(paneyard: paneyard_client).observe("run-1", "sim")
    assert_equal({ "runId" => "run-1", "status" => "running", "checkpoints" => [ 3 ] }, seen)
  end

  test "the model a job started on is read from its session's events, and only that is said; the events stay here" do
    queue_command("queue-lab-1", driver: "claude")
    agent.turn
    run_id = @paneyard.runs.keys.first
    @paneyard.update(run_id, "status" => "running", "session" => { "status" => "running", "live" => true },
                             "transcript" => [ "[claude-opus-9 session 0f8fad5b-d9cb-469f-a165-70867728950e]" ], # a rendered line is not read for it
                             "session_events" => [ { "kind" => "status", "state" => "launch", "attempt" => 1 }, { "kind" => "input", "text" => "something private" },
                                                   { "kind" => "status", "state" => "session", "session" => "0f8fad5b-d9cb-469f-a165-70867728950e", "model" => "claude-haiku-5-5" } ])
    agent.turn
    run = @server.events.last["payload"]["run"]
    assert_equal "claude-haiku-5-5", run["actualModel"]
    assert_not_includes JSON.generate(@server.events), "something private"
    assert_equal "claude-haiku-5-5", JSON.parse(File.read(@state_file))["watching"][run_id]["model"], "kept: read once"
  end

  test "the budget the server asks for is read from Paneyard at most once a minute, with only its public counters" do
    @server.budget_drivers = %w[claude codex]
    @paneyard.subscription_usage = { "observedAt" => "2026-12-15T10:00:00Z", "account" => "private@example.com",
                                     "windows" => [ { "id" => "five_hour", "usedFraction" => 0.25, "resetAt" => "2026-12-15T12:00:00Z", "durationSeconds" => 18_000, "raw" => "x" }, "junk" ] }
    machine = agent
    machine.turn
    machine.turn
    usage = @server.events.select { |event| event["kind"] == "subscription_usage" }.map { |event| event["payload"] }
    assert_equal %w[claude codex], usage.map { |payload| payload["driver"] }
    assert_equal({ "observedAt" => "2026-12-15T10:00:00Z", "windows" => [ { "id" => "five_hour", "usedFraction" => 0.25, "resetAt" => "2026-12-15T12:00:00Z", "durationSeconds" => 18_000 } ] }, usage.first["usage"])
    assert_equal 2, @paneyard.names.count("get_subscription_usage"), "once for each, then not again within the minute"

    @paneyard.subscription_usage = nil # Paneyard cannot say: nothing is said
    @server.budget_drivers = %w[claude]
    agent.turn
    assert_equal 2, @server.kinds.count("subscription_usage")
  end

  test "what the machine has is said at the start and again only when it changes" do
    found = { "git" => { "version" => "git version 2" } }
    machine = agent(capabilities: -> { found })
    machine.turn
    agent(capabilities: -> { found }).turn
    assert_equal [ { "capabilities" => found } ], @server.events.select { |event| event["kind"] == "machine" }.map { |event| event["payload"] }
    found = found.merge("gh" => { "version" => nil })
    agent(capabilities: -> { found }).turn
    assert_equal 2, @server.kinds.count("machine")
  end

  test "capabilities say each tool, whether gh is signed in, whether Paneyard answers, and gembani's own Paneyard" do
    found = Role::Capabilities.discover(paneyard: paneyard_client, bundled: "c7c99b9af6a5844f2a7f13f971d3ce835cbca39b")
    assert_equal %w[git gh claude codex paneyard trials gembani work_refs input_files check_output pull_requests files_commit repository_sets operator_requests operator_secrets edit_pr close_pr host_load lab_tools session_view], found.keys
    assert_equal true, found["operator_requests"], "a job's agent can ask the operator and wait: operator_request events up, answer_operator_request down"
    assert_equal true, found["input_files"], "queue_job's and run_check's inputs take files: the files of the results taken are fetched here"
    assert_equal true, found["check_output"], "a check's whole output goes up as a file"
    assert_equal true, found["work_refs"], "push_branch and add_to_branch take work_ref: a run's work kept beside origin's branches"
    assert_equal true, found["trials"], "it takes a start_run's factory_file: its checks read a trial's command from a copy here"
    assert_match(/\Agit version/, found["git"]["version"])
    assert_equal({ "answers" => true, "default_backend" => "process", "herdr" => false, "bundled" => true, "version" => "c7c99b9af6a5844f2a7f13f971d3ce835cbca39b" }, found["paneyard"])
    away = Role::Capabilities.paneyard_state(Role::Paneyard.new(url: "http://127.0.0.1:#{free_port}", timeout: 1))
    assert_equal false, away["answers"]
    assert_match(/Paneyard is not reachable/, away["why"])
    assert_equal({ "answers" => false, "why" => "Paneyard URL not found; set PANEYARD_URL" }, Role::Capabilities.paneyard_state(Role::Paneyard.new(url: nil)))
  end

  test "a state file that cannot be written (ENOSPC) is said once, and the loop goes on taking, queuing and reporting" do
    queue_command("queue-lab-1")
    state = Role::State.new(@state_file, log: ->(line) { @said << line })
    state.define_singleton_method(:write) { |_json| raise Errno::ENOSPC, "machine.json.partial" }
    machine = agent(state: state)

    machine.turn
    assert @server.results.last["ok"], "the command was taken and its answer reached the server"
    run_id = @paneyard.runs.keys.first
    @paneyard.update(run_id, "status" => "running", "session" => { "live" => true })
    3.times { machine.turn }
    assert_equal "running", @server.events.last["payload"]["run"]["status"], "what it holds in memory is still reported"
    assert_equal 1, @said.grep(/could not be written \(No space left on device - machine.json.partial\): carrying on/).size, @said.join("\n")
    assert state.unsaved?
    assert_not File.exist?(@state_file)
    assert_equal 1, @paneyard.queued.size, "nothing was done twice"

    state.singleton_class.send(:remove_method, :write) # room again: the next turn writes it whole
    machine.turn
    assert_not state.unsaved?
    assert_match(/is written again/, @said.last)
    kept = JSON.parse(File.read(@state_file))
    assert kept["watching"].key?(run_id)
    assert_empty kept["outbox"]
    assert_equal "600", format("%o", File.stat(@state_file).mode & 0o777)
  end

  test "a turn that raises does not end the loop: it is said once and the next turn goes on" do
    server = Object.new
    calls = 0
    server.define_singleton_method(:claim) do |**|
      calls += 1
      raise Errno::ENOSPC, "a check's log" if calls < 3

      throw :done
    end
    server.define_singleton_method(:events) { |_list| [] }
    machine = Role::Agent.new(server: server, state: Role::State.new(@state_file), worker: Role::Worker.new(paneyard: paneyard_client),
                              capabilities: -> { {} }, log: ->(line) { @said << line })
    catch(:done) { machine.run(interval: 0) }
    assert_equal 3, calls
    assert_equal 1, @said.grep(/this turn failed \(Errno::ENOSPC: No space left on device - a check's log\); trying again/).size, @said.join("\n")
  end

  test "Host.load_report reads only what it can and sends nothing it guessed" do
    report = Gembani::Host.load_report
    assert_operator report["cpus"], :>=, 1
    assert_equal %w[load1 load5 load15], (report.keys & %w[load1 load5 load15]) if File.readable?("/proc/loadavg")
    assert_equal report.keys, report.keys.select { |key| report[key].is_a?(Numeric) && report[key] >= 0 }
    unreadable = Gembani::Host.singleton_class
    unreadable.alias_method :said_was, :said
    unreadable.send(:define_method, :said) { |*_| nil }
    File.singleton_class.alias_method :readable_was, :readable?
    File.singleton_class.send(:define_method, :readable?) { |*_| false }
    begin
      assert_equal %w[cpus], Gembani::Host.load_report.keys
    ensure
      File.singleton_class.send(:alias_method, :readable?, :readable_was)
      unreadable.send(:alias_method, :said, :said_was)
    end
  end

  test "a low disk is told with each call in, and said here when it becomes low and when it has room again" do
    @disk = { "free" => 231 * 1024**2, "size" => 127 * GB, "path" => "/" }
    machine = agent
    machine.turn
    assert_equal 1, @said.grep(/the disk is low: 231 MB free of 127 GB \(Lab is told\)/).size, @said.join("\n")
    machine.turn
    assert_equal 1, @said.grep(/the disk is low/).size

    @disk = { "free" => 60 * GB, "size" => 127 * GB }
    machine.instance_variable_set(:@disk_at, Time.now - 61)
    machine.turn
    assert_equal 1, @said.grep(/the disk has room again/).size
    assert Role::Disk.low?(30 * GB, 2000 * GB), "2% of a big disk is low too"
    assert_not Role::Disk.low?(nil, nil)
    assert_equal [ "512 Bytes", "1.5 KB", "1.15 GB" ], [ 512, 1536, 1_234_567_890 ].map { |bytes| Role::Disk.human(bytes) }
    measured = Role::Disk.measure(File.join(@sandbox, "not", "yet", "machine.json"))
    assert_equal @sandbox, measured["path"], "the nearest place that is there"
    assert_operator measured["size"], :>, 0
  end

  test "a state file bin/machine wrote is carried on from: its runs followed, its events sent once with their numbers, nothing said again" do
    @paneyard.runs["run-old"] = { "runId" => "run-old", "status" => "running", "session" => { "live" => true, "lastSeenAt" => "10:00" }, "arguments" => { "workspace" => "sim" } }
    seen = { "runId" => "run-old", "status" => "running", "session" => { "live" => true }, "checkpoints" => [] }
    capabilities = { "git" => { "version" => "git version 2" } }
    FileUtils.mkdir_p(File.dirname(@state_file))
    File.write(@state_file, JSON.generate(
      "seq" => 7, "outbox" => [ { "seq" => 7, "kind" => "command_result", "payload" => { "key" => "queue-lab-0", "ok" => true, "result" => { "run_id" => "run-old" } } } ],
      "done" => { "queue-lab-0" => { "key" => "queue-lab-0", "ok" => true, "result" => { "run_id" => "run-old" } } },
      "watching" => { "run-old" => { "workspace" => "sim", "launch" => "lab-0", "digest" => Digest::SHA256.hexdigest(JSON.generate(seen)) } },
      "capabilities" => Digest::SHA256.hexdigest(JSON.generate(capabilities))
    ))
    @server.add_command("queue-lab-0", "queue_job", {}) # handed out again: answered from what was kept, not done again
    @server.hand_again = true
    agent(capabilities: -> { capabilities }).turn
    assert_equal [ 7, 8 ], @server.events.map { |event| event["seq"] }
    assert_equal [ "command_result" ] * 2, @server.kinds, "the run, unchanged but for its lastSeenAt, is not said again; nor what the machine has"
    assert_empty @paneyard.queued

    @server.hand_again = false
    @paneyard.update("run-old", "status" => "completed", "session" => { "live" => false, "outcome" => "done" })
    agent(capabilities: -> { capabilities }).turn
    assert_equal [ 9 ], @server.events.select { |event| event["kind"] == "job" }.map { |event| event["seq"] }
    assert_empty JSON.parse(File.read(@state_file))["watching"]
  end

  test "every job queued in gembani's own Paneyard asks for the small set, whatever the server sent; another Paneyard is sent what it was" do
    workspaces = Object.new
    workspaces.define_singleton_method(:prepare!) { |_paneyard, **_given| nil }
    bundled = Role::Worker.new(paneyard: paneyard_client, workspaces: workspaces)
    wanted = { "sessionTools" => "all", "extraMcpServers" => [ "anything", "request_operator" ] }
    [ command_arguments("lab-1"), command_arguments("lab-2").tap { |each| each["queue_arguments"].merge!(wanted) } ].each do |arguments|
      bundled.execute("queue_job", arguments.merge("repository" => "sim", "base_commit" => "b" * 40))
    end
    assert_equal [ [ "report", [ "request_operator" ] ] ] * 2, @paneyard.queued.map { |sent| sent.values_at("sessionTools", "extraMcpServers") }

    plain = Role::Worker.new(paneyard: paneyard_client)
    plain.execute("queue_job", command_arguments("lab-3"))
    sent = @paneyard.queued.last
    assert_equal "lab-3", sent["clientKey"]
    assert_equal [ nil, nil ], sent.values_at("sessionTools", "extraMcpServers"), "a machine on another Paneyard is unchanged"
  end

  test "a job with lab_tools names the server lab_tools beside request_operator, and only on gembani's own Paneyard; another is refused in plain words, nothing queued" do
    workspaces = Object.new
    workspaces.define_singleton_method(:prepare!) { |_paneyard, **_given| nil }
    bundled = Role::Worker.new(paneyard: paneyard_client, workspaces: workspaces)
    bundled.execute("queue_job", command_arguments("lab-1").merge("lab_tools" => true, "repository" => "sim", "base_commit" => "b" * 40))
    bundled.execute("queue_job", command_arguments("lab-2").merge("lab_tools" => false, "repository" => "sim", "base_commit" => "b" * 40))
    assert_equal [ [ "report", [ "request_operator", "lab_tools" ] ], [ "report", [ "request_operator" ] ] ], @paneyard.queued.map { |sent| sent.values_at("sessionTools", "extraMcpServers") }

    plain = Role::Worker.new(paneyard: paneyard_client)
    refused = assert_raises(Role::Worker::Refused) { plain.execute("queue_job", command_arguments("lab-3").merge("lab_tools" => true)) }
    assert_match(/cannot give a job Lab's tools; nothing was queued/, refused.message)
    assert_equal 2, @paneyard.queued.size, "nothing was queued"
  end

  test "lab_tools is reported only with gembani's own Paneyard" do
    assert_equal true, Role::Capabilities.discover(paneyard: paneyard_client, bundled: "c7c99b9a")["lab_tools"]
    assert_not Role::Capabilities.discover(paneyard: paneyard_client, bundled: nil).key?("lab_tools")
  end

  test "with gembani's own Paneyard a herdr job is refused; runs queued in the one used before are followed and called off there" do
    before = FakeMachinePaneyard.new(File.join(@sandbox, "before"))
    before.runs["run-old"] = { "runId" => "run-old", "status" => "running", "session" => { "live" => true }, "arguments" => { "workspace" => "sim" } }
    @paneyard.runs["run-new"] = { "runId" => "run-new", "status" => "queued", "arguments" => { "workspace" => "sim" } }
    worker = Role::Worker.new(paneyard: paneyard_client, bundled: true, before: Role::Paneyard.new(url: before.url, timeout: 5))
    assert_equal "running", worker.observe("run-old", "sim")["status"]
    assert_equal "queued", worker.observe("run-new", "sim", via: "bundled")["status"]

    said = worker.execute("cancel_job", { "run_id" => "run-old", "workspace" => "sim" })
    assert_match "Its session was closed", said["said"]
    assert_equal "failed", before.runs["run-old"]["status"]
    assert_match "Taken out of Paneyard's queue", worker.execute("cancel_job", { "run_id" => "run-new", "workspace" => "sim" })["said"]

    error = assert_raises(Role::Worker::Refused) { worker.execute("queue_job", command_arguments("lab-9", backend: "herdr")) }
    assert_match(/gembani's own Paneyard, which has no herdr/, error.message)
    made = []
    workspaces = Object.new
    workspaces.define_singleton_method(:prepare!) { |_paneyard, **given| made << given }
    with = Role::Worker.new(paneyard: paneyard_client, workspaces: workspaces)
    answer = with.execute("queue_job", command_arguments("lab-9").merge("repository" => "sim", "base_commit" => "b" * 40))
    assert_equal "bundled", answer["via"]
    assert_equal [ { repository: "sim", workspace: "sim", base_branch: "main", base_commit: "b" * 40 } ], made

    # Without gembani's own Paneyard, one Paneyard, as before.
    plain = Role::Worker.new(paneyard: Role::Paneyard.new(url: before.url, timeout: 5))
    assert_equal "failed", plain.observe("run-old", "sim", via: nil)["status"]
  ensure
    before&.stop
  end

  test "the Paneyard client: herdr's absence said plainly, the slice of tools the agent uses, and no URL refused before anything is sent" do
    @paneyard.refuse_herdr = "herdr socket not found"
    error = assert_raises(Role::Paneyard::ToolError) { paneyard_client.queue_run("workspace" => "sim", "backend" => "herdr", "task" => "t") }
    assert_match(/refused because herdr is not there: .* Paneyard said: herdr socket not found/, error.message)
    run_id = paneyard_client.queue_run("workspace" => "sim", "backend" => "process", "task" => "t")["runId"]
    @paneyard.update(run_id, "session" => { "live" => true })
    assert_equal [ run_id ], paneyard_client.list_runs(workspace: "sim").map { |run| run["runId"] }
    assert_equal [ "sim" ], paneyard_client.list_workspaces.map { |workspace| workspace["name"] }
    assert_equal true, paneyard_client.send_session_message(run_id, "hello", workspace: "sim")["submitted"]
    assert_equal({ "runId" => run_id, "message" => "hello", "workspace" => "sim" }, @paneyard.calls.last.last)
    assert_raises(Role::Paneyard::Unreachable) { Role::Paneyard.new(url: nil).get_run("x", workspace: "sim") }
  end

  test "`gembani machine` runs the agent with no locale, and a brief that is not ASCII goes to Paneyard and into its state as it is" do
    brief = "Écris « une ligne » — ünïcode ✓"
    @paneyard.workspaces << { "name" => "café", "defaultBaseBranch" => "main" }
    queue_command("queue-lab-1", instructions: brief, workspace: "café")
    state = File.join(@sandbox, "state", "machine.json")
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    %w[git df].each { |tool| File.symlink(on_path(tool), File.join(tools, tool)) }
    env = { "LANG" => "C", "LC_ALL" => "C", "LANGUAGE" => nil, "HOME" => ENV["HOME"], "GEMBANI_URL" => @server.url, "GEMBANI_TOKEN" => FakeFactory::TOKEN,
            "GEMBANI_STATE" => state, "PANEYARD_URL" => @paneyard.url, "PATH" => [ tools, RbConfig::CONFIG["bindir"] ].join(File::PATH_SEPARATOR),
            "RUBYOPT" => nil, "GEMBANI_PANEYARD_BUNDLED" => nil }
    log = run_machine(env) { @server.kinds.include?("command_result") }
    assert_equal brief, only(@paneyard.queued)["instructions"], log
    assert @server.results.last["ok"], log
    assert_match(/\Amachine: serving #{Regexp.escape(@server.url)}; Paneyard at #{Regexp.escape(@paneyard.url)}/, log)
    assert_equal "git", @server.events.first["payload"]["capabilities"].keys.first
    assert_equal({ "version" => nil }, @server.events.first["payload"]["capabilities"]["gh"], "not installed here")
    kept = JSON.parse(File.binread(state).force_encoding("UTF-8"))
    assert_equal "café", kept["done"]["queue-lab-1"]["result"]["workspace"], "kept as UTF-8"

    # Started again, still with no locale: it reads what it kept and follows the run on.
    @paneyard.update(@paneyard.runs.keys.first, "status" => "running", "session" => { "live" => true, "result" => "à moitié fait" })
    log = run_machine(env) { @server.events.any? { |event| event["kind"] == "job" && event["payload"]["run"]["status"] == "running" } }
    running = @server.events.find { |event| event["kind"] == "job" && event["payload"]["run"]["status"] == "running" }
    assert running, "started again, it did not follow the run: #{log}"
    assert_equal "à moitié fait", running["payload"]["run"]["session"]["result"], log
    assert_equal 1, @paneyard.queued.size, log
    assert_equal (1..@server.events.size).to_a, @server.events.map { |event| event["seq"] }
  end

  test "`gembani machine` is not in the usage, and needs this machine signed in" do
    said, status = Open3.capture2e({ "GEMBANI_URL" => nil, "GEMBANI_TOKEN" => nil, "GEMBANI_ENV" => File.join(@sandbox, "none.env") }, RbConfig.ruby, PROGRAM, "--help")
    assert status.success?
    assert_no_match(/machine agent itself|gembani machine/, said)
    said, status = Open3.capture2e({ "GEMBANI_URL" => nil, "GEMBANI_TOKEN" => nil, "GEMBANI_ENV" => File.join(@sandbox, "none.env") }, RbConfig.ruby, PROGRAM, "machine")
    assert_not status.success?
    assert_match(/not signed in to Factory/, said)
  end

  private

  def queue_command(key, workspace: "sim", instructions: "Write one line.", backend: "process", driver: "claude", brief: nil, inputs: nil)
    arguments = command_arguments(key.sub("queue-", ""), workspace: workspace, instructions: instructions, backend: backend, driver: driver)
    arguments["brief"] = brief if brief
    arguments["inputs"] = inputs if inputs
    @server.add_command(key, "queue_job", arguments)
  end

  def command_arguments(launch, workspace: "sim", instructions: "Write one line.", backend: "process", driver: "claude")
    { "launch" => launch, "queue_arguments" => { "workspace" => workspace, "task" => "Build: #{launch}", "instructions" => instructions, "driver" => driver,
                                                  "backend" => backend, "baseBranch" => "main", "artifacts" => [ "runs/lab/#{launch}/**" ] } }
  end

  def paneyard_client
    Role::Paneyard.new(url: @paneyard.url, timeout: 5)
  end

  def server_client
    Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
  end

  # A machine process: each call is a fresh one reading what the last kept.
  def agent(state: Role::State.new(@state_file, log: ->(line) { @said << line }), capabilities: -> { { "git" => { "version" => "git version 2" } } }, movement: nil)
    Role::Agent.new(server: server_client, state: state, worker: Role::Worker.new(paneyard: paneyard_client),
                    capabilities: capabilities, disk: -> { @disk }, log: ->(line) { @said << line }, movement: movement)
  end

  # `gembani machine` as a program, until `done` or 20 seconds; returns what it said.
  def run_machine(env)
    out = File.join(@sandbox, "machine-#{SecureRandom.hex(3)}.log")
    pid = Process.spawn(env, RbConfig.ruby, PROGRAM, "machine", %i[out err] => out, unsetenv_others: true)
    deadline = Time.now + 20
    sleep 0.1 until yield || Time.now > deadline
    Process.kill("TERM", pid)
    Process.wait(pid)
    File.read(out)
  end

  def on_path(program)
    ENV["PATH"].split(File::PATH_SEPARATOR).map { |directory| File.join(directory, program) }.find { |file| File.executable?(file) }
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end
end
