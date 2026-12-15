require_relative "../test_helper"

# The gembani skill: Lab serves its text at /client/skills/gembani (skills/gembani/SKILL.md
# stays in Lab); the client downloads it, and `gembani setup` and `gembani skill` install it
# where Claude Code and Codex read skills, `gembani update` refreshes it, and a copy its
# person changed is never put over. The program runs for real, against a fake server, in a
# home of its own.
class GembaniSkillTest < ClientTest
  SKILL = <<~TEXT.freeze
    ---
    name: gembani
    description: How to work with Factory. Use when a task is about Factory's projects.
    ---
    # Working with Factory through gembani

    Ask `lab_overview` first.
  TEXT

  def setup
    @skill = SKILL
    @server = FakeServer.new { |*request| answer(*request) }
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    @client = File.join(@sandbox, "bin", "gembani") # an installed copy, not this checkout
    FileUtils.mkdir_p([ File.dirname(@file), File.dirname(@client) ])
    FileUtils.cp(PROGRAM, @client)
    # A PATH with ruby and git, and neither claude nor codex: which agents are here is the test's to say.
    path = [ File.dirname(RbConfig.ruby), *ENV["PATH"].split(":").select { |directory| File.executable?(File.join(directory, "git")) }.first(1), "/usr/bin", "/bin" ].uniq
    assert path.none? { |directory| File.executable?(File.join(directory, "codex")) }, "this PATH must not have codex on it"
    @environment = { "HOME" => @home, "GEMBANI_ENV" => @file, "GEMBANI_SOURCE" => File.join(@home, "source"), "PATH" => path.join(":"),
                     "CLAUDE_CONFIG_DIR" => nil, "CODEX_HOME" => nil, "PANEYARD_URL" => nil, "DISPLAY" => nil }
    @claude = File.join(@home, ".claude/skills/gembani/SKILL.md")
    @codex = File.join(@sandbox, "codex/skills/gembani/SKILL.md")
  end

  def teardown
    @server.stop
  end

  test "setup installs the skill for Claude Code, and for Codex only where Codex is; a copy that is current is said to be" do
    said = client("setup", "--url", @server.url, "GEMBANI_TOKEN" => "fm_laptop")
    assert_match "Connected to #{@server.url} as laptop", said
    assert_match "Wrote the gembani skill for Claude Code: #{@claude}.", said
    assert_match "Codex is not on this machine: no skill was written for it.", said
    assert_equal SKILL, File.read(@claude)
    assert_not File.exist?(File.join(@home, ".codex")), "nothing is made for an agent that is not here"

    said = client("skill", "CODEX_HOME" => File.join(@sandbox, "codex"))
    assert_match "The gembani skill for Claude Code is current: #{@claude}.", said
    assert_match "Wrote the gembani skill for Codex: #{@codex}.", said
    assert_match "Codex is not connected to Factory's tools by gembani: to use the skill there, `codex mcp add gembani -- ", said
    assert_equal SKILL, File.read(@codex)

    File.write(File.join(@sandbox, "codex/config.toml"), "[mcp_servers.gembani]\ncommand = \"gembani\"\n")
    assert_no_match "codex mcp add", client("skill", "CODEX_HOME" => File.join(@sandbox, "codex"))

    said = client("setup", "--url", @server.url, "--no-claude", "GEMBANI_TOKEN" => "fm_laptop")
    assert_no_match "for Claude Code", said, "--no-claude leaves Claude Code alone, its skill too"
  end

  test "update refreshes the skill gembani wrote, leaves a copy its person changed or made, and logout removes none" do
    File.write(@file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=fm_laptop\n")
    codex = { "CODEX_HOME" => File.join(@sandbox, "codex") }
    @skill = SKILL.sub("# Working with Factory through gembani", "# An older skill")
    client("skill", **codex)
    assert_equal @skill, File.read(@claude)
    assert_equal @skill, File.read(@codex)

    @skill = SKILL
    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "1.9"'))
    said = client("update", **codex)
    assert_match "Updated gembani from 1.9 to #{Gembani::VERSION}", said
    assert_match "Updated the gembani skill for Claude Code: #{@claude}.", said
    assert_match "Updated the gembani skill for Codex: #{@codex}.", said
    assert_equal SKILL, File.read(@claude)
    assert_equal SKILL, File.read(@codex)

    mine = SKILL + "\nMy own note.\n"
    File.write(@codex, mine)
    @skill = SKILL + "\nA newer line from the server.\n"
    said = client("update", **codex)
    assert_match "is the server's current version: nothing to update", said, "the skill is refreshed even when the program is current"
    assert_match "Updated the gembani skill for Claude Code: #{@claude}.", said
    assert_match "#{@codex} was changed here, or did not come from gembani: it is left as it is. To take gembani's, move it away and run `gembani skill`.", said
    assert_equal @skill, File.read(@claude)
    assert_equal mine, File.read(@codex)

    # A skill of that name gembani never wrote, on a machine set up afresh.
    FileUtils.rm_f(File.join(@home, ".local/share/gembani/skills.json"))
    File.write(@claude, "---\nname: gembani\ndescription: mine\n---\n")
    said = client("skill")
    assert_match "#{@claude} was changed here, or did not come from gembani: it is left as it is.", said
    assert_equal "---\nname: gembani\ndescription: mine\n---\n", File.read(@claude)

    assert_match "laptop is signed out", client("logout", **codex)
    assert File.exist?(@claude) && File.exist?(@codex), "signing out removes nothing the person has"
  end

  private

  def answer(method, path, head, _body)
    case "#{method} #{path}"
    when "GET /client/version" then [ 200, { program: "gembani", version: Gembani::VERSION, oldest: "2.0" } ]
    when "GET /client/gembani", "GET /client/factory" then [ 200, File.read(PROGRAM) ]
    when "GET /client/skills/gembani" then [ 200, @skill ]
    when "GET /client/skills/other" then [ 404, "" ]
    else
      return [ 401, "" ] unless head.include?("Bearer fm_laptop")

      [ 200, { machine: "laptop", repositories: [] } ]
    end
  end

  def client(*arguments, **environment)
    said, status = Open3.capture2e(@environment.merge(environment.transform_keys(&:to_s)), "ruby", @client, *arguments)
    assert status.success?, said
    said
  end
end
