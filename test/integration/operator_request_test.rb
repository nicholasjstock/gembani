require_relative "../test_helper"
require_relative "../support/machine_fakes"
require "timeout"

# request_operator: a job's agent asks the operator and waits for the answer (docs/request-operator.md).
# The tool (Gembani::OperatorMcp, over pipes) and the machine agent (Gembani::MachineRole::Agent, a turn
# at a time, against the stand-in Factory and Paneyard) meet in the spool directory, as they do on a machine.
class OperatorRequestTest < ClientTest
  Role = Gembani::MachineRole

  def setup
    @server = FakeFactory.new
    @paneyard = FakeMachinePaneyard.new(File.join(@sandbox, "paneyard"))
    @state_file = File.join(@sandbox, "state", "machine.json")
    @spool = File.join(@sandbox, "operator")
    @said = []
    @tools = []
  end

  def teardown
    @tools.each { |tool| tool[:thread].kill }
    @server.stop
    @paneyard.stop
  end

  test "the tool says what it is for, and that no secret goes through it" do
    tool = start_tool("run-new-1")
    send_message(tool, "jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => { "protocolVersion" => "2025-06-18" })
    assert_equal "2025-06-18", read_message(tool, 1).dig("result", "protocolVersion")
    send_message(tool, "jsonrpc" => "2.0", "id" => 2, "method" => "tools/list")
    listed = read_message(tool, 2).dig("result", "tools")
    assert_equal [ "request_operator" ], listed.map { |each| each["name"] }
    assert_equal [ "reason" ], listed.first.dig("inputSchema", "required")
    assert_match(/Never ask them to give you a password, token, code/, listed.first["description"])
  end

  test "a call outside a job this machine follows is answered at once, with an error, and asks nobody" do
    tool = start_tool(nil)
    send_message(tool, call(1, "Sign in please"))
    result = read_message(tool, 1).fetch("result")
    assert result["isError"]
    assert_match(/not a job this machine follows/, result.dig("content", 0, "text"))
    assert_empty Dir[File.join(@spool, "requests", "*")]

    unfollowed = start_tool("run-unknown")
    send_message(unfollowed, call(1, "Sign in please"))
    agent = new_agent
    agent.turn until Timeout.timeout(5) { (result = read_message_if(unfollowed, 1)) } || false
    assert result.dig("result", "isError")
    assert_equal [], @server.kinds.grep(/operator/), "nothing was asked of Factory"
  end

  test "a request is reported once, waits, and is returned the operator's answer; a second answer changes nothing" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    ask(tool, 5, "Sign in to the staging site in the browser.")
    agent.turn
    request = only(events("operator_request")).fetch("payload")
    assert_equal({ "launch" => "job-7", "reason" => "Sign in to the staging site in the browser." }, request.reject { |key, _| key == "request_id" })
    assert_match(/\Areq-\h{16}\z/, request["request_id"])
    assert_nil read_message_if(tool, 5), "the call is still open"
    agent.turn
    assert_equal 1, events("operator_request").size, "reported once however long it waits"

    answer = { "launch" => "job-7", "request_id" => request["request_id"], "answer" => "answered", "response" => "Signed in." }
    @server.add_command("answer-1", "answer_operator_request", answer)
    @server.add_command("answer-2", "answer_operator_request", answer.merge("answer" => "declined", "response" => "No."))
    agent.turn
    assert_equal "The operator answered: Signed in.", read_message(tool, 5).dig("result", "content", 0, "text")
    assert_equal [ { "key" => "answer-1", "ok" => true, "result" => { "resolved" => true, "state" => "answered" } },
                   { "key" => "answer-2", "ok" => true, "result" => { "resolved" => false, "state" => "answered" } } ], @server.results.select { |result| result["key"].start_with?("answer") }
    assert_equal [ "answered" ], events("operator_request_ended").map { |event| event.dig("payload", "ended") }
    assert_empty Dir[File.join(@spool, "*", "*.json")], "nothing is left in the spool once the call has its answer"
  end

  test "a declined request returns the decline to the call" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    ask(tool, 1, "Approve the payment.")
    agent.turn
    id = only(events("operator_request")).dig("payload", "request_id")
    @server.add_command("answer-1", "answer_operator_request", "launch" => "job-7", "request_id" => id, "answer" => "declined", "response" => "Not today.")
    agent.turn
    result = read_message(tool, 1).fetch("result")
    assert_equal "The operator declined: Not today.", result.dig("content", 0, "text")
    assert_not result["isError"], "a decline is an answer"
  end

  test "an answer the agent will not take: another job's, an unknown request, a word that is not an answer" do
    agent, run_id = following("job-7")
    start_tool(run_id)
    ask(@tools.last, 1, "Hello")
    agent.turn
    id = only(events("operator_request")).dig("payload", "request_id")
    good = { "launch" => "job-7", "request_id" => id, "answer" => "answered", "response" => "ok" }
    { "other-job" => good.merge("launch" => "job-8"), "unknown" => good.merge("request_id" => "req-00000000"), "word" => good.merge("answer" => "maybe"),
      "long" => good.merge("response" => "x" * 4001), "id" => good.merge("request_id" => "../x") }.each do |name, arguments|
      @server.add_command(name, "answer_operator_request", arguments)
    end
    agent.turn
    results = @server.results.to_h { |result| [ result["key"], result ] }
    %w[other-job unknown word long id].each { |name| assert_equal [ false, "refused" ], results.fetch(name).values_at("ok", "class"), name }
    assert_equal [], events("operator_request_ended"), "the request is still open"
    assert_nil read_message_if(@tools.last, 1)
  end

  test "cancelling the job ends its request: the call is told, and a late answer is not applied" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    ask(tool, 1, "Sign in.")
    agent.turn
    id = only(events("operator_request")).dig("payload", "request_id")
    @paneyard.update(run_id, "status" => "running", "session" => { "live" => true })
    @server.add_command("cancel", "cancel_job", { "run_id" => run_id, "workspace" => "sim" })
    agent.turn
    result = read_message(tool, 1).fetch("result")
    assert result["isError"]
    assert_match(/cancelled/, result.dig("content", 0, "text"))
    assert_equal [ "cancelled" ], events("operator_request_ended").map { |event| event.dig("payload", "ended") }
    @server.add_command("late", "answer_operator_request", "launch" => "job-7", "request_id" => id, "answer" => "answered", "response" => "Done.")
    agent.turn
    assert_equal({ "resolved" => false, "state" => "cancelled" }, @server.results.find { |each| each["key"] == "late" }["result"])
  end

  test "a request still open when its job ends is ended as job_ended" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    ask(tool, 1, "Sign in.")
    agent.turn
    @paneyard.finish(run_id, files: {})
    agent.turn
    assert_match(/job ended/, read_message(tool, 1).dig("result", "content", 0, "text"))
    assert_equal [ "job_ended" ], events("operator_request_ended").map { |event| event.dig("payload", "ended") }
  end

  test "a call its client cancels, or whose tool goes away, is withdrawn and said so" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    ask(tool, 1, "Sign in.")
    agent.turn
    send_message(tool, "jsonrpc" => "2.0", "method" => "notifications/cancelled", "params" => { "requestId" => 1 })
    assert_equal "The call was withdrawn.", read_message(tool, 1).dig("result", "content", 0, "text")
    agent.turn
    assert_equal [ "withdrawn" ], events("operator_request_ended").map { |event| event.dig("payload", "ended") }

    second = start_tool(run_id)
    ask(second, 2, "Sign in again.")
    agent.turn
    second[:input].close # the agent session ended: its tool process is told so by its input closing
    second[:thread].join(5)
    agent.turn
    assert_equal %w[withdrawn withdrawn], events("operator_request_ended").map { |event| event.dig("payload", "ended") }
  end

  test "the agent restarting loses no request and answers none twice" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    ask(tool, 1, "Sign in.")
    agent.turn
    id = only(events("operator_request")).dig("payload", "request_id")

    restarted = new_agent # a new process: it has only its state file
    restarted.turn
    assert_equal 1, events("operator_request").size, "the request is not reported again"
    @server.add_command("answer-1", "answer_operator_request", "launch" => "job-7", "request_id" => id, "answer" => "answered", "response" => "Done.")
    restarted.turn
    assert_equal "The operator answered: Done.", read_message(tool, 1).dig("result", "content", 0, "text")

    again = new_agent
    @server.hand_again = true
    again.turn # the server never got the answer to its command: it hands it out again
    assert_equal 2, @server.results.count { |each| each["key"] == "answer-1" }
    assert_equal [ { "resolved" => true, "state" => "answered" } ] * 2, @server.results.map { |each| each["result"] }.compact.select { |each| each.key?("resolved") }
    assert_equal 1, events("operator_request_ended").size
  end

  test "a server that is away, or that loses the answer, loses nothing: the request is reported when it is back, once" do
    agent, run_id = following("job-7")
    tool = start_tool(run_id)
    @server.down = true
    ask(tool, 1, "Sign in.")
    agent.turn
    assert_empty events("operator_request")
    @server.down = false
    @server.deaf = "operator_request" # it takes the event and the answer is lost
    agent.turn
    agent.turn
    @server.deaf = nil
    agent.turn
    request = only(events("operator_request"))
    @server.add_command("answer-1", "answer_operator_request", "launch" => "job-7", "request_id" => request["payload"]["request_id"], "answer" => "answered", "response" => "Done.")
    @server.down = true
    agent.turn
    @server.down = false
    assert_nil read_message_if(tool, 1), "the answer has not reached the agent: the call waits"
    agent.turn
    assert_equal "The operator answered: Done.", read_message(tool, 1).dig("result", "content", 0, "text")
  end

  test "a request for a secret: the tool is told it was delivered, never the value; a destination that is not allowed is refused at once" do
    agent, run_id = following("job-7")
    worktree = File.join(@sandbox, "worktree")
    FileUtils.mkdir_p(worktree)
    @paneyard.update(run_id, "worktree" => worktree)
    tool = start_tool(run_id)
    send_message(tool, call(1, "Give me the code.", "kind" => "workspace_file", "path" => "code.txt"))
    wait_until("the request", timeout: 5) { Dir[File.join(@spool, "requests", "*.json")].any? }
    agent.turn
    request = only(events("operator_request")).fetch("payload")
    assert_equal "workspace_file", request.dig("secret_to", "kind")
    assert_nil read_message_if(tool, 1), "the call waits for the secret"
    @server.add_command("secret-1", "deliver_operator_secret", "launch" => "job-7", "request_id" => request["request_id"], "secret" => "tool-secret-77")
    agent.turn
    said = read_message(tool, 1).fetch("result")
    assert_match(/gave the secret and this machine wrote it/, said.dig("content", 0, "text"))
    refute_includes JSON.generate(said), "tool-secret-77"
    assert_equal "tool-secret-77", File.read(File.join(worktree, "code.txt"))
    assert_equal 0o600, File.stat(File.join(worktree, "code.txt")).mode & 0o777
    refute_includes [ JSON.generate(@server.events), File.read(@state_file), @said.join, Dir[File.join(@spool, "**", "*")].select { |f| File.file?(f) }.map { |f| File.read(f) }.join ].join, "tool-secret-77"

    send_message(tool, call(2, "Give me the code.", "kind" => "workspace_file", "path" => "/etc/passwd"))
    wait_until("the request", timeout: 5) { Dir[File.join(@spool, "requests", "*.json")].any? }
    agent.turn
    refused = read_message(tool, 2).fetch("result")
    assert refused["isError"]
    assert_match(/refused and nobody was asked: .*not inside this job's workspace/, refused.dig("content", 0, "text"))
    send_message(tool, call(3, "Give me the code.", "a command line"))
    assert_match(/secret_destination is an object/, read_message(tool, 3).dig("result", "content", 0, "text"))
    assert_equal 1, events("operator_request").size, "only the allowed request reached the operator"
  end

  test "this machine reports the capability, and `gembani operator-mcp` is a stdio server" do
    assert Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), bundled: nil)["operator_requests"]
    input = [ { "jsonrpc" => "2.0", "id" => 1, "method" => "tools/list" }, { "jsonrpc" => "2.0", "id" => 2, "method" => "tools/call", "params" => { "name" => "request_operator", "arguments" => { "reason" => "x" } } } ]
    out, status = Open3.capture2({ "GEMBANI_OPERATOR_DIR" => @spool, "HOME" => ENV["HOME"], "PANEYARD_SCRATCH" => nil, "GEMBANI_OPERATOR_RUN" => nil }, RbConfig.ruby, PROGRAM, "operator-mcp", stdin_data: input.map { |each| JSON.generate(each) }.join("\n") + "\n")
    assert status.success?
    answers = out.lines.map { |line| JSON.parse(line) }.to_h { |each| [ each["id"], each ] }
    assert_equal "request_operator", answers[1].dig("result", "tools", 0, "name")
    assert answers[2].dig("result", "isError"), "not in a job: told so"
  end

  private

  # An agent that follows a job its server queued: [ the agent, its run id ].
  def following(launch)
    @server.add_command("queue-#{launch}", "queue_job", "launch" => launch, "queue_arguments" => { "workspace" => "sim", "task" => "Build: #{launch}", "instructions" => "Write one line.",
                                                                                                    "driver" => "claude", "backend" => "process", "baseBranch" => "main" })
    agent = new_agent
    agent.turn
    run_id = only(@server.results).dig("result", "run_id")
    @paneyard.update(run_id, "status" => "running", "session" => { "live" => true })
    [ agent, run_id ]
  end

  def new_agent
    state = Role::State.new(@state_file, log: ->(line) { @said << line })
    operator = Role::OperatorRequests.new(state: state, directory: @spool, secrets: Role::OperatorSecrets.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5)))
    server = Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
    Role::Agent.new(server: server, state: state, worker: Role::Worker.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), operator: operator), operator: operator,
                    capabilities: -> { { "git" => { "version" => "git version 2" } } }, disk: -> { nil }, log: ->(line) { @said << line })
  end

  def events(kind) = @server.events.select { |event| event["kind"] == kind }

  # The tool, as a job's agent has it: run in the folder of `run`'s scratch (PANEYARD_SCRATCH), on pipes.
  def start_tool(run)
    input_read, input_write = IO.pipe
    output_read, output_write = IO.pipe
    environment = run ? { "PANEYARD_SCRATCH" => "/runtime/scratch/#{run}" } : {}
    server = Gembani::OperatorMcp.new(input: input_read, output: output_write, directory: @spool, environment: environment)
    thread = Thread.new { server.run }
    { thread: thread, input: input_write, output: output_read, seen: {} }.tap { |tool| @tools << tool }
  end

  # The tool is called, and has left its request in the spool.
  def ask(tool, id, reason)
    before = Dir[File.join(@spool, "requests", "*.json")].size
    send_message(tool, call(id, reason))
    wait_until("a request to be written", timeout: 5) { Dir[File.join(@spool, "requests", "*.json")].size > before }
  end

  def call(id, reason, destination = nil)
    { "jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => { "name" => "request_operator", "arguments" => { "reason" => reason, "secret_destination" => destination }.compact } }
  end

  def send_message(tool, message)
    tool[:input].puts(JSON.generate(message))
  end

  # The answer to request `id`, if one is already there.
  def read_message_if(tool, id)
    loop do
      return tool[:seen][id] if tool[:seen][id]
      return nil unless IO.select([ tool[:output] ], nil, nil, 0.3)

      line = tool[:output].gets or return nil
      message = JSON.parse(line)
      tool[:seen][message["id"]] = message
    end
  end

  def read_message(tool, id)
    Timeout.timeout(10) do
      loop do
        found = read_message_if(tool, id)
        return found if found
      end
    end
  end
end
