require_relative "../test_helper"
require "pty"

# `gembani setup` at a terminal walks a machine through what `gembani check` checks: each
# sign-in is run on a yes (the real command, attached), what must be installed is said with
# its command and waited for. Stand-ins on PATH, a fake Factory, a pseudo-terminal; no
# network, no real gh or Claude.
class SetupWalkTest < ClientTest
  def setup
    @bin = File.join(@sandbox, "stubs")
    @state = File.join(@sandbox, "state")
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    FileUtils.mkdir_p([ @bin, @state, File.dirname(@file) ])
    @server = FakeServer.new { |*| [ 200, { machine: "laptop", repositories: [] } ] }
    File.write(File.join(@home, ".claude.json"), JSON.generate(mcpServers: { "gembani" => { command: "ruby" } }))
    File.write(File.join(@sandbox, "os-release"), "ID=ubuntu\nID_LIKE=debian\n")
  end

  def teardown
    @server.stop
  end

  def stub(name, body)
    path = File.join(@bin, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
  end

  def tools(except: [])
    stub("curl", "exit 0") unless except.include?("curl")
    stub("tar", "exit 0") unless except.include?("tar")
    stub("git", "case \"$*\" in --version) echo git version 2.40.0;; *credential.helper*) test -f #{@state}/git && echo '!gh auth git-credential';; esac; exit 0") unless except.include?("git")
    stub("gh", gh_body) unless except.include?("gh")
    stub("claude", claude_body) unless except.include?("claude")
  end

  def gh_body(login: ": > #{@state}/gh")
    "case \"$1 $2\" in --version*) echo gh version 2.45.0;; \"auth status\") test -f #{@state}/gh && echo 'Logged in to github.com account octocat (x)' || exit 1;; " \
      "\"auth login\") echo gh-login-ran >> #{@state}/ran; #{login};; \"auth setup-git\") echo gh-setup-git-ran >> #{@state}/ran; : > #{@state}/git;; esac"
  end

  def claude_body(login: ": > #{@state}/claude")
    "case \"$1 $2\" in --version*) echo '2.1.358 (Claude Code)';; \"auth status\") if test -f #{@state}/claude; then echo '{\"loggedIn\": true}'; else echo '{\"loggedIn\": false}'; exit 1; fi;; " \
      "\"auth login\") echo claude-login-ran >> #{@state}/ran; #{login};; \"mcp add\"*|\"mcp remove\"*) exit 0;; esac"
  end

  def ran = File.exist?("#{@state}/ran") ? File.read("#{@state}/ran").lines.map(&:strip) : []

  def environment
    { "HOME" => @home, "GEMBANI_ENV" => @file, "PATH" => @bin, "GEMBANI_TOKEN" => "fm_secret_token", "GEMBANI_OS_RELEASE" => File.join(@sandbox, "os-release"),
      "CLAUDE_CONFIG_DIR" => nil, "PANEYARD_URL" => nil, "CODEX_HOME" => File.join(@home, ".codex") }
  end

  # Runs setup on a pseudo-terminal. `script` is a list of [text to wait for, what to send
  # (a block is called first; nil sends nothing, only waits)]; returns the whole output and the exit status.
  def walk(script, *arguments)
    asks_role = !arguments.delete("--ask-role").nil?
    arguments << "--both" unless asks_role || arguments.intersect?(%w[--sessions --jobs --both])
    out = +""
    from = 0
    PTY.spawn(environment, RbConfig.ruby, PROGRAM, "setup", "--url", @server.url, "--no-browser", *arguments) do |reader, writer, pid|
      script.each do |wait, send, &before|
        begin; Timeout.timeout(15) { out << reader.readpartial(4096).delete("\r") until out.index(wait, from) }; rescue Timeout::Error; flunk "waited for #{wait.inspect}, got:\n#{out}"; end
        from = out.index(wait, from) + wait.size
        next if send.nil?

        send.call if send.respond_to?(:call)
        writer.write(send.is_a?(String) ? send : "\n") unless send.respond_to?(:call) && send.call.nil?
      end
      begin
        loop { out << reader.readpartial(4096).delete("\r") }
      rescue Errno::EIO, EOFError
        nil
      end
      _, status = Process.wait2(pid)
      return [ out, status ]
    end
  end

  test "a bare machine of tools walked through with yes to everything: gh, git and Claude are signed in by their own commands" do
    tools
    said, status = walk([ [ "Do this now (`gh auth login`)? [Y/n]", "y\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "\n" ],
                          [ "Do this now (`claude auth login`)? [Y/n]", "Y\n" ] ])
    assert status.success?, said
    assert_equal %w[gh-login-ran gh-setup-git-ran claude-login-ran], ran
    assert_includes said, "ok gh signed in: as octocat"
    assert_includes said, "ok git signs in to GitHub"
    assert_includes said, "ok Claude Code signed in"
    assert_operator said.index("What this machine needs, before anything is changed:"), :<, said.index("Going through it in order")
    assert_operator said.index("Going through it in order"), :<, said.index("Connected to")
    assert_includes said, "What this machine needs, now:"
    assert_includes said, "Everything this machine needs is ready."
    assert_includes said, "Two machines, or one:"
    assert_not_includes said, "fm_secret_token"
  end

  test "a no leaves it alone, and so does a skip; the end report still says what is missing" do
    tools
    said, status = walk([ [ "Do this now (`gh auth login`)? [Y/n]", "n\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "N\n" ],
                          [ "Do this now (`claude auth login`)? [Y/n]", "n\n" ] ])
    assert status.success?, said
    assert_empty ran
    assert_includes said, "Skipped for now: gh signed in, git signs in to GitHub, Claude Code signed in."
    assert_match(/What this machine needs, now:.*3 things to fix/m, said)
  end

  test "--no-claude leaves Claude Code out of the walk: no install is asked, no sign-in" do
    tools(except: [ "claude" ])
    said, status = walk([ [ "Do this now (`gh auth login`)? [Y/n]", "y\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "\n" ] ], "--no-claude")
    assert status.success?, said
    assert_includes said, "left out (--no-claude)"
    refute_includes said, "q to quit"
    assert_equal %w[gh-login-ran gh-setup-git-ran], ran
  end

  # Where no command is known (nixos here), an install is said with the page to read and waited for, then found on Enter.
  def unknown_system = File.write(File.join(@sandbox, "os-release"), "ID=nixos\n")

  test "where no install command is known, the page is said and waited for, then found on Enter" do
    unknown_system
    tools(except: [ "gh" ])
    said, status = walk([ [ "Run that in another terminal", -> { stub("gh", gh_body) } ], [ "Do this now (`gh auth login`)? [Y/n]", "n\n" ],
                          [ "Do this now (`gh auth setup-git`)? [Y/n]", "n\n" ], [ "Do this now (`claude auth login`)? [Y/n]", "n\n" ] ])
    assert status.success?, said
    assert_includes said, "Install it: read https://cli.github.com"
    assert_includes said, "Run that in another terminal or here after quitting, then press Enter to check again (s to skip, q to quit): "
    assert_includes said, "ok gh: gh version 2.45.0"
    assert_not_includes said, "Install it now"
  end

  test "an install that is not there yet is checked again, and q quits with what to do next" do
    unknown_system
    tools(except: [ "tar" ])
    said, status = walk([ [ "(s to skip, q to quit):", "\n" ], [ "(s to skip, q to quit):", "q\n" ] ])
    assert_not status.success?
    assert_includes said, "Not there yet"
    assert_includes said, "run `gembani setup` again"
    assert_not_includes said, "Connected to"
  end

  # What `sudo apt install gh` does here: puts the (stub) gh on PATH.
  def stub_apt(exit_status: 0)
    File.write(File.join(@sandbox, "gh.sh"), "#!/bin/sh\n#{gh_body}\n")
    stub("sudo", "echo \"sudo $*\" >> #{@state}/ran; test #{exit_status} = 0 && /bin/cp #{@sandbox}/gh.sh #{@bin}/gh && /bin/chmod 755 #{@bin}/gh; exit #{exit_status}")
  end

  NO_SIGN_IN = [ [ "Do this now (`gh auth login`)? [Y/n]", "n\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "n\n" ], [ "Do this now (`claude auth login`)? [Y/n]", "n\n" ] ].freeze

  test "a missing gh is offered with its command, installed on a yes in the foreground, checked again, and the walk goes on" do
    tools(except: [ "gh" ])
    stub_apt
    said, status = walk([ [ "Install it now (`sudo apt install gh`)? [Y/n] ", "y\n" ] ] + NO_SIGN_IN)
    assert status.success?, said
    assert_equal [ "sudo apt install gh" ], ran
    assert_includes said, "ok gh: gh version 2.45.0"
    assert_operator said.index("ok gh: gh version"), :<, said.index("Do this now (`gh auth login`)")
    assert_not_includes said, "Install it: "
  end

  test "Enter is a yes for an install" do
    tools(except: [ "gh" ])
    stub_apt
    said, status = walk([ [ "Install it now (`sudo apt install gh`)? [Y/n] ", "\n" ] ] + NO_SIGN_IN)
    assert status.success?, said
    assert_equal [ "sudo apt install gh" ], ran
  end

  test "a no or s to an install skips it: nothing is run, and the end report says it is missing" do
    tools(except: [ "gh" ])
    stub_apt
    said, status = walk([ [ "Install it now (`sudo apt install gh`)? [Y/n] ", "n\n" ], [ "Do this now (`claude auth login`)? [Y/n]", "n\n" ] ])
    assert status.success?, said
    assert_empty ran
    assert_match(/Skipped for now: gh,/, said)
    assert_match(/What this machine needs, now:.*gh.*not installed/m, said)
  end

  test "a failed install says what failed and offers to try again, skip or quit" do
    tools(except: [ "gh" ])
    stub_apt(exit_status: 100)
    said, status = walk([ [ "Install it now (`sudo apt install gh`)? [Y/n] ", "y\n" ], [ "Try again, skip or quit? [T/s/q] ", "t\n" ],
                          [ "Install it now (`sudo apt install gh`)? [Y/n] ", "y\n" ], [ "Try again, skip or quit? [T/s/q] ", "s\n" ] ] + NO_SIGN_IN.last(1))
    assert status.success?, said
    assert_equal [ "sudo apt install gh", "sudo apt install gh" ], ran
    assert_includes said, "The install did not finish well (exit 100)."
    assert_match(/Skipped for now: gh,/, said)
  end

  test "a failed install can be quit" do
    tools(except: [ "gh" ])
    stub_apt(exit_status: 1)
    said, status = walk([ [ "Install it now (`sudo apt install gh`)? [Y/n] ", "y\n" ], [ "Try again, skip or quit? [T/s/q] ", "q\n" ] ])
    assert_not status.success?
    assert_includes said, "run `gembani setup` again"
    assert_not_includes said, "Connected to"
  end

  test "Claude Code is installed with its own line, found in ~/.local/bin though PATH lacks it, and PATH is explained once" do
    tools(except: [ "claude" ])
    File.write(File.join(@sandbox, "claude.sh"), "#!/bin/sh\n#{claude_body}\n")
    stub("curl", "echo \"curl $*\" >> #{@state}/ran; echo \"/bin/mkdir -p #{@home}/.local/bin; /bin/cp #{@sandbox}/claude.sh #{@home}/.local/bin/claude; /bin/chmod 755 #{@home}/.local/bin/claude\"")
    # `curl ... | bash` starts both at once: bash logs only once it has read all curl printed, which is after curl logged
    stub("bash", "/bin/cat > #{@state}/piped.sh; echo \"bash $*\" >> #{@state}/ran; exec /bin/sh < #{@state}/piped.sh")
    said, status = walk([ [ "Do this now (`gh auth login`)? [Y/n]", "n\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "n\n" ],
                          [ "Install it now (`curl -fsSL https://claude.ai/install.sh | bash`)? [Y/n] ", "y\n" ], [ "Do this now (`claude auth login`)? [Y/n]", "y\n" ] ])
    assert status.success?, said
    assert_equal [ "curl -fsSL https://claude.ai/install.sh", "bash", "claude-login-ran" ], ran
    assert_includes said, "ok Claude Code: 2.1.358 (Claude Code)"
    assert_equal 1, said.scan(".local/bin:$PATH").size
    assert_includes said, "ok Claude Code signed in"
  end

  test "Claude Code's install is pinned when CLAUDE_VERSION is set" do
    tools(except: [ "claude" ])
    define_singleton_method(:environment) { super().merge("GEMBANI_CLAUDE_VERSION" => "2.1.348") }
    said, = walk([ [ "Do this now (`gh auth login`)? [Y/n]", "n\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "n\n" ],
                   [ "Install it now (`curl -fsSL https://claude.ai/install.sh | bash -s 2.1.348`)? [Y/n] ", "n\n" ] ])
    assert_empty ran
    assert_match(/Skipped for now:.*, Claude Code, Claude Code signed in/, said)
  end

  test "with no terminal nothing is installed and nothing is asked: the report only" do
    tools(except: [ "gh" ])
    stub_apt
    said, status = Open3.capture2e(environment, RbConfig.ruby, PROGRAM, "setup", "--url", @server.url, "--no-claude", stdin_data: "")
    assert status.success?, said
    assert_not_includes said, "Install it now"
    assert_empty ran
  end

  test "on a system where no command is known, the page to read is said" do
    File.write(File.join(@sandbox, "os-release"), "ID=nixos\n")
    tools(except: [ "curl" ])
    said, = walk([ [ "(s to skip, q to quit):", "s\n" ] ] + [ [ "Do this now (`gh auth login`)? [Y/n]", "n\n" ], [ "Do this now (`gh auth setup-git`)? [Y/n]", "n\n" ], [ "Do this now (`claude auth login`)? [Y/n]", "n\n" ] ])
    assert_includes said, "Install it: read https://curl.se/download.html"
  end

  test "run again half-way: what is ready is passed over, Factory is not signed in again" do
    tools
    FileUtils.touch([ "#{@state}/gh", "#{@state}/git" ])
    File.write(@file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=fm_secret_token\n")
    environment_without_token = environment.merge("GEMBANI_TOKEN" => nil)
    define_singleton_method(:environment) { environment_without_token }
    said, status = walk([ [ "Do this now (`claude auth login`)? [Y/n]", "y\n" ] ])
    assert status.success?, said
    assert_includes said, "ok gh signed in: as octocat"
    assert_equal %w[claude-login-ran], ran
    assert_includes said, "already signed in to #{@server.url} as laptop"
    assert_not_includes said, "Where is Factory?"
  end

  test "with no terminal or --no-ask nothing is asked and nothing is run: the report, then Factory, as before" do
    tools
    said, status = Open3.capture2e(environment, RbConfig.ruby, PROGRAM, "setup", "--url", @server.url, "--no-claude", stdin_data: "")
    assert status.success?, said
    assert_not_includes said, "Do this now"
    assert_not_includes said, "Going through it"
    assert_includes said, "Connected to #{@server.url} as laptop"
    assert_empty ran
    said, = walk([], "--no-ask")
    assert_not_includes said, "Do this now"
    assert_includes said, "Connected to"
    assert_empty ran
  end

  test "a sign-in command that fails is said, and asked again or skipped" do
    tools
    stub("gh", gh_body(login: "exit 3"))
    said, status = walk([ [ "Do this now (`gh auth login`)? [Y/n]", "y\n" ], [ "(n to skip it)\n  Do this now (`gh auth login`)? [Y/n] ", "y\n" ], [ "(n to skip it)\n  Do this now (`gh auth login`)? [Y/n] ", "n\n" ],
                          [ "Do this now (`gh auth setup-git`)? [Y/n]", "n\n" ], [ "Do this now (`claude auth login`)? [Y/n]", "n\n" ] ])
    assert status.success?, said
    assert_equal %w[gh-login-ran gh-login-ran], ran
    assert_includes said, "did not finish well (exit 3)"
    assert_includes said, "Still not ready: gh is not signed in to GitHub."
    assert_includes said, "Skipped for now: gh signed in,"
  end

  ROLE_ASK = "Choose 1, 2 or 3 ["

  test "the first question is what this computer will do; the default is both, and it is remembered" do
    tools
    said, status = walk([ [ "What will this computer do?", nil ], [ ROLE_ASK + "3]: ", "\n" ] ] + NO_SIGN_IN, "--ask-role")
    assert status.success?, said
    assert_operator said.index("What will this computer do?"), :<, said.index("What this machine needs, before anything is changed:")
    assert_equal "both\n", File.read(File.join(File.dirname(@file), "role"))
    again, = walk([ [ "What will this computer do?", nil ], [ ROLE_ASK + "3]: ", "2\n" ] ] + [ NO_SIGN_IN[0], NO_SIGN_IN[2] ], "--ask-role")
    assert_equal "jobs\n", File.read(File.join(File.dirname(@file), "role"))
    assert_includes again, "not needed for this role (jobs)"
    third, = walk([ [ ROLE_ASK + "2]: ", "\n" ] ] + [ NO_SIGN_IN[0], NO_SIGN_IN[2] ], "--ask-role")
    assert_includes third, "will run the jobs"
  end

  test "sessions on a terminal skips curl and tar without asking for them" do
    tools(except: [ "curl", "tar" ])
    said, status = walk(NO_SIGN_IN.first(2), "--sessions", "--no-claude")
    assert status.success?, said
    assert_not_includes said, "What will this computer do?"
    assert_includes said, "-- curl: not needed for this role (sessions)"
    assert_includes said, "-- tar: not needed for this role (sessions)"
    assert_not_includes said, "Install it"
  end

  def stub_systemctl(works: true)
    stub("systemctl", "echo \"systemctl $*\" >> #{@state}/ran; test #{works ? 0 : 1} = 0 || exit 1; exit 0")
  end

  def ready_machine
    tools
    FileUtils.touch([ "#{@state}/gh", "#{@state}/git", "#{@state}/claude" ])
  end

  def jobs_environment
    define_singleton_method(:environment) { super().merge("XDG_CONFIG_HOME" => File.join(@home, ".config"), "GEMBANI_STATE" => File.join(@state, "agent.json"), "GEMBANI_PANEYARD" => "own", "PANEYARD_URL" => "http://127.0.0.1:1") }
  end

  test "jobs, once everything is ready, offers work --install and runs it on a yes" do
    ready_machine
    stub_systemctl
    jobs_environment
    said, status = walk([ [ "Start running jobs here now, as a service (`gembani work --install`)? [Y/n] ", "y\n" ] ], "--jobs", "--no-claude")
    assert status.success?, said
    assert_includes said, "Wrote #{@home}/.config/systemd/user/gembani-work.service"
    assert_includes said, "To stop it: `gembani work --uninstall`"
    assert_includes ran, "systemctl --user restart gembani-work.service"
  end

  test "a no to the work --install offer installs nothing" do
    ready_machine
    stub_systemctl
    jobs_environment
    said, status = walk([ [ "(`gembani work --install`)? [Y/n] ", "n\n" ] ], "--both", "--no-claude")
    assert status.success?, said
    assert_not_includes ran.join, "systemctl --user enable"
    assert_not File.exist?("#{@home}/.config/systemd/user/gembani-work.service")
  end

  test "sessions is never offered the service; nor is a machine where work already runs; no systemd is said plainly" do
    ready_machine
    stub_systemctl
    jobs_environment
    said, = walk([], "--sessions", "--no-claude")
    assert_not_includes said, "work --install)?"
    FileUtils.mkdir_p("#{@home}/.config/systemd/user")
    File.write("#{@home}/.config/systemd/user/gembani-work.service", "[Service]\n")
    said, = walk([], "--jobs", "--no-claude")
    assert_includes said, "`gembani work` already runs on this machine"
    assert_not_includes said, "work --install)?"
    File.delete("#{@home}/.config/systemd/user/gembani-work.service")
    stub_systemctl(works: false)
    said, = walk([], "--jobs", "--no-claude")
    assert_includes said, "systemd is not running on this computer"
    assert_not_includes said, "work --install)?"
  end

  test "with no terminal, nothing is offered or installed" do
    ready_machine
    stub_systemctl
    said, = Open3.capture2e(environment, RbConfig.ruby, PROGRAM, "setup", "--url", @server.url, "--no-claude", "--jobs", stdin_data: "")
    assert_not_includes said, "work --install)?"
    assert_not_includes ran.join, "systemctl --user enable"
  end
end
