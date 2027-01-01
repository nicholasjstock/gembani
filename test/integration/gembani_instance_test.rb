require_relative "../test_helper"
require_relative "../support/machine_fakes"
require_relative "../support/fake_paneyard"

# A named instance (GEMBANI_INSTANCE, or --instance NAME): two `gembani work` on one computer and one HOME share nothing
# but the program, the launcher, Paneyard's versions and runtimes, the skill and commands.yml. The unnamed instance keeps
# exactly the paths, names and ports it always had.
class GembaniInstanceTest < ClientTest
  include FakePaneyardOrigin

  RUN = "run-20261215-120000-0ld1"

  def setup
    @home = File.join(@sandbox, "home")
    @client = File.join(@sandbox, "bin", "gembani")
    FileUtils.mkdir_p(File.dirname(@client))
    @origin = File.join(@sandbox, "paneyard-origin")
    @commit = paneyard_commit("one")
    pin(@client, @commit)
    @servers = {}
    @works = []
    @env = { "HOME" => @home, "GEMBANI_PANEYARD_ORIGIN" => @origin, "GEMBANI_PANEYARD_START_SECONDS" => "30",
             "PANEYARD_URL" => nil, "XDG_STATE_HOME" => nil, "XDG_CONFIG_HOME" => nil, "CLAUDE_CONFIG_DIR" => nil, "CODEX_HOME" => nil, "RUBYOPT" => nil }
  end

  def teardown
    @works.each { |work| stop(work) }
    @servers.each_value(&:stop)
  end

  # Where each instance keeps what, as a person finds it: the unnamed one as it always was.
  test "the unnamed instance keeps exactly today's paths, names and ports; a named one has its own beside them" do
    home = @home
    plain = {
      settings: "#{home}/.config/gembani/machine.env", state: "#{home}/.local/state/factory", paneyard_state: "#{home}/.local/state/gembani/paneyard",
      workspaces: "#{home}/.local/share/gembani/paneyard/workspaces", versions: "#{home}/.local/share/gembani/paneyard/versions",
      unit: "#{home}/.config/systemd/user/gembani-work.service", log: "#{home}/Library/Logs/gembani-work.log",
      launchd: "#{home}/Library/LaunchAgents/com.gembani.work.plist", repos: "#{home}/.local/share/factory/repos", checks: "#{home}/.local/state/factory/checks",
      operator: "#{home}/.local/state/factory/operator", previews: "#{home}/.local/share/gembani/previews", checkouts: "#{home}/.local/share/gembani/checkouts",
      trials: "#{home}/.local/share/gembani/trials", source: "#{home}/.local/share/gembani/source", commands: "#{home}/.config/factory/commands.yml"
    }
    assert_equal plain, places(nil)

    named = places("box")
    assert_equal({
      settings: "#{home}/.config/gembani-box/machine.env", state: "#{home}/.local/state/factory-box", paneyard_state: "#{home}/.local/state/gembani-box/paneyard",
      workspaces: "#{home}/.local/share/gembani-box/paneyard/workspaces", versions: plain[:versions],
      unit: "#{home}/.config/systemd/user/gembani-work-box.service", log: "#{home}/Library/Logs/gembani-work-box.log",
      launchd: "#{home}/Library/LaunchAgents/com.gembani.work.box.plist", repos: "#{home}/.local/share/factory-box/repos",
      checks: "#{home}/.local/state/factory-box/checks", operator: "#{home}/.local/state/factory-box/operator", previews: "#{home}/.local/share/gembani-box/previews",
      checkouts: "#{home}/.local/share/gembani-box/checkouts", trials: "#{home}/.local/share/gembani-box/trials", source: "#{home}/.local/share/gembani-box/source",
      commands: plain[:commands]
    }, named)
    assert_equal "gembani", Gembani.entry_name(nil)
    assert_equal "gembani-box", Gembani.entry_name("box")
    assert_equal "com.gembani.work", Gembani::Service::LABEL
  ensure
    ENV.delete("GEMBANI_INSTANCE")
  end

  test "docs/second-machine.md names the places, units and sentences the program has for an instance, every directory it removes is the instance's own, and it has no private name" do
    text = File.read(File.expand_path("../../docs/second-machine.md", __dir__))
    home = @home
    named = places("box")
    in_doc = ->(path) { path.sub(home, "~") }
    %i[settings unit launchd log repos workspaces].each { |place| assert_includes text, in_doc.call(named.fetch(place)), "the doc does not name the instance's #{place} as the program has it" }
    assert_includes text, "#{in_doc.call(named.fetch(:state))}/agent-boxes/"
    assert_includes text, "#{in_doc.call(named.fetch(:paneyard_state))}/"
    removed = text[/^rm -rf (.*?)^```/m, 1].scan(%r{~/[\w./-]+})
    assert_equal %w[~/.config/gembani-box ~/.local/share/factory-box ~/.local/share/gembani-box ~/.local/state/factory-box ~/.local/state/gembani-box], removed.sort
    plain = places(nil)
    removed.each do |directory|
      assert(named.values.any? { |path| in_doc.call(path).start_with?("#{directory}/") }, "#{directory} holds nothing of the instance")
      assert(plain.values.none? { |path| in_doc.call(path) == directory || in_doc.call(path).start_with?("#{directory}/") }, "#{directory} is the unnamed instance's too")
    end
    program = File.read(File.expand_path("../../bin/gembani", __dir__))
    [ "this machine does every fetch, push and PR write as before.", "This machine reports that it cannot run jobs now", "the boxes this machine makes carry the owner",
      "Other instances on this computer", "holds its lock (it runs)", "GEMBANI_AGENT_BOXES", "GEMBANI_CLAUDE_TOKEN", "GEMBANI_ENVIRONMENTS_PLUGIN", "GEMBANI_AGENT_BOXES_MAX_AGE",
      "PANEYARD_SLOTS", "DASHBOARD_PORT", "io.gembani.machine" ].each do |said|
      assert_includes text, said
      assert_includes program, said, "the doc quotes #{said.inspect}, which the program does not say"
    end
    %w[--install --uninstall logout login status update].each { |command| assert_match(/gembani --instance box (work )?#{command}|gembani #{command}/, text) }
    assert_includes text, "gembani #{Gembani::VERSION} or later"
    assert_no_match(/\bLab\b|gembani-cloud|DigitalOcean|droplet|MicroVM/i, text, "a public doc: no private name, and no one provider's")
    assert_includes File.read(File.expand_path("../../README.md", __dir__)), "(docs/second-machine.md)"
  ensure
    ENV.delete("GEMBANI_INSTANCE")
  end

  test "an explicit place still wins over the instance's" do
    ENV["GEMBANI_INSTANCE"] = "box"
    ENV["GEMBANI_STATE"] = File.join(@sandbox, "mine/machine.json")
    ENV["GEMBANI_ENV"] = File.join(@sandbox, "mine/machine.env")
    assert_equal File.join(@sandbox, "mine/machine.env"), Gembani::Settings.new.file
    assert_equal File.join(@sandbox, "mine"), Gembani::Cli.new([]).send(:machine_state_directory)
  ensure
    %w[GEMBANI_INSTANCE GEMBANI_STATE GEMBANI_ENV].each { |name| ENV.delete(name) }
  end

  test "a name that is not letters, digits, - and _ is refused in words, before anything is written" do
    ["a b", "../x", "x/y", "é"].each do |name|
      said, status = Open3.capture2e(@env, RbConfig.ruby, @client, "--instance", name, "status")
      assert_not status.success?, said
      assert_match "The instance name #{name.inspect} is not allowed: use letters, digits, - and _", said
    end
    said, status = Open3.capture2e(@env.merge("GEMBANI_INSTANCE" => "a b"), RbConfig.ruby, @client, "status")
    assert_not status.success?
    assert_match "is not allowed", said
    assert_not File.exist?(File.join(@home, ".config")), "nothing was made"
    said, status = Open3.capture2e(@env, RbConfig.ruby, @client, "status", "--instance")
    assert_not status.success?
    assert_match "--instance needs a name", said
    # Before or after the subcommand, and `=`, it only sets the instance.
    %w[--instance=box].each do |flag|
      said, = Open3.capture2e(@env, RbConfig.ruby, @client, flag, "status")
      assert_match(/\Agembani #{Regexp.escape(Gembani::VERSION)} \(.*\), instance box$/, said.lines.first.to_s.chomp)
    end
    said, = Open3.capture2e(@env, RbConfig.ruby, @client, "status", "--instance", "box")
    assert_match(/, instance box$/, said.lines.first.to_s.chomp)
    said, = Open3.capture2e(@env, RbConfig.ruby, @client, "status")
    assert_no_match(/instance/, said.lines.first.to_s)
  end

  test "a box owner is of the checks directory and the instance, and the unnamed one's is what it was" do
    checks = File.join(@home, ".local/state/factory/checks")
    assert_equal Digest::SHA256.hexdigest(checks)[0, 12], Gembani::MachineRole.box_owner(checks, nil)
    assert_not_equal Gembani::MachineRole.box_owner(checks, nil), Gembani::MachineRole.box_owner(checks, "box")
    assert_not_equal Gembani::MachineRole.box_owner(checks, "a"), Gembani::MachineRole.box_owner(checks, "b")
    assert_not_equal Gembani::MachineRole.box_owner("#{checks}-a", nil), Gembani::MachineRole.box_owner("#{checks}-b", nil)
  end

  test "two instances under one HOME hold separate locks, Paneyard states and ports, workspaces and tokens, and share Paneyard's versions" do
    sign_in(nil, "fm_default")
    sign_in("box", "fm_box")
    first = start(nil)
    second = start("box")
    wait_for(first, /machine: serving #{Regexp.escape(@servers[nil].url)}/)
    wait_for(second, /machine: serving #{Regexp.escape(@servers["box"].url)}/)
    assert_match "gembani work: instance box (its settings #{File.join(@home, '.config/gembani-box/machine.env')}", second[:said]
    assert_no_match(/instance/, first[:said])

    assert_equal first[:thread].pid.to_s, File.read(File.join(state(nil), "work.lock")).strip
    assert_equal second[:thread].pid.to_s, File.read(File.join(state("box"), "work.lock")).strip
    running = [ nil, "box" ].map { |name| JSON.parse(File.read(File.join(paneyard_state(name), "running.json"))) }
    assert_not_equal running[0]["pid"], running[1]["pid"]
    assert_not_equal running[0]["url"], running[1]["url"], "each has a port of its own"
    ports = [ nil, "box" ].map { |name| File.read(File.join(paneyard_state(name), "port")).to_i }
    assert_equal ports, running.map { |each| each["url"][/:(\d+)\z/, 1].to_i }
    assert_not_equal File.read(File.join(paneyard_state(nil), "secret_key_base")), File.read(File.join(paneyard_state("box"), "secret_key_base"))
    agents = [ nil, "box" ].map { |name| agent_pid(name) }
    assert_not_equal agents[0], agents[1]
    assert_equal({ nil => agents[0], "box" => agents[1] }.transform_values(&:to_s), { nil => File.read(File.join(state(nil), "machine.pid")).strip, "box" => File.read(File.join(state("box"), "machine.pid")).strip })

    # The agent child of each inherits its instance, and its own workspaces; each Paneyard is the one version, installed once.
    if environment_of(agents[0])
      assert_nil environment_of(agents[0])["GEMBANI_INSTANCE"]
      assert_equal "box", environment_of(agents[1])["GEMBANI_INSTANCE"]
      assert_equal File.join(@home, ".local/share/gembani/paneyard/workspaces"), environment_of(agents[0])["GEMBANI_PANEYARD_WORKSPACES"]
      assert_equal File.join(@home, ".local/share/gembani-box/paneyard/workspaces"), environment_of(agents[1])["GEMBANI_PANEYARD_WORKSPACES"]
    end
    assert_equal [ @commit ], Dir.children(File.join(@home, ".local/share/gembani/paneyard/versions"))
    assert_not File.exist?(File.join(@home, ".local/share/gembani-box/paneyard/versions")), "Paneyard is not downloaded again for an instance"
    assert_not File.exist?(File.join(@home, ".local/share/gembani-box/paneyard/install.lock"))

    # Each calls in to its own server with its own token, and only that.
    wait_until { @servers[nil].claims.any? && @servers["box"].claims.any? }
    assert(@servers[nil].requests.all? { |request| request["headers"]["authorization"] == "Bearer fm_default" })
    assert(@servers["box"].requests.all? { |request| request["headers"]["authorization"] == "Bearer fm_box" })

    # A second `work` of either refuses, saying what it would share; the other instance does not mind.
    said, status = Open3.capture2e(env("box"), RbConfig.ruby, @client, "work")
    assert_not status.success?, said
    assert_match "Another `gembani --instance box work` (process #{second[:thread].pid}) already runs on this machine: two would share its state (#{state('box')})", said
    # Two instances with a state of their own each but one Paneyard state would still stop each other's Paneyard: refused too.
    said, status = Open3.capture2e(env("other").merge("GEMBANI_ENV" => File.join(@home, ".config/gembani/machine.env"), "GEMBANI_PANEYARD_STATE" => paneyard_state("box")),
                                   RbConfig.ruby, @client, "work")
    assert_not status.success?, said
    assert_match "would share Paneyard's state (#{paneyard_state('box')})", said
    assert_no_match(/Stopping the Paneyard/, said)
    assert_equal running[1]["pid"], JSON.parse(File.read(File.join(paneyard_state("box"), "running.json")))["pid"]

    # status of each names the other, with its lock, and reads no token.
    said, = Open3.capture2e(env(nil), RbConfig.ruby, @client, "status")
    assert_match(/Other instances on this computer.*\n\s+instance box: .*#{Regexp.escape(File.join(@home, '.config/gembani-box'))}.*; its `work` holds its lock \(it runs\)\./, said)
    assert_no_match(/fm_box|fm_default/, said)
    said, = Open3.capture2e(env("box"), RbConfig.ruby, @client, "status")
    assert_match(/, instance box$/, said.lines.first.to_s.chomp)
    assert_match(/\s+the unnamed instance: .*#{Regexp.escape(File.join(@home, '.config/gembani'))}.*; its `work` holds its lock \(it runs\)\./, said)

    # Stopping one leaves the other's Paneyard and agent running.
    Process.kill("TERM", first[:thread].pid)
    assert first[:thread].value.success?, first[:said]
    assert_raises(Errno::ESRCH) { Process.kill(0, -running[0]["pid"]) }
    assert_equal 1, Process.kill(0, -running[1]["pid"])
    assert_equal agents[1], agent_pid("box")
    said, = Open3.capture2e(env("box"), RbConfig.ruby, @client, "status")
    assert_match(/the unnamed instance: .*its `work` does not hold its lock/, said)
  end

  test "installing, uninstalling and updating one instance's service leaves the other's unit and files byte-identical" do
    sign_in(nil, "fm_default")
    sign_in("box", "fm_box")
    @servers[nil].client = File.read(@client)
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    calls = File.join(@sandbox, "systemctl-calls")
    File.write(File.join(tools, "systemctl"), "#!/bin/sh\necho \"$*\" >> #{calls}\n", perm: 0o755)
    path = { "PATH" => "#{tools}:#{ENV['PATH']}" }
    unit = ->(name) { File.join(@home, ".config/systemd/user", name) }

    said = Open3.capture2e(env(nil).merge(path), RbConfig.ruby, @client, "work", "--install").first
    assert_match "Wrote #{unit.call('gembani-work.service')}", said
    plain = File.binread(unit.call("gembani-work.service"))
    assert_no_match(/GEMBANI_INSTANCE/, plain)
    assert_match(/ExecStart=.* "#{Regexp.escape(File.realpath(@client))}" work$/, plain)

    said = Open3.capture2e(env(nil).merge(path), RbConfig.ruby, @client, "--instance", "box", "work", "--install").first
    assert_match "Wrote #{unit.call('gembani-work-box.service')}: `gembani --instance box work` starts at login", said
    box = File.binread(unit.call("gembani-work-box.service"))
    assert_includes box, %(Environment="GEMBANI_INSTANCE=box")
    assert_includes box, %(Environment="GEMBANI_ENV=#{File.join(@home, '.config/gembani-box/machine.env')}")
    assert_includes box, "instance box"
    assert_equal plain, File.binread(unit.call("gembani-work.service")), "the unnamed unit is as it was"
    assert_includes File.read(calls), "--user restart gembani-work-box.service"
    files = ->(*names) { names.to_h { |name| [ name, File.binread(File.join(@home, name)) ] } }
    settings = files.call(".config/gembani/machine.env", ".config/gembani-box/machine.env")

    # Uninstalling one removes only that one.
    said = Open3.capture2e(env(nil).merge(path), RbConfig.ruby, @client, "--instance", "box", "work", "--uninstall").first
    assert_match "Removed #{unit.call('gembani-work-box.service')}", said
    assert_not File.exist?(unit.call("gembani-work-box.service"))
    assert_equal plain, File.binread(unit.call("gembani-work.service"))
    assert_includes File.read(calls), "--user disable --now gembani-work-box.service"
    assert_not_includes File.read(calls).lines.grep(/disable/).join, "gembani-work.service"
    said = Open3.capture2e(env(nil).merge(path), RbConfig.ruby, @client, "--instance", "box", "work", "--install").first
    assert_equal box, File.binread(unit.call("gembani-work-box.service")), "installed again, the same unit"

    # `update` of one restarts (or tells) the other's service too, saying which, and rewrites neither unit nor settings.
    File.write(@client, File.read(@client).sub(/^  VERSION = "[^"]+"/, '  VERSION = "2.3"'))
    File.write(calls, "")
    said = Open3.capture2e(env(nil).merge(path), RbConfig.ruby, @client, "update").first
    assert_match "Updated gembani from 2.3 to #{Gembani::VERSION}", said
    assert_match "instance box: its service (#{unit.call('gembani-work-box.service')}) is started again: it runs gembani #{Gembani::VERSION} now.", said
    assert_includes File.read(calls), "--user restart gembani-work-box.service"
    assert_equal plain, File.binread(unit.call("gembani-work.service"))
    assert_equal box, File.binread(unit.call("gembani-work-box.service"))
    assert_equal settings, files.call(".config/gembani/machine.env", ".config/gembani-box/machine.env")
    # From the named one, the unnamed one is the other.
    File.write(@client, File.read(@client).sub(/^  VERSION = "[^"]+"/, '  VERSION = "2.3"'))
    served = File.join(@sandbox, "served")
    pin(served, @commit)
    @servers["box"].client = File.read(served)
    said = Open3.capture2e(env("box").merge(path), RbConfig.ruby, @client, "update").first
    assert_match "the unnamed instance: its service (#{unit.call('gembani-work.service')}) is started again", said
    assert_no_match(/instance box: its service/, said)
  end

  test "an instance whose program file is replaced under it moves to it by the waiting rule, and so does one whose supervisor is older than its agent" do
    sign_in(nil, "fm_default")
    # The program as an older one: its supervisor and agent run version 0.1. The server has nothing newer: only the file on disk is.
    File.write(@client, File.read(@client).sub(/^  VERSION = "[^"]+"/, '  VERSION = "0.1"'))
    newer = File.read(PROGRAM).sub(/PANEYARD_COMMIT = "\h+"/, %(PANEYARD_COMMIT = "#{@commit}"))
    state_dir = state(nil)
    FileUtils.mkdir_p(state_dir)
    File.write(File.join(state_dir, "machine.json"), JSON.generate(
      "seq" => 0, "outbox" => [], "done" => {},
      "watching" => { RUN => { "workspace" => "sim", "launch" => "lab-old", "via" => "bundled", "digest" => "0" * 64 } }
    ))
    runs = File.join(paneyard_state(nil), "storage", "runs")
    FileUtils.mkdir_p(runs)
    record = File.join(runs, "#{RUN}.json")
    File.write(record, JSON.generate("runId" => RUN, "status" => "running", "session" => { "live" => true }, "checkpoints" => []))

    work = start(nil)
    wait_for(work, /machine: serving/)
    old_agent = agent_pid(nil)
    pid = work[:thread].pid
    assert_not_includes work[:said], "is there"

    # Another instance (or `update`) replaces the file: the old agent finds it newer than itself, waits for the job, and says so.
    File.write(@client, newer)
    wait_for(work, /gembani #{Regexp.escape(Gembani::VERSION)} is there \(this is 0\.1\): taking no new work/, seconds: 90)
    assert_not_includes work[:said], "moving to gembani", "a job runs: it waits"

    # The agent ends and starts again first, under the old supervisor: its code is the new one, the supervisor's is 0.1.
    Process.kill("TERM", old_agent)
    new_agent = agent_pid(nil, not_equal: old_agent)
    wait_until { work[:said].scan("machine: serving").size == 2 }
    if environment_of(new_agent)
      assert_equal "0.1", environment_of(new_agent)["GEMBANI_WORK_VERSION"], "the supervisor says which version it is"
    end
    wait_until { work[:said].scan(/gembani #{Regexp.escape(Gembani::VERSION)} is there \(this is 0\.1\)/).size == 2 }
    assert_not_includes work[:said], "Starting again", "the supervisor is old and the job still runs: it waits"
    assert_equal pid.to_s, File.read(File.join(state_dir, "work.lock")).strip

    File.write(record, JSON.generate("runId" => RUN, "status" => "completed", "session" => { "live" => false, "outcome" => "done" }, "checkpoints" => []))
    wait_for(work, /Starting again: .*#{Regexp.escape(@client)} work/)
    wait_until { work[:said].scan("machine: serving").size == 3 }
    assert_equal newer, File.read(@client), "the file was not fetched or written again"
    assert work[:thread].alive?, work[:said]
    assert_equal pid.to_s, File.read(File.join(state_dir, "work.lock")).strip, "the supervisor is now the new code, the same process"
    assert_equal 1, work[:said].scan("Starting again").size
    claims = @servers[nil].claims.size
    wait_until { @servers[nil].claims.size > claims }
    assert_equal 1, work[:said].scan("Starting again").size, "the newer one does not move again"
  end

  test "login suggests <hostname>-<instance>; the dashboard says its instance, and a fixed port the other holds is said in words" do
    sign_in("box", "fm_box")
    host = Socket.gethostname.split(".").first
    asked = []
    login = FakeServer.new do |method, path, _, body|
      asked << [ method, path, body ]
      case path
      when "/client/login" then [ 200, { "url" => "http://x/approve", "code" => "ABCD", "name" => JSON.parse(body)["name"], "expires_in" => 60, "interval" => 1, "secret" => "s" } ]
      else [ 200, { "state" => "pending" } ]
      end
    end
    Open3.popen2e(env("box", "GEMBANI_ENV" => nil, "GEMBANI_POLL_SECONDS" => "0.1"), RbConfig.ruby, @client, "login", login.url, "--no-browser") do |input, output, waiter|
      input.close
      wait_until { asked.any? { |_, path, _| path == "/client/login" } }
      Process.kill("TERM", waiter.pid)
      output.read
    end
    login.stop
    assert_equal({ "name" => "#{host}-box" }, JSON.parse(asked.find { |_, path, _| path == "/client/login" }[2]))

    held = TCPServer.new("127.0.0.1", 0)
    port = held.addr[1]
    said, status = Open3.capture2e(env("box", "PANEYARD_URL" => "http://127.0.0.1:1"), RbConfig.ruby, @client, "dashboard", "--no-browser", "--port", port.to_s)
    held.close
    assert_not status.success?, said
    assert_match "127.0.0.1 port #{port} is taken: another instance on this computer may hold it (this is instance box). Give this one its own: GEMBANI_DASHBOARD_PORT=<port> in #{File.join(@home, '.config/gembani-box/machine.env')}", said

    IO.popen(env("box", "PANEYARD_URL" => "http://127.0.0.1:1"), [ RbConfig.ruby, @client, "dashboard", "--no-browser" ], err: [ :child, :out ]) do |dashboard|
      line = dashboard.gets until line.to_s.include?("http://")
      address = URI(line.strip)
      page = Net::HTTP.get(address.host, "/?key=#{address.query[/key=(\h+)/, 1]}", address.port)
      assert_includes page, "<title>gembani: this machine (instance box)</title>"
      assert_includes page, "<h1>This machine (instance box)</h1>"
      Process.kill("TERM", dashboard.pid)
    end
  end

  test "setup and the MCP entry of an instance are its own: gembani-<instance>, run with --instance" do
    ENV["GEMBANI_INSTANCE"] = "box"
    assert_equal [ RbConfig.ruby, "/p/gembani", "--instance", "box", "mcp" ], Gembani::Needs.mcp_command("/p/gembani")
    assert_equal "claude mcp add --scope user gembani-box -- #{RbConfig.ruby} /p/gembani --instance box mcp", Gembani::Needs.claude_add(Gembani::Needs.mcp_command("/p/gembani"))
    ENV.delete("GEMBANI_INSTANCE")
    assert_equal [ RbConfig.ruby, "/p/gembani", "mcp" ], Gembani::Needs.mcp_command("/p/gembani")
    assert_equal "claude mcp add --scope user gembani -- #{RbConfig.ruby} /p/gembani mcp", Gembani::Needs.claude_add(Gembani::Needs.mcp_command("/p/gembani"))
  ensure
    ENV.delete("GEMBANI_INSTANCE")
  end

  private

  def places(name)
    ENV["GEMBANI_INSTANCE"] = name
    settings = Gembani::Settings.new
    service = ->(platform) { Gembani::Service.new(program: "p", settings: settings.file, env: { "HOME" => @home, "GEMBANI_INSTANCE" => name }, platform: platform) }
    paneyard = Gembani::OwnPaneyard.new(env: { "HOME" => @home, "GEMBANI_INSTANCE" => name })
    home = ->(path) { File.expand_path(path) }
    {
      settings: settings.file, state: Gembani::Cli.new([]).send(:machine_state_directory), paneyard_state: paneyard.state, workspaces: paneyard.workspaces,
      versions: File.join(paneyard.home, "versions"), unit: service.call("linux-gnu").path, log: service.call("darwin").log, launchd: service.call("darwin").path,
      repos: home.call(Gembani.place(Gembani::MachineRole::Repositories::DIRECTORY, name)), checks: home.call(Gembani.place(Gembani::MachineRole::Checks::DIRECTORY, name)),
      operator: Gembani::MachineRole::OperatorRequests.directory, previews: Gembani::Preview.new(nil, nil, nil).root, checkouts: Gembani::Checkout.new(nil).root,
      trials: Gembani::Trials.new.root, source: Gembani::Source.new(nil).root, commands: home.call(Gembani::MachineRole::Repositories::LOCAL_COMMANDS)
    }
  ensure
    ENV.delete("GEMBANI_INSTANCE")
  end

  def env(name, extra = {})
    @env.merge("GEMBANI_INSTANCE" => name).merge(extra)
  end

  def state(name) = File.join(@home, ".local/state", name ? "factory-#{name}" : "factory")

  def paneyard_state(name) = File.join(@home, ".local/state", name ? "gembani-#{name}" : "gembani", "paneyard")

  # A stand-in Factory for the instance, and its login in the file it keeps by default.
  def sign_in(name, token)
    server = FakeFactory.new
    server.token = token
    server.machine = name || "laptop"
    @servers[name] = server
    file = File.join(@home, ".config", name ? "gembani-#{name}" : "gembani", "machine.env")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "GEMBANI_URL=#{server.url}\nGEMBANI_TOKEN=#{token}\n")
  end

  def start(name)
    said = +""
    input, output, thread = Open3.popen2e(env(name), RbConfig.ruby, @client, "work")
    input.close
    Thread.new { output.each_line { |line| said << line } }
    work = { thread: thread, said: said, name: name }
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

  def agent_pid(name, not_equal: nil)
    file = File.join(state(name), "machine.pid")
    wait_until do
      pid = File.file?(file) ? File.read(file).to_i : 0
      begin
        pid if pid.positive? && pid != not_equal && Process.kill(0, pid)
      rescue Errno::ESRCH
        nil
      end
    end
  end

  def environment_of(pid)
    file = "/proc/#{pid}/environ"
    File.binread(file).split("\0").to_h { |line| line.split("=", 2) } if File.readable?(file)
  end

  def stop(work)
    running = File.join(paneyard_state(work[:name]), "running.json")
    pids = [ work[:thread].pid ]
    pids << -JSON.parse(File.read(running))["pid"] if File.file?(running)
    agent = File.join(state(work[:name]), "machine.pid")
    pids << File.read(agent).to_i if File.file?(agent)
    pids.each do |pid|
      Process.kill("TERM", pid)
    rescue Errno::ESRCH
      nil
    end
    work[:thread].join(10)
  end
end
