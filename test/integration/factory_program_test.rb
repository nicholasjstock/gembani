require_relative "../test_helper"
require "open3"
require "socket"

# bin/gembani: the one program on a machine. Its copy of each project's source,
# its local MCP server with the `source` tool, and its setup.
class FactoryProgramTest < ClientTest
  def setup
    @origin = File.join(@sandbox, "github.git")
    system("git", "init", "--quiet", "--bare", "--initial-branch=main", @origin, exception: true)
    @work = File.join(@sandbox, "work")
    system("git", "clone", "--quiet", @origin, @work, err: File::NULL, exception: true)
    @first = commit("README.md" => "one")
    @projects = [ { name: "sim", origin: @origin, base_branch: "main", branches: [] } ]
    @seen = []
    @server = FakeServer.new { |*request| answer(*request) }
    @file = File.join(@sandbox, "machine.env")
    @source = File.join(@sandbox, "source")
    @home = File.join(@sandbox, "home") # never the real one: the program moves what an older version kept there
    FileUtils.mkdir_p(@home)
    @client_env = { "HOME" => @home, "GEMBANI_ENV" => @file, "GEMBANI_SOURCE" => @source, "CLAUDE_CONFIG_DIR" => nil, "CODEX_HOME" => nil, "PATH" => tools_without_gh }
    %w[URL TOKEN ENV SOURCE PREVIEWS FOLLOW_SECONDS].each { |name| @client_env["GEMBANI_#{name}"] ||= nil; @client_env["FACTORY_#{name}"] = nil }
    File.write(@file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=fm_good\n")
  end

  def teardown
    @server.stop
  end

  test "the local MCP server adds a source tool, answered on the machine from its own clone at origin's base" do
    listed, called = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" },
      { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "source", arguments: { project: "sim" } } })
    assert_equal %w[get source preview preview_list preview_stop preview_log checkout checkout_list checkout_remove], listed.dig("result", "tools").map { |tool| tool["name"] }
    project = only(called.dig("result", "structuredContent", "projects"))
    assert_equal [ "sim", File.join(@source, "sim"), @first ], project.values_at("project", "path", "commit")
    assert_equal "one", File.read(File.join(@source, "sim", "README.md"))
    assert_empty `git -C #{project["path"]} branch --format='%(refname)'`.lines.grep(/refs\/heads/), "no local branch to fall behind"
    assert_equal [ "POST /mcp" ], @seen.map(&:first) - [ "GET /machine/repositories" ], "the source call itself never went to the server's MCP"
    assert_equal [ "Bearer fm_good" ], @seen.map(&:last).uniq

    refused = only(mcp({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "source", arguments: { project: "other" } } }))
    assert refused.dig("result", "isError")
    assert_match "No project other here: sim", refused.dig("result", "content", 0, "text")
  end

  test "sync follows origin, leaves a copy somebody changed as it is, and still answers from what it has when the server is away" do
    assert_match "sim: #{File.join(@source, 'sim')} (main at #{@first[0, 12]})", factory("sync")
    second = commit("README.md" => "two", "more.txt" => "x")
    assert_match "main at #{second[0, 12]}", factory("sync")
    assert_equal "two", File.read(File.join(@source, "sim", "README.md"))

    File.write(File.join(@source, "sim", "README.md"), "mine")
    commit("README.md" => "three")
    said = factory("sync")
    assert_match "main at #{second[0, 12]}", said
    assert_match "changes somebody made here, so it was left as it is", said
    assert_equal "mine", File.read(File.join(@source, "sim", "README.md"))

    @server.stop
    away = only(mcp({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "source", arguments: {} } }))
    assert_equal [ "sim" ], away.dig("result", "structuredContent", "projects").map { |project| project["project"] }
    assert_match "could not be reached", away.dig("result", "structuredContent", "note")
  end

  test "a machine that cannot read a GitHub address over HTTPS is tried over SSH, and told plainly when neither works" do
    @projects = [ { name: "sim", origin: "https://github.com/nobody-at-all/no-such-repository.git", base_branch: "main", branches: [] } ]
    fake = File.join(@sandbox, "bin")
    FileUtils.mkdir_p(fake)
    File.write(File.join(fake, "git"), "#!/bin/sh\necho \"$*\" >> #{@sandbox}/git.log\necho 'fatal: no' >&2\nexit 128\n")
    File.chmod(0o755, File.join(fake, "git"))
    said, = Open3.capture2e(@client_env.merge("PATH" => "#{fake}:#{@client_env['PATH']}"), "ruby", program, "sync")
    assert_match "sim: #{File.join(@source, 'sim')} (not cloned: this machine's git cannot read it)", said
    assert_match "gh auth setup-git", said
    tried = File.readlines(File.join(@sandbox, "git.log")).grep(/clone/).map { |line| line.split[-2] }
    assert_equal [ "https://github.com/nobody-at-all/no-such-repository.git", "git@github.com:nobody-at-all/no-such-repository.git" ], tried
  end

  test "while a session is open its copy follows origin by itself, as soon as the server knows the base moved" do
    assert_match "main at #{@first[0, 12]}", factory("sync")
    second = commit("README.md" => "two")
    @projects.first[:base_commit] = second
    Open3.popen2(@client_env.merge("GEMBANI_FOLLOW_SECONDS" => "0.2"), "ruby", program, "mcp") do |input, _, _|
      wait_until("the follow to bring README.md to two", timeout: 4) { File.read(File.join(@source, "sim", "README.md")) == "two" }
      input.close
    end
    assert_equal "two", File.read(File.join(@source, "sim", "README.md")), "nobody asked: it had fetched a moment before, and followed anyway"
    assert_not_includes @seen.map(&:first), "POST /mcp"
  end

  test "setup finds out once that git cannot read a private repository, says how to sign git in, and does not say all is ready" do
    private_origin = File.join(@sandbox, "private.git")
    @projects += %w[secret hidden].map { |name| { name: name, origin: private_origin, base_branch: "main", branches: [] } }
    tools = tools_without_gh
    environment = @client_env.merge("GEMBANI_TOKEN" => "fm_good", "PATH" => tools)
    said, status = Open3.capture2e(environment, "ruby", program, "setup", "--url", @server.url, "--no-claude")
    assert status.success?, said
    assert_equal 1, said.scan("GitHub: this machine's git cannot read 2 repositories of your projects, so secret, hidden are not cloned.").size, said
    assert_equal 1, said.scan("gh auth login\n").size, "the how is said once, not once per repository"
    assert_operator said.index("gh auth setup-git"), :<, said.index("  sim: "), "a step of its own, before cloning"
    assert_match "gh (GitHub's command line) is not installed: #{Gembani::Needs.install_words(:gh)}.", said
    assert_match "main at #{@first[0, 12]}", said, "what it can read is cloned"
    assert_match(/Setup is not finished: 2 of 3 projects were not cloned \(secret, hidden\)\. To get them: install gh .*`gh auth login` and `gh auth setup-git` \(or add an SSH key\), then `gembani sync`\.\n\z/, said)
    assert_no_match "can use Factory from Claude now", said

    status_said, = Open3.capture2e(environment, "ruby", program, "status")
    assert_match "so secret, hidden are not cloned.", status_said
    assert_match "Then: gembani sync", status_said

    File.write(File.join(tools, "gh"), "#!/bin/sh\necho called >> #{@sandbox}/gh.log\n", perm: 0o755)
    said, = Open3.capture2e(environment, "ruby", program, "sync")
    assert_match "Sign git in with gh", said
    assert_no_match "not installed", said
    assert_not File.exist?(File.join(@sandbox, "gh.log")), "gembani neither runs gh nor signs anything in"

    system("git", "clone", "--quiet", "--bare", @origin, private_origin, exception: true) # signed in now
    said, = Open3.capture2e(environment, "ruby", program, "setup", "--url", @server.url, "--no-claude")
    assert_match "GitHub: this machine's git can read the projects' repositories.", said
    assert_match "This machine can use Factory from Claude now.", said
    assert_no_match "not cloned", said
  end

  test "setup saves where the server is and the token for the owner alone, fetches the source, and never shows the token" do
    FileUtils.rm_f(@file)
    said, status = Open3.capture2e(@client_env.merge("GEMBANI_TOKEN" => "fm_good"), "ruby", program, "setup", "--url", "#{@server.url}/", "--no-claude")
    assert status.success?, said
    assert_match "Connected to #{@server.url} as laptop", said
    assert_match "sim: ", said
    assert_no_match "fm_good", said
    assert_equal "600", format("%o", File.stat(@file).mode & 0o777)
    assert_match "main at #{@first[0, 12]}", factory("status")

    said, status = Open3.capture2e(@client_env.merge("FACTORY_TOKEN" => "fm_wrong"), "ruby", program, "setup", "--url", "#{@server.url}", "--no-claude")
    assert_not status.success?, "a token given by its old name is still used"
    assert_match "refused this machine's token", said
    said, status = Open3.capture2e(@client_env.merge("GEMBANI_TOKEN" => "fm_good", "FACTORY_TOKEN" => "fm_wrong"), "ruby", program, "sync")
    assert status.success?, "GEMBANI_ is read before FACTORY_: #{said}"
    said, status = Open3.capture2e(@client_env.merge("GEMBANI_TOKEN" => "fm_wrong"), "ruby", program, "setup", "--url", "#{@server.url}", "--no-claude")
    assert_not status.success?
    assert_match "refused this machine's token", said
    assert_no_match "fm_", said
  end

  test "its first run moves what factory kept into gembani's places, once, leaving links, and nothing else there moves" do
    config = File.join(@home, ".config/factory")
    data = File.join(@home, ".local/share/factory")
    FileUtils.mkdir_p([ config, File.join(data, "source"), File.join(data, "previews/sim-pr-1-site"), File.join(data, "work/lab"), File.join(data, "repos") ])
    File.write(File.join(config, "machine.env"), "FACTORY_URL=#{@server.url}\nFACTORY_TOKEN=fm_good\n", perm: 0o600)
    File.write(File.join(config, "commands.yml"), "lab: {}\n") # Lab's machine role's, not the client's
    File.write(File.join(data, "previews/sim-pr-1-site/preview.log"), "kept")
    environment = @client_env.merge("GEMBANI_ENV" => nil, "GEMBANI_SOURCE" => nil)

    out, err, status = Open3.capture3(environment, "ruby", program, "sync")
    assert status.success?, err
    moved = { File.join(config, "machine.env") => File.join(@home, ".config/gembani/machine.env"),
              File.join(data, "source") => File.join(@home, ".local/share/gembani/source"),
              File.join(data, "previews") => File.join(@home, ".local/share/gembani/previews") }
    moved.each do |old, new|
      assert_match "gembani: Moved #{old} to #{new} (a link is left at the old place, for now).", err
      assert_equal new, File.readlink(old)
      assert File.exist?(new) && !File.symlink?(new)
    end
    assert_equal "600", format("%o", File.stat(File.join(@home, ".config/gembani/machine.env")).mode & 0o777), "the token stays its owner's alone"
    assert_match "sim: #{File.join(@home, '.local/share/gembani/source/sim')} (main at #{@first[0, 12]})", out, "the moved file signed it in, and the source is kept in the new place"
    assert_equal "kept", File.read(File.join(@home, ".local/share/gembani/previews/sim-pr-1-site/preview.log"))
    assert_equal %w[commands.yml machine.env], Dir.children(config).sort
    assert_not File.symlink?(File.join(config, "commands.yml"))
    assert_equal %w[previews repos source work], Dir.children(data).sort
    assert File.directory?(File.join(data, "work/lab")) && !File.symlink?(File.join(data, "work"))
    assert_no_match "fm_", out + err

    out, err, status = Open3.capture3(environment, "ruby", program, "mcp", stdin_data: JSON.generate({ jsonrpc: "2.0", id: 1, method: "tools/list" }) + "\n")
    assert status.success?
    assert_equal "", err, "once: a second run moves nothing and says nothing"
    assert_equal 1, JSON.parse(only(out.lines))["id"]

    # A machine that has both: the new one is never overwritten, and the old one is left where it is.
    FileUtils.rm_f(File.join(config, "machine.env"))
    File.write(File.join(config, "machine.env"), "FACTORY_URL=http://elsewhere\nFACTORY_TOKEN=fm_old\n")
    _, err, = Open3.capture3(environment, "ruby", program, "sync")
    assert_match "#{File.join(config, 'machine.env')} was left where it is: #{File.join(@home, '.config/gembani/machine.env')} exists already", err
    assert_match "fm_good", File.read(File.join(@home, ".config/gembani/machine.env"))
    assert_match "fm_old", File.read(File.join(config, "machine.env"))
  end

  test "setup connects Claude Code as gembani, then removes the old factory entry, saying when its program is gone" do
    fake = File.join(@sandbox, "fake-bin")
    FileUtils.mkdir_p(fake)
    # Claude Code's own `claude mcp add|remove --scope user NAME`, on $HOME/.claude.json, each call logged in order.
    File.write(File.join(fake, "claude"), <<~RUBY, perm: 0o755)
      #!#{RbConfig.ruby}
      require "json"
      File.open(File.join(ENV["HOME"], "calls.log"), "a") { |log| log.puts ARGV.join(" ") }
      file = File.join(ENV["HOME"], ".claude.json")
      settings = JSON.parse(File.read(file))
      servers = settings["mcpServers"] ||= {}
      _, verb, _, scope, name = ARGV
      abort "only user scope here" unless scope == "user"
      case verb
      when "add" then at = ARGV.index("--"); servers[name] = { "type" => "stdio", "command" => ARGV[at + 1], "args" => ARGV[(at + 2)..], "env" => {} }
      when "remove" then servers.delete(name) or abort("No MCP server found with name: \#{name}")
      end
      File.write(file, JSON.generate(settings))
    RUBY
    File.write(File.join(@home, ".claude.json"), JSON.generate({ "numStartups" => 3,
      "mcpServers" => { "factory" => { "type" => "stdio", "command" => File.join(@home, "bin/factory-mcp"), "args" => [], "env" => {} },
                        "other" => { "type" => "stdio", "command" => "other-mcp", "args" => [] } },
      "projects" => { "/somewhere" => { "mcpServers" => { "factory" => { "command" => "ruby", "args" => [ "/opt/lab/bin/factory", "mcp" ] } } } } }))

    said, status = Open3.capture2e(@client_env.merge("GEMBANI_TOKEN" => "fm_good", "PATH" => "#{fake}:#{@client_env['PATH']}"), "ruby", program, "setup",
      "--url", "#{@server.url}")
    assert status.success?, said
    assert_match "Claude Code's \"factory\" MCP server runs #{File.join(@home, 'bin/factory-mcp')}, which no longer exists: it is replaced by \"gembani\".", said
    assert_match "Claude Code is connected: new sessions have Factory's tools, as mcp__gembani__*", said
    assert_match "Removed Claude Code's old \"factory\" MCP server", said
    assert_match "Claude Code also has an old \"factory\" MCP server in /somewhere (/opt/lab/bin/factory): there, `claude mcp remove --scope local factory`.", said
    assert_equal [ "mcp add --scope user gembani -- #{RbConfig.ruby} #{program} mcp", "mcp remove --scope user factory" ],
      File.readlines(File.join(@home, "calls.log"), chomp: true).grep(/\Amcp/), "the new entry is written before the old one goes"
    settings = JSON.parse(File.read(File.join(@home, ".claude.json")))
    assert_equal %w[gembani other], settings["mcpServers"].keys.sort
    assert_equal [ RbConfig.ruby, [ program, "mcp" ] ], settings.dig("mcpServers", "gembani").values_at("command", "args")
    assert settings.dig("projects", "/somewhere", "mcpServers", "factory"), "a project's own entry is only named"
    assert_equal 3, settings["numStartups"]

    File.write(File.join(@home, "calls.log"), "")
    said, status = Open3.capture2e(@client_env.merge("PATH" => "#{fake}:#{@client_env['PATH']}"), "ruby", program, "setup", "--url", "#{@server.url}")
    assert status.success?, said
    assert_equal [ "mcp remove --scope user gembani", "mcp add --scope user gembani -- #{RbConfig.ruby} #{program} mcp" ],
      File.readlines(File.join(@home, "calls.log"), chomp: true).grep(/\Amcp/), "again: gembani's entry is written afresh, and nothing old is left to remove"
    assert_no_match "Removed", said

    File.write(File.join(fake, "claude"), "#!/bin/sh\necho \"$*\" >> \"$HOME/calls.log\"\necho 'it broke' >&2\nexit 1\n")
    File.write(File.join(@home, ".claude.json"), JSON.generate({ "mcpServers" => { "factory" => { "command" => RbConfig.ruby, "args" => [ "/gone/factory", "mcp" ] } } }))
    said, = Open3.capture2e(@client_env.merge("PATH" => "#{fake}:#{@client_env['PATH']}"), "ruby", program, "setup", "--url", "#{@server.url}")
    assert_match "Claude Code could not be connected: it broke", said
    assert_match "Its old \"factory\" entry was left as it is.", said
    assert_no_match "remove --scope user factory", File.read(File.join(@home, "calls.log")), "never removed before the new one is written"
  end

  private

  def program = PROGRAM

  # A PATH with git and ruby and no gh, claude or codex (nor a version manager's shim for them), whatever this
  # machine has: each one `setup` and `status` ask is a process, and a shim for node starts dozens more.
  def tools_without_gh
    tools = File.join(@sandbox, "tools")
    return tools if File.directory?(tools)

    FileUtils.mkdir_p(tools)
    git = ENV["PATH"].split(":").map { |directory| File.join(directory, "git") }.find { |file| File.executable?(file) }
    File.symlink(git, File.join(tools, "git"))
    File.symlink(RbConfig.ruby, File.join(tools, "ruby"))
    tools
  end

  def commit(files)
    files.each { |name, text| File.write(File.join(@work, name), text) }
    system("git", "-C", @work, "add", "-A", exception: true)
    system("git", "-C", @work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "change", exception: true)
    system("git", "-C", @work, "push", "--quiet", "origin", "HEAD:main", err: File::NULL, exception: true)
    `git -C #{@work} rev-parse HEAD`.strip
  end

  def factory(*arguments)
    said, status = Open3.capture2e(@client_env, "ruby", program, *arguments)
    assert status.success?, said
    said
  end

  def mcp(*messages)
    out, status = Open3.capture2(@client_env, "ruby", program, "mcp", stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
    assert status.success?
    out.lines.map { |line| JSON.parse(line) }
  end

  def answer(method, path, head, body)
    request = "#{method} #{path}"
    @seen << [ request, head[/Authorization: (.*)\r/, 1] ]
    return [ 401, "" ] unless head.include?("Bearer fm_good")
    return [ 200, { machine: "laptop", repositories: @projects } ] if request == "GET /machine/repositories"

    [ 200, { jsonrpc: "2.0", id: JSON.parse(body)["id"], result: { tools: [ { name: "get" } ] } } ]
  end
end
