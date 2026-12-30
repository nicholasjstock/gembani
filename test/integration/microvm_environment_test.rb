require_relative "machine_environments_test"
require_relative "../support/fake_microvms"

# The microvm provider (Gembani::MachineRole::Environments::MicroVM), without a real MicroVM or a real API call, which
# would spend money: DigitalOcean's MicroVMs API is an in-process HTTP stub (FakeMicroVMs: a directory per MicroVM, an
# exec a subprocess cut as DigitalOcean cuts one) and docker is a script (support/fake_docker). Everything above the
# provider is the same as for every provider, so this test also runs real checks through it.
class MicroVMEnvironmentTest < MachineEnvironmentsTest
  def self.runnable_methods
    methods_matching(/\Atest_/) & instance_methods(false).map(&:to_s)
  end

  TOKEN = FakeMicroVMs::TOKEN
  FAKE_DOCKER = File.expand_path("../support/fake_docker", __dir__)
  SPEC = Env::Spec.new(name: "probe", repository: "acme/lab", dockerfile: "FROM debian:12-slim\n", path: "x.Dockerfile", with: [], cpus: 1, memory: 2)

  def setup
    super
    @vms = File.join(@sandbox, "microvms")
    @api = FakeMicroVMs.new(root: @vms)
    @docker_root = File.join(@sandbox, "docker")
    ENV["FAKE_DOCKER_ROOT"] = @docker_root
    @api.pushed_file = File.join(@docker_root, "pushed")
    @state = File.join(@sandbox, "state", "microvm")
    @provider = build
    @idle = 0
  end

  def teardown
    super
    @api.stop
    ENV.delete("FAKE_DOCKER_ROOT")
    ENV.delete("FAKE_DOCKER_FAIL")
  end

  test "unavailable says why in plain words: no token, no registry, a refused token, a feature switched off; the options decide" do
    assert_nil @provider.unavailable
    assert_match(/no DigitalOcean token: set GEMBANI_DIGITALOCEAN_TOKEN in this machine's machine\.env/, build(token: "").unavailable)
    assert_match(/image in your DigitalOcean Container Registry: set GEMBANI_DIGITALOCEAN_REGISTRY/, build(registry: "").unavailable)
    assert_match(/refused the token \(HTTP 401\)/, build(token: "wrong").unavailable)
    @api.options["features"].find { |each| each["name"] == "exec_pty" }["enabled"] = false
    assert_equal "this DigitalOcean account has the MicroVM feature exec_pty switched off (GET /v2/microvms/options): the microvm provider needs it, and DigitalOcean switches it on when asked",
                 build.unavailable
    assert_raises(Env::Refused) { build.make(SPEC) }
    assert_empty @api.calls("POST", %r{\A/v2/microvms\z})
    @api.options["features"].each { |each| each["enabled"] = true if each["name"] == "exec_pty" }
    assert_match(/no MicroVMs in fra1 for this account \(it does in mkc1\)/, build(region: "fra1").unavailable)
    @api.stop
    assert_match(/DigitalOcean does not answer/, build.unavailable)
  end

  test "registry_credentials is off on this account and not needed: an image of the team's own registry is pulled without one, and nothing goes elsewhere" do
    box = @provider.make(SPEC)
    created = JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).first[:body])
    assert_match(%r{\Aregistry\.digitalocean\.com/acme/acme-lab-probe-\h{8}@sha256:\h{64}\z}, created["source"]["oci_ref"])
    assert_not created["source"].key?("registry_credential")
    pushes = File.readlines(File.join(@docker_root, "docker.log")).grep(/\Adocker push /)
    assert_equal 1, pushes.size
    assert pushes.all? { |line| line.start_with?("docker push registry.digitalocean.com/acme/") }, "pushed only to the owner's registry"
    box.destroy
  end

  test "size: the smallest available size with the cpus and memory; none says what the account offers and that DigitalOcean raises it" do
    sizes = [ [ 1, 1 ], [ 1, 2 ], [ 2, 4 ], [ nil, nil ], [ 1, 3 ], [ 2, nil ] ].to_h do |cpus, memory|
      [ [ cpus, memory ], @provider.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: cpus, memory: memory)) ]
    end
    small = { "cpu" => 1, "memory" => 2048 }
    large = { "cpu" => 2, "memory" => 4096 }
    assert_equal({ [ 1, 1 ] => small, [ 1, 2 ] => small, [ 2, 4 ] => large, [ nil, nil ] => small, [ 1, 3 ] => large, [ 2, nil ] => large }, sizes)
    error = assert_raises(Env::Refused) { @provider.send(:size_for, Env::Spec.new(name: "rails", dockerfile: "", cpus: 8, memory: 16)) }
    assert_equal "no MicroVM size this DigitalOcean account may make in mkc1 has 8 vCPUs and 16 GB of memory: it offers 1 vCPU/2 GB, 2 vCPU/4 GB " \
                 "(its most memory for a MicroVM is 4 GB); 4 vCPU/8 GB, 8 vCPU/16 GB, 16 vCPU/32 GB are listed but not available to it. " \
                 "DigitalOcean raises an account's MicroVM limits when asked, or give the environment fewer cpus or less memory", error.message
    @api.options["sizes"].each { |each| each["available"] = true }
    assert_equal({ "cpu" => 2, "memory" => 4096 }, build.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: 2, memory: 4)))
    assert_match(/4 GB\)/, assert_raises(Env::Refused) { build.send(:size_for, Env::Spec.new(name: "x", dockerfile: "", cpus: 4)) }.message, "over the account's memory limit, though listed")
  end

  test "with: refused in plain words unless the image says it runs them itself; then they are reached by name and the image's own start is kept" do
    beside = Env::Spec.new(name: "rails", repository: "acme/lab", dockerfile: "FROM ruby:4\n", path: "x", with: [ "postgres:16" ])
    error = assert_raises(Env::Refused) { @provider.make(beside) }
    assert_match(/has `with: \[ postgres:16 \]`, and a MicroVM runs one image with nothing beside it.*LABEL io\.gembani\.with="postgres:16".*docker or digitalocean provider/, error.message)
    assert_empty @api.calls("POST", %r{\A/v2/microvms\z})
    inside = beside.dup
    inside.dockerfile = "FROM ruby:4\nRUN apt-get install -y postgresql\nLABEL io.gembani.with=\"postgres:16\"\n"
    box = @provider.make(inside)
    body = JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).first[:body])
    assert_not body.key?("entrypoint"), "the image starts what it runs"
    box.start_check("k1", with: inside.with)
    assert_includes File.read(File.join(@api.directory(box.id), "etc", "hosts")), "127.0.0.1 postgres\n"
    assert_empty box.notes.grep(/could not be given/), "named: nothing new in the log"
    box.destroy
    plain = @provider.make(SPEC)
    assert_equal [ [ "tail" ], [ "-f", "/dev/null" ] ], JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).last[:body]).values_at("entrypoint", "command")
    plain.destroy
  end

  test "with: a /etc/hosts that cannot be written does not fail the box; it is said once in the notes" do
    inside = Env::Spec.new(name: "rails", repository: "acme/lab", dockerfile: "FROM ruby:4\nLABEL io.gembani.with=\"postgres:16\"\n", path: "x", with: [ "postgres:16" ])
    box = @provider.make(inside)
    hosts = File.join(@api.directory(box.id), "etc", "hosts")
    File.chmod(0o444, hosts)
    File.chmod(0o555, File.dirname(hosts))
    begin
      skip "root can write a read-only file" if File.writable?(hosts)
      box.start_check("k1", with: inside.with)
      box.start_check("k2", with: inside.with)
    ensure
      File.chmod(0o755, File.dirname(hosts))
    end
    said = box.notes.grep(/could not be given/)
    assert_equal 1, said.size
    assert_match(/the name postgres could not be given in the MicroVM \(its \/etc\/hosts is read-only.*127\.0\.0\.1/, said.first)
    assert_not_includes File.read(hosts), "postgres"
    box.destroy
  end

  test "a miss makes the box from the image by digest, takes a checkpoint and waits for it; a hit starts from it; a box ends by deleting its MicroVM, not the checkpoint" do
    box = @provider.make(SPEC)
    created = JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).first[:body])
    assert_equal [ "mkc1", { "cpu" => 1, "memory" => 2048 }, false, %w[gembani gembani-owner-o1] ], created.values_at("region", "size", "ingress", "tags")
    docker = File.readlines(File.join(@docker_root, "docker.log")).map(&:strip)
    assert_match(%r{\Adocker build --platform linux/amd64 --tag registry\.digitalocean\.com/acme/acme-lab-probe-\h{8}:sha-\h{16} }, docker.grep(/\Adocker build/).first)
    assert_equal 1, @api.checkpoints.size
    checkpoint = @api.checkpoints.keys.first
    assert_equal "CHECKPOINT_AVAILABLE", @api.checkpoints[checkpoint]["status"]
    assert_operator @api.calls("GET", %r{/v2/microvms/checkpoints/}).size, :>=, 2, "waited for it to be available"
    assert_match(/a miss\): made from registry\.digitalocean\.com.*@sha256:\h{64} in [\d.]+ s; checkpoint #{checkpoint} taken in [\d.]+ s/, box.notes.join)
    assert_equal checkpoint, JSON.parse(File.read(File.join(@state, "checkpoints.json"))).values.first["id"]
    box.destroy
    assert_empty @api.live, "the MicroVM is deleted"
    assert_equal [ checkpoint ], @api.checkpoints.keys, "the checkpoint is kept"

    again = build.make(SPEC)
    hit = JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).last[:body])
    assert_equal({ "checkpoint_id" => checkpoint }, hit["source"])
    assert_not hit.key?("region") || hit.key?("size"), "inherited from the checkpoint"
    assert_equal({ "idle_timeout" => "3600s" }, hit["auto_pause"], "not inherited: given again")
    assert_match(/started from checkpoint #{checkpoint} \(a hit\) in [\d.]+ s/, again.notes.join)
    assert_equal 1, File.readlines(File.join(@docker_root, "docker.log")).grep(/\Adocker build/).size, "an image the registry has is not built again"
    assert_equal 1, @api.checkpoints.size
    assert File.file?(File.join(@api.directory(again.id), "booted")), "the box is the checkpoint's"
    again.destroy
  end

  test "a checkpoint that is gone is forgotten and the next box is a miss again; one that fails leaves the box usable, said, and nothing kept" do
    @provider.make(SPEC).destroy
    @api.checkpoints.clear
    box = build.make(SPEC)
    assert_match(/a miss/, box.notes.join)
    box.destroy
    FileUtils.rm_f(File.join(@state, "checkpoints.json"))
    @api.fail_checkpoints = true
    box = build.make(SPEC.dup.tap { |each| each.dockerfile = "FROM debian:13-slim\n" })
    assert_match(/a miss/, box.notes.join)
    assert_no_match(/checkpoint .* taken/, box.notes.join)
    assert @said.grep(/microvm: checkpoint \S+ of probe not taken: the fake was told to fail/).any?
    assert_empty @provider.send(:checkpoints), "nothing kept"
    box.start_check("k1", with: [])
    assert_equal 0, box.run("true", env: {}, chdir: ".", log: File.join(@sandbox, "log"))
    box.destroy
  end

  test "pruning keeps the newest checkpoints of each environment and deletes the older ones" do
    provider = build(keep: 1)
    first = provider.make(SPEC)
    first.destroy
    kept = @api.checkpoints.keys
    other = Env::Spec.new(name: "other", repository: "acme/lab", dockerfile: "FROM alpine\n", path: "x", with: [])
    provider.make(other).destroy
    changed = SPEC.dup.tap { |each| each.dockerfile = "FROM debian:13-slim\n" }
    provider.make(changed).destroy
    assert_equal 2, @api.checkpoints.size, "one per environment"
    assert_not_includes @api.checkpoints.keys, kept.first, "the older checkpoint of probe is deleted"
    assert_equal 1, @api.calls("DELETE", %r{/v2/microvms/checkpoints/}).size
  end

  test "exec is cut at the limit; a check's command is started detached and polled to its end, its output streamed to the log as it comes" do
    @api.cut = 1
    box = @provider.make(SPEC)
    box.start_check("k1", with: [])
    assert_raises(Env::Failed) { @provider.exec(box.id, [ "sleep", "3" ]) }
    assert_equal 1, @api.cuts
    log = File.join(@sandbox, "log")
    runner = Thread.new { box.run("echo first; sleep 2.5; printf 'last\\n'; echo err >&2; exit 4", env: { "X" => "1; echo no" }, chdir: ".", log: log) }
    assert wait_for(5) { File.exist?(log) && File.read(log).include?("first") }
    assert runner.alive?, "the first line is in the log before the command ends"
    assert_equal 4, runner.value
    assert_equal "first\nlast\nerr\n", File.read(log)
    assert_equal 1, @api.cuts, "no exec of the provider's was cut"
    polls = @api.calls("POST", %r{/exec\z}).count { |call| call[:body].include?("tail -c") }
    assert_operator polls, :>=, 3
    assert_operator polls, :<, 200, "the polls slow down while nothing comes"
    assert_equal 0, box.run("test \"$X\" = '1; echo no'", env: { "X" => "1; echo no" }, chdir: ".", log: log), "an environment value is one value"
    assert_predicate box, :reusable?
    box.end_check
    box.destroy
  end

  test "a command that prints all the time is asked for its output every output_poll seconds, not as fast as it prints: each ask is an API call of the account's hour" do
    provider = build(output_poll: 0.4)
    box = provider.make(SPEC)
    box.start_check("k1", with: [])
    log = File.join(@sandbox, "log")
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal 0, box.run("i=0; while [ $i -lt 40 ]; do echo .; sleep 0.05; i=$((i+1)); done", env: {}, chdir: ".", log: log)
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
    assert_equal 40, File.read(log).count(".")
    polls = @api.calls("POST", %r{/exec\z}).count { |call| call[:body].include?("tail -c") }
    assert_operator polls, :<=, (took / 0.4).ceil + 2, "about one ask per output_poll while it prints (#{polls} in #{took.round(1)} s)"
    box.end_check
    box.destroy
  end

  test "a long output comes back whole, in pieces no larger than an exec answers" do
    box = @provider.make(SPEC)
    box.start_check("k1", with: [])
    log = File.join(@sandbox, "log")
    assert_equal 0, box.run("head -c 2500000 /dev/zero | tr '\\0' x", env: {}, chdir: ".", log: log)
    assert_equal 2_500_000, File.size(log)
    box.destroy
  end

  test "interrupt kills the command's process group at once and the box is not reused; what a check leaves running is killed at its end" do
    box = @provider.make(SPEC)
    box.start_check("k1", with: [])
    log = File.join(@sandbox, "log")
    began = Time.now
    runner = Thread.new { box.run("sleep 30 & sleep 30", env: {}, chdir: ".", log: log) }
    pid_file = File.join(@vms, "root", "k1", ".run", "pid")
    assert wait_for(5) { File.file?(pid_file) && !File.read(pid_file).strip.empty? }
    pgid = File.read(pid_file).to_i
    sleep 0.3
    box.interrupt
    assert_equal 137, runner.value
    assert_operator Time.now - began, :<, 10
    assert wait_for(5) { !alive?(pgid) }, "the whole group is gone"
    refute_predicate box, :reusable?
    box.destroy

    other = @provider.make(SPEC)
    other.start_check("k2", with: [])
    assert_equal 0, other.run("sleep 30 & true", env: {}, chdir: ".", log: log)
    group = File.read(File.join(@vms, "root", "k2", ".run", "pid")).to_i
    other.end_check
    assert wait_for(5) { !alive?(group) }
    refute_predicate other, :reusable?, "it had something left running"
    other.destroy
  end

  test "files go in and out through the files API, in parts over the limit of one file" do
    @api.file_bytes = 4000
    provider = build(file_bytes: 4000)
    box = provider.make(SPEC)
    dir = box.start_check("k1", with: [])
    local = File.join(@sandbox, "local")
    FileUtils.mkdir_p(File.join(local, "sub"))
    File.write(File.join(local, "sub", "a.txt"), "hello\n")
    File.binwrite(File.join(local, "big.bin"), Random.new(1).bytes(9000))
    script = File.join(@sandbox, "command.sh")
    File.write(script, "echo hi\n")
    File.chmod(0o755, script)
    box.put(local, "code")
    box.put(script, "command.sh")
    box.put(File.join(@sandbox, "empty").tap { |path| FileUtils.mkdir_p(path) }, "out")
    assert_equal "hello\n", File.read(File.join(dir, "code", "sub", "a.txt"))
    assert_equal File.binread(File.join(local, "big.bin")), File.binread(File.join(dir, "code", "big.bin"))
    assert_equal 0o755, File.stat(File.join(dir, "command.sh")).mode & 0o777
    assert_operator @api.calls("PUT", /files\?path=.*\.part\./).size, :>=, 3, "the tar went in parts"
    assert_equal 0, box.run("head -c 10000 /dev/urandom > \"$FACTORY_OUT/r.bin\"; echo made > \"$FACTORY_OUT/a.txt\"", env: { "FACTORY_OUT" => "#{dir}/out" }, chdir: "code", log: File.join(@sandbox, "log"))
    fetched = File.join(@sandbox, "fetched")
    FileUtils.mkdir_p(fetched)
    box.fetch("out", fetched)
    assert_equal "made\n", File.read(File.join(fetched, "a.txt"))
    assert_equal File.binread(File.join(dir, "out", "r.bin")), File.binread(File.join(fetched, "r.bin"))
    assert_operator @api.calls("GET", /files\?path=.*\.part\./).size, :>=, 3, "and came out in parts"
    assert_empty @api.calls("PUT", /files/).select { |call| call[:body].bytesize > 4000 }
    box.end_check
    assert_not Dir.exist?(dir)
    box.destroy
  end

  test "the idle timeout is above the check's own limit within the account's most, and the polling of a running check is activity" do
    @provider.make(SPEC).destroy
    assert_equal({ "idle_timeout" => "3600s" }, JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).last[:body])["auto_pause"], "3600 + 300 is over the most: the most")
    build(check_timeout: 600).make(SPEC).destroy
    assert_equal({ "idle_timeout" => "900s" }, JSON.parse(@api.calls("POST", %r{\A/v2/microvms\z}).last[:body])["auto_pause"])
  end

  test "the sweep deletes this owner's MicroVMs it does not hold, never another's or an untagged one" do
    mine = @api.leave(tags: %w[gembani gembani-owner-o1])
    other = @api.leave(tags: %w[gembani gembani-owner-another])
    untagged = @api.leave(tags: [ "web" ])
    held = @provider.make(SPEC)
    assert_equal 1, @provider.sweep
    assert_equal [ other, untagged, held.id ].sort, @api.live.sort
    assert_not_includes @api.live, mine
    held.destroy
  end

  test "a build that fails, or no Docker to build with, fails or refuses in plain words and makes no MicroVM" do
    ENV["FAKE_DOCKER_FAIL"] = "info"
    assert_match(/not in the registry acme yet, and Docker does not answer on this machine to build it/, assert_raises(Env::Refused) { @provider.make(SPEC) }.message)
    ENV["FAKE_DOCKER_FAIL"] = "push"
    assert_match(/docker could not push the image of probe to the registry acme/, assert_raises(Env::Failed) { build.make(SPEC) }.message)
    assert_empty @api.calls("POST", %r{\A/v2/microvms\z})
  end

  test "the token is in the Authorization header and nowhere else: no request body sent to the box, no argv, no file, no log, no environment of the check" do
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 1, "memory" => 2 } },
            "commands" => { "tests" => { "run" => "env; echo ok > \"$FACTORY_OUT/a.txt\"", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    service.shutdown
    refute_empty @api.calls
    @api.calls.each { |call| assert_equal "Bearer #{TOKEN}", call[:authorization] }
    assert_none_contain TOKEN, @api.calls.map { |call| call[:path] }, "paths"
    assert_none_contain TOKEN, @api.calls.map { |call| call[:body] }, "request bodies (exec, files, create)"
    assert_none_contain TOKEN, [ File.read(File.join(@docker_root, "docker.log")) ], "docker's argv"
    assert_none_contain TOKEN, [ ended["log"], JSON.generate(@server.events), @said.join("\n") ], "the check's log (its environment printed), events and the machine's log"
    files = (Dir[File.join(@state, "**", "*")] + Dir[File.join(@vms, "**", "*")]).select { |path| File.file?(path) }
    assert_none_contain TOKEN, files.map { |path| File.binread(path) }, "files of the box and the state"
    configs = File.readlines(File.join(@docker_root, "configs")).map(&:strip)
    assert configs.none? { |dir| File.exist?(dir) }, "the docker login is gone after the push"
  end

  test "checks run in MicroVMs through everything above the provider: microvm with the MicroVM's id, ready_seconds; the next box starts from the checkpoint" do
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 2, "memory" => 4 } },
            "commands" => { "tests" => { "run" => "echo here; echo made > \"$FACTORY_OUT/a.txt\"; exit 3", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/\Amicrovm: no checkpoint of this image yet \(a miss\).*\ntiming: staging: .*\nhere\n.*exit status: 3\n\z/m, ended["log"])
    first = ended["environment"]
    assert_equal [ "probe", "microvm" ], first.values_at("name", "provider")
    assert_kind_of Numeric, first["ready_seconds"]
    assert_equal "made\n", @server.uploads.find { |upload| upload["path"] == "a.txt" }["bytes"]
    @server.add_command("c2", "run_check", check_arguments(@start, key: "check-2"))
    second = settle(machine, "check-2")
    assert_match(/\Amicrovm: started from checkpoint \S+ \(a hit\)/, second["log"])
    assert_not_equal first["box"], second["environment"]["box"]
    assert_equal 1, @api.checkpoints.size
    assert_equal 2, @api.calls("POST", %r{\A/v2/microvms\z}).size
    service.shutdown
    assert_empty @api.live
  end

  test "a check's box gets the commit's files and a .git of only that commit, not the history; git still answers there" do
    File.binwrite(File.join(@checkout, "old.bin"), Random.new(2).bytes(2_000_000))
    commit(@checkout, "old.bin" => File.binread(File.join(@checkout, "old.bin")))
    git(@checkout, "rm", "--quiet", "old.bin")
    git(@checkout, "commit", "--quiet", "-m", "gone")
    head = commit(@checkout, "README.md" => "latest\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 1, "memory" => 2 } },
            "commands" => { "tests" => { "run" => "git rev-parse HEAD; git status --porcelain | wc -l; git rev-list --count HEAD; du -sk .git", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(head, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    lines = ended["log"].lines.map(&:chomp)
    at = lines.index(head)
    assert at, ended["log"]
    assert_equal [ "0", "1" ], lines[at + 1, 2], "git status is clean and HEAD is the only commit"
    assert_operator lines[at + 3].to_i, :<, 1000, ".git holds no history"
    sent = ended["log"][/timing: upload code: (\d+) bytes/, 1].to_i
    assert_operator sent, :>, 0
    assert_operator sent, :<, 500_000, "the 2 MB file of an old commit was not sent"
    assert_operator @api.calls("PUT", /files/).map { |call| call[:body].bytesize }.max, :<, 500_000
    service.shutdown
  end

  test "a file over the piece size goes in pieces of at most 8 MiB by default and is joined; a 503 on a piece is retried and the check goes on" do
    assert_equal 8 * 1024 * 1024, Env::MicroVM::FILE_BYTES
    assert_equal 8 * 1024 * 1024, build.file_bytes
    provider = build(file_bytes: 4000)
    box = provider.make(SPEC)
    dir = box.start_check("k1", with: [])
    local = File.join(@sandbox, "local")
    FileUtils.mkdir_p(local)
    File.binwrite(File.join(local, "big.bin"), Random.new(3).bytes(12_000))
    @api.fail_puts = 2
    box.put(local, "code")
    assert_equal File.binread(File.join(local, "big.bin")), File.binread(File.join(dir, "code", "big.bin"))
    puts_made = @api.calls("PUT", /files/)
    assert_equal 2, puts_made.count { |call| call[:status] == 503 }, "two pieces were refused with a 503 and asked again"
    assert_empty puts_made.select { |call| call[:body].bytesize > 4000 }
    assert_match(/\Atiming: upload code: \d+ bytes in [\d.]+ s, \d+ pieces\z/, box.timings.find { |line| line.start_with?("timing: upload") })
    @api.fail_puts = 100
    error = assert_raises(Env::Failed) { box.put(local, "again") }
    assert_match(/could not send again.tar.part.0000 into the MicroVM: .*503/, error.message)
    box.destroy
  end

  test "the log of a check says how long each part took: staging, packing, upload, unpack, prepare, the command, fetching the out files" do
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 1, "memory" => 2, "prepare" => "echo preparing" } },
            "commands" => { "tests" => { "run" => "echo here", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    log = settle(machine, "check-1")["log"]
    %w[staging packing\ code upload\ code unpack\ code prepare command fetching\ out].each do |part|
      assert_match(/^timing: #{part}.* \d+\.\d s(, \d+ pieces?)?$/, log, "the log has a line for #{part}")
    end
    assert_match(/timing: upload code: \d+ bytes in [\d.]+ s, 1 piece$/, log)
    service.shutdown
  end

  test "shards: N MicroVMs at once from one prepared state: one image, one checkpoint taken, the others started from it; every shard in a box of its own" do
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 2, "memory" => 4, "shards" => 3 } },
            "commands" => { "tests" => { "run" => "echo shard $FACTORY_SHARD of $FACTORY_SHARDS; echo $FACTORY_SHARD > \"$FACTORY_OUT/n.txt\"", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    whole = @server.uploads.find { |upload| upload["path"] == Role::Checks::OUTPUT }["bytes"]
    assert_equal 1, @api.checkpoints.size, "one checkpoint, not one per shard"
    assert_equal 1, whole.scan("(a miss)").size
    assert_equal 2, whole.scan("(a hit)").size
    assert_equal 3, ended["environment"]["boxes"].map { |box| box["box"] }.uniq.size
    assert_equal %w[shard-1/n.txt shard-2/n.txt shard-3/n.txt], @server.uploads.map { |upload| upload["path"] }.grep(%r{\Ashard-}).sort
    assert_equal 1, File.readlines(File.join(@docker_root, "docker.log")).grep(/\Adocker push /).size, "the image is pushed once"
    service.shutdown
    assert_empty @api.live
  end

  test "shards: they run in waves that fit the account's running vCPUs (GEMBANI_MICROVM_VCPUS), never refused for them" do
    @api.vcpus = 4
    @provider = build(vcpus: 4)
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 2, "memory" => 4, "shards" => 5 } },
            "commands" => { "tests" => { "run" => "echo shard $FACTORY_SHARD", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    assert_equal 2, @api.most_running, "4 vCPUs hold two boxes of 2 at once"
    assert_equal 5, ended["environment"]["boxes"].size
    assert_no_match(/vCPU limit/, ended["log"])
    service.shutdown
    assert_empty @api.live
  end

  test "a create refused for the running vCPU limit (another check's boxes) waits for room and is asked again" do
    @api.vcpus = 2
    @provider = build(vcpus: 10)
    held = @provider.make(SPEC.dup.tap { |spec| spec.cpus = 2; spec.memory = 4 })
    released = Thread.new { sleep 0.5; held.destroy }
    box = @provider.make(SPEC.dup.tap { |spec| spec.cpus = 2; spec.memory = 4 })
    released.join
    assert box.id
    assert_operator @api.calls("POST", %r{\A/v2/microvms\z}).size, :>=, 3, "the refused create was asked again"
    box.destroy
  end

  test "an answer of 429 (too many requests) is waited out and asked again, never failing the call" do
    api = Env::DigitalOceanAPI.new(token: TOKEN, base: @api.url, timeout: 30, sleeper: ->(_) {})
    @api.rate_limited = 3
    status, body = api.request(:get, "/v2/microvms/options")
    assert_equal 200, status
    assert body["sizes"]
    assert_equal 4, @api.calls("GET", %r{options}).size
    @api.rate_limited = 1_000
    status, = Env::DigitalOceanAPI.new(token: TOKEN, base: @api.url, timeout: 30, rate_wait: 5, sleeper: ->(_) {}).request(:get, "/v2/microvms/options")
    assert_equal 429, status, "past the wait it gives up and says 429"
    @api.rate_limited = 0
  end

  test "the account's calls for the hour used up (429 with ratelimit-remaining 0): every call fails at once until the reset, saying so, and none is made" do
    reset = Time.now.to_i + 600
    @api.used_up_until = reset
    slept = []
    api = Env::DigitalOceanAPI.new(token: TOKEN, base: @api.url, timeout: 30, sleeper: ->(seconds) { slept << seconds })
    error = assert_raises(Env::Failed) { api.request(:get, "/v2/microvms/options") }
    assert_match(/calls for this account's hour are used up .*none is made until #{Time.at(reset).utc.strftime('%H:%M:%S')} UTC/, error.message)
    assert_empty slept, "nothing waits for it"
    asked = @api.calls.size
    other = Env::DigitalOceanAPI.new(token: TOKEN, base: @api.url, timeout: 30, sleeper: ->(seconds) { slept << seconds })
    assert_raises(Env::Failed) { other.request(:get, "/v2/microvms") }
    assert_equal asked, @api.calls.size, "another client with the same token asks nothing until the reset"
    @api.used_up_until = nil
    later = Env::DigitalOceanAPI.new(token: TOKEN, base: @api.url, timeout: 30, clock: -> { Time.at(reset + 1) })
    assert_equal 200, later.request(:get, "/v2/microvms/options").first, "past the reset it asks again"
  ensure
    Env::DigitalOceanAPI.used_up!(TOKEN, nil)
  end

  test "shards: more than the account holds at once is refused in plain words" do
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "shards" => 21 } }, "commands" => { "tests" => { "run" => "true", "environment" => "probe" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    machine.turn
    assert_match(/shards: 21, and the microvm provider allows at most 20 boxes at once/, @server.events.find { |event| event["payload"]["key"] == "c1" }["payload"].to_json)
    assert_empty @api.calls("POST", %r{\A/v2/microvms\z})
  end

  test "the settings name the provider; the token comes from machine.env only" do
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_ENVIRONMENTS=microvm\nGEMBANI_DIGITALOCEAN_TOKEN=#{TOKEN}\nGEMBANI_DIGITALOCEAN_REGISTRY=acme\nGEMBANI_MICROVM_CHECKPOINTS_KEEP=4\nGEMBANI_MICROVM_VCPUS=20\n")
    ENV["GEMBANI_ENV"] = file
    ENV["GEMBANI_DIGITALOCEAN_TOKEN"] = "from-the-environment"
    service = Env.from_settings(Gembani::Settings.new, owner: "o9", state: @state)
    assert_equal "microvm", service.name
    provider = service.provider
    assert_kind_of Env::MicroVM, provider
    assert_equal [ TOKEN, "acme", "mkc1", 4, 20 ], %i[@token @registry @region @keep @vcpus].map { |name| provider.instance_variable_get(name) }
    File.write(file, "GEMBANI_ENVIRONMENTS=microvm\nGEMBANI_DIGITALOCEAN_TOKEN=x\nGEMBANI_DIGITALOCEAN_REGISTRY=Not_A_Name\n")
    said = []
    assert_match(/set GEMBANI_DIGITALOCEAN_REGISTRY/, Env.from_settings(Gembani::Settings.new, owner: "o9", state: @state, say: ->(line) { said << line }).unavailable)
    assert_match(/not a registry name.*the microvm provider has no registry/, said.join)
  ensure
    ENV.delete("GEMBANI_ENV")
    ENV.delete("GEMBANI_DIGITALOCEAN_TOKEN")
  end

  test "source, not history: a commit on origin's base has that branch at itself in the box, so is-ancestor answers there as here; one off it has none" do
    publish("environments" => { "probe" => { "image" => DOCKERFILE, "cpus" => 1, "memory" => 2 } },
            "commands" => { "tests" => { "run" => "git merge-base --is-ancestor HEAD origin/HEAD 2>/dev/null && echo on-base || echo off-base; git branch -r | wc -l", "environment" => "probe" } })
    on = git(@checkout, "rev-parse", "HEAD")
    off = commit_on(@checkout, "feature", "README.md" => "elsewhere\n")
    git(@checkout, "push", "--quiet", "origin", "feature")
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(on, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "passed", ended["state"], ended["log"]
    assert_match(/^on-base$/, ended["log"])
    @server.add_command("c2", "run_check", check_arguments(off, key: "check-2"))
    ended = settle(machine, "check-2")
    assert_equal "passed", ended["state"], ended["log"]
    assert_match(/^off-base\n\s*0$/, ended["log"], "no origin branch at all for a commit off the base")
    service.shutdown
  end

  private

  def alive?(pgid)
    Process.kill(0, -pgid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def assert_none_contain(secret, texts, where)
    texts.each { |text| assert_not_includes text.to_s.b, secret.b, "the token is in #{where}" }
  end

  def build(token: TOKEN, registry: "acme", keep: 2, region: "mkc1", **more)
    Env::MicroVM.new(owner: "o1", token: token, state: @state, registry: registry, api: Env::DigitalOceanAPI.new(token: token, base: @api.url, timeout: 30),
                     keep: keep, region: region, docker: FAKE_DOCKER, poll: 0.02, poll_most: 0.1, output_poll: 0.05, root: File.join(@vms, "root"),
                     say: ->(line) { @said << line }, **more)
  end
end
