require_relative "../test_helper"

# gembani's pin of Paneyard (PANEYARD_COMMIT) held to what is beside it. In a set's check
# (factory.yml `cross_checks`) the other repositories are at ../<name>; alone, these say so.
# A set that does not change paneyard has paneyard's base beside it, as it stands: not the set's own commit, so it is
# not read and the pin stands, wherever paneyard's base has moved to since. Only a Paneyard whose HEAD is on no base
# (origin's HEAD, else origin/main) is the set's own, and the pin must be its HEAD.
class PaneyardPinTest < ClientTest
  PIN = Gembani::PANEYARD_COMMIT
  BESIDE = File.expand_path("../paneyard", ROOT)

  def git(directory, *arguments)
    out, _, status = Open3.capture3("git", "-C", directory, *arguments)
    [ out.strip, status.success? ]
  end

  def repository?(directory)
    File.exist?(File.join(directory, ".git")) && git(directory, "rev-parse", "--git-dir").last
  end

  # Whether the checkout's HEAD is on its origin's base branch (the scratch clone's origin is the machine's own clone):
  # paneyard as the set left it, unchanged. A checkout git cannot answer for is not on it, so it is still checked.
  def on_base?(directory)
    ok = ->(*args) { git(directory, *args).last }
    base = %w[refs/remotes/origin/HEAD refs/remotes/origin/main].find { |ref| ok.("rev-parse", "--verify", "--quiet", "#{ref}^{commit}") }
    !base.nil? && ok.("merge-base", "--is-ancestor", "HEAD", base)
  end

  # The branches (local and remote-tracking, not HEAD) holding `commit`, or nil when the
  # repository has no branch at all to say anything from, or is a shallow clone without the commit: a box's check has
  # only the one commit of each repository beside it (Environments' shallow copy), so a pin behind that commit is not
  # in it, and that says nothing about where the pin is. A full clone without the commit has it on none of its branches.
  def branches_holding(directory, commit)
    any, = git(directory, "for-each-ref", "--count=1", "refs/heads", "refs/remotes")
    return nil if any.empty?
    return nil if git(directory, "rev-parse", "--is-shallow-repository").first == "true" &&
                  !git(directory, "cat-file", "-e", "#{commit}^{commit}").last

    held, = git(directory, "for-each-ref", "--contains", commit, "--format=%(refname:short)", "refs/heads", "refs/remotes")
    held.lines.map(&:strip).reject { |name| name.empty? || name.end_with?("/HEAD") }
  end

  test "the pin is a full commit hash" do
    assert_match(/\A\h{40}\z/, PIN)
  end

  test "PANEYARD_COMMIT is the HEAD of the Paneyard checkout beside gembani, when there is one" do
    unless repository?(BESIDE)
      puts "\nnot checked: no Paneyard checkout beside gembani (#{BESIDE}); a set's check puts one there"
      return
    end
    if on_base?(BESIDE)
      puts "\nnot checked: the Paneyard beside gembani (#{BESIDE}) is on its base, which this change set did not change; the pin stands"
      return
    end
    head, = git(BESIDE, "rev-parse", "HEAD")
    assert_equal head, PIN, "bin/gembani pins Paneyard at #{PIN} but the checkout beside it (#{BESIDE}) is at #{head}: " \
                            "set PANEYARD_COMMIT in bin/gembani to #{head}, or check out #{PIN} there"
  end

  test "a Paneyard beside that is on its base is not read, one with a commit of its own on no base is" do
    Dir.mktmpdir do |dir|
      origin = File.join(dir, "origin")
      commit = ->(message) { [ "git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", message ] }
      system("git", "init", "-q", "-b", "main", origin, exception: true)
      system(*commit.("first"), chdir: origin, exception: true)
      beside = File.join(dir, "beside")
      system("git", "clone", "-q", origin, beside, exception: true)
      assert on_base?(beside), "a clone at its origin's main: the set did not change it"

      system(*commit.("base moves"), chdir: origin, exception: true) # the base moves on; the checkout stays behind it
      system("git", "-C", beside, "fetch", "-q", "origin", exception: true)
      assert on_base?(beside), "behind its base: still on it"

      system(*commit.("the set's own"), chdir: beside, exception: true)
      refute on_base?(beside), "a commit of the set's own, on no base"
      refute on_base?(File.join(dir, "nowhere")), "a checkout git cannot answer for is still checked"
    end
  end

  test "a shallow clone without the commit cannot say where it is; a full clone without it has it on no branch" do
    Dir.mktmpdir do |dir|
      origin = File.join(dir, "origin")
      commit = ->(message) { [ "git", "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", message ] }
      system("git", "init", "-q", "-b", "main", origin, exception: true)
      system(*commit.("pinned"), chdir: origin, exception: true)
      pinned, = git(origin, "rev-parse", "HEAD")
      system(*commit.("base moves"), chdir: origin, exception: true)

      shallow = File.join(dir, "shallow")
      system("git", "clone", "-q", "--depth", "1", "file://#{origin}", shallow, exception: true)
      assert_nil branches_holding(shallow, pinned), "a shallow clone that lacks the commit cannot say"

      full = File.join(dir, "full")
      system("git", "clone", "-q", origin, full, exception: true)
      assert_includes branches_holding(full, pinned), "origin/main"
      assert_equal [], branches_holding(full, "0" * 40), "a commit a full clone has not got is on none of its branches"
    end
  end

  test "the pin is on a branch of Paneyard, as far as gembani can see" do
    own = File.join(Dir.home, ".local", "share", "gembani", "paneyard", "versions", PIN)
    checked = [ BESIDE, own ].filter_map do |directory|
      next unless repository?(directory)

      held = branches_holding(directory, PIN)
      next if held.nil?

      assert !held.empty?, "PANEYARD_COMMIT #{PIN} is on no branch of the Paneyard repository at #{directory}: " \
                           "pin a commit that is on a branch (push it, or pin the one that is)"
      directory
    end
    puts "\nnot checked: no Paneyard clone with branches beside gembani or of its own" if checked.empty?
  end
end
