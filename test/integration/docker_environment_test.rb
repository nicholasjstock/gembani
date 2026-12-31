# The test helper clears the GEMBANI_* variables, so this one is read first.
DOCKER_WANTED = ENV["GEMBANI_TEST_DOCKER"] == "1"
require_relative "../test_helper"

# The docker provider, for real: it needs a real Docker daemon, and uses only images this machine already has
# (ruby:2.6-slim to run in, postgres:16.6-bookworm beside it), so it needs no network. Where Docker does not answer or
# lacks an image it skips, unless GEMBANI_TEST_DOCKER=1 says this is a machine meant to run it: there that is a failure.
# Everything it makes carries an owner of this test's own, and is removed at the end; a container of another owner is the
# proof it is never touched.
class DockerEnvironmentTest < ClientTest
  Role = Gembani::MachineRole
  Env = Role::Environments
  IMAGES = %w[ruby:2.6-slim postgres:16.6-bookworm].freeze

  # One Dockerfile for the whole file: it is built once (the first box) and its image removed when the file is done.
  DOCKERFILE = "# gembani test #{SecureRandom.hex(4)}\nFROM ruby:2.6-slim\n".freeze

  # What is missing for this test, or nil when Docker answers and has the images (asked once for the file).
  def self.docker_missing
    return @docker_missing if defined?(@docker_missing)

    out, ok = Env.capture([ "docker", "info", "--format", "{{.ServerVersion}}" ], timeout: 10)
    @docker_missing = if !ok
      "Docker does not answer (#{out.to_s.strip.lines.first.to_s.strip})"
    elsif (absent = IMAGES.reject { |image| Env.capture([ "docker", "image", "inspect", image ]).last }).any?
      "Docker lacks the image#{'s' if absent.size > 1} #{absent.join(' and ')}"
    end
  end

  def self.wanted?
    DOCKER_WANTED
  end

  def self.remove_image_when_done
    return if @removing

    @removing = true
    Minitest.after_run { Env.capture([ "docker", "image", "rm", "gembani-environment:#{Digest::SHA256.hexdigest(DOCKERFILE)}" ]) }
  end

  def setup
    if (missing = self.class.docker_missing)
      flunk "GEMBANI_TEST_DOCKER=1 but #{missing}" if self.class.wanted?
      skip "needs a real Docker daemon with #{IMAGES.join(' and ')}: #{missing}"
    end
    self.class.remove_image_when_done
    @owner = "t#{SecureRandom.hex(4)}"
    @provider = Env::Docker.new(owner: @owner)
    @dockerfile = DOCKERFILE
    @spec = Env::Spec.new(name: "rails", dockerfile: @dockerfile, path: "x.Dockerfile", with: [ "postgres:16.6-bookworm" ], cpus: 1, memory: 0.5)
  end

  def teardown
    return unless @owner

    @provider.sweep
    docker("rm", "-f", "-v", @decoy) if @decoy
    kept = docker("image", "ls", "gembani-prepared", "--filter", "label=io.gembani.machine=#{@owner}", "--format", "{{.Repository}}:{{.Tag}}").split
    docker("image", "rm", *kept) unless kept.empty?
  end

  test "a prepared state is the prepared box committed as an image tagged by its key: the next box starts from it, with nothing of the prepare files in it; only the newest few are kept" do
    prepared = ->(text) do
      Env::Spec.new(name: "rails", repository: "t/#{@owner}", dockerfile: @dockerfile, path: "x.Dockerfile", with: [], cpus: 1, memory: 0.5,
                    prepare: "echo prepared > /tmp/state; ls -A", prepare_from: { "Gemfile" => text })
    end
    spec = prepared.call("one\n")
    box = @provider.make(spec)
    assert_not box.prepared
    dir = box.start_check("k1", with: [])
    local = File.join(@sandbox, "prepare")
    FileUtils.mkdir_p(local)
    File.write(File.join(local, "Gemfile"), "one\n")
    box.put(local, "prepare")
    log = File.join(@sandbox, "log")
    assert_equal 0, box.run(spec.prepare, env: {}, chdir: "prepare", log: log)
    assert_equal "Gemfile\n", File.read(log)
    assert @provider.keep(spec, box)
    box.end_check
    box.destroy
    tag = "gembani-prepared:#{spec.key('docker')}"
    assert_equal 1, docker("image", "ls", tag, "-q").split.size
    again = @provider.make(spec)
    assert again.prepared, "started from the kept state"
    again.start_check("k2", with: [])
    assert_equal 0, again.run("test \"$(cat /tmp/state)\" = prepared && test ! -e prepare", env: {}, chdir: ".", log: log), File.read(log)
    again.end_check
    again.destroy
    assert_not @provider.make(prepared.call("two\n")).tap(&:destroy).prepared, "another prepare_from content is another state"
    made = Time.now.to_i
    4.times do |each|
      sleep 0.05 until Time.now.to_i > made # images are ordered by their creation second
      other = prepared.call("n#{each}\n")
      kept = @provider.make(other)
      kept.start_check("k#{each}", with: [])
      kept.put(local, "prepare")
      @provider.keep(other, kept)
      made = Time.now.to_i
      kept.end_check
      kept.destroy
    end
    assert_operator docker("image", "ls", "gembani-prepared", "--filter", "label=io.gembani.machine=#{@owner}", "-q").split.size, :<=, Env::Docker::PREPARED_KEEP
  end

  test "a box is a container with limits, no published ports, no host namespace, no socket, no host directory; the with image is beside it by name" do
    box = @provider.make(@spec)
    dir = box.start_check("k1", with: @spec.with)
    inspected = JSON.parse(docker("inspect", box.id))[0]
    host = inspected["HostConfig"]
    assert_equal 1_000_000_000, host["NanoCpus"]
    assert_equal 512 * 1024 * 1024, host["Memory"]
    assert_empty(host["PortBindings"] || {})
    assert_not host["PublishAllPorts"]
    assert_not host["Privileged"]
    assert_includes [ "", nil ], host["PidMode"]
    assert_empty(host["Binds"] || [])
    assert_empty inspected["Mounts"], "no host directory"
    assert_equal [ "gembani-net-#{@owner}" ], inspected["NetworkSettings"]["Networks"].keys.map { |name| name.sub(/-\h+\z/, "") }, "on the check's own network alone"
    assert_equal "tail", inspected["Path"]
    assert_equal @owner, inspected["Config"]["Labels"]["io.gembani.machine"]
    withs = docker("ps", "--filter", "label=io.gembani.machine=#{@owner}", "--filter", "label=io.gembani.kind=with", "--format", "{{.Names}} {{.Ports}}").lines
    assert_equal 1, withs.size
    assert_no_match(/->/, withs.first, "nothing published")
    log = File.join(@sandbox, "log")
    code = box.run(<<~'SH', env: { "X" => "1" }, chdir: ".", log: log)
      test -f /.dockerenv && test ! -e /var/run/docker.sock && test ! -e /home/nick && test "$(ls /proc | grep -c '^[0-9]')" -lt 12 || exit 4
      ruby -rsocket -e '300.times { begin; TCPSocket.new("postgres", 5432).close; exit 0; rescue SystemCallError, SocketError; sleep 0.2; end }; exit 5'
    SH
    assert_equal 0, code, File.read(log)
    box.end_check
    assert_empty docker("ps", "-aq", "--filter", "label=io.gembani.kind=with", "--filter", "label=io.gembani.machine=#{@owner}").split, "the with image goes with the check"
    assert box.reusable?
    box.destroy
    assert_empty docker("ps", "-aq", "--filter", "label=io.gembani.machine=#{@owner}").split
  end

  test "through the whole check: put in, run with the contract of a check, $FACTORY_OUT and the log back; the box is reused, each time with a database of its own and a fresh clone" do
    remote = File.join(@sandbox, "remote.git")
    work = File.join(@sandbox, "work")
    identity = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com" }
    run = ->(*argv) { out, error, status = Open3.capture3(identity, *argv); raise "#{argv.join(' ')}: #{error}" unless status.success?; out.strip }
    run.("git", "init", "--quiet", "--bare", "--initial-branch=main", remote)
    run.("git", "clone", "--quiet", remote, work)
    File.write(File.join(work, "ok.txt"), "yes\n")
    run.("git", "-C", work, "add", ".")
    run.("git", "-C", work, "commit", "--quiet", "-m", "change")
    commit = run.("git", "-C", work, "rev-parse", "HEAD")
    run.("git", "-C", work, "push", "--quiet", "origin", "HEAD:main")
    inputs = File.join(@sandbox, "inputs")
    FileUtils.mkdir_p(inputs)
    File.write(File.join(inputs, "data.txt"), "from-a-result\n")
    service = Env::Service.new(@provider, idle: 60, most: 1)
    checks = Role::Checks.new(root: File.join(@sandbox, "checks"), environments: service)
    command = <<~'SH'
      test -f ok.txt && test ! -e left-over && touch left-over && cat "$FACTORY_IN/data.txt" && test "$(id -u)" != "" &&
      echo "made-in-the-box" > "$FACTORY_OUT/report.txt" && cat /sys/fs/cgroup/memory.max &&
      ruby -rsocket -e '300.times { begin; TCPSocket.new("postgres", 5432).close; exit 0; rescue SystemCallError, SocketError; sleep 0.2; end }; exit 5' && echo database-reached
    SH
    seen = []
    2.times do |at|
      key = "check-#{at + 1}"
      checks.start!(key, source: remote, command: command, commit: commit, base_branch: "main", inputs: inputs, environment: @spec)
      deadline = Time.now + 120
      sleep 0.05 while checks.state(key) == "running" && Time.now < deadline
      assert_equal "passed", checks.state(key), checks.log(key)
      assert_match(/from-a-result\n536870912\ndatabase-reached\nexit status: 0\n\z/, checks.log(key))
      assert_equal "made-in-the-box\n", File.read(File.join(@sandbox, "checks", key, "out", "report.txt"))
      seen << checks.environment(key)
    end
    assert_equal 1, seen.map { |where| where["box"] }.uniq.size, "the one box served both"
    assert_equal %w[rails rails], seen.map { |where| where["name"] }
    assert_equal %w[docker docker], seen.map { |where| @provider.name }
    assert(seen.all? { |where| where["ready_seconds"].is_a?(Numeric) })
    assert_equal 1, docker("ps", "-aq", "--filter", "label=io.gembani.machine=#{@owner}").split.size, "only the kept box is left: the with images and networks went with each check"
    # stop_check ends one and lets its box go
    checks.start!("check-3", source: remote, command: "echo going; sleep 120", commit: commit, base_branch: "main", environment: @spec.dup.tap { |spec| spec.with = [] })
    sleep 0.05 until File.exist?(File.join(@sandbox, "checks", "check-3", "log")) && File.read(File.join(@sandbox, "checks", "check-3", "log")).include?("going")
    assert checks.stop!("check-3")
    assert_equal "interrupted", checks.state("check-3")
    assert_empty docker("ps", "-aq", "--filter", "label=io.gembani.machine=#{@owner}").split, "a check that was stopped is not kept: its box was killed"
    service.shutdown
    assert_empty docker("ps", "-aq", "--filter", "label=io.gembani.machine=#{@owner}").split
    assert_empty docker("network", "ls", "-q", "--filter", "label=io.gembani.machine=#{@owner}").split
  end

  test "a check that runs too long is ended and its box killed" do
    remote = File.join(@sandbox, "r.git")
    Open3.capture3("git", "init", "--quiet", "--bare", remote)
    service = Env::Service.new(@provider, idle: 60, most: 1, timeout: 1)
    checks = Role::Checks.new(root: File.join(@sandbox, "checks"), environments: service)
    work = File.join(@sandbox, "w")
    identity = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com" }
    Open3.capture3("git", "clone", "--quiet", remote, work)
    File.write(File.join(work, "a"), "a")
    Open3.capture3(identity, "git", "-C", work, "add", ".")
    Open3.capture3(identity, "git", "-C", work, "commit", "--quiet", "-m", "a")
    commit = Open3.capture3("git", "-C", work, "rev-parse", "HEAD").first.strip
    Open3.capture3("git", "-C", work, "push", "--quiet", "origin", "HEAD:main")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    checks.start!("slow", source: remote, command: "sleep 60", commit: commit, base_branch: "main", environment: @spec.dup.tap { |spec| spec.with = [] })
    sleep 0.05 while checks.state("slow") == "running"
    assert_equal "failed", checks.state("slow")
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 45, "ended by the timeout, not by the command's own 60 seconds"
    assert_match(/exit status: 124/, checks.log("slow"))
    assert_empty docker("ps", "-aq", "--filter", "label=io.gembani.machine=#{@owner}").split, "a box that had to be killed is not kept"
    service.shutdown
  end

  test "sweep removes what this owner made and nothing else" do
    @decoy = "gembani-box-decoy#{@owner}"
    docker("run", "-d", "--name", @decoy, "--label", "io.gembani.machine=decoy#{@owner}", "--entrypoint", "tail", "ruby:2.6-slim", "-f", "/dev/null")
    box = @provider.make(@spec)
    box.start_check("k", with: [])
    assert_operator @provider.sweep, :>=, 3 # the box, its network, the idle network
    assert_empty docker("ps", "-aq", "--filter", "label=io.gembani.machine=#{@owner}").split
    assert_includes docker("ps", "--format", "{{.Names}}"), @decoy, "a container of another owner is not touched"
  end

  private

  def docker(*arguments)
    out, ok = Env.capture([ "docker", *arguments ], timeout: 180)
    out
  end
end
