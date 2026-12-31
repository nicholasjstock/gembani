require_relative "../test_helper"
require "yaml"

# `gembani checkout`: a throwaway copy of a change for the person's agent to run.
# The real program against the fake server, with a local bare repository standing
# in for GitHub. Nothing here needs Linux.
class CheckoutTest < ClientTest
  def setup
    @origin = File.join(@sandbox, "github.git")
    system("git", "init", "--quiet", "--bare", @origin, exception: true)
    system("git", "-C", @origin, "symbolic-ref", "HEAD", "refs/heads/main", exception: true)
    @work = File.join(@sandbox, "work")
    system("git", "clone", "--quiet", @origin, @work, err: File::NULL, exception: true)
    system("git", "-C", @work, "symbolic-ref", "HEAD", "refs/heads/main", exception: true)
    @base = commit("main", "version.txt" => "base")
    @projects = [ { name: "sim", origin: @origin, base_branch: "main", branches: [] } ]
    @pushes = {} # the push endpoint's answers, by result id; none is a server without it
    @runs = {} # what `get workflow_run` answers, by id; one not here is not this person's to see
    @server = FakeServer.new { |*request| answer(*request) }
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_URL=#{@server.url}\nGEMBANI_TOKEN=fm_good\n")
    @checkouts = File.join(@sandbox, "checkouts")
    @source = File.join(@sandbox, "source", "sim")
    @client_env = { "HOME" => ENV["HOME"], "GEMBANI_ENV" => file, "GEMBANI_SOURCE" => File.join(@sandbox, "source"),
                    "GEMBANI_CHECKOUTS" => @checkouts, "GEMBANI_PREVIEWS" => File.join(@sandbox, "previews") }
  end

  def teardown
    @server.stop
  end

  test "a PR, a branch and a commit each get a new copy at that commit, with no remote and the base to diff against" do
    pr = commit("feature", "version.txt" => "the PR")
    pull_request(7, pr)
    branch = commit("topic/x", "version.txt" => "a branch")
    commit("main", "later.txt" => "main moved on")
    tip = git(@work, "rev-parse", "origin/main")

    made = [ [ "#7", pr, "PR #7", "the PR" ], [ "topic/x", branch, "branch topic/x", "a branch" ],
             [ pr[0, 10], pr, "commit #{pr[0, 10]}", "the PR" ], [ branch, branch, "commit #{branch}", "a branch" ] ].map do |target, commit, from, text|
      path = checkout(target)
      assert_equal @checkouts, File.dirname(path)
      assert_equal commit, git(path, "rev-parse", "HEAD")
      assert_equal "", git(path, "rev-parse", "--abbrev-ref", "HEAD").sub("HEAD", ""), "detached"
      assert_equal text, File.read(File.join(path, "version.txt"))
      assert_equal "", git(path, "remote")
      assert_equal tip, git(path, "rev-parse", "main")
      assert_equal "version.txt", git(path, "diff", "--name-only", @base, "HEAD")
      assert_not File.exist?(File.join(path, ".git", "objects", "info", "alternates")), "it needs nothing outside itself"
      record = JSON.parse(File.read("#{path}.json"))
      assert_equal [ from, commit, @base ], record.values_at("resolved_from", "commit", "base_commit")
      path
    end
    assert_equal made.uniq, made
  end

  test "the source copy is left at origin's base, unchanged and with no worktree of it" do
    pull_request(7, commit("feature", "version.txt" => "the PR"))
    path = checkout("7")
    File.write(File.join(path, "version.txt"), "edited in the copy")
    assert_equal @base, git(@source, "rev-parse", "HEAD")
    assert_equal "", git(@source, "status", "--porcelain")
    assert_equal "base", File.read(File.join(@source, "version.txt"))
    assert_equal 1, git(@source, "worktree", "list").lines.size
    assert_equal "origin", git(@source, "remote")
  end

  test "nothing from the repository runs, and factory.yml and the guide files are only said" do
    marker = File.join(@sandbox, "ran")
    script = "#!/bin/sh\ntouch #{marker}\n"
    commit("guided", { "bin/setup" => script, ".githooks/post-checkout" => script, ".githooks/reference-transaction" => script,
      "AGENTS.md" => "x", "README.md" => "x", "Dockerfile" => "x", "compose.yaml" => "x", "Gemfile.lock" => "x", ".env" => "SECRET=hunter2",
      "factory.yml" => { "commands" => { "tests" => "touch #{marker}" }, "services" => { "site" => "touch #{marker}" } }.to_yaml }, true)
    # A hooks path inside the working tree, as some people set it, would run the repository's.
    File.write(File.join(ENV["HOME"], ".gitconfig"), "[core]\n\thooksPath = .githooks\n")

    said = mcp(call("checkout", project: "sim", target: "guided")).first
    result = said.dig("result", "structuredContent")
    assert_equal({ "commands" => { "tests" => "touch #{marker}" }, "services" => { "site" => { "run" => "touch #{marker}", "setup" => [] } } }, result["factory_yml"])
    assert_equal %w[AGENTS.md Dockerfile Gemfile.lock README.md bin/setup compose.yaml].sort, result["files"].sort
    assert_not File.exist?(marker), "something of the repository's was run"
    assert_not_includes JSON.generate(said), "hunter2"
    assert_equal "", git(result["path"], "config", "--local", "--get", "core.hooksPath", check: false), "the copy keeps no setting of ours"
  end

  test "no factory.yml is normal, and a target that names nothing is refused plainly, leaving nothing" do
    commit("plain", "version.txt" => "plain")
    made = mcp(call("checkout", project: "sim", target: "plain")).first
    assert_equal [ false, nil ], [ made.dig("result", "isError"), made.dig("result", "structuredContent", "factory_yml") ]
    before = Dir.children(@checkouts)
    [ "no-such-branch", "99", "0123456789abcdef", "main~1", "--upload-pack=x" ].each do |target|
      said = mcp(call("checkout", project: "sim", target: target)).first
      assert_equal true, said.dig("result", "isError"), target
      assert_match(/is not a PR or a branch on origin|neither a PR number nor a branch/, said.dig("result", "content", 0, "text"))
    end
    assert_equal before, Dir.children(@checkouts)
  end

  test "copies are listed, counted by status, and removed one or all, by command and by tool" do
    commit("topic", "version.txt" => "t")
    first, second, third = 3.times.map { checkout("topic") }
    listed = run!("checkout", "list")
    assert_equal 3, listed.lines.size
    assert_match(/sim branch topic at \h{12} in #{Regexp.escape(first)} since .+ \([\d.]+ ?\w+\)/, listed)
    assert_match "3 throwaway copies from checkout on this machine", gembani("status").first

    assert_match "Which checkout?", gembani("checkout", "remove").first
    run!("checkout", "remove", File.basename(first))
    assert_equal [ false, true, true ], [ first, second, third ].map { |path| File.exist?(path) }
    list, removed, after = mcp(call("checkout_list"), call("checkout_remove", id: "all"), call("checkout_list"))
    assert_equal [ second, third ].sort, list.dig("result", "structuredContent", "checkouts").map { |entry| entry["path"] }.sort
    assert_equal 2, removed.dig("result", "structuredContent", "removed").size
    assert_equal [], after.dig("result", "structuredContent", "checkouts")
    assert_equal [], Dir.children(@checkouts)
    assert_no_match "throwaway", gembani("status").first
  end

  test "removing refuses anything checkout did not make, and never follows a link out" do
    commit("topic", "version.txt" => "t")
    path = checkout("topic")
    outside = File.join(@sandbox, "precious")
    FileUtils.mkdir_p(outside)
    File.write(File.join(outside, "keep"), "x")
    FileUtils.mkdir_p(File.join(@checkouts, "mine"))
    [ "mine", "../precious", ".." ].each do |which|
      said, status = gembani("checkout", "remove", which)
      assert_not status.success?
      assert_match "No checkout #{which} here", said
    end

    File.symlink(outside, File.join(path, "out"))
    run!("checkout", "remove", "all")
    assert_equal [ true, true, false ], [ File.exist?(File.join(outside, "keep")), File.directory?(File.join(@checkouts, "mine")), File.exist?(path) ]

    path = checkout("topic")
    FileUtils.rm_rf(path)
    File.symlink(outside, path)
    said, status = gembani("checkout", "remove", "all")
    assert_not status.success?
    assert_match "is now a link", said
    assert File.exist?(File.join(outside, "keep"))
  end

  test "a run's result is exactly its recorded commit, not the branch's head, and the record says which result" do
    made = commit("lab/pr-a", "version.txt" => "as made")
    fixed = commit("lab/pr-a", "version.txt" => "fixed")
    head = commit("lab/pr-a", "version.txt" => "later work, in no result")
    run_has(310, result(511, "make", sim: made), result(512, "complete", sim: fixed))

    { [ "run", "310" ] => [ fixed, 512, "run 310's result (result 512)" ],
      [ "run", "310", "make" ] => [ made, 511, "run 310's make (result 511)" ],
      [ "sim", "run #310" ] => [ fixed, 512, "run 310's result (result 512)" ],
      [ "result", "511" ] => [ made, 511, "run 310's make (result 511)" ] }.each do |words, (sha, id, from)|
      said = run!("checkout", *words)
      path = said.lines.last.strip
      assert_equal sha, git(path, "rev-parse", "HEAD"), words.join(" ")
      assert_not_equal head, sha
      assert_equal "", git(path, "remote")
      assert_match "checkout result #{id}`", said
      assert_equal [ 310, id, sha, from ], JSON.parse(File.read("#{path}.json")).values_at("run_id", "result_id", "commit", "resolved_from")
    end

    said = mcp(call("checkout", target: "run 310")).first
    assert_equal [ 310, 512, "complete", fixed ], said.dig("result", "structuredContent").values_at("run_id", "result_id", "result_name", "commit")
    # A newer result takes the name: `run 310` follows it, its old id is no longer listed.
    run_has(310, result(511, "make", sim: made), result(600, "complete", sim: head))
    assert_equal head, git(checkout_work("run", "310"), "rev-parse", "HEAD")
    assert_match "Factory lists no result 512", refused("result", "512")
  end

  test "a result by id is found among the runs Factory lists, without a checkout of it here before" do
    sha = commit("lab/pr-b", "version.txt" => "b")
    run_has(7)
    run_has(9, result(40, "make", sim: sha))
    run_has(3, result(39, "make", sim: sha))
    @older = [ 3 ] # finished long ago: in `done`, not in the work graph
    @projects.unshift({ name: "broken", origin: @origin, base_branch: "main", branches: [] }) # its work graph answers 500
    assert_equal sha, git(checkout_work("result", "40"), "rev-parse", "HEAD")
    assert_equal sha, git(checkout_work("result", "39"), "rev-parse", "HEAD")
    assert_match(/lists no result 41 among the 3 runs.*Not listed: broken's work graph \(Factory answered 500/, refused("result", "41"))
  end

  test "a finished result that lacks pieces the run was given since is given, and said to lack them" do
    sha = commit("lab/pr-e", "version.txt" => "e")
    run_has(8, result(30, "complete", sim: sha), state: "running")
    @runs[8]["earlier_result"] = { "result_id" => 30, "says" => "its result has piece 1; piece 2 is being made" }
    assert_match "piece 2 is being made", run!("checkout", "run", "8")
  end

  test "a result across several repositories says which and gives each its own checkout, or none" do
    other = File.join(@sandbox, "other.git")
    system("git", "clone", "--quiet", "--bare", @origin, other, exception: true)
    @projects << { name: "app", origin: other, base_branch: "main", branches: [] }
    sim = commit("lab/pr-c", "version.txt" => "sim's")
    git(@work, "push", "--quiet", other, "#{sim}:refs/heads/lab/pr-c")
    app = git(@work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit-tree", "-p", sim, "-m", "app's", "#{sim}^{tree}")
    git(@work, "push", "--quiet", other, "#{app}:refs/heads/lab/pr-c")
    run_has(12, result(70, "complete", sim: sim, app: app))

    said = mcp(call("checkout", target: "run 12")).first.dig("result", "structuredContent")
    assert_equal [ 70, %w[sim app] ], said.values_at("result_id", "repositories")
    assert_equal [ [ "sim", sim ], [ "app", app ] ], said["checkouts"].map { |each| [ each["project"], git(each["path"], "rev-parse", "HEAD") ] }
    assert_match "spans sim, app: a copy of each", run!("checkout", "result", "70")
    assert_match "is not of nope: it is of sim, app", refused("nope", "run", "12")

    run!("checkout", "remove", "all")
    run_has(12, result(71, "complete", sim: sim, app: "0" * 40))
    assert_match "of app: its commit #{"0" * 40} could not be fetched", refused("run", "12")
    assert_equal [], Dir.children(@checkouts)
  end

  test "no copy is made for a run or a result that cannot be given, and why is said" do
    there = commit("lab/pr-d", "version.txt" => "d")
    git(@work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "--allow-empty", "-m", "never pushed")
    unpushed = git(@work, "rev-parse", "HEAD")
    run_has(5, result(20, "make", sim: there), state: "running", where: "at its tests")
    run_has(6, result(21, "complete", sim: unpushed))

    assert_match "run 5's result is not complete yet (running, at its tests). It has: make (`run 5 make`).", refused("run", "5")
    assert_match "run 5 has no result review", refused("run", "5", "review")
    assert_match(/its commit #{unpushed} could not be fetched from GitHub.*cannot yet be asked/, refused("run", "6"))
    assert_match "Factory does not show you run 99: Couldn't find WorkflowRun", refused("run", "99")

    # GitHub drops the commit: this machine's clone still holds it, and that does not do.
    checkout_work("run", "5", "make")
    run!("checkout", "remove", "all")
    git(@origin, "update-ref", "-d", "refs/heads/lab/pr-d")
    git(@origin, "reflog", "expire", "--expire=now", "--all")
    git(@origin, "gc", "--quiet", "--prune=now")
    assert_match "could not be fetched from GitHub", refused("run", "5", "make")
    assert_equal [], Dir.children(@checkouts)
  end

  test "a commit pushed beside the branches (refs/factory/work/) and on no branch is fetched from there and checked out exactly" do
    sha = unpushed("kept beside the branches")
    run_has(24, result(84, "complete", sim: sha))
    asked = push_answers(84, sim: sha) do |count|
      git(@work, "push", "--quiet", "origin", "#{sha}:refs/factory/work/lab/pr-x") if count == 1
      "on_origin"
    end
    path = checkout_work("run", "24")
    assert_equal [ sha, "kept beside the branches" ], [ git(path, "rev-parse", "HEAD"), File.read(File.join(path, "version.txt")) ]
    assert_equal "", git(@origin, "for-each-ref", "refs/heads/lab/pr-x"), "GitHub has no branch of it"
    assert_operator asked.call, :>=, 1
  end

  test "a commit not on GitHub is asked to be pushed, waited for, and checked out exactly, not the branch's head" do
    sha, later = unpushed("as made"), nil
    run_has(20, result(80, "complete", sim: sha))
    asked = push_answers(80, sim: sha) do |count|
      next "asked" if count < 3

      publish(sha, "lab/pr-x")
      later = commit("lab/pr-x", "version.txt" => "later work")
      "on_origin"
    end

    @client_env["GEMBANI_PUSH_WAIT"] = "3" # asks again every quarter of it, not every 3 s: the third look comes in 1.5 s
    said = run!("checkout", "run", "20")
    assert_match "Asked Factory to have result 80 pushed: waiting for laptop", said
    assert_equal 1, said.scan("Asked Factory").size, "said once, not at every look"
    path = said.lines.last.strip
    assert_equal [ sha, "as made" ], [ git(path, "rev-parse", "HEAD"), File.read(File.join(path, "version.txt")) ]
    assert_not_equal later, sha
    assert_equal 3, asked.call
    assert_equal "", git(path, "remote")

    # Now that it is there, nothing is asked.
    assert_equal sha, git(checkout_work("run", "20"), "rev-parse", "HEAD")
    assert_equal 3, asked.call
  end

  test "a push not made in time is given up on, saying whom it waits on and that it can be asked again" do
    run_has(21, result(81, "complete", sim: unpushed("never")))
    asked = push_answers(81) { "asked" }
    @client_env["GEMBANI_PUSH_WAIT"] = "1"

    said = refused("run", "21")
    assert_match "could not be fetched from GitHub", said
    assert_match "waiting for laptop. Not pushed after 1 seconds, so no copy was made. It can be asked for again: `gembani checkout result 81`", said
    assert_operator asked.call, :>, 1
    answer = mcp(call("checkout", target: "run 21")).first
    assert_equal true, answer.dig("result", "isError")
    assert_match "waiting for laptop", answer.dig("result", "content", 0, "text")
    assert_equal [], Dir.glob("*", base: @checkouts)
  end

  test "unavailable, a server without the endpoint, and an on_origin that is not so leave no copy and say why" do
    sha = unpushed("lost")
    run_has(22, result(82, "complete", sim: sha))

    assert_match "This Factory server cannot yet be asked to have it pushed.", refused("run", "22")
    push_answers(82) { "unavailable" }
    assert_match "Factory cannot have it pushed: waiting for laptop", refused("run", "22")
    push_answers(82) { "on_origin" }
    assert_match "names no lab/pr-* branch", refused("run", "22")
    push_answers(82, sim: sha, branch: "main") { "on_origin" }
    assert_match "names no lab/pr-* branch", refused("run", "22")
    commit("lab/pr-x", "version.txt" => "something else")
    push_answers(82, sim: sha) { "on_origin" }
    assert_match "that branch could not be fetched holding it", refused("run", "22")
    assert_equal [], Dir.glob("*", base: @checkouts)
  end

  test "only the repositories missing from GitHub are fetched from the branch the server names" do
    other = File.join(@sandbox, "other.git")
    system("git", "clone", "--quiet", "--bare", @origin, other, exception: true)
    @projects << { name: "app", origin: other, base_branch: "main", branches: [] }
    there = commit("lab/pr-y", "version.txt" => "sim's")
    app = unpushed("app's")
    run_has(23, result(83, "complete", sim: there, app: app))
    push_answers(83, app: app) do
      git(@work, "push", "--quiet", other, "#{app}:refs/heads/lab/pr-x")
      "on_origin"
    end

    said = mcp(call("checkout", target: "run 23")).first.dig("result", "structuredContent")
    assert_equal [ there, app ], said["checkouts"].map { |each| git(each["path"], "rev-parse", "HEAD") }
  end

  private

  # A commit made on this "other machine" and not on GitHub.
  def unpushed(text)
    git(@work, "checkout", "--quiet", "--detach", "origin/main")
    File.write(File.join(@work, "version.txt"), text)
    git(@work, "add", "-A")
    git(@work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "unpushed")
    git(@work, "rev-parse", "HEAD")
  end

  # What the machine that has it does when the server asks.
  def publish(sha, branch)
    git(@work, "push", "--quiet", "origin", "#{sha}:refs/heads/#{branch}")
  end

  # `POST /machine/results/:id/push`; the block says the state at the nth look. Returns the count.
  def push_answers(id, branch: "lab/pr-x", **revisions, &state)
    count = 0
    repositories = revisions.to_h { |name, sha| [ name.to_s, { "commit" => sha, "branch" => branch } ] }
    @pushes[id] = lambda do
      count += 1
      { result: id, run: 1, state: state.call(count), why: "waiting for laptop", repositories: repositories }
    end
    -> { count }
  end

  def result(id, name, **revisions)
    { "id" => id, "name" => name, "revisions" => revisions.transform_keys(&:to_s), "at" => "2026-12-16T12:00:00Z" }
  end

  def run_has(id, *results, state: "done", where: nil)
    @runs[id] = { "run_id" => id, "state" => state, "where" => where, "results" => (results unless results.empty?) }.compact
  end

  def checkout_work(*words)
    run!("checkout", *words).lines.last.strip
  end

  def refused(*words)
    said, status = gembani("checkout", *words)
    assert_not status.success?, said
    said
  end

  # The server's MCP `get`, in the shapes it answers with.
  def got(arguments)
    case arguments["kind"]
    when "workflow_run"
      run = @runs[arguments["run_id"]]
      return { content: [ { type: "text", text: "Couldn't find WorkflowRun with 'id'=#{arguments['run_id']}" } ], isError: true } unless run

      { structuredContent: run }
    when "work_graph" then { structuredContent: { work: (@runs.keys - @older.to_a).map { |id| { run_id: id } } } }
    when "done" then { structuredContent: { work: @older.to_a.map { |id| { run_id: id } } } }
    end
  end

  def git(directory, *arguments, check: true)
    out, err, status = Open3.capture3("git", "-C", directory, *arguments)
    assert status.success?, err if check
    out.strip
  end

  # Commits on `branch` (made from main when new) and pushes it to origin.
  def commit(branch, files, executable = false)
    from = [ "origin/#{branch}", "origin/main" ].map { |ref| `git -C #{@work} rev-parse --verify --quiet #{ref}`.strip }.find { |sha| !sha.empty? }
    git(@work, "checkout", "--quiet", "-B", branch, *from)
    files.each do |name, text|
      file = File.join(@work, name)
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, text)
      File.chmod(0o755, file) if executable
    end
    git(@work, "add", "-A", "-f")
    git(@work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "change")
    git(@work, "push", "--quiet", "origin", "HEAD:#{branch}")
    git(@work, "fetch", "--quiet", "origin")
    git(@work, "rev-parse", "HEAD")
  end

  def pull_request(number, commit)
    git(@origin, "update-ref", "refs/pull/#{number}/head", commit)
  end

  # The program's own entry point (Gembani::Cli.main, which `bin/gembani` calls), run here with the client's
  # environment and its output, error and input as files, so what it says and what the git and other processes it
  # starts say are caught as when it is started as a process: without a new Ruby loading all of it for each call.
  def gembani(*arguments, input: nil, errors: true)
    saved = ENV.to_h
    @client_env.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    out, written = File.join(@sandbox, "said"), File.join(@sandbox, "told")
    File.write(written, input.to_s)
    streams = [ $stdin, $stdout, $stderr ].map(&:dup)
    $stdout.flush
    $stdin.reopen(written)
    $stdout.reopen(out, "w")
    $stderr.reopen($stdout) if errors
    code = begin
      Gembani::Cli.main(arguments)
      0
    rescue SystemExit => ended
      ended.status
    end
    $stdout.flush
    [ File.read(out), Ended.new(code) ]
  ensure
    [ $stdin, $stdout, $stderr ].zip(streams).each { |stream, original| stream.reopen(original) if original }
    if saved
      ENV.delete_if { |name, _| !saved.key?(name) }
      saved.each { |name, value| ENV[name] = value }
    end
  end

  Ended = Struct.new(:code) { def success? = code.zero? }

  def run!(*arguments)
    said, status = gembani(*arguments)
    assert status.success?, said
    said
  end

  def checkout(target)
    run!("checkout", "sim", target).lines.last.strip
  end

  def call(name, arguments = {})
    { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }
  end

  def mcp(*messages)
    out, status = gembani("mcp", input: messages.map { |message| JSON.generate(message) }.join("\n") + "\n", errors: false)
    assert status.success?
    out.lines.map { |line| JSON.parse(line) }
  end

  def answer(method, path, head, body)
    return [ 401, "" ] unless head.include?("Bearer fm_good")
    if "#{method} #{path}" == "POST /mcp"
      arguments = JSON.parse(body).dig("params", "arguments")
      return [ 500, "" ] if arguments["repository"] == "broken"

      return [ 200, { jsonrpc: "2.0", id: 1, result: got(arguments) } ]
    end
    if (id = path[%r{\A/machine/results/(\d+)/push\z}, 1]) && method == "POST" && @pushes[id.to_i]
      return [ 200, @pushes[id.to_i].call ]
    end
    return [ 200, { machine: "laptop", repositories: @projects } ] if "#{method} #{path}" == "GET /machine/repositories"

    [ 404, "" ]
  end
end
