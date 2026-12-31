require_relative "../test_helper"
require "open3"
require "socket"

# `gembani mcp`, as a session set up before the rename runs it (bin/factory-mcp, the old
# name's shim): what a session on a machine is connected to. It passes MCP messages on
# to the server with the machine's token, which the session never holds.
class LocalMcpTest < ClientTest
  def setup
    @seen = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      loop do
        client = @server.accept
        head = +""
        head << client.gets until head.end_with?("\r\n\r\n")
        body = client.read(head[/Content-Length: (\d+)/i, 1].to_i)
        posted = head.start_with?("POST /mcp ")
        @seen << [ head[/Authorization: (.*)\r/, 1], body, head[/X-Gembani-Job: (.*)\r/i, 1] ] if posted
        message = posted ? JSON.parse(body) : {}
        status, answer = if !posted then [ "404 Not Found", "" ] # its look at the projects, by itself
        elsif !head.include?("Bearer fm_good") then [ "401 Unauthorized", "" ]
        elsif message["id"] then [ "200 OK", JSON.generate({ jsonrpc: "2.0", id: message["id"], result: { echoed: message["method"], tools: [ { name: "get" } ] } }) ]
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

  def teardown
    @server.close
    @thread.kill
  end

  test "it passes each message on with the machine's token from the machine's own file, and answers only what has an id" do
    out = run_with({ "FACTORY_ENV" => @file }, [ { jsonrpc: "2.0", id: 1, method: "initialize" }, { jsonrpc: "2.0", method: "notifications/initialized" },
      { jsonrpc: "2.0", id: "b", method: "tools/list" } ])
    assert_equal [ [ 1, "initialize" ], [ "b", "tools/list" ] ], out.map { |line| [ line["id"], line.dig("result", "echoed") ] }
    assert_equal [ "Bearer fm_good" ] * 3, @seen.map(&:first)
    assert_includes out.last.dig("result", "tools").map { |tool| tool["name"] }, "source", "a person's session lists the local tools as before"
  end

  test "with --job it sends the job's key on every message and none of this machine's local tools; with no key it will not start; without --job nothing is added" do
    messages = [ { jsonrpc: "2.0", id: 1, method: "initialize" }, { jsonrpc: "2.0", method: "notifications/initialized" }, { jsonrpc: "2.0", id: 2, method: "tools/list" },
                 { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "preview_list", arguments: {} } }, { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "get", arguments: {} } } ]
    out = run_with({ "FACTORY_ENV" => @file, "PANEYARD_CLIENT_KEY" => "lab-9" }, messages, "--job")
    assert_equal [ "lab-9" ] * 4, @seen.map(&:last), "initialize, the notification, tools/list and the one call that is the server's"
    assert_equal true, out.find { |line| line["id"] == 3 }.dig("result", "isError"), "a local tool is answered here, as not there"
    assert_equal 4, @seen.size, "and not sent"
    assert_equal [ [ "get" ] ], out.select { |line| line["id"] == 2 }.map { |line| line.dig("result", "tools").map { |tool| tool["name"] } }, "no source, preview* or checkout* listed"
    @seen.clear
    run_with({ "FACTORY_ENV" => @file, "PANEYARD_CLIENT_KEY" => "lab-9" }, messages.first(2))
    assert_equal [ nil, nil ], @seen.map(&:last), "a person's session ignores the variable"
    out, err, status = Open3.capture3({ "FACTORY_ENV" => @file, "PANEYARD_CLIENT_KEY" => nil }, "ruby", File.join(ROOT, "bin/gembani"), "mcp", "--job", stdin_data: "")
    assert_not status.success?
    assert_match "PANEYARD_CLIENT_KEY is not set", err
  end

  test "a refused token, an unreachable server and a machine that is not set up are each said plainly, never a hang" do
    refused = only(run_with({ "FACTORY_ENV" => @file, "FACTORY_TOKEN" => "fm_wrong" }, [ { jsonrpc: "2.0", id: 1, method: "ping" } ]))
    assert_match "refused this machine's token", refused.dig("error", "message")
    away = only(run_with({ "FACTORY_ENV" => @file, "FACTORY_URL" => "http://127.0.0.1:9" }, [ { jsonrpc: "2.0", id: 1, method: "ping" } ]))
    assert_match "could not be reached", away.dig("error", "message")
    unset = only(run_with({ "FACTORY_ENV" => File.join(@sandbox, "none.env") }, [ { jsonrpc: "2.0", id: 1, method: "ping" } ]))
    assert_match "not connected to Factory", unset.dig("error", "message")
    assert_no_match "fm_", [ refused, away, unset ].to_json
  end

  test "the old names are shims: same arguments, same exit code, stdout left as gembani wrote it, the new name said on stderr" do
    home = File.join(@sandbox, "home")
    environment = { "HOME" => home, "GEMBANI_ENV" => @file, "GEMBANI_SOURCE" => File.join(home, "source"), "GEMBANI_PREVIEWS" => File.join(home, "previews") }
    gembani = PROGRAM
    factory = File.join(ROOT, "bin/factory")
    notice = "factory is now called gembani (#{gembani}): use `gembani` from now on; this name works for one more version."

    out, err, status = Open3.capture3(environment, "ruby", factory, "version")
    assert_equal [ "#{Gembani::VERSION}\n", 0 ], [ out, status.exitstatus ]
    assert_equal 1, err.scan("is now called gembani").size, "said once"
    assert_match notice, err
    out, err, status = Open3.capture3(environment, "ruby", factory, "no-such-command")
    assert_equal 2, status.exitstatus
    assert_match "gembani #{Gembani::VERSION}: use Factory from this machine", out
    assert_match "gembani preview list", out
    out, err, status = Open3.capture3(environment.merge("GEMBANI_ENV" => File.join(@sandbox, "none.env")), "ruby", factory, "sync")
    assert_equal [ "", 1 ], [ out, status.exitstatus ]
    assert_match "gembani: This machine is not signed in to Factory: run `gembani setup`", err
    assert_equal Open3.capture3(environment, "ruby", gembani, "help").first, Open3.capture3(environment, "ruby", factory, "help").first

    messages = [ { jsonrpc: "2.0", id: 1, method: "initialize" }, { jsonrpc: "2.0", id: 2, method: "tools/list" } ].map { |message| JSON.generate(message) }.join("\n") + "\n"
    [ [ factory, "mcp" ], [ File.join(ROOT, "bin/factory-mcp") ] ].each do |shim|
      out, err, status = Open3.capture3(environment, "ruby", *shim, stdin_data: messages)
      assert status.success?, err
      assert_equal [ 1, 2 ], out.lines.map { |line| JSON.parse(line)["id"] }, "stdout is MCP's alone"
      assert_match "is now called gembani", err
      assert_no_match "is now called", out
    end
    _, err, = Open3.capture3(environment, "ruby", gembani, "version")
    assert_equal "", err, "by its own name it says nothing"
    assert_not File.exist?(File.join(home, ".config")), "nothing of the real machine's was touched, and nothing was there to move"
  end

  private

  def run_with(environment, messages, *arguments)
    clean = { "HOME" => File.join(@sandbox, "home"), "FACTORY_URL" => nil, "FACTORY_TOKEN" => nil, "GEMBANI_URL" => nil, "GEMBANI_TOKEN" => nil,
              "GEMBANI_ENV" => nil, "FACTORY_SOURCE" => File.join(@sandbox, "source"), "FACTORY_PREVIEWS" => File.join(@sandbox, "previews") }.merge(environment)
    out, err, status = Open3.capture3(clean, "ruby", File.join(ROOT, "bin/factory-mcp"), *arguments, stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
    assert status.success?, err
    out.lines.map { |line| JSON.parse(line) }
  end
end
