require "test_helper"
require "open3"
require "socket"

# bin/factory: the one program on a machine. Its copy of each project's source,
# its local MCP server with the `source` tool, and its setup.
class FactoryProgramTest < ActionDispatch::IntegrationTest
  setup do
    @origin = File.join(@sandbox, "github.git")
    system("git", "init", "--quiet", "--bare", "--initial-branch=main", @origin, exception: true)
    @work = File.join(@sandbox, "work")
    system("git", "clone", "--quiet", @origin, @work, err: File::NULL, exception: true)
    @first = commit("README.md" => "one")
    @projects = [ { name: "sim", origin: @origin, base_branch: "main", branches: [] } ]
    @seen = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new { serve }
    @file = File.join(@sandbox, "machine.env")
    @source = File.join(@sandbox, "source")
    @environment = { "FACTORY_ENV" => @file, "FACTORY_SOURCE" => @source, "FACTORY_URL" => nil, "FACTORY_TOKEN" => nil }
    File.write(@file, "FACTORY_URL=http://127.0.0.1:#{@server.addr[1]}\nFACTORY_TOKEN=fm_good\n")
  end

  teardown do
    @server.close
    @thread.kill
  end

  test "the local MCP server adds a source tool, answered on the machine from its own clone at origin's base" do
    listed, called = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" },
      { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "source", arguments: { project: "sim" } } })
    assert_equal %w[get source preview preview_list preview_stop preview_log], listed.dig("result", "tools").map { |tool| tool["name"] }
    project = called.dig("result", "structuredContent", "projects").sole
    assert_equal [ "sim", File.join(@source, "sim"), @first ], project.values_at("project", "path", "commit")
    assert_equal "one", File.read(File.join(@source, "sim", "README.md"))
    assert_empty `git -C #{project["path"]} branch --format='%(refname)'`.lines.grep(/refs\/heads/), "no local branch to fall behind"
    assert_equal [ "POST /mcp" ], @seen.map(&:first) - [ "GET /machine/repositories" ], "the source call itself never went to the server's MCP"
    assert_equal [ "Bearer fm_good" ], @seen.map(&:last).uniq

    refused = mcp({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "source", arguments: { project: "other" } } }).sole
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

    @server.close
    away = mcp({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "source", arguments: {} } }).sole
    assert_equal [ "sim" ], away.dig("result", "structuredContent", "projects").map { |project| project["project"] }
    assert_match "could not be reached", away.dig("result", "structuredContent", "note")
  end

  test "a machine that cannot read a GitHub address over HTTPS is tried over SSH, and told plainly when neither works" do
    @projects = [ { name: "sim", origin: "https://github.com/nobody-at-all/no-such-repository.git", base_branch: "main", branches: [] } ]
    fake = File.join(@sandbox, "bin")
    FileUtils.mkdir_p(fake)
    File.write(File.join(fake, "git"), "#!/bin/sh\necho \"$*\" >> #{@sandbox}/git.log\necho 'fatal: no' >&2\nexit 128\n")
    File.chmod(0o755, File.join(fake, "git"))
    said, = Open3.capture2e(@environment.merge("PATH" => "#{fake}:#{ENV['PATH']}"), "ruby", program, "sync")
    assert_match "PROBLEM: git clone failed: fatal: no This machine's git cannot read https://github.com/nobody-at-all/no-such-repository.git: sign it in", said
    tried = File.readlines(File.join(@sandbox, "git.log")).grep(/clone/).map { |line| line.split[-2] }
    assert_equal [ "https://github.com/nobody-at-all/no-such-repository.git", "git@github.com:nobody-at-all/no-such-repository.git" ], tried
  end

  test "while a session is open its copy follows origin by itself, as soon as the server knows the base moved" do
    assert_match "main at #{@first[0, 12]}", factory("sync")
    second = commit("README.md" => "two")
    @projects.first[:base_commit] = second
    Open3.popen2(@environment.merge("FACTORY_FOLLOW_SECONDS" => "0.2"), "ruby", program, "mcp") do |input, _, _|
      40.times { break if File.read(File.join(@source, "sim", "README.md")) == "two"; sleep 0.1 }
      input.close
    end
    assert_equal "two", File.read(File.join(@source, "sim", "README.md")), "nobody asked: it had fetched a moment before, and followed anyway"
    assert_not_includes @seen.map(&:first), "POST /mcp"
  end

  test "setup saves where the server is and the token for the owner alone, fetches the source, and never shows the token" do
    FileUtils.rm_f(@file)
    said, status = Open3.capture2e(@environment.merge("FACTORY_TOKEN" => "fm_good"), "ruby", program, "setup", "--url", "http://127.0.0.1:#{@server.addr[1]}/", "--no-claude")
    assert status.success?, said
    assert_match "Connected to http://127.0.0.1:#{@server.addr[1]} as laptop", said
    assert_match "sim: ", said
    assert_no_match "fm_good", said
    assert_equal "600", format("%o", File.stat(@file).mode & 0o777)
    assert_match "main at #{@first[0, 12]}", factory("status")

    said, status = Open3.capture2e(@environment.merge("FACTORY_TOKEN" => "fm_wrong"), "ruby", program, "setup", "--url", "http://127.0.0.1:#{@server.addr[1]}", "--no-claude")
    assert_not status.success?
    assert_match "refused this machine's token", said
    assert_no_match "fm_", said
  end

  test "the server names a machine's projects to its token only, and that look is not the machine calling in" do
    machine, token = Machine.register!("laptop")
    get "/machine/repositories"
    assert_response :unauthorized
    get "/machine/repositories", headers: { "Authorization" => "Bearer #{token}" }
    assert_response :success
    assert_equal "laptop", response.parsed_body["machine"]
    assert_equal Machine.repositories_wanted(machine).as_json, response.parsed_body["repositories"]
    assert_nil machine.reload.last_seen_at
    post "/machine/commands", headers: { "Authorization" => "Bearer #{token}" }
    assert_not_nil machine.reload.last_seen_at
  end

  private

  def program = Rails.root.join("bin/factory").to_s

  def commit(files)
    files.each { |name, text| File.write(File.join(@work, name), text) }
    system("git", "-C", @work, "add", "-A", exception: true)
    system("git", "-C", @work, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "change", exception: true)
    system("git", "-C", @work, "push", "--quiet", "origin", "HEAD:main", err: File::NULL, exception: true)
    `git -C #{@work} rev-parse HEAD`.strip
  end

  def factory(*arguments)
    said, status = Open3.capture2e(@environment, "ruby", program, *arguments)
    assert status.success?, said
    said
  end

  def mcp(*messages)
    out, status = Open3.capture2(@environment, "ruby", program, "mcp", stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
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
      @seen << [ request, head[/Authorization: (.*)\r/, 1] ]
      status, answer = if head.exclude?("Bearer fm_good") then [ "401 Unauthorized", "" ]
      elsif request == "GET /machine/repositories" then [ "200 OK", JSON.generate({ machine: "laptop", repositories: @projects }) ]
      else [ "200 OK", JSON.generate({ jsonrpc: "2.0", id: JSON.parse(body)["id"], result: { tools: [ { name: "get" } ] } }) ]
      end
      client.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{answer.bytesize}\r\nConnection: close\r\n\r\n#{answer}")
      client.close
    end
  rescue IOError, Errno::EBADF
    nil
  end
end
