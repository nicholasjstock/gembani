require_relative "../test_helper"
require_relative "../support/machine_fakes"
require_relative "../support/fake_paneyard"

# `gembani work` end to end with no Lab on the machine: it runs gembani's own Paneyard (a
# fake, installed from a git repository as the real one is) and gembani's own machine agent
# (`gembani machine`, for real), against a stand-in Factory server. A run bin/machine was
# following is followed to its end; a second `work` refuses while one runs; TERM stops the
# agent, then Paneyard; with no locale in the environment both get a UTF-8 one.
class GembaniWorkTest < ClientTest
  include FakePaneyardOrigin

  RUN = "run-20261215-120000-0ld1"

  def setup
    @server = FakeFactory.new
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    @client = File.join(@sandbox, "bin", "gembani") # an installed copy, nothing beside it
    FileUtils.mkdir_p([ File.dirname(@file), File.dirname(@client) ])
    File.write(@file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=#{FakeFactory::TOKEN}\n")
    @origin = File.join(@sandbox, "paneyard-origin")
    @commit = paneyard_commit("one")
    pin(@client, @commit)
    @paneyard_state = File.join(@home, ".local/state/gembani/paneyard")
    @factory_state = File.join(@home, ".local/state/factory")
    # Where a person once kept Lab, still named: what it holds would say so if it were ever run or read.
    @lab = File.join(@sandbox, "lab")
    @touched = File.join(@sandbox, "lab-was-used")
    FileUtils.mkdir_p([ File.join(@lab, "bin"), File.join(@lab, "config") ])
    File.write(File.join(@lab, "bin", "machine"), "#!/bin/sh\ntouch #{@touched}\nexec sleep 600\n", perm: 0o755)
    File.write(File.join(@lab, "config", "environment.rb"), "File.write(#{@touched.inspect}, 'required')\n")
    @env = { "HOME" => @home, "GEMBANI_ENV" => @file, "GEMBANI_LAB" => @lab, "GEMBANI_PANEYARD_ORIGIN" => @origin,
             "GEMBANI_PANEYARD_START_SECONDS" => "30", "LANG" => nil, "LC_ALL" => nil, "LC_CTYPE" => nil,
             "PANEYARD_URL" => nil, "XDG_STATE_HOME" => nil, "XDG_CONFIG_HOME" => nil, "CLAUDE_CONFIG_DIR" => nil, "CODEX_HOME" => nil, "RUBYOPT" => nil }
    @works = []
  end

  def teardown
    @works.each { |work| stop(work) }
    @server.stop
  end

  test "work runs gembani's own Paneyard and machine agent with no Lab: an old run is followed, a second work refuses, TERM stops the agent then Paneyard" do
    # What bin/machine left: the state file, with a run of gembani's own Paneyard in flight,
    # and the lock file of a `work` that has gone (nothing holds it).
    FileUtils.mkdir_p(@factory_state)
    File.write(File.join(@factory_state, "machine.json"), JSON.generate(
      "seq" => 4, "outbox" => [], "done" => {},
      "watching" => { RUN => { "workspace" => "sim", "launch" => "lab-old", "via" => "bundled", "digest" => "0" * 64 } }
    ))
    File.write(File.join(@factory_state, "work.lock"), "999999\n")
    FileUtils.mkdir_p(File.join(@paneyard_state, "storage", "runs"))
    File.write(File.join(@paneyard_state, "storage", "runs", "#{RUN}.json"),
      JSON.generate("runId" => RUN, "status" => "completed", "session" => { "live" => false, "outcome" => "done" }, "checkpoints" => []))

    first = start
    wait_for(first, /machine: serving #{Regexp.escape(@server.url)}; Paneyard at http:\/\/127\.0\.0\.1:\d+/)
    agent = agent_pid
    paneyard = JSON.parse(File.read(File.join(@paneyard_state, "running.json")))["pid"]
    File.write(File.join(@paneyard_state, "storage", "agent_pid"), "#{agent}\n")

    # Lab is named and ignored, once; nothing of it is run or read.
    assert_equal 1, first[:said].scan("GEMBANI_LAB is set (#{@lab}): it is ignored. gembani #{Gembani::VERSION} runs its own machine agent and needs no checkout of Lab").size, first[:said]
    assert_match(/#{Regexp.escape(RbConfig.ruby)} #{Regexp.escape(File.realpath(@client))} machine/, command_of(agent)) if command_of(agent)
    assert_equal File.read(File.join(@factory_state, "work.lock")).strip, first[:thread].pid.to_s, "the lock says who holds it now"

    # The run bin/machine was following, followed to its end and said once, numbered after its events.
    job = wait_until { @server.events.find { |event| event["kind"] == "job" } }
    assert_equal [ RUN, "completed", 5 ], [ job.dig("payload", "run", "runId"), job.dig("payload", "run", "status"), @server.events.first["seq"] ]
    wait_until { JSON.parse(File.read(File.join(@factory_state, "machine.json")))["watching"].empty? }

    # No locale here: Paneyard (and so its jobs) and the agent get a UTF-8 one.
    assert_match "No locale in this environment (LANG): Paneyard, the machine agent and their jobs run with LANG=", first[:said]
    utf8 = first[:said][/run with LANG=(\S+)\./, 1]
    assert_match(/UTF-8\z/, utf8)
    assert_equal utf8, JSON.parse(File.read(File.join(@paneyard_state, "storage", "env.json")))["LANG"]
    assert_equal utf8, environment_of(agent)["LANG"] if environment_of(agent)

    # A second work refuses, and touches nothing of the first's.
    said, status = Open3.capture2e(@env, RbConfig.ruby, @client, "work")
    assert_not status.success?, said
    assert_match "Another `gembani work` (process #{first[:thread].pid}) already runs on this machine: two would share its state (#{@factory_state}) and stop each other's Paneyard. This one does not start.", said
    assert_no_match(/Installing|answers at|Stopping/, said)
    assert_equal [ agent, paneyard ], [ agent_pid, JSON.parse(File.read(File.join(@paneyard_state, "running.json")))["pid"] ]
    Process.kill(0, -paneyard)

    # TERM: the agent ends first, then Paneyard; the lock and the pid file go with them.
    Process.kill("TERM", first[:thread].pid)
    assert first[:thread].value.success?, first[:said]
    assert_match "Stopping: the machine agent, then Paneyard #{@commit[0, 12]} (its agent sessions go on).", first[:said]
    assert_equal({ "agent_alive" => false }, JSON.parse(File.read(File.join(@paneyard_state, "storage", "term.json"))), "Paneyard was stopped after the agent had ended")
    assert_raises(Errno::ESRCH) { Process.kill(0, agent) }
    assert_raises(Errno::ESRCH) { Process.kill(0, -paneyard) }
    assert_not File.exist?(File.join(@factory_state, "machine.pid"))
    File.open(File.join(@factory_state, "work.lock")) { |lock| assert lock.flock(File::LOCK_EX | File::LOCK_NB), "the lock is let go" }

    assert_not File.exist?(@touched), "nothing of Lab's was run or required"
    assert(@server.requests.all? { |request| request["headers"]["authorization"] == "Bearer #{FakeFactory::TOKEN}" })

    # Started again, the lock is free and taken; the run is not said again.
    again = start
    wait_for(again, /machine: serving/)
    agent_pid(not_equal: agent)
    assert_equal 1, @server.events.count { |event| event["kind"] == "job" }
  end

  test "an installed work finds the server's newer gembani while a job runs, keeps calling in, takes nothing new, and moves once it has ended: same pid, lock and pid file kept" do
    served = File.join(@sandbox, "served")
    pin(served, @commit)
    @server.client = File.read(served)
    File.write(@client, File.read(@client).sub(/^  VERSION = "[^"]+"/, '  VERSION = "0.1"'))
    FileUtils.mkdir_p(@factory_state)
    File.write(File.join(@factory_state, "machine.json"), JSON.generate(
      "seq" => 0, "outbox" => [], "done" => {},
      "watching" => { RUN => { "workspace" => "sim", "launch" => "lab-old", "via" => "bundled", "digest" => "0" * 64 } }
    ))
    FileUtils.mkdir_p(File.join(@paneyard_state, "storage", "runs"))
    record = File.join(@paneyard_state, "storage", "runs", "#{RUN}.json")
    File.write(record, JSON.generate("runId" => RUN, "status" => "running", "session" => { "live" => true }, "checkpoints" => []))

    first = start
    wait_for(first, /gembani #{Regexp.escape(Gembani::VERSION)} is there \(this is 0\.1\): taking no new work/)
    pid = first[:thread].pid
    turns = turns_taken
    claims = @server.claims.size
    wait_until { turns_taken >= turns + 2 } # two turns of the agent, the first one whole: the test is that nothing happens in them
    assert_not_includes first[:said], "moving to gembani", "a job runs: it waits"
    assert_match(/VERSION = "0\.1"/, File.read(@client))
    assert_equal pid.to_s, File.read(File.join(@factory_state, "work.lock")).strip
    assert_operator @server.claims.size, :>, claims, "it keeps calling in meanwhile"
    assert_equal({ "moving_to" => Gembani::VERSION, "jobs" => 1, "checks" => 0 }, @server.claims.last["waits"], "and says what it waits for")
    capabilities = @server.events.select { |event| event["kind"] == "machine" }.last.dig("payload", "capabilities", "gembani")
    assert_equal({ "version" => "0.1", "moving_to" => Gembani::VERSION }, capabilities)
    old_agent = agent_pid

    File.write(record, JSON.generate("runId" => RUN, "status" => "completed", "session" => { "live" => false, "outcome" => "done" }, "checkpoints" => []))
    wait_for(first, /Starting again: .*#{Regexp.escape(@client)} work/)
    wait_until { first[:said].scan("machine: serving").size == 2 }
    assert_match(/VERSION = "#{Regexp.escape(Gembani::VERSION)}"/, File.read(@client))
    assert first[:thread].alive?, first[:said]
    assert_equal pid.to_s, File.read(File.join(@factory_state, "work.lock")).strip, "the lock is held by the same process, again"
    new_agent = agent_pid(not_equal: old_agent)
    assert_equal new_agent.to_s, File.read(File.join(@factory_state, "machine.pid")).strip
    assert_equal 1, @server.events.count { |event| event["kind"] == "job" && event.dig("payload", "run", "status") == "completed" }, "the job's end was said once, before the move"
    said, status = Open3.capture2e(@env, RbConfig.ruby, @client, "work")
    assert_not status.success?, said
    assert_match "Another `gembani work` (process #{pid}) already runs", said
    wait_until { @server.events.select { |event| event["kind"] == "machine" }.last.dig("payload", "capabilities", "gembani") == { "version" => Gembani::VERSION } }
  end

  test "an installed work that is idle moves to the server's newer gembani at once" do
    served = File.join(@sandbox, "served")
    pin(served, @commit)
    @server.client = File.read(served)
    File.write(@client, File.read(@client).sub(/^  VERSION = "[^"]+"/, '  VERSION = "0.1"'))
    first = start
    wait_for(first, /Starting again: /)
    wait_until { first[:said].scan("machine: serving").size == 2 }
    assert_match(/VERSION = "#{Regexp.escape(Gembani::VERSION)}"/, File.read(@client))
    assert_equal first[:thread].pid.to_s, File.read(File.join(@factory_state, "work.lock")).strip
    claims = @server.claims.size
    wait_until { @server.claims.size > claims } # a turn of the new agent: it must not move again in it
    assert_equal 1, first[:said].scan("Starting again").size, "the newer one does not move again"
  end

  test "on Lab's machine the program it was started as is Lab's bin/gembani: its version is the one asked, and it is what runs again" do
    root = File.join(@sandbox, "labroot")
    FileUtils.mkdir_p([ File.join(root, "bin"), File.join(root, "tmp/client") ])
    File.write(File.join(root, "bin/gembani"), "#!/usr/bin/env ruby\nputs ARGV == [ 'version' ] ? '99.0' : 'wrong'\n", perm: 0o755)
    program = File.join(root, "tmp/client/gembani")
    File.write(program, "# the client Lab wrote\n", perm: 0o755)
    movement = Gembani::Movement.new(program: program, running: Gembani::VERSION)
    assert_equal "99.0", movement.newer
    assert_equal [ RbConfig.ruby, File.join(root, "bin/gembani"), "work" ], movement.command([ "work" ])
    assert_nil Gembani::Movement.new(program: program, running: "99.0").newer, "the same version is not newer"
    assert_nil Gembani::Movement.new(program: program, running: "100.0").newer
  end

  test "the program reads nothing of Lab: no file outside itself is loaded, and GEMBANI_LAB only for the note that it is ignored" do
    source = File.read(PROGRAM)
    assert_empty source.scan(/^\s*(?:require_relative|load|autoload)\s*\(?\s*["'A-Z_a-z].*$/).reject { |line| line.match?(/\bload\s*(?:=|&&)/) }, "one file: nothing beside it is loaded"
    required = source.scan(/^\s*require\s+"([^"]+)"/).flatten.uniq
    required.each { |name| assert_match(/\A(?:json|net\/http|uri|open3|fileutils|rbconfig|socket|ipaddr|time|securerandom|digest|timeout|shellwords|tmpdir|base64|io\/console|etc|tempfile|yaml|openssl|pathname|set|erb|cgi|webrick|stringio|zlib)\z/, name, "#{name} is Ruby's own") }
    assert_equal [ %(Gembani.env_name("LAB")) ], source.scan(/[^\n]*\bLAB\b[^\n]*/).map { |line| line[/Gembani\.env(?:_name)?\("LAB"\)/] }.compact, "read once, to say it is ignored"
    assert_no_match(/config\/environment|bin\/machine"/, source)
  end

  private

  def start
    said = +""
    input, output, thread = Open3.popen2e(@env, RbConfig.ruby, @client, "work")
    input.close
    Thread.new { output.each_line { |line| said << line } }
    work = { thread: thread, said: said }
    @works << work
    work
  end

  def wait_for(work, pattern, seconds: 30)
    deadline = Time.now + seconds
    until (found = work[:said].match(pattern))
      flunk "never said #{pattern.inspect}:\n#{work[:said]}" if Time.now > deadline || !work[:thread].alive?
      sleep 0.1
    end
    found
  end

  def wait_until(seconds: 30)
    deadline = Time.now + seconds
    loop do
      found = yield
      return found if found
      flunk "it never happened:\n#{@works.map { |work| work[:said] }.join("\n---\n")}" if Time.now > deadline

      sleep 0.1
    end
  end

  # Turns the agent has taken while a run was followed: it asks Paneyard about the run once in each.
  def turns_taken
    calls = File.join(@paneyard_state, "storage", "calls.jsonl")
    File.file?(calls) ? File.readlines(calls).count { |line| line.start_with?('["get_run"') } : 0
  end

  # The agent `work` runs now, as its pid file names it.
  def agent_pid(not_equal: nil)
    file = File.join(@factory_state, "machine.pid")
    wait_until do
      pid = File.file?(file) ? File.read(file).to_i : 0
      begin
        pid if pid.positive? && pid != not_equal && Process.kill(0, pid)
      rescue Errno::ESRCH
        nil
      end
    end
  end

  # Where the system shows them (Linux's /proc); nil elsewhere.
  def environment_of(pid)
    file = "/proc/#{pid}/environ"
    File.binread(file).split("\0").to_h { |line| line.split("=", 2) } if File.readable?(file)
  end

  def command_of(pid)
    file = "/proc/#{pid}/cmdline"
    File.binread(file).split("\0").join(" ") if File.readable?(file)
  end

  def stop(work)
    running = File.join(@paneyard_state, "running.json")
    pids = [ work[:thread].pid ]
    pids << -JSON.parse(File.read(running))["pid"] if File.file?(running)
    agent = File.join(@factory_state, "machine.pid")
    pids << File.read(agent).to_i if File.file?(agent)
    pids.each do |pid|
      Process.kill("TERM", pid)
    rescue Errno::ESRCH
      nil
    end
    work[:thread].join(10)
  end
end
