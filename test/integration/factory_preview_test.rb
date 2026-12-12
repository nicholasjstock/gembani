require "test_helper"
require "open3"
require "socket"
require "net/http"

# `gembani preview`: a PR or branch served on the person's own machine by the
# client, from the services the repository's factory.yml declares. Run for real
# against a small stub server, with a local bare repository standing in for
# GitHub (its refs/pull/N/head as GitHub keeps a PR's head).
class FactoryPreviewTest < ActionDispatch::IntegrationTest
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

  setup do
    @origin = File.join(@sandbox, "github.git")
    system("git", "init", "--quiet", "--bare", "--initial-branch=main", @origin, exception: true)
    @work = File.join(@sandbox, "work")
    system("git", "clone", "--quiet", @origin, @work, err: File::NULL, exception: true)
    @base = commit("main", "factory.yml" => FACTORY_YML.to_yaml, "serve.rb" => STUB, "version.txt" => "base")
    @projects = [ { name: "sim", origin: @origin, base_branch: "main", branches: [] } ]
    @reported = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { serve }
    @file = File.join(@sandbox, "machine.env")
    @previews = File.join(@sandbox, "previews")
    # By their old names (still read), and never the real HOME, where the program would move what an older version kept.
    @client_env = { "HOME" => File.join(@sandbox, "home"), "FACTORY_ENV" => @file, "FACTORY_SOURCE" => File.join(@sandbox, "source"),
                     "FACTORY_PREVIEWS" => @previews, "FACTORY_URL" => nil, "FACTORY_TOKEN" => nil, "GEMBANI_URL" => nil, "GEMBANI_TOKEN" => nil,
                     "GEMBANI_ENV" => nil, "GEMBANI_SOURCE" => nil, "GEMBANI_PREVIEWS" => nil }
    File.write(@file, "FACTORY_URL=http://127.0.0.1:#{@server.addr[1]}\nFACTORY_TOKEN=fm_good\n")
  end

  teardown do
    Open3.capture2e(@client_env, "ruby", program, "preview", "stop", "all")
    @server.close
    @thread.kill
  end

  test "the services shape is read alike by the client and by a machine, and anything malformed is left out" do
    expected = { "site" => FACTORY_YML.dig("services", "site"), "silent" => { "run" => "echo starting; sleep 600", "setup" => [] },
                 "ends" => { "run" => "echo it-fell-over; exit 3", "setup" => [] } }
    assert_equal expected, MachineRole::Repositories.services_in(FACTORY_YML)
    client, status = Open3.capture2("ruby", "-e", "load ARGV[0]; require 'yaml'; puts JSON.generate(Gembani::Services.from(YAML.safe_load($stdin.read)))",
      program, stdin_data: FACTORY_YML.to_yaml)
    assert status.success?
    assert_equal expected, JSON.parse(client)
    assert_equal({}, MachineRole::Repositories.services_in({ "services" => [ "site" ] }))
  end

  test "a PR is served on a free port at its head on GitHub, listed, reported to Lab, and stopped with everything it started" do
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
      @reported.last.sole.except("started_at"))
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
    url = factory("preview", "sim", "8", "site").lines.last.strip.sub("localhost", "127.0.0.1")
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
    assert_not_equal url, nil
  end

  test "a branch is served as origin has it; one that never answers, or ends, is stopped and its log's end said" do
    branch = commit("topic/x", "version.txt" => "on a branch")
    assert_equal "on a branch", Net::HTTP.get(URI(factory("preview", "sim", "topic/x", "site").lines.last.strip.sub("localhost", "127.0.0.1")))
    assert_match "sim-topic-x-site: sim branch topic/x (site) at #{branch[0, 12]}", factory("preview", "list")

    said, status = Open3.capture2e(@client_env, "ruby", program, "preview", "sim", "main", "silent", "--timeout", "1")
    assert_not status.success?
    assert_match "silent did not answer on port", said
    assert_match "starting", said, "the end of its log"
    assert_not File.exist?(File.join(@previews, "sim-main-silent", "copy"))

    said, status = Open3.capture2e(@client_env, "ruby", program, "preview", "sim", "main", "ends")
    assert_not status.success?
    assert_match "(it ended)", said
    assert_match "it-fell-over", said

    said, = Open3.capture2e(@client_env, "ruby", program, "preview", "sim", "main")
    assert_match "names 3 services: say which (site, silent, ends)", said
    said, = Open3.capture2e(@client_env, "ruby", program, "preview", "sim", "no-such-branch", "site")
    assert_match "no-such-branch is not on origin", said
  end

  test "the client's MCP server opens, lists, reads and stops previews on the machine, never asking the server's MCP" do
    pull_request(9, commit("feature", "version.txt" => "over mcp"))
    listed, started, list, log, stopped = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" },
      { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "preview", arguments: { project: "sim", target: "9", service: "site" } } },
      { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "preview_list", arguments: {} } },
      { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "preview_log", arguments: { id: "sim-pr-9-site" } } },
      { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "preview_stop", arguments: { id: "sim-pr-9-site" } } })
    assert_equal %w[get source preview preview_list preview_stop preview_log], listed.dig("result", "tools").map { |tool| tool["name"] }
    entry = started.dig("result", "structuredContent")
    assert_equal [ "started", "sim-pr-9-site" ], entry.values_at("state", "id")
    assert_match "sim PR #9 (site)", list.dig("result", "structuredContent", "previews").sole["said"]
    assert_match "set-up-here", log.dig("result", "structuredContent", "log")
    assert_equal [ "sim-pr-9-site" ], stopped.dig("result", "structuredContent", "stopped")
    assert_not alive?(entry["pid"])
    assert_equal 1, @seen_mcp.to_i, "only tools/list went to the server"
  end

  private

  def program = Rails.root.join("bin/gembani").to_s

  def alive?(pid)
    Process.kill(0, pid.to_i)
    !File.read("/proc/#{pid}/stat").split[2].eql?("Z")
  rescue Errno::ESRCH, Errno::ENOENT
    false
  end

  # Commits on `branch` (made from main when new) and pushes it to origin.
  def commit(branch, files)
    from = [ "origin/#{branch}", "origin/main" ].map { |ref| `git -C #{@work} rev-parse --verify --quiet #{ref}`.strip }.find(&:present?)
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

  def serve
    loop do
      client = @server.accept
      head = +""
      head << client.gets until head.end_with?("\r\n\r\n")
      body = client.read(head[/Content-Length: (\d+)/i, 1].to_i)
      request = head.lines.first.split(" ").first(2).join(" ")
      status, answer = if head.exclude?("Bearer fm_good") then [ "401 Unauthorized", "" ]
      elsif request == "GET /machine/repositories" then [ "200 OK", JSON.generate({ machine: "laptop", repositories: @projects }) ]
      elsif request == "POST /machine/previews"
        @reported << JSON.parse(body)["previews"]
        [ "200 OK", JSON.generate({ machine: "laptop", previews: 1 }) ]
      else
        @seen_mcp = @seen_mcp.to_i + 1
        [ "200 OK", JSON.generate({ jsonrpc: "2.0", id: JSON.parse(body)["id"], result: { tools: [ { name: "get" } ] } }) ]
      end
      client.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{answer.bytesize}\r\nConnection: close\r\n\r\n#{answer}")
      client.close
    end
  rescue IOError, Errno::EBADF
    nil
  end
end
