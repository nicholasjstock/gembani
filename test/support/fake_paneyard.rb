# The Paneyard `gembani work` installs, as a fake: a git repository (@origin) whose install
# script links this Ruby and whose bin/production answers /up and /mcp/admin. Every MCP call
# is recorded (storage/calls.jsonl) and answered with nothing, but get_run, answered from
# storage/runs/<runId>.json where a test put one. Its environment is saved as it starts
# (storage/env.json). On TERM it says whether the process named in storage/agent_pid (where
# a test put one) was still there (storage/term.json).
require "fileutils"
require "rbconfig"

module FakePaneyardOrigin
  # A copy of the client pinned at `commit`.
  def pin(target, commit, from: PROGRAM)
    source = File.file?(target) ? File.read(target) : File.read(from)
    File.write(target, source.sub(/PANEYARD_COMMIT = "\h+"/, %(PANEYARD_COMMIT = "#{commit}")), perm: 0o755)
  end

  # One more commit of the fake Paneyard's repository; `tag` tells its versions apart.
  def paneyard_commit(tag)
    unless File.directory?(@origin)
      system("git", "init", "--quiet", "-b", "main", @origin, exception: true)
      FileUtils.mkdir_p([ File.join(@origin, "script"), File.join(@origin, "bin") ])
      File.write(File.join(@origin, "script", "install_plugin_runtime"), <<~SH)
        #!/bin/sh
        set -eu
        root=$(cd "$(dirname "$0")/.." && pwd)
        mkdir -p "$root/.paneyard/runtime/bin"
        ln -sf "#{RbConfig.ruby}" "$root/.paneyard/runtime/bin/ruby"
        echo "paneyard build: ready (fake)"
      SH
      File.write(File.join(@origin, "bin", "production"), <<~RUBY, perm: 0o755)
        #!/usr/bin/env ruby
        # A stand-in for Paneyard's bin/production: /up, and every MCP call recorded.
        require "socket"
        require "json"
        storage = ENV.fetch("PANEYARD_STORAGE_DIR")
        File.write(File.join(storage, "env.json"), JSON.generate(ENV.to_h))
        crash = File.join(storage, "crash")
        if File.exist?(crash)
          warn File.read(crash)
          exit 3
        end
        server = TCPServer.new(ENV.fetch("BINDING"), Integer(ENV.fetch("PORT")))
        trap("TERM") do
          agent = File.join(storage, "agent_pid")
          if File.file?(agent)
            alive = begin
              Process.kill(0, File.read(agent).to_i)
              true
            rescue Errno::ESRCH
              false
            end
            File.write(File.join(storage, "term.json"), JSON.generate("agent_alive" => alive))
          end
          exit
        end
        loop do
          client = server.accept
          request = client.gets.to_s
          length = 0
          while (line = client.gets) && line != "\\r\\n"
            length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
          end
          body = length.positive? ? client.read(length) : ""
          if request.start_with?("POST /mcp/admin")
            call = JSON.parse(body)
            name = call.dig("params", "name")
            File.write(File.join(storage, "calls.jsonl"), JSON.generate([ name, call.dig("params", "arguments") ]) + "\\n", mode: "a")
            run = name == "get_run" && File.join(storage, "runs", "\#{File.basename(call.dig('params', 'arguments', 'runId').to_s)}.json")
            found = run && File.file?(run) ? JSON.parse(File.read(run)) : {}
            listed = File.join(storage, "list_runs.json")
            found = JSON.parse(File.read(listed)) if name == "list_runs" && File.file?(listed)
            answer = JSON.generate("jsonrpc" => "2.0", "id" => call["id"], "result" => { "content" => [], "structuredContent" => found })
          else
            answer = "ok"
          end
          client.write("HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\nContent-Length: \#{answer.bytesize}\\r\\nConnection: close\\r\\n\\r\\n\#{answer}")
          client.close
        end
      RUBY
    end
    File.write(File.join(@origin, "VERSION"), "#{tag}\n")
    system("git", "-C", @origin, "add", "-A", exception: true)
    system("git", "-C", @origin, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "--quiet", "-m", tag, exception: true)
    `git -C #{@origin} rev-parse HEAD`.strip
  end
end
