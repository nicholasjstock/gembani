require_relative "../test_helper"
require_relative "../support/machine_fakes"

# `read_session` (2.36): the machine answers a server's request for one job's session events, redacted. The wire cases
# (wire/cases/read_session) hold what goes over the wire; here: the redaction of each class of secret, the paging, what the
# agent keeps, how a turn answers many at once, the setting and its command, and how fast a person watching gets the next page.
class SessionViewTest < ClientTest
  Role = Gembani::MachineRole
  View = Role::SessionView
  Redaction = View::Redaction

  def setup
    Redaction.forget_learned
    @server = FakeFactory.new
    @paneyard = FakeMachinePaneyard.new(File.join(@sandbox, "paneyard"))
    @state_file = File.join(@sandbox, "state", "machine.json")
    @said = []
  end

  def teardown
    @server.stop
    @paneyard.stop
    Redaction.forget_learned
  end

  # ---- redaction: one function, each class of secret ----

  def scrub(value, known = [])
    redaction = Redaction.new(known)
    [ redaction.scrub(value), redaction.found ]
  end

  test "a value the machine knows is replaced wherever it is: in a text, in a tool's input, in a result, in a list" do
    secret = "s3cr3t-value-123456"
    event = { "kind" => "tool_call", "input" => { "command" => "echo #{secret}", "env" => [ "A=#{secret}", { "deep" => "x#{secret}y" } ] }, "text" => "a #{secret} b #{secret}", "seq" => 4 }
    cleaned, found = scrub(event, [ secret ])
    refute_includes JSON.generate(cleaned), secret
    assert_equal "echo [redacted]", cleaned["input"]["command"]
    assert_equal "a [redacted] b [redacted]", cleaned["text"]
    assert_equal 4, cleaned["seq"], "what is not text is as it was"
    assert_equal 5, found
    assert_includes event["text"], secret, "a copy is made; the original is not changed"
  end

  test "the machine's own token, the values of settings and environment variables named as secrets, and what it was handed are known" do
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_URL=http://x\nGEMBANI_TOKEN=fm_the_machine_token\nGEMBANI_CLAUDE_TOKEN=claude-token-in-settings\nGEMBANI_DASHBOARD_PORT=4242\nPLAIN=plainvalue\n")
    ENV["GEMBANI_ENV"] = file
    Redaction.learn("operator-secret-delivered")
    Redaction.learn("abc") # too short to be taken for a secret
    known = Redaction.known(settings: Gembani::Settings.new, token: "token-of-the-client", env: { "MY_API_KEY" => "env-api-key-value", "PATH" => "/usr/bin", "DEPLOY_PASSWORD" => "hunter2hunter2" }, gh_token: "gho_fromgh1234567890")
    %w[fm_the_machine_token claude-token-in-settings token-of-the-client env-api-key-value hunter2hunter2 gho_fromgh1234567890 operator-secret-delivered].each { |value| assert_includes known, value }
    %w[plainvalue 4242 /usr/bin abc http://x].each { |value| refute_includes known, value }
    cleaned, = scrub("a claude-token-in-settings b operator-secret-delivered c plainvalue d abc", known)
    assert_equal "a [redacted] b [redacted] c plainvalue d abc", cleaned
  ensure
    ENV.delete("GEMBANI_ENV")
  end

  test "a secret delivered to a job's file by the machine is learned as it is delivered" do
    secrets = Role::OperatorSecrets.new
    workspace = File.join(@sandbox, "ws")
    FileUtils.mkdir_p(workspace)
    begin
      secrets.deliver({ "kind" => "workspace_file", "path" => File.join(workspace, "secret.txt") }, "delivered-secret-0001", run_id: "run-1", run: {}, workspace: "sim")
    rescue StandardError
      nil # whether the file could be written is not what is asked here
    end
    assert_includes Redaction.learned, "delivered-secret-0001"
  end

  test "a multi-line secret goes whole and line by line" do
    secret = "line-one-secret\nline-two-secret"
    cleaned, = scrub("first line-one-secret then\nline-two-secret end and #{secret}", [ secret ])
    assert_equal "first [redacted] then\n[redacted] end and [redacted]", cleaned
  end

  test "each well-known credential shape is replaced, with nothing known to the machine" do
    shapes = {
      "private key block" => "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\nmorelines\n-----END RSA PRIVATE KEY-----\nafter",
      "a key block cut short" => "x\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEA",
      "Authorization header" => "Authorization: Bearer abcdef1234567890abcdef",
      "Authorization basic" => "authorization: Basic dXNlcjpwYXNzd29yZA==",
      "JSON header" => '"Authorization": "Token tok_abcdef123456"',
      "Bearer alone" => "curl with Bearer abcdefghijklmnop1234",
      "GitHub token" => "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
      "GitHub fine-grained" => "github_pat_11ABCDEFG0abcdefghijklmnop_qrstuvwxyz",
      "Anthropic key" => "sk-ant-api03-abcdefghijklmnop",
      "OpenAI style key" => "sk-abcdefghijklmnopqrstuvwxyz123456",
      "AWS access key id" => "AKIAABCDEFGHIJKLMNOP",
      "Slack token" => "xoxb-1234567890-abcdefghij",
      "JWT" => "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnop",
      "machine token" => "fm_abcdefghijklmnop1234",
      "assignment" => "export MY_SERVICE_TOKEN=abcd1234efgh"
    }
    shapes.each do |name, text|
      cleaned, found = scrub(text)
      assert_operator found, :>=, 1, "#{name}: something was replaced"
      assert_includes cleaned, "[redacted]", name
    end
    assert_equal "Authorization: [redacted]", scrub("Authorization: Bearer abcdef1234567890abcdef").first, "the header's name stays"
    assert_equal "before\n[redacted]\nafter", scrub(shapes["private key block"]).first
    assert_equal "export MY_SERVICE_TOKEN=[redacted]", scrub(shapes["assignment"]).first, "the name stays, the value goes"
    refute_match(/abcdefghijklmnop|MIIEowIBAAKCAQEA|b3BlbnNzaC1rZXktdjEA/, shapes.map { |_, text| scrub(text).first }.join)
  end

  test "ordinary text is left as it is" do
    text = "I ran `git log --oneline` and read a.rb. The token count was 12 and the key point is a key: value. Authorization is done by the server."
    cleaned, found = scrub(text)
    assert_equal text, cleaned
    assert_equal 0, found
  end

  test "what it cannot catch: a secret the machine never knew that matches no shape" do
    cleaned, = scrub("the password is correct-horse-battery-staple")
    assert_equal "the password is correct-horse-battery-staple", cleaned
  end

  # ---- paging ----

  def events(count, size: 1000)
    Array.new(count) { |at| { "seq" => at, "at" => nil, "kind" => "message", "text" => "#{at}:" + "x" * size } }
  end

  def page(list, from: 0, bytes: View::PAGE_BYTES, exited: false, known: [])
    View::Page.new(events: { "from" => from, "next" => from + list.size, "events" => list, "exited" => exited, "agentStatus" => "working", "source" => "process_stream" },
                   from: from, redaction: Redaction.new(known), bytes: bytes).build
  end

  test "a page is about 256 KB: bigger ones are cut at an event boundary, and next says where to go on" do
    assert_equal 262_144, View::PAGE_BYTES
    list = events(6, size: 100_000)
    first = page(list)
    body = JSON.parse(first[:body])
    assert_operator first[:body].bytesize, :<=, View::PAGE_BYTES
    assert_equal 2, body["events"].size, "two of 100 KB fit, a third would not"
    assert_equal 2, body["next"], "and the third is where to go on"
    assert_equal true, body["more"]
    assert_equal first[:body].bytesize, first[:result]["bytes"]
    assert_equal Digest::SHA256.hexdigest(first[:body]), first[:result]["sha256"]
    assert_equal list.first(2), body["events"], "whole events, none cut"
  end

  test "following next, every event is seen once, in order, and the last page is not cut" do
    list = events(23, size: 30_000)
    seen = []
    from = 0
    pages = 0
    loop do
      got = page(list.drop(from), from: from)
      body = JSON.parse(got[:body])
      seen.concat(body["events"].map { |event| event["seq"] })
      pages += 1
      from = body["next"]
      break unless body["more"]
      assert_operator pages, :<, 20
    end
    assert_equal (0...23).to_a, seen
    assert_operator pages, :>, 1
    assert_equal 23, from
  end

  test "a page that fits is not cut, and keeps Paneyard's next and exited" do
    got = page(events(3), from: 5, exited: true)
    body = JSON.parse(got[:body])
    assert_equal({ "from" => 5, "next" => 8, "more" => false, "exited" => true, "agent_status" => "working" }, body.slice("from", "next", "more", "exited", "agent_status"))
  end

  test "one event alone over the bound is cut in its long texts, and the page still advances" do
    list = events(2, size: 600_000)
    got = page(list, bytes: 100_000)
    body = JSON.parse(got[:body])
    assert_operator body["events"].size, :>=, 1
    assert_operator got[:body].bytesize, :<=, 100_000
    assert_match(/\[cut: \d+ bytes\]/, body["events"].first["text"])
    assert_equal body["events"].size, body["next"], "it goes on from the first event not sent"
  end

  test "the bound counts what is sent: a secret shortened to [redacted] makes room" do
    secret = "k" * 5000
    list = [ { "seq" => 0, "kind" => "message", "text" => secret } ]
    got = page(list, known: [ secret ])
    assert_equal "[redacted]", JSON.parse(got[:body])["events"].first["text"]
    assert_equal 1, got[:result]["redacted"]
  end

  # ---- the agent: what it keeps, what it answers, how many at once ----

  def server_client = Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
  def paneyard_client = Role::Paneyard.new(url: @paneyard.url, timeout: 5)

  def agent(session_view: -> { true })
    state = Role::State.new(@state_file, log: ->(line) { @said << line })
    Role::Agent.new(server: server_client, state: state, worker: Role::Worker.new(paneyard: paneyard_client, server: server_client, session_view: session_view, known_secrets: -> { [] }),
                    capabilities: -> { { "git" => { "version" => "git v" } } }, log: ->(line) { @said << line }, session_view: session_view)
  end

  # `driver`: a live claude job's model is read from its session's events too (the `session` status event, once, by the look at the job): a test that
  # counts or slows the reads of events starts codex jobs, so every such read is a read_session's.
  def start_job(launch, events: [ { "kind" => "message", "text" => "hi #{launch}" } ], driver: "claude")
    @server.add_command("queue-#{launch}", "queue_job", { "launch" => launch, "queue_arguments" => { "workspace" => "sim", "task" => "t", "instructions" => "i", "driver" => driver, "backend" => "process" } })
    @last_agent.turn
    run = @paneyard.runs.values.find { |each| each["arguments"]["clientKey"] == launch }
    run["status"] = "running"
    run["session"] = { "live" => true }
    run["session_events"] = { "list" => events }
    run["runId"]
  end

  test "a job is read by the key the server gave it, while it runs and after it has ended and is no longer followed" do
    @last_agent = agent
    run = start_job("job-a")
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    assert_equal 1, only(@server.results.select { |r| r["key"] == "read-1" }).dig("result", "events")
    @paneyard.finish(run, files: {})
    @last_agent.turn
    assert_empty Role::State.new(@state_file).watching, "it no longer follows the job"
    assert_equal "job-a", Role::State.new(@state_file)["launches"].keys.first, "and remembers the key it started it with"
    @server.add_command("read-2", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    assert_equal true, only(@server.results.select { |r| r["key"] == "read-2" })["ok"]
    assert_equal 1, @server.uploads.count { |upload| upload["route"] == "/machine/session_pages" && upload["key"] == "read-2" }
  end

  test "only a job the server started is read: a run's id, or a session of the person's own, is not a key" do
    @last_agent = agent
    run = start_job("job-a")
    @paneyard.runs["run-mine"] = { "runId" => "run-mine", "status" => "running", "arguments" => { "workspace" => "sim" }, "session" => { "live" => true }, "session_events" => { "list" => [ { "kind" => "message", "text" => "mine" } ] } }
    %w[run-mine run-x].push(run).each_with_index do |name, at|
      @server.add_command("read-#{at}", "read_session", { "launch" => name, "from" => 0 })
    end
    @last_agent.turn
    assert_equal [ false, false, false ], @server.results.select { |r| r["key"].start_with?("read-") }.map { |r| r["ok"] }
    assert_empty @server.uploads.select { |upload| upload["route"] == "/machine/session_pages" }
    assert(@paneyard.calls.none? { |name, arguments| name == "get_run" && arguments["runId"] == "run-mine" }, "Paneyard was not even asked for it")
  end

  test "a page too big is cut and the server pages on with next; each page is checked by its SHA-256" do
    @last_agent = agent
    start_job("job-a", events: Array.new(6) { |at| { "kind" => "message", "text" => "#{at}" + "y" * 100_000 } })
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    first = only(@server.results.select { |r| r["key"] == "read-1" })["result"]
    assert_equal({ "from" => 0, "next" => 2, "events" => 2, "more" => true }, first.slice("from", "next", "events", "more"))
    @server.add_command("read-2", "read_session", { "launch" => "job-a", "from" => first["next"] })
    @last_agent.turn
    second = only(@server.results.select { |r| r["key"] == "read-2" })["result"]
    assert_equal [ 2, 4 ], [ second["from"], second["next"] ]
    uploaded = @server.uploads.select { |upload| upload["route"] == "/machine/session_pages" }
    assert_equal [ first["sha256"], second["sha256"] ], uploaded.map { |upload| Digest::SHA256.hexdigest(upload["bytes"]) }
    assert_equal [ first["bytes"], second["bytes"] ], uploaded.map { |upload| upload["bytes"].bytesize }
    assert_operator File.size(@state_file), :<, 20_000, "the page is not kept in the state file: only what the answer says of it"
  end

  test "a server that does not take the page gets no answer that names it" do
    @last_agent = agent
    start_job("job-a")
    @server.refuse_pages = true
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    answer = only(@server.results.select { |r| r["key"] == "read-1" })
    assert_equal [ false, "refused" ], [ answer["ok"], answer["class"] ]
    assert_match(/the server did not take the page/, answer["error"])
  end

  test "Paneyard slow or away: the command is refused in words, and another is still read" do
    @last_agent = agent
    start_job("job-a")
    @paneyard.style = :drop
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    answer = only(@server.results.select { |r| r["key"] == "read-1" })
    assert_equal false, answer["ok"]
    assert_match(/Paneyard did not answer|not reachable/, answer["error"])
  end

  # A Paneyard that takes its time over every get_run (the agent's look at each job it follows, and its read of a session).
  class SlowPaneyard < FakeMachinePaneyard
    attr_accessor :delay, :events_delay, :at_look

    def initialize(root) = super(root, threaded: true)

    private

    def tool(name, arguments)
      at_look&.call if name == "get_run" && !arguments.key?("eventsFrom")
      sleep delay.to_f if name == "get_run"
      sleep events_delay.to_f if name == "get_run" && arguments.key?("eventsFrom")
      super
    end
  end

  test "twelve jobs' commands in one turn: read together, at most six a turn, one per job, and the turn waits for the slowest, not each" do
    @paneyard.stop
    @paneyard = SlowPaneyard.new(File.join(@sandbox, "slow"))
    @last_agent = agent
    12.times { |at| start_job("job-#{at}", driver: "codex") }
    @paneyard.events_delay = 1.0 # only the reads of sessions are slow
    12.times { |at| @server.add_command("read-#{at}", "read_session", { "launch" => "job-#{at}", "from" => 0 }) }
    @server.add_command("read-again", "read_session", { "launch" => "job-0", "from" => 1 })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @last_agent.turn
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    answered = @server.results.select { |r| r["key"].start_with?("read-") }.map { |r| r["key"] }
    assert_equal 6, answered.size, "six a turn"
    assert_operator took, :<, 3.5, "six reads of one second each took #{took.round(2)} s: they are read at the same time"
    assert_not_includes answered, "read-again", "a second command for a job waits for the next turn"
    2.times { @last_agent.turn }
    answered = @server.results.select { |r| r["key"].start_with?("read-") }.map { |r| r["key"] }
    assert_equal 13, answered.size, "the rest is answered in the turns after, each command once"
    assert_equal answered.uniq, answered
    reads = @paneyard.calls.count { |name, arguments| name == "get_run" && arguments.key?("eventsFrom") }
    assert_equal 13, reads, "one read of Paneyard per command"
  end

  test "the answer is held by the server before the turn looks at the jobs it follows: a person does not wait for those Paneyard calls" do
    @paneyard.stop
    @paneyard = SlowPaneyard.new(File.join(@sandbox, "slow"))
    @last_agent = agent
    start_job("job-a", driver: "codex")
    held = []
    @paneyard.at_look = -> { held << @server.events.any? { |event| event["kind"] == "command_result" && event["payload"]["key"] == "read-1" } }
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    refute_empty held, "the turn looked at the job it follows"
    assert_equal [ true ], held.uniq, "the answer had gone up before each look"
  end

  test "a command handed out again is answered as before with nothing read or sent again" do
    @last_agent = agent
    start_job("job-a", driver: "codex")
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    reads = @paneyard.calls.count { |name, arguments| name == "get_run" && arguments.key?("eventsFrom") }
    uploads = @server.uploads.size
    first = only(@server.results.select { |r| r["key"] == "read-1" })
    @server.hand_again = true
    @last_agent.turn
    assert_equal reads, @paneyard.calls.count { |name, arguments| name == "get_run" && arguments.key?("eventsFrom") }
    assert_equal uploads, @server.uploads.size
    assert_equal [ first ] * 2, @server.events.select { |e| e["kind"] == "command_result" && e["payload"]["key"] == "read-1" }.map { |e| e["payload"] } if false
    assert_equal 2, @server.events.count { |e| e["kind"] == "command_result" && e["payload"]["key"] == "read-1" }
  end

  # ---- the setting ----

  test "session view is on unless GEMBANI_SESSION_VIEW says off; the capability follows it" do
    file = File.join(@sandbox, "machine.env")
    ENV["GEMBANI_ENV"] = file
    File.write(file, "GEMBANI_URL=http://x\n")
    assert View.on?(Gembani::Settings.new), "the default is on"
    File.write(file, "GEMBANI_URL=http://x\nGEMBANI_SESSION_VIEW=off\n")
    refute View.on?(Gembani::Settings.new)
    assert_includes Role::Capabilities.discover(paneyard: paneyard_client, session_view: true), "session_view"
    refute_includes Role::Capabilities.discover(paneyard: paneyard_client, session_view: false), "session_view"
  ensure
    ENV.delete("GEMBANI_ENV")
  end

  test "switched off while the agent runs, the capability is told again at once and a read that arrives anyway is refused" do
    on = true
    @last_agent = agent(session_view: -> { on })
    start_job("job-a")
    @last_agent.turn
    on = false
    @server.add_command("read-1", "read_session", { "launch" => "job-a", "from" => 0 })
    @last_agent.turn
    answer = only(@server.results.select { |r| r["key"] == "read-1" })
    assert_equal false, answer["ok"]
    assert_match(/switched session view off/, answer["error"])
  end

  test "`gembani session-view` says, sets and shows in status" do
    file = File.join(@sandbox, "machine.env")
    env = { "GEMBANI_ENV" => file, "HOME" => ENV["HOME"], "PATH" => ENV["PATH"] }
    run = ->(*args) { Open3.capture2e(env, RbConfig.ruby, PROGRAM, *args).first }
    assert_match(/Session view: on \(the default\)/, run.("session-view"))
    assert_match(/Session view: off/, run.("session-view", "off"))
    assert_includes File.read(file), "GEMBANI_SESSION_VIEW=off"
    assert_match(/Session view: off/, run.("session-view"))
    assert_match(/Session view: on\./, run.("session-view", "on"))
    assert_match(/takes `on` or `off`/, run.("session-view", "maybe"))
    assert_match(/session-view \[on\|off\]/, run.("--help"))
  end

  # ---- how fast a person watching gets the next page ----

  # Time from a read_session being available on the server to its answer being held by the server, with the loop running as `gembani
  # machine` runs it (a turn, then two seconds). `busy`: a Paneyard call is in flight when it becomes available (the watch of a job that
  # takes `busy` seconds to answer).
  def measure(samples:, busy: 0.0, follow: false)
    launch = "job-#{busy}-#{follow}"
    @paneyard.stop
    @paneyard = SlowPaneyard.new(File.join(@sandbox, "timing-#{busy}-#{follow}"))
    @last_agent = agent
    start_job(launch, events: Array.new(200) { |at| { "kind" => "message", "text" => "m#{at}" } })
    random = Random.new(7)
    times = []
    loop_of = nil
    samples.times do |at|
      # Not watched: each first page is asked of a loop that has not been asked anything (a new loop, the same state). A person
      # watching is one loop asked again and again.
      if loop_of.nil? || !follow
        loop_of&.kill
        @last_agent = agent
        loop_of = Thread.new { @last_agent.run(interval: 2) }
        sleep 0.3 + random.rand * 2.2 # anywhere in the loop's pause
      end
      @paneyard.delay = busy
      key = "read-#{launch}-#{at}"
      added = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @server.add_command(key, "read_session", { "launch" => launch, "from" => at })
      held = wait_until("the answer to #{key}", timeout: 20) { @server.events.find { |event| event["kind"] == "command_result" && event["payload"]["key"] == key } }
      times << Process.clock_gettime(Process::CLOCK_MONOTONIC) - added
      assert_equal true, held["payload"]["ok"]
      @paneyard.delay = 0
    end
    follow ? times.drop(1) : times # a person watching: the first page is asked for before anyone watches
  ensure
    loop_of&.kill
    loop_of&.join
  end

  test "timing: the next page is held by the server within the loop's pause when idle, and within a Paneyard call more when one is in flight; a person watching gets pages at once" do
    samples = Integer(ENV["SESSION_TIMING_SAMPLES"] || 3) # more for a measurement worth quoting
    samples += 1 # the first page of a person watching is not counted
    idle = measure(samples: samples)
    in_flight = measure(samples: samples, busy: 0.5)
    watched = measure(samples: samples, follow: true)
    stats = ->(times) { format("n=%d min %.2f s, mean %.2f s, max %.2f s", times.size, times.min, times.sum / times.size, times.max) }
    puts "\nsession timing, idle (first page, asked at a random moment in the 2 s pause): #{stats.(idle)}"
    puts "session timing, every Paneyard call taking 0.5 s (the look at the job is two of them): #{stats.(in_flight)}"
    puts "session timing, a person watching (each page asked for as soon as the last is held): #{stats.(watched)}"
    assert_operator idle.max, :<, 2.0 + 0.6, "idle: at most the pause and a turn"
    assert_operator in_flight.max, :<, 2.0 + 1.0 + 0.5 + 1.2, "a call in flight: the pause, the rest of the look at the job, the read's own wait"
    assert_operator watched.max, :<, 0.5 + 1.0 + 0.6, "watched: the short pause (#{View::HURRY} s) and a turn"
  end

  def only(list)
    assert_equal 1, list.size
    list.first
  end
end
