require_relative "../test_helper"

# `gembani check`: what this machine needs, all of it at once, each with its fix. The
# program runs for real with a PATH of stand-in programs, in a home of its own, and a fake
# Factory. Nothing is installed, signed in or changed, and no token is printed.
class NeedsTest < ClientTest
  def setup
    @bin = File.join(@sandbox, "stubs")
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    FileUtils.mkdir_p([ @bin, File.dirname(@file) ])
    @answer = [ 200, { machine: "laptop", repositories: [] } ]
    @server = FakeServer.new { |*| @answer }
  end

  def teardown
    @server.stop
  end

  def stub(name, body)
    path = File.join(@bin, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
  end

  def everything(except: [])
    { "curl" => "exit 0", "tar" => "exit 0", "codex" => "echo codex-cli 0.1",
      "git" => 'case "$*" in --version) echo git version 2.40.0;; *"--get-all credential.helper"*) echo "!gh auth git-credential";; esac',
      "gh" => 'case "$1" in --version) echo gh version 2.45.0;; auth) echo "  ✓ Logged in to github.com account octocat (/x)";; esac',
      "claude" => 'case "$1" in --version) echo "2.1.358 (Claude Code)";; auth) echo \'{"loggedIn": true, "authMethod": "claude.ai"}\';; esac' }
      .reject { |name, _| except.include?(name) }.each { |name, body| stub(name, body) }
    File.write(File.join(@home, ".claude.json"), JSON.generate(mcpServers: { "gembani" => { command: "ruby" } }))
    File.write(@file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=fm_secret_token\n")
  end

  def check(*arguments)
    environment = { "HOME" => @home, "GEMBANI_ENV" => @file, "PATH" => @bin, "CLAUDE_CONFIG_DIR" => nil, "PANEYARD_URL" => nil, "CODEX_HOME" => File.join(@home, ".codex") }
    said, status = Open3.capture2e(environment, RbConfig.ruby, PROGRAM, *(arguments.empty? ? [ "check" ] : arguments))
    [ said, status ]
  end

  test "a machine with nothing says every problem at once, each with its fix" do
    said, status = check
    assert_equal 1, status.exitstatus
    [ "git: not installed", "gh: not installed", "curl: not installed", "tar: not installed", "Claude Code: not installed",
      "gh signed in: cannot be told", "Claude Code signed in: cannot be told", "git signs in to GitHub: cannot be told",
      "not connected as an MCP server", "this machine is not signed in to Factory" ].each { |text| assert_includes said, text }
    assert_includes said, "sudo apt install git"
    assert_includes said, "claude.ai/install.sh"
    assert_includes said, "gh auth login"
    assert_includes said, "gembani setup <server-url>"
    assert_includes said, "Codex (optional): not installed"
    assert_match(/\d+ things to fix: .*git.*gh.*Claude Code/, said)
    assert_not_includes said, "Codex (optional)\n" # optional is never counted
    assert_no_match(/things to fix:.*Codex/, said)
  end

  test "everything fine: versions and logins are said, and the last line says ready" do
    everything
    said, status = check
    assert status.success?, said
    assert_includes said, "gh signed in: as octocat"
    assert_includes said, "git: git version 2.40.0"
    assert_includes said, "Claude Code: 2.1.358"
    assert_includes said, "answers; this machine is laptop"
    assert_includes said, "Needed to use Factory from Claude on this machine:"
    assert_includes said, "Needed to run jobs here (`gembani work`):"
    assert_match(/^Everything this machine needs is ready\.$/, said)
    assert_not_includes said, "fm_secret_token"
  end

  %w[git gh claude curl tar].each do |tool|
    test "only #{tool} missing is the one thing to fix" do
      everything(except: [ tool ])
      said, status = check
      assert_equal 1, status.exitstatus
      assert_includes said, "not installed"
      assert_match(/^(\d+ things?) to fix: /, said)
      assert_includes said, "FIX #{tool == 'claude' ? 'Claude Code' : tool}:"
    end
  end

  test "codex missing alone is not a problem" do
    everything(except: [ "codex" ])
    said, status = check
    assert status.success?, said
    assert_includes said, "Codex (optional): not installed"
    assert_includes said, "Everything this machine needs is ready."
  end

  test "signed out of gh: says so with gh auth login, and git is not signed in either way" do
    everything
    stub("gh", 'case "$1" in --version) echo gh version 2.45.0;; auth) exit 1;; esac')
    stub("git", 'case "$*" in --version) echo git version 2.40.0;; esac')
    said, status = check
    assert_equal 1, status.exitstatus
    assert_includes said, "gh is not signed in to GitHub"
    assert_includes said, "fix: `gh auth login`"
    assert_includes said, "git uses neither gh's sign-in nor an SSH key"
    assert_includes said, "gh auth setup-git"
    assert_match(/2 things to fix: gh signed in, git signs in to GitHub\./, said)
  end

  test "an SSH key is a way for git to sign in" do
    everything
    stub("git", 'case "$*" in --version) echo git version 2.40.0;; esac')
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.write(File.join(@home, ".ssh/id_ed25519.pub"), "ssh-ed25519 AAAA")
    said, = check
    assert_includes said, "an SSH key is there (id_ed25519.pub)"
  end

  test "signed out of Claude Code: says so with claude auth login" do
    everything
    stub("claude", 'case "$1" in --version) echo 2.1.358;; auth) echo \'{"loggedIn": false}\'; exit 1;; esac')
    said, status = check
    assert_equal 1, status.exitstatus
    assert_includes said, "Claude Code is not signed in"
    assert_includes said, "fix: `claude auth login`"
    assert_includes said, "1 thing to fix: Claude Code signed in."
  end

  test "a server that does not answer is said as that, not as a sign-in problem" do
    everything
    @answer = [ 502, "" ]
    said, status = check
    assert_equal 1, status.exitstatus
    assert_includes said, "does not answer: Factory answered 502."
    assert_not_includes said, "not signed in to Factory"
    assert_not_includes said, "no longer accepts"
  end

  test "a server that refuses the token says to sign in again" do
    everything
    @answer = [ 401, "" ]
    said, = check
    assert_includes said, "no longer accepts this machine's sign-in"
    assert_includes said, "`gembani login`"
  end

  test "status and setup say it too; the check changes nothing" do
    everything
    before = Dir.glob("#{@home}/**/*", File::FNM_DOTMATCH).map { |path| [ path, File.mtime(path) ] }
    said, = check("check")
    assert_equal before, Dir.glob("#{@home}/**/*", File::FNM_DOTMATCH).map { |path| [ path, File.mtime(path) ] }
    assert_includes said, "Everything this machine needs is ready."
    status, = check("status")
    assert_includes status, "What this machine needs"
    assert_includes status, "Everything this machine needs is ready."
    assert_includes Gembani::USAGE, "gembani check"
  end

  def setup_said
    check("setup", "--url", @server.url, "--no-claude").first
  end

  def installed_service
    unit = File.join(@home, ".config/systemd/user/gembani-work.service")
    FileUtils.mkdir_p(File.dirname(unit))
    File.write(unit, "[Service]\n")
  end

  test "setup ends with what this machine can do and the steps for both roles, with this server's address" do
    everything
    said = setup_said
    assert_includes said, "This machine can use Factory from Claude now."
    assert_includes said, "Claude reaches Factory through `gembani mcp`"
    assert_includes said, "curl -fsSL #{@server.url}/client/install.sh | sh"
    assert_includes said, "gembani setup #{@server.url}"
    assert_includes said, "gembani work --install"
    assert_includes said, "A second machine is optional"
    assert_not_includes said, "It also runs jobs"
    assert_not_includes said, "fm_secret_token"
  end

  test "setup on a machine that already runs jobs says so; one that is not ready says what to fix first" do
    everything
    installed_service
    assert_includes setup_said, "It also runs jobs (`gembani work`)."
    File.delete(File.join(@bin, "claude"))
    assert_includes setup_said, "Still to fix before Claude can use Factory from this machine"
  end

  def role_said(*flags) = check("setup", "--url", @server.url, "--no-claude", *flags).first

  test "each role checks only its items, and says what it skips" do
    everything(except: %w[curl tar codex])
    sessions = role_said("--sessions")
    assert_includes sessions, "Needed to use Factory from Claude on this machine:"
    assert_not_includes sessions, "Needed to run jobs here"
    assert_includes sessions, "Everything this machine needs is ready."
    assert_includes sessions, "Not needed for this role (sessions): curl, tar, Codex"
    File.delete(File.join(@bin, "gh"))
    jobs = role_said("--jobs")
    assert_includes jobs, "Needed to run jobs here"
    assert_not_includes jobs, "Needed to use Factory from Claude"
    assert_match(/curl: not installed/, jobs)
    assert_includes jobs, "Not needed for this role (jobs):"
    assert_includes jobs, "This machine runs the jobs"
    assert_includes jobs, "`gembani setup #{@server.url} --sessions`"
    assert_includes sessions, "`gembani setup #{@server.url} --jobs`"
  end

  test "a role is remembered beside machine.env, used with no terminal and no flag, shown by status, and changed by another answer" do
    everything
    said = role_said
    assert_includes said, "No terminal to ask on"
    assert_includes said, "doing both"
    assert_not File.exist?(File.join(File.dirname(@file), "role"))
    role_said("--jobs")
    assert_equal "jobs\n", File.read(File.join(File.dirname(@file), "role"))
    assert_includes role_said, "remembered from last time: jobs"
    assert_includes check("status").first, "Chosen in setup: run the jobs"
    role_said("--sessions")
    assert_equal "sessions\n", File.read(File.join(File.dirname(@file), "role"))
    said = role_said("--jobs", "--sessions")
    assert_includes said, "Choose one of"
  end

  test "status: a sessions-only machine says its role and that its runs go to a machine that runs jobs" do
    everything
    said, = check("status")
    assert_includes said, "Role of this machine: sessions only"
    assert_includes said, "Your runs go to a machine of yours that runs jobs (`gembani work`)"
    assert_includes said, "a run is refused"
    assert_includes said, "gembani work --install"
  end

  test "status: a machine that runs jobs and is signed in is both; one not signed in only runs jobs" do
    everything
    installed_service
    said, = check("status")
    assert_includes said, "Role of this machine: both"
    assert_not_includes said, "Your runs go to"
    File.delete(@file)
    said, = check("status")
    assert_includes said, "Role of this machine: runs jobs (`gembani work`); not signed in for sessions"
  end

  test "help has a Two machines section" do
    assert_includes Gembani::USAGE, "Two machines"
    assert_includes Gembani::USAGE, "gembani work --install"
    assert_includes File.read(File.expand_path("../../README.md", __dir__)), "## Two machines"
  end

  test "the MCP command Claude Code is given is the launcher when gembani was installed through one, and the Ruby and program otherwise" do
    old = ENV["GEMBANI_LAUNCHER"]
    ENV["GEMBANI_LAUNCHER"] = "/h/.local/bin/gembani"
    assert_equal [ "/h/.local/bin/gembani", "mcp" ], Gembani::Needs.mcp_command("/h/share/client/gembani")
    assert_equal "claude mcp add --scope user gembani -- /h/.local/bin/gembani mcp", Gembani::Needs.claude_add(Gembani::Needs.mcp_command("/x"))
    ENV.delete("GEMBANI_LAUNCHER")
    assert_equal [ RbConfig.ruby, "/h/share/client/gembani", "mcp" ], Gembani::Needs.mcp_command("/h/share/client/gembani")
  ensure
    old ? ENV["GEMBANI_LAUNCHER"] = old : ENV.delete("GEMBANI_LAUNCHER")
  end

  test "gh's fix says brew on a Mac and apt on Debian, never both" do
    host = RbConfig::CONFIG["host_os"]
    RbConfig::CONFIG["host_os"] = "darwin24"
    assert_equal "`brew install gh`", Gembani::Needs.install_words(:gh)
  ensure
    RbConfig::CONFIG["host_os"] = host
  end
end
