require_relative "machine_environments_test"
require_relative "../support/fake_digitalocean"

# The digitalocean provider (Gembani::MachineRole::Environments::DigitalOcean), without a real droplet or a real API
# call, which would spend money: DigitalOcean is an in-process HTTP stub (FakeDigitalOcean) and ssh is a script
# (support/fake_ssh) that pretends to be a droplet running docker. Everything above the provider is the same as for every
# provider, so this test also runs real checks through it, as machine_environments_test.rb does with a directory.
class DigitalOceanEnvironmentTest < MachineEnvironmentsTest
  # Only this class's own tests, not the ones it inherits its helpers from.
  def self.runnable_methods
    methods_matching(/\Atest_/) & instance_methods(false).map(&:to_s)
  end

  Droplet = Env::DigitalOcean
  SPEC = Env::Spec.new(name: "rails", dockerfile: "FROM ruby:3\n", path: "x.Dockerfile", with: [ "postgres:16" ], cpus: 8, memory: 16)

  def setup
    super
    @api = FakeDigitalOcean.new
    @ssh_root = File.join(@sandbox, "ssh")
    FileUtils.mkdir_p(@ssh_root)
    ENV["FAKE_SSH_ROOT"] = @ssh_root
    @now = Time.now
    @provider = build
    @idle = 60
  end

  def teardown
    super
    @api.stop
    ENV.delete("FAKE_SSH_ROOT")
  end

  test "size: the smallest CPU-Optimized size with the cpus and memory, read from the API; none is refused in plain words" do
    sizes = {}
    [ [ 8, 16 ], [ 1, 1 ], [ 5, 4 ], [ 2, 16 ], [ nil, nil ] ].each do |cpus, memory|
      sizes[[ cpus, memory ]] = @provider.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: cpus, memory: memory))
    end
    assert_equal({ [ 8, 16 ] => "c-8", [ 1, 1 ] => "c-4", [ 5, 4 ] => "c-8", [ 2, 16 ] => "c-8", [ nil, nil ] => "c-4" }, sizes)
    error = assert_raises(Env::Refused) { @provider.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: 64, memory: 16)) }
    assert_match(/no CPU-Optimized \(c-\*\) size in fra1 has 64 vCPUs and 16 GB of memory.*largest is c-16: 16 vCPUs, 32 GB/, error.message)
    assert_equal "c-32", build(region: "nyc1").send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: 20, memory: 8))
    assert_equal "s-8vcpu-16gb", build(size: "s-8vcpu-16gb").send(:size_for, SPEC), "a forced size is used as it is"
    assert_match(/size nope .* is not one DigitalOcean offers in fra1/, assert_raises(Env::Refused) { build(size: "nope").send(:size_for, SPEC) }.message)
  end

  test "size words: no c-* size in the region names where the account has them; no cpus or memory is not '1 vCPUs and 0 GB'; too small names the largest and what to do" do
    none = assert_raises(Env::Refused) { build(region: "lon1").send(:size_for, SPEC) }
    assert_equal "DigitalOcean offers no CPU-Optimized (c-*) size in lon1 to this account; it has them in fra1, nyc1 (GEMBANI_DIGITALOCEAN_REGION), or set GEMBANI_DIGITALOCEAN_SIZE", none.message
    large = assert_raises(Env::Refused) { @provider.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: 64)) }
    assert_match(/has 64 vCPUs \(the largest is c-16: 16 vCPUs, 32 GB\)\. New DigitalOcean accounts are limited.*larger one is asked for from DigitalOcean/, large.message)
    assert_no_match(/0 GB|1 vCPUs/, large.message)
    plain = assert_raises(Env::Refused) { @provider.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", memory: 512)) }
    assert_no_match(/vCPUs and|0 GB/, plain.message)
    nothing = Env::Spec.new(name: "x", dockerfile: "")
    api = Env::DigitalOceanAPI.new(token: FakeDigitalOcean::TOKEN, base: @api.url)
    api.define_singleton_method(:all) { |path, key| super(path, key).reject { |each| each["slug"].to_s.start_with?("c-") } }
    bare = Droplet.new(owner: "o1", token: FakeDigitalOcean::TOKEN, state: @state, api: api)
    assert_match(/offers no CPU-Optimized \(c-\*\) size in fra1 to this account; it has none in any region, or set GEMBANI_DIGITALOCEAN_SIZE/, assert_raises(Env::Refused) { bare.send(:size_for, nothing) }.message)
  end

  test "the droplet's user data lifts the ufw ssh limit and opens nothing but ssh" do
    @provider.make(SPEC).destroy
    data = @api.requests.find { |request| request[:method] == "POST" && request[:path] == "/v2/droplets" }[:body]
    commands = JSON.parse(data)["user_data"].lines.grep(/\A  - /).map { |line| line.sub("  - ", "").strip }
    assert_equal [ "shutdown -P +120", "ufw --force delete limit 22/tcp || true", "ufw allow 22/tcp || true" ], commands
  end

  test "one ssh connection per droplet: past ufw's limit of new connections nothing is refused, and destroy closes the master and its socket" do
    ENV["FAKE_SSH_LIMIT"] = "6/30"
    box = @provider.make(SPEC)
    box.start_check("k1", with: SPEC.with)
    local = File.join(@sandbox, "local")
    FileUtils.mkdir_p(local)
    File.write(File.join(local, "a"), "x")
    box.put(local, "code")
    assert_equal 0, box.run("true", env: {}, chdir: ".", log: File.join(@sandbox, "log"))
    out = File.join(@sandbox, "fetched")
    FileUtils.mkdir_p(out)
    box.fetch("code", out)
    connections = File.read(File.join(@ssh_root, "connections.log")).lines
    assert_equal 1, connections.size, "every call rode the one connection"
    assert_operator File.read(File.join(@ssh_root, "ssh.log")).lines.size, :>, 12
    socket = @provider.instance_variable_get(:@masters).values.first
    assert_operator File.stat(File.dirname(socket)).mode & 0o777, :==, 0o700
    assert File.exist?(socket)
    box.destroy
    assert_not File.exist?(socket), "the master's socket is gone"
    assert_match(/ -O exit/, File.read(File.join(@ssh_root, "ssh.log")))
    assert_empty @provider.instance_variable_get(:@masters)
  ensure
    ENV.delete("FAKE_SSH_LIMIT")
  end

  test "without a master the fake's limit refuses: the old one-connection-per-call way fails" do
    ENV["FAKE_SSH_LIMIT"] = "6/30"
    plain = [ File.expand_path("../support/fake_ssh", __dir__), "-T", "root@203.0.113.7" ]
    results = 8.times.map { Env.capture([ *plain, "docker version" ]).last }
    assert_equal [ true ] * 6 + [ false ] * 2, results
  ensure
    ENV.delete("FAKE_SSH_LIMIT")
  end

  test "a refused or reset connection is tried again with a pause; a command's own failure is not" do
    ENV["FAKE_SSH_REFUSE"] = "3"
    box = @provider.make(SPEC)
    assert File.exist?(@provider.instance_variable_get(:@masters).values.first)
    box.destroy
    remote = Env::RemoteDocker.new(owner: "o1", ssh: [ "x" ], droplet: nil, digitalocean: @provider)
    tries = 0
    remote.define_singleton_method(:remote) { |_text| [ "sh", "-c", (tries += 1) < 3 ? "echo 'ssh: connect to host h port 22: Connection reset by peer' >&2; exit 255" : "echo ok" ] }
    assert_equal [ "ok\n", true ], remote.shell("x")
    assert_equal 3, tries
    tries = 0
    remote.define_singleton_method(:remote) { |_text| tries += 1; [ "sh", "-c", "echo 'no such container' >&2; exit 1" ] }
    assert_equal [ "no such container\n", false ], remote.shell("x")
    assert_equal 1, tries, "a command's own failure is returned at once"
    tries = 0
    remote.define_singleton_method(:remote) { |_text| tries += 1; [ "sh", "-c", "echo 'ssh: connect to host h port 22: Connection refused' >&2; exit 255" ] }
    assert_equal false, remote.shell("x").last
    assert_equal Env::RemoteDocker::RETRIES + 1, tries, "a few times, then it says so"
  ensure
    ENV.delete("FAKE_SSH_REFUSE")
  end

  test "the droplet is waited for until cloud-init is done, then Docker must answer again" do
    @provider.make(SPEC).destroy
    lines = File.read(File.join(@ssh_root, "ssh.log")).lines.map { |line| line[/(docker version|cloud-init)/, 1] }.compact
    assert_equal [ "docker version", "cloud-init", "docker version" ], lines.first(3)
  end

  test "unavailable says why in plain words: no token, a token DigitalOcean refuses, an unknown region, a region not taking droplets, an API that does not answer" do
    assert_nil @provider.unavailable
    assert_match(/no DigitalOcean token: set GEMBANI_DIGITALOCEAN_TOKEN in this machine's machine\.env/, build(token: "").unavailable)
    assert_match(/refused the token \(HTTP 401\)/, build(token: "wrong-token").unavailable)
    assert_match(/no region mars1 \(it has ams2, fra1, nyc1\)/, build(region: "mars1").unavailable)
    assert_match(/not making droplets in the region ams2/, build(region: "ams2").unavailable)
    @api.stop
    assert_match(/DigitalOcean does not answer/, build.unavailable)
    assert_raises(Env::Refused) { build(token: "").make(SPEC) }
    assert_empty @api.calls("POST", /droplets/)
  end

  test "a droplet is a box: made tagged with this machine's key, its checks run, files go in and out as tar, the droplet is deleted at the end" do
    box = @provider.make(SPEC)
    droplet = @api.droplets.first
    assert_equal droplet["id"].to_s, box.id
    assert_equal %w[gembani gembani-owner-o1], droplet["tags"]
    assert_equal [ "c-8", "docker-24-04", "fra1" ], droplet.values_at("size_slug", "image", "region")
    assert_equal [ @api.keys.first["id"] ], droplet["ssh_keys"]
    assert_match(/shutdown -P \+120/, droplet["user_data"])
    key = File.join(@state, "digitalocean_ed25519")
    assert_equal 0o600, File.stat(key).mode & 0o777
    assert_equal File.read("#{key}.pub").split.first(2).join(" "), @api.keys.first["public_key"]
    assert_equal 1, @api.calls("POST", %r{/account/keys}).size
    dir = box.start_check("k1", with: SPEC.with)
    assert_equal "/factory/k1", dir
    local = File.join(@sandbox, "local")
    FileUtils.mkdir_p(File.join(local, "sub"))
    File.write(File.join(local, "sub", "a.txt"), "hello\n")
    script = File.join(@sandbox, "command.sh")
    File.write(script, "echo \"in $PWD $X\"\ncp sub/a.txt \"$FACTORY_OUT/a.txt\"\nexit 3\n")
    box.put(local, "code")
    box.put(script, "command.sh")
    box.put(File.join(@sandbox, "empty-out").tap { |path| FileUtils.mkdir_p(path) }, "out")
    log = File.join(@sandbox, "log")
    code = box.run("cd sub && cp a.txt ../b.txt; echo \"on $X\"; cp ../b.txt \"$FACTORY_OUT/b.txt\"; exit 3", env: { "X" => "1; echo no", "FACTORY_OUT" => "#{dir}/out" }, chdir: "code", log: log)
    assert_equal 3, code
    assert_match(/\Aon 1; echo no\n\z/, File.read(log), "output appended to the log, an argument is one argument")
    out = File.join(@sandbox, "fetched")
    FileUtils.mkdir_p(out)
    box.fetch("out", out)
    assert_equal "hello\n", File.read(File.join(out, "b.txt"))
    assert_predicate box, :reusable?
    box.end_check
    assert_not Dir.exist?(File.join(@ssh_root, droplet_host(droplet), "containers", "gembani-box-o1-*"))
    box.destroy
    assert_empty @api.live, "the droplet is deleted"
    assert_equal 1, @api.calls("DELETE").size
    again = build.make(SPEC)
    assert_equal 1, @api.calls("POST", %r{/account/keys}).size, "the key is registered once, then found by its public key"
    again.destroy
  end

  test "interrupt ends the remote process at once and the box is not reused" do
    box = @provider.make(SPEC)
    box.start_check("k1", with: [])
    log = File.join(@sandbox, "log")
    began = Time.now
    runner = Thread.new { box.run("sleep 30", env: {}, chdir: ".", log: log) }
    sleep 1
    box.interrupt
    code = runner.value
    assert_operator Time.now - began, :<, 15
    assert_not_equal 0, code
    refute_predicate box, :reusable?
    box.destroy
    assert_empty @api.live
  end

  test "the image is built once per Dockerfile on a droplet, keyed by its SHA-256, and the with images run beside the box on a network of the check's own" do
    box = @provider.make(SPEC)
    box.start_check("k1", with: SPEC.with)
    log = File.read(File.join(@ssh_root, "ssh.log")).delete("\\")
    assert_match(/docker build --tag gembani-environment:#{Digest::SHA256.hexdigest(SPEC.dockerfile)} /, log)
    assert_match(/docker network create --label io.gembani.machine=o1 --label io.gembani.kind=network gembani-net-o1-/, log)
    assert_match(/docker run -d --name gembani-with-o1-\S+ --network gembani-net-o1-\S+ --network-alias postgres /, log)
    assert_no_match(/--cpus|--memory/, log, "the droplet is the limit")
    box.end_check
    box.start_check("k2", with: [])
    assert_equal 1, log.scan("docker build").size
    box.destroy
  end

  test "a droplet that does not answer, or that DigitalOcean will not make, leaves nothing and says so" do
    @api.refuse_droplets = true
    error = assert_raises(Env::Failed) { @provider.make(SPEC) }
    assert_match(/would not make a droplet: DigitalOcean answered 422: droplet limit reached/, error.message)
    @api.refuse_droplets = false
    silent = Droplet.new(owner: "o1", token: FakeDigitalOcean::TOKEN, state: @state, api: Env::DigitalOceanAPI.new(token: FakeDigitalOcean::TOKEN, base: @api.url), ssh: "false", poll: 0.01, ready: 0.05, clock: -> { Time.now })
    assert_raises(Env::Failed) { silent.make(SPEC) }
    assert_empty @api.live, "the droplet that never answered is deleted"
  end

  test "checks run in droplets through everything above the provider: reported as digitalocean with the droplet's id, reused while idle, then deleted" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo here; echo made > \"$FACTORY_OUT/a.txt\"; exit 3", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/\Ahere\nexit status: 3\n\z/, ended["log"])
    assert_equal({ "name" => "rails", "provider" => "digitalocean", "box" => @api.droplets.first["id"].to_s }, ended["environment"].reject { |key, _| key == "ready_seconds" })
    assert_equal "made\n", @server.uploads.find { |upload| upload["path"] == "a.txt" }["bytes"]
    assert_equal "c-4", @api.droplets.first["size_slug"], "cpus 2, memory 4"
    @server.add_command("c2", "run_check", check_arguments(@start, key: "check-2"))
    settle(machine, "check-2")
    assert_equal 1, @api.calls("POST", %r{\A/v2/droplets\z}).size, "the second check took the droplet kept for it"
    assert_equal 1, @api.live.size
    service.shutdown
    assert_empty @api.live
  end

  test "an environment the API cannot size is refused in the check's log and nothing is made" do
    publish("environments" => { "rails" => ENVIRONMENTS["rails"].merge("cpus" => 64) }, "commands" => { "tests" => { "run" => "true", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/no CPU-Optimized \(c-\*\) size in fra1 has 64 vCPUs/, ended["log"])
    assert_empty @api.droplets
  end

  test "the sweep deletes what this machine's owner left and no longer holds, and what is past the age limit; never another owner's or an untagged droplet" do
    mine = @api.leave(owner: "o1", age: 60)
    old = @api.leave(owner: "o1", age: 3 * 3600)
    other = @api.leave(owner: "another", age: 3 * 3600)
    untagged = @api.leave(owner: "o1", age: 3 * 3600, tags: [ "web" ])
    held = @provider.make(SPEC)
    assert_equal 2, @provider.sweep
    assert_equal [ other, untagged, held.id.to_i ].sort, @api.live.sort
    assert_not_includes @api.live, mine
    assert_not_includes @api.live, old
    @now += 7201
    assert_equal 1, @provider.sweep, "a held droplet is deleted at the age limit"
    assert_equal [ other, untagged ].sort, @api.live.sort
    refute_predicate held, :reusable?
  end

  test "a box near the age limit is not given another check" do
    box = @provider.make(SPEC)
    assert_predicate box, :reusable?
    @now += 7200 - 59
    refute_predicate box, :reusable?, "it would not outlive the idle window"
    box.destroy
  end

  test "a crash leaves nothing: a droplet made by an agent that died is deleted when the next one starts, and then every so often" do
    crashed = @provider.make(SPEC)
    id = crashed.id.to_i
    assert_equal [ id ], @api.live
    # The agent dies: nothing is let go. The one that starts next holds nothing.
    restarted = build
    service = Env::Service.new(restarted, idle: 60, most: 2)
    assert_equal 1, service.sweep
    assert_empty @api.live
    late = @api.leave(owner: "o1", age: 10)
    service.tidy
    assert_includes @api.live, late, "the periodic sweep waits for its time"
    @now += 301
    service.tidy
    assert_empty @api.live
  end

  test "the start of the agent sweeps and says so; the settings name the provider, the token comes from machine.env only" do
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_URL=http://x\nGEMBANI_TOKEN=t\nGEMBANI_ENVIRONMENTS=digitalocean\nGEMBANI_DIGITALOCEAN_TOKEN=#{FakeDigitalOcean::TOKEN}\nGEMBANI_DIGITALOCEAN_REGION=nyc1\nGEMBANI_DIGITALOCEAN_MAX_AGE=900\nGEMBANI_DIGITALOCEAN_SIZE=c-4\n")
    ENV["GEMBANI_ENV"] = file
    ENV["GEMBANI_DIGITALOCEAN_TOKEN"] = "from-the-environment"
    service = Env.from_settings(Gembani::Settings.new, owner: "o9", state: @state)
    assert_equal "digitalocean", service.name
    assert_kind_of Droplet, service.provider
    provider = service.provider
    assert_equal [ FakeDigitalOcean::TOKEN, "nyc1", "c-4", 900 ], [ provider.instance_variable_get(:@token), provider.instance_variable_get(:@region), provider.instance_variable_get(:@size), provider.max_age ]
    File.write(file, "GEMBANI_ENVIRONMENTS=digitalocean\n")
    assert_match(/no DigitalOcean token/, Env.from_settings(Gembani::Settings.new, owner: "o9", state: @state).unavailable)
  ensure
    ENV.delete("GEMBANI_ENV")
    ENV.delete("GEMBANI_DIGITALOCEAN_TOKEN")
  end

  test "the token is in the Authorization header of the API calls and nowhere else: no log, no event, no argument, no user data, no key file" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo ok", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    service.shutdown
    secret = FakeDigitalOcean::TOKEN
    refute_empty @api.calls
    @api.calls.each { |call| assert_equal "Bearer #{secret}", call[:authorization] }
    assert_none_contain secret, @api.calls.map { |call| call[:path] }, "paths"
    assert_none_contain secret, @api.calls.map { |call| call[:body] }, "bodies (user data included)"
    assert_none_contain secret, [ File.read(File.join(@ssh_root, "ssh.log")) ], "ssh arguments"
    assert_none_contain secret, [ JSON.generate(ended), JSON.generate(@server.events), @said.join("\n") ], "events and logs"
    assert_none_contain secret, Dir[File.join(@state, "**", "*")].select { |path| File.file?(path) }.map { |path| File.read(path) }, "state files"
    bad = build(token: secret + "x")
    error = bad.unavailable
    assert_no_match(/#{Regexp.escape(secret)}/, error.to_s)
    scrubbed = Env::DigitalOceanAPI.new(token: secret).scrub("x #{secret} y")
    assert_equal "x [token] y", scrubbed
  end

  test "the provider is the digitalocean capability" do
    assert_equal({ "provider" => "digitalocean" }, Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), environments: service)["environments"])
    @api.token = "rotated"
    @now += 61
    assert_not Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), environments: service).key?("environments")
  end

  private

  def assert_none_contain(secret, texts, where)
    texts.each { |text| assert_not_includes text.to_s, secret, "the token is in #{where}" }
  end

  def droplet_host(droplet)
    droplet["networks"]["v4"].first["ip_address"]
  end

  # --- the registry cache ---

  RSPEC = Env::Spec.new(name: "rails", repository: "acme/lab", dockerfile: "FROM ruby:3\nCOPY Gemfile Gemfile.lock ./\n", path: "x.Dockerfile", with: [ "postgres:16" ], cpus: 8, memory: 16,
                        context: { "Gemfile" => "source 'x'\n", "Gemfile.lock" => "GEM\n" })

  def docker_lines
    File.readlines(File.join(@ssh_root, "ssh.log")).map { |line| line.strip.delete("\\") }.select { |line| line.include?("docker ") }
  end

  def secret_everywhere
    files = Dir[File.join(@ssh_root, "**", "*")].select { |file| File.file?(file) && !file.end_with?("credential") }
    files.select { |file| File.binread(file).include?(FakeDigitalOcean::TOKEN) }
  end

  test "a droplet keeps no prepared state (no snapshot): prepare runs on each new droplet, a box with the same key is reused as before" do
    assert_not @provider.respond_to?(:keep)
    spec = Env::Spec.new(name: "rails", dockerfile: "FROM ruby:3\n", path: "x.Dockerfile", with: [], cpus: 8, memory: 16, prepare: "true", prepare_from: {})
    box = @provider.make(spec)
    assert_equal spec.signature, box.signature
    assert_not box.prepared
    box.destroy
  end

  test "without the setting an image is built on the box as before: no registry, no buildx, no login" do
    @provider.make(SPEC).destroy
    assert_empty docker_lines.grep(/buildx|login|logout|push|pull/)
    assert_equal 1, docker_lines.grep(/docker build /).size
    assert_empty @api.calls(nil, %r{/v2/registry})
  end

  test "with the setting the image is built with BuildKit's registry cache, loaded, tagged with the digest and pushed; login is over stdin and gone before the check" do
    provider = build(registry: "acme")
    box = provider.make(RSPEC)
    ref = "registry.digitalocean.com/acme/#{provider.instance_variable_get(:@cache).repository(RSPEC)}"
    line = docker_lines.grep(/buildx build/).first
    assert_includes line, "--cache-from type=registry,ref=#{ref}:cache"
    assert_includes line, "--cache-to type=registry,ref=#{ref}:cache,mode=max"
    assert_includes line, "--load"
    assert_match(/--tag #{Regexp.escape(ref)}:sha-\h{16}/, line)
    assert_match(%r{docker push #{Regexp.escape(ref)}:sha-\h{16}}, docker_lines.grep(/docker push/).first)
    assert_equal 1, docker_lines.grep(/docker login/).size
    assert_equal 1, docker_lines.grep(/docker logout/).size
    assert_operator docker_lines.index { |each| each.include?("docker logout") }, :<, docker_lines.index { |each| each.include?("docker run") }, "logged out before any box runs"
    refute File.exist?(File.join(@ssh_root, Dir.children(@ssh_root).find { |each| each.start_with?("203.") }, "credential")), "no credential left on the droplet"
    assert_empty @said.grep(/registry cache not/)
    box.destroy
  end

  test "the token is on no argv, no environment, no log, no output, no file of the droplet, and no message" do
    provider = build(registry: "acme")
    ENV["FAKE_REGISTRY_FAIL"] = "push"
    box = provider.make(RSPEC)
    box.start_check("k1", with: [])
    local = File.join(@sandbox, "log")
    box.run("env", env: {}, chdir: ".", log: local) rescue nil
    [ File.read(File.join(@ssh_root, "ssh.log")), @said.join("\n"), box.notes.join("\n") ].each { |text| refute_includes text, FakeDigitalOcean::TOKEN }
    assert_empty secret_everywhere
    refute_includes provider.instance_variable_get(:@cache).scrub("x #{FakeDigitalOcean::TOKEN} y"), FakeDigitalOcean::TOKEN
    box.destroy
  ensure
    ENV.delete("FAKE_REGISTRY_FAIL")
  end

  test "an image the registry has is only pulled: no build, and the second droplet reuses the first's" do
    build(registry: "acme").make(RSPEC).destroy
    File.delete(File.join(@ssh_root, "ssh.log"))
    FileUtils.rm_rf(Dir[File.join(@ssh_root, "203.*")])
    build(registry: "acme").make(RSPEC).destroy
    assert_equal 1, docker_lines.grep(/docker pull/).size
    assert_empty docker_lines.grep(/buildx build|docker build/)
    assert_equal 1, docker_lines.grep(/docker logout/).size
  end

  test "a changed context is another digest, so a changed Gemfile.lock rebuilds, with the old cache read" do
    build(registry: "acme").make(RSPEC).destroy
    changed = RSPEC.dup
    changed.context = RSPEC.context.merge("Gemfile.lock" => "GEM\n  new\n")
    refute_equal RSPEC.sha256, changed.sha256
    FileUtils.rm_rf(Dir[File.join(@ssh_root, "203.*")])
    build(registry: "acme").make(changed).destroy
    assert_equal 2, docker_lines.grep(/buildx build/).size
    assert_match(/\Ahit /, File.readlines(File.join(@ssh_root, "cache.log")).last)
  end

  test "a cache that cannot be read, written or logged into is said in one line, on the machine log and the check's output, and the build goes on" do
    { "login" => /could not log in/, "pull" => /registry cache not read/, "cache" => /the build with it failed/, "push" => /registry cache not written/ }.each do |failing, words|
      FileUtils.rm_rf(Dir[File.join(@ssh_root, "*")])
      @said.clear
      ENV["FAKE_REGISTRY_FAIL"] = failing
      box = build(registry: "acme").make(RSPEC)
      assert_equal 1, box.notes.grep(words).size, failing
      assert_equal 1, @said.grep(words).size, failing
      assert_equal 1, box.notes.size, "one line: #{box.notes.inspect}"
      assert docker_lines.grep(/docker (buildx )?build/).any?, "an image was built: #{failing}"
      box.destroy
    end
  ensure
    ENV.delete("FAKE_REGISTRY_FAIL")
  end

  test "a cache problem shows on the check's own output and never fails the check" do
    ENV["FAKE_REGISTRY_FAIL"] = "pull,cache"
    service = Env::Service.new(build(registry: "acme"), idle: 60, most: 1)
    box, = service.boxes.acquire(RSPEC, cancelled: -> { false })
    assert_operator box.notes.size, :>=, 1
    box.destroy
  ensure
    ENV.delete("FAKE_REGISTRY_FAIL")
  end

  test "names: two repositories or two environments never share a repository of the registry, and the name is a safe one" do
    cache = build(registry: "acme").instance_variable_get(:@cache)
    names = [ [ "acme/lab", "rails" ], [ "acme/lab", "probe" ], [ "other/lab", "rails" ], [ "acme-lab", "rails" ], [ "acme/lab-rails", "x" ], [ "acme/lab", "Rails!" ] ].map do |repository, environment|
      cache.repository(Env::Spec.new(name: environment, repository: repository, dockerfile: ""))
    end
    assert_equal names.uniq, names
    names.each { |name| assert_match(/\A[a-z0-9][a-z0-9._-]{0,80}\z/, name) }
  end

  test "pruning keeps the newest tags of the environment's repository, not the cache's tag, and starts garbage collection once a day" do
    provider = build(registry: "acme", keep: 2)
    name = provider.instance_variable_get(:@cache).repository(RSPEC)
    5.times { |each| @api.registry_tag(name, "sha-#{format('%016x', each)}", @now - (5 - each) * 3600) }
    @api.registry_tag(name, "cache", @now - 99 * 3600)
    provider.make(RSPEC).destroy
    assert_equal [ "#{name}:sha-0000000000000000", "#{name}:sha-0000000000000001", "#{name}:sha-0000000000000002" ].sort, @api.deleted_tags.sort
    assert_equal 1, @api.calls("POST", /garbage-collection/).size
    FileUtils.rm_rf(Dir[File.join(@ssh_root, "203.*")])
    @api.registry_tag(name, "sha-00000000000000ff", @now - 3600)
    provider.make(RSPEC.dup.tap { |each| each.context = { "Gemfile" => "other" } }).destroy
    assert_equal 1, @api.calls("POST", /garbage-collection/).size, "not again within a day"
    @now += 90_000
    @api.registry_tag(name, "sha-00000000000000fe", @now - 100)
    build(registry: "acme", keep: 1).make(RSPEC.dup.tap { |each| each.context = { "Gemfile" => "third" } }).destroy
    assert_equal 2, @api.calls("POST", /garbage-collection/).size
  end

  test "the build context is the files the Dockerfile COPYs, tarred the same way every time, and nothing else" do
    files = { "Gemfile" => "a", "Gemfile.lock" => "b" }
    read = ->(path) { files[path] }
    context = Env.context_of("FROM x\nCOPY --chown=1:1 Gemfile Gemfile.lock ./\nCOPY . /src\nCOPY ../x /y\nADD https://e/x.tgz /z\nCOPY nothing /n\n", read)
    assert_equal files, context
    assert_empty Env.context_of("FROM x\nRUN true\n", read)
    tar = Env.tar(context.merge("Dockerfile" => "FROM x\n"))
    assert_equal tar, Env.tar(context.merge("Dockerfile" => "FROM x\n"))
    out, ok = Env.capture([ "tar", "-tf", "-" ], input: tar)
    assert ok, out
    assert_equal %w[Dockerfile Gemfile Gemfile.lock], out.split.sort
  end

  def build(token: FakeDigitalOcean::TOKEN, region: "fra1", size: nil, poll: 0.01, registry: "", keep: 3)
    @state = File.join(@sandbox, "state", "digitalocean")
    Droplet.new(owner: "o1", token: token, state: @state, api: Env::DigitalOceanAPI.new(token: token, base: @api.url), region: region, size: size, idle: 60,
                ssh: File.expand_path("../support/fake_ssh", __dir__), clock: -> { @now }, poll: poll, say: ->(line) { @said << line },
                registry: registry, registry_keep: keep)
  end
end
