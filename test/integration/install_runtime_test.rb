require_relative "../test_helper"
require_relative "../support/install_fixture"
require_relative "../support/fake_paneyard"
require "digest"

# script/install.sh (what /client/install.sh serves): gembani on the Ruby runtime of the Paneyard it pins, so a
# machine needs no Ruby of its own. The release is fake files read through file:// (nothing is downloaded);
# the script it runs is Paneyard's own install_plugin_runtime. Then OwnPaneyard's reuse of that runtime, and
# `update` moving the runtime with the pin.
class InstallRuntimeTest < ClientTest
  include InstallFixture
  include FakePaneyardOrigin

  def setup
    @home = File.join(@sandbox, "home")
    @raw = File.join(@sandbox, "raw")
    @releases = File.join(@sandbox, "releases")
    @runtimes = File.join(@home, ".local/share/gembani/runtime")
    @bin = File.join(@home, ".local/bin")
    @commit, @key = fixture_commit("one")
  end

  test "every platform maps to its own release, and a platform with none is refused" do
    { %w[Darwin x86_64] => "x86_64-darwin", %w[Darwin arm64] => "arm64-darwin", %w[Linux x86_64] => "x86_64-linux",
      %w[Linux aarch64] => "aarch64-linux", %w[Linux arm64] => "aarch64-linux" }.each do |(system, machine), platform|
      FileUtils.rm_rf(File.join(@home, ".local"))
      out, ok = install(@commit, "PATH" => "#{fake_uname(system, machine)}:#{ENV['PATH']}")
      assert ok, "#{system} #{machine}: #{out}"
      assert_match "downloading Ruby and production gems for #{platform}", out
      assert_equal platform, File.read(File.join(@runtimes, @key, ".paneyard/runtime/PLATFORM"))
    end
    FileUtils.rm_rf(File.join(@home, ".local"))
    out, ok = install(@commit, "PATH" => "#{fake_uname('Plan9', 'mips')}:#{ENV['PATH']}")
    assert_not ok
    assert_match "no bundled runtime for Plan9 mips", out, "the whole log on failure"
    assert_not File.exist?(File.join(@bin, "gembani")), "nothing installed"
  end

  test "it says what it downloads and how big, unpacks it under the share, and installs a launcher that runs gembani on it" do
    out, ok = install(@commit)
    assert ok, out
    assert_match "Downloading the Ruby runtime gembani runs on (Paneyard #{@commit[0, 12]}, a download of about 80-130 MB depending on your platform, about 300 MB on disk once unpacked", out
    ruby = File.join(@runtimes, @key, ".paneyard/runtime/bin/ruby")
    assert File.executable?(ruby)
    assert File.file?(File.join(@runtimes, @key, ".gembani-runtime"))
    assert_equal [ "#!/bin/sh", ruby ], [ File.readlines(File.join(@bin, "gembani"), chomp: true).first, File.read(File.join(@bin, "gembani"))[/exec '([^']+)'/, 1] ]
    assert_match "paneyard build: ready (", out
    assert_no_match "Next: configure Paneyard", out
    assert_no_match "herdr plugin action", out
    assert_match "Installed #{@bin}/gembani (#{Gembani::VERSION})", out
    assert_match "#{@bin} is not on your PATH", out, "the line to add is still printed"
    assert File.file?(File.join(@bin, "factory")), "the old name's shim"
    version, status = Open3.capture2e({ "HOME" => @home }, File.join(@bin, "gembani"), "version")
    assert status.success?, version

    # Again: the runtime is there, so nothing is downloaded (the release is gone and it still works).
    FileUtils.rm_rf(@releases)
    out, ok = install(@commit)
    assert ok, out
    assert_match "already installed", out
    assert_no_match "Downloading", out
  end

  test "a runtime whose checksum is not the release's is refused, and nothing is kept" do
    File.write(File.join(@releases, "runtime-#{@key}", "paneyard-runtime-#{PLATFORM_HERE}.tar.gz.sha256"), "#{'0' * 64}  x\n")
    out, ok = install(@commit)
    assert_not ok
    assert_match "runtime checksum mismatch", out
    assert_empty Dir.glob(File.join(@runtimes, "*"), File::FNM_DOTMATCH).reject { |path| path.end_with?("/.", "/..") }
    assert_not File.exist?(File.join(@bin, "gembani"))
  end

  test "GEMBANI_RUBY is used when it is 3.0 or later, with no download, and refused in plain words when it is not" do
    FileUtils.rm_rf(@releases)
    out, ok = install(@commit, "GEMBANI_RUBY" => RbConfig.ruby)
    assert ok, out
    assert_match "Using #{RbConfig.ruby} (Ruby #{RUBY_VERSION}) from GEMBANI_RUBY", out
    launcher = File.read(File.join(@bin, "gembani"))
    assert_includes launcher, "exec '#{RbConfig.ruby}'"
    assert_includes launcher, "# custom-ruby"
    assert_not File.exist?(@runtimes)

    old = File.join(@sandbox, "ruby26")
    File.write(old, "#!/bin/sh\ncase \"$*\" in *'print RUBY_VERSION'*) printf 2.6.10;; *) exit 1;; esac\n", perm: 0o755)
    FileUtils.rm_rf(@bin)
    out, ok = install(@commit, "GEMBANI_RUBY" => old)
    assert_not ok
    assert_match "GEMBANI_RUBY=#{old} is Ruby 2.6.10: gembani needs Ruby 3.0 or later", out
    assert_not File.exist?(File.join(@bin, "gembani"))

    out, ok = install(@commit, "GEMBANI_RUBY" => "ruby")
    assert_not ok
    assert_match "give the full path of the ruby program", out
    out, ok = install(@commit, "GEMBANI_RUBY" => File.join(@sandbox, "nothing"))
    assert_not ok
    assert_match "is not a program that can run", out
  end

  test "OwnPaneyard uses the runtime install.sh kept for the same release instead of downloading it" do
    origin = File.join(@sandbox, "paneyard-origin")
    @origin = origin
    paneyard_commit("one")
    commit, key = fixture_commit("two")
    # The origin holds those same four files, and an installer that would fail the test if it ran.
    KEY_FILES.each do |file|
      FileUtils.mkdir_p(File.dirname(File.join(origin, file)))
      FileUtils.cp(File.join(@raw, commit, file), File.join(origin, file))
    end
    File.write(File.join(origin, "script", "install_plugin_runtime"), "#!/bin/sh\necho 'downloaded again' >&2\nexit 1\n")
    pinned = paneyard_commit("three")
    out, ok = install(commit)
    assert ok, out

    with_env("GEMBANI_PANEYARD_ORIGIN" => origin, "HOME" => @home) do
      own = Gembani::OwnPaneyard.new(commit: pinned)
      assert_equal key, own.runtime_key(origin), "the key is the one Paneyard's own script computes"
      said = []
      assert own.install!(said.method(:push))
      assert_match "already installed for gembani", said.join("\n")
      assert own.installed?
      assert File.executable?(own.ruby)
      assert_equal key, File.read(File.join(own.checkout, ".paneyard/runtime-key")).strip
      assert File.file?(File.join(own.checkout, "vendor/bundle/gem")), "its gems come with it"
      assert File.file?(File.join(own.checkout, ".bundle/config"))
      assert_equal "ok", Open3.capture2(own.ruby, "-e", "print 'ok'").first, "and it runs"

      # No marker of install.sh's: a runtime that may be half there is not trusted, so the script runs (and fails here).
      FileUtils.rm_rf(own.checkout)
      File.delete(File.join(@runtimes, key, ".gembani-runtime"))
      error = assert_raises(Gembani::Problem) { own.install!(->(_) {}) }
      assert_match "install_plugin_runtime", error.message
      assert_not own.installed?, "a failed install counts for nothing"
    end
  end

  test "update, run from the launcher, installs the runtime of the Paneyard the new gembani pins and points the launcher at it, keeping the old" do
    out, ok = install(@commit)
    assert ok, out
    new_commit, new_key = fixture_commit("two")
    launcher = File.join(@bin, "gembani")
    old_ruby = File.read(launcher)[/exec '([^']+)'/, 1]
    script = File.read(TEMPLATE).sub("@SHIM@", "#!/bin/sh")
    server = FakeServer.new do |_, path, _, _|
      case path
      when "/client/gembani" then [ 200, served_program(new_commit).sub(/VERSION = "[^"]+"/, 'VERSION = "99.0"') ]
      when "/client/install.sh" then [ 200, script ]
      when "/client/version" then [ 200, { "program" => "gembani", "version" => "99.0", "oldest" => "2.0" } ]
      else [ 404, "no" ]
      end
    end
    config = File.join(@home, ".config/gembani/machine.env")
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, "GEMBANI_URL=#{server.url}\n")
    env = { "HOME" => @home, "GEMBANI_ENV" => config, "GEMBANI_PANEYARD_RAW" => "file://#{@raw}", "PANEYARD_RUNTIME_BASE_URL" => "file://#{@releases}",
            "PATH" => ENV["PATH"], "TMPDIR" => @sandbox }
    said, status = Open3.capture2e(env, launcher, "update")
    server.stop
    assert status.success?, said
    assert_match "Updated gembani from #{Gembani::VERSION} to 99.0", said
    assert_match "Ruby runtime that matches", said
    new_ruby = File.read(launcher)[/exec '([^']+)'/, 1]
    assert_equal File.join(@runtimes, new_key, ".paneyard/runtime/bin/ruby"), new_ruby
    assert File.executable?(old_ruby), "the runtime it came from is kept"
    assert_equal "99.0", Open3.capture2e(env, launcher, "version").first[/\d+\.\d+/]
  end

  test "a launcher for the person's own GEMBANI_RUBY is left alone by update" do
    out, ok = install(@commit, "GEMBANI_RUBY" => RbConfig.ruby)
    assert ok, out
    launcher = File.join(@bin, "gembani")
    before = File.read(launcher)
    new_commit, = fixture_commit("two")
    server = FakeServer.new { |_, path, _, _| path == "/client/gembani" ? [ 200, served_program(new_commit).sub(/VERSION = "[^"]+"/, 'VERSION = "99.0"') ] : [ 404, "no" ] }
    config = File.join(@home, ".config/gembani/machine.env")
    FileUtils.mkdir_p(File.dirname(config))
    File.write(config, "GEMBANI_URL=#{server.url}\n")
    said, status = Open3.capture2e({ "HOME" => @home, "GEMBANI_ENV" => config }, launcher, "update")
    server.stop
    assert status.success?, said
    assert_no_match "runtime", said
    assert_equal before, File.read(launcher)
  end

  test "the hash of the key files is the same in Ruby (OwnPaneyard) and in Paneyard's script" do
    dir = File.join(@raw, @commit)
    shell = `cd #{dir} && cat .ruby-version Gemfile Gemfile.lock script/build_plugin_runtime | sha256sum 2>/dev/null || cat .ruby-version Gemfile Gemfile.lock script/build_plugin_runtime | shasum -a 256`.split.first
    assert_equal shell, Gembani::OwnPaneyard.new.runtime_key(dir)
  end

  private

  PLATFORM_HERE = begin
    system, machine = `uname -s`.strip, `uname -m`.strip
    { %w[Darwin x86_64] => "x86_64-darwin", %w[Darwin arm64] => "arm64-darwin", %w[Linux x86_64] => "x86_64-linux" }.fetch([ system, machine ], "aarch64-linux")
  end

  def with_env(values)
    saved = values.keys.to_h { |name| [ name, ENV[name] ] }
    values.each { |name, value| ENV[name] = value }
    yield
  ensure
    saved.each { |name, value| ENV[name] = value }
  end
end
