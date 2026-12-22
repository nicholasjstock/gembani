require_relative "../test_helper"
require "open3"
require "socket"

# `gembani mcp` tells a session when the Factory it connected to has changed (serverInfo.version).
class LocalMcpUpdateTest < ClientTest
  LINE = "Factory was updated since this session connected (v1 → v2). Your tool list and instructions may be stale: reconnect (in Claude Code, /mcp) to read the current ones."

  def setup
    @version = "v1"
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      loop do
        client = @server.accept
        head = +""
        head << client.gets until head.end_with?("\r\n\r\n")
        body = client.read(head[/Content-Length: (\d+)/i, 1].to_i)
        unless head.start_with?("POST /mcp ") # the source's own look at the projects
          client.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
          client.close
          next
        end
        message = JSON.parse(body)
        result = case message["method"]
        when "initialize" then { protocolVersion: "2025-03-26", capabilities: { tools: { x: 1 }, logging: {} }, serverInfo: { name: "factory", version: @version } }
        when "tools/list" then { tools: [ { name: "get" } ] }
        else { content: [ { type: "text", text: "theirs" } ], isError: false }
        end
        answer = JSON.generate(jsonrpc: "2.0", id: message["id"], result: result)
        client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{answer.bytesize}\r\nConnection: close\r\n\r\n#{answer}")
        client.close
      end
    rescue IOError, Errno::EBADF
      nil
    end
    @file = File.join(@sandbox, "machine.env")
    File.write(@file, "FACTORY_URL=http://127.0.0.1:#{@server.addr[1]}\nFACTORY_TOKEN=fm_good\n")
  end

  def teardown
    @server.close
    @thread.kill
  end

  test "an unchanged server adds nothing, and initialize declares tools listChanged beside what the server said" do
    out = run_mcp(init, call(2), call(3))
    assert_equal [ 1, 2, 3 ], out.map { |line| line["id"] }
    assert_equal({ "tools" => { "x" => 1, "listChanged" => true }, "logging" => {} }, out[0].dig("result", "capabilities"))
    assert_equal [ [ { "type" => "text", "text" => "theirs" } ] ] * 2, out.drop(1).map { |line| line.dig("result", "content") }
  end

  test "a changed version sends the notification once and the line once, the server's content untouched" do
    out = run_mcp(init, call(2), :change, call(3), call(4), call(5))
    assert_equal 1, out.count { |line| line["method"] == "notifications/tools/list_changed" }
    results = out.select { |line| line["id"] && line["id"] > 1 }
    assert_equal [ { "type" => "text", "text" => "theirs" }, { "type" => "text", "text" => LINE } ], results[1].dig("result", "content")
    assert_equal [ [ { "type" => "text", "text" => "theirs" } ] ] * 3, [ results[0], results[2], results[3] ].map { |line| line.dig("result", "content") }
  end

  private

  def init = { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } }
  def call(id) = { jsonrpc: "2.0", id: id, method: "tools/call", params: { name: "get", arguments: {} } }

  # Messages go in one at a time and each is answered before the next; :change makes the server v2.
  # The look is made on every call here (UPDATE_CHECK_SECONDS=0); in use it is once a minute.
  def run_mcp(*messages)
    env = { "HOME" => File.join(@sandbox, "home"), "GEMBANI_ENV" => @file, "FACTORY_SOURCE" => File.join(@sandbox, "source"), "FACTORY_PREVIEWS" => File.join(@sandbox, "previews"),
            "GEMBANI_UPDATE_CHECK_SECONDS" => "0", "FACTORY_UPDATE_CHECK_SECONDS" => "0" }
    Open3.popen3(env, "ruby", File.join(ROOT, "bin/gembani"), "mcp") do |stdin, stdout, _err, _wait|
      out = []
      messages.each do |message|
        next @version = "v2" if message == :change

        stdin.puts JSON.generate(message)
        out << JSON.parse(stdout.gets)
        out << JSON.parse(stdout.gets) while IO.select([ stdout ], nil, nil, 0.5)
      end
      stdin.close
      out
    end
  end
end
