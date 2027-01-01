require_relative "../test_helper"
require_relative "../support/machine_fakes"
require_relative "../support/environment_fakes"
require "shellwords"
require "yaml"

# The machine wire as shared cases (wire/README.md): every file under wire/cases is run against
# the real agent (Gembani::MachineRole::Agent) or the real client program, in a world built from
# real git in a temporary directory, with the stand-in Factory server, Paneyard and `gh`. What
# the agent sent, and what it changed, must be exactly what the case says; the same command
# handed out again must change and say nothing new; and each case must fail when any one field
# of what it expects is changed.
module WireCases
  WIRE = File.join(ROOT, "wire")
  BINDING = /\A\$[a-z_][a-z0-9_]*\z/.freeze

  def self.files
    Dir[File.join(WIRE, "cases", "**", "*.yml")].sort
  end

  def self.load(file)
    YAML.safe_load_file(file)
  end

  # Whether this client is within the versions a case says it holds for.
  def self.current?(data)
    version = Gem::Version.new(Gembani::VERSION)
    (data["since"].nil? || version >= Gem::Version.new(data["since"].to_s)) && (data["until"].nil? || version < Gem::Version.new(data["until"].to_s))
  end

  def self.commands(data)
    list = data["commands"] || (data["command"] ? [ data["command"] ] : [])
    list.each_with_index.map { |command, at| { "key" => "cmd-#{at + 1}" }.merge(command) }
  end

  # A command matches a case when its op is the case's and its arguments have exactly the
  # keys the case's have: a command with a key no case has matches none.
  def self.matches?(data, command)
    commands(data).any? { |own| own["op"] == command["op"] && own["arguments"].keys.sort == command["arguments"].keys.sort }
  end

  def self.each_value(value, &block)
    case value
    when Hash then value.each_value { |inner| each_value(inner, &block) }
    when Array then value.each { |inner| each_value(inner, &block) }
    else yield value
    end
  end

  def self.strings(value)
    found = []
    each_value(value) { |inner| found << inner if inner.is_a?(String) }
    found
  end

  # The names a case binds, in command arguments: each gets a value of its own here.
  def self.bound_names(value) = strings(value).grep(BINDING).uniq

  # What differs between what a case expects and what happened; empty when they are the same.
  # A `$name` binds the first value seen and must be that value after.
  def self.mismatches(expected, actual, bindings, path = "")
    if expected.is_a?(String) && expected.match?(BINDING)
      return [] unless bindings.key?(expected) ? bindings[expected] != actual : !bindings.store(expected, actual)

      [ "#{path}: #{expected} was #{bindings[expected].inspect}, not #{actual.inspect}" ]
    elsif expected.is_a?(Hash) && actual.is_a?(Hash)
      problems = (expected.keys | actual.keys).reject { |key| expected.key?(key) && actual.key?(key) }.map { |key| "#{path}/#{key}: #{expected.key?(key) ? 'missing' : 'unexpected'}" }
      problems + (expected.keys & actual.keys).flat_map { |key| mismatches(expected[key], actual[key], bindings, "#{path}/#{key}") }
    elsif expected.is_a?(Array) && actual.is_a?(Array)
      problems = expected.size == actual.size ? [] : [ "#{path}: #{expected.size} expected, #{actual.size} happened" ]
      problems + expected.zip(actual).first([ expected.size, actual.size ].min).flat_map.with_index { |(want, got), at| mismatches(want, got, bindings, "#{path}[#{at}]") }
    else
      expected.class == actual.class && expected == actual ? [] : [ "#{path}: expected #{expected.inspect}, got #{actual.inspect}" ]
    end
  end

  # Every copy of `value` with one thing changed: a field's value, a key removed or added, an
  # element removed, added or moved.
  def self.mutants(value, &block)
    return enum_for(:mutants, value) unless block

    case value
    when Hash
      yield value.merge("mutant" => "x")
      value.each do |key, inner|
        yield value.reject { |other, _| other == key }
        mutants(inner) { |changed| yield value.merge(key => changed) }
      end
    when Array
      yield value + [ "mutant" ]
      value.each_index do |at|
        yield value.reject.with_index { |_, other| other == at }
        mutants(value[at]) { |changed| yield value.dup.tap { |copy| copy[at] = changed } }
      end
      value.each_cons(2).with_index { |(one, two), at| yield value.dup.tap { |copy| copy[at], copy[at + 1] = two, one } unless one == two }
    when String then yield(value.match?(BINDING) ? "mutated" : "#{value}~")
    when Integer then yield value + 1
    when true, false then yield !value
    when nil then yield "x"
    end
  end
end

# What the agent talks to over `gh`: a stand-in that keeps the PR table in a file.
GH_STAND_IN = <<~'RUBY'
  require "json"
  FILE = %<file>s
  FIELDS = %w[number url state isDraft baseRefName headRefName headRefOid mergeCommit]
  state = JSON.parse(File.read(FILE))
  args = ARGV.dup
  stop = ->(text) { $stderr.puts(text); exit 1 }
  sub = args.first(2).join(" ")
  stop.("gh: #{state['fails'][sub]}") if state["fails"][sub]
  flag = ->(name) { args[args.index(name) + 1] }
  repository = args.include?("-R") ? flag.("-R") : nil
  stop.("GraphQL: Could not resolve to a Repository with the name '#{repository}'.") if repository && repository != state["repository"]
  prs = state["prs"]
  find = ->(number) { prs.find { |pr| pr["number"] == number.to_i } or stop.("no pull requests found for ##{number}") }
  case sub
  when "--version" then puts "gh version 2.0.0 (example)"
  when "auth status" then exit(state["signed_in"] ? 0 : 1)
  when "api user" then puts state["login"]
  when "pr list"
    puts JSON.generate(prs.select { |pr| pr["headRefName"] == flag.("--head") && pr["state"] == "OPEN" }.map { |pr| pr.slice(*FIELDS) })
  when "pr create"
    head = flag.("--head")
    oid = `git -C #{state['origin'].inspect} rev-parse --verify refs/heads/#{head} 2>/dev/null`.strip
    stop.("pull request create failed: head branch #{head} is not on GitHub") if oid.empty?
    number = (prs.map { |pr| pr["number"] }.max || 0) + 1
    url = "https://github.com/#{repository}/pull/#{number}"
    prs << { "number" => number, "url" => url, "state" => "OPEN", "isDraft" => args.include?("--draft"), "baseRefName" => flag.("--base"), "headRefName" => head,
             "headRefOid" => oid, "mergeCommit" => nil, "title" => flag.("--title"), "body" => flag.("--body") }
    puts url
  when "pr view" then puts JSON.generate(find.(args[2]).slice(*FIELDS))
  when "pr ready" then find.(args[2])["isDraft"] = false
  when "pr edit"
    pr = find.(args[2])
    pr["baseRefName"] = flag.("--base") if args.include?("--base")
    pr["body"] = File.read(flag.("--body-file")) if args.include?("--body-file")
  when "pr close"
    pr = find.(args[2])
    pr["state"] = "CLOSED"
    pr["comment"] = flag.("--comment")
  when "pr merge"
    pr = find.(args[2])
    stop.("Pull request ##{pr['number']} head commit does not match") unless pr["headRefOid"] == flag.("--match-head-commit")
    pr.merge!("state" => "MERGED", "mergeCommit" => { "oid" => state["merges_as"] })
  else stop.("fake gh: nothing for #{args.join(' ')}")
  end
  File.write(FILE, JSON.generate(state))
