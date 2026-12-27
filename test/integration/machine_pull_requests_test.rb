require_relative "../test_helper"
require_relative "../support/machine_fakes"

# A person's PRs written by the machine agent with the machine's own `gh` login (open_pr,
# ready_pr, retarget_pr, merge_pr: Gembani::MachineRole::PullRequests), and the login it
# reports. `gh` here is a stand-in first on PATH: it writes down how it was run (arguments,
# directory, GH_PROMPT_DISABLED) and answers what the test scripted, in order. Nothing
# reaches GitHub.
class MachinePullRequestsTest < ClientTest
  Role = Gembani::MachineRole
  REPOSITORY = "acme/sim"
  HEAD = "a" * 40
  MOVED = "b" * 40
  MERGE = "c" * 40
  URL = "https://github.com/acme/sim/pull/7"
  FIELDS = "number,url,state,isDraft,baseRefName,headRefName,headRefOid,mergeCommit"

  def setup
    @tools = File.join(@sandbox, "tools")
    FileUtils.mkdir_p(@tools)
    @script = File.join(@sandbox, "gh-answers.json")
    @ran = File.join(@sandbox, "gh-ran.jsonl")
    File.write(@script, "[]")
    File.write(File.join(@tools, "gh"), <<~RUBY)
      #!#{RbConfig.ruby}
      require "json"
      File.open(#{@ran.inspect}, "a") { |file| file.puts(JSON.generate("argv" => ARGV, "directory" => Dir.pwd, "prompt" => ENV["GH_PROMPT_DISABLED"])) }
      answers = JSON.parse(File.read(#{@script.inspect}))
      at = answers.index { |answer| ARGV.join(" ").start_with?(answer["for"]) }
      abort "fake gh: nothing scripted for \#{ARGV.join(' ')}" unless at
      answer = answers.delete_at(at)
      File.write(#{@script.inspect}, JSON.generate(answers))
      sleep answer["sleep"] if answer["sleep"]
      $stdout.write(answer["out"].to_s)
      $stderr.write(answer["err"].to_s)
      exit answer["status"].to_i
    RUBY
    File.chmod(0o755, File.join(@tools, "gh"))
    @path = ENV["PATH"]
    ENV["PATH"] = [ @tools, @path ].join(File::PATH_SEPARATOR)
    @server = FakeFactory.new
    @said = []
  end

  def teardown
    ENV["PATH"] = @path
    @server.stop
  end

  test "open_pr opens the PR of a run's own branch with gh pr create, from no checkout and without prompts, and says its number and URL" do
    gh("pr list", out: "[]")
    gh("pr create", out: "#{URL}\n", err: "Creating pull request for lab/pr-greet-1234 into main in acme/sim\n")
    result = worker.execute("open_pr", opening)
    assert_equal({ "number" => 7, "url" => URL, "opened" => true, "base" => "main", "draft" => false }, result)
    assert_equal [
      %w[pr list -R acme/sim --head lab/pr-greet-1234 --state open --json] + [ FIELDS ],
      [ "pr", "create", "-R", "acme/sim", "--head", "lab/pr-greet-1234", "--base", "main", "--title", "Greet people", "--body", "Says hello.\n\n- twice" ]
    ], ran.map { |run| run["argv"] }
    assert_equal [ "/" ], ran.map { |run| run["directory"] }.uniq, "from no checkout"
    assert_equal [ "1" ], ran.map { |run| run["prompt"] }.uniq, "GH_PROMPT_DISABLED"

    gh("pr list", out: "[]")
    gh("pr create", out: "#{URL}\n")
    assert_equal true, worker.execute("open_pr", opening("draft" => true))["draft"]
    assert_equal "--draft", ran.last["argv"].last, "a draft only when asked for one"
  end

  test "open_pr answers with the PR already open for that head, and opens no second" do
    gh("pr list", out: JSON.generate([ pr("baseRefName" => "develop", "isDraft" => true) ]))
    result = worker.execute("open_pr", opening)
    assert_equal({ "number" => 7, "url" => URL, "opened" => false, "base" => "develop", "draft" => true }, result)
    assert_equal [ "pr list" ], ran.map { |run| run["argv"].first(2).join(" ") }, "gh pr create was not run"
  end

  test "open_pr takes only a lab/pr-* head, never the base, and a repository as owner/name: anything else is refused before gh is run" do
    {
      { "head" => "main" } => /"main" is not a run's own branch \(lab\/pr-\*\)/,
      { "head" => "feature/x" } => /is not a run's own branch/,
      { "head" => "lab/pr-x -R other/repo" } => /is not a run's own branch/,
      { "base" => "lab/pr-greet-1234" } => /is not a base branch for lab\/pr-greet-1234/,
      { "base" => "--web" } => /is not a base branch/,
      { "base" => nil } => /is not a base branch/,
      { "repository" => "sim" } => /"sim" is not a GitHub repository \(owner\/name\)/,
      { "repository" => "acme/sim/../x" } => /is not a GitHub repository/,
      { "repository" => "-R/x" } => /is not a GitHub repository/,
      { "title" => " " } => /has no title/,
      { "body" => nil } => /body is not text/,
      { "draft" => "yes" } => /draft is "yes"/
    }.each do |change, why|
      error = assert_raises(Role::Worker::Refused) { worker.execute("open_pr", opening(change)) }
      assert_match why, error.message
    end
    assert_empty ran, "gh was never run"
  end

  test "ready_pr runs gh pr ready on the PR, once" do
    gh("pr view", out: JSON.generate(pr("isDraft" => true)))
    gh("pr ready", err: "✓ Pull request acme/sim#7 is marked as \"ready for review\"\n")
    assert_equal({ "number" => 7, "url" => URL, "ready" => true }, worker.execute("ready_pr", { "repository" => REPOSITORY, "number" => 7 }))
    assert_equal [ %w[pr view 7 -R acme/sim --json] + [ FIELDS ], %w[pr ready 7 -R acme/sim] ], ran.map { |run| run["argv"] }
    assert_equal [ [ "/", "1" ] ], ran.map { |run| run.values_at("directory", "prompt") }.uniq
  end

  test "retarget_pr runs gh pr edit --base only on a PR that is open against another base" do
    retarget = { "repository" => REPOSITORY, "number" => 7, "base" => "develop" }
    gh("pr view", out: JSON.generate(pr))
    gh("pr edit", out: "#{URL}\n")
    assert_equal({ "number" => 7, "url" => URL, "base" => "develop", "retargeted" => true }, worker.execute("retarget_pr", retarget))
    assert_equal %w[pr edit 7 -R acme/sim --base develop], ran.last["argv"]

    gh("pr view", out: JSON.generate(pr("baseRefName" => "develop")))
    assert_equal({ "number" => 7, "url" => URL, "base" => "develop", "retargeted" => false }, worker.execute("retarget_pr", retarget))
    gh("pr view", out: JSON.generate(pr("state" => "MERGED")))
    error = assert_raises(Role::Worker::Refused) { worker.execute("retarget_pr", retarget) }
    assert_equal "#7 is merged, not open: its base stays main", error.message
    assert_equal 1, ran.count { |run| run["argv"][1] == "edit" }, "edited once: not when it is against that base already, nor when it is not open"
  end

  test "merge_pr makes a merge commit of exactly the head it was given, and says the merge commit" do
    gh("pr view", out: JSON.generate(pr))
    gh("pr merge", err: "✓ Merged pull request #7 (Greet people)\n")
    gh("pr view", out: JSON.generate(pr("state" => "MERGED", "mergeCommit" => { "oid" => MERGE })))
    result = worker.execute("merge_pr", merging)
    assert_equal({ "number" => 7, "url" => URL, "merged" => true, "merge_commit" => MERGE }, result)
    merge = ran.find { |run| run["argv"][1] == "merge" }
    assert_equal [ "pr", "merge", "7", "-R", "acme/sim", "--merge", "--match-head-commit", HEAD ], merge["argv"], "a merge commit: no squash, rebase, --admin, --auto or --delete-branch"
    assert_equal [ "/", "1" ], merge.values_at("directory", "prompt")

    gh("pr view", out: JSON.generate(pr("state" => "MERGED", "mergeCommit" => { "oid" => MERGE })))
    again = worker.execute("merge_pr", merging)
    assert_equal result.merge("already" => true), again, "merged at that head before: the answer, and nothing merged twice"
    assert_equal 1, ran.count { |run| run["argv"][1] == "merge" }
  end

  test "edit_pr replaces only the body of a run's own PR at the head it was given, from a file, and refuses another branch or a moved head without running gh pr edit" do
    editing = { "repository" => REPOSITORY, "number" => 7, "head" => HEAD, "body" => "Merges together with:\n- acme/other#3" }
    gh("pr view", out: JSON.generate(pr))
    gh("pr edit")
    assert_equal({ "number" => 7, "url" => URL, "edited" => true }, worker.execute("edit_pr", editing))
    edit = ran.find { |run| run["argv"][1] == "edit" }["argv"]
    assert_equal %w[pr edit 7 -R acme/sim --body-file], edit.first(6)
    assert_equal 7, edit.size, "no title, base, label or reviewer"

    [ [ pr("headRefName" => "feature"), /not a run's own branch/ ], [ pr("headRefOid" => MOVED), /the head has moved: #7 is at #{MOVED}, not #{HEAD}; nothing was edited/ ] ].each do |found, message|
      File.write(@ran, "")
      gh("pr view", out: JSON.generate(found))
      error = assert_raises(Role::Worker::Refused) { worker.execute("edit_pr", editing) }
      assert_match message, error.message
      assert_equal [ "view" ], ran.map { |run| run["argv"][1] }
    end
  end

  test "close_pr closes only a run's own PR at its head with the comment, never deleting the branch; a merged one or a moved head is refused, a closed one answered without gh pr close" do
    closing = { "repository" => REPOSITORY, "number" => 7, "head" => HEAD, "comment" => "Replaced by #9" }
    gh("pr view", out: JSON.generate(pr))
    gh("pr close")
    assert_equal({ "number" => 7, "url" => URL, "closed" => true, "state" => "CLOSED" }, worker.execute("close_pr", closing))
    close = ran.find { |run| run["argv"][1] == "close" }["argv"]
    assert_equal %w[pr close 7 -R acme/sim --comment], close.first(6)
    assert_equal 7, close.size, "no --delete-branch"

    File.write(@ran, "")
    gh("pr view", out: JSON.generate(pr("state" => "CLOSED")))
    assert_equal({ "number" => 7, "url" => URL, "closed" => true, "state" => "CLOSED", "already" => true }, worker.execute("close_pr", closing))
    assert_equal [ "view" ], ran.map { |run| run["argv"][1] }

    [ [ pr("headRefName" => "feature"), /not a run's own branch/ ], [ pr("headRefOid" => MOVED), /the head has moved: #7 is at #{MOVED}, not #{HEAD}; nothing was closed/ ],
      [ pr("state" => "MERGED"), /is merged/ ] ].each do |found, message|
      File.write(@ran, "")
      gh("pr view", out: JSON.generate(found))
      error = assert_raises(Role::Worker::Refused) { worker.execute("close_pr", closing) }
      assert_match message, error.message
      assert_equal [ "view" ], ran.map { |run| run["argv"][1] }
    end
  end

  test "merge_pr is refused when the head has moved: here when gh says so before the merge, and by GitHub when it moves under it" do
    gh("pr view", out: JSON.generate(pr("headRefOid" => MOVED)))
    error = assert_raises(Role::Worker::Refused) { worker.execute("merge_pr", merging) }
    assert_equal "the head has moved: #7 is at #{MOVED}, not #{HEAD}; nothing was merged", error.message
    assert_equal [ "view" ], ran.map { |run| run["argv"][1] }, "gh pr merge was not run"

    gh("pr view", out: JSON.generate(pr))
    gh("pr merge", err: "X Pull request #7 is not mergeable: Head branch was modified. Review and try the merge again.\n", status: 1)
    error = assert_raises(Role::Worker::Refused) { worker.execute("merge_pr", merging) }
    assert_equal "gh pr merge: X Pull request #7 is not mergeable: Head branch was modified. Review and try the merge again.", error.message
    assert_equal 1, ran.count { |run| run["argv"][1] == "merge" }, "tried once"
    assert_includes ran.last["argv"], "--match-head-commit"

    [ "abc1234", "main", nil ].each do |head|
      error = assert_raises(Role::Worker::Refused) { worker.execute("merge_pr", merging("head" => head)) }
      assert_match(/is not a full commit/, error.message)
    end
    error = assert_raises(Role::Worker::Refused) { worker.execute("merge_pr", merging("number" => "7; rm")) }
    assert_match(/is not a PR's number/, error.message)
    assert_equal 3, ran.size, "nothing more was run"
  end

  test "what GitHub refuses is said in its words, and nothing is tried again" do
    refusals = {
      [ "open_pr", opening ] => [ "pr create", "pull request create failed: GraphQL: No commits between main and lab/pr-greet-1234 (createPullRequest)" ],
      [ "ready_pr", { "repository" => REPOSITORY, "number" => 7 } ] => [ "pr ready", "GraphQL: Resource not accessible by personal access token (markPullRequestReadyForReview)" ],
      [ "retarget_pr", { "repository" => REPOSITORY, "number" => 7, "base" => "develop" } ] => [ "pr edit", "GraphQL: Proposed base branch 'develop' was not found (updatePullRequest)" ],
      [ "merge_pr", merging ] => [ "pr merge", "X Pull request #7 is not mergeable: the base branch policy prohibits the merge.\nTo have the pull request merged after all the requirements have been met, add the `--auto` flag." ]
    }
    refusals.each do |(op, arguments), (command, words)|
      File.write(@ran, "")
      op == "open_pr" ? gh("pr list", out: "[]") : gh("pr view", out: JSON.generate(pr))
      gh(command, err: "#{words}\n", status: 1)
      error = assert_raises(Role::Worker::Refused) { worker.execute(op, arguments) }
      assert_equal "gh #{command}: #{words}", error.message
      assert_equal 2, ran.size, "#{op}: one look and one try"
      assert_equal 1, ran.count { |run| run["argv"].first(2).join(" ") == command }
      assert_not ran.any? { |run| (run["argv"] & %w[--admin --auto --squash --rebase --force --delete-branch]).any? }, "nothing forced"
    end

    File.write(@ran, "")
    gh("pr view", err: "GraphQL: Could not resolve to a PullRequest with the number of 7. (repository.pullRequest)\n", status: 1)
    error = assert_raises(Role::Worker::Refused) { worker.execute("merge_pr", merging) }
    assert_equal "gh pr view: GraphQL: Could not resolve to a PullRequest with the number of 7. (repository.pullRequest)", error.message
    assert_equal 1, ran.size, "nothing was written"
  end

  test "a write gh does not finish in time may have happened: no answer, not a refusal, and it is not tried again; a look that does not finish is a refusal" do
    slow = Role::Worker.new(pull_requests: Role::PullRequests.new(timeout: 5))
    gh("pr view", out: JSON.generate(pr))
    gh("pr merge", sleep: 20)
    error = assert_raises(Role::Worker::NoAnswer) { slow.execute("merge_pr", merging) }
    assert_equal "gh pr merge did not end in 5 seconds: it may have happened", error.message
    assert_equal 1, ran.count { |run| run["argv"][1] == "merge" }

    gh("pr view", sleep: 20)
    error = assert_raises(Role::Worker::Refused) { slow.execute("merge_pr", merging) }
    assert_equal "gh pr view did not end in 5 seconds", error.message
  end

  test "a machine without gh refuses, saying so" do
    ENV["PATH"] = File.join(@sandbox, "nothing")
    error = assert_raises(Role::Worker::Refused) { worker.execute("ready_pr", { "repository" => REPOSITORY, "number" => 7 }) }
    assert_match(/\Agh pr view could not be run: /, error.message)
  end

  test "capabilities say it does these operations, and the GitHub login gh is signed in as: none when it is not signed in" do
    gh("--version", out: "gh version 2.45.0 (2025-07-18)\nhttps://github.com/cli/cli/releases/tag/v2.45.0\n")
    gh("auth status", out: "github.com\n  ✓ Logged in to github.com account octocat (keyring)\n")
    gh("api user --jq .login", out: "octocat\n")
    found = Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: nil))
    assert_equal true, found["pull_requests"]
    assert_equal({ "version" => "gh version 2.45.0 (2025-07-18)", "signed_in" => true, "login" => "octocat" }, found["gh"])
    assert_equal %w[api user --jq .login], ran.last["argv"]

    File.write(@ran, "")
    gh("--version", out: "gh version 2.45.0 (2025-07-18)\n")
    gh("auth status", err: "You are not logged into any GitHub hosts. To log in, run: gh auth login\n", status: 1)
    found = Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: nil))
    assert_equal({ "version" => "gh version 2.45.0 (2025-07-18)", "signed_in" => false, "login" => nil }, found["gh"])
    assert_equal true, found["pull_requests"]
    assert_equal [ %w[--version], %w[auth status] ], ran.map { |run| run["argv"] }, "not signed in: the login is not asked for"

    gh("--version", out: "gh version 2.45.0 (2025-07-18)\n")
    gh("auth status")
    gh("api user", err: "gh: Bad credentials (HTTP 401)\n", status: 1)
    assert_nil Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: nil))["gh"]["login"], "a login GitHub does not say is none"
  end

  private

  # What the stand-in gh answers to its next run whose arguments start with `command`.
  def gh(command, out: "", err: "", status: 0, sleep: nil)
    File.write(@script, JSON.generate(JSON.parse(File.read(@script)) << { "for" => command, "out" => out, "err" => err, "status" => status, "sleep" => sleep }))
  end

  def ran
    File.exist?(@ran) ? File.readlines(@ran).map { |line| JSON.parse(line) } : []
  end

  def pr(change = {})
    { "number" => 7, "url" => URL, "state" => "OPEN", "isDraft" => false, "baseRefName" => "main", "headRefName" => "lab/pr-greet-1234", "headRefOid" => HEAD,
      "mergeCommit" => nil }.merge(change)
  end

  def opening(change = {})
    { "repository" => REPOSITORY, "head" => "lab/pr-greet-1234", "base" => "main", "title" => "Greet people", "body" => "Says hello.\n\n- twice", "draft" => false }.merge(change)
  end

  def merging(change = {})
    { "repository" => REPOSITORY, "number" => 7, "head" => HEAD }.merge(change)
  end

  def worker
    Role::Worker.new
  end

  def agent
    Role::Agent.new(server: Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5),
                    state: Role::State.new(File.join(@sandbox, "state", "machine.json"), log: ->(line) { @said << line }),
                    worker: worker, capabilities: -> { {} }, disk: -> { nil }, log: ->(line) { @said << line })
  end
end
