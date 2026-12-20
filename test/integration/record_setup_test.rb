require_relative "../test_helper"

# script/record-setup and sandbox/: read, never run. Nothing here signs in, calls GitHub or Claude, or builds an image.
class RecordSetupTest < Minitest::Test
  SCRIPT = File.read(File.join(ROOT, "script/record-setup"))
  TAPE = File.read(File.join(ROOT, "sandbox/setup.tape"))
  DOCKERFILE = File.read(File.join(ROOT, "sandbox/Dockerfile"))
  LOGIN = File.read(File.join(ROOT, "sandbox/claude-login"))

  def typed
    TAPE.scan(/^Type "(.*)"$/).flatten
  end

  def test_scripts_parse
    assert system("sh", "-n", File.join(ROOT, "script/record-setup"))
    assert system(RbConfig.ruby, "-c", File.join(ROOT, "sandbox/claude-login"), out: File::NULL)
  end

  def test_steps_are_in_order
    wanted = [ "curl -fsSL @FACTORY@/client/install.sh | sh", "gh auth login --web", "gh auth setup-git", "claude-login",
               "gembani setup @FACTORY@ --no-browser", "gembani status", "claude -p" ]
    at = wanted.map { |step| typed.index { |line| line.start_with?(step) } or flunk("the tape never types #{step}") }
    assert_equal at.sort, at
    assert_includes typed[at[1]], "--git-protocol https"
  end

  def test_every_wait_is_hidden
    waits = TAPE.lines.grep(/@WAIT@/)
    assert_equal 3, waits.size
    lines = TAPE.lines.map(&:strip)
    lines.each_with_index do |line, i|
      next unless line.include?("@WAIT@")
      assert_equal "Hide", lines[0...i].reject { |l| l.empty? || l.start_with?("#") }.last, line
      assert_equal "Show", lines[(i + 1)..].reject { |l| l.empty? || l.start_with?("#") }.first, line
    end
  end

  def test_dry_run_ends_at_the_first_code
    dry = TAPE.sub(/^# approval:.*\z/m, "")
    assert_includes dry, "gh auth login"
    assert_includes dry, "one-time code"
    refute_match(/claude-login|^Type "gembani|@WAIT@/, dry.gsub(/^#.*$/, ""))
    assert_includes SCRIPT, %q(sed '/^# approval:/,$d')
  end

  def test_claude_can_be_left_out
    assert_includes SCRIPT, "claude=${WITH_CLAUDE:-1}"
    assert_includes SCRIPT, "/^# claude:/,/^# end claude/d"
    plain = TAPE.gsub(/^# claude:.*?^# end claude\n/m, "")
    refute_match(/claude/, plain.gsub(/^#.*$/, "").gsub(/from Claude/, ""))
  end

  def test_cleanup_signs_out_of_all_three
    cleanup = SCRIPT[/^cleanup\(\) \{.*?^\}/m]
    %w[gembani\ logout gh\ auth\ logout claude\ auth\ logout].each { |cmd| assert_includes cleanup, cmd }
    assert_includes cleanup, "docker rm -f \"$machine\""
    assert_includes cleanup, "Authorized OAuth Apps"
    assert_includes cleanup, "only removed from the throwaway machine"
    assert_includes SCRIPT, "trap cleanup EXIT"
  end

  def test_exit_is_non_zero_unless_all_signed_in
    assert_includes SCRIPT, "gh auth status"
    assert_includes SCRIPT, "claude auth status"
    assert_includes SCRIPT, "use Factory from Claude"
  end

  def test_the_claude_code_is_never_echoed_or_stored
    assert_includes SCRIPT, "stty -echo"
    assert_includes SCRIPT, "docker exec -i"
    refute_match(/echo .*\$pasted|printf .*\$pasted.*>>? *"?\$tmp/, SCRIPT)
    assert_includes LOGIN, "next if sent" # nothing Claude prints after the code goes to the screen or the log
    refute_match(/(puts|print|write)\b.*\#\{code/, LOGIN.gsub('writer.write("#{code}\\r")', ""))
  end

  def test_gh_is_pinned_and_claude_still_is
    assert_match(/\bgh=\d+\.\d+\.\d+-\S+/, DOCKERFILE)
    assert_match(/ARG CLAUDE_VERSION=\d+\.\d+\.\d+/, DOCKERFILE)
  end
end
