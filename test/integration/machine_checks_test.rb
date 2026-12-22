require_relative "../test_helper"
require_relative "../support/machine_fakes"
require "yaml"

# A run's check commands on the machine, now gembani's (Gembani::MachineRole::Checks and the
# worker's run_check and stop_check), with real git and real processes in this test's own
# directory: an origin (a bare repository standing in for GitHub), a developer's checkout of
# it (the repository a job worked in), and the stand-in Factory server and Paneyard. Lab's
# machine_checks_test and CheckCommand's rules for the machine, one rule each.
class MachineChecksTest < ClientTest
  Role = Gembani::MachineRole
  IDENTITY = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com" }.freeze

  def setup
    @remote = File.join(@sandbox, "github", "sim.git")
    @checkout = File.join(@sandbox, "developer", "sim")
    @clones = File.join(@sandbox, "repos")
    @checks_root = File.join(@sandbox, "checks")
    @local = File.join(@sandbox, "commands.yml")
    @state_file = File.join(@sandbox, "state", "machine.json")
    git(@sandbox, "init", "--quiet", "--bare", "--initial-branch=main", @remote)
    git(@sandbox, "clone", "--quiet", @remote, @checkout)
    git(@checkout, "checkout", "--quiet", "-b", "main")
    @start = commit(@checkout, "README.md" => "sim\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    @server = FakeFactory.new
    @server.repositories = [ { "name" => "sim", "origin" => @remote, "base_branch" => "main", "branches" => [] } ]
    @paneyard = FakeMachinePaneyard.new(File.join(@sandbox, "paneyard"))
    @paneyard.workspaces.first["repositoryPath"] = @checkout
    @said = []
    @groups = []
  end

  def teardown
    @groups.each do |group|
      Process.kill("KILL", -group)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end
    @server.stop
    @paneyard.stop
  end

  test "the machine runs the repository's own command on the job's commit, brought from the job's repository, and says how it ended" do
    publish("commands" => { "tests" => "test -f ok.txt && echo checked-here" })
    machine = agent
    machine.turn
    job = commit_on(@checkout, "paneyard/job-1", "ok.txt" => "yes")
    before = refs(@checkout)
    @server.add_command("check-step-1", "run_check", check_arguments(job, key: "check-step-1"))
    ended = settle(machine, "check-step-1")

    started = only(@server.results.select { |result| result["key"] == "check-step-1" })
    assert_equal({ "started" => true, "run" => "test -f ok.txt && echo checked-here", "from" => "repository" }, started["result"])
    assert_equal [ "check-step-1", "passed", 0 ], ended.values_at("key", "state", "files")
    assert_match "checked-here", ended["log"]
    assert_match "exit status: 0", ended["log"]
    assert_equal before, refs(@checkout), "the job's repository is only read"
    assert_equal "", git(File.join(@clones, "sim.git"), "for-each-ref", "refs/heads"), "the job's branches are not made branches of the clone"
    assert_empty Dir.glob(File.join(@checks_root, "*", "code")), "the scratch clone is removed"
    assert_nil JSON.parse(File.read(@state_file))["checks"]["check-step-1"], "said once, then forgotten"
  end

  test "a command's text never comes from the server: what it sends beside the name is not run, and a name no one here gives is refused" do
    publish("commands" => { "tests" => "echo from-base" })
    machine = agent
    machine.turn
    pwned = File.join(@sandbox, "pwned")
    # The job's own commit says something else in factory.yml: the base's is what runs.
    job = commit_on(@checkout, "paneyard/job-1", "factory.yml" => { "commands" => { "tests" => "touch #{pwned}" } }.to_yaml)
    @server.add_command("check-step-1", "run_check", check_arguments(job, key: "check-step-1").merge("run" => "touch #{pwned}", "command" => "touch #{pwned}"))
    @server.add_command("check-step-2", "run_check", check_arguments(job, key: "check-step-2", name: "lint").merge("run" => "touch #{pwned}"))
    ended = settle(machine, "check-step-1")

    assert_match "from-base", ended["log"]
    refused = only(@server.results.select { |result| result["key"] == "check-step-2" })
    assert_equal [ false, "refused", "no command lint: factory.yml on origin's main names none, and neither does this machine's own commands file" ],
                 refused.values_at("ok", "class", "error")
    assert_not File.exist?(pwned), "nothing the server or a branch said was run"
    assert_not File.exist?(File.join(@checks_root, "check-step-2")), "a refused check leaves nothing"
  end

  test "a repository that names no commands yet runs the machine's own, and says so; the repository's wins once it names one" do
    File.write(@local, { "sim" => { "tests" => "echo machine-says" } }.to_yaml)
    machine = agent
    machine.turn
    @server.add_command("check-step-1", "run_check", check_arguments(@start, key: "check-step-1"))
    assert_match "machine-says", settle(machine, "check-step-1")["log"]
    assert_equal "machine", @server.results.last["result"]["from"]

    publish("commands" => { "tests" => "echo repository-says" })
    machine.turn # origin's base, fetched
    @server.add_command("check-step-2", "run_check", check_arguments(@start, key: "check-step-2"))
    assert_match "repository-says", settle(machine, "check-step-2")["log"]
    assert_equal "repository", @server.results.last["result"]["from"]
  end

  test "a command that fails fails the check, with what it said" do
    publish("commands" => { "tests" => "echo no-ok-file; test -f ok.txt" })
    machine = agent
    machine.turn
    @server.add_command("check-step-1", "run_check", check_arguments(@start, key: "check-step-1"))
    ended = settle(machine, "check-step-1")
    assert_equal "failed", ended["state"]
    assert_match "no-ok-file", ended["log"]
    assert_match "exit status: 1", ended["log"]
  end

  test "a command does not get the agent's own settings; it gets its commit, base and $FACTORY_OUT" do
    publish("commands" => { "tests" => 'env > "$FACTORY_OUT/env.txt"; test -z "$GEMBANI_TOKEN$FACTORY_TOKEN$PANEYARD_URL$LAB_HOSTS" && test "$BASE" = main && test -n "$COMMIT"' })
    machine = agent
    machine.turn
    kept = %w[GEMBANI_TOKEN FACTORY_TOKEN PANEYARD_URL LAB_HOSTS].map { |name| [ name, ENV[name] ] }.to_h
    ENV.update("GEMBANI_TOKEN" => "secret-1", "FACTORY_TOKEN" => "secret-2", "PANEYARD_URL" => "http://x", "LAB_HOSTS" => "h")
    @server.add_command("check-step-1", "run_check", check_arguments(@start, key: "check-step-1"))
    ended = settle(machine, "check-step-1")
    assert_equal "passed", ended["state"], ended["log"]
    env = only(@server.uploads.select { |upload| upload["path"] == "env.txt" })["bytes"]
    assert_match(/^COMMIT=#{@start}$/, env)
    assert_no_match(/secret/, env)
  ensure
    ENV.update(kept) if kept
  end

  test "what the command writes in $FACTORY_OUT goes up as the check's files before the server hears how it ended" do
    publish("commands" => { "bench" => 'mkdir -p "$FACTORY_OUT/players" && echo \'{"ok":true}\' > "$FACTORY_OUT/summary.json" && echo played > "$FACTORY_OUT/players/one.txt" && ln -s /etc/passwd "$FACTORY_OUT/link"' })
    machine = agent
    machine.turn
    @server.add_command("check-step-7", "run_check", check_arguments(@start, key: "check-step-7", name: "bench"))
    ended = settle(machine, "check-step-7")

    assert_equal [ "passed", 2 ], ended.values_at("state", "files")
    uploads = @server.uploads.reject { |upload| upload["path"] == Role::Checks::OUTPUT }.map { |upload| upload.values_at("route", "key", "path", "bytes") }
    assert_equal [ [ "/machine/check_artifacts", "check-step-7", "players/one.txt", "played\n" ],
                   [ "/machine/check_artifacts", "check-step-7", "summary.json", "{\"ok\":true}\n" ] ], uploads, "regular files only: no link"
    upload_at = @server.requests.index { |request| request["path"].start_with?("/machine/check_artifacts") }
    said_at = @server.requests.index { |request| request["path"] == "/machine/events" && request["body"].include?("\"kind\":\"check\"") }
    assert upload_at < said_at, "the files go up first"
  end

  test "a check that prints more than the tail uploads its whole output, byte for byte, before it ends" do
    publish("commands" => { "big" => 'echo FAILED-EARLY; seq 1 3000; echo kept > "$FACTORY_OUT/own.txt"; exit 1' })
    machine = agent
    machine.turn
    @server.add_command("check-step-8", "run_check", check_arguments(@start, key: "check-step-8", name: "big"))
    ended = settle(machine, "check-step-8")

    assert_equal [ "failed", 1 ], ended.values_at("state", "files"), "files counts only $FACTORY_OUT's"
    whole = File.binread(File.join(@checks_root, "check-step-8", "log"))
    assert whole.length > 4000
    assert_match "FAILED-EARLY", whole
    assert_equal whole.scrub[-4000..-1], ended["log"], "the tail stays in the event"
    up = only(@server.uploads.select { |upload| upload["path"] == Role::Checks::OUTPUT })
    assert_equal whole, up["bytes"].b
    assert_equal({ "path" => ".gembani/check-output.log", "bytes" => whole.bytesize, "sha256" => Digest::SHA256.hexdigest(whole) }, ended["output_file"])
    assert_equal 1, @server.uploads.count { |upload| upload["path"] == "own.txt" }
    upload_at = @server.requests.index { |request| request["path"].include?("check-output.log") }
    said_at = @server.requests.index { |request| request["path"] == "/machine/events" && request["body"].include?("\"kind\":\"check\"") }
    assert upload_at < said_at
  end

  test "when the whole output cannot be kept, it is said and the check still ends with its tail" do
    publish("commands" => { "tests" => "echo tail-here" })
    @server.refuse_path = Role::Checks::OUTPUT
    machine = agent
    machine.turn
    @server.add_command("check-step-6", "run_check", check_arguments(@start, key: "check-step-6"))
    ended = settle(machine, "check-step-6")

    assert_equal "passed", ended["state"]
    assert_match "tail-here", ended["log"]
    assert_not ended.key?("output_file")
    assert @said.any? { |line| line.include?("check-step-6: its whole output was not kept") }, @said.inspect
  end

  test "a run_check delivered twice starts the command once" do
    count = File.join(@sandbox, "count")
    publish("commands" => { "tests" => "echo ran >> #{count}" })
    synced
    machine = worker
    arguments = check_arguments(@start)
    assert_nil machine.execute("run_check", arguments)["again"]
    assert machine.execute("run_check", arguments)["again"]
    wait_for { checks.state("check-step-1") != "running" }
    assert_equal "passed", checks.state("check-step-1")
    assert_equal "ran\n", File.read(count)
    error = assert_raises(Role::Worker::Refused) { machine.execute("run_check", arguments.merge("key" => "check-step-2", "commit" => "0" * 40)) }
    assert_match "is not on origin, nor on a branch of sim's repository on this machine", error.message
  end

  test "a check that serves gets $FACTORY_PORT, stays up, and stop_check ends it and everything it started" do
    publish("commands" => { "site" => 'echo "$FACTORY_PORT" > "$FACTORY_OUT/port.txt"; sleep 300 & sleep 300' })
    machine = agent
    machine.turn
    @server.add_command("check-step-3", "run_check", check_arguments(@start, key: "check-step-3", name: "site").merge("serve" => true))
    machine.turn
    started = only(@server.results)["result"]
    port = started["port"]
    assert_kind_of Integer, port
    directory = File.join(@checks_root, "check-step-3")
    wait_for { File.exist?(File.join(directory, "command.pid")) && !File.read(File.join(directory, "command.pid")).empty? }
    script = Integer(File.read(File.join(directory, "pid")))
    serving = Integer(File.read(File.join(directory, "command.pid")))
    @groups.push(script, serving) # ended after the test, whatever it found
    wait_for { File.exist?(File.join(directory, "out", "port.txt")) }
    assert_equal port.to_s, File.read(File.join(directory, "out", "port.txt")).strip, "the command was given the port as $FACTORY_PORT"
    assert_equal serving, Process.getpgid(serving), "the command runs in a process group of its own"
    assert_operator members(serving).size, :>=, 3, "timeout, the command's shell and its sleeps, all in it"
    3.times { machine.turn }
    assert_empty @server.kinds.grep("check"), "it is kept up: nothing is said to have ended"
    assert_match(/SERVE_TIMEOUT|86400/, File.read(File.join(directory, "run.sh")), "a day at most")

    @server.add_command("stop-check-step-3", "stop_check", { "key" => "check-step-3", "step_id" => 3 })
    machine.turn
    assert_equal({ "stopped" => true }, @server.results.last["result"])
    assert wait_for { members(serving).empty? && !alive?(script) }, "the command's group and the script around it are ended"
    settle(machine, "check-step-3")
    assert_not File.exist?(File.join(directory, "code")), "its scratch clone is gone"
  end

  test "stop_check never ends a process it did not start: an unknown key, a path, a finished check or a preview" do
    publish("commands" => { "tests" => "true" })
    synced
    machine = worker
    other = Process.spawn("sleep", "300", pgroup: true)
    @groups << other
    preview = File.join(@sandbox, "home", ".local", "share", "gembani", "previews", "sim-pr-1-web")
    FileUtils.mkdir_p(preview)
    File.write(File.join(preview, "pid"), other.to_s) # what a preview keeps, under another root

    assert_equal({ "stopped" => false }, machine.execute("stop_check", { "key" => "check-step-404" }))
    [ "..", "../#{File.basename(preview)}", "a/b", "" ].each do |key|
      assert_raises(Role::Worker::Refused) { machine.execute("stop_check", { "key" => key }) }
    end

    machine.execute("run_check", check_arguments(@start))
    wait_for { checks.state("check-step-1") != "running" }
    assert_equal "passed", checks.state("check-step-1")
    # Its numbers may be another process's by now: a check that has said how it ended is not signalled.
    %w[pid command.pid].each { |name| File.write(File.join(@checks_root, "check-step-1", name), other.to_s) }
    assert_equal({ "stopped" => false }, machine.execute("stop_check", { "key" => "check-step-1" }))

    sleep 0.2
    assert alive?(other), "a process this machine's checks did not start is still running"
    Process.kill("KILL", -other)
    Process.wait(other)
  end

  test "a command that runs past its time is ended, and the check fails" do
    publish("commands" => { "slow" => "echo started; sleep 300" })
    machine = agent
    machine.turn
    with_constant(:TIMEOUT, 1) do
      @server.add_command("check-step-5", "run_check", check_arguments(@start, key: "check-step-5", name: "slow"))
      ended = settle(machine, "check-step-5")
      assert_equal "failed", ended["state"]
      assert_match "exit status: 124", ended["log"], "timeout's own status"
    end
  end

  test "a check whose script is gone without saying how it ended is said to be interrupted" do
    publish("commands" => { "slow" => "sleep 300" })
    synced
    worker.execute("run_check", check_arguments(@start, name: "slow"))
    directory = File.join(@checks_root, "check-step-1")
    script = Integer(File.read(File.join(directory, "pid")))
    wait_for { File.exist?(File.join(directory, "code", "README.md")) }
    Process.kill("KILL", -script) # the script's own group; the command's runs on
    @groups << script
    wait_for { !alive?(script) }
    assert_equal "interrupted", checks.state("check-step-1")
  ensure
    system("pkill", "-f", File.join(directory, "command.sh")) if directory
  end

  test "`gembani machine` runs checks under GEMBANI_CHECKS, apart from previews" do
    publish("commands" => { "tests" => 'echo "$PWD" > "$FACTORY_OUT/where.txt"' })
    checks_dir = File.join(@sandbox, "machine-checks")
    env = { "HOME" => ENV["HOME"], "GEMBANI_URL" => @server.url, "GEMBANI_TOKEN" => FakeFactory::TOKEN, "GEMBANI_STATE" => @state_file,
            "GEMBANI_REPOS" => @clones, "GEMBANI_CHECKS" => checks_dir, "PANEYARD_URL" => @paneyard.url, "PATH" => ENV["PATH"], "RUBYOPT" => nil }
    out = File.join(@sandbox, "machine.log")
    pid = Process.spawn(env, RbConfig.ruby, PROGRAM, "machine", %i[out err] => out, unsetenv_others: true)
    wait_for(20) { @server.kinds.include?("refs") } # its clone is made first
    @server.add_command("check-step-9", "run_check", check_arguments(@start, key: "check-step-9"))
    wait_for(20) { @server.kinds.include?("check") }
    Process.kill("TERM", pid)
    Process.wait(pid)

    ended = @server.events.find { |event| event["kind"] == "check" }
    assert ended, File.read(out)
    assert_equal "passed", ended["payload"]["state"], File.read(out)
    where = only(@server.uploads.select { |upload| upload["path"] == "where.txt" })["bytes"].strip
    assert where.start_with?(File.join(checks_dir, "check-step-9")), where
    assert_not File.exist?(File.join(ENV["HOME"], ".local", "share", "gembani", "previews")), "a run's check is not a preview"
  end

  test "a check with trial runs the command of the stored copy, not origin's base's of that name, and says which file's SHA-256 it ran" do
    publish("commands" => { "tests" => "echo from-base", "lint" => "echo base-lint" })
    text = "commands:\n  tests: echo from-file\n"
    copy = trials.keep(text)
    machine = agent
    machine.turn
    @server.add_command("check-step-1", "run_check", check_arguments(@start, key: "check-step-1").merge("trial" => copy))
    ended = settle(machine, "check-step-1")

    sha = Digest::SHA256.hexdigest(text)
    started = only(@server.results.select { |result| result["key"] == "check-step-1" })
    assert_equal({ "started" => true, "run" => "echo from-file", "from" => "trial", "trial_sha256" => sha }, started["result"])
    assert_match "from-file", ended["log"]
    assert_no_match "from-base", ended["log"]
    assert_equal [ "trial", sha ], ended.values_at("command_from", "trial_sha256")

    @server.add_command("check-step-2", "run_check", check_arguments(@start, key: "check-step-2"))
    ended = settle(machine, "check-step-2")
    assert_match "from-base", ended["log"], "without trial, the base's command runs as before"
    assert_not ended.key?("command_from"), "and its event says nothing of a file"
    assert_not ended.key?("trial_sha256")
  end

  test "a trial's command is read from its copy and nowhere else: a command the copy lacks is refused, though origin's base names it" do
    publish("commands" => { "tests" => "echo from-base", "lint" => "echo base-lint" })
    copy = trials.keep("commands:\n  tests: echo from-file\n")
    synced
    error = assert_raises(Role::Worker::Refused) do
      worker.execute("run_check", check_arguments(@start, key: "check-step-3", name: "lint").merge("trial" => copy))
    end
    assert_equal "no command lint: the factory.yml given at start names none", error.message
    assert_not File.exist?(File.join(@checks_root, "check-step-3")), "nothing was started"
  end

  test "an id this machine does not hold is refused plainly, and so is an id with a path in it, though a copy is at that path" do
    publish("commands" => { "tests" => "true" })
    copy = trials.keep("commands:\n  tests: true\n")
    synced
    machine = worker
    [ "0" * 32, "../trials/#{copy}", "#{copy}/..", "#{copy}/factory.yml", "a/b", "" ].each do |id|
      error = assert_raises(Role::Worker::Refused) { machine.execute("run_check", check_arguments(@start, key: "check-step-4").merge("trial" => id)) }
      assert_equal "this machine holds no copy #{id}: such a run runs on the machine it was started from", error.message
    end
    assert_equal [ copy ], trials.ids, "the copy is untouched"
    assert_not File.exist?(File.join(@checks_root, "check-step-4")), "nothing was started"
  end

  test "a check's inputs' files are fetched, verified and read-only, and its command is given $FACTORY_IN; without inputs it has none" do
    publish("commands" => { "tests" => 'echo "in=${FACTORY_IN:-none}"; test -z "$FACTORY_IN" || cat "$FACTORY_IN/make-512/notes/a.txt"' })
    machine = agent
    machine.turn
    @server.result_files[[ 512, "notes/a.txt" ]] = "from-the-result\n"
    files = [ { "result" => 512, "directory" => "make-512", "files" => [ { "path" => "notes/a.txt", "bytes" => 16, "sha256" => Digest::SHA256.hexdigest("from-the-result\n") } ] } ]
    @server.add_command("check-step-1", "run_check", check_arguments(@start, key: "check-step-1").merge("inputs" => { "key" => "run-7", "files" => files }))
    @server.add_command("check-step-2", "run_check", check_arguments(@start, key: "check-step-2"))
    ended = settle(machine, "check-step-1")
    plain = settle(machine, "check-step-2")

    directory = File.join(@clones, "inputs", "run-7")
    assert_equal "passed", ended["state"], ended["log"]
    assert_match "in=#{directory}\nfrom-the-result\n", ended["log"]
    assert_equal 0o444, File.stat(File.join(directory, "make-512", "notes", "a.txt")).mode & 0o777
    assert_match "in=none", plain["log"], "only a check with inputs has $FACTORY_IN"

    # Another check of the run takes the same file: it is there, and is not fetched again.
    @server.add_command("check-step-3", "run_check", check_arguments(@start, key: "check-step-3").merge("inputs" => { "key" => "run-7", "files" => files }))
    assert_match "from-the-result", settle(machine, "check-step-3")["log"]
    assert_equal 1, @server.fetched("notes/a.txt")
  end

  test "a check whose inputs' file does not match, is missing, or has an unsafe path is not started, and the refusal names the file and says why" do
    publish("commands" => { "tests" => "echo ran" })
    machine = agent
    machine.turn
    @server.result_files[[ 512, "a.txt" ]] = "one\n"
    file = ->(path, sha256: Digest::SHA256.hexdigest("one\n")) { [ { "result" => 512, "directory" => "make-512", "files" => [ { "path" => path, "bytes" => 4, "sha256" => sha256 } ] } ] }
    { "check-step-1" => file.call("a.txt", sha256: "f" * 64), "check-step-2" => file.call("gone.txt"), "check-step-3" => file.call("../../a.txt") }.each do |key, files|
      @server.add_command(key, "run_check", check_arguments(@start, key: key).merge("inputs" => { "key" => "run-7", "files" => files }))
    end
    machine.turn

    said = @server.results.select { |result| result["key"].start_with?("check-step-") }.map { |result| result.values_at("ok", "class", "error") }
    assert_equal [ false, "refused", "result 512's file a.txt is not what was said: its SHA-256 is #{Digest::SHA256.hexdigest("one\n")}, not #{'f' * 64}" ], said[0]
    assert_equal [ false, "refused", "result 512's file gone.txt could not be fetched: result 512 has no file gone.txt" ], said[1]
    assert_equal [ false, "refused", "result 512's file \"../../a.txt\" is not a relative path inside the inputs (no empty, . or .. segment)" ], said[2]
    assert_empty Dir.glob(File.join(@checks_root, "check-step-*")), "nothing was started"
    assert_empty Dir.glob(File.join(@clones, "inputs", "**", "*")).select { |path| File.file?(path) }, "and no file is left in place"
    assert_not @server.kinds.include?("check")
  end

  test "a status file that is empty or partial is still running, a whole exit code decides" do
    assert_nil Role::Checks.verdict("")
    assert_nil Role::Checks.verdict("0")
    assert_nil Role::Checks.verdict("1")
    assert_nil Role::Checks.verdict("\n")
    assert_equal "passed", Role::Checks.verdict("0\n")
    assert_equal "failed", Role::Checks.verdict("1\n")
    assert_equal "failed", Role::Checks.verdict("124\n")

    directory = File.join(@checks_root, "check-step-1")
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, "pid"), Process.pid.to_s)
    File.write(File.join(directory, "status"), "")
    assert_equal "running", checks.state("check-step-1")
    File.write(File.join(directory, "status"), "0")
    assert_equal "running", checks.state("check-step-1")
    File.write(File.join(directory, "status"), "0\n")
    assert_equal "passed", checks.state("check-step-1")
    File.write(File.join(directory, "status"), "1\n")
    assert_equal "failed", checks.state("check-step-1")
    File.write(File.join(directory, "status"), "")
    File.delete(File.join(directory, "pid"))
    assert_equal "interrupted", checks.state("check-step-1")
  end

  test "a check whose command is true is never read as failed while it ends" do
    commit = @start
    seen = []
    200.times do |n|
      key = "check-race-#{n % 4}"
      checks.start!(key, source: @checkout, command: "true", commit: commit, base_branch: "main")
      deadline = Time.now + 20
      loop do
        state = checks.state(key)
        seen << state
        break if state != "running" || Time.now > deadline
      end
    end
    assert_empty seen - %w[running passed], "no check was reported failed or interrupted"
    assert_includes seen, "passed"
  end

  private

  def check_arguments(commit, name: "tests", key: "check-step-1")
    { "key" => key, "step_id" => 1, "repository" => "sim", "base_branch" => "main", "workspace" => "sim", "name" => name, "commit" => commit }
  end

  def checks
    @checks ||= Role::Checks.new(root: @checks_root)
  end

  def repositories
    @repositories ||= Role::Repositories.new(root: @clones, state: Role::State.new(@state_file), every: 0, local_commands: @local)
  end

  def synced
    repositories.tap { |kept| kept.sync(@server.repositories) }
  end

  def trials
    @trials ||= Gembani::Trials.new(root: File.join(@sandbox, "trials"))
  end

  def worker
    Role::Worker.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), repositories: repositories, checks: checks, trials: trials,
                     server: Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5))
  end

  def agent
    state = Role::State.new(@state_file)
    kept = Role::Repositories.new(root: @clones, state: state, every: 0, local_commands: @local)
    server = Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
    Role::Agent.new(server: server, state: state,
                    worker: Role::Worker.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), repositories: kept, checks: checks, trials: trials, server: server),
                    repositories: kept, checks: checks, capabilities: -> { {} }, disk: -> { nil }, log: ->(line) { @said << line }, trials: trials)
  end

  # Turns until the check has been said to end; its "check" event.
  def settle(machine, key)
    200.times do
      machine.turn
      ended = @server.events.find { |event| event["kind"] == "check" && event["payload"]["key"] == key }
      return ended["payload"] if ended

      sleep 0.05
    end
    flunk "#{key} never ended: #{@said.last(5).join(' | ')}"
  end

  def wait_for(seconds = 10)
    deadline = Time.now + seconds
    until (done = yield)
      return false if Time.now > deadline

      sleep 0.05
    end
    done
  end

  def with_constant(name, value)
    before = Role::Checks.const_get(name)
    Role::Checks.send(:remove_const, name)
    Role::Checks.const_set(name, value)
    yield
  ensure
    Role::Checks.send(:remove_const, name)
    Role::Checks.const_set(name, before)
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  def members(group)
    `pgrep -g #{group}`.split
  end

  # Puts factory.yml on origin's main, as a merged change would.
  def publish(document)
    commit(@checkout, "factory.yml" => document.to_yaml)
    git(@checkout, "push", "--quiet", "origin", "main")
  end

  def refs(directory)
    git(directory, "for-each-ref")
  end

  def commit(directory, files)
    files.each do |path, content|
      File.write(File.join(directory, path), content)
      git(directory, "add", path)
    end
    git(directory, "commit", "--quiet", "-m", "change")
    git(directory, "rev-parse", "HEAD")
  end

  # A job's branch in the developer's repository, from origin's main, left unpushed.
  def commit_on(directory, branch, files)
    git(directory, "checkout", "--quiet", "-b", branch, "origin/main")
    made = commit(directory, files)
    git(directory, "checkout", "--quiet", "main")
    made
  end

  def git(directory, *arguments)
    output, error, status = Open3.capture3(IDENTITY, "git", "-C", directory, *arguments)
    raise "git #{arguments.join(' ')}: #{error}" unless status.success?

    output.force_encoding(Encoding::UTF_8).strip
  end
end
