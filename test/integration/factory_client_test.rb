require_relative "../test_helper"
require_relative "../support/fake_paneyard"

# bin/gembani as a person installs and uses it: signing a machine in with a code,
# signing it out, the version it sends, updating itself, and running jobs as an
# option. The program runs for real against a fake server.
class FactoryClientTest < ClientTest
  include FakePaneyardOrigin

  def setup
    @asked = []
    @approved = false
    @oldest = "2.0"
    @server = FakeServer.new { |*request| answer(*request) }
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    @client = File.join(@sandbox, "bin", "gembani") # an installed copy, not this checkout
    FileUtils.mkdir_p([ File.dirname(@file), File.dirname(@client) ])
    FileUtils.cp(PROGRAM, @client)
    @client_environment = { "GEMBANI_ENV" => @file, "GEMBANI_SOURCE" => File.join(@home, "source"), "GEMBANI_POLL_SECONDS" => "0.1", "CODEX_HOME" => nil }
  end

  def teardown
    @server.stop
  end

  test "a machine signs itself in with a code, keeps its token for its owner alone, and signs out" do
    said = +""
    Open3.popen2e(@client_environment, "ruby", @client, "login", @server.url, "--name", "bobs-mac", "--no-browser") do |input, output, waiter|
      input.close
      reader = Thread.new { output.each_line { |line| said << line } }
      wait_for(said, /approve the code ABCD-EFGH/)
      assert_match "#{@server.url}/machines/approve?code=ABCD-EFGH", said
      @approved = true
      assert waiter.value.success?, said
      reader.join
      assert_match "this machine is bobs-mac, bob's", said
    end
    assert_equal({ "name" => "bobs-mac" }, JSON.parse(@asked.find { |request, _, _| request == "POST /client/login" }[2]))
    assert_match "GEMBANI_TOKEN=fm_minted", File.read(@file)
    assert_match "FACTORY_TOKEN=fm_minted", File.read(@file), "still said by its old name too, for an older copy of the client here"
    assert_equal "600", format("%o", File.stat(@file).mode & 0o777)
    assert_no_match "fm_minted", said
    assert_no_match "fl_secret", said, "nor the secret it polled with"
    assert_match "already signed in to #{@server.url} as bobs-mac", client("login", @server.url)

    assert_match "bobs-mac is signed out of #{@server.url}: its token is revoked there and forgotten here", client("logout")
    assert_includes @asked.map(&:first), "DELETE /machine"
    assert_no_match "_TOKEN", File.read(@file)
    assert_match "GEMBANI_URL=#{@server.url}", File.read(@file), "where the server is stays"
  end

  test "it says its version with every request, and passes on the server's words when that is too old" do
    File.write(@file, "FACTORY_URL=#{@server.url}\nFACTORY_TOKEN=fm_minted\n") # as an older version wrote it
    @oldest = "99.0"
    called = only(mcp({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "get", arguments: {} } }))
    assert_match "Update it with `gembani update`", called.dig("error", "message")
    assert_match "gembani: This client is too old. Update it with `gembani update`", client("sync", success: false)
    assert_equal [ Gembani::VERSION ], @asked.map { |_, head, _| head[/X-Gembani-Client: (.*)\r/i, 1] }.uniq
  end

  test "update replaces the program with the server's, whole, and says from which version to which" do
    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "1.9"'))
    File.chmod(0o755, @client)
    File.write(@file, "GEMBANI_URL=#{@server.url}\n")
    assert_match "An update is available: #{Gembani::VERSION}. Run `gembani update`.", client("status", success: false)

    assert_match "Updated gembani from 1.9 to #{Gembani::VERSION} (#{File.realpath(@client)})", client("update")
    assert_equal File.read(PROGRAM), File.read(@client)
    assert File.executable?(@client)
    assert_equal [ "gembani" ], Dir.children(File.dirname(@client)), "nothing left beside it"
    assert_match "is the server's current version: nothing to update", client("update")

    said, status = Open3.capture2e(@client_environment.merge("FACTORY_URL" => @server.url), "ruby", PROGRAM, "update")
    assert_not status.success?
    assert_match "is part of a git checkout: update it with git", said
  end

  test "an older factory updates into gembani: its update fetches gembani, which run as factory says so and puts gembani beside it" do
    old = File.join(@sandbox, "old-bin", "factory")
    FileUtils.mkdir_p(File.dirname(old))
    File.write(old, File.read(PROGRAM).sub('PROGRAM = "gembani"', 'PROGRAM = "factory"').sub(/VERSION = "[^"]+"/, 'VERSION = "2.1"'), perm: 0o755)
    File.write(@file, "FACTORY_URL=#{@server.url}\n")
    said, status = Open3.capture2e(@client_environment, "ruby", old, "update")
    assert status.success?, said
    assert_match "Updated factory from 2.1 to #{Gembani::VERSION}", said, "the old program fetched /client/factory, which is gembani now"
    assert_equal File.read(PROGRAM), File.read(old)

    out, err, status = Open3.capture3(@client_environment, "ruby", old, "update")
    assert status.success?, err
    assert_match "factory is now called gembani: this name works for one more version. `factory update` (or `curl -fsSL #{@server.url}/client/install.sh | sh`)", err
    assert_match "Installed gembani #{Gembani::VERSION} as #{File.join(File.dirname(old), 'gembani')}.", out
    assert_equal File.read(PROGRAM), File.read(File.join(File.dirname(old), "gembani"))
    assert File.executable?(File.join(File.dirname(old), "gembani"))
    assert_equal [ "factory", "gembani" ], Dir.children(File.dirname(old)).sort, "the old one is left as it is, nothing else beside it"
    assert_match "gembani #{Gembani::VERSION} is the server's current version: nothing to update", Open3.capture2e(@client_environment, "ruby", old, "update").first
  end

  test "running jobs is optional: without git, curl or tar here, work says what is missing and that Claude does not need it; no Lab is asked for" do
    File.write(@file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=fm_unused\n")
    bare = File.join(@sandbox, "bare") # a PATH with nothing on it but Ruby
    FileUtils.mkdir_p(bare)
    File.symlink(RbConfig.ruby, File.join(bare, "ruby"))
    run = lambda do |*arguments, **environment|
      said, status = Open3.capture2e(@client_environment.merge("PATH" => bare).merge(environment), RbConfig.ruby, @client, *arguments)
      assert_not status.success?, said
      said
    end
    said = run.call("work")
    assert_match "This machine does not run jobs: it needs", said
    assert_match "- git: the machine agent keeps its own clones of the projects with it", said
    assert_match "- curl: installing gembani's own Paneyard needs it", said
    assert_match "- tar: installing gembani's own Paneyard needs it", said
    assert_no_match(/Lab|GEMBANI_LAB/, said, "the machine agent is gembani's own")
    assert_match "Using Factory from Claude (`gembani setup`, then any Claude Code session) needs none of this", said
    assert_no_match(/Error|\.rb:\d+/, said)

    assert_match "This machine can: use Factory from Claude. It cannot run jobs: git, curl, tar missing (optional).", run.call("status")

    # Told to use a Paneyard of its own, and with none here: that is missing.
    said = client("work", success: false, "GEMBANI_PANEYARD" => "own")
    assert_match "- Paneyard: this machine is set to use its own (GEMBANI_PANEYARD=own), and none was found here", said
    assert_match "`gembani work --bundled` goes back to gembani's own", said
    assert_no_match "- git", said, "git is on this PATH"
  end

  test "work --install writes a systemd user unit that restarts the agent and holds no secret, starts it, and --uninstall removes it" do
    File.write(@file, "FACTORY_URL=#{@server.url}\nFACTORY_TOKEN=fm_secret_never_in_the_unit\n")
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    calls = File.join(@sandbox, "systemctl-calls")
    File.write(File.join(tools, "systemctl"), "#!/bin/sh\necho \"$*\" >> #{calls}\n", perm: 0o755)
    lab = File.join(@sandbox, "lab") # an older setting, which the unit no longer passes on
    @origin = File.join(@sandbox, "paneyard-origin") # Paneyard from files: nothing is fetched from GitHub
    pin(@client, paneyard_commit("one"))
    environment = { "PATH" => "#{tools}:#{ENV['PATH']}", "PANEYARD_URL" => "http://127.0.0.1:9", "GEMBANI_PANEYARD_ORIGIN" => @origin, "GEMBANI_LAB" => lab, "FACTORY_LAB" => lab, "XDG_CONFIG_HOME" => nil }

    said = client("work", "--install", **environment)
    unit_path = File.join(@home, ".config/systemd/user/gembani-work.service")
    assert_match "Wrote #{unit_path}: `gembani work` starts at login and again 5 seconds after it ends.", said
    assert_match "journalctl --user -u gembani-work.service -f", said
    unit = File.read(unit_path)
    assert_match %(ExecStart="#{RbConfig.ruby}" "#{File.realpath(@client)}" work\n), unit
    assert_match "Restart=always\nRestartSec=5\nKillMode=process\n", unit
    assert_match "StartLimitIntervalSec=0", unit
    assert_match %(Environment="GEMBANI_ENV=#{@file}"), unit
    assert_no_match(/LAB/, unit, "it needs nothing of Lab's")
    assert_match(/^Environment="PATH=[^"]*#{Regexp.escape(tools)}:/, unit, "the PATH it was installed from")
    assert_match "WantedBy=default.target", unit
    assert_no_match(/fm_secret|TOKEN|GEMBANI_URL|FACTORY_URL/, unit, "where Factory is and the token are read from machine.env as it starts")
    assert_equal [ "--user daemon-reload", "--user enable gembani-work.service", "--user restart gembani-work.service" ], File.readlines(calls, chomp: true)

    File.delete(calls)
    assert_match "Removed #{unit_path}", client("work", "--uninstall", **environment)
    assert_not File.exist?(unit_path)
    assert_equal [ "--user disable --now gembani-work.service", "--user daemon-reload" ], File.readlines(calls, chomp: true)
    assert_match "No gembani work service is installed", client("work", "--uninstall", **environment)

    File.write(@file, "FACTORY_URL=#{@server.url}\n")
    said = client("work", "--install", success: false, **environment, "GEMBANI_TOKEN" => "fm_only_in_the_shell")
    assert_match "which does not hold them: run `gembani setup` (or `gembani login`) first. A token only in the environment is never written into a service.", said
    assert_not File.exist?(unit_path)
  end

  test "on macOS work --install writes a launchd agent that keeps it alive" do
    script = <<~RUBY
      require "json"
      load ARGV[0]
      service = Gembani::Service.new(program: "/opt/gembani & co/gembani", settings: "/Users/bob/.config/gembani/machine.env",
        env: { "HOME" => "/Users/bob", "PATH" => "/opt/homebrew/bin:/usr/bin", "GEMBANI_LAB" => "/Users/bob/lab", "GEMBANI_TOKEN" => "fm_x" },
        platform: "arm64-darwin24", ruby: "/usr/bin/ruby")
      puts JSON.generate(path: service.path, content: service.content, enable: service.enable_commands, disable: service.disable_commands, logs: service.logs)
    RUBY
    out, status = Open3.capture2("ruby", "-e", script, @client)
    assert status.success?, out
    service = JSON.parse(out)
    assert_equal "/Users/bob/Library/LaunchAgents/com.gembani.work.plist", service["path"]
    plist = service["content"] # no XML library without gems: the plist is read as text
    assert_match %r{<key>Label</key>\s*<string>com.gembani.work</string>}, plist
    assert_match %r{<string>/usr/bin/ruby</string>\s*<string>/opt/gembani &amp; co/gembani</string>\s*<string>work</string>}, plist
    %w[RunAtLoad KeepAlive AbandonProcessGroup].each { |key| assert_match %r{<key>#{key}</key>\s*<true/>}, plist }
    assert_match %r{<key>ThrottleInterval</key>\s*<integer>5</integer>}, plist
    assert_match "<string>/Users/bob/Library/Logs/gembani-work.log</string>", plist
    assert_match %r{<key>GEMBANI_ENV</key>\s*<string>/Users/bob/.config/gembani/machine.env</string>}, plist
    assert_no_match(/LAB/, plist, "it needs nothing of Lab's")
    assert_no_match(/fm_x|TOKEN/, plist)
    assert_equal [ [ "launchctl", "bootstrap", "gui/#{Process.uid}", service["path"] ] ], service["enable"]
    assert_equal [ [ "launchctl", "bootout", "gui/#{Process.uid}/com.gembani.work" ] ], service["disable"]
  end

  private

  def answer(method, path, head, body)
    request = "#{method} #{path}"
    @asked << [ request, head, body ]
    case request
    when "GET /client/version" then [ 200, { program: "gembani", version: Gembani::VERSION, oldest: @oldest } ]
    when "GET /client/gembani", "GET /client/factory" then [ 200, File.read(PROGRAM) ]
    when "POST /client/login"
      [ 200, { secret: "fl_secret", code: "ABCD-EFGH", name: "bobs-mac", url: "#{@server.url}/machines/approve?code=ABCD-EFGH", expires_in: 600, interval: 1 } ]
    when "POST /client/login/claim"
      [ 200, @approved ? { state: "approved", machine: "bobs-mac", user: "bob", token: "fm_minted" } : { state: "pending" } ]
    else
      return [ 426, { error: "This client is too old. Update it with `gembani update`, then try again." } ] unless @oldest == "2.0"
      return [ 401, "" ] unless head.include?("Bearer fm_minted")

      [ 200, { machine: "bobs-mac", repositories: [] } ]
    end
  end

  def client(*arguments, success: true, **environment)
    said, status = Open3.capture2e(@client_environment.merge(environment.transform_keys(&:to_s)), "ruby", @client, *arguments)
    assert_equal success, status.success?, said
    said
  end

  def mcp(*messages)
    out, = Open3.capture2(@client_environment, "ruby", @client, "mcp", stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
    out.lines.map { |line| JSON.parse(line) }
  end

  def wait_for(text, pattern, seconds: 20)
    deadline = Time.now + seconds
    until (found = text.match(pattern))
      flunk "never said #{pattern.inspect}: #{text}" if Time.now > deadline
      sleep 0.05
    end
    found
  end
end
