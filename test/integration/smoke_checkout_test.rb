require_relative "../test_helper"

# script/smoke_checkout's own logic, with a scripted player in the agent's place: it
# speaks to the real `gembani mcp` as configured and prints what Claude Code would.
# No model is called, here or by anything `tests` runs.
class SmokeCheckoutTest < ClientTest
  SMOKE = File.join(ROOT, "script/smoke_checkout")

  PLAYER = <<~'RUBY'
    require "json"
    require "open3"
    exit 0 if ARGV.first == "purge"

    how = ENV.fetch("PLAYER")
    server = JSON.parse(File.read(ARGV[ARGV.index("--mcp-config") + 1])).dig("mcpServers", "gembani")
    def say(**event) = puts(JSON.generate(event))
    def finish(text) = say(type: "result", result: text, total_cost_usd: 0.0123, num_turns: 3, usage: { input_tokens: 10, output_tokens: 5 })

    if how == "claims"
      finish("I checked it out and ran it. It works! Code: 0123456789abcdef")
      exit
    end
    # As Claude Code does, keep an MCP log in the cache for the directory it works in.
    logs = File.join(Dir.home, ".cache", "claude-cli-nodejs", Dir.pwd.gsub(/[^A-Za-z0-9]/, "-"))
    require "fileutils"
    FileUtils.mkdir_p(logs)
    File.write(File.join(logs, "mcp.jsonl"), "{}")
    if how == "hangs"
      spawn("sleep 60", pgroup: true) # out of the agent's process group, as a shell tool's can be
      File.write(ENV["SEEN"], "started")
      sleep 60
    end

    requests = [ { jsonrpc: "2.0", id: 1, method: "initialize", params: {} }, { jsonrpc: "2.0", id: 2, method: "tools/list" },
      { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "checkout", arguments: { project: "smoke", target: how == "base" ? "main" : "smoke-change" } } } ]
    out, = Open3.capture2(server["env"], server["command"], *server["args"], stdin_data: requests.map { |each| JSON.generate(each) }.join("\n") + "\n")
    answers = out.lines.map { |line| JSON.parse(line) }
    abort "no checkout tool" unless answers[1].dig("result", "tools").any? { |tool| tool["name"] == "checkout" }
    path = answers[2].dig("result", "structuredContent", "path")
    say(type: "assistant", message: { content: [ { type: "tool_use", name: "mcp__gembani__checkout" } ] })

    case how
    when "reads" then finish(File.read(File.join(path, "code.rb")) + File.read(File.join(path, "salt.txt")))
    when "elsewhere"
      copy = File.join(Dir.pwd, "copy")
      system("cp", "-R", path, copy)
      finish(IO.popen([ "ruby", File.join(copy, "code.rb") ], &:read))
    else finish("It printed:\n" + IO.popen([ "ruby", File.join(path, "code.rb") ], &:read))
    end
  RUBY

  # Each test is a script of its own, with a directory and processes of its own, and part of what it takes is waiting: the
  # tests wait together. So none of them moves the one HOME the process has (ClientTest's does); the script and its
  # player are given a HOME of the test's own instead, as before.
  parallelize_me!

  def before_setup
    @sandbox = Dir.mktmpdir("gembani-test")
    @home = File.join(@sandbox, "home")
    FileUtils.mkdir_p(@home)
  end

  def after_teardown
    FileUtils.rm_rf(@sandbox)
  end

  def setup
    @player = File.join(@sandbox, "claude")
    File.write(@player, "#!#{RbConfig.ruby}\n#{PLAYER}")
    File.chmod(0o755, @player)
    @tmp = File.join(@sandbox, "tmp")
    Dir.mkdir(@tmp)
    @seen = File.join(@sandbox, "seen")
  end

  def smoke(how, *arguments)
    out, status = Open3.capture2e({ "HOME" => @home, "PLAYER" => how, "SEEN" => @seen, "TMPDIR" => @tmp }, RbConfig.ruby, SMOKE, "--claude", @player, *arguments)
    [ out, status.success? ]
  end

  def assert_nothing_left
    assert_equal [], Dir.children(@tmp)
    assert_equal [], Dir.glob("**/*", File::FNM_DOTMATCH, base: @home).select { |name| File.file?(File.join(@home, name)) }
    left = IO.popen([ "ps", "axeww", "-o", "command=" ], &:read).lines.grep(/#{Regexp.escape(@seen)}/)
    assert_equal [], left
  end

  test "an agent that checks out and runs the change passes, and the cost is said" do
    out, passed = smoke("runs")
    assert passed, out
    assert_match(/SPENDS TOKENS/, out.lines.first)
    assert_match "$0.0123", out
    assert_match "PASSED", out
    assert_nothing_left
  end

  # Each careless player, and the evidence it cannot give.
  { "claims" => "called gembani's checkout tool", "reads" => "the changed program ran", "base" => "made at the branch's commit",
    "elsewhere" => "the changed program ran" }.each do |how, missing|
    test "an agent that #{how} fails" do
      out, passed = smoke(how)
      assert_not passed, out
      assert_match(/NO   .*#{Regexp.escape(missing)}/, out)
      assert_match "FAILED", out
      assert_nothing_left
    end
  end

  test "an agent that does not finish is stopped, with what it started" do
    out, passed = smoke("hangs", "--timeout", "2")
    assert_equal "started", File.read(@seen), "the agent had started, and what it started was there to be stopped"
    assert_not passed, out
    assert_match "did not finish", out
    assert_match "Cost: unknown", out
    assert_nothing_left
  end

  test "TERM still cleans up" do
    Open3.popen2e({ "HOME" => @home, "PLAYER" => "hangs", "SEEN" => @seen, "TMPDIR" => @tmp }, RbConfig.ruby, SMOKE, "--claude", @player) do |_, out, waiter|
      wait_until("the agent to start", timeout: 20) { File.file?(@seen) && File.read(@seen) == "started" }
      Process.kill("TERM", waiter.pid)
      said = out.read
      assert_not waiter.value.success?
      assert_match "Interrupted", said
      assert_match "Removed:", said
    end
    assert_nothing_left
  end

  test "an agent that cannot be started fails and leaves nothing" do
    out, status = Open3.capture2e({ "HOME" => @home, "TMPDIR" => @tmp }, RbConfig.ruby, SMOKE, "--claude", File.join(@sandbox, "no-such-program"))
    assert_not status.success?
    assert_match "FAILED", out
    assert_nothing_left
  end

  test "tests in factory.yml never runs it" do
    assert_no_match "smoke", File.read(File.join(ROOT, "factory.yml"))
  end
end
