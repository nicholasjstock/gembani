# Stand-ins for what the machine agent (Gembani::MachineRole) talks to, over real HTTP on
# 127.0.0.1: the Factory server's machine endpoints and a Paneyard's /mcp/admin. Plain
# Ruby; nothing here is the real server or the real Paneyard, and no job is ever run.
require "socket"
require "json"
require "digest"
require "fileutils"
require "securerandom"
require "uri"

# One request at a time. The block is given (method, path, headers, body) and returns
# [ status, content type, body ] (and, fourth, more headers), or nil to hang up without
# answering (an answer lost on the way back).
class TinyHttp
  attr_reader :url

  # `threaded`: each request is served in a thread of its own (one that takes its time does not hold up the others).
  def initialize(threaded: false, &answer)
    @answer = answer
    @server = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{@server.addr[1]}"
    @thread = Thread.new do
      loop do
        client = @server.accept
        handle = lambda do
          begin
            serve(client)
          rescue StandardError => error
            warn "#{self.class}: #{error.class}: #{error.message}"
          ensure
            client.close unless client.closed?
          end
        end
        threaded ? Thread.new(&handle) : handle.call
      end
    rescue IOError, Errno::EBADF
      nil
    end
  end

  def stop
    @server.close unless @server.closed?
    @thread.kill
  end

  private

  def serve(client)
    request_line = client.gets or return
    headers = {}
    while (line = client.gets) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.strip.downcase] = value.to_s.strip
    end
    body = client.read(headers["content-length"].to_i).to_s
    method, path = request_line.split(" ")
    status, type, said, more = @answer.call(method, path, headers, body)
    return if status.nil?

    said = said.to_s.b
    more = more.to_h.map { |name, value| "#{name}: #{value}\r\n" }.join
    client.write("HTTP/1.1 #{status}\r\nContent-Type: #{type}\r\nContent-Length: #{said.bytesize}\r\n#{more}Connection: close\r\n\r\n".b + said)
  end
end

