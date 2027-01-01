require_relative "../test_helper"
require_relative "../support/fake_paneyard"
require_relative "../support/machine_fakes"

# `gembani work` brings its own Paneyard: the pinned commit installed under gembani's own
# directory (its runtime by the checkout's own script/install_plugin_runtime), started
# with state, port and job slots of its own and no herdr, beside the machine agent, each
# started again when it ends; `status` says which version runs and whether it answers;
# `update` moves gembani and its Paneyard together. The program runs for real, its machine
# agent (`gembani machine`) too; the Paneyard it installs is a fake (a git repository whose
# install script links this Ruby and whose bin/production answers /up and records the MCP
# calls it gets). Factory is FakeFactory, and so is the operator's own Paneyard.
class GembaniPaneyardTest < ClientTest
  include FakePaneyardOrigin

  def setup
    @live = FakeFactory.new
    @live.token = "fm_ubuntu_mac"
    @live.machine = "ubuntu-mac"
    @live.oldest = "2.0"
    @live.client = File.read(PROGRAM) # what the server serves, until a test says another
    @live.skill = "---\nname: gembani\ndescription: Use when working with Factory.\n---\n"
    @calls = []
    @paneyard = FakeServer.new { |method, path, _, body| (@calls << body if method == "POST" && path.start_with?("/mcp/admin")); [ 200, "ok" ] }
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    @client = File.join(@sandbox, "bin", "gembani")
    FileUtils.mkdir_p([ File.dirname(@file), File.dirname(@client) ])
    @token = "fm_ubuntu_mac"
    File.write(@file, "GEMBANI_URL=#{@live.url}\nGEMBANI_TOKEN=#{@token}\n")
    @origin = File.join(@sandbox, "paneyard-origin")
    @first = paneyard_commit("one")
    @state = File.join(@home, ".local/state/gembani/paneyard")
    @versions = File.join(@home, ".local/share/gembani/paneyard/versions")
    # The operator's own Paneyard, as the herdr plugin keeps it: never read or touched but for its url.
    @plugin_state = File.join(@home, ".local/state/herdr/plugins/paneyard")
    FileUtils.mkdir_p(@plugin_state)
    File.write(File.join(@plugin_state, "url"), "#{@paneyard.url}\n")
    @client_env = { "HOME" => @home, "GEMBANI_ENV" => @file, "PANEYARD_URL" => nil, "XDG_STATE_HOME" => nil, "XDG_CONFIG_HOME" => nil,
                     "GEMBANI_PANEYARD_ORIGIN" => @origin, "GEMBANI_PANEYARD_SLOTS" => "3",
                     "GEMBANI_PANEYARD_START_SECONDS" => "30", "CLAUDE_CONFIG_DIR" => nil, "CODEX_HOME" => nil }
    %w[URL TOKEN LAB ENV PANEYARD].each { |name| @client_env["FACTORY_#{name}"] = nil }
    @machine_pid = File.join(@home, ".local/state/factory/machine.pid")
    pin(@client, @first)
  end

  def teardown
    stop_work if @work
    @live.stop
    @paneyard.stop
  end

  test "work starts gembani's own pinned Paneyard with its own state, port, slots and no herdr, beside the agent, and starts each again when it ends" do
    plugin_before = Dir.glob("**/*", File::FNM_DOTMATCH, base: @plugin_state).sort
    assert_match "Paneyard: gembani's own, version #{@first[0, 12]}", client("status"), "a machine with a Paneyard of its own gets gembani's by default"
    assert_empty @calls, "and does not read the machine's own"
    assert_match "this machine's own at #{@paneyard.url}, chosen with `gembani work --own-paneyard` (not gembani's)", client("status", "GEMBANI_PANEYARD" => "own"), "its own only when chosen"
    assert_includes @calls.map { |body| JSON.parse(body).dig("params", "name") }, "list_workspaces", "status reads the Paneyard the machine uses"
    @calls.clear

    start_work
    wait_for(/Paneyard #{@first[0, 12]} answers at (\S+) \(3 job slots, process backend\)/)
    assert_match "Installing Paneyard #{@first[0, 12]} (nicholasjstock/paneyard) in #{File.join(@versions, @first)}", said
    assert_no_match "GEMBANI_PANEYARD", File.read(@file), "no choice was made"
    url = said[/answers at (\S+)/, 1]
    running = JSON.parse(File.read(File.join(@state, "running.json")))
    assert_equal [ @first, url ], running.values_at("commit", "url")

    environment = JSON.parse(File.read(File.join(@state, "storage", "env.json")))
    assert_equal File.join(@state, "storage"), environment["PANEYARD_STORAGE_DIR"]
    assert_equal File.join(@state, "run_sessions"), environment["PANEYARD_RUNTIME_DIR"]
    assert_equal File.join(@state, "no-herdr.sock"), environment["HERDR_SOCKET_PATH"], "never the operator's herdr"
    assert_equal [ "3", "production", "127.0.0.1" ], environment.values_at("PANEYARD_MAX_CONCURRENT_RUNS", "RAILS_ENV", "BINDING")
    assert_equal url, "http://127.0.0.1:#{environment['PORT']}"
    assert_empty environment.keys.grep(/\AHERDR_PLUGIN_|\ABUNDLE_/)
    assert_equal 128, environment["SECRET_KEY_BASE"].size
    extra = File.join(@state, "extra_mcp_servers.json")
    assert_equal extra, environment["PANEYARD_EXTRA_MCP_SERVERS"], "Paneyard is told the file of extra MCP servers for its jobs' agents"
    assert_equal({ "mcpServers" => { "request_operator" => {
      "command" => File.realpath(@client), "args" => [ "operator-mcp" ],
      "env" => { "GEMBANI_OPERATOR_DIR" => File.join(@home, ".local/state/factory/operator") }, "timeout" => 14_400_000
    }, "lab_tools" => {
      "command" => File.realpath(@client), "args" => [ "mcp", "--job" ],
      "env" => { "GEMBANI_ENV" => @file }, "timeout" => 600_000
    } } }, JSON.parse(File.read(extra)))
    assert_equal "600", format("%o", File.stat(File.join(@state, "secret_key_base")).mode & 0o777)
    assert_includes mcp_calls, [ "update_settings", { "defaultBackend" => "process" } ]

    machine = wait_for_agent
    wait_for(/machine: serving #{Regexp.escape(@live.url)}; Paneyard at #{Regexp.escape(url)}/)
    wait_for(/machine: jobs go to gembani's own Paneyard #{@first[0, 12]} \(process backend\); runs queued before it are followed in #{Regexp.escape(@paneyard.url)}/)
    if (agent = machine_environment(machine))
      assert_equal [ url, @first, File.join(@home, ".local/share/gembani/paneyard/workspaces"), @paneyard.url, @token, @live.url ],
        agent.values_at("PANEYARD_URL", "GEMBANI_PANEYARD_BUNDLED", "GEMBANI_PANEYARD_WORKSPACES", "GEMBANI_PANEYARD_BEFORE", "GEMBANI_TOKEN", "GEMBANI_URL")
    end

    status = client("status")
    assert_match "Paneyard: gembani's own, version #{@first[0, 12]} (nicholasjstock/paneyard): installed in #{File.join(@versions, @first)}.", status
    assert_match "It runs #{@first[0, 12]} at #{url}, started", status
    assert_match "it answers.", status
    assert_match "Its state: #{@state} (separate from any other Paneyard here); 3 job slots, process backend.", status
    # The machine's load and memory are read live and move between two calls (the agent runs beside them now).
    live = ->(said) { said.sub(/^Machine: .*$/, "Machine: (read live)") }
    assert_match(/^Machine: /, status)
    assert_equal live.(status), live.(client("doctor"))
    assert_includes mcp_calls.map(&:first), "list_workspaces", "status reads gembani's own Paneyard, the one jobs go to"

    # Paneyard dies: started again, on the same port, while the agent goes on.
    Process.kill("KILL", running["pid"])
    wait_for(/Paneyard #{@first[0, 12]} ended \(signal 9\): starting it again in 2 seconds\./)
    wait_for(/(?:answers at #{Regexp.escape(url)}[\s\S]*){2}/)
    assert_not_equal running["pid"], JSON.parse(File.read(File.join(@state, "running.json")))["pid"]
    assert_equal machine, File.read(@machine_pid).to_i, "the agent was not started again"

    # The agent dies: started again, pointed at the same Paneyard.
    Process.kill("KILL", machine)
    wait_for(/The machine agent ended \(signal 9\): starting it again in 2 seconds\./)
    again = wait_for_agent(not_equal: machine)
    wait_for(/(?:machine: serving \S+; Paneyard at #{Regexp.escape(url)}[\s\S]*){2}/)

    # Stopped: both end, the agent first.
    paneyard = JSON.parse(File.read(File.join(@state, "running.json")))["pid"]
    Process.kill("TERM", @work.pid)
    assert @work.value.success?, said
    assert_match "Stopping: the machine agent, then Paneyard #{@first[0, 12]}", said
    assert_raises(Errno::ESRCH) { Process.kill(0, -paneyard) }
    assert_raises(Errno::ESRCH) { Process.kill(0, again) }
    assert_not File.exist?(@machine_pid), "no agent runs: its pid file is gone"
    @work = nil
    assert_equal plugin_before, Dir.glob("**/*", File::FNM_DOTMATCH, base: @plugin_state).sort, "the operator's Paneyard's state is not touched"
    assert_equal "#{@paneyard.url}\n", File.read(File.join(@plugin_state, "url"))
    assert_empty @calls, "nor is the operator's Paneyard called"

    # Started again: installed already, and the same port.
    start_work
    wait_for(/answers at #{Regexp.escape(url)}/)
    assert_no_match "Installing", said

    assert_match "From now on `gembani work` runs gembani's own Paneyard", client("work", "--bundled", "--prepare"), "--bundled is still accepted"
    assert_match "GEMBANI_PANEYARD=bundled", File.read(@file), "and keeps the choice"
    assert_match "From now on `gembani work` sends jobs to this machine's own Paneyard", client("work", "--own-paneyard", "--prepare")
    assert_match "GEMBANI_PANEYARD=own", File.read(@file)
  end

  test "status says when the Paneyard running is not the pinned one, or does not answer; a crash as it starts is tried again" do
    File.write(@file, "GEMBANI_PANEYARD=bundled\n", mode: "a")
    assert_match "not installed yet (`gembani work` installs it)", client("status")
    assert_match "It has not been started here yet", client("status")
    said = client("work", "--prepare")
    assert_match "Paneyard #{@first[0, 12]} is installed.", said
    assert_match "Paneyard #{@first[0, 12]} is installed.", client("work", "--prepare")
    assert_no_match "Installing", client("work", "--prepare"), "installed once"

    FileUtils.mkdir_p(File.join(@state, "storage"))
    File.write(File.join(@state, "running.json"), JSON.generate("commit" => "b" * 40, "pid" => 1, "url" => "http://127.0.0.1:9", "started_at" => "2026-12-13T09:00:00Z"))
    status = client("status")
    assert_match "It runs bbbbbbbbbbbb at http://127.0.0.1:9, started 2026-12-13T09:00:00Z: it does not answer (is `gembani work` running?). " \
      "That is not the version this gembani works with: start `gembani work` again.", status

    File.write(File.join(@state, "storage", "crash"), "")
    start_work
    wait_for(/Paneyard #{@first[0, 12]} ended as it started \(exit 3\); its log: #{Regexp.escape(File.join(@state, 'log', 'paneyard.log'))}/)
    assert_not File.exist?(@machine_pid), "the agent waits for its Paneyard"
    File.delete(File.join(@state, "storage", "crash"))
    wait_for(/answers at/)
    wait_for_agent
  end

  test "a machine with no timezone data is told so by work, status and doctor, and no Paneyard is installed or started" do
    bare = { "GEMBANI_ZONEINFO" => File.join(@sandbox, "no-zoneinfo") }
    how = "this machine has no timezone data (/usr/share/zoneinfo): `sudo apt install tzdata`"
    said = client("work", success: false, **bare.transform_keys(&:to_sym))
    assert_match "This machine does not run jobs: it needs", said
    assert_match "tzdata: gembani's own Paneyard does not start without it, and #{how}", said
    assert_not File.exist?(@versions)
    %w[status doctor].each do |command|
      said = client(command, **bare.transform_keys(&:to_sym))
      assert_match "It cannot run jobs: tzdata missing", said
      assert_match "It cannot start here: #{how}", said
    end
    assert_no_match "tzdata", client("status")
  end

  test "a Paneyard that ends as it starts is told with the line of its log that says why" do
    FileUtils.mkdir_p(File.join(@state, "storage"))
    File.write(File.join(@state, "storage", "crash"), <<~LOG)
      bin/rails aborted!
      TZInfo::DataSourceNotFound: tzinfo-data is not present. (TZInfo::DataSourceNotFound)
      /gems/tzinfo/data_source.rb:159:in `create_default_data_source'
      Tasks: TOP => db:prepare
      (See full trace by running task with --trace)
    LOG
    start_work
    wait_for(/ended as it started \(exit 3\); its log: \S+\n\s+The last error there: TZInfo::DataSourceNotFound: tzinfo-data is not present\. \(TZInfo::DataSourceNotFound\)/)
  end

  test "a failed install leaves nothing that counts as installed; the pin is the commit, checked" do
    File.write(@file, "GEMBANI_PANEYARD=bundled\n", mode: "a")
    pin(@client, "c" * 40)
    said = client("work", "--prepare", success: false)
    assert_match "installing Paneyard cccccccccccc failed at `git -C #{File.join(@versions, 'c' * 40)}`", said
    assert_not File.exist?(File.join(@versions, "c" * 40))
  end

  test "update moves gembani and its Paneyard together, and starts the service again" do
    File.write(@file, "GEMBANI_PANEYARD=bundled\n", mode: "a")
    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "2.3"'))
    client("work", "--prepare")
    second = paneyard_commit("two")
    served = File.join(@sandbox, "served", "gembani")
    FileUtils.mkdir_p(File.dirname(served))
    pin(served, second)
    unit = File.join(@home, ".config/systemd/user/gembani-work.service")
    FileUtils.mkdir_p(File.dirname(unit))
    File.write(unit, "# Written by `gembani work --install`\n")
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    calls = File.join(@sandbox, "systemctl-calls")
    File.write(File.join(tools, "systemctl"), "#!/bin/sh\necho \"$*\" >> #{calls}\n", perm: 0o755)

    @live.client = File.read(served)
    said = client("update", "PATH" => "#{tools}:#{ENV['PATH']}")
    assert_match "Updated gembani from 2.3 to #{Gembani::VERSION}", said
    assert_match "Installing Paneyard #{second[0, 12]}", said
    assert_match "Started `gembani work` again (#{unit}): it runs gembani #{Gembani::VERSION} and its Paneyard now. Agent sessions already running go on.", said
    assert_equal [ "--user restart gembani-work.service" ], File.readlines(calls, chomp: true)
    assert File.file?(File.join(@versions, second, ".paneyard/gembani-installed"))
    assert_match "PANEYARD_COMMIT = \"#{second}\"", File.read(@client)
    assert_match "Also installed, no longer used: #{File.join(@versions, @first)}", client("status")
  end

  test "update does not restart a Paneyard that has a job queued or running, and does once none is" do
    File.write(@file, "GEMBANI_PANEYARD=bundled\n", mode: "a")
    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "2.3"'))
    @live.client = File.read(@client) # until `update` below, the server serves the version that runs: `work` does not move by itself here
    start_work
    wait_for(/Paneyard #{@first[0, 12]} answers/)
    storage = File.join(@state, "storage")
    running_at = JSON.parse(File.read(File.join(@state, "running.json")))["pid"]
    File.write(File.join(storage, "list_runs.json"), JSON.generate("capacity" => { "limit" => 3, "in_flight" => 1 }, "runs" => [ { "runId" => "run-1", "status" => "running" } ]))
    second = paneyard_commit("two")
    served = File.join(@sandbox, "served", "gembani")
    FileUtils.mkdir_p(File.dirname(served))
    pin(served, second)
    unit = File.join(@home, ".config/systemd/user/gembani-work.service")
    FileUtils.mkdir_p(File.dirname(unit))
    File.write(unit, "# Written by `gembani work --install`\n")
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    calls = File.join(@sandbox, "systemctl-calls")
    File.write(File.join(tools, "systemctl"), "#!/bin/sh\necho \"$*\" >> #{calls}\n", perm: 0o755)
    @live.client = File.read(served)

    said = client("update", "PATH" => "#{tools}:#{ENV['PATH']}")
    assert_match "Updated gembani from 2.3 to #{Gembani::VERSION}", said
    assert_match "Installing Paneyard #{second[0, 12]}", said, "the new one is installed all the same"
    assert_match "1 job queued or running in the Paneyard that runs now (#{@first[0, 12]}): it is not restarted", said
    assert_no_match "Started `gembani work` again", said
    assert_not File.exist?(calls), "the service was not restarted"
    assert_equal running_at, JSON.parse(File.read(File.join(@state, "running.json")))["pid"], "the Paneyard with the job was left as it is"
    assert_equal 1, Process.kill(0, -running_at), "its process group is alive"

    File.write(File.join(storage, "list_runs.json"), JSON.generate("capacity" => { "limit" => 3, "in_flight" => 0 }, "runs" => []))
    said = client("update", "PATH" => "#{tools}:#{ENV['PATH']}")
    assert_match "Started `gembani work` again (#{unit})", said
    assert_equal [ "--user restart gembani-work.service" ], File.readlines(calls, chomp: true)
  end

  test "the pin is a full commit of nicholasjstock/paneyard, and a machine that runs no jobs is not moved by update" do
    pinned = File.read(PROGRAM)[/^\s*PANEYARD_COMMIT = "([^"]+)"/, 1]
    assert_match(/\A\h{40}\z/, pinned)
    assert_match 'PANEYARD_REPOSITORY = "nicholasjstock/paneyard"', File.read(PROGRAM)

    # No Paneyard of gembani's installed here: update replaces only the program, and installs nothing.
    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "2.3"'))
    said = client("update")
    assert_match "Updated gembani from 2.3", said
    assert_no_match "Paneyard", said
    assert_not File.exist?(@versions)
  end

  private

  def said = @said.dup


  # What a test left running: gembani, its Paneyard's process group and the stand-in agent.
  def stop_work
    pids = [ @work.pid ]
    running = File.join(@state, "running.json")
    pids << -JSON.parse(File.read(running))["pid"] if File.file?(running)
    pids << File.read(@machine_pid).to_i if File.file?(@machine_pid)
    pids.each do |pid|
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil
    end
    @work.join(5)
  end

  def client(*arguments, success: true, **environment)
    out, status = Open3.capture2e(@client_env.merge(environment.transform_keys(&:to_s)), "ruby", @client, *arguments)
    assert_equal success, status.success?, out
    out
  end

  def start_work(*arguments)
    @said = +""
    input, output, @work = Open3.popen2e(@client_env, "ruby", @client, "work", *arguments)
    input.close
    Thread.new { output.each_line { |line| @said << line } }
  end

  def wait_for(pattern, seconds: 30)
    deadline = Time.now + seconds
    until (found = @said.match(pattern))
      flunk "never said #{pattern.inspect}:\n#{@said}" if Time.now > deadline || (@work && !@work.alive? && !@said.match(pattern))
      sleep 0.1
    end
    found
  end

  # The machine agent `work` runs now, once its pid file names a live one (not `not_equal`).
  def wait_for_agent(not_equal: nil, seconds: 30)
    deadline = Time.now + seconds
    loop do
      found = File.file?(@machine_pid) ? File.read(@machine_pid).to_i : 0
      begin
        return found if found.positive? && found != not_equal && Process.kill(0, found)
      rescue Errno::ESRCH
        nil
      end
      flunk "the agent never started:\n#{@said}" if Time.now > deadline

      sleep 0.1
    end
  end

  # Its environment, where the system shows it (Linux's /proc); nil elsewhere.
  def machine_environment(pid)
    file = "/proc/#{pid}/environ"
    return unless File.readable?(file)

    File.binread(file).split("\0").to_h { |line| line.split("=", 2) }
  end

  def mcp_calls
    File.readlines(File.join(@state, "storage", "calls.jsonl")).map { |line| JSON.parse(line) }
  end

  test "the pinned Paneyard is one that takes queue_run's sessionTools and extraMcpServers, not the one before (b65eb7db, which only had PANEYARD_EXTRA_MCP_SERVERS)" do
    pinned = File.read(PROGRAM)[/^\s*PANEYARD_COMMIT = "([^"]+)"/, 1]
    assert_match(/\A\h{40}\z/, pinned)
    refute_equal "b65eb7dbb8507bb77d63974e7491fee105379681", pinned, "every job asks for sessionTools report and extraMcpServers [request_operator]; an older Paneyard would ignore both arguments"
  end
end
