require "fileutils"
require "securerandom"

# A provider of boxes for tests (Gembani::MachineRole::Environments::Provider): a box is a directory and a command
# run in it is a subprocess. It needs no network and no Docker, and goes through everything above the boundary the
# way a droplet will: the check's files are put in, the command run there, $FACTORY_OUT fetched back.
class DirectoryProvider < Gembani::MachineRole::Environments::Provider
  Env = Gembani::MachineRole::Environments

  # What happened, in order: [ :made, id ], [ :started, id, key, with ], [ :ended, id ], [ :destroyed, id ].
  attr_reader :events, :made

  def initialize(root:, available: true, name: "test")
    @root = root
    @available = available
    @name = name
    @events = []
    @made = 0
    @lock = Mutex.new
    FileUtils.mkdir_p(root)
  end

  attr_writer :available
  attr_accessor :fail_making
  # The nth box made (1 is the first) is lost: its making fails.
  attr_accessor :fail_nth

  def name
    @name
  end

  def unavailable
    @available ? nil : "the test provider is not answering"
  end

  def make(spec)
    raise Env::Failed, @fail_making if @fail_making

    id = @lock.synchronize { "box-#{@made += 1}" }
    raise Env::Failed, "the droplet #{id} vanished" if @fail_nth == @made
    FileUtils.mkdir_p(File.join(@root, id))
    note(:made, id, spec.name, spec.sha256)
    box = DirectoryBox.new(self, id, File.join(@root, id))
    box.signature = spec.signature
    sleep 0.01
    box
  end

  def sweep
    gone = Dir[File.join(@root, "box-*")].size
    FileUtils.rm_rf(Dir[File.join(@root, "box-*")])
    gone
  end

  def note(*event)
    @lock.synchronize { @events << event }
  end

  def kinds(kind)
    @lock.synchronize { @events.select { |event| event.first == kind } }
  end
end

class DirectoryBox < Gembani::MachineRole::Environments::Box
  def initialize(provider, id, directory)
    @provider = provider
    @id = id
    @directory = directory
    @dead = false
  end

  attr_reader :directory, :check

  def id
    @id
  end

  def start_check(key, with:)
    @provider.note(:started, @id, key, with)
    @check = File.join(@directory, key)
    FileUtils.mkdir_p(@check)
    File.write(File.join(@check, "with.txt"), with.map { |image| "#{image}\n" }.join)
    @check
  end

  def put(local, name)
    FileUtils.cp_r(local, File.join(@check, name))
  end

  def run(text, env:, chdir:, log:)
    @pid = Process.spawn(env.compact.merge("BOX" => @id), "sh", "-c", text, chdir: File.join(@check, chdir), pgroup: true,
                         in: File::NULL, out: [ log, "a" ], err: [ :child, :out ])
    _, status = Process.wait2(@pid)
    status.exitstatus || 128 + status.termsig.to_i
  end

  def interrupt
    @dead = true
    Process.kill("KILL", -@pid) if @pid
  rescue SystemCallError
    nil
  end

  def fetch(name, local)
    FileUtils.cp_r(File.join(@check, name, "."), local)
  end

  def end_check
    @provider.note(:ended, @id)
    FileUtils.rm_rf(@check) if @check
  end

  def reusable?
    !@dead
  end

  def destroy
    @provider.note(:destroyed, @id)
    FileUtils.rm_rf(@directory)
  end
end

# A provider that answers the status question (Provider#status) with what the test gave it, or raises it when it is an exception.
class StatusDirectoryProvider < DirectoryProvider
  attr_accessor :answer

  def status
    raise @answer if @answer.is_a?(Exception)

    @answer
  end
end

# A provider that can keep a prepared state: a box made for a key it has kept starts as prepared (what prepare left in
# the box's directory outside the check's own is copied back).
class KeepingDirectoryProvider < DirectoryProvider
  def initialize(**options)
    super
    @kept = {}
  end

  def keep(spec, box)
    key = spec.key(name)
    @kept[key] = Dir.children(box.directory).reject { |entry| entry == File.basename(box.check) }.to_h { |entry| [ entry, File.read(File.join(box.directory, entry)) ] }
    note(:kept, box.id, key)
    true
  end

  def make(spec)
    box = super
    if (files = @kept[spec.key(name)])
      files.each { |entry, text| File.write(File.join(box.directory, entry), text) }
      box.prepared = true
      note(:from_kept, box.id)
    end
    box
  end

  def kept_keys
    @kept.keys
  end
end
