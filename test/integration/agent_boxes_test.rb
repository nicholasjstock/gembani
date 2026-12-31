require_relative "../test_helper"
require_relative "../support/environment_fakes"
require "yaml"
require "timeout"
require "shellwords"

# Agents in boxes (Gembani::MachineRole::AgentBoxes): `gembani agent-box`, the program Paneyard runs in place of `claude`, run for
# real against a box that is a chroot (support/fake_agent_docker, a docker that needs no Docker: `docker exec` runs in a directory
# of its own where every path is the one it is here) and a claude that speaks stream-json and does what its plan says
# (support/fake_claude). Paneyard is a server that answers tools/call and says what the worktree held when it was asked. No model,
# no droplet, no network.
class AgentBoxesTest < ClientTest
  Role = Gembani::MachineRole
  Boxes = Role::AgentBoxes
  TOKEN = "sk-ant-oat01-this-is-a-secret-test-token".freeze
  SUPPORT = File.expand_path("../support", __dir__)
  IDENTITY = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com" }.freeze

  def setup
    unless system("unshare", "-Urm", "true", out: File::NULL, err: File::NULL)
      skip "needs user and mount namespaces (unshare -Urm), which the fake box is made of"
    end
    @bin = File.join(@sandbox, "bin")
    @root = File.join(@sandbox, "box-root")
    @state = File.join(@sandbox, "state")
    @settings_file = File.join(@sandbox, "machine.env")
    FileUtils.mkdir_p([ @bin, @root, @state ])
    @claude_dir = File.join(@sandbox, "claude-bin")
    FileUtils.mkdir_p(@claude_dir)
    FileUtils.cp(File.join(SUPPORT, "fake_claude"), File.join(@claude_dir, "claude"))
    # The `docker` of this machine's PATH: the fake, told where its boxes are.
    File.write(File.join(@bin, "docker"), "#!/bin/sh\nexport FAKE_BOX_ROOT=#{@root.shellescape}\nexec #{RbConfig.ruby.shellescape} #{File.join(SUPPORT, 'fake_agent_docker').shellescape} \"$@\"\n")
    File.chmod(0o755, File.join(@bin, "docker"))
    # A claude on the machine itself, which must never be run: it leaves a mark.
    @mark = File.join(@sandbox, "claude-ran-on-the-machine")
    File.write(File.join(@bin, "claude"), "#!/bin/sh\ntouch #{@mark.shellescape}\n")
    File.chmod(0o755, File.join(@bin, "claude"))
    write_settings("GEMBANI_AGENT_BOXES" => "docker", "GEMBANI_CLAUDE_TOKEN" => TOKEN)
    make_repository
    @scratch = File.join(@sandbox, "run", "scratch")
    @brief = File.join(@sandbox, "run", "brief")
    FileUtils.mkdir_p([ @scratch, @brief ])
    File.write(File.join(@brief, "brief.md"), "do the thing\n")
    @calls = []
    @paneyard = FakeServer.new { |method, path, _, body| answer(method, path, body) }
    @ran = File.join(@sandbox, "operator-mcp-ran-here")
    File.write(File.join(@sandbox, "echo_mcp.rb"), <<~RUBY)
      require "json"
      File.write(#{@ran.inspect}, "ran, MARK=\#{ENV['MARK']}")
      $stdout.sync = true
      $stdin.each_line { |line| puts JSON.generate("echo" => line.strip, "mark" => ENV["MARK"]) }
    RUBY
    write_mcp_config
  end

  def teardown
    @paneyard&.stop
    @waiting&.each { |pid| Process.kill("KILL", pid) rescue nil }
    Dir[File.join(@root, "containers", "*", "pids")].each { |file| File.read(file).split.each { |pid| Process.kill("KILL", pid.to_i) rescue nil } }
  end

  test "a job's agent runs in a box: files and repository in at the same paths, the agent's own stdin and stdout, the box holds one credential" do
    plan(
      { "write" => "box-made.txt", "text" => "made in the box\n" },
      { "commit" => "box commit" },
      { "write" => "README.md", "text" => "changed in the box\n" },
      { "write" => "untracked.txt", "text" => "new\n" },
      { "delete" => "gone.txt" },
      { "write" => "tmp/report.txt", "text" => "a file git ignores\n" },
      { "call" => "permission_prompt" },
      { "call" => "job_finished" }
    )
    status = run_wrapper("hello claude")
    assert_equal 0, status.exitstatus, @stderr
    events = @stdout.lines.map { |line| JSON.parse(line) }
    init = events.find { |event| event["subtype"] == "init" }
    assert_equal "hello claude", init["heard"], "stdin reached the agent in the box"
    assert_equal @worktree, init["cwd"], "the agent works in the same path"
    assert init["token_set"], "claude has its token in the box"
    assert_equal "success", events.last["subtype"], "and stdout is the agent's"

    names = @calls.map { |call| call["name"] }
    assert_equal %w[permission_prompt job_finished], names.grep(/permission_prompt|job_finished/), "Paneyard's own tools were made of Paneyard here, by the listener in the box"
    prompt, finished = @calls.select { |call| call["name"] }
    assert_equal({ "README.md" => "x\n", "gone.txt" => "going\n" }, prompt["home"].compact, "nothing is brought home before a permission question")
    assert_equal "changed in the box\n", finished["home"]["README.md"], "a changed file"
    assert_equal "made in the box\n", finished["home"]["box-made.txt"], "a commit"
    assert_equal "new\n", finished["home"]["untracked.txt"], "an untracked file"
    assert_nil finished["home"]["gone.txt"], "a deletion"
    assert_equal "a file git ignores\n", finished["home"]["tmp/report.txt"], "a small file git ignores"
    assert_equal "box commit", git(@worktree, "log", "-1", "--format=%s"), "the box's commit is in the worktree's repository"

    assert finished["box"]["worktree"], "the worktree is in the box at the same path"
    assert_equal "do the thing\n", finished["box"]["brief"], "the brief folder too"
    assert finished["box"]["scratch"], "and the scratch folder"
    assert finished["box"]["git_dir"], "with a repository of its own, made from a bundle"
    assert_not finished["box"]["origin"], "that has no origin"
    assert_equal "t", finished["box"]["identity"], "and the machine's git identity"
    assert_equal "0600", finished["box"]["env_mode"], "the token is in a file of the box's user, readable by it alone"
    assert_equal [], finished["box"]["token_elsewhere"], "and in no other file of the box"
    wait_until("the reaper to remove the box") { Dir[File.join(@root, "containers", "*")].empty? }
    [ File.join(@root, "docker.log"), *Dir[File.join(@state, "**/*")].select { |file| File.file?(file) } ].each do |file|
      assert_not File.binread(file).include?(TOKEN), "#{file} has the token"
    end
    assert_not @stderr.include?(TOKEN)
    assert_not @stdout.include?(TOKEN)
    assert_match(/image: gembani's own \(sandbox\/agent\/Dockerfile\)/, @stderr, "the session's log says which image")
    assert_not File.exist?(@mark), "claude was never run on the machine"
    wait_until("the reaper's word") { File.read(File.join(@state, "agent-boxes", "reaper.log")).include?("removed") rescue false }
    assert_empty Dir[File.join(@state, "agent-boxes", "*.json")], "the box's record is gone with it"
  end

  test "request_operator is a command of the machine: it runs here, and its stdio is carried to a stdio server of the same name in the box" do
    plan({ "operator" => "are you there" })
    status = run_wrapper("go")
    assert_equal 0, status.exitstatus, @stderr
    answered = @stdout.lines.map { |line| JSON.parse(line) }.find { |event| event["type"] == "operator" }
    assert_equal({ "echo" => "are you there", "mark" => "from-the-machine" }, JSON.parse(answered["answered"]))
    assert_match(/ran, MARK=from-the-machine/, File.read(@ran), "the command ran on the machine, with its own environment")
  end

  test "the last copy-out is skipped when the worktree is gone (Paneyard removes it at the handoff)" do
    plan({ "write" => "late.txt", "text" => "x\n" }, { "call" => "job_finished" }, { "write" => "later.txt", "text" => "y\n" })
    @after_job_finished = -> { FileUtils.rm_rf(@worktree) }
    status = run_wrapper("go")
    assert_equal 0, status.exitstatus, @stderr
    assert_equal 1, @stderr.scan("work brought home").size, "once, before job_finished, and not after it"
    assert_no_match(/the last look/, @stderr)
  end

  test "the reaper removes the box when the wrapper is killed with KILL, and the wrapper's record goes with it" do
    plan({ "sleep" => 60 })
    pid = start_wrapper("go")
    wait_until("the box") { Dir[File.join(@root, "containers", "*", "root", "home", "gembani", ".agent.env")].any? && docker_log.include?("exec") }
    wait_until("the agent to run") { Dir[File.join(@state, "agent-boxes", "*.json")].any? { |file| JSON.parse(File.read(file))["parts"] } }
    assert_equal 1, Dir[File.join(@root, "containers", "*")].size
    Process.kill("KILL", pid)
    Process.wait(pid)
    wait_until("the reaper to remove the box", timeout: 20) { Dir[File.join(@root, "containers", "*")].empty? }
    wait_until("the record to go") { Dir[File.join(@state, "agent-boxes", "*.json")].empty? }
    assert_not File.exist?(@mark)
  end

  test "an environment of the repository's factory.yml is the image, with its `with` images beside the box; one it does not declare is gembani's own" do
    declared = { "environments" => { "agent" => { "image" => "Dockerfile.agent", "with" => [ "postgres:16" ] } } }
    commit_origin("factory.yml" => declared.to_yaml, "Dockerfile.agent" => "FROM ubuntu:24.04\nRUN echo the repository's own\n")
    plan
    assert_equal 0, run_wrapper("go").exitstatus, @stderr
    assert_match(/image: the environment agent of sim's factory.yml \(Dockerfile.agent\) with postgres:16 beside it/, @stderr)
    built = Dir[File.join(@root, "images", "*")].map { |file| File.read(file) }
    assert_includes built, "FROM ubuntu:24.04\nRUN echo the repository's own\n"
    assert_match(/run -d --name gembani-with-\S+ --network \S+ --network-alias postgres .* postgres:16/, docker_log)

    write_settings("GEMBANI_AGENT_BOXES" => "docker", "GEMBANI_CLAUDE_TOKEN" => TOKEN, "GEMBANI_AGENT_ENVIRONMENT" => "elsewhere")
    assert_equal 0, run_wrapper("go").exitstatus, @stderr
    assert_match(/image: gembani's own .*declares no environment named elsewhere/, @stderr)
    assert_includes Dir[File.join(@root, "images", "*")].map { |file| File.read(file) }, Boxes::DOCKERFILE
  end

  test "an environment that is declared and wrong refuses the job in words, and nothing runs" do
    commit_origin("factory.yml" => { "environments" => { "agent" => { "image" => "nowhere/Dockerfile" } } }.to_yaml)
    plan
    status = run_wrapper("go")
    assert_equal 70, status.exitstatus
    assert_match(/the environment agent for this job's agent: the environment agent: the Dockerfile nowhere\/Dockerfile is not in the repository/, @stderr)
    assert_no_match(/\bexec\b/, docker_log)
  end

  test "an image without claude, git or ruby is refused in words naming what is missing, before anything is copied" do
    FileUtils.rm_f(File.join(@claude_dir, "claude"))
    plan
    status = run_wrapper("go")
    assert_equal 70, status.exitstatus
    assert_match(/the box's image has no claude: an agent's box needs claude, git, ruby and tar/, @stderr)
    assert_no_match(/exec -i .* tar -C/, docker_log, "nothing was copied in")
    wait_until("the reaper to remove the box") { Dir[File.join(@root, "containers", "*")].empty? }
  end

  test "boxes that cannot work refuse the job in plain words and never run the agent on the machine" do
    plan
    write_settings("GEMBANI_AGENT_BOXES" => "docker")
    assert_equal 70, run_wrapper("go").exitstatus
    assert_match(/agent boxes are switched on \(GEMBANI_AGENT_BOXES=docker\) but this machine has no GEMBANI_CLAUDE_TOKEN: run `claude setup-token` once/, @stderr)

    %w[microvm digitalocean podman].each do |name|
      write_settings("GEMBANI_AGENT_BOXES" => name, "GEMBANI_CLAUDE_TOKEN" => TOKEN)
      assert_equal 70, run_wrapper("go").exitstatus
      assert_match(/GEMBANI_AGENT_BOXES=#{name} names no provider this version has \(docker and plugin are the ones; a provider of a cloud account is a plug-in program/, @stderr)
    end

    write_settings("GEMBANI_AGENT_BOXES" => "plugin", "GEMBANI_CLAUDE_TOKEN" => TOKEN)
    assert_equal 70, run_wrapper("go").exitstatus
    assert_match(/GEMBANI_AGENT_BOXES=plugin names no program: set GEMBANI_ENVIRONMENTS_PLUGIN/, @stderr)

    write_settings("GEMBANI_AGENT_BOXES" => "docker", "GEMBANI_CLAUDE_TOKEN" => TOKEN)
    assert_equal 70, run_wrapper("go", env: { "FAKE_BOX_FAIL" => "info" }).exitstatus
    assert_match(/the docker provider does not answer: Docker does not answer/, @stderr)

    assert_equal 70, run_wrapper("go", arguments: %w[exec --json -]).exitstatus
    assert_match(/this job's agent is not claude \(its arguments have no --mcp-config\): agent boxes run claude only, so it was not run, here or anywhere/, @stderr)

    write_settings({})
    assert_equal 70, run_wrapper("go").exitstatus
    assert_match(/agent boxes are not switched on \(GEMBANI_AGENT_BOXES\): this agent is not run on the machine instead/, @stderr)
    assert_not File.exist?(@mark), "no refusal fell back to claude on the machine"
    assert_no_match(/run -d/, docker_log, "and no box was made")
  end

  test "what `work` and `status` say: nothing when boxes are off, the provider when they work, the words when they cannot" do
    look = ->(values) { write_settings(values) && Boxes.look(Gembani::Settings.new) }
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    assert_equal [], Boxes.lines(look.call({}))
    assert_nil Boxes.working(look.call({}))
    docker = { "GEMBANI_AGENT_BOXES" => "docker", "GEMBANI_CLAUDE_TOKEN" => TOKEN }
    assert_match(/each job's agent runs in a docker box made for it/, Boxes.lines(look.call(docker)).first)
    assert_equal "docker", Boxes.working(look.call(docker))
    said = Boxes.lines(look.call("GEMBANI_AGENT_BOXES" => "docker")).first
    assert_match(/no GEMBANI_CLAUDE_TOKEN.*A job's session fails with those words; it never runs on this machine instead\./, said)
    assert_nil Boxes.working(look.call("GEMBANI_AGENT_BOXES" => "docker"))
    assert_match(/names no provider this version has/, Boxes.lines(look.call("GEMBANI_AGENT_BOXES" => "microvm", "GEMBANI_CLAUDE_TOKEN" => TOKEN)).first)
    ENV["FAKE_BOX_FAIL"] = "info"
    assert_match(/the docker provider does not answer/, Boxes.lines(look.call(docker)).first)
    assert_nil Boxes.working(look.call(docker)), "a provider that does not answer is not reported"
  ensure
    ENV.delete("FAKE_BOX_FAIL")
    ENV.delete("GEMBANI_ENV")
  end

  test "the switch is read from machine.env only, as the DigitalOcean token is" do
    ENV["GEMBANI_ENV"] = @settings_file
    write_settings({})
    ENV["GEMBANI_AGENT_BOXES"] = "docker"
    ENV["GEMBANI_CLAUDE_TOKEN"] = TOKEN
    assert_not Boxes.choice(Gembani::Settings.new).on?, "the environment of a process does not switch it on"
  ensure
    ENV.delete("GEMBANI_AGENT_BOXES")
    ENV.delete("GEMBANI_CLAUDE_TOKEN")
    ENV.delete("GEMBANI_ENV")
  end

  test "OwnPaneyard sets PANEYARD_PROCESS_AGENT only when boxes are switched on, to a script that runs `gembani agent-box`" do
    ENV["GEMBANI_ENV"] = @settings_file
    env = { "HOME" => File.join(@sandbox, "home"), "PATH" => "/usr/bin:/bin", "PANEYARD_PROCESS_AGENT" => "/somewhere/else.rb", "XDG_STATE_HOME" => File.join(@sandbox, "xdg") }
    write_settings({})
    off = Gembani::OwnPaneyard.new(env: env, settings: Gembani::Settings.new)
    assert_not off.environment(4000).key?("PANEYARD_PROCESS_AGENT"), "boxes off: Paneyard's environment is as it was, and a process agent of the outer environment is not passed on"
    write_settings("GEMBANI_AGENT_BOXES" => "docker")
    on = Gembani::OwnPaneyard.new(env: env, settings: Gembani::Settings.new)
    assert_equal on.agent_script, on.environment(4000)["PANEYARD_PROCESS_AGENT"], "on, even with no token: the job then fails in words, it does not run on the machine"
    assert_equal off.environment(4000).except("PANEYARD_PROCESS_AGENT"), on.environment(4000).except("PANEYARD_PROCESS_AGENT"), "and nothing else differs"
    on.write_agent_script!
    ran = Open3.capture3({ "GEMBANI_ENV" => @settings_file, "HOME" => env["HOME"], "GEMBANI_STATE" => File.join(@state, "machine.json") }, RbConfig.ruby, on.agent_script, "--mcp-config", "x", "--model", "haiku")
    assert_equal 70, ran.last.exitstatus
    assert_match(/no GEMBANI_CLAUDE_TOKEN/, ran[1], "the script reaches `gembani agent-box` with claude's arguments")
  ensure
    ENV.delete("GEMBANI_ENV")
  end

  test "the Dockerfile gembani makes boxes from is the one it ships" do
    assert_equal File.read(File.join(ROOT, "sandbox/agent/Dockerfile")), Boxes::DOCKERFILE
  end

  test "the tidy removes local containers of agents by label: those whose wrapper is gone or past the age limit go, one whose wrapper lives stays" do
    ENV["GEMBANI_STATE"] = File.join(@state, "machine.json")
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    ENV["FAKE_BOX_ROOT"] = @root
    owner = Boxes.owner
    FileUtils.mkdir_p(File.join(@root, "containers"))
    containers = { "alive" => owner, "dead" => owner, "old" => owner, "orphan" => owner, "another-owner" => "someone-else" }
    containers.each do |name, label|
      FileUtils.mkdir_p(File.join(@root, "containers", name, "root"))
      File.write(File.join(@root, "containers", name, "labels"), "#{Role::Environments::Docker::LABEL}=#{label}")
    end
    gone = Process.spawn("true")
    Process.wait(gone)
    records = Boxes::Records.new(Boxes.records_directory)
    { "alive" => [ Process.pid, Time.now.to_i ], "dead" => [ gone, Time.now.to_i ], "old" => [ Process.pid, Time.now.to_i - 7200 ] }.each do |name, (pid, made)|
      records.update(records.create(pid: pid, kind: "docker"), "id" => name, "made_at" => made)
    end
    write_settings("GEMBANI_AGENT_BOXES" => "docker", "GEMBANI_CLAUDE_TOKEN" => TOKEN, "GEMBANI_AGENT_BOXES_MAX_AGE" => "3600")
    said = []
    Boxes::Tidy.new(look: Boxes.look(Gembani::Settings.new), say: ->(line) { said << line }, every: 0).tidy
    assert_equal %w[alive another-owner], Dir.children(File.join(@root, "containers")).sort
    assert_equal [ "alive" ], Dir[File.join(Boxes.records_directory, "*.json")].map { |file| JSON.parse(File.read(file))["id"] }
    assert_includes said.join, "removed 3 left over"
  ensure
    %w[GEMBANI_STATE GEMBANI_ENV FAKE_BOX_ROOT].each { |name| ENV.delete(name) }
  end

  # ---- the same through a plug-in program (docs/environment-plugins.md, "Agent boxes"): test/support/fake_provider, whose agent boxes
  # are the same chroot containers. gembani holds no provider's code: all it knows of the box is what the program says.

  test "through a plug-in program: the job's agent runs in the box the program made, gembani runs the command line the program answered, the token goes nowhere near the program" do
    plugin_settings
    plan({ "write" => "box-made.txt", "text" => "made in the box\n" }, { "commit" => "box commit" }, { "call" => "job_finished" })
    status = run_wrapper("hello claude", env: {})
    assert_equal 0, status.exitstatus, @stderr
    init = @stdout.lines.map { |line| JSON.parse(line) }.find { |event| event["subtype"] == "init" }
    assert_equal "hello claude", init["heard"], "stdin reached the agent in the box"
    assert init["token_set"], "claude has its token in the box"
    finished = @calls.find { |call| call["name"] == "job_finished" }
    assert_equal "made in the box\n", finished["home"]["box-made.txt"], "work came home before the call"
    assert_equal "box commit", git(@worktree, "log", "-1", "--format=%s"), "the box's commit is in the worktree's repository"
    assert_equal "0600", finished["box"]["env_mode"]
    assert_equal [], finished["box"]["token_elsewhere"]

    asked = agent_requests
    made = asked.find { |request| request["op"] == "make" }
    assert_equal "agent", made["purpose"]
    assert_equal 6 * 3600, made["max_age"], "the age the box may not outlive is gembani's setting, sent with the make"
    assert_equal false, made["reserved"]
    assert made["spec"]["dockerfile"].unpack1("m").include?("claude.ai/install.sh"), "gembani's own image, as the spec of the make"
    assert asked.count { |request| request["op"] == "exec" } > 5, "every command in the box is an `exec` whose answer gembani ran"
    assert_equal [ "0" ], asked.select { |request| request["op"] == "exec" && request["user"] }.map { |request| request["user"] }.uniq, "as root, where it said so"
    assert asked.none? { |request| request["op"] == "exec" && request.values.flatten.join.include?(TOKEN) }, "the token is not in a request of the program, as an argument or as an environment value"
    [ File.join(@plugin_root, "requests.log"), File.join(@plugin_root, "agent-requests.log"), File.join(@plugin_root, "env.json") ].each do |file|
      assert_not File.binread(file).include?(TOKEN), "#{file} has the token"
    end
    assert_nil JSON.parse(File.read(File.join(@plugin_root, "env.json")))["GEMBANI_CLAUDE_TOKEN"], "the program is not given the Claude token"
    assert_equal "agent-", JSON.parse(File.read(File.join(@plugin_root, "hello.json")))["owner"][0, 6], "the program is told an owner of its own for agent boxes"
    wait_until("the reaper to remove the box through the program") { agent_requests.any? { |request| request["op"] == "remove" } }
    wait_until("the box to be gone") { Dir[File.join(@root, "containers", "*")].empty? }
    assert_empty Dir[File.join(@state, "agent-boxes", "*.json")], "the record goes with the box"
    assert_not File.exist?(@mark), "claude was never run on the machine"
  end

  test "through a plug-in program: the reaper removes the box when the wrapper is killed, though the program that made it could not" do
    plugin_settings("FAKE_PROVIDER_KEEP_ON_EXIT" => "1")
    plan({ "sleep" => 60 })
    pid = start_wrapper("go", env: {})
    wait_until("the agent to run") { Dir[File.join(@state, "agent-boxes", "*.json")].any? { |file| JSON.parse(File.read(file))["id"] } && Dir[File.join(@root, "containers", "*", "root", "home", "gembani", ".agent.env")].any? }
    wait_until("the agent to be started") { agent_requests.count { |request| request["op"] == "exec" } > 8 }
    assert_equal 1, Dir[File.join(@root, "containers", "*")].size
    Process.kill("KILL", pid)
    Process.wait(pid)
    begin
      wait_until("the reaper to remove the box", timeout: 30) { Dir[File.join(@root, "containers", "*")].empty? }
    rescue Minitest::Assertion => error
      raise Minitest::Assertion, "#{error.message}\nreaper log: #{reaper_log}\nagent requests: #{agent_requests.map { |request| request['op'] }.tally}"
    end
    assert agent_requests.any? { |request| request["op"] == "remove" }, "by asking the program to remove it by its id"
    wait_until("the record to go") { Dir[File.join(@state, "agent-boxes", "*.json")].empty? }
  end

  test "through a plug-in program that does not offer agent boxes in its hello: they are off, said plainly, and the jobs run as before" do
    plugin_settings("FAKE_PROVIDER_AGENT" => nil)
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    look = Boxes.look(Gembani::Settings.new)
    assert_not look.active?
    assert_match(/does not offer agent boxes/, look.off)
    said = Boxes.lines(look).first
    assert_match(/\AAgent boxes are off on this machine \(GEMBANI_AGENT_BOXES=plugin\): the plug-in program fake_provider does not offer agent boxes.* Jobs run on this machine as they did without the setting\.\z/, said)
    assert_nil Boxes.working(look)
    look.provider.shutdown

    env = { "HOME" => File.join(@sandbox, "home"), "PATH" => ENV["PATH"], "XDG_STATE_HOME" => File.join(@sandbox, "xdg") }
    paneyard = Gembani::OwnPaneyard.new(env: env, settings: Gembani::Settings.new)
    assert_not paneyard.environment(4000).key?("PANEYARD_PROCESS_AGENT"), "Paneyard is not given the wrapper: its jobs' agents run on the machine as before"
    assert_not File.exist?(paneyard.agent_script)

    plugin_settings("FAKE_PROVIDER_AGENT" => "why:a MicroVM has no streaming exec and its exec is cut at 40 seconds")
    look = Boxes.look(Gembani::Settings.new)
    assert_not look.active?
    assert_match(/Agent boxes are off on this machine .*: a MicroVM has no streaming exec and its exec is cut at 40 seconds\. Jobs run on this machine as/, Boxes.lines(look).first, "in the program's own words")
    look.provider.shutdown
  ensure
    %w[GEMBANI_ENV FAKE_PROVIDER_ROOT FAKE_PROVIDER_AGENT].each { |name| ENV.delete(name) }
  end

  test "through a plug-in program that offers them: Paneyard is given the wrapper, the machine reports the provider's name, and a program that cannot make a box now fails the job in words" do
    plugin_settings
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    env = { "HOME" => File.join(@sandbox, "home"), "PATH" => ENV["PATH"], "XDG_STATE_HOME" => File.join(@sandbox, "xdg") }
    assert_equal true, Gembani::OwnPaneyard.new(env: env, settings: Gembani::Settings.new).agent_boxes?
    look = Boxes.look(Gembani::Settings.new)
    assert look.active?
    assert_equal "fake", Boxes.working(look)
    assert_match(/each job's agent runs in a fake box made for it/, Boxes.lines(look).first)
    look.provider.shutdown
    plugin_settings("FAKE_PROVIDER_AGENT_UNAVAILABLE" => "its account is out of droplets")
    look = Boxes.look(Gembani::Settings.new)
    assert_nil Boxes.working(look), "a provider that cannot make an agent box now is not reported"
    assert_match(/the fake provider does not answer: its account is out of droplets\. A job's session fails with those words; it never runs on this machine instead\./, Boxes.lines(look).first)
    look.provider.shutdown
    assert_equal 70, run_wrapper("go").exitstatus
    assert_match(/the fake provider does not answer: its account is out of droplets/, @stderr)
    assert_not File.exist?(@mark)
    assert agent_requests.none? { |request| request["op"] == "make" }, "no box was asked for"

    plugin_settings({}, "GEMBANI_ENVIRONMENTS_PLUGIN" => File.join(@sandbox, "no-such-program"))
    problem = Boxes.look(Gembani::Settings.new)
    assert problem.active?, "a program that cannot start is a wrong setting, not an offer that is missing: the job fails in words"
    assert_match(/the plug-in program .*no-such-program is not an executable file/, Boxes.problem(problem))
  ensure
    %w[GEMBANI_ENV FAKE_PROVIDER_ROOT FAKE_PROVIDER_AGENT FAKE_PROVIDER_AGENT_UNAVAILABLE FAKE_BOX_ROOT FAKE_BOX_PATH FAKE_BOX_BINDS].each { |name| ENV.delete(name) }
  end

  test "through a plug-in program: the tidy asks it to sweep everything of the agent owner but the boxes of live wrappers" do
    plugin_settings
    ENV["GEMBANI_STATE"] = File.join(@state, "machine.json")
    ENV["GEMBANI_ENV"] = @settings_file
    owner = Boxes.owner
    FileUtils.mkdir_p(File.join(@root, "containers"))
    %w[alive dead old orphan another-owner].each do |name|
      FileUtils.mkdir_p(File.join(@root, "containers", name, "root"))
      File.write(File.join(@root, "containers", name, "labels"), "#{Role::Environments::Docker::LABEL}=#{name == 'another-owner' ? 'the-checks-owner' : owner}")
    end
    gone = Process.spawn("true")
    Process.wait(gone)
    records = Boxes::Records.new(Boxes.records_directory)
    { "alive" => [ Process.pid, Time.now.to_i ], "dead" => [ gone, Time.now.to_i ], "old" => [ Process.pid, Time.now.to_i - 7200 ] }.each do |name, (pid, made)|
      records.update(records.create(pid: pid, kind: "plugin"), "id" => name, "made_at" => made)
    end
    plugin_settings({}, "GEMBANI_AGENT_BOXES_MAX_AGE" => "3600")
    look = Boxes.look(Gembani::Settings.new)
    said = []
    Boxes::Tidy.new(look: look, say: ->(line) { said << line }, every: 0).tidy
    assert_equal %w[alive another-owner], Dir.children(File.join(@root, "containers")).sort, "what another owner made (the machine's checks) is never touched"
    assert_equal [ [ "alive" ] ], agent_requests.select { |request| request["op"] == "sweep" }.map { |request| request["except"] }
    assert_equal [ "alive" ], Dir[File.join(Boxes.records_directory, "*.json")].map { |file| JSON.parse(File.read(file))["id"] }
    assert_includes said.join, "removed 3 left over"

    path = records.create(pid: Process.pid, kind: "plugin") # a box being made now: no id yet
    FileUtils.mkdir_p(File.join(@root, "containers", "being-made", "root"))
    File.write(File.join(@root, "containers", "being-made", "labels"), "#{Role::Environments::Docker::LABEL}=#{owner}")
    Boxes::Tidy.new(look: look, say: ->(_) {}, every: 0).tidy
    assert_includes Dir.children(File.join(@root, "containers")), "being-made", "while one is being made, nothing is taken that it may have made"
    records.remove(path)
    look.provider.shutdown
  ensure
    %w[GEMBANI_STATE GEMBANI_ENV FAKE_PROVIDER_ROOT FAKE_PROVIDER_AGENT FAKE_BOX_ROOT FAKE_BOX_PATH FAKE_BOX_BINDS].each { |name| ENV.delete(name) }
  end

  private

  # The settings of a machine whose agent boxes are a plug-in program's: the fake provider, which offers them (FAKE_PROVIDER_AGENT=1).
  # The fake's own settings are lines of machine.env too, as a real provider's are (GEMBANI_FAKE_*: the program and the reaper have no other).
  def plugin_settings(extra = {}, more = {})
    @plugin_root = File.join(@sandbox, "plugin-root")
    FileUtils.mkdir_p(@plugin_root)
    write_settings({ "GEMBANI_AGENT_BOXES" => "plugin", "GEMBANI_CLAUDE_TOKEN" => TOKEN, "GEMBANI_ENVIRONMENTS_PLUGIN" => File.join(SUPPORT, "fake_provider") }
      .merge(plugin_environment(extra).transform_keys { |name| "GEMBANI_#{name}" }).merge(more).compact)
  end

  def plugin_environment(extra = {})
    ruby_prefix = File.dirname(File.dirname(RbConfig.ruby))
    { "FAKE_PROVIDER_ROOT" => @plugin_root, "FAKE_PROVIDER_AGENT" => "1", "FAKE_BOX_ROOT" => @root, "FAKE_BOX_PATH" => [ @claude_dir, File.join(ruby_prefix, "bin") ].join(":"),
      "FAKE_BOX_BINDS" => [ ruby_prefix, @claude_dir ].join(":") }.merge(extra)
  end

  # What the fake provider was asked about agent boxes, one request a line.
  def reaper_log
    File.read(File.join(@state, "agent-boxes", "reaper.log")) rescue "(no reaper.log)"
  end

  def agent_requests
    file = File.join(@plugin_root, "agent-requests.log")
    File.exist?(file) ? File.readlines(file).map { |line| JSON.parse(line) } : []
  end

  def git(dir, *arguments)
    out, error, status = Open3.capture3(IDENTITY, "git", "-C", dir, *arguments)
    raise "git #{arguments.join(' ')}: #{error}" unless status.success?

    out.chomp
  end

  def docker_log
    File.exist?(File.join(@root, "docker.log")) ? File.read(File.join(@root, "docker.log")) : ""
  end

  def write_settings(values)
    File.write(@settings_file, values.map { |name, value| "#{name}=#{value}\n" }.join)
    File.chmod(0o600, @settings_file)
  end

  # origin, the machine's clone of it, and the job's worktree of that clone, on its own branch, with a git identity.
  def make_repository
    @remote = File.join(@sandbox, "github", "sim.git")
    @clone = File.join(@sandbox, "repos", "sim")
    @worktree = File.join(@sandbox, "work", "sim-job")
    git(@sandbox, "init", "--quiet", "--bare", "--initial-branch=main", @remote)
    git(@sandbox, "clone", "--quiet", @remote, @clone)
    git(@clone, "checkout", "--quiet", "-b", "main")
    commit_origin("README.md" => "x\n", "gone.txt" => "going\n", ".gitignore" => "tmp/\n")
  end

  def commit_origin(files)
    files.each do |name, text|
      FileUtils.mkdir_p(File.dirname(File.join(@clone, name)))
      File.write(File.join(@clone, name), text)
    end
    git(@clone, "add", "-A")
    git(@clone, "commit", "--quiet", "-m", "origin #{files.keys.join(',')}")
    git(@clone, "push", "--quiet", "origin", "main")
    git(@clone, "remote", "set-head", "origin", "main")
    FileUtils.rm_rf(@worktree)
    git(@clone, "worktree", "prune")
    git(@clone, "worktree", "add", "--quiet", "-b", "job-#{SecureRandom.hex(3)}", @worktree, "main")
    git(@worktree, "config", "user.name", "t")
    git(@worktree, "config", "user.email", "t@example.com")
  end

  def write_mcp_config
    @mcp = File.join(@scratch, "mcp.json")
    File.write(@mcp, JSON.pretty_generate("mcpServers" => {
      "paneyard" => { "type" => "http", "url" => "#{@paneyard.url}/mcp/job" },
      "request_operator" => { "command" => RbConfig.ruby, "args" => [ File.join(@sandbox, "echo_mcp.rb") ], "env" => { "MARK" => "from-the-machine" }, "timeout" => 14_400_000 }
    }))
  end

  def plan(*steps)
    File.write(File.join(@scratch, "plan.json"), JSON.generate(steps))
  end

  # Paneyard, as far as the wrapper's listener is concerned: it answers tools/call, and says what the worktree held when it was asked
  # and what the box held then.
  def answer(_method, _path, body)
    call = JSON.parse(body) rescue {}
    return [ 200, { "jsonrpc" => "2.0", "id" => call["id"], "result" => {} } ] unless call["method"] == "tools/call"

    name = call.dig("params", "name")
    box = Dir[File.join(@root, "containers", "*", "root")].first
    home = %w[README.md box-made.txt untracked.txt gone.txt tmp/report.txt].to_h { |file| [ file, (File.read(File.join(@worktree, file)) if File.exist?(File.join(@worktree, file))) ] }
    seen = { "name" => name, "home" => home }
    if box
      seen["box"] = { "worktree" => File.directory?(File.join(box, @worktree)), "git_dir" => File.directory?(File.join(box, @worktree, ".git")),
                      "brief" => (File.read(File.join(box, @brief, "brief.md")) rescue nil), "scratch" => File.exist?(File.join(box, @scratch, "plan.json")),
                      "origin" => File.read(File.join(box, @worktree, ".git", "config")).include?("[remote"),
                      "identity" => git(File.join(box, @worktree), "config", "user.name").then { |name| name },
                      "env_mode" => (format("%04o", File.stat(File.join(box, "home/gembani/.agent.env")).mode & 0o7777) rescue nil) }
      seen["box"]["token_elsewhere"] = Dir.glob(File.join(box, "**/*"), File::FNM_DOTMATCH).select { |file| File.file?(file) && !file.end_with?("/home/gembani/.agent.env") }
                                          .select { |file| File.binread(file).include?(TOKEN) rescue false }
    end
    @calls << seen
    @after_job_finished&.call if name == "job_finished"
    [ 200, { "jsonrpc" => "2.0", "id" => call["id"], "result" => { "content" => [ { "type" => "text", "text" => "ok" } ] } } ]
  end

  # `identity` of the box's repository is read in the box's directory, outside the chroot: git needs the directory to be safe.
  def wrapper_environment(extra = {})
    ruby_prefix = File.dirname(File.dirname(RbConfig.ruby))
    { "HOME" => ENV["HOME"], "PATH" => [ @bin, RbConfig::CONFIG["bindir"], "/usr/bin", "/bin" ].join(":"), "GEMBANI_ENV" => @settings_file,
      "GEMBANI_STATE" => File.join(@state, "machine.json"), "PANEYARD_SCRATCH" => @scratch, "PANEYARD_BRIEF_DIR" => @brief, "TMPDIR" => @scratch,
      "FAKE_BOX_ROOT" => @root, "FAKE_BOX_PATH" => [ @claude_dir, File.join(ruby_prefix, "bin") ].join(":"), "FAKE_BOX_BINDS" => [ ruby_prefix, @claude_dir ].join(":") }.merge(extra)
  end

  def start_wrapper(prompt, arguments: nil, env: {})
    arguments ||= [ "-p", "--output-format", "stream-json", "--input-format", "stream-json", "--mcp-config", @mcp ]
    @stdin_read, stdin_write = IO.pipe
    stdin_write.puts(prompt)
    stdin_write.close
    @out_file = File.join(@sandbox, "wrapper.out")
    @err_file = File.join(@sandbox, "wrapper.err")
    pid = Process.spawn(wrapper_environment(env), RbConfig.ruby, PROGRAM, "agent-box", *arguments, chdir: @worktree, in: @stdin_read, out: @out_file, err: @err_file, unsetenv_others: true)
    @stdin_read.close
    (@waiting ||= []) << pid
    pid
  end

  def run_wrapper(prompt, arguments: nil, env: {})
    pid = start_wrapper(prompt, arguments: arguments, env: env)
    _, status = Timeout.timeout(120) { Process.wait2(pid) }
    @stdout = File.read(@out_file)
    @stderr = File.read(@err_file)
    status
  end
end
