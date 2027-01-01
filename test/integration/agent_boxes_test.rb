require_relative "../test_helper"
require_relative "../support/environment_fakes"
require_relative "../support/machine_fakes"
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
    # Paneyard's layout: <runtime>/scratch/<run id> (and its brief folder in it), the prompt at <runtime>/<run id>/prompt.txt.
    @runtime = File.join(@sandbox, "runtime")
    @run_id = "run-7"
    @scratch = File.join(@runtime, "scratch", @run_id)
    @brief = File.join(@scratch, "brief")
    FileUtils.mkdir_p([ @scratch, @brief, File.join(@runtime, @run_id) ])
    @repos_root = File.join(@sandbox, "machine-repos")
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
    wait_until("the record to go") { Dir[File.join(@state, "agent-boxes", "*.json")].empty? }
  end

  # What claude writes to stdout in a session, stream-json: a message, a tool call, its result, a message, as Paneyard's process backend records them.
  STREAM = [
    { "type" => "assistant", "timestamp" => "2026-01-01T10:00:00.000Z", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "I will read it <b>now</b>." } ] } },
    { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "tool_use", "id" => "toolu_1", "name" => "Read", "input" => { "file_path" => "/work/a.rb" } } ] } },
    { "type" => "user", "message" => { "role" => "user", "content" => [ { "type" => "tool_result", "tool_use_id" => "toolu_1", "is_error" => false, "content" => "class A; end\n" } ] } },
    { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "It defines A." } ] } }
  ].freeze

  test "an agent in a box gives the stream Paneyard reads: the wrapper passes claude's output through whole, so the events are the same as without a box" do
    plan(*STREAM.map { |event| { "say" => event } })
    status = run_wrapper("hello claude")
    assert_equal 0, status.exitstatus, @stderr
    said = @stdout.lines.map { |line| JSON.parse(line) }
    from = said.index(STREAM.first)
    assert from, "the first event is there as claude wrote it"
    assert_equal STREAM, said[from, STREAM.size], "each event in order, unchanged, with nothing between them"
    assert_equal({ "type" => "result", "subtype" => "success" }, said.last)
    normalizer = File.expand_path("../paneyard/app/services/orchestrator/runner/session_events.rb", ROOT)
    skip "no Paneyard checkout beside this one (#{normalizer}): the stream passes through unchanged; its events were not normalized" unless File.file?(normalizer)
    load normalizer
    events = ->(lines) { lines.flat_map { |line| Orchestrator::Runner::SessionEvents.normalize(line) } }
    direct = events.call(STREAM.map { |event| JSON.generate(event) })
    # (its `result` line is left out: the normalizer is Rails code, and reads that one with ActiveSupport's `present?`)
    through = events.call(@stdout.lines.select { |line| %w[assistant user].include?(JSON.parse(line)["type"]) })
    assert_equal %w[message tool_call tool_result message], direct.map { |event| event["kind"] }
    assert_equal direct, through, "Paneyard reads the same events from the box's stream as from claude's own"
    assert_equal [ "toolu_1", "toolu_1" ], through.select { |event| event["kind"].start_with?("tool_") }.map { |event| event["id"] }, "a result pairs with its call by id"
  end

  test "a job whose agent ran in a box is read with read_session the same as one that ran on the machine, and the box's token is not in the page" do
    leak = { "type" => "user", "message" => { "role" => "user", "content" => [ { "type" => "tool_result", "tool_use_id" => "toolu_1", "is_error" => false, "content" => "env shows CLAUDE_CODE_OAUTH_TOKEN=#{TOKEN}\n" } ] } }
    stream = STREAM.first(2) + [ leak ] + STREAM.last(1)
    plan(*stream.map { |event| { "say" => event } })
    status = run_wrapper("hello claude")
    assert_equal 0, status.exitstatus, @stderr
    normalizer = File.expand_path("../paneyard/app/services/orchestrator/runner/session_events.rb", ROOT)
    skip "no Paneyard checkout beside this one (#{normalizer}): the events the wrapper's stream gives were not normalized" unless File.file?(normalizer)
    load normalizer
    normalize = ->(lines) { lines.flat_map { |line| Orchestrator::Runner::SessionEvents.normalize(line) } }
    direct = normalize.call(stream.map { |event| JSON.generate(event) })
    through = normalize.call(@stdout.lines.select { |line| %w[assistant user].include?(JSON.parse(line)["type"]) })
    assert_equal direct, through
    ENV["GEMBANI_ENV"] = @settings_file # the box's token is in machine.env, as GEMBANI_CLAUDE_TOKEN
    factory = FakeFactory.new
    pages = { "direct" => direct, "box" => through }.to_h do |name, events|
      standing = FakeMachinePaneyard.new(File.join(@sandbox, "standing-#{name}"))
      standing.runs["run-1"] = { "runId" => "run-1", "status" => "running", "arguments" => { "workspace" => "sim" }, "session" => { "live" => true }, "session_events" => { "list" => events } }
      server = Role::ServerClient.new(url: factory.url, token: FakeFactory::TOKEN, timeout: 5)
      worker = Role::Worker.new(paneyard: Role::Paneyard.new(url: standing.url, timeout: 5), server: server,
                                known_secrets: -> { Role::SessionView::Redaction.known(settings: Gembani::Settings.new, token: server.token) })
      worker.jobs = ->(launch) { { "run_id" => "run-1", "workspace" => "sim" } if launch == "job-1" }
      answer = worker.execute("read_session", { "launch" => "job-1", "from" => 0 }, key: "read-#{name}")
      standing.stop
      [ name, [ answer, factory.uploads.find { |upload| upload["key"] == "read-#{name}" }["bytes"] ] ]
    end
    assert_equal pages["direct"].last, pages["box"].last, "the same page, byte for byte"
    assert_equal pages["direct"].first.reject { |key, _| key == "sha256" }, pages["box"].first.reject { |key, _| key == "sha256" }
    assert_operator pages["box"].first["redacted"], :>=, 1
    assert_not pages["box"].last.include?(TOKEN), "the token of the box is not in what is sent"
    assert_includes pages["box"].last, "[redacted]"
    assert_equal %w[message tool_call tool_result message], JSON.parse(pages["box"].last)["events"].map { |event| event["kind"] }
  ensure
    factory&.stop
    ENV.delete("GEMBANI_ENV")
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
    assert_match(/this job's agent is not claude \(its arguments have no --mcp-config\): jobs in boxes run claude only, so a codex or opencode job was not run, here or anywhere/, @stderr)

    write_settings({})
    assert_equal 70, run_wrapper("go").exitstatus
    assert_match(/agent boxes are not switched on \(GEMBANI_AGENT_BOXES\): this agent is not run on the computer instead/, @stderr)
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
    assert_match(/no GEMBANI_CLAUDE_TOKEN.*cannot run jobs now.*fails with those words; it never runs on this computer instead\./, said)
    assert_match(/runs its jobs in boxes \(GEMBANI_AGENT_BOXES=docker\) and never on the computer itself, and now: .*no GEMBANI_CLAUDE_TOKEN/, Boxes.jobs_unavailable(look.call("GEMBANI_AGENT_BOXES" => "docker")))
    assert_nil Boxes.jobs_unavailable(look.call(docker))
    assert_nil Boxes.jobs_unavailable(look.call({}))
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

  test "through a plug-in program that does not offer agent boxes in its hello: the machine says it cannot run jobs, and never runs an agent on the computer" do
    plugin_settings("FAKE_PROVIDER_AGENT" => nil)
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    look = Boxes.look(Gembani::Settings.new)
    assert look.active?, "switched on: Paneyard is given the wrapper, so no job's agent runs on the computer"
    assert_match(/does not offer agent boxes/, look.problem)
    assert_match(/cannot run jobs now.*fails with those words; it never runs on this computer instead/, Boxes.lines(look).first)
    assert_nil Boxes.working(look)
    assert_match(/never on the computer itself, and now: the plug-in program fake_provider does not offer agent boxes/, Boxes.jobs_unavailable(look))
    look.provider.shutdown

    env = { "HOME" => File.join(@sandbox, "home"), "PATH" => ENV["PATH"], "XDG_STATE_HOME" => File.join(@sandbox, "xdg") }
    paneyard = Gembani::OwnPaneyard.new(env: env, settings: Gembani::Settings.new)
    assert paneyard.environment(4000).key?("PANEYARD_PROCESS_AGENT"), "Paneyard is given the wrapper whatever the provider offers"
    assert_equal 70, run_wrapper("go").exitstatus
    assert_match(/does not offer agent boxes/, @stderr)
    assert_not File.exist?(@mark)

    plugin_settings("FAKE_PROVIDER_AGENT" => "why:a MicroVM has no streaming exec and its exec is cut at 40 seconds")
    look = Boxes.look(Gembani::Settings.new)
    assert look.active?
    assert_match(/Agent boxes: a MicroVM has no streaming exec and its exec is cut at 40 seconds\. This machine reports that it cannot run jobs now/, Boxes.lines(look).first, "in the program's own words")
    assert_equal "Agent boxes: the boxes this machine makes carry the owner `#{Boxes.owner}` (their records: #{Boxes.records_directory}).", Boxes.lines(look).last, "what to look for at the provider once this machine is taken away"
    assert_match(/\Aagent-\h{12}\z/, Boxes.owner)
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
    assert_match(/the fake provider does not answer: its account is out of droplets\. This machine reports that it cannot run jobs now, and a job's session that reaches it fails with those words; it never runs on this computer instead\./, Boxes.lines(look).first)
    assert_match(/and now: the fake provider does not answer: its account is out of droplets/, Boxes.jobs_unavailable(look))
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

  # ---- a job of several repositories, input files, the operator's secret, the job's other MCP servers, cancel, and what never happens

  test "a job of several repositories: a worktree of each goes in at its own path from its own bundle, the primary's environment is the image, and every one's commits and files come home" do
    job = File.join(@sandbox, "job")
    FileUtils.mkdir_p(job)
    git(@clone, "worktree", "add", "--quiet", "-b", "job-set", File.join(job, "sim"), "main")
    second = make_second_repository("two", File.join(job, "two"))
    [ File.join(job, "sim"), second ].each { |dir| git(dir, "config", "user.name", "t") && git(dir, "config", "user.email", "t@example.com") }
    # The repository's own environment is the image: the primary's factory.yml declares `agent`.
    File.write(File.join(@runtime, @run_id, "prompt.txt"), "Job directory `#{job}`\n\n- `two`: worktree `#{second}`\n- `sim` (primary): worktree `#{File.join(job, 'sim')}`\n")
    plan(
      { "gitinfo" => [ File.join(job, "sim"), File.join(job, "two") ], "to" => File.join(@scratch, "gitinfo.json") },
      { "write" => File.join(job, "sim", "from-sim.txt"), "text" => "sim\n" },
      { "write" => File.join(job, "two", "from-two.txt"), "text" => "two\n" },
      { "write" => File.join(job, "two", "out", "report.txt"), "text" => "in out/ of the second\n" },
      { "commit_in" => File.join(job, "two"), "message" => "second commit" },
      { "call" => "job_finished" },
      { "write" => File.join(job, "sim", "after-the-last-call.txt"), "text" => "written after job_finished\n" },
      { "write" => File.join(@scratch, "out", "late.txt"), "text" => "late\n" }
    )
    heads = { "sim" => git(File.join(job, "sim"), "rev-parse", "HEAD"), "two" => git(second, "rev-parse", "HEAD") }
    status = run_wrapper("go", dir: job)
    assert_equal 0, status.exitstatus, @stderr
    info = JSON.parse(File.read(File.join(@scratch, "gitinfo.json")))
    assert_equal heads["sim"], info[File.join(job, "sim")]["head"], "each repository is in the box at its own commit"
    assert_equal heads["two"], info[File.join(job, "two")]["head"]
    assert_equal "job-set", info[File.join(job, "sim")]["branch"], "and on its own branch"
    assert_equal [ "", "" ], info.values.map { |each| each["remote"] }, "with no remote"
    assert_equal "sim\n", File.read(File.join(job, "sim", "from-sim.txt"))
    assert_equal "two\n", File.read(File.join(job, "two", "from-two.txt"))
    assert_equal "in out/ of the second\n", File.read(File.join(job, "two", "out", "report.txt"))
    assert_equal "second commit", git(second, "log", "-1", "--format=%s"), "a commit made in one repository comes home to that one"
    assert_equal heads["sim"], git(File.join(job, "sim"), "rev-parse", "HEAD"), "and the other has none"
    assert_equal "written after job_finished\n", File.read(File.join(job, "sim", "after-the-last-call.txt")), "files written after the last message come home"
    assert_equal "late\n", File.read(File.join(@scratch, "out", "late.txt")), "so do those of the scratch folder"
    assert_match(/image: gembani's own \(sandbox\/agent\/Dockerfile\): sim's factory\.yml/, @stderr, "the image is the primary's (sim)")
    assert_match(/sim .*two /, @stderr[/work brought home[^\n]*/], "both are said")
    assert_not File.exist?(@mark)
  end

  test "an input directory the brief names is copied in at that path (checkouts without their .git), and nothing of it comes home" do
    inputs = File.join(@repos_root, "inputs", "run-12")
    FileUtils.mkdir_p([ File.join(inputs, "data"), File.join(inputs, "lab-abcdef123456", ".git") ])
    File.write(File.join(inputs, "data", "results.txt"), "the files of an earlier result\n")
    File.write(File.join(inputs, "lab-abcdef123456", "README.md"), "a checkout\n")
    File.write(File.join(inputs, "lab-abcdef123456", ".git", "HEAD"), "ref: nothing\n")
    File.write(File.join(@runtime, @run_id, "prompt.txt"), "The files are in #{inputs}/data.\n")
    File.write(File.join(@brief, "more.md"), "and the checkout in #{inputs}/lab-abcdef123456\n")
    plan(
      { "read" => File.join(inputs, "data", "results.txt"), "to" => File.join(@scratch, "got-results.txt") },
      { "read" => File.join(inputs, "lab-abcdef123456", ".git", "HEAD"), "to" => File.join(@scratch, "got-git.txt") },
      { "write" => File.join(inputs, "data", "changed-in-box.txt"), "text" => "x\n" }
    )
    assert_equal 0, run_wrapper("go").exitstatus, @stderr
    assert_equal "the files of an earlier result\n", File.read(File.join(@scratch, "got-results.txt")), "the file is in the box at the path the brief names"
    assert_equal "(no such file)", File.read(File.join(@scratch, "got-git.txt")), "a checkout's .git (borrowed objects) is not copied"
    assert_not File.exist?(File.join(inputs, "data", "changed-in-box.txt")), "inputs are read-only: nothing comes home"
    assert_match(/1 input directory/, @stderr)
  end

  test "the operator's secret is written into the box over the box's exec by the wrapper that holds it: never in an argument, a log, a record or the machine's files" do
    secret = "s3cret-value-of-the-operator"
    ENV["GEMBANI_STATE"] = File.join(@state, "machine.json") # the machine agent's own state directory, where the wrapper's record is
    plan({ "sleep" => 60 })
    pid = start_wrapper("go")
    wait_until("the wrapper's socket") { Dir[File.join(@state, "agent-boxes", "*.json")].any? { |file| JSON.parse(File.read(file))["socket"] } }
    destination = { "kind" => "workspace_file", "path" => ".env.secret" }
    paneyard = Object.new
    worktree = @worktree
    paneyard.define_singleton_method(:get_run) { |_id, workspace: nil| { "worktree" => worktree } }
    secrets = Role::OperatorSecrets.new(paneyard: paneyard, boxes: true)
    checked = secrets.check(destination, run_id: @run_id, run: @run_id, workspace: "w")
    assert_equal File.join(File.realpath(@worktree), ".env.secret"), checked["path"]
    assert_raises(Role::OperatorSecrets::Refused) { secrets.check({ "kind" => "container_file", "container" => "c", "path" => "/x" }, run_id: @run_id, run: @run_id, workspace: "w") }
    secrets.deliver(checked, secret, run_id: @run_id, run: @run_id, workspace: "w")
    box = Dir[File.join(@root, "containers", "*", "root")].first
    inside = File.join(box, checked["path"])
    assert_equal secret, File.read(inside), "the file is in the box, at the path asked for"
    assert_equal "0600", format("%04o", File.stat(inside).mode & 0o7777)
    assert_not File.exist?(checked["path"]), "and not on the machine"
    assert_raises(Role::OperatorSecrets::Failed) { secrets.deliver({ "kind" => "workspace_file", "path" => "/etc/elsewhere" }, secret, run_id: @run_id, run: @run_id, workspace: "w") }
    Process.kill("TERM", pid)
    Process.wait(pid)
    wait_until("the box to go") { Dir[File.join(@root, "containers", "*")].empty? }
    [ File.join(@root, "docker.log"), File.join(@sandbox, "wrapper.err"), File.join(@sandbox, "wrapper.out"), *Dir[File.join(@state, "**/*")].select { |file| File.file?(file) } ].each do |file|
      assert_not File.binread(file).include?(secret), "#{file} has the secret"
    end
    assert_raises(Role::OperatorSecrets::Failed) { secrets.deliver(checked, secret, run_id: @run_id, run: @run_id, workspace: "w") }
  ensure
    ENV.delete("GEMBANI_STATE")
  end

  test "every other MCP server of the job's config that is a command of the machine is carried the way request_operator is; one that is not is left out and said, to the log and to the agent" do
    @more_servers = { "gembani" => { "command" => RbConfig.ruby, "args" => [ File.join(@sandbox, "echo_mcp.rb") ], "env" => { "MARK" => "gembani's own mcp" } },
                      "remote" => { "type" => "http", "url" => "https://example.com/mcp" } }
    write_mcp_config
    plan({ "mcp" => "gembani", "text" => "hello gembani mcp" }, { "operator" => "hello operator" })
    assert_equal 0, run_wrapper("go").exitstatus, @stderr
    events = @stdout.lines.map { |line| JSON.parse(line) }
    assert_equal "gembani's own mcp", JSON.parse(events.find { |event| event["type"] == "mcp" }["answered"])["mark"], "the command ran on the machine, with its own environment"
    assert JSON.parse(events.find { |event| event["type"] == "operator" }["answered"])["mark"]
    assert_match(/not in the box: MCP server remote/, @stderr)
    told = events.find { |event| event["subtype"] == "init" }["argv"]
    said = told[told.index("--append-system-prompt") + 1]
    assert_match(/no `gh` here and no GitHub login or token/, said, "the agent is told what a box lacks")
    assert_match(/MCP servers not available here: remote/, said)
    assert_match(/earlier conversation/, said)
  end

  test "a reopened session starts without its earlier conversation: --resume is left out, and the log says so" do
    plan({ "write" => "x.txt", "text" => "x\n" })
    arguments = [ "-p", "--output-format", "stream-json", "--input-format", "stream-json", "--mcp-config", @mcp, "--resume", "abc-123" ]
    assert_equal 0, run_wrapper("go", arguments: arguments).exitstatus, @stderr
    argv = @stdout.lines.map { |line| JSON.parse(line) }.find { |event| event["subtype"] == "init" }["argv"]
    assert_not_includes argv, "--resume"
    assert_match(/a reopened session starts without its earlier conversation/, @stderr)
  end

  test "cancel: the session's process group is signalled (TERM), nothing is brought home, the box is removed and no record is left" do
    plugin_settings
    plan({ "sleep" => 60 })
    pid = start_wrapper("go")
    wait_until("the agent to run") { agent_requests.count { |request| request["op"] == "exec" } > 8 }
    assert_equal 1, Dir[File.join(@root, "containers", "*")].size
    Process.kill("TERM", pid)
    Process.wait(pid)
    wait_until("the provider to be asked to remove it", timeout: 20) { agent_requests.any? { |request| request["op"] == "remove" } }
    wait_until("the box to go") { Dir[File.join(@root, "containers", "*")].empty? }
    wait_until("the record to go") { Dir[File.join(@state, "agent-boxes", "*.json")].empty? }
    assert_not File.exist?(@mark)
  end

  test "gembani never asks a provider to keep, reserve or check a box for an agent" do
    plugin_settings
    plan({ "write" => "x.txt", "text" => "x\n" }, { "call" => "job_finished" })
    assert_equal 0, run_wrapper("go").exitstatus, @stderr
    wait_until("the box to go") { Dir[File.join(@root, "containers", "*")].empty? }
    asked = File.readlines(File.join(@plugin_root, "requests.log")).map(&:strip)
    assert_includes asked, "make"
    assert_empty asked & %w[keep reserve reusable prepare], "no keep, no reservation, no reuse"
    assert_equal false, agent_requests.find { |request| request["op"] == "make" }["reserved"]
  end

  test "the owner of the agents' boxes follows the instance: two instances on one computer never sweep each other's" do
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    owners = [ nil, "alpha", "beta" ].map do |name|
      name ? ENV["GEMBANI_INSTANCE"] = name : ENV.delete("GEMBANI_INSTANCE")
      Boxes.owner
    end
    assert_equal 3, owners.uniq.size, "the unnamed instance and two named ones each have their own"
    assert owners.all? { |owner| owner.start_with?("agent-") }
    assert_not_equal Role.box_owner(File.expand_path(Role::Checks::DIRECTORY), nil), owners.first, "and none is the checks' owner (the sweep of checks never takes an agent's box)"
    alpha, beta = owners[1], owners[2]
    FileUtils.mkdir_p(File.join(@root, "containers"))
    { "alpha-box" => alpha, "beta-box" => beta }.each do |name, owner|
      FileUtils.mkdir_p(File.join(@root, "containers", name, "root"))
      File.write(File.join(@root, "containers", name, "labels"), "#{Role::Environments::Docker::LABEL}=#{owner}")
    end
    ENV["GEMBANI_INSTANCE"] = "alpha"
    write_settings("GEMBANI_AGENT_BOXES" => "docker", "GEMBANI_CLAUDE_TOKEN" => TOKEN)
    ENV["FAKE_BOX_ROOT"] = @root
    look = Boxes.look(Gembani::Settings.new)
    Boxes::Tidy.new(look: look, say: ->(_) {}, every: 0).tidy
    assert_equal [ "beta-box" ], Dir.children(File.join(@root, "containers")), "instance alpha's tidy took its own and left beta's"
    assert_match(/instance|alpha/, Boxes.records_directory, "and the records are in the instance's own state directory")
  ensure
    %w[GEMBANI_INSTANCE GEMBANI_ENV FAKE_BOX_ROOT].each { |name| ENV.delete(name) }
  end

  test "the capabilities say `agent_boxes: { provider }` while it works, and `jobs_unavailable` with the words while it does not; never both" do
    working = Role::Capabilities.discover(paneyard: Object.new.tap { |each| each.define_singleton_method(:call) { |*| raise Role::Paneyard::Unreachable, "no" } }, bundled: "abc", agent_boxes: "docker")
    assert_equal({ "provider" => "docker" }, working["agent_boxes"])
    assert_nil working["jobs_unavailable"]
    assert working["environment_status"], "the status of the agents' boxes is told beside it"
    stuck = Role::Capabilities.discover(paneyard: Object.new.tap { |each| each.define_singleton_method(:call) { |*| raise Role::Paneyard::Unreachable, "no" } }, bundled: "abc", agent_boxes: nil, jobs_unavailable: "it cannot")
    assert_nil stuck["agent_boxes"]
    assert_equal "it cannot", stuck["jobs_unavailable"]
  end

  test "the status of the machine lists the agents' boxes (for: agent), from the records of wrappers that live, over what the provider says" do
    plugin_settings("FAKE_PROVIDER_STATUS" => JSON.generate("boxes" => [ { "id" => "elsewhere-1", "state" => "running", "cpus" => 2 } ], "capacity" => { "cpus" => { "in_use" => 2, "limit" => 10, "source" => "live" } }))
    ENV["GEMBANI_ENV"] = @settings_file
    ENV["GEMBANI_STATE"] = File.join(@state, "machine.json")
    ENV["PATH"] = [ @bin, ENV["PATH"] ].join(File::PATH_SEPARATOR)
    look = Boxes.look(Gembani::Settings.new)
    records = Boxes::Records.new(Boxes.records_directory)
    path = records.create(pid: Process.pid, kind: "plugin", "run" => "run-9", "name" => "agent")
    records.update(path, "id" => "fake-agent-1", "provider" => "fake", "ready_seconds" => 1.5)
    gone = records.create(pid: 999_999_999, kind: "plugin")
    records.update(gone, "id" => "dead-one")
    report = Boxes::StatusReading.new(nil, Role::Environments::Reading.new(Boxes::StatusSource.new(look)))
    reading = nil
    wait_until("the reading") { (reading = report.call) || (sleep(0.1) && false) }
    assert_equal "fake", reading["provider"]
    mine = reading["boxes"].find { |box| box["id"] == "fake-agent-1" }
    assert_equal "agent", mine["for"]
    assert_equal "running", mine["state"]
    assert_equal "agent", mine["environment"]
    assert_nil reading["boxes"].find { |box| box["id"] == "dead-one" }, "a wrapper that is gone holds no box"
    assert reading["boxes"].find { |box| box["id"] == "elsewhere-1" }, "the provider's own list is there too"
    assert_equal 10, reading.dig("capacity", "cpus", "limit")
    assert_equal({ "name" => "agent", "provider" => "fake", "box" => "fake-agent-1", "ready_seconds" => 1.5 }, Boxes.environment_of("run-9"), "where a run's agent ran, for the job's event")
    assert_nil Boxes.environment_of("run-10")
    look.provider.shutdown
  ensure
    %w[GEMBANI_ENV GEMBANI_STATE FAKE_PROVIDER_ROOT FAKE_PROVIDER_STATUS].each { |name| ENV.delete(name) }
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

  # A second repository of a job (origin, a clone and a worktree of it on a branch of its own); returns the worktree.
  def make_second_repository(name, worktree)
    remote = File.join(@sandbox, "github", "#{name}.git")
    clone = File.join(@sandbox, "repos", name)
    git(@sandbox, "init", "--quiet", "--bare", "--initial-branch=main", remote)
    git(@sandbox, "clone", "--quiet", remote, clone)
    git(clone, "checkout", "--quiet", "-b", "main")
    File.write(File.join(clone, "README.md"), "#{name}\n")
    git(clone, "add", "-A")
    git(clone, "commit", "--quiet", "-m", "first of #{name}")
    git(clone, "push", "--quiet", "origin", "main")
    git(clone, "worktree", "add", "--quiet", "-b", "job-set", worktree, "main")
    worktree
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
    }.merge(@more_servers.to_h)))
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
    if box && File.directory?(File.join(box, @worktree, ".git"))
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
      "GEMBANI_REPOS" => @repos_root,
      "FAKE_BOX_ROOT" => @root, "FAKE_BOX_PATH" => [ @claude_dir, File.join(ruby_prefix, "bin") ].join(":"), "FAKE_BOX_BINDS" => [ ruby_prefix, @claude_dir ].join(":") }.merge(extra)
  end

  def start_wrapper(prompt, arguments: nil, env: {}, dir: @worktree)
    arguments ||= [ "-p", "--output-format", "stream-json", "--input-format", "stream-json", "--mcp-config", @mcp ]
    @stdin_read, stdin_write = IO.pipe
    stdin_write.puts(prompt)
    stdin_write.close
    @out_file = File.join(@sandbox, "wrapper.out")
    @err_file = File.join(@sandbox, "wrapper.err")
    pid = Process.spawn(wrapper_environment(env), RbConfig.ruby, PROGRAM, "agent-box", *arguments, chdir: dir, in: @stdin_read, out: @out_file, err: @err_file, unsetenv_others: true)
    @stdin_read.close
    (@waiting ||= []) << pid
    pid
  end

  def run_wrapper(prompt, arguments: nil, env: {}, dir: @worktree)
    pid = start_wrapper(prompt, arguments: arguments, env: env, dir: dir)
    _, status = Timeout.timeout(120) { Process.wait2(pid) }
    @stdout = File.read(@out_file)
    @stderr = File.read(@err_file)
    status
  end
end
