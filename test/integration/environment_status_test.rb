require_relative "../support/environments_test_case"

# The status question: what a provider holds now (Provider#status), the report gembani makes of it (Service#status_now, Status),
# and the reading the check-in carries (Reading): the boxes gembani holds laid over the provider's answer, the counts, what is kept
# of a provider's words, and a provider that is slow, errors or does not answer.
class EnvironmentStatusTest < EnvironmentsTestCase
  FAKE = File.expand_path("../support/fake_provider", __dir__)
  SPEC = Env::Spec.new(name: "rails", dockerfile: "FROM ruby:3\n", path: "x.Dockerfile", with: [], cpus: 2, memory: 4, context: {})

  def setup
    super
    @provider = StatusDirectoryProvider.new(root: File.join(@sandbox, "boxes"))
    @provider.answer = { "provider" => "test", "capacity" => { "cpus" => { "in_use" => 2, "limit" => 8 } }, "counts" => { "lost" => 2 } }
  end

  def teardown
    @program&.stop
    super
    ENV.delete_if { |name, _| name.start_with?("FAKE_PROVIDER_") }
  end

  test "the boxes gembani holds say what each is for: a check's key, idle, or being made; counts are its own under the provider's" do
    box, = service.boxes.acquire(SPEC)
    box.for_key = "check-step-9"
    kept, = service.boxes.acquire(SPEC)
    service.boxes.release(kept, keep: true)
    report = service.status_now
    running = report["boxes"].find { |each| each["id"] == box.id }
    assert_equal({ "id" => box.id, "environment" => "rails", "state" => "running", "for" => "check-step-9" }, running.except("since"))
    assert_match(/\A\d{4}-\d\d-\d\dT/, running["since"])
    idle = report["boxes"].find { |each| each["id"] == kept.id }
    assert_equal [ "ready", "idle" ], idle.values_at("state", "for")
    assert_equal({ "made" => 2, "reused" => 0, "failed" => 0, "swept" => 0, "lost" => 2 }, report["counts"])
    assert_equal({ "cpus" => { "in_use" => 2, "limit" => 8 } }, report["capacity"])
    @provider.fail_making = "no room"
    assert_raises(Env::Failed) { service.boxes.acquire(Env::Spec.new(name: "other", dockerfile: "FROM x\n", path: "y", with: [], cpus: 1, memory: 1, context: {})) }
    assert_equal 1, service.status_now.dig("counts", "failed")
  end

  test "only plain keys are kept of the provider's answer; a token-like word in an error is taken out; nothing else gets through" do
    @provider.answer = { "provider" => "test", "api_token" => "dop_v1_secret", "boxes" => [ { "id" => "b1", "state" => "weird", "registry_auth" => "x", "cpus" => -1, "memory" => 2 } ],
                         "counts" => { "made" => 3, "secret" => 1 }, "last_error" => { "message" => "denied for dop_v1_#{'a' * 40} on  the\napi", "at" => "not a time" },
                         "ready_seconds" => [ 1, "two", 3.5 ], "read_at" => "2026-12-31T10:00:00Z",
                         "remembered" => { "room" => { "said" => "no room", "at" => "2026-12-31T09:00:00Z", "token" => "x" } },
                         "capacity" => { "cpus" => { "in_use" => 1, "limit" => 2, "source" => "live", "secret" => "x" } } }
    report = service.status_now
    assert_equal %w[boxes capacity counts last_error provider read_at ready_seconds remembered], report.keys.sort
    assert_equal({ "cpus" => { "in_use" => 1, "limit" => 2, "source" => "live" } }, report["capacity"])
    assert_equal({ "room" => { "said" => "no room", "at" => "2026-12-31T09:00:00Z" } }, report["remembered"])
    assert_equal [ { "id" => "b1", "memory" => 2 } ], report["boxes"]
    assert_equal 3, report["counts"]["made"]
    assert_equal({ "message" => "denied for [removed] on the api" }, report["last_error"])
    assert_equal [ 1, 3.5 ], report["ready_seconds"]
    refute_includes JSON.generate(report), "dop_v1"
  end

  test "a provider that does not define the question reports nothing and no capability" do
    @provider = DirectoryProvider.new(root: File.join(@sandbox, "boxes2"))
    refute service.status?
    assert_nil Env::Reading.new(service).call
  end

  test "the reading is asked at its own cadence, never in the way: the last reading with its age, then nothing once it is old" do
    now = 100.0
    reading = Env::Reading.new(service, every: 10, stale: 60, clock: -> { now })
    assert_nil reading.call, "nothing yet: the first asking is under way, not waited for"
    reading.settled(5)
    assert_equal [ "test", 0 ], reading.call.values_at("provider", "age")
    now += 5
    @provider.answer = { "provider" => "changed" }
    assert_equal [ "test", 5 ], reading.call.values_at("provider", "age"), "not asked again before `every`"
    now += 6
    reading.call
    reading.settled(5)
    assert_equal [ "changed", 0 ], reading.call.values_at("provider", "age")
    @provider.answer = RuntimeError.new("the API is down")
    now += 20
    reading.call
    reading.settled(5)
    assert_equal 20, reading.call["age"], "the last reading, with its age, while the provider errors"
    now += 50
    assert_nil reading.call, "older than its window: nothing"
  end

  test "a slow provider does not hold the call in" do
    @provider.define_singleton_method(:status) { sleep 1; {} }
    reading = Env::Reading.new(service)
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil reading.call
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 0.5
    reading.settled(5)
    assert_equal "test", reading.call["provider"]
  end

  test "a plug-in program that offers status is asked it; one that does not is not, and its capability is absent" do
    ENV["FAKE_PROVIDER_ROOT"] = File.join(@sandbox, "fake")
    FileUtils.mkdir_p(ENV["FAKE_PROVIDER_ROOT"])
    ENV["FAKE_PROVIDER_STATUS"] = JSON.generate("provider" => "fake", "boxes" => [ { "id" => "f1", "state" => "ready", "cpus" => 1 } ], "counts" => { "rate_refused" => 3 })
    @program = Env::Plugin::Program.new(FAKE, owner: "o1", state: File.join(@sandbox, "state"), say: ->(line) { @said << line })
    plugin = Env::Plugin.new(@program)
    assert plugin.status?
    assert_equal "f1", plugin.status["boxes"].first["id"]
    assert_equal 3, Env::Service.new(plugin, idle: 0, most: 1).status_now.dig("counts", "rate_refused")
    assert_equal true, Role::Capabilities.discover(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), environments: Env::Service.new(plugin, idle: 0, most: 1))["environment_status"]
    @program.stop
    ENV.delete("FAKE_PROVIDER_STATUS")
    @program = Env::Plugin::Program.new(FAKE, owner: "o1", state: File.join(@sandbox, "state"), say: ->(line) { @said << line })
    refute Env::Plugin.new(@program).status?
  end

  test "the docker provider answers from what it made, with no call to docker" do
    docker = Env::Docker.new(owner: "o1", docker: "/nonexistent/docker")
    assert docker.status?
    assert_equal({ "provider" => "docker", "boxes" => [], "ready_seconds" => [] }, docker.status)
  end
end
