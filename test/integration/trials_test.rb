require_relative "../test_helper"
require_relative "../support/machine_fakes"
require "open3"

# start_run's factory_file, as `gembani mcp` runs it (Gembani::Trials and Mcp): the file is read
# and kept under this machine's trials, and Lab, a stand-in over real HTTP, is sent its text and
# the copy's id in place of it. Plus the machine agent's sweep of old copies.
class TrialsTest < ClientTest
  Role = Gembani::MachineRole
  FACTORY_YAML = "commands:\n  tests: bin/try-this\nworkflows:\n  default:\n    then:\n    - tests\n".freeze

  def setup
    @posts = []
    @lab = FakeServer.new do |method, path, _head, body|
      next [ 404, { "error" => "no such page" } ] unless method == "POST" && path == "/mcp"

      @posts << body
      lab(JSON.parse(body))
    end
    @work = File.join(@sandbox, "work")
    FileUtils.mkdir_p(@work)
    @trials = File.join(ENV["HOME"], ".local", "share", "gembani", "trials")
  end

  def teardown
    @lab.stop
    @factory&.stop
  end

  test "start_run with factory_file keeps the file's copy and sends Lab its text and the copy's id, the other arguments unchanged" do
    File.write(File.join(@work, "factory.yml"), FACTORY_YAML) # uncommitted, and not in any repository
    out = mcp([ call("start_run", "project" => "sim", "workflow" => "default", "factory_file" => "factory.yml") ])

    sent = only(calls)
    assert_equal %w[project workflow workflow_from], sent["params"]["arguments"].keys.sort, "factory_file is replaced, nothing else changed"
    assert_equal "sim", sent["params"]["arguments"]["project"]
    source = sent["params"]["arguments"]["workflow_from"]
    assert_equal FACTORY_YAML, source["text"]
    assert_match(/\A\h{32}\z/, source["machine_trial"])
    assert_equal FACTORY_YAML, Gembani::Trials.new.text(source["machine_trial"]), "the copy is kept on this machine"
    assert_equal 0o600, File.stat(File.join(@trials, source["machine_trial"], "factory.yml")).mode & 0o777
    assert_equal 0o700, File.stat(File.join(@trials, source["machine_trial"])).mode & 0o777
    assert_equal({ "run" => 7 }, only(out).dig("result", "structuredContent"), "Lab's answer is returned as it is")
  end

  test "without factory_file, start_run is passed on exactly as it was, and nothing is kept" do
    line = call("start_run", "project" => "sim", "workflow" => "default")
    out = mcp([ line ])

    assert_equal JSON.generate(line), only(@posts), "the message is sent byte for byte"
    assert_equal({ "run" => 7 }, only(out).dig("result", "structuredContent"))
    assert_equal [], Gembani::Trials.new.ids
  end

  test "a missing file, a directory, one over 200,000 bytes, one that is not a YAML map and one that is not YAML are each refused plainly; nothing is sent or kept" do
    File.write(File.join(@work, "big.yml"), "a: #{'x' * 200_000}\n")
    File.write(File.join(@work, "list.yml"), "- a\n- b\n")
    File.write(File.join(@work, "broken.yml"), "commands: [\n")
    File.write(File.join(@work, "empty.yml"), "")
    Dir.mkdir(File.join(@work, "dir"))
    {
      "missing.yml" => "does not exist",
      "dir" => "is not a regular file",
      "big.yml" => "is over 200000 bytes",
      "list.yml" => "is not a YAML map",
      "broken.yml" => "is not YAML",
      "empty.yml" => "is not a YAML map",
      "nul\u0000.yml" => "could not be read"
    }.each do |path, why|
      out = mcp([ call("start_run", "project" => "sim", "factory_file" => path) ])
      assert_match why, only(out).dig("error", "message"), path
    end
    assert_equal [], calls.map { |message| message.dig("params", "name") }, "nothing was sent to Lab"
    assert_equal [], Gembani::Trials.new.ids
  end

  test "a refusal by Lab removes the copy kept for it; a run Lab accepts keeps it" do
    File.write(File.join(@work, "factory.yml"), FACTORY_YAML)
    refused = only(mcp([ call("start_run", "workflow" => "refuse", "factory_file" => "factory.yml") ]))
    assert_equal true, refused.dig("result", "isError")
    assert_equal [], Gembani::Trials.new.ids, "a refused run keeps no copy"

    mcp([ call("start_run", "workflow" => "http-refuse", "factory_file" => "factory.yml") ])
    assert_equal [], Gembani::Trials.new.ids, "an HTTP refusal too"

    accepted = only(mcp([ call("start_run", "workflow" => "default", "factory_file" => "factory.yml") ]))
    assert_equal({ "run" => 7 }, accepted.dig("result", "structuredContent"))
    assert_equal 1, Gembani::Trials.new.ids.size
  end

  test "the listed start_run tool has one more property, factory_file; Lab's other tools are listed as Lab has them" do
    tools = only(mcp([ { jsonrpc: "2.0", id: 1, method: "tools/list" } ])).dig("result", "tools")
    start_run = tools.find { |tool| tool["name"] == "start_run" }
    assert_equal %w[project workflow factory_file], start_run["inputSchema"]["properties"].keys
    assert_equal Gembani::Trials::SCHEMA, start_run["inputSchema"]["properties"]["factory_file"]
    assert_equal "a factory.yml on this machine, as it is on disk, to try this run's workflow and commands from without committing it",
                 start_run["inputSchema"]["properties"]["factory_file"]["description"]
    assert_equal [ "project" ], start_run["inputSchema"]["required"], "the rest of the schema is Lab's"
    assert_equal({ "type" => "object" }, tools.find { |tool| tool["name"] == "get" }["inputSchema"])
    assert_includes tools.map { |tool| tool["name"] }, "checkout", "this machine's own tools are listed too"
  end

  test "the machine's agent removes copies older than 14 days, and looks at most once an hour" do
    store = Gembani::Trials.new(root: File.join(@sandbox, "trials"))
    old = store.keep("commands: {}\n")
    fresh = store.keep("commands: {}\n")
    make_old(store, old)
    said = []
    machine = agent(store, said)

    machine.turn
    assert_equal [ fresh ], store.ids
    assert_equal [ "1 trial copy of factory.yml older than 14 days removed" ], said.grep(/trial copy/).map { |line| line.sub(/\A\S+ /, "") }

    later = store.keep("commands: {}\n")
    make_old(store, later)
    machine.turn
    assert_equal [ fresh, later ].sort, store.ids.sort, "not again within the hour"
  end

  private

  # The stand-in Lab: its tools, and what its start_run answers (a workflow named `refuse` or
  # `http-refuse` is refused, in the two ways Lab refuses).
  def lab(message)
    case message["method"]
    when "tools/list"
      [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "result" => { "tools" => [
        { "name" => "start_run", "inputSchema" => { "type" => "object", "required" => [ "project" ], "properties" => {
          "project" => { "type" => "string" }, "workflow" => { "type" => "string" } } } },
        { "name" => "get", "inputSchema" => { "type" => "object" } } ] } } ]
    when "tools/call"
      case message.dig("params", "arguments", "workflow")
      when "refuse" then [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "result" => { "content" => [ { "type" => "text", "text" => "no such workflow" } ], "isError" => true } } ]
      when "http-refuse" then [ 422, { "error" => "no such workflow" } ]
      else [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "result" => { "content" => [ { "type" => "text", "text" => "started" } ], "structuredContent" => { "run" => 7 }, "isError" => false } } ]
      end
    else [ 200, { "jsonrpc" => "2.0", "id" => message["id"], "result" => {} } ]
    end
  end

  def call(name, arguments)
    { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }
  end

  # The messages Lab was sent as tools/call, parsed.
  def calls
    @posts.map { |body| JSON.parse(body) }.select { |message| message["method"] == "tools/call" }
  end

  # `gembani mcp`, as a session runs it, with Lab as the FakeServer above; its answers, parsed.
  def mcp(messages, chdir: @work)
    environment = { "HOME" => ENV["HOME"], "GEMBANI_URL" => @lab.url, "GEMBANI_TOKEN" => "fm_test", "GEMBANI_ENV" => File.join(@sandbox, "none.env") }
    out, err, status = Open3.capture3(environment, RbConfig.ruby, PROGRAM, "mcp", stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n", chdir: chdir)
    assert status.success?, err
    out.lines.map { |line| JSON.parse(line) }
  end

  def make_old(store, id)
    stamp = Time.now - 15 * 24 * 60 * 60
    File.utime(stamp, stamp, File.join(store.root, id, "factory.yml"))
  end

  def agent(store, said)
    @factory ||= FakeFactory.new
    state = Role::State.new(File.join(@sandbox, "state", "machine.json"))
    Role::Agent.new(server: Role::ServerClient.new(url: @factory.url, token: FakeFactory::TOKEN, timeout: 5), state: state,
                    worker: Role::Worker.new(trials: store), capabilities: -> { {} }, disk: -> { nil }, log: ->(line) { said << line }, trials: store)
  end
end
