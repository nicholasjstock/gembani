require_relative "../test_helper"

# gembani's pin of Paneyard (PANEYARD_COMMIT) held to what is beside it. In a set's check
# (factory.yml `cross_checks`) the other repositories are at ../<name>; alone, these say so.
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

  # The branches (local and remote-tracking, not HEAD) holding `commit`, or nil when the
  # repository has no branch at all to say anything from.
  def branches_holding(directory, commit)
    any, = git(directory, "for-each-ref", "--count=1", "refs/heads", "refs/remotes")
    return nil if any.empty?

    held, = git(directory, "for-each-ref", "--contains", commit, "--format=%(refname:short)", "refs/heads", "refs/remotes")
    held.lines.map(&:strip).reject { |name| name.empty? || name.end_with?("/HEAD") }
  end

  test "the pin is a full commit hash" do
    assert_match(/\A\h{40}\z/, PIN)
  end

  test "PANEYARD_COMMIT is the HEAD of the Paneyard checkout beside gembani or an ancestor of it, when there is one" do
    unless repository?(BESIDE)
      puts "\nnot checked: no Paneyard checkout beside gembani (#{BESIDE}); a set's check puts one there"
      return
    end
    head, = git(BESIDE, "rev-parse", "HEAD")
    _, held = git(BESIDE, "merge-base", "--is-ancestor", PIN, head)
    assert held, "bin/gembani pins Paneyard at #{PIN} but the checkout beside it (#{BESIDE}) is at #{head}, which does not contain it: " \
                 "move PANEYARD_COMMIT in bin/gembani to a commit of that checkout (#{head} or an ancestor of it)"
    behind, = git(BESIDE, "rev-list", "--count", "#{PIN}..#{head}")
    puts "\nPANEYARD_COMMIT is #{behind} commit#{"s" unless behind == "1"} behind the Paneyard checkout beside gembani" unless behind == "0"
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