# The Factory server as a machine sees it: POST /machine/commands, /machine/events,
# /machine/artifacts and /machine/check_artifacts, and GET /machine/results/<id>/files (the
# files of a result, `result_files`: { [ id, path ] => bytes }), each with the machine's token. A
# command is handed out until an event says how it went; each event is taken once, by its
# number, as the server's MachineEvents takes them.
class FakeFactory
  TOKEN = "fm_test_machine"

  attr_reader :requests, :events, :uploads, :claims
  attr_accessor :commands, :budget_drivers, :repositories, :result_files
  # `down`: it answers 503 to everything. `deaf` (an event kind): events of that kind are
  # taken, and the answer is lost on the way back.
  attr_accessor :down, :deaf
  # A path whose upload it refuses (422).
  attr_accessor :refuse_path
  # Refuses every session page (422).
  attr_accessor :refuse_pages
  # `hand_again`: commands are handed out even once answered (as to a machine whose answer the server never got).
  attr_accessor :hand_again
  # `hands_new_work_to_waiting`: it ignores `waits` in a call in, as a server older than 2.31 does; otherwise a machine that says it
  # waits to move is handed no queue_job and no run_check, and every other command.
  attr_accessor :hands_new_work_to_waiting
  # `client`: the program it serves at /client/gembani (nil: none).
  attr_accessor :client
  # `token`: the machine's token it takes; `machine`: its name; `minted`: the token a login hands out;
  # `skill`: the text it serves at /client/skills/gembani; `oldest`: the oldest client it supports
  # (older ones are told 426, but for /client/*); `previews`: what the machine last said it has up.
  attr_accessor :token, :machine, :minted, :skill, :oldest, :previews

  def initialize
    @requests = []
    @events = []
    @uploads = []
    @claims = []
    @commands = []
    @budget_drivers = []
    @repositories = []
    @result_files = {}
    @token = TOKEN
    @machine = "laptop"
    @minted = "fm_minted"
    @claimed = 0
    @http = TinyHttp.new { |*request| answer(*request) }
  end

  def url
    @http.url
  end

  def stop
    @http.stop
  end

  def add_command(key, op, arguments)
    @commands << { "key" => key, "op" => op, "arguments" => arguments }
  end

  def results
    events.select { |event| event["kind"] == "command_result" }.map { |event| event["payload"] }
  end

  def kinds
    events.map { |event| event["kind"] }
  end

  private

  def answer(method, path, headers, body)
    @requests << { "method" => method, "path" => path, "headers" => headers, "body" => body }
    return [ "503 Service Unavailable", "text/plain", "away" ] if down
    route, query = path.split("?", 2)
    anonymous = anonymous(method, route, headers, body)
    return anonymous if anonymous
    return json(426, "error" => "this gembani is too old: #{oldest} or newer is needed") if oldest && Gem::Version.new(headers["x-gembani-client"].to_s) < Gem::Version.new(oldest)
    return [ "401 Unauthorized", "application/json", JSON.generate("error" => "unknown machine token") ] unless headers["authorization"] == "Bearer #{token}"

    query = URI.decode_www_form(query.to_s).to_h
    case [ method, route ]
    when [ "GET", "/machine/repositories" ]
      json(200, "machine" => machine, "repositories" => repositories)
    when [ "DELETE", "/machine" ]
      json(200, "machine" => machine)
    when [ "POST", "/machine/previews" ]
      @previews = JSON.parse(body).fetch("previews")
      json(200, "machine" => machine)
    when [ "POST", "/mcp" ]
      message = JSON.parse(body)
      return [ "202 Accepted", "application/json", "{}" ] unless message["id"]

      json(200, "jsonrpc" => "2.0", "id" => message["id"], "result" => { "protocolVersion" => "2025-03-26", "serverInfo" => { "name" => "factory", "version" => "7" } })
    when [ "POST", "/machine/commands" ]
      @claims << JSON.parse(body)
      answered = results.map { |result| result["key"] }
      waiting = @claims.last["waits"] && !hands_new_work_to_waiting
      json(200, "machine" => "laptop", "commands" => commands.reject { |command| (!hand_again && answered.include?(command["key"])) || (waiting && %w[queue_job run_check].include?(command["op"])) },
                "repositories" => repositories, "budget_drivers" => budget_drivers)
    when [ "POST", "/machine/events" ]
      list = JSON.parse(body).fetch("events")
      held = list.map do |event|
        @events << event unless @events.any? { |kept| kept["seq"] == event["seq"] }
        event["seq"]
      end
      return nil if deaf && list.any? { |event| event["kind"] == deaf }

      json(200, "held" => held)
    when [ "POST", "/machine/artifacts" ], [ "POST", "/machine/check_artifacts" ], [ "POST", "/machine/session_pages" ]
      return json(422, "error" => "the file is not what its SHA-256 says") unless Digest::SHA256.hexdigest(body) == headers["x-sha256"]
      return json(422, "error" => "the server does not take pages") if route == "/machine/session_pages" && refuse_pages
      return json(422, "error" => "#{query['path']} is not a path inside the job's output") if query["path"].to_s.split("/").include?("..")

      return json(422, "error" => "#{query['path']} is refused") if refuse_path && query["path"] == refuse_path

      @uploads << query.merge("bytes" => body, "route" => route)
      [ "204 No Content", "text/plain", "" ]
    else
      return [ "200 OK", "text/plain", client ] if method == "GET" && %w[/client/gembani /client/factory].include?(route) && client
      if method == "GET" && (result = route[%r{\A/machine/results/(\d+)/files\z}, 1])
        bytes = result_files[[ result.to_i, query["path"] ]] or return json(404, "error" => "result #{result} has no file #{query['path']}")
        return json(bytes, "error" => "result #{result}'s file #{query['path']} is not ready: the run has not finished") if bytes.is_a?(Integer) # a case says a status instead of the file
        return [ "200 OK", "application/octet-stream", bytes, { "X-Sha256" => Digest::SHA256.hexdigest(bytes) } ]
      end
      json(404, "error" => "no such page")
    end
  end

  # What the server says to a program that has no token yet (login, the client's version, the skill),
  # nil for anything else.
  def anonymous(method, route, headers, body)
    case [ method, route ]
    when [ "POST", "/client/login" ]
      json(200, "secret" => "fl_example", "code" => "ABCD-EFGH", "name" => JSON.parse(body)["name"], "url" => "#{url}/machines/approve?code=ABCD-EFGH", "expires_in" => 600, "interval" => 1)
    when [ "POST", "/client/login/claim" ]
      @claimed += 1
      @claimed == 1 ? json(200, "state" => "pending") : json(200, "state" => "approved", "machine" => machine, "user" => "someone", "token" => minted)
    when [ "GET", "/client/version" ]
      json(200, "version" => client.to_s[/^\s*VERSION = "([^"]+)"/, 1], "oldest" => oldest || "1.0")
    when [ "GET", "/client/skills/gembani" ]
      skill ? [ "200 OK", "text/plain", skill ] : json(404, "error" => "no skill")
    end
  end

  # How many times a result's file was asked for.
  def fetched(path)
    requests.count { |request| request["method"] == "GET" && request["path"].include?("path=#{URI.encode_www_form_component(path)}") }
  end
  public :fetched

  def json(status, value)
    [ "#{status} X", "application/json", JSON.generate(value) ]
  end