RUBY

# Paneyard as a case's world says: the runs there are, and what a run queued here becomes.
class WirePaneyard < FakeMachinePaneyard
  MUTATING = %w[queue_run cancel_run close_session register_workspace send_session_message].freeze
  attr_accessor :becomes, :commit, :candidates, :job_branches, :forge

  def changes
    calls.select { |name, _| MUTATING.include?(name) }.map { |name, arguments| { "call" => name, "arguments" => arguments } }
  end

  private

  def tool(name, arguments)
    payload, error = super
    return [ payload, error ] unless name == "queue_run" && !error && !payload["duplicate"]

    id = "run-new-#{runs.keys.grep(/\Arun-new-/).size + 1}"
    runs[id] = runs.delete(payload["runId"]).merge("runId" => id)
    ends = becomes.to_h
    if ends["files"]
      finish(id, files: ends["files"], outcome: ends["ends"] || "done")
      runs[id]["handoff"]["commit"] = commit if commit
    elsif ends["status"]
      update(id, ends)
    end
    if candidates && runs[id]["handoff"] # as Paneyard says it, with what stays on the machine beside it
      runs[id]["handoff"]["candidates"] = candidates
      runs[id].merge!("transcriptTail" => [ "private" ], "lastScreen" => "private", "promptPath" => "/private/prompt.md", "transcripts" => [ "private" ])
    end
    land_branches(runs[id]["arguments"]["workspace"])
    [ payload.merge("runId" => id), error ]
  end

  # The job's branches, in the checkouts of the workspace's repositories (the workspace's own, as made for it): `branches`
  # of the queued run, { repository => { branch => commit } }.
  def land_branches(workspace)
    found = workspaces.find { |each| each["name"] == workspace } or return
    list = found["repositories"] || [ { "name" => File.basename(found["repositoryPath"].to_s), "repositoryPath" => found["repositoryPath"] } ]
    job_branches.to_h.each do |name, branches|
      path = list.find { |each| each["name"] == name }&.fetch("repositoryPath")
      branches.each { |branch, commit| system("git", "-C", path, "fetch", "--quiet", forge, "#{commit}:refs/heads/#{branch}", exception: true) }
    end
  end
end

# What Movement is to the agent when a newer gembani is there and nothing else runs in Paneyard.
WaitingMovement = Struct.new(:found) do
  def newer = found
  def busy = 0
end

