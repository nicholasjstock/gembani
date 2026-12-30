require_relative "../test_helper"
require_relative "../support/fake_microvms"

# The queue for an account's room (Environments::Boxes with a provider that keeps count, the microvm provider's running vCPUs) and
# the overflow beside it (GEMBANI_MICROVM_OVERFLOW=digitalocean): a box waits its turn with no deadline while the account is full,
# a kept box of another environment is let go to make room, and once the queue is full, or the account itself refuses for room,
# the box is the overflow provider's. Providers of the test's own, and the microvm provider against FakeMicroVMs: nothing is spent.
class EnvironmentQueueTest < ClientTest
  Env = Gembani::MachineRole::Environments

  class Box < Env::Box
    attr_reader :id, :provider

    def initialize(provider, id, signature)
      @provider = provider
      @id = id
      self.signature = signature
    end

    def reusable?
      true
    end

    def destroy
      @provider.destroyed(self)
    end
  end

  # A provider that holds `room` boxes at once and says so through reserve, as the microvm provider does with its vCPUs.
  class Counting < Env::Provider
    attr_reader :made, :refuse

    def initialize(room:, refuse: false)
      @room = room
      @used = 0
      @made = []
      @refuse = refuse
      @lock = Mutex.new
    end

    def name
      "counting"
    end

    def unavailable; end

    def boxes_at_once(_spec)
      @room
    end

    def reserve(_spec)
      @lock.synchronize { @used < @room ? (@used += 1) && true : false }
    end

    def make(spec, reserved: false, spill: false)
      raise "made without its room" unless reserved
      if @refuse
        @lock.synchronize { @used -= 1 }
        raise Env::Full, "the account has no room (another machine's boxes)" if spill

        raise Env::Failed, "refused"
      end
      Box.new(self, "c#{@made.size + 1}", spec.signature).tap { |box| @made << box }
    end

    def destroyed(_box)
      @lock.synchronize { @used -= 1 }
    end
  end

  class Overflow < Env::Provider
    attr_reader :made
    attr_accessor :why

    def initialize
      @made = []
    end

    def name
      "droplets"
    end

    def unavailable
      @why
    end

    def make(spec)
      Box.new(self, "d#{@made.size + 1}", spec.signature).tap { |box| @made << box }
    end

    def destroyed(_box); end
  end

  def spec(name = "rails")
    Env::Spec.new(name: name, repository: "acme/lab", dockerfile: "FROM debian:12-slim\n# #{name}\n", path: "x.Dockerfile", with: [], cpus: 2, memory: 4)
  end

  def later(seconds = 0.4, &block)
    Thread.new { sleep seconds; block.call }
  end

  test "a box that finds the account full waits its turn, with no deadline, and is made once a box of this machine ends" do
    provider = Counting.new(room: 1)
    boxes = Env::Boxes.new(provider, idle: 0, most: 10)
    first, = boxes.acquire(spec)
    waiting = Thread.new { boxes.acquire(spec("other")) }
    sleep 0.3
    assert waiting.alive?, "it waits"
    assert_equal 1, boxes.waiting
    assert_equal 1, provider.made.size, "nothing was made past the room"
    boxes.release(first, keep: false)
    second, = waiting.value
    assert_equal "c2", second.id
    assert_equal 0, boxes.waiting
  end

  test "a kept box of another environment is let go for room; one of the same environment is taken as it is" do
    provider = Counting.new(room: 1)
    boxes = Env::Boxes.new(provider, idle: 300, most: 10)
    first, = boxes.acquire(spec)
    boxes.release(first, keep: true)
    again, made = boxes.acquire(spec)
    assert_same first, again
    assert_equal 0.0, made
    boxes.release(again, keep: true)
    other, = boxes.acquire(spec("other"))
    assert_equal "c2", other.id, "the kept rails box went to make room for it"
  end

  test "a waiting box can be stopped" do
    provider = Counting.new(room: 1)
    boxes = Env::Boxes.new(provider, idle: 0, most: 10)
    boxes.acquire(spec)
    stop = false
    waiting = Thread.new { Thread.current.report_on_exception = false; boxes.acquire(spec, cancelled: -> { stop }) }
    sleep 0.2
    stop = true
    assert_raises(Env::Cancelled) { waiting.value }
    assert_equal 0, boxes.waiting
  end

  test "with an overflow provider, a box that finds the queue full (one wave, or the queue set) is made there, saying why; the queue waits its turn" do
    provider = Counting.new(room: 2)
    overflow = Overflow.new
    boxes = Env::Boxes.new(provider, idle: 0, most: 20, overflow: overflow)
    held = 2.times.map { boxes.acquire(spec).first }
    queued = 2.times.map { Thread.new { boxes.acquire(spec).first } }
    sleep 0.3 until boxes.waiting == 2
    spilled, = boxes.acquire(spec)
    assert_equal "d1", spilled.id, "two wait already: one wave of two is the queue"
    assert_match(/2 boxes already wait for the counting provider's room; this box is a droplets one instead \(GEMBANI_MICROVM_OVERFLOW\)/, spilled.notes.join)
    held.each { |box| boxes.release(box, keep: false) }
    assert_equal %w[c3 c4], queued.map(&:value).map(&:id).sort, "the queue was made where it waited"
    none = Env::Boxes.new(Counting.new(room: 1), idle: 0, most: 20, overflow: Overflow.new, queue: 0)
    none.acquire(spec)
    assert_equal "d1", none.acquire(spec).first.id, "GEMBANI_MICROVM_QUEUE=0: straight to the overflow"
  end

  test "an overflow provider that cannot make a box now takes none: the box waits for room" do
    provider = Counting.new(room: 1)
    overflow = Overflow.new
    overflow.why = "no DigitalOcean token"
    boxes = Env::Boxes.new(provider, idle: 0, most: 20, overflow: overflow, queue: 0)
    first, = boxes.acquire(spec)
    waiting = Thread.new { boxes.acquire(spec).first }
    sleep 0.3
    assert waiting.alive?
    boxes.release(first, keep: false)
    assert_equal "c2", waiting.value.id
    assert_empty overflow.made
  end

  test "the account refusing for room (another machine's boxes) sends the box to the overflow provider; without one it is the refusal it was" do
    overflow = Overflow.new
    box, = Env::Boxes.new(Counting.new(room: 5, refuse: true), idle: 0, most: 20, overflow: overflow).acquire(spec)
    assert_equal "d1", box.id
    assert_match(/the account has no room \(another machine's boxes\); this box is a droplets one instead/, box.notes.join)
    assert_raises(Env::Failed) { Env::Boxes.new(Counting.new(room: 5, refuse: true), idle: 0, most: 20).acquire(spec) }
  end

  test "the microvm provider counts its own vCPUs: room is held from reserve until the MicroVM is deleted, or the make fails" do
    api = FakeMicroVMs.new(root: File.join(@sandbox, "vms"))
    root = File.join(@sandbox, "docker")
    ENV["FAKE_DOCKER_ROOT"] = root
    api.pushed_file = File.join(root, "pushed")
    provider = Env::MicroVM.new(owner: "o1", token: FakeMicroVMs::TOKEN, state: File.join(@sandbox, "state"), registry: "acme",
                                api: Env::DigitalOceanAPI.new(token: FakeMicroVMs::TOKEN, base: api.url, timeout: 30),
                                docker: File.expand_path("../support/fake_docker", __dir__), poll: 0.02, poll_most: 0.1, output_poll: 0.05,
                                root: File.join(@sandbox, "vms", "root"), vcpus: 4)
    two = spec.tap { |each| each.dockerfile = "FROM debian:12-slim\n" }
    assert provider.reserve(two)
    assert provider.reserve(two)
    assert_not provider.reserve(two), "4 vCPUs hold two boxes of 2"
    box = provider.make(two, reserved: true)
    assert_equal 4, provider.counted
    box.destroy
    assert_equal 2, provider.counted, "deleting it frees its vCPUs"
    api.vcpus = 0
    assert_raises(Env::Full) { provider.make(two, reserved: true, spill: true) }
    assert_equal 0, provider.counted, "a make that failed frees what it held"
  ensure
    api&.stop
    ENV.delete("FAKE_DOCKER_ROOT")
  end

  test "tidying (the sweep of what a provider left) runs beside the turn: a provider that waits does not hold the machine from calling the server" do
    slow = Class.new do
      attr_reader :tidied

      def tidy
        sleep 1
        @tidied = true
      end
    end.new
    checks = Gembani::MachineRole::Checks.new(root: File.join(@sandbox, "checks"), environments: slow)
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    checks.tidy
    checks.tidy # one at a time: a second asks nothing while the first runs
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 0.5, "the turn goes on at once"
    assert_nil slow.tidied
    checks.tidied
    assert slow.tidied
  end

  test "the settings: GEMBANI_MICROVM_OVERFLOW=digitalocean puts droplets beside MicroVMs, GEMBANI_MICROVM_QUEUE says the queue; anything else is said" do
    file = File.join(@sandbox, "machine.env")
    File.write(file, "GEMBANI_ENVIRONMENTS=microvm\nGEMBANI_DIGITALOCEAN_TOKEN=t\nGEMBANI_DIGITALOCEAN_REGISTRY=acme\nGEMBANI_MICROVM_OVERFLOW=digitalocean\nGEMBANI_MICROVM_QUEUE=3\nGEMBANI_DIGITALOCEAN_REGION=nyc3\n")
    ENV["GEMBANI_ENV"] = file
    service = Env.from_settings(Gembani::Settings.new, owner: "o9", state: File.join(@sandbox, "state"))
    assert_equal "microvm", service.name
    assert_kind_of Env::DigitalOcean, service.boxes.overflow
    assert_equal "nyc3", service.boxes.overflow.instance_variable_get(:@region)
    assert_equal 3, service.boxes.instance_variable_get(:@queue)
    File.write(file, "GEMBANI_ENVIRONMENTS=microvm\nGEMBANI_DIGITALOCEAN_TOKEN=t\nGEMBANI_DIGITALOCEAN_REGISTRY=acme\nGEMBANI_MICROVM_OVERFLOW=lambda\n")
    said = []
    service = Env.from_settings(Gembani::Settings.new, owner: "o9", state: File.join(@sandbox, "state"), say: ->(line) { said << line })
    assert_nil service.boxes.overflow
    assert_match(/GEMBANI_MICROVM_OVERFLOW=lambda names no provider/, said.join)
    File.write(file, "GEMBANI_ENVIRONMENTS=microvm\nGEMBANI_DIGITALOCEAN_TOKEN=t\nGEMBANI_DIGITALOCEAN_REGISTRY=acme\n")
    assert_nil Env.from_settings(Gembani::Settings.new, owner: "o9", state: File.join(@sandbox, "state")).boxes.overflow
  ensure
    ENV.delete("GEMBANI_ENV")
  end
end