end

# Enough of Paneyard's /mcp/admin for the machine agent: queue_run (with clientKey,
# `files` where it takes them, and the process backend's refusals), get_run (a live
# process session's transcript only when asked), list_runs, list_workspaces, register_workspace, cancel_run,
# close_session, send_session_message, get_subscription_usage, get_settings and tools/list;
# and finishing a run the way its handoff does, saving the artifacts it names.
class FakeMachinePaneyard
  attr_reader :calls, :runs, :workspaces, :root
  # :json, :sse (one event), or :drop (reads the request and hangs up).
  attr_accessor :style, :takes_files, :subscription_usage, :refuse_herdr

  def initialize(root, threaded: false)
    @root = root
    @calls = []
    @runs = {}
    @workspaces = [ { "name" => "sim", "repositoryPath" => nil, "defaultBaseBranch" => "main", "activeRuns" => 0 } ]
    @style = :json
    @takes_files = true
    Gembani::MachineRole::Paneyard.forget_schemas
    @http = TinyHttp.new(threaded: threaded) { |*request| answer(*request) }
  end

  def url
    @http.url
  end

  def stop
    @http.stop
  end

  def queued
    calls.select { |name, _| name == "queue_run" }.map(&:last)
  end

  def names
    calls.map(&:first)
  end

  def update(run_id, attributes)
    runs.fetch(run_id).merge!(attributes)
  end

  # job_finished and the shutdown after it: `files` are saved as its artifacts, where
  # Paneyard keeps them (<root>/runtime/<run>/artifacts).
  def finish(run_id, files:, outcome: "done")
    target = File.join(@root, "runtime", run_id, "artifacts")
    artifacts = files.map do |path, content|
      saved = File.join(target, path)
      FileUtils.mkdir_p(File.dirname(saved))
      File.binwrite(saved, content)
      { "path" => path, "savedTo" => saved, "bytes" => content.bytesize, "sha256" => Digest::SHA256.hexdigest(content) }
    end
    update(run_id, "status" => { "done" => "completed", "failed" => "failed", "blocked" => "stopped" }.fetch(outcome),
                   "session" => { "status" => outcome, "live" => false, "outcome" => outcome, "result" => "exit status: 0" },
                   "handoff" => { "commit" => "c" * 40, "commitsAhead" => 1, "artifacts" => artifacts, "artifactsDir" => target })
  end

  private

  def answer(method, path, _headers, body)
    return [ "404 Not Found", "text/plain", "" ] unless method == "POST" && path == "/mcp/admin"

    message = JSON.parse(body.force_encoding(Encoding::UTF_8))
    return reply(message["id"], tools) if message["method"] == "tools/list"

    name = message.dig("params", "name")
    arguments = message.dig("params", "arguments")
    calls << [ name, arguments ]
    return nil if style == :drop

    payload, error = tool(name, arguments)
    result = { "content" => [ { "type" => "text", "text" => JSON.generate(payload) } ], "structuredContent" => payload }
    result["isError"] = true if error
    reply(message["id"], result)
  end

  def reply(id, result)
    text = JSON.generate("jsonrpc" => "2.0", "id" => id, "result" => result)
    return [ "200 OK", "text/event-stream", "event: message\ndata: #{text}\n\n" ] if style == :sse

    [ "200 OK", "application/json", text ]
  end

  # Of the tools' schemas only what the agent reads: queue_run's `files`.
  def tools
    properties = { "task" => { "type" => "string" }, "instructions" => { "type" => "string" } }
    properties["files"] = { "type" => "object" } if takes_files
    { "tools" => [ { "name" => "queue_run", "inputSchema" => { "type" => "object", "properties" => properties } } ] }
  end

  # As Paneyard answers `eventsFrom` (docs/session-events.md): from the position, at most 500 events each with its seq, `next`, `exited`, `agentStatus`
  # and `source`; a run whose record is gone has `source` nil and a `reason`. A run has its events as `session_events`: a list, or
  # { list:, exited:, agent_status:, source:, reason: }.
  def session_events_of(run, from)
    own = run["session_events"]
    own = { "list" => own } if own.is_a?(Array)
    list = Array(own["list"]).each_with_index.map { |event, at| { "seq" => at, "at" => nil }.merge(event) }
    from = [ from.to_i, 0 ].max
    from = [ list.size + from, 0 ].max if from.negative?
    page = list.drop(from).first(500)
    return { "schema" => 1, "from" => 0, "next" => 0, "events" => [], "agentStatus" => own["agent_status"], "exited" => true, "source" => nil, "reason" => own["reason"] } if own["gone"]

    { "schema" => 1, "from" => from, "next" => from + page.size, "events" => page, "agentStatus" => own["agent_status"] || "working", "exited" => own["exited"] == true,
      "source" => own["source"] || "process_stream" }.compact
  end

  def live?(run)
    run["session"].is_a?(Hash) && run["session"]["live"]
  end

  def tool(name, arguments)
    case name
    when "get_settings"
      [ { "effectiveDefaultBackend" => "process", "herdr" => { "available" => false } }, false ]
    when "get_subscription_usage"
      subscription_usage ? [ subscription_usage, false ] : [ { "message" => "Subscription usage unavailable" }, true ]
    when "queue_run"
      return [ { "error" => "validation_error", "message" => "no such workspace" }, true ] unless workspaces.any? { |each| each["name"] == arguments["workspace"] }
      return [ { "error" => "job_config_invalid", "message" => "files not taken" }, true ] if arguments["files"] && !takes_files
      if arguments["backend"] == "process" && (arguments["mode"] == "headless" || arguments["herdrSession"])
        return [ { "error" => "job_config_invalid", "message" => "mode headless and herdrSession need herdr, and a process-backend job has none" }, true ]
      end
      return [ { "error" => "herdr_unavailable", "message" => refuse_herdr }, true ] if refuse_herdr && arguments["backend"] != "process"

      # A second queue_run with a clientKey answers with the run the first made.
      if arguments["clientKey"] && (same = runs.values.find { |run| run["arguments"]["clientKey"] == arguments["clientKey"] })
        return [ { "runId" => same["runId"], "status" => same["status"], "duplicate" => true }, false ]
      end

      run_id = "run-20261215-000000-#{SecureRandom.hex(2)}"
      runs[run_id] = { "runId" => run_id, "status" => "queued", "task" => arguments["task"], "driver" => arguments["driver"],
                       "backend" => arguments["backend"] || "herdr", "arguments" => arguments }
      [ { "runId" => run_id, "status" => "queued" }, false ]
    when "get_run"
      run = runs[arguments["runId"]]
      return [ { "message" => "run not found" }, true ] unless run

      said = run["transcript"] if arguments["transcriptFrom"] && run["backend"] == "process" && live?(run)
      shown = run.reject { |key, _| %w[arguments transcript session_events].include?(key) }.merge(said ? { "transcript" => { "from" => 0, "lines" => said } } : {})
      shown = shown.merge("events" => session_events_of(run, arguments["eventsFrom"])) if arguments.key?("eventsFrom") && run.key?("session_events")
      [ shown, false ]
    when "list_runs"
      mine = runs.values.select { |run| run["arguments"]["workspace"] == arguments["workspace"] }
      [ { "workspace" => arguments["workspace"], "runs" => mine.map { |run| run.reject { |key, _| key == "arguments" } } }, false ]
    when "list_workspaces"
      [ { "workspaces" => workspaces }, false ]
    when "register_workspace"
      # As Paneyard's WorkspaceRegistration#conflicts: one checkout belongs to one workspace.
      taken = workspaces.find do |each|
        next if each["name"] == arguments["addTo"]

        [ each["repositoryPath"], *Array(each["repositories"]).map { |member| member["repositoryPath"] } ].compact.any? { |path| File.expand_path(path) == File.expand_path(arguments["path"].to_s) }
      end
      return [ { "message" => "Workspace #{taken['name'].inspect} is already registered for #{arguments['path']}." }, true ] if taken
      if arguments["addTo"] # another repository of a workspace: its list, the primary first, as Paneyard's list_workspaces says it
        target = workspaces.find { |each| each["name"] == arguments["addTo"] } or return [ { "message" => "no workspace #{arguments['addTo']}" }, true ]
        list = (target["repositories"] ||= [ { "name" => File.basename(target["repositoryPath"].to_s).delete_suffix(".git"), "primary" => true, "repositoryPath" => target["repositoryPath"] } ])
        return [ { "message" => "#{arguments['name']} is in #{target['name']} already" }, true ] if list.any? { |each| each["name"] == arguments["name"] }

        list << { "name" => arguments["name"], "primary" => false, "repositoryPath" => arguments["path"], "defaultBaseBranch" => arguments["defaultBaseBranch"] }
        return [ target, false ]
      end
      return [ { "message" => "a workspace named #{arguments['name']} is already registered" }, true ] if workspaces.any? { |each| each["name"] == arguments["name"] }

      workspace = { "name" => arguments["name"], "repositoryPath" => arguments["path"], "defaultBaseBranch" => arguments["defaultBaseBranch"], "activeRuns" => 0 }
      workspaces << workspace
      [ workspace, false ]
    when "cancel_run"
      run = runs[arguments["runId"]] or return [ { "message" => "run not found" }, true ]
      return [ { "message" => "Run #{run['runId']} is #{run['status']}, not queued" }, true ] unless run["status"] == "queued" && !live?(run)

      run.merge!("status" => "stopped", "stopReason" => "Cancelled by the operator before it started.")
      [ run.slice("runId", "status", "stopReason"), false ]
    when "close_session"
      run = runs[arguments["runId"]] or return [ { "message" => "run not found" }, true ]
      return [ { "message" => "Run #{run['runId']} has no live session." }, true ] unless live?(run)

      run.merge!("status" => "failed", "session" => run["session"].merge("live" => false, "outcome" => "failed", "status" => "failed"))
      [ { "runId" => run["runId"], "status" => "failed", "outcome" => "failed", "worktree" => "kept" }, false ]
    when "send_session_message"
      run = runs[arguments["runId"]] or return [ { "message" => "no run #{arguments['runId']}" }, true ]
      return [ { "message" => "Run #{run['runId']} has no live session" }, true ] unless live?(run)

      [ { "submitted" => true, "runId" => run["runId"], "agentStatus" => run["session"]["agentStatus"] || "working" }, false ]
    else
      [ { "message" => "unknown tool" }, true ]
    end
  end
end