class WireCasesTest < ClientTest
  Role = Gembani::MachineRole
  IDENTITY = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com",
               "GIT_AUTHOR_DATE" => "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE" => "2026-01-01T00:00:00Z" }.freeze

  def setup
    @kept_env = (IDENTITY.keys + %w[PATH]).map { |key| [ key, ENV[key] ] }.to_h
    ENV.update(IDENTITY) # the machine's own git identity, for the merges it makes
    @git = ENV["PATH"].split(File::PATH_SEPARATOR).map { |directory| File.join(directory, "git") }.find { |file| File.executable?(file) }
    @servers = []
  end

  def teardown
    Dir[File.join(@sandbox.to_s, "checks", "*", "{pid,command.pid}")].each do |file|
      Process.kill("KILL", -Integer(File.read(file).strip))
    rescue SystemCallError, ArgumentError
      nil
    end
    @servers&.each(&:stop)
    ENV.update(@kept_env)
    ENV.delete("GEMBANI_STATE")
  end

  WireCases.files.each do |file|
    test(file.delete_prefix("#{WireCases::WIRE}/cases/").delete_suffix(".yml")) do
      data = WireCases.load(file)
      skip "holds for #{data['since'] || 'every version'} to #{data['until'] || 'now'}" unless WireCases.current?(data)

      actual, expected = data["kind"] == "call" ? call_case(data) : command_case(data)
      puts YAML.dump(actual, line_width: -1) if ENV["WIRE_SHOW"]
      assert_equal [], WireCases.mismatches(expected, actual, { "$client_version" => Gembani::VERSION }.merge(@bound.to_h)), "what happened is not what the case says"
      WireCases.mutants(expected).each do |changed|
        refute_empty WireCases.mismatches(changed, actual, { "$client_version" => Gembani::VERSION }.merge(@bound.to_h)), "the case still holds with this changed: #{changed.inspect[0, 300]}"
      end
    end
  end

  # The server's own half: FakeFactory, over real HTTP, is asked the same by the same program, and what
  # the program asked and printed is what the case says. (The exchanges a case holds for the server's
  # repository to hold against are the same files.)
  WireCases.files.select { |file| WireCases.load(file)["kind"] == "call" }.each do |file|
    name = file.delete_prefix("#{WireCases::WIRE}/cases/").delete_suffix(".yml")
    next if name == "client/status_old_version" || name == "client/update_current" # about what the server says of its own version: scripted

    test("against FakeFactory: #{name}") do
      data = WireCases.load(file)
      skip "holds for #{data['since'] || 'every version'} to #{data['until'] || 'now'}" unless WireCases.current?(data)

      actual, expected = call_case(data, factory: true)
      assert_equal [], WireCases.mismatches(expected, actual, { "$client_version" => Gembani::VERSION }), "FakeFactory is not the server the case describes"
    end
  end

  test "every operation the agent takes and every event kind it sends has a case; a command with a key no case has matches none" do
    cases = WireCases.files.map { |file| WireCases.load(file) }.select { |data| WireCases.current?(data) }
    commands = cases.flat_map { |data| WireCases.commands(data) }
    assert_equal Role::Worker::OPS.sort, commands.map { |command| command["op"] }.uniq.sort
    kinds = cases.flat_map { |data| (data["then"].is_a?(Array) ? data["then"] : []).filter_map { |item| item.dig("event", "kind") } }.uniq
    assert_equal %w[check command_result job machine operator_request operator_request_ended refs subscription_usage], kinds.sort
    assert_operator cases.count { |data| data["kind"] == "call" }, :>=, 3
    assert_operator cases.count { |data| data["commands"] }, :>=, 1
    cases.each do |data|
      WireCases.commands(data).each do |command|
        assert WireCases.matches?(data, command), "a case matches its own command"
        extra = command.merge("arguments" => command["arguments"].merge("unheard_of" => 1))
        assert_not cases.any? { |each| WireCases.matches?(each, extra) }, "#{command['op']} with a key no case has"
      end
    end
  end

  test "wire/capabilities.yml names what the agent reports, each with the version that first did" do
    listed = YAML.safe_load_file(File.join(WireCases::WIRE, "capabilities.yml")).fetch("capabilities")
    assert(listed.values.all? { |entry| entry["since"].to_s.match?(/\A\d+\.\d+\z/) && entry["says"].is_a?(String) })
    reported = WireCases.load(File.join(WireCases::WIRE, "cases/machine/reports_capabilities.yml")).fetch("then").first.dig("event", "payload", "capabilities")
    dotted = ->(value, prefix = nil) { value.is_a?(Hash) ? value.flat_map { |key, inner| dotted.(inner, [ prefix, key ].compact.join(".")) } + [ prefix ].compact : [ prefix ] }
    names = dotted.(reported).uniq
    assert_empty names - listed.keys, "reported, not listed"
    assert_empty listed.reject { |_, entry| entry["optional"] }.keys - names, "listed, not reported"
    needed = WireCases.files.flat_map { |file| Array(WireCases.load(file)["needs"]) }.uniq
    assert_empty needed - listed.keys
    assert_empty listed.keys.select { |name| Gem::Version.new(listed[name]["since"].to_s) > Gem::Version.new(Gembani::VERSION) }
  end

  private

  # ---- the world ----

  def git(dir, *arguments, env: {}, input: nil)
    out, error, status = Open3.capture3(env, @git, "-C", dir, *arguments, stdin_data: input)
    raise "git #{arguments.join(' ')}: #{error}" unless status.success?

    out.chomp
  end

  def deep(value, &block)
    case value
    when Hash then value.transform_values { |inner| deep(inner, &block) }
    when Array then value.map { |inner| deep(inner, &block) }
    when String then yield value
    else value
    end
  end

  # The commits of `world`, by label, made in a scratch repository without a working tree.
  def build_commits(world)
    forge = File.join(@sandbox, "forge.git")
    git(@sandbox, "init", "--quiet", "--bare", forge)
    extra = world["origin"].filter_map { |_, refs| [ refs["main"], { "factory.yml" => refs["factory.yml"].to_yaml } ] if refs["factory.yml"] }.to_h
    @labels = {}
    build = lambda do |label|
      next @labels[label] if @labels[label]

      spec = world.fetch("commits").fetch(label)
      parent = build.(spec["parent"]) if spec["parent"]
      env = { "GIT_INDEX_FILE" => File.join(@sandbox, "index-#{@labels.size}") }
      git(forge, "read-tree", parent, env: env) if parent
      (spec["files"] || {}).merge(extra[label] || {}).each do |path, text|
        if text.nil?
          git(forge, "update-index", "--force-remove", path, env: env)
        else
          blob = git(forge, "hash-object", "-w", "--stdin", input: text)
          git(forge, "update-index", "--add", "--cacheinfo", "100644,#{blob},#{path}", env: env)
        end
      end
      tree = git(forge, "write-tree", env: env)
      # A commit may say its `message`, `date` and `author`, so that it has the hash a machine makes from the same data.
      env = env.merge("GIT_AUTHOR_DATE" => spec["date"], "GIT_COMMITTER_DATE" => spec["date"], "GIT_AUTHOR_NAME" => spec.dig("author", "name"), "GIT_COMMITTER_NAME" => spec.dig("author", "name"),
                      "GIT_AUTHOR_EMAIL" => spec.dig("author", "email"), "GIT_COMMITTER_EMAIL" => spec.dig("author", "email")).compact if spec["date"]
      @labels[label] = git(forge, "commit-tree", tree, *([ "-p", parent ] if parent), "-m", spec["message"] || label, env: env)
    end
    world.fetch("commits").each_key { |label| build.(label) }
    @forge = forge
  end

  def bare(path, refs)
    git(@sandbox, "init", "--quiet", "--bare", "--initial-branch=main", path)
    refs.each do |name, label|
      git(@forge, "push", "--quiet", path, "#{@labels.fetch(label)}:#{name.start_with?('refs/') ? name : "refs/heads/#{name}"}")
    end
    path
  end

  def label_of(sha) = @labels.key(sha)

  # What a case's strings say, with the commits named by label.
  def sha_of(value) = deep(value) { |text| @labels.fetch(text, text) }

  # What happened, said as a case says it: commits by label, this test's directory as <sandbox>.
  def said(value)
    case value
    when Hash then value.to_h { |key, inner| [ said(key), said(inner) ] }
    when Array then value.map { |inner| said(inner) }
    when String
      text = value.gsub(@sandbox, "<sandbox>").gsub(/\h{40}/) { |sha| label_of(sha) || sha }
      text.gsub(/\b\h{7,12}\b/) { |short| @labels.each_value.find { |sha| sha.start_with?(short) }&.then { |sha| label_of(sha) } || short }
    else value
    end
  end

  def origin_refs(origin = @origin)
    git(origin, "for-each-ref", "--format=%(refname) %(objectname)").lines.to_h { |line| line.split }.transform_keys { |ref| ref.delete_prefix("refs/heads/") }
  end

  # The commit a ref is at: its label, or what it is when no case names it.
  def describe(sha, origin = @origin)
    return label_of(sha) if label_of(sha)

    parents = git(origin, "rev-list", "--parents", "-n", "1", sha).split.drop(1)
    changed = parents.empty? ? [] : git(origin, "diff-tree", "-r", "--no-commit-id", "--name-only", parents.first, sha).lines.map(&:chomp)
    { "is" => sha, "parents" => parents.map { |parent| label_of(parent) || parent }, "subject" => git(origin, "log", "-1", "--format=%s", sha), "files" => changed.to_h { |path| [ path, git(origin, "show", "#{sha}:#{path}") ] } }
  end

  def github_rows
    JSON.parse(File.read(@github_file))["prs"]
  end

  # The stand-in for `gh`: what the agent asks of every gh at the start of every turn (its version, whether it is signed in, as whom) is answered
  # by the shell, without starting Ruby for it, from what the case's world says; anything else (and those a case makes fail) by GH_STAND_IN.
  def gh_script(stand_in, github)
    fails = github["fails"] || {}
    fast = []
    fast << [ "--version", "echo 'gh version 2.0.0 (example)'" ] unless fails["--version"]
    fast << [ "auth status", "exit #{github.fetch('signed_in', true) ? 0 : 1}" ] unless fails["auth status"]
    fast << [ "api user --jq .login", "echo #{github.fetch('login', 'octo').to_s.shellescape}" ] unless fails["api user"]
    cases = fast.map { |arguments, action| "  #{arguments.shellescape}) #{action}; exit 0 ;;\n" }.join
    "#!/bin/sh\ncase \"$*\" in\n#{cases}esac\nexec #{RbConfig.ruby.shellescape} #{stand_in.shellescape} \"$@\"\n"
  end

  def build_world(world)
    ENV["PATH"] = [ File.join(@sandbox, "tools"), @kept_env["PATH"] ].join(File::PATH_SEPARATOR)
    build_commits(world)
    @origin = bare(File.join(@sandbox, "github", "sim.git"), world.dig("origin", "sim").reject { |name, _| name == "factory.yml" })
    @others = world["origin"].reject { |name, _| name == "sim" }.to_h { |name, refs| [ name, bare(File.join(@sandbox, "github", "#{name}.git"), refs.reject { |ref, _| ref == "factory.yml" }) ] }
    @workspace = bare(File.join(@sandbox, "developer", "sim.git"), world["workspace"] || {})
    @members = (world["workspaces"] || {}).to_h { |name, branches| [ name, bare(File.join(@sandbox, "developer", "#{name}.git"), branches) ] } # the job's workspace's other repositories
    tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(tools)
    github = world["github"] || {}
    @github_file = File.join(@sandbox, "github.json")
    prs = Array(github["prs"]).map do |pr|
      { "state" => "OPEN", "isDraft" => false, "baseRefName" => "main", "mergeCommit" => nil, "url" => "https://github.com/acme/sim/pull/#{pr['number']}" }.merge(pr)
    end
    File.write(@github_file, JSON.generate("repository" => "acme/sim", "origin" => @origin, "login" => github.fetch("login", "octo"), "signed_in" => github.fetch("signed_in", true),
                                           "fails" => github["fails"] || {}, "merges_as" => @labels[github["merges_as"]], "prs" => sha_of(prs)))
    stand_in = File.join(@sandbox, "gh-stand-in.rb")
    File.write(stand_in, GH_STAND_IN.sub("%<file>s") { @github_file.inspect })
    File.write(File.join(tools, "gh"), gh_script(stand_in, github))
    # git says it is 2.0.0 only where the case holds that it says so; elsewhere the machine's own git is the one the agent runs.
    File.write(File.join(tools, "git"), "#!/bin/sh\n[ \"$1\" = \"--version\" ] && { echo 'git version 2.0.0'; exit 0; }\nexec #{@git} \"$@\"\n") if @says_git_2
    %w[claude codex].each { |name| File.write(File.join(tools, name), "#!/bin/sh\nexit 1\n") }
    # A check's command that waits whole seconds (`sleep 2`: it is still running while the agent does the rest) waits here until the agent has
    # nothing else to do (`quiet` opens the gate), and then a tenth of that: the same order, in the time the work takes, not the time it was
    # guessed to take. Not opened, it waits the whole of it as it was.
    real_sleep = ENV["PATH"].split(File::PATH_SEPARATOR).map { |directory| File.join(directory, "sleep") }.find { |file| File.executable?(file) }
    @gate = File.join(@sandbox, "gate")
    File.write(File.join(tools, "sleep"), <<~SH)
      #!/bin/sh
      case "$1" in
        ''|*[!0-9]*) exec #{real_sleep} "$@" ;;
      esac
      polls=$(( $1 * 100 ))
      while [ ! -e #{@gate.shellescape} ] && [ "$polls" -gt 0 ]; do #{real_sleep} 0.01; polls=$(( polls - 1 )); done
      ms=$(( $1 * 100 ))
      exec #{real_sleep} "$((ms / 1000)).$(printf %03d $((ms % 1000)))"
    SH
    FileUtils.chmod(0o755, Dir[File.join(tools, "*")])

    @server = FakeFactory.new
    @servers << @server
    server = world["server"] || {}
    wanted = server["branches"] || world.dig("origin", "sim").keys.grep(%r{\Alab/pr-})
    @server.repositories = [ { "name" => "sim", "origin" => @origin, "base_branch" => "main", "branches" => wanted } ] +
                           @others.map { |name, path| { "name" => name, "origin" => path, "base_branch" => "main", "branches" => server["branches"] || world["origin"][name].keys.grep(%r{\Alab/pr-}) } }
    @server.budget_drivers = server["budget_drivers"] || []
    @server.hands_new_work_to_waiting = server["older"] # a server that does not know `waits`
    @moving_to = world["moving_to"] # a newer gembani is there: the agent waits to move to it
    @paneyard = WirePaneyard.new(File.join(@sandbox, "paneyard"))
    @servers << @paneyard
    @paneyard.workspaces.first["repositoryPath"] = @workspace
    if @members.any?
      @paneyard.workspaces.first["repositories"] = [ { "name" => "sim", "primary" => true, "repositoryPath" => @workspace } ] +
                                                   @members.map { |name, path| { "name" => name, "primary" => false, "repositoryPath" => path } }
    end
    paneyard = world["paneyard"] || {}
    @bundled = world["bundled"] # gembani's own Paneyard: it knows no workspace but those the case names, and its workspaces are made by the agent
    @paneyard.workspaces.replace(paneyard.fetch("workspaces", []).map { |own| own.merge("repositoryPath" => own["repositoryPath"].to_s.gsub("<sandbox>", @sandbox)) }) if @bundled
    @disk = world["disk"]
    # `environments: test`: this machine provides boxes (a test provider); `environments: { answers: false }`: it is switched on, and the provider does not answer.
    @environments = if world["environments"]
      if world["environments"].is_a?(Hash) && world["environments"].key?("status")
        StatusDirectoryProvider.new(root: File.join(@sandbox, "boxes")).tap { |provider| provider.answer = world["environments"]["status"] }
      else
        DirectoryProvider.new(root: File.join(@sandbox, "boxes"), available: world["environments"] != { "answers" => false })
      end
    end
    # `agent_boxes: test`: this machine runs its jobs' agents in boxes of that provider; `agent_boxes: { unavailable: words }`: it is set to, and cannot
    # (it says why it cannot run jobs now); `agent_boxes: { provider: test, runs: { run id: { name, provider, box, ready_seconds } } }`: the boxes the jobs' agents ran in.
    boxes = world["agent_boxes"]
    @agent_boxes = boxes.is_a?(Hash) ? boxes["provider"] : boxes
    @jobs_unavailable = boxes["unavailable"] if boxes.is_a?(Hash)
    if boxes
      ENV["GEMBANI_STATE"] = File.join(@sandbox, "state", "machine.json")
      records = Role::AgentBoxes::Records.new(Role::AgentBoxes.records_directory)
      (boxes.is_a?(Hash) ? boxes.fetch("runs", {}) : {}).each do |run, where|
        path = records.create(pid: Process.pid, kind: "docker", "run" => run, "name" => where["name"])
        records.update(path, "id" => where["box"], "provider" => where["provider"], "ready_seconds" => where["ready_seconds"])
      end
    end
    @host = world["host"]
    @running = world.dig("operator", "running") # { run id => the job's key }
    server.fetch("result_files", {}).each { |result, files| files.each { |path, text| @server.result_files[[ result.to_i, path ]] = text } }
    paneyard.fetch("runs", {}).each do |id, own|
      @paneyard.runs[id] = { "runId" => id, "status" => "queued", "backend" => "process", "arguments" => { "workspace" => "sim" } }.merge(own)
      @paneyard.runs[id]["worktree"] = @paneyard.runs[id]["worktree"].gsub("<sandbox>", @sandbox) if @paneyard.runs[id]["worktree"] # a job's worktree, made empty here
      FileUtils.mkdir_p(@paneyard.runs[id]["worktree"]) if @paneyard.runs[id]["worktree"]
    end
    build_docker(world.dig("operator", "docker"))
    @paneyard.takes_files = paneyard["takes_files"] unless paneyard["takes_files"].nil?
    @paneyard.becomes = paneyard["queued_run"]
    @paneyard.commit = @labels[paneyard.dig("queued_run", "commit")]
    @paneyard.candidates = sha_of(paneyard.dig("queued_run", "candidates"))
    @paneyard.job_branches = sha_of(paneyard.dig("queued_run", "branches") || {})
    @paneyard.forge = @forge
    @paneyard.subscription_usage = paneyard["subscription_usage"]
  end

  def build_agent
    @state_file = File.join(@sandbox, "state", "machine.json")
    state = Role::State.new(@state_file)
    kept = Role::Repositories.new(root: File.join(@sandbox, "repos"), state: state, every: 0)
    @service = Role::Environments::Service.new(@environments, idle: 0, most: 2) if @environments
    checks = Role::Checks.new(root: File.join(@sandbox, "checks"), environments: @service)
    server = Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
    paneyard = Role::Paneyard.new(url: @paneyard.url, timeout: 5)
    @operator_directory = File.join(@sandbox, "operator")
    @said = []
    operator = Role::OperatorRequests.new(state: state, directory: @operator_directory, log: ->(line) { @said << line },
                                          secrets: Role::OperatorSecrets.new(paneyard: paneyard, docker: @docker))
    (@running || {}).each { |run, launch| state.watching[run] = { "workspace" => "sim", "launch" => launch } } # runs the agent follows, as queue_job made it
    own = @bundled ? { workspaces: Role::Workspaces.new(root: File.join(@sandbox, "workspaces"), repositories: kept) } : {}
    Role::Agent.new(server: server, state: state, worker: Role::Worker.new(paneyard: paneyard, repositories: kept, checks: checks, server: server, trials: Gembani::Trials.new(root: File.join(@sandbox, "trials")), operator: operator, **own),
                    repositories: kept, checks: checks, operator: operator, capabilities: -> { Role::Capabilities.discover(paneyard: paneyard, environments: @service, agent_boxes: @agent_boxes, jobs_unavailable: @jobs_unavailable, bundled: (@bundled ? "paneyard-commit" : nil)) }, disk: -> { @disk }, host: -> { @host || {} }, movement: (WaitingMovement.new(@moving_to) if @moving_to), environment_status: -> { @service&.status? ? @service.status_now : nil }, agent_boxes: (Struct.new(:tidy).new if @agent_boxes), log: ->(line) { @said << line })
  end

  # Turns until one says nothing new and no check is running.
  def quiet(agent)
    400.times do
      before = [ @server.events.size, @server.uploads.size ]
      agent.turn
      running = (JSON.parse(File.read(@state_file))["checks"] || {}).keys
      idle = before == [ @server.events.size, @server.uploads.size ]
      return if idle && running.empty?

      FileUtils.touch(@gate) if idle # nothing but the checks is left to wait for: let them go on
      wait_for_check(running)
    end
    flunk "the agent never went quiet"
  end

  # Waits (at most as long as the turns' old pause) until one of the running checks has written its verdict, so that the
  # next turn has something to see; turning the agent meanwhile only takes the processor from the check.
  def wait_for_check(keys)
    return if keys.empty?

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.05
    until keys.any? { |key| File.exist?(File.join(@sandbox, "checks", key, "status")) } || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.002
    end
  end

  # The events and uploads sent since `mark` (requests, uploads), in the order they were sent.
  def sent(mark, kept)
    seen = @server.events.first(kept).map { |event| event["seq"] }
    uploads = @server.uploads.drop(@uploads_before)
    @server.requests.drop(mark).flat_map do |request|
      route = request["path"].split("?").first
      if route == "/machine/events"
        JSON.parse(request["body"])["events"].reject { |event| seen.include?(event["seq"]) }.each { |event| seen << event["seq"] }
             .map { |event| { "event" => { "kind" => event["kind"], "payload" => event["payload"] } } }
      elsif %w[/machine/artifacts /machine/check_artifacts].include?(route)
        upload = uploads.shift
        own = route == "/machine/artifacts" ? { "launch" => upload["launch"] } : { "check" => upload["key"] }
        [ { "upload" => own.merge("path" => upload["path"], "content" => upload["bytes"].dup.force_encoding("UTF-8").scrub) } ]
      elsif request["method"] == "GET" && route.start_with?("/machine/results/")
        [ { "fetch" => request["path"] } ]
      elsif route == "/machine/commands" && (told = JSON.parse(request["body"]).slice("disk", "host", "environment_status", "waits")).any?
        [ { "claim" => told } ]
      else
        []
      end
    end
  end

  # What is on the agent's own disk: the files it keeps under repos/, workspaces/ and a check's code/ (git's own
  # directories left out), the refs and remotes of every repository there and in the developer's, and where a checkout's HEAD is.
  def machine_state
    files = {}
    repositories = []
    git_dirs = {} # a repository's own directory (its .git, or itself when bare), read as git itself would
    bare = []
    %w[repos checks workspaces developer].each do |top|
      Dir.glob(File.join(@sandbox, top, "**", "*"), File::FNM_DOTMATCH).sort.each do |path|
        next if %w[. ..].include?(File.basename(path))

        relative = path.delete_prefix("#{@sandbox}/")
        parts = relative.split("/")
        next if top == "checks" && parts[2] != "code" # a check's own notes, and the files it wrote, are not what the wire says
        inside = parts[0..-2].any? { |part| part == ".git" || (part.end_with?(".git") && part != ".git") }
        next if inside

        if File.directory?(path) && File.basename(path) == ".git"
          repositories << path.delete_suffix("/.git")
          git_dirs[repositories.last] = path
        elsif File.directory?(path) && path.end_with?(".git") && File.file?(File.join(path, "HEAD"))
          repositories << path
          git_dirs[path] = path
          bare << path
        elsif File.file?(path) && !File.symlink?(path)
          bytes = File.binread(path)
          text = bytes.dup.force_encoding("UTF-8")
          files[relative] = ((File.stat(path).mode & 0o222).zero? ? { "mode" => format("%04o", File.stat(path).mode & 0o777) } : {}).merge(text.valid_encoding? ? { "content" => text } : { "sha256" => Digest::SHA256.hexdigest(bytes) })
        end
      end
    end
    refs = {}
    remotes = {}
    repositories.uniq.each do |repository|
      relative = repository.delete_prefix("#{@sandbox}/")
      refs[relative] = git(repository, "for-each-ref", "--format=%(refname) %(objectname)").lines.to_h { |line| line.split }
      refs[relative]["HEAD"] = File.read(File.join(git_dirs.fetch(repository), "HEAD"))[/\Aref: (.+)$/, 1] || "detached" unless bare.include?(repository)
      remotes[relative] = remote_urls(File.join(git_dirs.fetch(repository), "config"))
    end
    { "files" => files, "refs" => refs, "remotes" => remotes }
  end

  # The `remote.<name>.url`s of a repository's config file, as `git config --get-regexp '^remote\..*\.url$'` says them.
  def remote_urls(config)
    section = nil
    File.foreach(config).each_with_object({}) do |line, urls|
      if line =~ /\A\[remote "(.*)"\]\s*\z/
        section = Regexp.last_match(1)
      elsif line =~ /\A\[/
        section = nil
      elsif section && line =~ /\A\s*url\s*=\s*(\S+)/
        urls[section] = Regexp.last_match(1)
      end
    end
  end

  # What differs on the agent's disk: a file new or changed, `nil` for one gone; a ref or a remote likewise.
  def machine_changes(before, after)
    changes = {}
    files = (before["files"].keys | after["files"].keys).select { |path| before["files"][path] != after["files"][path] }.sort.to_h { |path| [ path, after["files"][path] ] }
    changes["files"] = files if files.any?
    %w[refs remotes].each do |kind|
      found = (before[kind].keys | after[kind].keys).sort.filter_map do |repository|
        was = before[kind][repository] || {}
        now = after[kind][repository] || {}
        moved = (was.keys | now.keys).select { |name| was[name] != now[name] }.sort.to_h { |name| [ name, now[name] ] }
        [ repository, moved ] if moved.any?
      end.to_h
      changes[kind] = found if found.any?
    end
    changes
  end

  def snapshot
    { "origin" => origin_refs, "origins" => @others.transform_values { |path| origin_refs(path) }, "github" => github_rows, "paneyard" => @paneyard.changes.size, "machine" => machine_state,
      "operator" => operator_returns, "containers" => container_files, "worktrees" => worktree_files }
  end

  # A stand-in for the `docker` program, for the containers a case's world has (`operator.docker`: { name: { label, running, gone_after } }):
  # a directory each, and `inspect` and `exec -i NAME sh -c 'umask 077; cat > "$1"' sh PATH` done as docker would, with what it was run with kept in argv.log.
  # `gone_after`: the container is there for that many `inspect`s, and then is not.
  def build_docker(containers)
    @containers = File.join(@sandbox, "docker")
    @docker = File.join(@sandbox, "docker-stand-in")
    FileUtils.mkdir_p(@containers)
    File.write(@docker, <<~RUBY, perm: 0o755)
      #!#{RbConfig.ruby}
      require "json"
      require "fileutils"
      root = #{@containers.inspect}
      File.open(File.join(root, "argv.log"), "a") { |log| log.puts(JSON.generate(ARGV)) }
      verb = ARGV.shift
      ARGV.shift(2) if verb == "inspect" # --type container
      name = verb == "inspect" ? ARGV.last : ARGV[ARGV.index("-i") + 1]
      meta_file = File.join(root, name.to_s, "meta.json")
      (warn("Error: No such container: \#{name}"); exit 1) unless File.file?(meta_file)
      meta = JSON.parse(File.read(meta_file))
      if verb == "inspect"
        meta["inspects"] = meta["inspects"].to_i + 1
        if meta["gone_after"] && meta["inspects"] > meta["gone_after"]
          FileUtils.rm_rf(File.join(root, name))
          warn("Error: No such container: \#{name}")
          exit 1
        end
        File.write(meta_file, JSON.generate(meta))
        puts "\#{meta['running']} \#{meta['label']}"
      else
        script = ARGV[ARGV.index("-c") + 1]
        exit 2 unless script == 'umask 077; cat > "$1"'
        path = ARGV.last
        File.umask(0o077)
        target = File.join(root, name, "fs", path)
        FileUtils.mkdir_p(File.dirname(target))
        File.write(target, $stdin.read)
      end
    RUBY
    (containers || {}).each do |name, own|
      FileUtils.mkdir_p(File.join(@containers, name))
      File.write(File.join(@containers, name, "meta.json"), JSON.generate({ "running" => true }.merge(own)))
    end
  end

  # What is in each container's files, and with which mode.
  def container_files
    Dir[File.join(@containers, "*", "fs", "**", "*")].select { |file| File.file?(file) }.sort.each_with_object({}) do |file, found|
      name, path = file.delete_prefix("#{@containers}/").split("/fs", 2)
      (found[name] ||= {})[path] = { "mode" => format("%o", File.stat(file).mode & 0o777), "text" => File.read(file) }
    end
  end

  # The files in the jobs' worktrees, by the run, with which mode.
  def worktree_files
    @paneyard.runs.each_with_object({}) do |(id, run), found|
      next unless run["worktree"]

      files = Dir[File.join(run["worktree"], "**", "*")].select { |file| File.file?(file) }.sort.to_h { |file| [ file.delete_prefix("#{run['worktree']}/"), { "mode" => format("%o", File.stat(file).mode & 0o777), "text" => File.read(file) } ] }
      found[id] = files unless files.empty?
    end
  end

  # Everything the agent sent or kept, as text: what a secret must be in none of.
  def everything_said
    spool = Dir[File.join(@operator_directory, "**", "*")].select { |file| File.file?(file) }.map { |file| File.read(file) }
    [ JSON.generate(@server.events), JSON.generate(@server.uploads), File.read(@state_file), @said.join("\n"), (File.file?(File.join(@containers, "argv.log")) ? File.read(File.join(@containers, "argv.log")) : ""), *spool ].join("\n")
  end

  # What each call of request_operator was handed back (the answer files the agent wrote), by request id.
  def operator_returns
    Dir[File.join(@operator_directory, "answers", "*.json")].sort.to_h do |file|
      found = JSON.parse(File.read(file))
      [ found.delete("id"), found ]
    end
  end

  # The calls of request_operator a case says the jobs' agents make: left in the spool as the tool leaves them.
  def ask_operator(asks)
    Array(asks).each do |ask|
      Role::OperatorRequests.spool_request(@operator_directory, ask.fetch("id"), ask.fetch("run"), ask.fetch("reason"), ask["secret_destination"])
      Role::OperatorRequests.spool_withdrawal(@operator_directory, ask["id"]) if ask["withdrawn"]
    end
  end

  def origin_changes(before, after, origin = @origin)
    (before.keys | after.keys).select { |ref| before[ref] != after[ref] }.sort.to_h { |ref| [ ref, after[ref] && describe(after[ref], origin) ] }
  end

  def github_changes(before, after)
    after.filter_map do |row|
      was = before.find { |each| each["number"] == row["number"] }
      changed = was ? row.reject { |key, value| was[key] == value } : row
      { "number" => row["number"] }.merge(changed) if changed.any?
    end
  end

  def command_case(data)
    world = data.fetch("world")
    @says_git_2 = data.to_s.include?("git version 2.0.0")
    build_world(world)
    agent = build_agent
    agent.turn unless world["agent"] == "fresh" # it has been running: what it said before is not the case's
    mark = @server.requests.size
    kept = @server.events.size
    @uploads_before = @server.uploads.size
    before = snapshot
    commands = WireCases.commands(data)
    @bound = WireCases.bound_names(commands.map { |command| command["arguments"] }).to_h { |name| [ name, "example-#{name.delete_prefix('$')}" ] }
    commands.each do |command|
      @server.add_command(command["key"], command["op"], sha_of(deep(command["arguments"]) { |text| @bound.fetch(text, text) }))
    end
    ask_operator(data["asks"])
    Array(data["ends"]).each { |run| @paneyard.update(run, "status" => "completed", "session" => { "status" => "done", "live" => false, "outcome" => "done", "result" => "exit status: 0" }) } # jobs that end meanwhile
    quiet(agent)
    arrive(agent, data["arrives"]) if data["arrives"]
    first = sent(mark, kept)
    assert_equal (1..@server.events.size).to_a, @server.events.map { |event| event["seq"] }, "numbered one after another"
    after = snapshot
    actual = { "then" => said(first),
               "leaves" => { "origin" => said(origin_changes(before["origin"], after["origin"])), "github" => said(github_changes(before["github"], after["github"])),
                             "paneyard" => said(@paneyard.changes.drop(before["paneyard"])) } }
    expected_leaves = { "origin" => {}, "github" => [], "paneyard" => [] }.merge(data["leaves"] || {})
    if @others.any? # the other repositories' origins, by name
      actual["leaves"]["origins"] = @others.to_h { |name, path| [ name, said(origin_changes(before["origins"][name], after["origins"][name], path)) ] }
      expected_leaves = expected_leaves.merge("origins" => @others.keys.to_h { |name| [ name, {} ] }.merge(expected_leaves["origins"] || {}))
    end
    actual["leaves"]["operator"] = after["operator"] if expected_leaves.key?("operator") # what the waiting calls were handed
    %w[containers worktrees].each { |kind| actual["leaves"][kind] = after[kind] if expected_leaves.key?(kind) } # the files the secrets went to
    Array(data["never"]).each { |text| refute_includes everything_said, text, "#{text.inspect} is in what the agent sent or kept" } # a secret is in no event, upload, state, spool, log or argument
    actual["leaves"]["machine"] = said(machine_changes(before["machine"], after["machine"])) if expected_leaves.key?("machine") # a case that says nothing of the machine's disk is not about it
    again(agent, first, after)
    [ actual, { "then" => data["then"] || [], "leaves" => expected_leaves } ]
  end

  # `arrives`: what somebody else puts on origin after the machine said what it needs ({ repository => { ref => commit } }); the server then
  # hands the same commands out again, as it does once what was needed is there.
  def arrive(agent, arrives)
    arrives.each do |name, refs|
      path = name == "sim" ? @origin : @others.fetch(name)
      refs.each { |ref, label| git(@forge, "push", "--quiet", path, "#{@labels.fetch(label)}:#{ref.start_with?('refs/') ? ref : "refs/heads/#{ref}"}") }
    end
    @server.hand_again = true
    agent.turn
    @server.hand_again = false
    quiet(agent)
  end

  # The same commands handed out a second time: said again as they were, and nothing done again.
  def again(agent, first, after)
    mark = @server.requests.size
    kept = @server.events.size
    @uploads_before = @server.uploads.size
    @server.hand_again = true
    agent.turn
    @server.hand_again = false
    quiet(agent)
    second = sent(mark, kept)
    results = first.select { |item| item.dig("event", "kind") == "command_result" }
    # A command that said what it needed and was then done: its last answer stands. One that still needs it asks again: that is the point.
    needs = ->(item) { item.dig("event", "payload", "class") == "needs" }
    done = results.reject(&needs).map { |item| item.dig("event", "payload", "key") }
    results = results.reject { |item| needs.call(item) && done.include?(item.dig("event", "payload", "key")) }
    assert_empty second.select { |item| item.key?("fetch") }, "nothing is fetched again" unless results.any?(&needs)
    second = second.select { |item| item.key?("event") || item.key?("upload") }
    assert_equal [], second - results, "handed out again, it says nothing it had not said"
    assert_equal results.size, second.size, "and says each answer again"
    assert_equal after, snapshot, "origin, the PRs, Paneyard and the agent's own disk are as they were"
  end

  # A call that is not a command or an event: the real client program run against a stand-in server.
  # FakeFactory, set up to answer a case's calls as the server it stands for would: the machine is
  # example-machine, its person someone, and the files it serves (the client, the skill) are the case's own.
  def fake_factory(data)
    served = data["calls"].map { |call| call["answer"] }
    FakeFactory.new.tap do |fake|
      fake.token = "fm_example"
      fake.machine = "example-machine"
      fake.minted = "fm_minted"
      fake.client = File.read(PROGRAM).sub(/^(\s*VERSION = ")[^"]+"/) { "#{$1}#{served.find { |a| a["program"] }["program"]["version"].to_s.sub("$client_version", Gembani::VERSION)}\"" } if served.any? { |a| a["program"] }
      fake.skill = served.find { |a| a.key?("text") }&.fetch("text")
      fake.oldest = "98.0" if served.any? { |a| a["status"] == 426 }
    end
  end

  # `factory`: the answers are FakeFactory's own (the files it serves are the case's), not the case's.
  def call_case(data, factory: false)
    asked = []
    answers = []
    server = factory ? fake_factory(data) : TinyHttp.new do |method, path, headers, body|
      at = asked.size
      asked << { "request" => { "method" => method, "path" => path, "headers" => headers.slice("authorization", "content-type", "x-gembani-client", "x-gembani-job"),
                                "body" => (JSON.parse(body) unless body.empty?) } }
      answer = answers[at] or next [ "404 Not Found", "application/json", "{}" ]
      if answer["program"] # the client itself, as the server serves it, at the version the case says
        [ "#{answer['status']} X", "text/plain", File.read(PROGRAM).sub(/^(\s*VERSION = ")[^"]+"/) { "#{$1}#{answer["program"]["version"].to_s.sub("$client_version", Gembani::VERSION)}\"" } ]
      elsif answer.key?("text")
        [ "#{answer['status']} X", "text/plain", answer["text"] ]
      else
        [ "#{answer['status']} X", "application/json", JSON.generate(answer["body"]) ]
      end
    end
    @servers << server
    here = ->(value) { deep(value) { |text| text.gsub("<server>", server.url) } }
    answers.concat(here.(data.fetch("calls").map { |call| call["answer"] })) unless factory
    @bound = {}
    settings = File.join(@sandbox, "machine.env")
    File.write(settings, "GEMBANI_URL=#{server.url}\nGEMBANI_TOKEN=fm_example\n") if data.dig("world", "signed_in")
    env = { "PANEYARD_CLIENT_KEY" => nil }.merge(data.dig("run", "env") || {}).merge("GEMBANI_ENV" => settings, "GEMBANI_SOURCE" => File.join(@sandbox, "source"), "GEMBANI_POLL_SECONDS" => "0.1",
           "CODEX_HOME" => nil, "CLAUDE_CONFIG_DIR" => nil, # no Codex here: nothing of the real machine's agents
           "PATH" => ENV["PATH"].split(File::PATH_SEPARATOR).reject { |directory| File.executable?(File.join(directory, "codex")) }.join(File::PATH_SEPARATOR))
    program = PROGRAM
    if data.dig("run", "program") == "copy" # a copy of its own, which `update` may replace
      program = File.join(@sandbox, "bin", "gembani")
      FileUtils.mkdir_p(File.dirname(program))
      FileUtils.cp(PROGRAM, program)
    end
    stdin = Array(data.dig("run", "stdin")).map { |message| JSON.generate(message) }.join("\n")
    stdin += "\n" unless stdin.empty?
    argv = here.(data.dig("run", "argv"))
    output, status = Timeout.timeout(60) do
      if argv.first == "mcp"
        # `mcp` looks at the projects once, in a thread of its own, as it starts: its messages come after that look, as
        # a client's do, so that the order of the calls the case holds is not a race between that thread and the first message.
        Open3.popen2e(env, RbConfig.ruby, program, *argv) do |input, out, waiter|
          wait_until("mcp to look at the projects", timeout: 30) { factory ? server.requests.any? : asked.any? } unless data.dig("run", "env", "PANEYARD_CLIENT_KEY") # a job's session looks at none
          input.write(stdin)
          input.close
          [ out.read, waiter.value ]
        end
      else
        Open3.capture2e(env, RbConfig.ruby, program, *argv, stdin_data: stdin)
      end
    end
    written = File.file?(settings) ? File.read(settings).lines.map { |line| line.chomp.split("=", 2) }.to_h.slice("GEMBANI_URL", "GEMBANI_TOKEN") : {}
    asked = server.requests.map { |request| { "request" => { "method" => request["method"], "path" => request["path"], "headers" => request["headers"].slice("authorization", "content-type", "x-gembani-client", "x-gembani-job"), "body" => (JSON.parse(request["body"]) unless request["body"].empty?) } } } if factory
    actual = { "calls" => asked.map { |call| call["request"] }, "then" => { "exit" => status.exitstatus, "output" => output, "settings" => written } }
    expected = { "calls" => data["calls"].map { |call| call["request"] }, "then" => data["then"] }
    actual = deep(actual) { |text| text.gsub(server.url, "<server>").gsub(@sandbox, "<sandbox>") }
    actual["then"]["output"] = actual["then"]["output"].gsub(Gembani::VERSION, "<client_version>") # the version under test, in what it says
    if expected["then"].key?("output_lines") # a program whose whole output is about the machine too: only the lines the case names
      lines = actual["then"].delete("output").lines.map(&:chomp)
      actual["then"]["output_lines"] = expected["then"]["output_lines"].select { |line| lines.include?(line) }
    end
    [ actual, expected ]
  end
end
