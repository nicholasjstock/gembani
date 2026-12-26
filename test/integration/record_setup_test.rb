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
    wanted = [ "curl -fsSL @FACTORY@/client/install.sh | sh", "gembani check", "gh auth login --web", "gh auth setup-git", "claude-login",
               "gembani setup @FACTORY@ --no-browser", "gembani status", "claude -p" ]
    at = wanted.map { |step| typed.index { |line| line.start_with?(step) } or flunk("the tape never types #{step}") }
    assert_equal at.sort, at
    assert_includes typed[at[2]], "--git-protocol https"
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
    refute_match(/claude-login|^Type "gembani (?!check)|@WAIT@/, dry.gsub(/^#.*$/, ""))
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

  def test_the_tape_types_no_flag_the_pinned_gh_lacks
    refute_includes TAPE, "--skip-ssh-key" # gh 2.45 has none; with --git-protocol https it asks nothing about SSH keys
    login = typed.find { |line| line.start_with?("gh auth login") }
    assert_equal %w[--web --hostname --git-protocol], login.scan(/--[a-z-]+/)
    assert_empty typed.grep(/^gh auth (status|setup-git)/).flat_map { |line| line.scan(/--[a-z-]+/) }
  end

  def test_the_check_is_shown_on_the_bare_machine_and_again_at_the_end
    checks = typed.each_index.select { |i| typed[i] == "gembani check" }
    assert_equal 2, checks.size
    assert_operator checks.first, :<, typed.index { |l| l.start_with?("gh auth login") }
    assert_operator checks.last, :>, typed.index { |l| l.start_with?("gembani status") }
    assert_includes TAPE, "Everything this machine needs is ready"
    # the first one is before the dry run's cut, so a dry run shows it too
    assert_includes TAPE.sub(/^# approval:.*\z/m, ""), 'Type "gembani check"'
  end

  def test_gh_asks_to_authenticate_git_and_the_tape_answers
    assert_match(%r{Wait\+Screen@60s /Authenticate Git with your GitHub credentials/\nSleep 1s\nEnter\nWait\+Screen@60s /one-time code/}, TAPE)
  end

  def test_the_last_wait_is_a_line_not_the_screen_end
    refute_includes TAPE, '/\$ $/'
    assert_includes TAPE, 'Wait+Line@3m /^\$\s*$/'
  end

  def test_the_session_is_read_without_colour_codes
    assert_includes SCRIPT[/^session\(\) \{.*?^\}/m], %q(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g')
  end

  def test_the_machine_has_what_the_check_needs
    %w[ruby git curl tar gh].each { |tool| assert_match(/\b#{tool}\b/, DOCKERFILE[/apt-get[^\n]*install.*?\n\s*&&|install -y.*?rm -rf/m].to_s) }
    assert_includes DOCKERFILE, "claude.ai/install.sh"
  end

  def test_the_session_log_colour_does_not_hide_the_code
    log = "$ gh auth login\r\n! First copy your one-time code: \e[1;38mABCD-1234\e[0m\r\n"
    out, err, status = run_with_fake_machine(log, recorder_exit: 0)
    assert status.success?, err
    assert_includes out, "ABCD-1234"
  end

  # A fake docker: the machine's session log is a file, the recorder runs until killed.
  def run_with_fake_machine(session, recorder_exit: nil)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "session.log"), session)
      docker = File.join(dir, "docker")
      File.write(docker, <<~SH)
        #!/bin/sh
        case $1 in
          info|build|create|cp|rm|run) exit 0 ;;
          kill) touch "$FAKE/killed"; exit 0 ;;
          start) #{recorder_exit ? "sleep 1; exit #{recorder_exit}" : 'while [ ! -f "$FAKE/killed" ]; do sleep 0.1; done; exit 137'} ;;
          exec) case $* in *"cat /tmp/session.log"*) cat "$FAKE/session.log"; exit 0 ;; esac; exit 1 ;;
        esac
      SH
      File.chmod(0o755, docker)
      env = { "FAKE" => dir, "PATH" => "#{dir}:#{ENV['PATH']}", "WITH_CLAUDE" => "0" }
      Open3.capture3(env, File.join(ROOT, "script/record-setup"), "--dry-run", "--out", File.join(dir, "out"), chdir: dir)
    end
  end

  def test_a_failing_step_stops_the_recording_and_is_named
    log = "$ gh auth login --web --hostname github.com --git-protocol https --skip-ssh-key\r\nunknown flag: --skip-ssh-key\r\n\r\nUsage:  gh auth login\r\n"
    _out, err, status = run_with_fake_machine(log)
    refute status.success?
    assert_includes err, 'A step on the machine failed: "gh auth login --web --hostname github.com --git-protocol https --skip-ssh-key" printed: unknown flag: --skip-ssh-key'
  end

  def test_a_recording_that_went_well_is_not_called_failed
    log = "$ gh auth login --web --hostname github.com --git-protocol https\r\n! First copy your one-time code: ABCD-1234\r\n"
    out, err, status = run_with_fake_machine(log, recorder_exit: 0)
    assert status.success?, err
    assert_includes out, "ABCD-1234"
    refute_includes err, "step on the machine failed"
  end
end
