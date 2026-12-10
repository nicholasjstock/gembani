require "test_helper"
require "open3"
require "socket"

# bin/factory-mcp: what a session on a machine is connected to. It passes MCP
# messages on to the server with the machine's token, which the session never holds.
class LocalMcpTest < ActiveSupport::TestCase
  setup do
    @seen = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      loop do
        client = @server.accept
        head = +""
        head << client.gets until head.end_with?("\r\n\r\n")
        body = client.read(head[/Content-Length: (\d+)/i, 1].to_i)
        posted = head.start_with?("POST /mcp ")
        @seen << [ head[/Authorization: (.*)\r/, 1], body ] if posted
        message = posted ? JSON.parse(body) : {}
        status, answer = if !posted then [ "404 Not Found", "" ] # its look at the projects, by itself
        elsif head.exclude?("Bearer fm_good") then [ "401 Unauthorized", "" ]
        elsif message["id"] then [ "200 OK", JSON.generate({ jsonrpc: "2.0", id: message["id"], result: { echoed: message["method"] } }) ]
        else [ "202 Accepted", "" ]
        end
        client.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{answer.bytesize}\r\nConnection: close\r\n\r\n#{answer}")
        client.close
      end
    rescue IOError, Errno::EBADF
      nil
    end
    @file = File.join(@sandbox, "machine.env")
    File.write(@file, "FACTORY_URL=http://127.0.0.1:#{@server.addr[1]}\nFACTORY_TOKEN=fm_good\n")
  end

  teardown do
    @server.close
    @thread.kill
  end

  test "it passes each message on with the machine's token from the machine's own file, and answers only what has an id" do
    out = run_with({ "FACTORY_ENV" => @file }, [ { jsonrpc: "2.0", id: 1, method: "initialize" }, { jsonrpc: "2.0", method: "notifications/initialized" },
      { jsonrpc: "2.0", id: "b", method: "tools/list" } ])
    assert_equal [ [ 1, "initialize" ], [ "b", "tools/list" ] ], out.map { |line| [ line["id"], line.dig("result", "echoed") ] }
    assert_equal [ "Bearer fm_good" ] * 3, @seen.map(&:first)
  end

  test "a refused token, an unreachable server and a machine that is not set up are each said plainly, never a hang" do
    refused = run_with({ "FACTORY_ENV" => @file, "FACTORY_TOKEN" => "fm_wrong" }, [ { jsonrpc: "2.0", id: 1, method: "ping" } ]).sole
    assert_match "refused this machine's token", refused.dig("error", "message")
    away = run_with({ "FACTORY_ENV" => @file, "FACTORY_URL" => "http://127.0.0.1:9" }, [ { jsonrpc: "2.0", id: 1, method: "ping" } ]).sole
    assert_match "could not be reached", away.dig("error", "message")
    unset = run_with({ "FACTORY_ENV" => File.join(@sandbox, "none.env") }, [ { jsonrpc: "2.0", id: 1, method: "ping" } ]).sole
    assert_match "not connected to Factory", unset.dig("error", "message")
    assert_no_match "fm_", [ refused, away, unset ].to_json
  end

  private

  def run_with(environment, messages)
    clean = { "FACTORY_URL" => nil, "FACTORY_TOKEN" => nil }.merge(environment)
    out, status = Open3.capture2(clean, "ruby", Rails.root.join("bin/factory-mcp").to_s, stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
    assert status.success?
    out.lines.map { |line| JSON.parse(line) }
  end
end
