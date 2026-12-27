require "digest"
require "fileutils"
require "rbconfig"

# What script/install.sh downloads from, as files (curl reads file:// URLs): a Paneyard commit's
# key files and script/install_plugin_runtime (test/support/paneyard_install_plugin_runtime is
# Paneyard's own script at 2661532c, unchanged) under @raw/<commit>/, and its runtime releases under
# @releases/runtime-<key>/paneyard-runtime-<platform>.tar.gz(.sha256). Nothing is downloaded
# from the network. The runtime's "ruby" is a wrapper around the Ruby running the tests.
module InstallFixture
  PLATFORMS = %w[x86_64-darwin arm64-darwin x86_64-linux aarch64-linux].freeze
  KEY_FILES = %w[.ruby-version Gemfile Gemfile.lock script/build_plugin_runtime].freeze
  TEMPLATE = File.join(ROOT, "script", "install.sh")

  # A fake Paneyard commit's files; `tag` makes the key differ. Returns [ commit, key ].
  def fixture_commit(tag, platforms: PLATFORMS)
    commit = Digest::SHA1.hexdigest("fake paneyard #{tag}")
    dir = File.join(@raw, commit)
    FileUtils.mkdir_p(File.join(dir, "script"))
    File.write(File.join(dir, ".ruby-version"), "ruby-#{RUBY_VERSION}\n")
    File.write(File.join(dir, "Gemfile"), "source \"https://rubygems.org\"\n# #{tag}\n")
    File.write(File.join(dir, "Gemfile.lock"), "GEM\n  specs:\n\n# #{tag}\n")
    File.write(File.join(dir, "script", "build_plugin_runtime"), "#!/bin/sh\n# #{tag}\n")
    FileUtils.cp(File.join(ROOT, "test/support/paneyard_install_plugin_runtime"), File.join(dir, "script", "install_plugin_runtime"))
    key = Digest::SHA256.hexdigest(KEY_FILES.map { |file| File.binread(File.join(dir, file)) }.join)
    platforms.each { |platform| release(key, platform) }
    [ commit, key ]
  end

  def release(key, platform)
    stage = File.join(@sandbox, "stage-#{key[0, 8]}-#{platform}")
    ruby = File.join(stage, ".paneyard", "runtime", "bin", "ruby")
    FileUtils.mkdir_p([ File.dirname(ruby), File.join(stage, ".bundle"), File.join(stage, "vendor", "bundle") ])
    File.write(ruby, "#!/bin/sh\nif [ \"${1:-}\" = -S ]; then exit 0; fi\nexec '#{RbConfig.ruby}' \"$@\"\n", perm: 0o755)
    File.write(File.join(stage, ".paneyard", "runtime", "PLATFORM"), platform)
    File.write(File.join(stage, ".bundle", "config"), "---\nBUNDLE_PATH: \"vendor/bundle\"\n")
    File.write(File.join(stage, "vendor", "bundle", "gem"), "x")
    directory = File.join(@releases, "runtime-#{key}")
    FileUtils.mkdir_p(directory)
    asset = File.join(directory, "paneyard-runtime-#{platform}.tar.gz")
    system("tar", "-czf", asset, "-C", stage, ".paneyard", ".bundle", "vendor", exception: true)
    File.write("#{asset}.sha256", "#{Digest::SHA256.file(asset).hexdigest}  #{File.basename(asset)}\n")
  end

  # The program as the server would serve it, pinned at `commit`.
  def served_program(commit)
    File.read(PROGRAM).sub(/PANEYARD_COMMIT = "\h+"/, %(PANEYARD_COMMIT = "#{commit}"))
  end

  # A `uname` that says it is `system` on `machine`.
  def fake_uname(system, machine)
    dir = File.join(@sandbox, "uname-#{system}-#{machine}")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "uname"), "#!/bin/sh\ncase \"$1\" in -s) echo #{system};; -m) echo #{machine};; *) echo #{system};; esac\n", perm: 0o755)
    dir
  end

  # Runs install.sh against the fixtures. `served`: what /client/gembani is (a directory is made of it).
  def install(commit, env = {})
    root = File.join(@sandbox, "served")
    FileUtils.mkdir_p(File.join(root, "client"))
    File.write(File.join(root, "client", "gembani"), served_program(commit))
    File.write(File.join(@sandbox, "shim"), "#!/bin/sh\n# a shim\n")
    base = { "HOME" => @home, "GEMBANI_URL" => "file://#{root}", "GEMBANI_SHIM" => File.join(@sandbox, "shim"),
             "GEMBANI_PANEYARD_RAW" => "file://#{@raw}", "PANEYARD_RUNTIME_BASE_URL" => "file://#{@releases}", "GEMBANI_BIN" => nil, "GEMBANI_SHARE" => nil,
             "GEMBANI_RUNTIME_HOME" => nil, "GEMBANI_RUBY" => nil, "PANEYARD_RUNTIME_PLATFORM" => nil, "TMPDIR" => @sandbox }
    out, status = Open3.capture2e(base.merge(env), "sh", TEMPLATE)
    [ out, status.success? ]
  end
end
