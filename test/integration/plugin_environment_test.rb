require_relative "../support/environments_test_case"

# The plug-in provider (Gembani::MachineRole::Environments::Plugin): a provider that is a program of its own, spoken to in
# JSON lines (docs/environment-plugins.md). Against a fake program of the tests' own (support/fake_provider: a box is a
# directory, a command a subprocess): starting it and its hello, make, a run whose output comes as it prints, files in and
# out, a make that fails, the program dying and being started again, the sweep, shutdown, the queue and its overflow, what
# the program is given of machine.env, and a check through everything above the provider.
class PluginEnvironmentTest < EnvironmentsTestCase
  def self.runnable_methods
    methods_matching(/\Atest_/) & instance_methods(false).map(&:to_s)
  end

  FAKE = File.expand_path("../support/fake_provider", __dir__)
  SPEC = Env::Spec.new(name: "rails", dockerfile: "FROM ruby:3\n", path: "x.Dockerfile", with: [ "postgres:16" ], cpus: 2, memory: 4,
                       context: { "Gemfile" => "gem \"x\"\n" })

  def setup
    super
    @fake = File.join(@sandbox, "fake")
    FileUtils.mkdir_p(@fake)
    ENV["FAKE_PROVIDER_ROOT"] = @fake
    @program = program
    @provider = Env::Plugin.new(@program)
  end

  def teardown
    Array(@others).each(&:shutdown)
    @program&.stop
    super
    ENV.delete_if { |name, _| name.start_with?("FAKE_PROVIDER_") }
  end

  test "the program is started once, answers hello and names the provider; owner, state and the check's limit go with the hello" do
    assert_nil @provider.unavailable
    assert_equal "fake", @provider.name
    assert_equal [ false, false, false, false, false, 4 ], [ @provider.counts?, @provider.keeps?, @provider.timed?, @provider.shallow_source?, @provider.local?, @provider.shards_most ]
    hello = JSON.parse(File.read(File.join(@fake, "hello.json")))
    assert_equal [ 1, "o1", File.join(@sandbox, "state"), Role::Checks::TIMEOUT, Gembani::VERSION ], hello.values_at("protocol", "owner", "state", "check_timeout", "gembani")
    assert_equal 0, @provider.sweep
    assert_equal %w[hello unavailable sweep], requests
    assert_includes @said, "fake_provider: the fake says hello"
    ENV["FAKE_PROVIDER_UNAVAILABLE"] = "the fake has no account"
    assert_equal "the fake has no account", Env::Plugin.new(program).tap { |other| @others << other }.unavailable
  end

  test "make gives a box with the provider's id and notes; a run's output comes as it prints, then its exit code" do
    box = @provider.make(SPEC)
    assert_equal "fake-1", box.id
    assert_equal SPEC.signature, box.signature
    assert_equal [ "made fake-1 for rails" ], box.notes
    assert_equal "FROM ruby:3\n", File.read(File.join(@fake, "boxes", "fake-1", "dockerfile"))
    dir = box.start_check("check-1", with: [ "postgres:16" ])
    assert_equal [ "timing: the fake's check place: 0.0 s" ], box.timings
    assert_equal "postgres:16\n", File.read(File.join(dir, "with.txt"))
    FileUtils.mkdir_p(File.join(@sandbox, "code"))
    box.put(File.join(@sandbox, "code"), "code")
    log = File.join(@sandbox, "log")
    running = Thread.new { box.run("echo one; sleep 1.5; echo two; exit 3", env: { "COMMIT" => "abc", "NONE" => nil }, chdir: "code", log: log) }
    until_so(5) { File.exist?(log) && File.read(log) == "one\n" }
    assert running.alive?, "the first line is in the log while the command still runs"
    assert_equal 3, running.value
    assert_equal "one\ntwo\n", File.read(log)
    assert box.reusable?
    box.end_check
    box.destroy
    assert_empty Dir[File.join(@fake, "boxes", "*")]
  end

  test "files go in and come back through local paths: a directory and a file put, $FACTORY_OUT fetched" do
    box = @provider.make(SPEC)
    box.start_check("check-1", with: [])
    code = File.join(@sandbox, "code")
    FileUtils.mkdir_p(File.join(code, "lib"))
    File.write(File.join(code, "lib", "a.rb"), "puts 1\n")
    script = File.join(@sandbox, "command.sh")
    File.write(script, "cat lib/a.rb > ../out/copied.txt; echo made > ../out/b.txt\n")
    FileUtils.mkdir_p(File.join(@sandbox, "out"))
    box.put(code, "code")
    box.put(script, "command.sh")
    box.put(File.join(@sandbox, "out"), "out")
    assert_equal 0, box.run("sh ../command.sh", env: {}, chdir: "code", log: File.join(@sandbox, "log"))
    back = File.join(@sandbox, "back")
    FileUtils.mkdir_p(back)
    box.fetch("out", back)
    assert_equal [ "puts 1\n", "made\n" ], [ File.read(File.join(back, "copied.txt")), File.read(File.join(back, "b.txt")) ]
  end

  test "a make that fails is the error it names: failed, refused, full; nothing is held" do
    { "failed" => Env::Failed, "refused" => Env::Refused, "full" => Env::Full }.each do |kind, error|
      ENV["FAKE_PROVIDER_FAIL_MAKE"] = "#{kind}:the fake cannot make #{kind}"
      provider = Env::Plugin.new(program).tap { |other| @others << other }
      raised = assert_raises(error) { provider.make(SPEC) }
      assert_equal "the fake cannot make #{kind}", raised.message
    end
    assert_empty Dir[File.join(@fake, "boxes", "*")]
  end

  test "the program dying fails what waits on it, saying so; it is started again, and what the one before made is swept" do
    ENV["FAKE_PROVIDER_DIE_ON"] = "put"
    restarted = Env::Plugin.new(program(restart_after: 0)).tap { |other| @others << other }
    held = restarted.make(SPEC)
    held.start_check("check-1", with: [])
    FileUtils.mkdir_p(File.join(@sandbox, "code"))
    error = assert_raises(Env::Failed) { held.put(File.join(@sandbox, "code"), "code") }
    assert_match(/\Athe plug-in program fake_provider ended \(exit status 3\)/, error.message)
    until_so(5) { @said.include?("fake_provider: the fake dies on put") }
    assert_match(/started again since this box was made, and the box went with the one before/, assert_raises(Env::Failed) { held.start_check("check-2", with: []) }.message)
    assert_not held.reusable?, "a box of the program that died is not reused"
    assert_nil restarted.unavailable, "started again"
    until_so(5) { @said.any? { |line| line.include?("was started again; removed 1 left over from the one before") } }
    assert_empty Dir[File.join(@fake, "boxes", "*")]
    assert_equal 2, requests.count("hello")
  end

  test "a program that cannot start says why, and is not asked again at once" do
    missing = Env::Plugin.new(Env::Plugin::Program.new(File.join(@sandbox, "nothing"), owner: "o1", state: @sandbox))
    assert_match(/nothing is not an executable file \(GEMBANI_ENVIRONMENTS_PLUGIN\)/, missing.unavailable)
    assert_raises(Env::Failed) { missing.make(SPEC) }
    ENV["FAKE_PROVIDER_PROTOCOL"] = "2"
    other = Env::Plugin.new(program).tap { |each| @others << each }
    assert_match(/did not start: it speaks the plug-in protocol 2, and this gembani speaks 1/, other.unavailable)
    assert_match(/did not start/, other.unavailable)
    assert_equal 1, requests.count("hello"), "asked once: the next ask waits out the pause before it is started again"
  end

  test "sweep removes what the program holds no more; shutdown asks it to stop, and it ends" do
    FileUtils.mkdir_p(File.join(@fake, "boxes", "fake-90"))
    kept = @provider.make(SPEC)
    assert_equal 1, @provider.sweep
    assert_equal [ "fake-1" ], Dir.children(File.join(@fake, "boxes"))
    service = Env::Service.new(@provider, idle: 60, most: 2)
    service.boxes.release(kept, keep: true)
    service.shutdown
    assert_equal %w[hello make sweep interrupt destroy sweep shutdown ended], requests
    assert_empty Dir[File.join(@fake, "boxes", "*")]
    assert_match(/gembani is stopping/, @provider.unavailable)
  end

  test "a program asked to stop is written nothing more, even before its reader has seen it end" do
    @provider.make(SPEC)
    program = @provider.program
    held = %i[@stdin @hello].to_h { |name| [ name, program.instance_variable_get(name) ] }
    program.stop
    # The moment the race left open: the pipe is closed, but the thread that sees the program end has not yet let go of it.
    held.each { |name, value| program.instance_variable_set(name, value) }
    assert_match(/gembani is stopping/, @provider.unavailable)
    assert_raises(Env::Failed) { @provider.make(SPEC) }
  ensure
    %i[@stdin @hello].each { |name| program&.instance_variable_set(name, nil) }
  end

  test "a program that keeps count is the queue's: reserve, and an overflow it offers takes a box once the queue is full" do
    assert_match(/offers no overflow provider/, Env::Plugin.new(@program, :overflow).unavailable)
    ENV["FAKE_PROVIDER_ROOM"] = "1"
    ENV["FAKE_PROVIDER_OVERFLOW"] = "spare"
    ENV["FAKE_PROVIDER_QUEUE"] = "0"
    first = Env::Plugin.new(program).tap { |each| @others << each }
    overflow = Env::Plugin.new(first.program, :overflow)
    assert first.counts?
    assert_equal [ "spare", 0, 1 ], [ overflow.name, first.overflow_queue, first.boxes_at_once(SPEC) ]
    boxes = Env::Service.new(first, idle: 0, most: 5, overflow: overflow).boxes
    one, = boxes.acquire(SPEC)
    two, = boxes.acquire(SPEC)
    assert_equal [ "fake-1", "spare-2" ], [ one.id, two.id ]
    assert_match(/fake: 0 boxes already wait for the fake provider's room; this box is a spare one instead/, two.notes.join)
    boxes.release(one, keep: false)
    three, = boxes.acquire(SPEC)
    assert_equal "fake-3", three.id, "deleting the first freed its room"
  end

  test "the program is given machine.env's GEMBANI_ settings, never the machine's own token, and a secret only from the file" do
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_URL=http://x\nGEMBANI_TOKEN=machine-secret\nGEMBANI_ENVIRONMENTS=plugin\nGEMBANI_ENVIRONMENTS_PLUGIN=#{FAKE}\n" \
                     "GEMBANI_CLOUD_PROVIDER=fake\nGEMBANI_CLOUD_TOKEN=from-the-file\nGEMBANI_CLOUD_REGION=file-region\n")
    ENV["GEMBANI_ENV"] = file
    ENV["GEMBANI_CLOUD_REGION"] = "env-region"
    ENV["GEMBANI_OTHER_TOKEN"] = "inherited"
    ENV["GEMBANI_TOKEN"] = "machine-secret"
    service = Env.from_settings(Gembani::Settings.new, owner: "o2", state: File.join(@sandbox, "state"), say: ->(line) { @said << line })
    @others << service.provider
    assert_kind_of Env::Plugin, service.provider
    assert_kind_of Env::Plugin, service.boxes.overflow
    assert_equal "fake", service.name
    given = JSON.parse(File.read(File.join(@fake, "env.json")))
    assert_equal({ "GEMBANI_CLOUD_PROVIDER" => "fake", "GEMBANI_CLOUD_TOKEN" => "from-the-file", "GEMBANI_CLOUD_REGION" => "env-region" },
                 given.slice("GEMBANI_CLOUD_PROVIDER", "GEMBANI_CLOUD_TOKEN", "GEMBANI_CLOUD_REGION"))
    assert_empty given.keys & %w[GEMBANI_URL GEMBANI_TOKEN GEMBANI_OTHER_TOKEN], "neither the machine's own URL and token nor an inherited secret"
  ensure
    %w[GEMBANI_ENV GEMBANI_CLOUD_REGION GEMBANI_OTHER_TOKEN GEMBANI_TOKEN].each { |name| ENV.delete(name) }
  end

  test "the settings: plugin names its program; microvm and digitalocean are said to have moved to gembani-cloud, and nothing falls back" do
    settings = ->(values) { Struct.new(:values) { def value(name) = values[name] }.new(values) }
    said = []
    %w[microvm digitalocean].each do |moved|
      assert_nil Env.from_settings(settings.({ "ENVIRONMENTS" => moved }), owner: "o", say: ->(line) { said << line })
      assert_match(/GEMBANI_ENVIRONMENTS=#{moved}: the #{moved} provider is no longer part of gembani; it moved to gembani-cloud.*GEMBANI_ENVIRONMENTS=plugin, GEMBANI_ENVIRONMENTS_PLUGIN=.*GEMBANI_CLOUD_PROVIDER=#{moved}.*refused\z/, said.pop)
    end
    assert_nil Env.from_settings(settings.({ "ENVIRONMENTS" => "plugin" }), owner: "o", say: ->(line) { said << line })
    assert_match(/GEMBANI_ENVIRONMENTS=plugin names no program: set GEMBANI_ENVIRONMENTS_PLUGIN/, said.pop)
    service = Env.from_settings(settings.({ "ENVIRONMENTS" => "plugin", "ENVIRONMENTS_PLUGIN" => FAKE, "ENVIRONMENTS_MOST" => "3" }), owner: "o", state: @sandbox)
    @others << service.provider
    assert_equal [ "fake", 3 ], [ service.name, service.boxes.most ]
  end

  test "checks run through everything above the provider: the event names the program's provider and its box, the log has what it printed" do
    publish("environments" => ENVIRONMENTS, "commands" => { "tests" => { "run" => "echo here; echo made > \"$FACTORY_OUT/a.txt\"; exit 3", "environment" => "rails" } })
    machine = agent
    machine.turn
    @server.add_command("c1", "run_check", check_arguments(@start, key: "check-1"))
    ended = settle(machine, "check-1")
    assert_equal "failed", ended["state"]
    assert_match(/made fake-1 for rails\n.*here\nexit status: 3\n\z/m, ended["log"])
    assert_equal({ "name" => "rails", "provider" => "fake", "box" => "fake-1" }, ended["environment"].reject { |key, _| key == "ready_seconds" })
    assert_equal "made\n", @server.uploads.find { |upload| upload["path"] == "a.txt" }["bytes"]
    assert_equal({ "provider" => "fake" }, Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), environments: service)["environments"])
  end

  private

  def program(restart_after: Env::Plugin::Program::RESTART_AFTER)
    @others ||= []
    Env::Plugin::Program.new(FAKE, owner: "o1", state: File.join(@sandbox, "state"), say: ->(line) { @said << line }, restart_after: restart_after,
                                   check_timeout: Role::Checks::TIMEOUT)
  end

  def requests
    File.exist?(File.join(@fake, "requests.log")) ? File.read(File.join(@fake, "requests.log")).split : []
  end

  def until_so(seconds = 10)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "not so within #{seconds} seconds: #{@said.last(5).join(' | ')}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
  end

end
