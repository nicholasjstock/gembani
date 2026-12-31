require_relative "../test_helper"

# script/smoke_checkout_push's own logic, with a scripted player in the agent's place and a
# local bare repository in GitHub's: the real `gembani machine` pushes to it and the real
# `gembani mcp` checks out from it. No model is called and GitHub is not reached, here or
# by anything `tests` runs.
class SmokeCheckoutPushTest < ClientTest
  SMOKE = File.join(ROOT, "script/smoke_checkout_push")

  PLAYER = <<~'RUBY'
    require "json"
    require "open3"
    exit 0 if ARGV.first == "purge"

    how = ENV.fetch("PLAYER")
    server = JSON.parse(File.read(ARGV[ARGV.index("--mcp-config") + 1])).dig("mcpServers", "gembani")
    id = ARGV[ARGV.index("-p") + 1][/result (\d+)/, 1]
    def say(**event) = puts(JSON.generate(event))
    def finish(text) = say(type: "result", result: text, total_cost_usd: 0.0123, num_turns: 3, usage: { input_tokens: 10, output_tokens: 5 })

    if how == "claims"
      finish("I checked it out and ran it. It works! Code: 0123456789abcdef")
      exit
    end

    target = how == "base" ? { project: "smoke", target: "main" } : { target: "result #{id}" }
    requests = [ { jsonrpc: "2.0", id: 1, method: "initialize", params: {} }, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "checkout", arguments: target } } ]
    # B asks again every quarter of the wait (at most 3 s), not every 3 s: the push is seen as soon as machine A has made it.
    out, = Open3.capture2(server["env"].merge("GEMBANI_PUSH_WAIT" => "5"), server["command"], *server["args"], stdin_data: requests.map { |each| JSON.generate(each) }.join("\n") + "\n")
    answer = JSON.parse(out.lines.last)
    say(type: "assistant", message: { content: [ { type: "tool_use", name: "mcp__gembani__checkout" } ] })
    path = answer.dig("result", "structuredContent", "path")
    abort "checkout said: #{answer.dig('result', 'content', 0, 'text')}" unless path

    case how
    when "hangs"
      File.write(ENV.fetch("SEEN"), "checked out")
      sleep 60
    when "reads" then finish(File.read(File.join(path, "gembani_smoke.rb")) + File.read(File.join(path, "gembani_smoke_salt.txt")))
    when "elsewhere"
      copy = File.join(Dir.pwd, "copy")
      system("cp", "-R", path, copy)
      finish(IO.popen([ "ruby", File.join(copy, "gembani_smoke.rb") ], &:read))
    else finish("It printed:\n" + IO.popen([ "ruby", File.join(path, "gembani_smoke.rb") ], &:read))
    end
  RUBY

  # Each test is a script of its own, with a directory, processes and a marker of its own, and most of what it takes is
  # waiting for machine A's next look: the tests wait together. So none of them moves the one HOME the process has
  # (ClientTest's does); the script is given a HOME of the test's own instead, as before.
  parallelize_me!

  def before_setup
    @sandbox = Dir.mktmpdir("gembani-test")
    FileUtils.mkdir_p(File.join(@sandbox, "home"))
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
    @github = File.join(@sandbox, "github")
    @origin = File.join(@github, "someone", "scratch.git")
    FileUtils.mkdir_p(@origin)
    work = File.join(@sandbox, "seed")
    Dir.mkdir(work)
    git(@origin, "init", "--quiet", "--bare")
    git(@origin, "symbolic-ref", "HEAD", "refs/heads/main")
    git(work, "init", "--quiet")
    File.write(File.join(work, "README.md"), "# scratch\n")
    git(work, "add", "-A")
    git(work, "-c", "user.name=t", "-c", "user.email=t@localhost", "commit", "--quiet", "-m", "base")
    git(work, "push", "--quiet", @origin, "HEAD:refs/heads/main")
    @main = git(@origin, "rev-parse", "refs/heads/main")
    # Every ref GitHub's stand-in is asked to change, as "old new ref".
    @written = File.join(@sandbox, "written")
    hook("pre-receive", "cat >> '#{@written}'")
    # Inherited by everything this test's run starts, so its processes can be told from those of
    # another smoke run on the same machine (another check of this suite at the same time).
    @run = SecureRandom.hex(8)
  end

  def hook(name, script)
    file = File.join(@origin, "hooks", name)
    File.write(file, "#!/bin/sh\n#{script}\n")
    File.chmod(0o755, file)
  end

  def git(directory, *arguments)
    out, status = Open3.capture2({ "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }, "git", "-C", directory, *arguments)
    assert status.success?, arguments.inspect
    out.strip
  end

  def environment(how)
    # A person's own gembani settings must not reach either machine.
    { "HOME" => File.join(@sandbox, "home"), "SMOKE_TEST_RUN" => @run, "PLAYER" => how, "SEEN" => @seen, "TMPDIR" => @tmp, "SMOKE_GITHUB_URL" => @github, "GEMBANI_SOURCE" => "/nowhere", "FACTORY_STATE" => "/nowhere" }
  end

  def smoke(how, *arguments)
    out, status = Open3.capture2e(environment(how), RbConfig.ruby, SMOKE, "--github", "someone/scratch", "--claude", @player, *arguments)
    [ out, status.success? ]
  end

  def written
    File.file?(@written) ? File.readlines(@written).map(&:split) : []
  end

  # The one branch written was a new lab/pr-smoke-* one, and it was then deleted.
  def assert_cleaned_up
    assert_equal [ @main ], git(@origin, "for-each-ref", "--format=%(objectname)").lines.map(&:strip)
    made, deleted = written
    assert_equal 2, written.size, written.inspect
    assert_match %r{\Arefs/heads/lab/pr-smoke-\d{8}-\d{6}-\h{8}\z}, made[2]
    assert_match(/\A0+\z/, made[0])
    assert_match(/\A0+\z/, deleted[1])
    assert_equal made[2], deleted[2]
    assert_nothing_left
  end

  def assert_nothing_left
    assert_equal [], Dir.children(@tmp)
    # Everything the script starts carries its marker; count, so no environment is ever printed.
    # Only this test's run: another smoke run may be under way on the same machine.
    assert_equal 0, own_processes
  end

  def own_processes
    IO.popen([ "ps", "axeww", "-o", "command=" ], &:read).lines.grep(/GEMBANI_SMOKE_RUN=\h/).grep(/\bSMOKE_TEST_RUN=#{@run}\b/).size
  end

  test "the unpushed commit is pushed by machine A when machine B asks, and B runs exactly it" do
    out, passed = smoke("runs")
    assert passed, out
    assert_match(/SPENDS TOKENS/, out.lines[0])
    assert_match(/WRITES A BRANCH TO GITHUB.*someone\/scratch/, out.lines[1])
    assert_match "the real Factory server is NOT what this tests", out
    assert_match "Machine B has it: no. On GitHub: no.", out
    assert_no_match(/^  NO /, out)
    assert_match "$0.0123", out
    assert_match "PASSED", out
    assert_cleaned_up
  end

  # Each careless player, and the evidence it cannot give.
  { "claims" => "called gembani's checkout tool", "reads" => "the changed program ran", "base" => "checkout of the result is at exactly",
    "elsewhere" => "the changed program ran" }.each do |how, missing|
    test "an agent that #{how} fails, and no branch is left" do
      out, passed = smoke(how)
      assert_not passed, out
      assert_match(/NO   .*#{Regexp.escape(missing)}/, out)
      assert_match "FAILED", out
      if written.empty? # it never asked, so nothing was pushed
        assert_nothing_left
      else
        assert_cleaned_up
      end
    end
  end

  test "a push machine A cannot make fails, saying why" do
    hook("pre-receive", "echo refused-here >&2; exit 1")
    out, passed = smoke("runs")
    assert_not passed, out
    assert_match(/NO   machine A's gembani agent said it pushed: .*(refused-here|declined)/m, out)
    assert_match "FAILED", out
    assert_nothing_left
  end

  test "TERM after the push still deletes the branch" do
    Open3.popen2e(environment("hangs"), RbConfig.ruby, SMOKE, "--github", "someone/scratch", "--claude", @player) do |_, out, waiter|
      wait_until("the agent to check out", timeout: 60) { File.file?(@seen) }
      assert_equal 1, written.size
      assert_operator own_processes, :>, 0 # what assert_nothing_left counts does see this run
      Process.kill("TERM", waiter.pid)
      said = out.read
      assert_not waiter.value.success?
      assert_match "Interrupted", said
      assert_match "Removed: the branch", said
    end
    assert_cleaned_up
  end

  test "it is refused without a repository to write to" do
    [ [], [ "--github", "nonsense" ] ].each do |arguments|
      out, status = Open3.capture2e(environment("runs"), RbConfig.ruby, SMOKE, "--claude", @player, *arguments)
      assert_not status.success?
      assert_match "owner/name", out
      assert_no_match "SPENDS", out
    end
    assert_nothing_left
  end

  test "a repository that cannot be read costs and writes nothing" do
    out, passed = smoke("runs", "--github", "someone/missing")
    assert_not passed, out
    assert_match "cannot read someone/missing", out
    assert_match "Cost: nothing", out
    assert_equal [], written
    assert_nothing_left
  end

  test "tests in factory.yml never runs it" do
    assert_no_match "smoke", File.read(File.join(ROOT, "factory.yml"))
  end
end
