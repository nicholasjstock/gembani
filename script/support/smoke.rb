# frozen_string_literal: true

# What the smoke tests that start a real agent share (script/smoke_checkout and
# script/smoke_checkout_push): the stand-in server's HTTP, git, the headless agent and what
# it said, and stopping and forgetting all of it.
require "digest"
require "fileutils"
require "json"
require "optparse"
require "rbconfig"
require "securerandom"
require "socket"
require "tmpdir"

GEMBANI = File.expand_path("../../bin/gembani", __dir__)
ROUNDS = 100_000
RECEIPT = ".smoke-receipt"

$stdout.sync = true
# With no locale set, what the agent says is still UTF-8.
Encoding.default_external = Encoding::UTF_8

# The options every one of them takes.
def agent_options(parser, options)
  parser.on("--model NAME", "the model the agent uses (default #{options[:model]})") { |value| options[:model] = value }
  parser.on("--budget USD", Float, "most Claude Code may spend (default #{'%.2f' % options[:budget]})") { |value| options[:budget] = value }
  parser.on("--timeout SECONDS", Float, "most it may take (default #{options[:timeout].to_i})") { |value| options[:timeout] = value }
  parser.on("--claude PATH", "the Claude Code program (default: claude on the PATH)") { |value| options[:claude] = value }
end

# A server on localhost in the Factory server's place. The block is given the request's
# path, body and headers (as sent) and returns [ status, what to say as JSON ].
class StandIn
  attr_reader :url

  def initialize(&answer)
    @answer = answer
    @server = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{@server.addr[1]}"
    @thread = Thread.new do
      loop { Thread.new(@server.accept) { |client| serve(client) } }
    rescue IOError, SystemCallError
      nil
    end
  end

  def stop
    @server.close unless @server.closed?
    @thread.kill
  end

  private

  def serve(client)
    head = +""
    head << client.gets until head.end_with?("\r\n\r\n")
    body = client.read(head[/Content-Length: (\d+)/i, 1].to_i)
    status, said = @answer.call(head.split(" ")[1], body, head)
    said = JSON.generate(said)
    client.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{said.bytesize}\r\nConnection: close\r\n\r\n#{said}")
  rescue StandardError
    nil
  ensure
    client.close
  end
end

# The MCP handshake of a server with no tools of its own (gembani adds its local ones).
def mcp_handshake(message)
  result = case message["method"]
  when "initialize"
    { protocolVersion: message.dig("params", "protocolVersion"), capabilities: { tools: {} }, serverInfo: { name: "smoke", version: "1" } }
  when "tools/list" then { tools: [] }
  else {}
  end
  [ 200, { jsonrpc: "2.0", id: message["id"], result: result } ]
end

# `env` adds to (or, with nil, takes from) an environment in which git reads no settings.
def git(directory, *arguments, env: {})
  env = { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1", "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil }.merge(env)
  out = IO.popen(env, [ "git", "-C", directory, "-c", "user.name=smoke", "-c", "user.email=smoke@localhost", *arguments ], &:read)
  raise "git #{arguments.first} failed" unless $?.success?

  out.strip
end

# Processes carrying this run's marker in their environment, wherever they moved to.
def marked(marker)
  IO.popen([ "ps", "axeww", "-o", "pid=,command=" ], err: File::NULL, &:read).lines
    .select { |line| line.include?(marker) }.map(&:to_i) - [ Process.pid ]
end

def signal(name, pid)
  Process.kill(name, pid)
rescue Errno::ESRCH, Errno::EPERM
  nil
end

# Waits for the child; false when it is still running after `seconds`.
def ended?(pid, seconds)
  until_then = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  loop do
    return true if Process.waitpid(pid, Process::WNOHANG)
    return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > until_then

    sleep 0.05
  end
end

# Ends a child and its process group.
def stop_group(pid)
  signal("TERM", -pid)
  stopped = ended?(pid, 5)
  signal("KILL", -pid)
  ended?(pid, 5) unless stopped
end

def events(file)
  return [] unless File.file?(file)

  File.foreach(file).map do |line|
    event = JSON.parse(line.scrub)
    event if event.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end.compact
