require_relative "../test_helper"

# `gembani work` brings its own Paneyard: the pinned commit installed under gembani's own
# directory (its runtime by the checkout's own script/install_plugin_runtime), started
# with state, port and job slots of its own and no herdr, beside the machine agent, each
# started again when it ends; `status` says which version runs and whether it answers;
# `update` moves gembani and its Paneyard together. The program runs for real; the
# Paneyard it installs is a fake (a git repository whose install script links this Ruby
# and whose bin/production answers /up and records the MCP calls it gets), and the machine
# agent is a stand-in bin/machine that records what it was given. Factory is a fake server,
# and so is the operator's own Paneyard.
class GembaniPaneyardTest < ClientTest
  def setup
    @served = nil # the program the server serves, when a test says
    @live = FakeServer.new { |*request| answer(*request) }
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
    @lab = fake_lab
    @state = File.join(@home, ".local/state/gembani/paneyard")
    @versions = File.join(@home, ".local/share/gembani/paneyard/versions")
    # The operator's own Paneyard, as the herdr plugin keeps it: never read or touched but for its url.
    @plugin_state = File.join(@home, ".local/state/herdr/plugins/paneyard")
    FileUtils.mkdir_p(@plugin_state)
    File.write(File.join(@plugin_state, "url"), "#{@paneyard.url}\n")
    @client_env = { "HOME" => @home, "GEMBANI_ENV" => @file, "PANEYARD_URL" => nil, "XDG_STATE_HOME" => nil, "XDG_CONFIG_HOME" => nil,
                     "GEMBANI_LAB" => @lab, "GEMBANI_PANEYARD_ORIGIN" => @origin, "GEMBANI_PANEYARD_SLOTS" => "3",
                     "GEMBANI_PANEYARD_START_SECONDS" => "30", "FAKE_MACHINE_OUT" => File.join(@sandbox, "machine-out"), "CLAUDE_CONFIG_DIR" => nil, "CODEX_HOME" => nil }
    %w[URL TOKEN LAB ENV PANEYARD].each { |name| @client_env["FACTORY_#{name}"] = nil }
    FileUtils.mkdir_p(@client_env["FAKE_MACHINE_OUT"])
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
    assert_equal "600", format("%o", File.stat(File.join(@state, "secret_key_base")).mode & 0o777)
    assert_includes mcp_calls, [ "update_settings", { "defaultBackend" => "process" } ]

    machine = wait_for_file("pid")
    agent = machine_environment(machine)
    assert_equal [ url, @first, File.join(@home, ".local/share/gembani/paneyard/workspaces"), @paneyard.url, @token, @live.url ],
      agent.values_at("PANEYARD_URL", "GEMBANI_PANEYARD_BUNDLED", "GEMBANI_PANEYARD_WORKSPACES", "GEMBANI_PANEYARD_BEFORE", "FACTORY_TOKEN", "FACTORY_URL")

    status = client("status")
    assert_match "Paneyard: gembani's own, version #{@first[0, 12]} (nicholasjstock/paneyard): installed in #{File.join(@versions, @first)}.", status
    assert_match "It runs #{@first[0, 12]} at #{url}, started", status
    assert_match "it answers.", status
    assert_match "Its state: #{@state} (separate from any other Paneyard here); 3 job slots, process backend.", status
    assert_equal status, client("doctor")
    assert_includes mcp_calls.map(&:first), "list_workspaces", "status reads gembani's own Paneyard, the one jobs go to"

    # Paneyard dies: started again, on the same port, while the agent goes on.
    Process.kill("KILL", running["pid"])
    wait_for(/Paneyard #{@first[0, 12]} ended \(signal 9\): starting it again in 2 seconds\./)
    wait_for(/(?:answers at #{Regexp.escape(url)}[\s\S]*){2}/)
    assert_not_equal running["pid"], JSON.parse(File.read(File.join(@state, "running.json")))["pid"]
    assert_equal machine, File.read(File.join(@client_env["FAKE_MACHINE_OUT"], "pid")).strip, "the agent was not started again"

    # The agent dies: started again, pointed at the same Paneyard.
    Process.kill("KILL", machine.to_i)
    wait_for(/The machine agent ended \(signal 9\): starting it again in 2 seconds\./)
    again = wait_for_file("pid", not_equal: machine)
    assert_equal url, machine_environment(again)["PANEYARD_URL"]

    # Stopped: both end, the agent first.
    paneyard = JSON.parse(File.read(File.join(@state, "running.json")))["pid"]
    Process.kill("TERM", @work.pid)
    assert @work.value.success?, said
    assert_match "Stopping: the machine agent, then Paneyard #{@first[0, 12]}", said
    assert_raises(Errno::ESRCH) { Process.kill(0, -paneyard) }
    assert_raises(Errno::ESRCH) { Process.kill(0, again.to_i) }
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
    assert_not File.exist?(File.join(@client_env["FAKE_MACHINE_OUT"], "pid")), "the agent waits for its Paneyard"
    File.delete(File.join(@state, "storage", "crash"))
    wait_for(/answers at/)
    wait_for_file("pid")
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

    @served = File.read(served)
    said = client("update", "PATH" => "#{tools}:#{ENV['PATH']}")
    assert_match "Updated gembani from 2.3 to #{Gembani::VERSION}", said
    assert_match "Installing Paneyard #{second[0, 12]}", said
    assert_match "Started `gembani work` again (#{unit}): it runs gembani #{Gembani::VERSION} and its Paneyard now. Agent sessions already running go on.", said
    assert_equal [ "--user restart gembani-work.service" ], File.readlines(calls, chomp: true)
    assert File.file?(File.join(@versions, second, ".paneyard/gembani-installed"))
    assert_match "PANEYARD_COMMIT = \"#{second}\"", File.read(@client)
    assert_match "Also installed, no longer used: #{File.join(@versions, @first)}", client("status")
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

  def answer(method, path, head, _body)
    case "#{method} #{path}"
    when "GET /client/version" then [ 200, { program: "gembani", version: Gembani::VERSION, oldest: "2.0" } ]
    when "GET /client/gembani", "GET /client/factory" then [ 200, @served || File.read(PROGRAM) ]
    when "GET /client/skills/gembani" then [ 200, "---\nname: gembani\ndescription: Use when working with Factory.\n---\n" ]
    else
      head.include?("Bearer #{@token}") ? [ 200, { machine: "ubuntu-mac", repositories: [] } ] : [ 401, "" ]
    end
  end

  # What a test left running: gembani, its Paneyard's process group and the stand-in agent.
  def stop_work
    pids = [ @work.pid ]
    running = File.join(@state, "running.json")
    pids << -JSON.parse(File.read(running))["pid"] if File.file?(running)
    agent = File.join(@client_env["FAKE_MACHINE_OUT"], "pid")
    pids << File.read(agent).to_i if File.file?(agent)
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

  def wait_for_file(name, not_equal: nil, seconds: 30)
    file = File.join(@client_env["FAKE_MACHINE_OUT"], name)
    deadline = Time.now + seconds
    loop do
      found = File.file?(file) && File.read(file).strip
      return found if !found.to_s.empty? && found != not_equal && File.file?(File.join(@client_env["FAKE_MACHINE_OUT"], "env.#{found}"))
      flunk "the agent never started:\n#{@said}" if Time.now > deadline

      sleep 0.1
    end
  end

  def machine_environment(pid)
    File.readlines(File.join(@client_env["FAKE_MACHINE_OUT"], "env.#{pid}"), chomp: true).to_h { |line| line.split("=", 2) }
  end

  def mcp_calls
    File.readlines(File.join(@state, "storage", "calls.jsonl")).map { |line| JSON.parse(line) }
  end

  # A copy of the client pinned at `commit`.
  def pin(target, commit, from: PROGRAM)
    source = File.file?(target) ? File.read(target) : File.read(from)
    File.write(target, source.sub(/PANEYARD_COMMIT = "\h+"/, %(PANEYARD_COMMIT = "#{commit}")), perm: 0o755)
  end

  def fake_lab
    lab = File.join(@sandbox, "lab")
    FileUtils.mkdir_p(File.join(lab, "bin"))
    File.write(File.join(lab, "bin", "machine"), <<~SH, perm: 0o755)
      #!/bin/sh
      env > "$FAKE_MACHINE_OUT/env.$$"
      echo $$ > "$FAKE_MACHINE_OUT/pid"
      exec sleep 600
    SH
    lab
  end

  # One more commit of the fake Paneyard's repository; `tag` tells its versions apart.
  def paneyard_commit(tag)
    unless File.directory?(@origin)
      system("git", "init", "--quiet", "-b", "main", @origin, exception: true)
      FileUtils.mkdir_p([ File.join(@origin, "script"), File.join(@origin, "bin") ])
      File.write(File.join(@origin, "script", "install_plugin_runtime"), <<~SH)
        #!/bin/sh
        set -eu
        root=$(cd "$(dirname "$0")/.." && pwd)
        mkdir -p "$root/.paneyard/runtime/bin"
        ln -sf "#{RbConfig.ruby}" "$root/.paneyard/runtime/bin/ruby"
        echo "paneyard build: ready (fake)"
      SH
      File.write(File.join(@origin, "bin", "production"), <<~RUBY, perm: 0o755)
        #!/usr/bin/env ruby
        # A stand-in for Paneyard's bin/production: /up, and every MCP call recorded.
        require "socket"
        require "json"
        storage = ENV.fetch("PANEYARD_STORAGE_DIR")
        File.write(File.join(storage, "env.json"), JSON.generate(ENV.to_h))
        exit 3 if File.exist?(File.join(storage, "crash"))
        server = TCPServer.new(ENV.fetch("BINDING"), Integer(ENV.fetch("PORT")))
        trap("TERM") { exit }
        loop do
          client = server.accept
          request = client.gets.to_s
          length = 0
          while (line = client.gets) && line != "\\r\\n"
            length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
          end
          body = length.positive? ? client.read(length) : ""
          if request.start_with?("POST /mcp/admin")
            call = JSON.parse(body)
            File.write(File.join(storage, "calls.jsonl"), JSON.generate([ call.dig("params", "name"), call.dig("params", "arguments") ]) + "\\n", mode: "a")
            answer = JSON.generate("jsonrpc" => "2.0", "id" => call["id"], "result" => { "content" => [], "structuredContent" => {} })
          else
            answer = "ok"
          end
          client.write("HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\nContent-Length: \#{answer.bytesize}\\r\\nConnection: close\\r\\n\\r\\n\#{answer}")
          client.close
        end
      RUBY
    end
    File.write(File.join(@origin, "VERSION"), "#{tag}\n")
    system("git", "-C", @origin, "add", "-A", exception: true)
    system("git", "-C", @origin, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "--quiet", "-m", tag, exception: true)
    `git -C #{@origin} rev-parse HEAD`.strip
  end
end
