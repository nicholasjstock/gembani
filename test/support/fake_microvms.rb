require "json"
require "securerandom"
require "fileutils"
require "open3"
require "digest"
require "uri"
require "time"

# A stand-in for DigitalOcean's MicroVMs API over real HTTP (in-process, like FakeDigitalOcean): the options, MicroVMs,
# exec, files and checkpoints, and the registry's tags, as the docs and this account's GET /v2/microvms/options said on
# 2026-12-30. A MicroVM is a directory (its /etc/hosts is that directory's), an exec is a subprocess cut after `cut`
# seconds (DigitalOcean cuts at 40) and a checkpoint is a copy of the directory. The checks' own files are under the
# provider's root, which a test puts inside `root` (a path outside it is refused). Nothing here reaches the network or
# costs anything.
class FakeMicroVMs
  TOKEN = "dop_v1_this-is-a-secret-microvm-test-token".freeze
  MIB = 1024 * 1024
  OPTIONS = {
    "default_region" => "mkc1",
    "sizes" => [
      { "cpu" => 1, "memory" => 2048, "disk" => 10, "regions" => [ "mkc1" ], "available" => true },
      { "cpu" => 2, "memory" => 4096, "disk" => 20, "regions" => [ "mkc1" ], "available" => true },
      { "cpu" => 4, "memory" => 8192, "disk" => 40, "regions" => [ "mkc1" ], "available" => false },
      { "cpu" => 8, "memory" => 16_384, "disk" => 80, "regions" => [ "mkc1" ], "available" => false },
      { "cpu" => 16, "memory" => 32_768, "disk" => 160, "regions" => [ "mkc1" ], "available" => false }
    ],
    "account_limits" => { "max_total_count" => 20, "max_memory_bytes" => 4 * 1024 * MIB, "max_disk_bytes" => 200 * 1024 * MIB, "max_idle_timeout_seconds" => 3600 },
    "features" => [ { "name" => "file_transfer", "enabled" => true }, { "name" => "exec_pty", "enabled" => true }, { "name" => "egress_policy", "enabled" => true },
                    { "name" => "registry_credentials", "enabled" => false }, { "name" => "checkpoint_from_image", "enabled" => false },
                    { "name" => "fork", "enabled" => false }, { "name" => "image_mounts", "enabled" => false } ]
  }.freeze

  attr_reader :url, :requests, :vms, :checkpoints, :root, :cuts, :deleted_tags
  attr_accessor :token, :options, :cut, :fail_checkpoints, :file_bytes, :pushed_file, :fail_puts
  # The account's running vCPUs (nil: none), as DigitalOcean refuses a create past them; the most running at once is kept.
  attr_accessor :vcpus, :rate_limited
  # A time (epoch seconds) until which the account's calls for the hour are used up: every call is refused with 429, ratelimit-remaining 0.
  attr_accessor :used_up_until
  attr_reader :most_running

  def initialize(root:, token: TOKEN)
    @root = root
    @token = token
    @options = JSON.parse(JSON.generate(OPTIONS))
    @cut = 40
    @file_bytes = 64 * MIB
    @requests = []
    @vms = {}
    @checkpoints = {}
    @cuts = 0
    @tags = Hash.new { |hash, key| hash[key] = [] }
    @deleted_tags = []
    @most_running = 0
    @rate_limited = 0
    @lock = Mutex.new
    FileUtils.mkdir_p(root)
    @server = FakeServer.new { |method, path, head, body| @lock.synchronize { answer(method, path, head, body) } }
    @url = @server.url
  end

  def stop
    @server.stop
  end

  def calls(method = nil, pattern = nil)
    @lock.synchronize { @requests.dup }.select { |request| (method.nil? || request[:method] == method) && (pattern.nil? || request[:path].match?(pattern)) }
  end

  def live
    @vms.keys
  end

  # A tag the registry already has (with its digest).
  def registry_tag(repository, tag, digest, updated_at = Time.now)
    @tags[repository] << { "tag" => tag, "manifest_digest" => digest, "updated_at" => updated_at.utc.iso8601 }
  end

  # A MicroVM this account already has, as a crashed agent would have left it.
  def leave(tags:)
    id = SecureRandom.uuid
    FileUtils.mkdir_p(File.join(@root, "vms", id))
    @vms[id] = { "id" => id, "name" => "left", "state" => "running", "tags" => tags }
    id
  end

  def directory(id)
    File.join(@root, "vms", id)
  end

  private

  def answer(method, full, head, body)
    path, query = full.split("?", 2)
    params = URI.decode_www_form(query.to_s).to_h
    @requests << { method: method, path: full, authorization: head[/^Authorization: (.*)\r$/i, 1], body: body.to_s }
    return [ 401, { "id" => "unauthorized", "message" => "Unable to authenticate you" } ] unless head.include?("Authorization: Bearer #{@token}\r\n")
    if @used_up_until && @used_up_until > Time.now.to_i
      return [ 429, { "id" => "too_many_requests", "message" => "API Rate limit exceeded." },
               { "ratelimit-limit" => "5000", "ratelimit-remaining" => "0", "ratelimit-reset" => @used_up_until.to_s, "Retry-After" => (@used_up_until - Time.now.to_i).to_s } ]
    end
    if @rate_limited.positive?
      @rate_limited -= 1
      return [ 429, { "id" => "too_many_requests", "message" => "Too many requests" } ]
    end

    case [ method, path ]
    when [ "GET", "/v2/microvms/options" ] then return [ 200, @options ]
    when [ "POST", "/v2/microvms" ] then return create(JSON.parse(body))
    when [ "GET", "/v2/microvms" ]
      tag = params["tag_name"]
      return [ 200, { "microvms" => @vms.values.select { |vm| tag.nil? || vm["tags"].to_a.include?(tag) } } ]
    end
    if (match = path.match(%r{\A/v2/microvms/checkpoints/([^/]+)\z}))
      found = @checkpoints[match[1]]
      return [ 404, { "message" => "checkpoint not found" } ] unless found
      return [ 200, { "checkpoint" => looked_at(found) } ] if method == "GET"

      @checkpoints.delete(match[1])
      FileUtils.rm_rf(found["dir"])
      return [ 204, "" ]
    end
    if (match = path.match(%r{\A/v2/registry/[^/]+/repositories/([^/]+)/tags(?:/([^/]+))?\z}))
      tags = pushed(match[1])
      return [ 404, { "message" => "repository not found" } ] if tags.empty? && method == "GET"
      return [ 200, { "tags" => tags } ] if method == "GET"

      @tags[match[1]].reject! { |each| each["tag"] == match[2] }
      @deleted_tags << "#{match[1]}:#{match[2]}"
      return [ 204, "" ]
    end
    return [ 201, { "garbage_collection" => { "status" => "requested" } } ] if method == "POST" && path.match?(%r{\A/v2/registry/[^/]+/garbage-collection\z})

    match = path.match(%r{\A/v2/microvms/([^/]+)(?:/(exec|files|checkpoints|pause|resume))?\z})
    return [ 404, { "message" => "no such route #{method} #{path}" } ] unless match

    vm = @vms[match[1]]
    return [ 404, { "message" => "microvm not found" } ] unless vm

    case [ method, match[2] ]
    when [ "GET", nil ]
      shown = vm.dup
      vm["state"] = "running" if vm["state"] == "creating"
      [ 200, { "microvm" => shown } ]
    when [ "DELETE", nil ]
      @vms.delete(vm["id"])
      FileUtils.rm_rf(directory(vm["id"]))
      [ 204, "" ]
    when [ "POST", "exec" ] then exec(vm, JSON.parse(body))
    when [ "PUT", "files" ] then put(vm, params, body)
    when [ "GET", "files" ]
      return [ 403, { "message" => "outside the fake's root" } ] unless (local(vm, params["path"]) rescue nil)

      file = local(vm, params["path"])
      return [ 404, { "message" => "no such file" } ] unless File.file?(file)

      [ 200, File.binread(file) ]
    when [ "POST", "checkpoints" ]
      return [ 422, { "message" => "checkpoints are failing" } ] if @fail_checkpoints == :refuse

      id = SecureRandom.uuid
      dir = File.join(@root, "checkpoints", id)
      FileUtils.mkdir_p(File.dirname(dir))
      FileUtils.cp_r(directory(vm["id"]), dir)
      found = { "id" => id, "status" => "CHECKPOINT_CREATING", "name" => JSON.parse(body.to_s.empty? ? "{}" : body)["name"], "microvm_id" => vm["id"], "region" => "mkc1",
                "size" => vm["size"], "source" => vm["source"], "dir" => dir, "looks" => 0 }
      @checkpoints[id] = found
      [ 201, { "checkpoint" => found.reject { |key, _| %w[dir looks].include?(key) } } ]
    when [ "POST", "pause" ] then vm["state"] = "paused"; [ 200, { "microvm" => vm } ]
    when [ "POST", "resume" ] then vm["state"] = "running"; [ 200, { "microvm" => vm } ]
    else [ 404, { "message" => "no such route #{method} #{path}" } ]
    end
  end

  def create(json)
    return [ 422, { "message" => "max_total_count reached" } ] if @vms.size >= @options.dig("account_limits", "max_total_count")
    asked = json.dig("size", "cpu") || @checkpoints[json.dig("source", "checkpoint_id")].to_h.dig("size", "cpu").to_i
    running = @vms.values.sum { |each| each.dig("size", "cpu").to_i }
    if @vcpus && running + asked > @vcpus
      return [ 400, { "id" => "bad_request", "message" => "total running vCPU limit reached for this account (limit: #{@vcpus})" } ]
    end

    source = json["source"] || {}
    id = SecureRandom.uuid
    vm = { "id" => id, "name" => json["name"], "tags" => json["tags"], "auto_pause" => json["auto_pause"], "ingress" => json["ingress"],
           "entrypoint" => json["entrypoint"], "command" => json["command"] }
    if source["checkpoint_id"]
      return [ 400, { "message" => "region, size and environment are inherited from a checkpoint" } ] if json.key?("region") || json.key?("size") || json.key?("environment")

      found = @checkpoints[source["checkpoint_id"]]
      return [ 404, { "message" => "checkpoint not found" } ] unless found && found["status"] == "CHECKPOINT_AVAILABLE"

      FileUtils.mkdir_p(File.dirname(directory(id)))
      FileUtils.cp_r(found["dir"], directory(id))
      vm.merge!("state" => "running", "source" => source, "size" => found["size"], "image" => found["source"]["oci_ref"], "region" => "mkc1")
    else
      size = json["size"] || {}
      offered = @options["sizes"].find { |each| each["cpu"] == size["cpu"] && each["memory"] == size["memory"] && each["available"] }
      return [ 422, { "message" => "INVALID_SIZE" } ] unless offered
      return [ 422, { "message" => "MicroVMs are only in mkc1" } ] unless json["region"] == "mkc1"

      FileUtils.mkdir_p(File.join(directory(id), "etc"))
      File.write(File.join(directory(id), "etc", "hosts"), "127.0.0.1 localhost\n")
      File.write(File.join(directory(id), "booted"), "#{source['oci_ref']}\n")
      vm.merge!("state" => "creating", "source" => source, "size" => size, "image" => source["oci_ref"], "region" => json["region"])
    end
    @vms[id] = vm
    @most_running = [ @most_running, @vms.size ].max
    [ 201, { "microvm" => vm } ]
  end

  def looked_at(found)
    found["looks"] += 1
    found["status"] = @fail_checkpoints ? "CHECKPOINT_FAILED" : "CHECKPOINT_AVAILABLE" if found["status"] == "CHECKPOINT_CREATING" && found["looks"] > 1
    shown = found.reject { |key, _| %w[dir looks].include?(key) }
    shown["failure_reason"] = "the fake was told to fail" if found["status"] == "CHECKPOINT_FAILED"
    shown
  end

  # The box's /etc/... is the MicroVM's directory's; everything else must be inside the fake's root.
  def local(vm, path)
    return File.join(directory(vm["id"]), path) if path.to_s.start_with?("/etc/")
    raise ArgumentError, "the fake keeps no files outside #{@root}: #{path}" unless File.expand_path(path.to_s).start_with?("#{@root}/")

    path
  end

  def rewrite(vm, text)
    text.gsub(%r{(?<![\w/])/etc/hosts\b}) { File.join(directory(vm["id"]), "etc", "hosts") }
  end

  def exec(vm, json)
    argv = Array(json["argv"]).map { |each| rewrite(vm, each.to_s) }
    return [ 400, { "message" => "argv is required" } ] if argv.empty?

    out = err = ""
    status = nil
    Open3.popen3(*argv, chdir: directory(vm["id"])) do |stdin, stdout, stderr, waiter|
      stdin.close
      readers = [ stdout, stderr ].map { |io| Thread.new { io.read rescue "" }.tap { |thread| thread.report_on_exception = false } }
      unless waiter.join(@cut)
        Process.kill("KILL", waiter.pid) rescue nil
        @cuts += 1
        return [ 504, { "id" => "timeout", "message" => "the command did not finish within 40 seconds" } ]
      end
      out, err = readers.map(&:value)
      status = waiter.value
    end
    encode = json["output_encoding"] == "base64" ? ->(text) { [ text ].pack("m0") } : ->(text) { text.force_encoding("UTF-8").scrub }
    [ 200, { "stdout" => encode.call(out), "stderr" => encode.call(err), "exit_code" => status.exitstatus || 128 + status.termsig.to_i,
             "output_encoding" => json["output_encoding"] || "utf-8", "truncated" => false } ]
  rescue SystemCallError => error
    [ 200, { "stdout" => "", "stderr" => error.message, "exit_code" => 127, "output_encoding" => "utf-8", "truncated" => false } ]
  end

  def put(vm, params, body)
    return [ 403, { "message" => "outside the fake's root" } ] unless (local(vm, params["path"]) rescue nil)
    if @fail_puts.to_i > 0
      @fail_puts -= 1
      @requests.last[:status] = 503
      return [ 503, "<!DOCTYPE html><title>DigitalOcean - Maintenance</title>" ]
    end
    return [ 413, { "message" => "the file is over 64 MiB" } ] if body.bytesize > @file_bytes
    return [ 422, { "id" => "CHECKSUM_MISMATCH", "message" => "checksum mismatch" } ] if params["sha256"] && params["sha256"] != Digest::SHA256.hexdigest(body)

    file = local(vm, params["path"])
    return [ 404, { "message" => "the parent directory does not exist" } ] unless File.directory?(File.dirname(file))

    File.binwrite(file, body)
    File.chmod((params["mode"] || "0644").to_i(8), file)
    [ 200, { "path" => params["path"], "size_bytes" => body.bytesize, "sha256" => Digest::SHA256.hexdigest(body) } ]
  end

  # The registry's tags: those given, and those the fake docker pushed (its log of pushes).
  def pushed(repository)
    found = @tags[repository].dup
    if @pushed_file && File.file?(@pushed_file)
      File.readlines(@pushed_file).each do |line|
        reference, digest = line.split
        name, tag = reference.split("/").last.split(":")
        found << { "tag" => tag, "manifest_digest" => digest, "updated_at" => Time.now.utc.iso8601 } if name == repository && found.none? { |each| each["tag"] == tag }
      end
    end
    found
  end
end
