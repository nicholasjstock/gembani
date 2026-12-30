# Plain minitest, standard library only: no gems, no Factory server, no network.
require "minitest/autorun"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"
require_relative "support/test_report" # tells bin/test how each test ended (only when bin/test asked)

ROOT = File.expand_path("..", __dir__)
PROGRAM = File.join(ROOT, "bin/gembani")
load PROGRAM # for Gembani::VERSION and Gembani::Services; it runs nothing when loaded

# Nothing of the real machine's: its settings, Claude Code's file, Paneyard or a browser.
ENV.delete_if { |name, _| name.match?(/\A(GEMBANI|FACTORY)_|\A(CLAUDE_CONFIG_DIR|PANEYARD_URL|DISPLAY|WAYLAND_DISPLAY)\z/) }

# The tests move HOME, where a version manager's `ruby` shim stops working: put the real one first.
ENV["PATH"] = [ RbConfig::CONFIG["bindir"], ENV["PATH"] ].join(File::PATH_SEPARATOR)

# A stand-in for Factory over real HTTP. The block answers each request with
# [ status, body ] (a Hash is sent as JSON).
class FakeServer
  attr_reader :url

  def initialize(&answer)
    @server = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{@server.addr[1]}"
    @thread = Thread.new do
      loop { serve(@server.accept, answer) }
    rescue IOError, Errno::EBADF
      nil
    end
  end

  def stop
    @server.close unless @server.closed?
    @thread.kill
  end

  private

  def serve(client, answer)
    head = +""
    head << client.gets until head.end_with?("\r\n\r\n")
    body = client.read(head[/Content-Length: (\d+)/i, 1].to_i)
    method, path = head.lines.first.split(" ")
    status, said, headers = answer.call(method, path, head, body)
    said = JSON.generate(said) unless said.is_a?(String)
    extra = headers.to_h.map { |key, value| "#{key}: #{value}\r\n" }.join
    client.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{said.bytesize}\r\n#{extra}Connection: close\r\n\r\n#{said}")
    client.close
  end
end

class ClientTest < Minitest::Test
  def self.test(name, &block) = define_method("test_#{name}", &block)

  # Each test has a directory of its own, which is also where HOME points.
  def before_setup
    super
    @sandbox = Dir.mktmpdir("gembani-test")
    @real_home = ENV["HOME"]
    ENV["HOME"] = File.join(@sandbox, "home")
    FileUtils.mkdir_p(ENV["HOME"])
  end

  def after_teardown
    ENV["HOME"] = @real_home
    FileUtils.rm_rf(@sandbox)
    super
  end

  # Waits for the condition itself, polling every 0.05 s, and fails saying what it waited for.
  def wait_until(what = nil, timeout: 10, &condition)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until (found = condition.call)
      flunk "timed out after #{timeout} s waiting for #{what || 'the condition'}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
    found
  end

  def assert_not(value, message = nil) = refute(value, message)
  def assert_no_match(pattern, text, message = nil) = refute_match(pattern, text, message)

  def assert_not_equal(one, other, message = nil) = refute_equal(one, other, message)
  def assert_not_includes(list, item, message = nil) = refute_includes(list, item, message)

  def only(list)
    assert_equal 1, list.size, list.inspect
    list.first
  end
end