end

def tool_calls(said)
  said.select { |event| event["type"] == "assistant" }.flat_map { |event| Array(event.dig("message", "content")) }
    .select { |part| part.is_a?(Hash) && part["type"] == "tool_use" }.map { |part| part["name"] }
end

def answer_of(said)
  said.reverse.find { |event| event["type"] == "result" }.to_h["result"].to_s
end

def cost(said, budget)
  result = said.reverse.find { |event| event["type"] == "result" }
  spent = result && result["total_cost_usd"]
  return "unknown: the agent did not finish to say (its cap was $#{'%.2f' % budget})" unless spent

  usage = result["usage"].to_h
  input = %w[input_tokens cache_creation_input_tokens cache_read_input_tokens].sum { |key| usage[key].to_i }
  "$#{'%.4f' % spent}, as Claude Code counts it (#{input} tokens in, #{usage['output_tokens'].to_i} out, #{result['num_turns']} turns)"
end

# Why it did not pass, as far as the agent's own output says.
def explain(said, errors)
  result = said.reverse.find { |event| event["type"] == "result" }.to_h
  puts "Tools it called: #{tool_calls(said).join(', ')}" unless tool_calls(said).empty?
  puts "Refused to it: #{JSON.generate(result['permission_denials'])[0, 1000]}" unless Array(result["permission_denials"]).empty?
  puts "Its answer: #{result['result'].to_s[-1000..] || result['result']}" if result["result"]
  complaint = File.file?(errors) ? File.read(errors).scrub.strip : ""
  puts "It said on stderr: #{complaint[-1000..] || complaint}" unless complaint.empty?
end

# [ environment, command ] of a headless agent with gembani's MCP tools as `config` says.
# No user settings, hooks, CLAUDE.md, other MCP servers or saved session; only these tools,
# and anything else is refused without asking. The sign-in is the person's own (their HOME,
# or ANTHROPIC_API_KEY); what an enclosing Claude Code session set is not passed on.
def headless_agent(options, prompt:, config:, checkouts:, tmp:, marker:)
  command = [ options[:claude], "-p", prompt, "--model", options[:model], "--output-format", "stream-json", "--verbose",
    "--mcp-config", config, "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence",
    "--tools", "Bash,Read,Glob,Grep", "--permission-mode", "dontAsk", "--add-dir", checkouts, "--max-budget-usd", options[:budget].to_s,
    "--allowedTools", "mcp__gembani__checkout", "mcp__gembani__checkout_list", "Bash(cd *)", "Bash(ruby *)" ]
  name, value = marker.split("=", 2)
  environment = { "CLAUDECODE" => nil, "CLAUDE_CODE_ENTRYPOINT" => nil, "ENABLE_TOOL_SEARCH" => "false",
    "TMPDIR" => tmp, "CLAUDE_CODE_TMPDIR" => tmp, name => value }
  [ environment, command ]
end

# What Claude Code keeps for a directory it worked in.
def forget_agent(claude, agent)
  begin
    purge = Process.spawn(claude, "purge", "--yes", agent, pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL)
    unless ended?(purge, 30)
      signal("KILL", -purge)
      ended?(purge, 5)
    end
  rescue SystemCallError
    nil # no such program: it never ran, so it kept nothing
  end
  # Its MCP logs for that directory, in the person's cache, which purge leaves.
  slug = agent.gsub(/[^A-Za-z0-9]/, "-")
  [ ENV["XDG_CACHE_HOME"], "~/.cache", "~/Library/Caches" ].compact.reject(&:empty?).each do |cache|
    FileUtils.rm_rf(File.join(File.expand_path(cache), "claude-cli-nodejs", slug))
  end
end

# Removes the sandbox and says what of it, and of the marked processes, is still there.
def remove_sandbox(sandbox, marker)
  FileUtils.rm_rf(sandbox)
  left = []
  left << sandbox if File.exist?(sandbox)
  sleep 0.2 unless marked(marker).empty?
  left.concat(marked(marker).map { |each| "process #{each}" })
end
