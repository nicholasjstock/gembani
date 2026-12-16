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

  private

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

  def gembani(*arguments)
    Open3.capture2e(@client_env, "ruby", PROGRAM, *arguments)
  end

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
    out, status = Open3.capture2(@client_env, "ruby", PROGRAM, "mcp", stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
    assert status.success?
    out.lines.map { |line| JSON.parse(line) }
  end

  def answer(method, path, head, _body)
    return [ 401, "" ] unless head.include?("Bearer fm_good")
    return [ 200, { machine: "laptop", repositories: @projects } ] if "#{method} #{path}" == "GET /machine/repositories"

    [ 404, "" ]
  end
end
