require_relative "../test_helper"
require_relative "../support/machine_fakes"
require_relative "../support/environment_fakes"
require "yaml"

# Checks that name an environment (Gembani::MachineRole::Environments), everything above the provider boundary, with a
# provider of the tests' own (a directory per box, a subprocess per command): what factory.yml may say, what is refused,
# the pool of boxes (kept, reused, limited, let go), the contract of a check in a box (output, exit code, timeout, files,
# stop_check) and what the event says. The docker provider has its own test (docker_environment_test.rb).
class MachineEnvironmentsTest < ClientTest
  Role = Gembani::MachineRole
  Env = Role::Environments
  IDENTITY = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com" }.freeze
  DOCKERFILE = "factory/environments/rails.Dockerfile".freeze
  ENVIRONMENTS = { "rails" => { "image" => DOCKERFILE, "with" => [ "postgres:16" ], "cpus" => 2, "memory" => 4 } }.freeze

  def setup
    @remote = File.join(@sandbox, "github", "sim.git")
    @checkout = File.join(@sandbox, "developer", "sim")
    @state_file = File.join(@sandbox, "state", "machine.json")
    git(@sandbox, "init", "--quiet", "--bare", "--initial-branch=main", @remote)
    git(@sandbox, "clone", "--quiet", @remote, @checkout)
    git(@checkout, "checkout", "--quiet", "-b", "main")
    FileUtils.mkdir_p(File.join(@checkout, File.dirname(DOCKERFILE)))
    @start = commit(@checkout, "README.md" => "sim\n", DOCKERFILE => "FROM ruby:3\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    @server = FakeFactory.new
    @server.repositories = [ { "name" => "sim", "origin" => @remote, "base_branch" => "main", "branches" => [] } ]
    @paneyard = FakeMachinePaneyard.new(File.join(@sandbox, "paneyard"))
    @paneyard.workspaces.first["repositoryPath"] = @checkout
    @provider = DirectoryProvider.new(root: File.join(@sandbox, "boxes"))
    @idle = 60
    @most = 2
    @timeout = nil
    @said = []
  end

  def teardown
    @service&.shutdown
    @server.stop
    @paneyard.stop
  end

  test "factory.yml says a command as a string or as a map; a string reads as it did, a map with an environment says which" do
    assert_equal({ "run" => "bin/rails test" }, Env.command("bin/rails test"))
    assert_equal({ "run" => "bin/rails test", "environment" => "rails" }, Env.command({ "run" => "bin/rails test", "environment" => "rails" }))
    assert_equal({ "run" => "true" }, Env.command({ "run" => "true" }))
    assert_nil Env.command("  "), "a blank string names no command, as ever"
    assert_nil Env.command(nil)
    assert_nil Env.command(3)
    assert_match(/key factory.yml does not know: enviroment/, Env.command({ "run" => "true", "enviroment" => "x" })["problem"])
    assert_match(/no `run`/, Env.command({ "environment" => "rails" })["problem"])
    assert_match(/not a name/, Env.command({ "run" => "true", "environment" => [ 1 ] })["problem"])
  end

  test "an environment is read whole or refused in plain words: unknown name, unknown key, no image, no Dockerfile, bad numbers, bad with" do
    read = ->(path) { path == DOCKERFILE ? "FROM ruby:3\n" : nil }
    spec = Env.resolve(ENVIRONMENTS, "rails", read: read)
    assert_equal [ "rails", DOCKERFILE, [ "postgres:16" ], 2, 4 ], [ spec.name, spec.path, spec.with, spec.cpus, spec.memory ]
    assert_equal Digest::SHA256.hexdigest("FROM ruby:3\n"), spec.sha256
    refusals = {
      [ nil, "rails" ] => /not declared/,
      [ ENVIRONMENTS, "node" ] => /not declared: .*\(it declares rails\)/,
      [ { "rails" => "x" }, "rails" ] => /not a map/,
      [ { "rails" => { "image" => DOCKERFILE, "gpus" => 1 } }, "rails" ] => /key factory.yml does not know: gpus/,
      [ { "rails" => { "cpus" => 1 } }, "rails" ] => /names no image/,
      [ { "rails" => { "image" => "nothing/here" } }, "rails" ] => /Dockerfile nothing\/here is not in the repository/,
      [ { "rails" => { "image" => "../outside" } }, "rails" ] => /not a path inside the repository/,
      [ { "rails" => { "image" => "/etc/passwd" } }, "rails" ] => /not a path inside the repository/,
      [ { "rails" => { "image" => DOCKERFILE, "cpus" => 0 } }, "rails" ] => /`cpus` .* above 0/,
      [ { "rails" => { "image" => DOCKERFILE, "memory" => "lots" } }, "rails" ] => /`memory` .* above 0/,
      [ { "rails" => { "image" => DOCKERFILE, "with" => "postgres" } }, "rails" ] => /not a list of images/,
      [ { "rails" => { "image" => DOCKERFILE, "with" => [ "-v /:/x" ] } }, "rails" ] => /not a list of images/
    }
    refusals.each do |(declared, name), message|
      error = assert_raises(Env::Refused, "#{declared.inspect} #{name}") { Env.resolve(declared, name, read: read) }
      assert_match message, error.message
    end
  end

  test "a `with` image is reached by its name: postgres:16 is postgres" do
    assert_equal "postgres", Env.alias_of("postgres:16")
    assert_equal "redis", Env.alias_of("registry.example:5000/team/redis:7")
    assert_equal "app", Env.alias_of("app")
  end

  test "a command that names an environment runs in a box, with the same contract as on the machine: output, files, exit code, $FACTORY_OUT, whole log" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo here; echo made > \"$FACTORY_OUT/a.txt\"; pwd; exit 3", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_equal 1, ended["files"]
    assert_match(/\Ahere\n.*\/box-1\/check-1\/code\nexit status: 3\n\z/m, ended["log"])
    assert_equal({ "name" => "rails", "provider" => "test", "box" => "box-1" }, ended["environment"].reject { |key, _| key == "ready_seconds" })
    assert_kind_of Numeric, ended["environment"]["ready_seconds"]
    assert_equal "made\n", @server.uploads.find { |upload| upload["path"] == "a.txt" }["bytes"]
    assert_includes @server.uploads.map { |upload| upload["path"] }, Role::Checks::OUTPUT
    started = @server.events.find { |event| event["kind"] == "command_result" }["payload"]["result"]
    assert_equal({ "name" => "rails", "provider" => "test" }, started["environment"])
    assert_equal [ [ :started, "box-1", "check-1", [ "postgres:16" ] ] ], @provider.kinds(:started)
  end

  test "a command with no environment runs on the machine as it always did, though environments are provided" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => "echo on-the-machine; test -z \"$BOX\"" })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"]
    assert_not ended.key?("environment")
    assert_empty @provider.events
  end

  test "a machine that provides no environments refuses a command that names one, saying how to switch it on, and runs nothing anywhere" do
    ran = File.join(@sandbox, "ran")
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "touch #{ran}", "environment" => "rails" } })
    @service = nil
    @without = true
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    machine.turn
    result = @server.events.find { |event| event["kind"] == "command_result" }["payload"]
    assert_equal [ false, "refused" ], result.values_at("ok", "class")
    assert_match(/GEMBANI_ENVIRONMENTS=docker.*machine\.env.*restart/, result["error"])
    assert_match(/not run/, result["error"])
    sleep 0.3
    refute File.exist?(ran), "it did not run on the machine instead"
    assert_empty Dir[File.join(@sandbox, "checks", "*")], "nothing was started"
  end

  test "a provider that does not answer refuses the command the same way, and the capability goes" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    machine = agent
    assert_equal({ "provider" => "test" }, Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), environments: service)["environments"])
    @provider.available = false
    assert_not Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), environments: service).key?("environments")
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    machine.turn
    assert_match(/does not provide \(the test provider is not answering\)/, @server.events.find { |event| event["kind"] == "command_result" }["payload"]["error"])
  end

  test "an environment that is wrong refuses the check and nothing is started; a check that serves is refused too" do
    publish("environments" => { "rails" => { "image" => DOCKERFILE, "gpus" => 1 } }, "commands" => { "tests" => { "run" => "true", "environment" => "rails" }, "ghost" => { "run" => "true", "environment" => "ghost" } })
    worker = Role::Worker.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), repositories: synced, checks: checks)
    assert_match(/gpus/, assert_raises(Role::Worker::Refused) { worker.execute("run_check", check_arguments(@start)) }.message)
    assert_match(/ghost is not declared/, assert_raises(Role::Worker::Refused) { worker.execute("run_check", check_arguments(@start, name: "ghost")) }.message)
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    synced
    assert_match(/serves/, assert_raises(Role::Worker::Refused) { worker.execute("run_check", check_arguments(@start).merge("serve" => true)) }.message)
    assert_empty Dir[File.join(@sandbox, "checks", "*")]
  end

  test "the Dockerfile is read where factory.yml is read, never from the commit under test" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    hostile = commit_on(@checkout, "paneyard/job-1", DOCKERFILE => "FROM evil\n", "factory.yml" => { "environments" => { "rails" => { "image" => "other" } }, "commands" => { "tests" => "touch /tmp/never" } }.to_yaml)
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(hostile, key: "check-1"))
    settle(machine, "check-1")
    made = @provider.kinds(:made).first
    assert_equal Digest::SHA256.hexdigest("FROM ruby:3\n"), made[3], "the box was made from the Dockerfile on origin's main"
  end

  test "a trial's command may name an environment: its text is the trial's, the Dockerfile is read where the repository's own is" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => "echo from-base" })
    copy = trials.keep({ "environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo from-trial-in-$BOX", "environment" => "rails" } } }.to_yaml)
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1").merge("trial" => copy))
    ended = settle(machine, "check-1")
    assert_match(/from-trial-in-box-1/, ended["log"])
    assert_equal "trial", ended["command_from"]
    assert_equal "rails", ended["environment"]["name"]
    machine.turn
    @server.add_command("c2", "run_check", check_arguments(@start, key: "check-2").merge("trial" => trials.keep("commands:\n  tests: { run: 'true', environment: nowhere }\n")))
    machine.turn
    assert_match(/nowhere is not declared/, @server.events.select { |event| event["kind"] == "command_result" }.last["payload"]["error"])
  end

  test "each check is in a fresh scratch clone with a place of its own, though the box is kept and reused for the next of the same environment" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "test ! -e ../left-over && test ! -e leftover.txt && touch leftover.txt ../left-over && echo ok-$BOX", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    first = settle(machine, "check-1")
    @server.add_command("c2", "run_check", check_arguments(@start, key: "check-2"))
    second = settle(machine, "check-2")
    assert_equal %w[passed passed], [ first["state"], second["state"] ]
    assert_equal %w[box-1 box-1], [ first, second ].map { |ended| ended["environment"]["box"] }, "the same box"
    assert_equal 1, @provider.made
    assert_equal 2, @provider.kinds(:ended).size
    assert_empty @provider.kinds(:destroyed), "kept for the idle window"
    assert_equal 1, service.boxes.count
  end

  test "a box idle longer than the window goes; another environment's box makes room when the most is reached" do
    @idle = 0.2
    @most = 1
    publish("environments" => ENVIRONMENTS.merge("other" => { "image" => "factory/other.Dockerfile" }), "commands" => { "tests" => { "run" => "true", "environment" => "rails" }, "lint" => { "run" => "true", "environment" => "other" } })
    File.write(File.join(@checkout, "factory-other"), "")
    git(@checkout, "checkout", "--quiet", "main")
    FileUtils.mkdir_p(File.join(@checkout, "factory"))
    other = commit(@checkout, "factory/other.Dockerfile" => "FROM ruby:2\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    settle(machine, "check-1")
    @server.add_command("c2", "run_check", check_arguments(other, key: "check-2", name: "lint"))
    settle(machine, "check-2")
    assert_equal 2, @provider.made
    assert_equal [ "box-1" ], @provider.kinds(:destroyed).map(&:last), "the first environment's idle box made room for the second"
    assert wait_for { (machine.turn; service.boxes.count.zero?) }, "idle too long: let go"
    assert_equal %w[box-1 box-2], @provider.kinds(:destroyed).map(&:last)
  end

  test "no more boxes at once than the most: another check waits its turn" do
    @most = 1
    @idle = 0
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo start-$$-$(date +%s%N) >> #{File.join(@sandbox, 'order')}; sleep 0.6; echo end >> #{File.join(@sandbox, 'order')}", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    @server.add_command("c2", "run_check", check_arguments(@start, key: "check-2"))
    machine.turn
    settle(machine, "check-1")
    settle(machine, "check-2")
    assert_equal %w[start end start end], File.read(File.join(@sandbox, "order")).lines.map { |line| line.split("-").first.strip }, "never side by side"
    assert_equal 2, @provider.made, "idle is 0: a box is not kept"
  end

  test "a check that is too long fails (124) and its box is let go, not kept" do
    @timeout = 0.5
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "sleep 30", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/exit status: 124/, ended["log"])
    assert_equal [ "box-1" ], @provider.kinds(:destroyed).map(&:last)
  end

  test "stop_check ends a check in a box and lets its box go; nothing is said of how it ended" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo going; sleep 30", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    machine.turn
    assert wait_for { (log = File.join(@sandbox, "checks", "check-1", "log")) && File.exist?(log) && File.read(log).include?("going") }
    assert_equal "running", checks.state("check-1")
    @server.add_command("c2", "stop_check", { "key" => "check-1" })
    machine.turn
    assert_equal true, @server.events.find { |event| event["payload"]["key"] == "c2" }["payload"]["result"]["stopped"]
    assert_equal [ "box-1" ], @provider.kinds(:destroyed).map(&:last)
    assert_equal "interrupted", checks.state("check-1")
    assert_not File.exist?(File.join(@sandbox, "checks", "check-1", "status"))
  end

  SHARDED = { "rails" => { "image" => DOCKERFILE, "cpus" => 2, "memory" => 4, "shards" => 3 } }.freeze

  test "shards: one check's command runs in N boxes at once, from the same image, each with its own FACTORY_SHARD, FACTORY_SHARDS and $FACTORY_OUT" do
    @most = 3
    publish("environments" => SHARDED, "commands" => { "tests" => { "run" => "echo \"shard $FACTORY_SHARD of $FACTORY_SHARDS in $BOX\"; echo mine > \"$FACTORY_OUT/own.txt\"; echo $FACTORY_SHARD > \"$FACTORY_OUT/n.txt\"; echo $FACTORY_OUT >> #{File.join(@sandbox, 'outs')}", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    assert_equal 3, @provider.made
    assert_equal [ [ "box-1", "box-2", "box-3" ].sort ], [ @provider.kinds(:made).map { |event| event[1] }.sort ]
    assert_equal 1, @provider.kinds(:made).map { |event| event.last }.uniq.size, "every box from the same image"
    assert_equal 3, File.read(File.join(@sandbox, "outs")).lines.uniq.size, "an $FACTORY_OUT of its own in each box"
    assert_equal %w[shard-1/n.txt shard-1/own.txt shard-2/n.txt shard-2/own.txt shard-3/n.txt shard-3/own.txt], @server.uploads.map { |upload| upload["path"] }.reject { |path| path == Role::Checks::OUTPUT }.sort
    assert_equal "2\n", @server.uploads.find { |upload| upload["path"] == "shard-2/n.txt" }["bytes"]
    assert_equal 3, ended["environment"]["boxes"].size
    assert_equal %w[box-1 box-2 box-3], ended["environment"]["boxes"].map { |box| box["box"] }.sort
    assert_equal({ "name" => "rails", "provider" => "test" }, ended["environment"].slice("name", "provider"))
    started = @server.events.find { |event| event["kind"] == "command_result" }["payload"]["result"]
    assert_equal({ "name" => "rails", "provider" => "test" }, started["environment"], "nothing of shards is said at the start")
    whole = @server.uploads.find { |upload| upload["path"] == Role::Checks::OUTPUT }["bytes"]
    (1..3).each { |n| assert_match(/== shard #{n} of 3: passed \(box box-\d\) ==\nshard #{n} of 3 in box-\d\n/, whole) }
  end

  test "shards: the check passes only when every shard exits 0; the whole log has every shard, the failed ones first, each headed by how it ended" do
    @most = 3
    publish("environments" => SHARDED, "commands" => { "tests" => { "run" => "echo ran $FACTORY_SHARD; [ $FACTORY_SHARD = 1 ] || exit $((FACTORY_SHARD + 10))", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    whole = @server.uploads.find { |upload| upload["path"] == Role::Checks::OUTPUT }["bytes"]
    heads = whole.lines.grep(/\A== shard/).map { |line| line[/shard \d of 3: [^(]*/].strip }
    assert_equal [ "shard 2 of 3: failed, exit status 12", "shard 3 of 3: failed, exit status 13", "shard 1 of 3: passed" ], heads
    assert_match(/ran 2\n/, whole)
    assert_match(/exit status: 12\n\z/, whole, "the first failed shard's code, after every shard has been heard")
  end

  test "shards: stopping the check stops every shard and lets every box go" do
    @most = 3
    publish("environments" => SHARDED, "commands" => { "tests" => { "run" => "echo going >> #{File.join(@sandbox, 'going')}; sleep 30", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    machine.turn
    assert wait_for { File.exist?(File.join(@sandbox, "going")) && File.read(File.join(@sandbox, "going")).lines.size == 3 }
    @server.add_command("c2", "stop_check", { "key" => "check-1" })
    machine.turn
    assert_equal true, @server.events.find { |event| event["payload"]["key"] == "c2" }["payload"]["result"]["stopped"]
    assert_equal %w[box-1 box-2 box-3], @provider.kinds(:destroyed).map(&:last).sort
    assert_equal "interrupted", checks.state("check-1")
  end

  test "shards: a box lost ends the check as a lost box does, the other shards stopped, saying which in the log" do
    @most = 3
    @provider.fail_nth = 2
    publish("environments" => SHARDED, "commands" => { "tests" => { "run" => "sleep 30", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    whole = @server.uploads.find { |upload| upload["path"] == Role::Checks::OUTPUT }["bytes"]
    assert_match(/a box was lost, so the check ended \(shard \d: the droplet box-2 vanished\)/, whole)
    assert_match(/its box was lost ==\nthe droplet box-2 vanished/, whole)
    assert_match(/not finished: the check ended first/, whole)
    assert_match(/exit status: 2\n\z/, whole)
  end

  test "shards: past what the provider allows, the check is refused in plain words and nothing starts; the local ones wait their turn at ENVIRONMENTS_MOST" do
    publish("environments" => { "rails" => { "image" => DOCKERFILE, "shards" => 11 } }, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    machine.turn
    error = @server.events.find { |event| event["payload"]["key"] == "c1" }["payload"]
    assert_match(/shards: 11.*allows at most 10 boxes at once/, error.to_json)
    assert_equal 0, @provider.made
    assert_raises(Env::Refused) { Env.resolve({ "a" => { "image" => DOCKERFILE, "shards" => 0 } }, "a", read: ->(_) { "FROM x\n" }) }
    assert_raises(Env::Refused) { Env.resolve({ "a" => { "image" => DOCKERFILE, "shards" => "3" } }, "a", read: ->(_) { "FROM x\n" }) }
    assert_equal 1, Env.resolve({ "a" => { "image" => DOCKERFILE } }, "a", read: ->(_) { "FROM x\n" }).shard_count
  end

  test "shards: on a local provider no more run at once than ENVIRONMENTS_MOST, the rest after them" do
    local = Class.new(DirectoryProvider) { def local? = true }.new(root: File.join(@sandbox, "local-boxes"))
    @provider = local
    @most = 2
    @idle = 0
    publish("environments" => SHARDED, "commands" => { "tests" => { "run" => "echo s$FACTORY_SHARD-start >> #{File.join(@sandbox, 'order')}; sleep 0.4; echo end >> #{File.join(@sandbox, 'order')}", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    order = File.read(File.join(@sandbox, "order")).lines.map { |line| line.split("-").last.strip }
    running = 0
    peak = order.map { |what| running += (what == "start" ? 1 : -1); running }.max
    assert_equal 2, peak
    assert_equal 3, order.count("start")
  end

  test "a box that cannot be made fails the check, saying why in its log; a check waiting for its turn can be stopped" do
    @provider.fail_making = "no room on the droplet"
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/no room on the droplet/, ended["log"])
    assert_equal({ "name" => "rails", "provider" => "test" }, ended["environment"])
  end

  test "the inputs ($FACTORY_IN) and a repository beside the code are in the box" do
    inputs = File.join(@sandbox, "inputs")
    FileUtils.mkdir_p(inputs)
    File.write(File.join(inputs, "data.txt"), "from-a-result\n")
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "cat \"$FACTORY_IN/data.txt\" && test -d \"$FACTORY_IN\" && git rev-parse --short HEAD >/dev/null && echo out > \"$FACTORY_OUT/x\"", "environment" => "rails" } })
    synced
    checks.start!("check-1", source: repositories.path("sim"), command: "cat \"$FACTORY_IN/data.txt\" && git log -1 --format=%s && ls ../lib | head -1", commit: @start, base_branch: "main", inputs: inputs,
                  beside: [ [ "lib", repositories.path("sim"), @start ] ], environment: Env.resolve(ENVIRONMENTS, "rails", read: ->(_) { "FROM ruby:3\n" }))
    assert wait_for { checks.state("check-1") != "running" }
    assert_equal "passed", checks.state("check-1"), checks.log("check-1")
    assert_match(/from-a-result\nchange\nfactory\nexit status: 0/, checks.log("check-1"))
  end

  test "when the machine stops every box is let go and what it made and lost is swept; a machine's boxes are those it was told of" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    settle(machine, "check-1")
    FileUtils.mkdir_p(File.join(@sandbox, "boxes", "box-77")) # one a machine that crashed left
    service.shutdown
    assert_empty Dir[File.join(@sandbox, "boxes", "box-*")]
    assert_equal [ "box-1" ], @provider.kinds(:destroyed).map(&:last)
    assert_raises(Env::Cancelled) { service.boxes.acquire(Env::Spec.new(name: "x", dockerfile: "", with: [])) }
  end

  test "the setting names the provider: docker, or nothing; anything else is said and means nothing" do
    said = []
    settings = ->(values) { Struct.new(:values) { def value(name) = values[name] }.new(values) }
    assert_nil Env.from_settings(settings.({}), owner: "o")
    assert_nil Env.from_settings(settings.({ "ENVIRONMENTS" => "off" }), owner: "o")
    assert_nil Env.from_settings(settings.({ "ENVIRONMENTS" => "droplet" }), owner: "o", say: ->(line) { said << line })
    assert_match(/droplet names no provider.*refused/, said.first)
    service = Env.from_settings(settings.({ "ENVIRONMENTS" => "docker", "ENVIRONMENTS_IDLE" => "5", "ENVIRONMENTS_MOST" => "3" }), owner: "o")
    assert_equal "docker", service.name
    assert_kind_of Env::Docker, service.provider
  end

  test "the machine's settings file turns it on: GEMBANI_ENVIRONMENTS in machine.env" do
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_URL=http://x\nGEMBANI_TOKEN=t\nGEMBANI_ENVIRONMENTS=docker\n")
    ENV["GEMBANI_ENV"] = file
    assert_equal "docker", Gembani::Settings.new.value("ENVIRONMENTS")
  ensure
    ENV.delete("GEMBANI_ENV")
  end

  PREPARED = { "rails" => ENVIRONMENTS["rails"].merge("prepare" => "ls -A > ../../seen; echo ran >> ../../prepared", "prepare_from" => [ "Gemfile", "Gemfile.lock" ]) }.freeze

  test "the prepared state's key changes exactly when an input to it changes" do
    files = { "Gemfile" => "g1\n", "Gemfile.lock" => "l1\n" }
    base = lambda do |entry = {}, dockerfile: "FROM ruby:3\n", from: files|
      declared = { "rails" => PREPARED["rails"].merge(entry) }
      Env.resolve(declared, "rails", read: ->(path) { path == DOCKERFILE ? dockerfile : nil }, read_prepared: ->(path) { from[path] })
    end
    key = base.call.key("test")
    assert_match(/\A\h{64}\z/, key)
    assert_equal key, base.call.key("test"), "the same inputs, the same key"
    assert_nil Env.resolve(ENVIRONMENTS, "rails", read: ->(_) { "FROM ruby:3\n" }).key("test"), "no prepare, no state"
    {
      "dockerfile" => base.call(dockerfile: "FROM ruby:3.1\n").key("test"),
      "with" => base.call({ "with" => [ "postgres:17" ] }).key("test"),
      "prepare" => base.call({ "prepare" => "bundle install" }).key("test"),
      "prepare_from content" => base.call(from: files.merge("Gemfile.lock" => "l2\n")).key("test"),
      "prepare_from names" => base.call({ "prepare_from" => [ "Gemfile" ] }).key("test"),
      "cpus" => base.call({ "cpus" => 4 }).key("test"),
      "memory" => base.call({ "memory" => 8 }).key("test"),
      "provider" => base.call.key("digitalocean")
    }.each { |input, changed| assert_not_equal key, changed, "#{input} changes the key" }
    assert_equal key, base.call({ "cpus" => 2 }).key("test"), "an input said again the same way does not"
    context = Env.resolve({ "rails" => PREPARED["rails"].merge("image" => "d") }, "rails", read: ->(path) { path == "d" ? "FROM ruby:3\nCOPY a /a\n" : path == "a" ? "1" : nil }, read_prepared: ->(path) { files[path] })
    other = Env.resolve({ "rails" => PREPARED["rails"].merge("image" => "d") }, "rails", read: ->(path) { path == "d" ? "FROM ruby:3\nCOPY a /a\n" : path == "a" ? "2" : nil }, read_prepared: ->(path) { files[path] })
    assert_not_equal context.key("test"), other.key("test"), "the image's build context changes it"
  end

  test "prepare and prepare_from are read whole or refused in plain words" do
    read = ->(path) { path == DOCKERFILE ? "FROM ruby:3\n" : nil }
    at_commit = ->(path) { path == "Gemfile" ? "g\n" : nil }
    refused = lambda do |entry|
      assert_raises(Env::Refused) { Env.resolve({ "rails" => ENVIRONMENTS["rails"].merge(entry) }, "rails", read: read, read_prepared: at_commit) }.message
    end
    assert_match(/`prepare` .* not a command/, refused.call("prepare" => [ "bundle" ]))
    assert_match(/`prepare` .* not a command/, refused.call("prepare" => " "))
    assert_match(/`prepare_from` .* not a list of paths/, refused.call("prepare" => "true", "prepare_from" => "Gemfile"))
    assert_match(/`prepare_from` but no `prepare`/, refused.call("prepare_from" => [ "Gemfile" ]))
    assert_match(/names "..\/x", which is not a path inside/, refused.call("prepare" => "true", "prepare_from" => [ "../x" ]))
    assert_match(/names Gemfile.lock, which is not in the repository at the check's commit/, refused.call("prepare" => "true", "prepare_from" => [ "Gemfile.lock" ]))
    spec = Env.resolve({ "rails" => ENVIRONMENTS["rails"].merge("prepare" => "true", "prepare_from" => [ "Gemfile" ]) }, "rails", read: read, read_prepared: at_commit)
    assert_equal [ "true", { "Gemfile" => "g\n" } ], [ spec.prepare, spec.prepare_from ]
  end

  test "prepare runs in a new box before the source is in it, with only the prepare_from files, and a box kept for the next check is not prepared again" do
    first = commit(@checkout, "Gemfile" => "g\n", "Gemfile.lock" => "l\n", "secret.txt" => "not for prepare\n")
    publish("environments" => PREPARED, "commands" => { "tests" => { "run" => "test -f ../../prepared && test ! -e ../../leftover && echo suite-$BOX", "environment" => "rails" } })
    git(@checkout, "push", "--quiet", "origin", "main")
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    one = settle(machine, "check-1")
    assert_equal "passed", one["state"], one["log"]
    @server.add_command("c2", "run_check", check_arguments(first, key: "check-2"))
    assert_equal "passed", settle(machine, "check-2")["state"]
    box = File.join(@sandbox, "boxes", "box-1")
    assert_equal 1, @provider.made
    assert_equal "ran\n", File.read(File.join(box, "prepared")), "prepare ran once in the box, not for each check"
    assert_equal %w[Gemfile Gemfile.lock], File.read(File.join(box, "seen")).split.sort, "the prepare_from files are the only repository files it could read"
    assert_kind_of Numeric, one["environment"]["ready_seconds"]
  end

  test "prepare runs in every shard's box before its source is in it" do
    @most = 3
    first = commit(@checkout, "Gemfile" => "g\n", "Gemfile.lock" => "l\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    sharded = { "rails" => PREPARED["rails"].merge("shards" => 3) }
    publish("environments" => sharded, "commands" => { "tests" => { "run" => "test -f ../../prepared", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    3.times { |i| assert_equal "ran\n", File.read(File.join(@sandbox, "boxes", "box-#{i + 1}", "prepared")) }
  end

  test "a prepare that fails in a sharded check ends it in plain words and the command never runs" do
    @most = 3
    first = commit(@checkout, "Gemfile" => "g\n", "Gemfile.lock" => "l\n")
    failing = { "rails" => PREPARED["rails"].merge("prepare" => "echo bundle-said-no; exit 7", "shards" => 3) }
    publish("environments" => failing, "commands" => { "tests" => { "run" => "echo suite-ran", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_includes ended["log"], "prepare failed: its exit status was 7"
    refute_includes ended["log"], "suite-ran"
  end

  test "prepare_from is read at the check's commit, not at the base" do
    reading = { "rails" => PREPARED["rails"].merge("prepare" => "cat Gemfile > ../../gemfile") }
    publish("environments" => reading, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    commit(@checkout, "Gemfile" => "base\n", "Gemfile.lock" => "base\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    changed = commit_on(@checkout, "feature", "Gemfile" => "feature\n")
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(changed, key: "check-1"))
    assert_equal "passed", settle(machine, "check-1")["state"]
    assert_equal "feature\n", File.read(File.join(@sandbox, "boxes", "box-1", "gemfile"))
  end

  test "a prepare that fails ends the check in plain words with its output, keeps nothing, and the command never runs" do
    @provider = KeepingDirectoryProvider.new(root: File.join(@sandbox, "boxes"))
    first = commit(@checkout, "Gemfile" => "g\n", "Gemfile.lock" => "l\n")
    failing = { "rails" => PREPARED["rails"].merge("prepare" => "echo bundle-said-no; exit 7") }
    publish("environments" => failing, "commands" => { "tests" => { "run" => "echo suite-ran", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/bundle-said-no\nprepare failed: its exit status was 7 .*the environment rails could not be made ready, the check's command was not run/m, ended["log"])
    assert_no_match(/suite-ran/, ended["log"])
    assert_empty @provider.kinds(:kept), "nothing kept"
    assert_empty @provider.kept_keys
    assert_equal [ [ :destroyed, "box-1" ] ], @provider.kinds(:destroyed), "the box is let go, not kept for the next check"
    assert_equal 0, service.boxes.count
  end

  test "a provider that keeps a prepared state starts the next new box from it: prepare does not run again" do
    @provider = KeepingDirectoryProvider.new(root: File.join(@sandbox, "boxes"))
    @idle = 0 # no box is kept between checks, so the second is a new one
    first = commit(@checkout, "Gemfile" => "g\n", "Gemfile.lock" => "l\n")
    publish("environments" => { "rails" => PREPARED["rails"].merge("prepare" => "echo prepared-$BOX") }, "commands" => { "tests" => { "run" => "echo suite", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    one = settle(machine, "check-1")
    @server.add_command("c2", "run_check", check_arguments(first, key: "check-2"))
    two = settle(machine, "check-2")
    assert_equal %w[passed passed], [ one["state"], two["state"] ]
    assert_match(/prepared-box-1/, one["log"])
    assert_no_match(/prepared-/, two["log"], "the second box started from the kept state")
    assert_equal 2, @provider.made, "two boxes"
    assert_equal 1, @provider.kinds(:kept).size
    assert_equal [ [ :from_kept, "box-2" ] ], @provider.kinds(:from_kept)
    changed = commit(@checkout, "Gemfile.lock" => "l-changed\n")
    @server.add_command("c3", "run_check", check_arguments(changed, key: "check-3"))
    assert_equal "passed", settle(machine, "check-3")["state"]
    assert_equal 2, @provider.kinds(:kept).size, "another prepare_from content is another state"
    assert_equal 2, @provider.kept_keys.uniq.size
  end

  test "a provider without a keep method runs prepare in every new box" do
    @idle = 0
    first = commit(@checkout, "Gemfile" => "g\n", "Gemfile.lock" => "l\n")
    publish("environments" => { "rails" => PREPARED["rails"].merge("prepare" => "echo prepared-$BOX") }, "commands" => { "tests" => { "run" => "echo suite", "environment" => "rails" } })
    assert_not @provider.respond_to?(:keep)
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    one = settle(machine, "check-1")
    @server.add_command("c2", "run_check", check_arguments(first, key: "check-2"))
    two = settle(machine, "check-2")
    assert_equal %w[passed passed], [ one["state"], two["state"] ]
    assert_equal 2, @provider.made
    assert_match(/prepared-box-1/, one["log"])
    assert_match(/prepared-box-2/, two["log"])
    assert_equal 2, @provider.kinds(:made).size
    assert_equal %w[box-1 box-2], @provider.kinds(:destroyed).map(&:last).sort
  end

  test "an environment with no prepare is as it was: nothing is put in the box before the source" do
    first = commit(@checkout, "Gemfile" => "g\n")
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "test ! -e ../prepare", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(first, key: "check-1"))
    assert_equal "passed", settle(machine, "check-1")["state"]
  end

  private

  def service
    @service ||= Env::Service.new(@provider, idle: @idle, most: @most, timeout: @timeout)
  end

  def check_arguments(commit, name: "tests", key: "check-step-1")
    { "key" => key, "step_id" => 1, "repository" => "sim", "base_branch" => "main", "workspace" => "sim", "name" => name, "commit" => commit }
  end

  def checks
    @checks ||= Role::Checks.new(root: File.join(@sandbox, "checks"), environments: (@without ? nil : service))
  end

  def repositories
    @repositories ||= Role::Repositories.new(root: File.join(@sandbox, "repos"), state: Role::State.new(@state_file), every: 0)
  end

  def synced
    repositories.tap { |kept| kept.sync(@server.repositories) }
  end

  def trials
    @trials ||= Gembani::Trials.new(root: File.join(@sandbox, "trials"))
  end

  def agent
    state = Role::State.new(@state_file)
    kept = Role::Repositories.new(root: File.join(@sandbox, "repos"), state: state, every: 0)
    server = Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
    Role::Agent.new(server: server, state: state,
                    worker: Role::Worker.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), repositories: kept, checks: checks, trials: trials, server: server),
                    repositories: kept, checks: checks, capabilities: -> { {} }, disk: -> { nil }, log: ->(line) { @said << line }, trials: trials)
  end

  def settle(machine, key)
    300.times do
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

  def publish(document)
    commit(@checkout, "factory.yml" => document.to_yaml)
    git(@checkout, "push", "--quiet", "origin", "main")
  end

  def commit(directory, files)
    files.each do |path, content|
      File.write(File.join(directory, path), content)
      git(directory, "add", path)
    end
    git(directory, "commit", "--quiet", "-m", "change")
    git(directory, "rev-parse", "HEAD")
  end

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
