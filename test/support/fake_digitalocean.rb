require "json"
require "securerandom"
require "time"

# A stand-in for DigitalOcean's API over real HTTP (in-process, like FakeFactory): the account, regions, sizes, images,
# ssh keys, tags and droplets, and what was asked of it. Nothing here reaches the network or costs anything.
class FakeDigitalOcean
  TOKEN = "dop_v1_this-is-a-secret-test-token".freeze
  SIZES = [
    { "slug" => "s-8vcpu-16gb", "vcpus" => 8, "memory" => 16_384, "price_hourly" => 0.1, "available" => true, "regions" => %w[fra1 nyc1] },
    { "slug" => "c-4", "vcpus" => 4, "memory" => 8192, "price_hourly" => 0.12, "available" => true, "regions" => %w[fra1 nyc1] },
    { "slug" => "c-8-intel", "vcpus" => 8, "memory" => 16_384, "price_hourly" => 0.28, "available" => true, "regions" => %w[fra1 nyc1] },
    { "slug" => "c-8", "vcpus" => 8, "memory" => 16_384, "price_hourly" => 0.25, "available" => true, "regions" => %w[fra1 nyc1] },
    { "slug" => "c-16", "vcpus" => 16, "memory" => 32_768, "price_hourly" => 0.5, "available" => true, "regions" => %w[fra1] },
    { "slug" => "c-32", "vcpus" => 32, "memory" => 65_536, "price_hourly" => 1.0, "available" => true, "regions" => %w[nyc1] }
  ].freeze

  attr_reader :url, :requests, :droplets, :keys
  attr_accessor :token, :refuse_droplets
  attr_reader :registry_tags, :deleted_tags

  def initialize(token: TOKEN)
    @token = token
    @requests = []
    @droplets = []
    @keys = []
    @tags = []
    @registry_tags = Hash.new { |hash, key| hash[key] = [] }
    @deleted_tags = []
    @next = 1000
    @lock = Mutex.new
    @server = FakeServer.new { |method, path, head, body| @lock.synchronize { answer(method, path, head, body) } }
    @url = @server.url
  end

  def stop
    @server.stop
  end

  def calls(method = nil, pattern = nil)
    @requests.select { |request| (method.nil? || request[:method] == method) && (pattern.nil? || request[:path].match?(pattern)) }
  end

  # A droplet this account already has, as a crashed agent would have left it.
  def leave(owner:, age:, tags: nil)
    id = (@next += 1)
    @droplets << { "id" => id, "name" => "left-#{id}", "status" => "active", "created_at" => (Time.now - age).utc.iso8601, "tags" => tags || [ "gembani", "gembani-owner-#{owner}" ],
                   "networks" => { "v4" => [ { "type" => "public", "ip_address" => "203.0.113.#{id % 250}" } ] } }
    id
  end

  # Tags a registry repository already has (the newest has the latest `updated_at`).
  def registry_tag(repository, tag, updated_at)
    @registry_tags[repository] << { "tag" => tag, "updated_at" => updated_at.utc.iso8601 }
  end

  def live
    @droplets.map { |droplet| droplet["id"] }
  end

  private

  def answer(method, full, head, body)
    path, query = full.split("?", 2)
    @requests << { method: method, path: full, authorization: head[/^Authorization: (.*)\r$/i, 1], body: body.to_s }
    return [ 401, { "id" => "unauthorized", "message" => "Unable to authenticate you" } ] unless head.include?("Authorization: Bearer #{@token}\r\n")

    json = body.to_s.empty? ? {} : JSON.parse(body)
    case [ method, path ]
    when [ "GET", "/v2/account" ] then [ 200, { "account" => { "status" => "active" } } ]
    when [ "GET", "/v2/regions" ]
      [ 200, { "regions" => [ { "slug" => "fra1", "available" => true }, { "slug" => "nyc1", "available" => true }, { "slug" => "ams2", "available" => false } ] } ]
    when [ "GET", "/v2/sizes" ] then [ 200, { "sizes" => SIZES } ]
    when [ "GET", "/v2/images" ] then [ 200, { "images" => [ { "slug" => "docker-20-04" }, { "slug" => "docker-24-04" }, { "slug" => "ubuntu-24-04-x64" } ] } ]
    when [ "GET", "/v2/account/keys" ] then [ 200, { "ssh_keys" => @keys } ]
    when [ "POST", "/v2/account/keys" ]
      key = { "id" => (@next += 1), "name" => json["name"], "public_key" => json["public_key"] }
      @keys << key
      [ 201, { "ssh_key" => key } ]
    when [ "POST", "/v2/tags" ]
      @tags << json["name"]
      [ 201, { "tag" => { "name" => json["name"] } } ]
    when [ "POST", "/v2/droplets" ]
      return [ 422, { "message" => "droplet limit reached" } ] if @refuse_droplets

      id = (@next += 1)
      droplet = { "id" => id, "name" => json["name"], "status" => "active", "created_at" => Time.now.utc.iso8601, "tags" => json["tags"], "size_slug" => json["size"],
                  "image" => json["image"], "region" => json["region"], "ssh_keys" => json["ssh_keys"], "user_data" => json["user_data"],
                  "networks" => { "v4" => [ { "type" => "public", "ip_address" => "203.0.113.#{id % 250}" } ] } }
      @droplets << droplet
      [ 202, { "droplet" => droplet } ]
    when [ "GET", "/v2/droplets" ]
      tag = query.to_s[/tag_name=([^&]+)/, 1]
      [ 200, { "droplets" => @droplets.select { |droplet| tag.nil? || droplet["tags"].include?(tag) } } ]
    else
      if (repository = path[%r{\A/v2/registry/[^/]+/repositories/([^/]+)/tags\z}, 1]) && method == "GET"
        return [ 200, { "tags" => @registry_tags[repository] } ]
      end
      if (match = path.match(%r{\A/v2/registry/[^/]+/repositories/([^/]+)/tags/([^/]+)\z})) && method == "DELETE"
        @registry_tags[match[1]].reject! { |each| each["tag"] == match[2] }
        @deleted_tags << "#{match[1]}:#{match[2]}"
        return [ 204, "" ]
      end
      return [ 201, { "garbage_collection" => { "status" => "requested" } } ] if method == "POST" && path.match?(%r{\A/v2/registry/[^/]+/garbage-collection\z})

      if (id = path[%r{\A/v2/droplets/(\d+)\z}, 1])
        found = @droplets.find { |droplet| droplet["id"] == id.to_i }
        return [ 404, { "message" => "not found" } ] unless found
        return [ 200, { "droplet" => found } ] if method == "GET"

        @droplets.delete(found) if method == "DELETE"
        return [ 204, "" ]
      end
      [ 404, { "message" => "no such route #{method} #{path}" } ]
    end
  end
end
