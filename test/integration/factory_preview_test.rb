require_relative "../test_helper"
require "open3"
require "net/http"
require "yaml"

# `gembani preview`: a PR or branch served on the person's own machine by the
# client, from the services the repository's factory.yml declares. Run for real
# against a small stub server, with a local bare repository standing in for
# GitHub (its refs/pull/N/head as GitHub keeps a PR's head).
class FactoryPreviewTest < ClientTest
  # Answers every request with version.txt from the copy it runs in. Before it
  # starts, the service leaves a child of its own, to show the whole group ends.
  STUB = <<~RUBY.freeze
    require "socket"
    server = TCPServer.new("127.0.0.1", Integer(ENV.fetch("FACTORY_PORT")))
    loop do
      client = server.accept
      client.gets
      body = File.read("version.txt")
      client.write("HTTP/1.1 200 OK\\r\\nContent-Length: \#{body.bytesize}\\r\\nConnection: close\\r\\n\\r\\n\#{body}")
      client.close
    end
  RUBY

  FACTORY_YML = {
    "commands" => { "tests" => "true" },
    "services" => {
      "site" => { "setup" => [ "test -f version.txt && echo set-up-here | tee setup.txt" ], "run" => "sleep 600 & echo $! > child.pid; exec ruby serve.rb" },
      "silent" => "echo starting; sleep 600",
      "ends" => { "run" => "echo it-fell-over; exit 3" },
      "bad name!" => "x",
      "empty" => { "run" => " " },
      "bad setup" => { "run" => "x", "setup" => [ 1 ] }
    }
  }.freeze

  def setup
    @origin = File.join(@sandbox, "github.git")
    system("git", "init", "--quiet", "--bare", "--initial-branch=main", @origin, exception: true)
    @work = File.join(@sandbox, "work")
    system("git", "clone", "--quiet", @origin, @work, err: File::NULL, exception: true)
    @base = commit("main", "factory.yml" => FACTORY_YML.to_yaml, "serve.rb" => STUB, "version.txt" => "base")
    @projects = [ { name: "sim", origin: @origin, base_branch: "main", branches: [] } ]
    @reported = []
    @runs = {} # what `get workflow_run` answers, by id; one not here is not this person's to see
    @pushes = {} # the push endpoint's answer, by result id
    @server = FakeServer.new { |*request| answer(*request) }
    @file = File.join(@sandbox, "machine.env")
    @previews = File.join(@sandbox, "previews")
    # By their old names (still read), and never the real HOME, where the program would move what an older version kept.
    @client_env = { "HOME" => File.join(@sandbox, "home"), "FACTORY_ENV" => @file, "FACTORY_SOURCE" => File.join(@sandbox, "source"),
                     "FACTORY_PREVIEWS" => @previews, "FACTORY_URL" => nil, "FACTORY_TOKEN" => nil, "GEMBANI_URL" => nil, "GEMBANI_TOKEN" => nil,
                     "GEMBANI_ENV" => nil, "GEMBANI_SOURCE" => nil, "GEMBANI_PREVIEWS" => nil }
    File.write(@file, "FACTORY_URL=#{@server.url}\nFACTORY_TOKEN=fm_good\n")
  end

  def teardown
    # Only where something was started (a test that started none has nothing to stop).
    gembani("preview", "stop", "all") if Dir.exist?(@previews)
    @server.stop
  end

  test "services are read from factory.yml, and anything malformed is left out" do
    expected = { "site" => FACTORY_YML.dig("services", "site"), "silent" => { "run" => "echo starting; sleep 600", "setup" => [] },
                 "ends" => { "run" => "echo it-fell-over; exit 3", "setup" => [] } }
    assert_equal expected, Gembani::Services.from(YAML.safe_load(FACTORY_YML.to_yaml))
    assert_equal({}, Gembani::Services.from({ "services" => [ "site" ] }))
  end

  test "a PR is served on a free port at its head on GitHub, listed, reported to the server, and stopped with everything it started" do
    head = commit("feature", "version.txt" => "the change")
    pull_request(7, head)

    said = factory("preview", "sim", "7", "site")
    url = said.lines.last.strip
    assert_match %r{\Ahttp://localhost:\d+\z}, url
    assert_match "Setting up: test -f version.txt", said
    assert_equal "the change", Net::HTTP.get(URI(url.sub("localhost", "127.0.0.1"))), "it serves the PR's head, not origin's main"
    record = JSON.parse(File.read(File.join(@previews, "sim-pr-7-site", "preview.json")))
    copy = record["copy"]
    assert_equal [ head, url, 7 ], record.values_at("commit", "url", "pull_request")
    assert_equal "set-up-here\n", File.read(File.join(copy, "setup.txt")), "setup ran first, in the copy"
    source = File.join(@sandbox, "source", "sim")
    assert_equal @base, `git -C #{source} rev-parse HEAD`.strip, "the machine's own clone is left at origin's base"
    assert_empty `git -C #{source} worktree list --porcelain`.lines.grep(/\Aworktree /).drop(1)

    listed = factory("preview", "list")
    assert_match "sim-pr-7-site: sim PR #7 (site) at #{head[0, 12]} on #{url} since ", listed
    assert_no_match(/MOVED|STOPPED/, listed)
    assert_equal({ "project" => "sim", "service" => "site", "commit" => head, "port" => record["port"], "pull_request" => 7 },
      only(@reported.last).reject { |key, _| key == "started_at" })
    assert_match "Already up at #{head[0, 12]}", factory("preview", "sim", "#7", "site")

    child = File.read(File.join(copy, "child.pid")).to_i
    assert alive?(child)
    assert_match "Stopped sim-pr-7-site", factory("preview", "stop", "sim-pr-7-site")
    assert_not alive?(child), "the service's own children end with it"
    assert_not alive?(record["pid"])
    assert_not File.exist?(copy), "its copy is removed"
    assert_match "set-up-here", "#{factory('preview', 'log', 'sim-pr-7-site')}#{File.read(File.join(@previews, 'sim-pr-7-site', 'preview.log'))}"
    assert_match "Nothing is being previewed here.", factory("preview", "list")
    assert_equal [], @reported.last
  end

  test "when the PR's head moves, list says so and the same preview again starts it there instead of a second one" do
    first = commit("feature", "version.txt" => "first")
    pull_request(8, first)
    factory("preview", "sim", "8", "site")
    old = JSON.parse(File.read(File.join(@previews, "sim-pr-8-site", "preview.json")))

    second = commit("feature", "version.txt" => "second")
    pull_request(8, second)
    assert_match "MOVED: the head is now #{second[0, 12]}; `gembani preview sim 8 site` starts it again there", factory("preview", "list")

    said = factory("preview", "sim", "8", "site")
    assert_match "is at #{first[0, 12]} and the head is now #{second[0, 12]}: starting it again there", said
    assert_not alive?(old["pid"])
    assert_equal "second", Net::HTTP.get(URI(said.lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal [ "sim-pr-8-site" ], Dir.glob(File.join(@previews, "*", "preview.json")).map { |file| File.basename(File.dirname(file)) }
    assert_no_match "MOVED", factory("preview", "list")
  end

  test "a branch is served as origin has it; one that never answers, or ends, is stopped and its log's end said" do
    branch = commit("topic/x", "version.txt" => "on a branch")
    assert_equal "on a branch", Net::HTTP.get(URI(factory("preview", "sim", "topic/x", "site").lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_match "sim-topic-x-site: sim branch topic/x (site) at #{branch[0, 12]}", factory("preview", "list")

    said, status = gembani("preview", "sim", "main", "silent", "--timeout", "1")
    assert_not status.success?
    assert_match "silent did not answer on port", said
    assert_match "starting", said, "the end of its log"
    assert_not File.exist?(File.join(@previews, "sim-main-silent", "copy"))

    said, status = gembani("preview", "sim", "main", "ends")
    assert_not status.success?
    assert_match "(it ended)", said
    assert_match "it-fell-over", said

    said, = gembani("preview", "sim", "main")
    assert_match "names 3 services: say which (site, silent, ends)", said
    said, = gembani("preview", "sim", "no-such-branch", "site")
    assert_match "no-such-branch is not on origin", said
  end

  test "the client's MCP server opens, lists, reads and stops previews on the machine, never asking the server's MCP" do
    pull_request(9, commit("feature", "version.txt" => "over mcp"))
    listed, started, list, log, stopped = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" },
      { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "preview", arguments: { project: "sim", target: "9", service: "site" } } },
      { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "preview_list", arguments: {} } },
      { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "preview_log", arguments: { id: "sim-pr-9-site" } } },
      { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "preview_stop", arguments: { id: "sim-pr-9-site" } } })
    assert_equal %w[get source preview preview_list preview_stop preview_log checkout checkout_list checkout_remove], listed.dig("result", "tools").map { |tool| tool["name"] }
    entry = started.dig("result", "structuredContent")
    assert_equal [ "started", "sim-pr-9-site" ], entry.values_at("state", "id")
    assert_match "sim PR #9 (site)", only(list.dig("result", "structuredContent", "previews"))["said"]
    assert_match "set-up-here", log.dig("result", "structuredContent", "log")
    assert_equal [ "sim-pr-9-site" ], stopped.dig("result", "structuredContent", "stopped")
    assert_not alive?(entry["pid"])
    assert_equal 1, @seen_mcp.to_i, "only tools/list went to the server"
  end

  test "a run is served at its latest complete result (else its latest result), a result by id at its own commit, both from the base branch's services" do
    made = commit("lab/pr-a", "version.txt" => "as made")
    fixed = commit("lab/pr-a", "version.txt" => "fixed")
    commit("lab/pr-a", "version.txt" => "later work, in no result")
    run_has(310, result(511, "make", made), result(512, "complete", fixed))
    run_has(311, result(520, "make", made, "2026-12-16T10:00:00Z"), result(521, "review", fixed, "2026-12-16T11:00:00Z"), state: "running")

    said = factory("preview", "run", "310", "site")
    assert_equal "fixed", Net::HTTP.get(URI(said.lines.last.strip.sub("localhost", "127.0.0.1")))
    record = JSON.parse(File.read(File.join(@previews, "sim-run-310-site", "preview.json")))
    assert_equal [ fixed, 310, 512, "set-up-here\n" ], record.values_at("commit", "run_id", "result_id") + [ File.read(File.join(record["copy"], "setup.txt")) ]
    assert_equal({ "project" => "sim", "service" => "site", "commit" => fixed, "port" => record["port"], "run_id" => 310, "result_id" => 512 },
      only(@reported.last).reject { |key, _| key == "started_at" })
    assert_match "sim-run-310-site: sim run 310's result (result 512) (site) at #{fixed[0, 12]}", factory("preview", "list")
    assert_no_match(/MOVED|head moved|not known/, factory("preview", "list"))

    # No complete result yet: its latest.
    assert_equal "fixed", Net::HTTP.get(URI(factory("preview", "sim", "run", "#311", "site").lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal 521, JSON.parse(File.read(File.join(@previews, "sim-run-311-site", "preview.json")))["result_id"]

    # One result by id, the project said by the result alone (it spans one repository).
    said = factory("preview", "result", "511", "site")
    assert_equal "as made", Net::HTTP.get(URI(said.lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal made, JSON.parse(File.read(File.join(@previews, "sim-result-511-site", "preview.json")))["commit"]
    said, status = gembani("preview", "run", "310", "make")
    assert_not status.success?
  end

  test "the same run again is already up at the same commit, and starts again where a newer result is" do
    first = commit("lab/pr-b", "version.txt" => "first")
    run_has(320, result(530, "complete", first))
    factory("preview", "run", "320", "site")
    old = JSON.parse(File.read(File.join(@previews, "sim-run-320-site", "preview.json")))
    assert_match "Already up at #{first[0, 12]}", factory("preview", "run", "320", "site")

    second = commit("lab/pr-b", "version.txt" => "second")
    run_has(320, result(531, "complete", second))
    said = factory("preview", "run", "320", "site")
    assert_match "is at #{first[0, 12]} and the head is now #{second[0, 12]}: starting it again there", said
    assert_not alive?(old["pid"])
    assert_equal "second", Net::HTTP.get(URI(said.lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal [ "sim-run-320-site" ], Dir.glob(File.join(@previews, "*", "preview.json")).map { |file| File.basename(File.dirname(file)) }
  end

  test "a commit not on GitHub yet is asked to be pushed, waited for, then fetched and served exactly; over MCP too" do
    sha = unpushed("as made")
    run_has(330, result(540, "complete", sha))
    count = 0
    @pushes[540] = lambda do
      count += 1
      git_in(@work, "push", "--quiet", "origin", "#{sha}:refs/factory/work/lab/pr-x") if count == 3
      { result: 540, run: 330, state: count < 3 ? "asked" : "on_origin", why: "waiting for laptop",
        repositories: { "sim" => { "commit" => sha, "branch" => "lab/pr-x" } } }
    end
    @client_env["GEMBANI_PUSH_WAIT"] = "3" # asks again every quarter of it, not every 3 s: the third look comes in 1.5 s
    said = factory("preview", "run", "330", "site")
    assert_match "Asked Factory to have result 540 pushed: waiting for laptop", said
    assert_equal 1, said.scan("Asked Factory").size
    assert_equal "as made", Net::HTTP.get(URI(said.lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal sha, JSON.parse(File.read(File.join(@previews, "sim-run-330-site", "preview.json")))["commit"]
    assert_equal "", `git -C #{@origin} for-each-ref refs/heads/lab`.strip, "GitHub has no branch of it"

    started = mcp({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "preview", arguments: { target: "run 330", service: "site" } } }).first
    assert_equal [ "already up", 330, 540 ], started.dig("result", "structuredContent").values_at("state", "run_id", "result_id")
    tool = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" }).first.dig("result", "tools").find { |each| each["name"] == "preview" }
    assert_match "`run 310`", tool["description"]
    assert_match "`result 512`", tool["description"]
    assert_equal %w[target], tool.dig("inputSchema", "required")
  end

  test "work Factory does not show, or cannot have pushed, is refused in plain words and starts nothing" do
    sha = unpushed("never there")
    run_has(340, result(550, "complete", sha))
    @pushes[550] = -> { { result: 550, run: 340, state: "unavailable", why: "the machine that has it is away", repositories: {} } }

    said, status = gembani("preview", "run", "99", "site")
    assert_not status.success?
    assert_match "Factory does not show you run 99: Couldn't find WorkflowRun", said
    said, status = gembani("preview", "run", "340", "site")
    assert_not status.success?
    assert_match "Factory cannot have it pushed: the machine that has it is away", said
    said, status = gembani("preview", "run", "340", "site")
    assert_match "could not be fetched from GitHub", said
    refused = mcp({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "preview", arguments: { target: "run 99", service: "site" } } }).first
    assert refused.dig("result", "isError")
    assert_equal [], Dir.glob(File.join(@previews, "*", "preview.json"))
  end

  test "a PR and a branch whose names look like nothing of work are served as before" do
    head = commit("run-like", "version.txt" => "a branch")
    pull_request(12, head)
    assert_equal "a branch", Net::HTTP.get(URI(factory("preview", "sim", "run-like", "site").lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal "a branch", Net::HTTP.get(URI(factory("preview", "sim", "12", "site").lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_equal [ "sim-pr-12-site", "sim-run-like-site" ], Dir.glob(File.join(@previews, "*", "preview.json")).map { |file| File.basename(File.dirname(file)) }.sort
    assert_nil JSON.parse(File.read(File.join(@previews, "sim-pr-12-site", "preview.json")))["result_id"]
  end

  private

  def result(id, name, sha, at = "2026-12-16T12:00:00Z")
    { "id" => id, "name" => name, "revisions" => { "sim" => sha }, "at" => at }
  end

  def run_has(id, *results, state: "done")
    @runs[id] = { "run_id" => id, "state" => state, "results" => results }
  end

  def git_in(directory, *arguments)
    system("git", "-C", directory, *arguments, exception: true)
  end

  # A commit made on this "other machine" and not on GitHub.
  def unpushed(text)
    git_in(@work, "checkout", "--quiet", "--detach", "origin/main")
    File.write(File.join(@work, "version.txt"), text)
    git_in(@work, "add", "-A")
    git_in(@work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "unpushed")
    `git -C #{@work} rev-parse HEAD`.strip
  end

  def program = PROGRAM

  def alive?(pid)
    Process.kill(0, pid.to_i)
    !File.read("/proc/#{pid}/stat").split[2].eql?("Z")
  rescue Errno::ESRCH, Errno::ENOENT
    false
  end

  # Commits on `branch` (made from main when new) and pushes it to origin.
  def commit(branch, files)
    from = [ "origin/#{branch}", "origin/main" ].map { |ref| `git -C #{@work} rev-parse --verify --quiet #{ref}`.strip }.find { |sha| !sha.empty? }
    system("git", "-C", @work, "checkout", "--quiet", "-B", branch, *from, err: File::NULL, exception: true)
    files.each { |name, text| File.write(File.join(@work, name), text) }
    system("git", "-C", @work, "add", "-A", exception: true)
    system("git", "-C", @work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "change", exception: true)
    system("git", "-C", @work, "push", "--quiet", "origin", "HEAD:#{branch}", err: File::NULL, exception: true)
    system("git", "-C", @work, "fetch", "--quiet", "origin", exception: true)
    `git -C #{@work} rev-parse HEAD`.strip
  end

  # As GitHub keeps a PR's head: refs/pull/N/head, not a branch.
  def pull_request(number, commit)
    system("git", "-C", @origin, "update-ref", "refs/pull/#{number}/head", commit, exception: true)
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

  def factory(*arguments)
    said, status = gembani(*arguments)
    assert status.success?, said
    said
  end

  def mcp(*messages)
    out, status = gembani("mcp", input: messages.map { |message| JSON.generate(message) }.join("\n") + "\n", errors: false)
    assert status.success?
    out.lines.map { |line| JSON.parse(line) }
  end

  def answer(method, path, head, body)
    return [ 401, "" ] unless head.include?("Bearer fm_good")

    case "#{method} #{path}"
    when "GET /machine/repositories" then [ 200, { machine: "laptop", repositories: @projects } ]
    when "POST /mcp"
      unless JSON.parse(body)["method"] == "tools/call"
        @seen_mcp = @seen_mcp.to_i + 1
        return [ 200, { jsonrpc: "2.0", id: JSON.parse(body)["id"], result: { tools: [ { name: "get" } ] } } ]
      end

      arguments = JSON.parse(body).dig("params", "arguments")
      return [ 200, { jsonrpc: "2.0", id: 1, result: { structuredContent: { work: @runs.keys.map { |id| { run_id: id } } } } } ] if arguments["kind"] == "work_graph"
      return [ 200, { jsonrpc: "2.0", id: 1, result: { structuredContent: { work: [] } } } ] if arguments["kind"] == "done"

      run = @runs[arguments["run_id"]]
      return [ 200, { jsonrpc: "2.0", id: 1, result: { content: [ { type: "text", text: "Couldn't find WorkflowRun with 'id'=#{arguments['run_id']}" } ], isError: true } } ] unless arguments["kind"] == "workflow_run" && run

      [ 200, { jsonrpc: "2.0", id: 1, result: { structuredContent: run } } ]
    when %r{\APOST /machine/results/(\d+)/push\z}
      @pushes[$1.to_i] ? [ 200, @pushes[$1.to_i].call ] : [ 404, "" ]
    when "POST /machine/previews"
      @reported << JSON.parse(body)["previews"]
      [ 200, { machine: "laptop", previews: 1 } ]
    else
      @seen_mcp = @seen_mcp.to_i + 1
      [ 200, { jsonrpc: "2.0", id: JSON.parse(body)["id"], result: { tools: [ { name: "get" } ] } } ]
    end
  end
end
