require_relative "../test_helper"
require "yaml"

# script/record-setup and sandbox/: read, never run. Nothing here signs in, calls GitHub or Claude, or builds an image.
class RecordSetupTest < Minitest::Test
  SCRIPT = File.read(File.join(ROOT, "script/record-setup"))
  TAPE = File.read(File.join(ROOT, "sandbox/setup.tape"))
  DOCKERFILE = File.read(File.join(ROOT, "sandbox/Dockerfile"))
  LOGIN = File.read(File.join(ROOT, "sandbox/claude-login"))

  def typed
    TAPE.scan(/^Type "(.*)"$/).flatten
  end

  def test_steps_are_in_order
    wanted = [ "curl -fsSL @FACTORY@/client/install.sh | sh", "gembani setup @FACTORY@", "claude -p" ]
    at = []
    wanted.each { |step| at << (typed.each_index.find { |i| i > (at.last || -1) && typed[i].start_with?(step) } or flunk("the tape never types #{step}")) }
    assert_equal wanted.size, typed.drop(2).size, typed.inspect # after the two hidden lines that open the shell, nothing else is typed
    assert_equal 1, typed.count { |t| t.start_with?("gembani setup") }
    refute(typed.any? { |t| t.match?(/gembani (check|status)|^q$|apt install|claude\.ai\/install|gh auth|claude-login|claude-shim|--no-browser/) })
  end

  def test_the_role_question_is_answered_with_its_default_and_nothing_is_typed
    assert_match(%r{Wait\+Screen@60s /What will this computer do/\nSleep 5s\nEnter\n}, TAPE)
    assert_includes TAPE, "no systemd"
  end

  def test_each_question_is_answered_as_setup_asks_it
    assert_match(%r{Wait\+Screen@60s /Install it now \\\(`sudo apt install gh`\\\)/\nSleep 3s\nEnter\nWait\+Screen@5m /Do this now \\\(`gh auth login`\\\)/\nSleep 3s\nEnter}, TAPE)
    assert_match(%r{/Install it now \\\(`curl -fsSL/\nSleep 3s\nEnter}, TAPE)
    assert_includes TAPE, 'Wait+Screen@10m /Do this now \(`claude auth login`\)/'
    assert_includes TAPE, "GEMBANI_CLAUDE_VERSION=@CLAUDE_VERSION@"
    assert_includes TAPE.sub(/^# claude: one short.*\z/m, ""), "Everything this machine needs is ready" # setup's own summary
    assert_includes SCRIPT, "claude-shim"
  end

  def test_the_machine_starts_without_gh_and_claude_and_the_tape_installs_them_as_setup_says
    install = DOCKERFILE[/install -y.*?procps/m]
    %w[ruby git curl tar].each { |tool| assert_match(/\b#{tool}\b/, install) }
    refute_match(/\bgh=|\bgh\b/, install)
    refute_includes DOCKERFILE, "claude.ai/install.sh"
    assert_includes DOCKERFILE, "Candidate: $GH_VERSION"
    assert_match(/ARG GH_VERSION=\d+\.\d+\.\d+-\S+/, DOCKERFILE)
    assert_match(/ARG CLAUDE_VERSION=\d+\.\d+\.\d+/, DOCKERFILE)
    assert_includes SCRIPT, "claude_version=${CLAUDE_VERSION:-"
    assert_includes SCRIPT, "@NOCLAUDE@|$noclaude"
    assert_equal 0, TAPE.scan(/^Type "q"$/).size # setup installs, the video never quits it
    assert_includes DOCKERFILE, "claude-shim"
  end

  def test_the_claude_install_is_answered_and_only_its_wait_is_hidden
    lines = TAPE.lines.map(&:strip).reject { |l| l.empty? || l.start_with?("#") }
    at = lines.index { |l| l.start_with?("Wait+Screen@60s /Install it now \\(`curl") }
    assert_equal [ "Sleep 3s", "Enter", "Hide" ], lines[at + 1, 3]
    assert_match(%r{\AWait\+Screen@10m }, lines[at + 4])
    assert_equal "Show", lines[at + 5]
  end

  def test_gh_prompts_are_answered_in_the_order_gh_asks
    asks = [ "What account do you want to log into", "preferred protocol", "Authenticate Git with your GitHub credentials", "How would you like to authenticate", "one-time code" ]
    asks.each_cons(2) { |a, b| assert_match(%r{Wait\+Screen@60s /#{a}/\nSleep 1s\nEnter\nWait\+Screen@60s /#{b}/}, TAPE) }
  end

  def test_without_a_terminal_it_says_the_command_that_delivers_the_code
    assert_includes SCRIPT, "(: </dev/tty) 2>/dev/null"
    assert_includes SCRIPT, "umask 077; cat > /tmp/claude-login.code"
    assert_match(/docker exec -i %s sh -c/, SCRIPT) # the machine's name filled in
    assert_includes SCRIPT, "no terminal here"
  end

  def test_an_agent_can_force_the_no_terminal_way
    assert_includes SCRIPT, 'if [ -z "${RECORD_SETUP_NO_TTY:-}" ] && (: </dev/tty) 2>/dev/null; then'
    assert_includes SCRIPT, "RECORD_SETUP_NO_TTY=1 never reads"
  end

  def test_the_record_setup_workflow_and_its_agent
    factory = YAML.safe_load(File.read(File.join(ROOT, "factory.yml")))
    flow = factory.fetch("workflows").fetch("record-setup")
    assert_equal [ { "agent" => "record-setup" } ], flow["then"]
    refute flow.key?("make"), "record-setup makes nothing because its then has no make step; a make key is not written"
    assert_equal [ { "name" => "work", "type" => "work" } ], flow["inputs"]
    refute_includes flow.to_s, "combine"
    assert_operator flow["description"].length, :<=, 200
    text = File.read(File.join(ROOT, "factory/agents/record-setup.md"))
    front, body = text.match(/\A---\n(.*?)\n---\n(.*)\z/m).captures
    meta = YAML.safe_load(front)
    assert_equal %w[description requires starts_from], meta.keys.sort
    assert_equal "base", meta["starts_from"]
    assert_operator body.length, :<=, 15_000
    assert_empty body.scan(/\{\{(\w+)\}\}/).flatten - %w[output base strategy note finding change records experiments]
    assert_includes body, "secret_destination"
    assert_includes body, "container_file"
    assert_includes body, "/tmp/claude-login.code"
    assert_includes body, "gembani-record-"
    assert_includes body, "do not use it"
    assert_includes body, "RECORD_SETUP_NO_TTY=1"
    assert_includes body, "10 minutes"
    assert_includes body, "request_operator"
  end

  def test_the_machine_is_labelled_as_the_jobs_own_for_secret_answers
    assert_includes SCRIPT, 'label="--label gembani.run=$(basename "$PANEYARD_SCRATCH")"'
    assert_match(/docker run -d --name "\$machine" \$label /, SCRIPT)
    assert_includes File.read(File.join(ROOT, "docs/request-operator.md")), "gembani.run=<name of the folder in $PANEYARD_SCRATCH>"
  end

  def sign_in_link(text)
    mod = Module.new
    mod.module_eval(LOGIN.sub(/^return if .*$/, ""), File.join(ROOT, "sandbox/claude-login")) rescue nil
    Object.new.extend(mod).send(:sign_in_link, text)
  end

  FULL = "https://claude.ai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&" \
         "redirect_uri=https%3A%2F%2Fconsole.anthropic.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key+user%3Aprofile&" \
         "code_challenge=abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG&code_challenge_method=S256&state=z-BJq650bAMbUasZA1W4YXBNT7WSCHDs4xalPlv69UGvk"

  def test_a_link_wrapped_over_several_lines_comes_out_whole
    wrapped = FULL.scan(/.{1,70}/).join("\r\n")
    assert_equal FULL, sign_in_link("Browser didn't open? Use the url below to sign in\r\n\r\n#{wrapped}\r\n\r\nPaste code here if prompted > ")
    assert_equal FULL, sign_in_link("visit:\n#{FULL}\n\nPaste code here")
  end

  def test_a_link_still_arriving_is_not_taken_for_the_whole
    wrapped = FULL.scan(/.{1,70}/).join("\r\n")
    assert_nil sign_in_link("Use the url below\r\n#{wrapped}")
    assert_nil sign_in_link("Use the url below\r\n#{wrapped}\r\n")
    assert_nil sign_in_link("Use the url below\r\n#{wrapped[0, 100]}")
    assert_nil sign_in_link("nothing yet")
  end

  def test_scripts_parse
    assert system("sh", "-n", File.join(ROOT, "script/record-setup"))
    assert system(RbConfig.ruby, "-c", File.join(ROOT, "sandbox/claude-login"), out: File::NULL)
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
    assert_includes dry, "Do this now"
    assert_includes dry, "one-time code"
    refute_match(/claude-shim|^Type "gembani (?!setup)|@WAIT@/, dry.gsub(/^#.*$/, ""))
    assert_includes SCRIPT, %q(sed '/^# approval:/,$d')
  end

  def test_claude_can_be_left_out
    assert_includes SCRIPT, "claude=${WITH_CLAUDE:-1}"
    assert_includes SCRIPT, "/^# claude:/,/^# end claude/d"
    assert_includes TAPE, "@NOCLAUDE@"
    plain = TAPE.gsub(/^# claude:.*?^# end claude\n/m, "").gsub("@NOCLAUDE@", "")
    refute_match(/claude|Claude/, plain.gsub(/^#.*$/, "").gsub(/from Claude/, ""))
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

  def test_the_last_wait_is_a_line_not_the_screen_end
    refute_includes TAPE, '/\$ $/'
    assert_includes TAPE, 'Wait+Screen@3m /(?m)^\$ *$/'
  end

  # Waits that never matched on a real recording: setup's "(s to skip, q to quit)" line wraps at the tape's width,
  # apt installs gh without asking, and vhs never matches a bare prompt with Wait+Line.
  def test_no_wait_is_for_text_that_wraps_or_never_appears
    waits = TAPE.lines.grep(/^Wait/)
    refute(waits.any? { |w| w.include?("q to quit") })
    refute(waits.any? { |w| w.include?("Do you want to continue") })
    refute(waits.any? { |w| w.start_with?("Wait+Line") && w.include?('^\$') })
    refute(waits.any? { |w| w.include?("check again") })
    assert_equal 1, waits.count { |w| w.include?(%q((?m)^\$ *$)) } # the end of `claude -p`
  end

  def test_the_session_is_read_without_colour_codes
    assert_includes SCRIPT[/^session\(\) \{.*?^\}/m], %q(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g')
  end

  def test_the_session_log_colour_does_not_hide_the_code
    log = "$ gh auth login\r\n! First copy your one-time code: \e[1;38mABCD-1234\e[0m\r\n"
    out, err, status = run_with_fake_machine(log, recorder_exit: 0)
    assert status.success?, err
    assert_includes out, "ABCD-1234"
  end

  # A fake docker: the machine's session log is a file, the recorder runs until killed, or (with `recorder_exit`)
  # until the script has read the session once, so nothing waits for time to pass. The script's own wait between
  # two looks at the session (2 s) is a `sleep` of the fake machine's PATH, which waits a tenth of that.
  def run_with_fake_machine(session, recorder_exit: nil)
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "session.log"), session)
      docker = File.join(dir, "docker")
      File.write(docker, <<~SH)
        #!/bin/sh
        case $1 in
          info|build|create|cp|rm|run) exit 0 ;;
          kill) touch "$FAKE/killed"; exit 0 ;;
          start) #{recorder_exit ? "while [ ! -f \"$FAKE/read\" ]; do sleep 0.02; done; exit #{recorder_exit}" : 'while [ ! -f "$FAKE/killed" ]; do sleep 0.1; done; exit 137'} ;;
          exec) case $* in *"cat /tmp/session.log"*) touch "$FAKE/read"; cat "$FAKE/session.log"; exit 0 ;; esac; exit 1 ;;
        esac
      SH
      File.chmod(0o755, docker)
      File.write(File.join(dir, "sleep"), "#!/bin/sh\nexec '#{ENV['PATH'].split(File::PATH_SEPARATOR).map { |directory| File.join(directory, 'sleep') }.find { |file| File.executable?(file) }}' 0.1\n", perm: 0o755)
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

  def test_the_mp4_gets_its_index_in_front_and_the_gif_is_made_light_by_make_gif
    refute_includes TAPE, "Output out.gif" # vhs's own gif is the full-size one
    assert_includes SCRIPT, "-c copy -movflags +faststart"
    assert_includes SCRIPT, "sh /vhs/make-gif"
  end

  def test_make_gif_makes_a_small_gif_with_short_still_stretches
    skip "no ffmpeg" unless system("ffmpeg -version >/dev/null 2>&1")
    Dir.mktmpdir do |dir|
      mp4 = File.join(dir, "in.mp4")
      # 3 s that change, 10 s of black, 2 s that change: 1200x720 at 25 fps, as the recording is
      ok = system("ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=1200x720:rate=25:duration=3",
                  "-f", "lavfi", "-i", "color=c=black:size=1200x720:rate=25:duration=10",
                  "-f", "lavfi", "-i", "testsrc2=size=1200x720:rate=25:duration=2",
                  "-filter_complex", "[0][1][2]concat=n=3:v=1:a=0,format=yuv420p", "-c:v", "libx264", "-preset", "ultrafast", mp4) # the same pictures, made fast
      assert ok
      gif = File.join(dir, "out.gif")
      assert system("sh", File.join(ROOT, "sandbox/make-gif"), mp4, gif)
      probe, = Open3.capture2("ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
                              "-show_entries", "stream=width,height,nb_read_frames", "-of", "csv=p=0", gif)
      width, height, frames = probe.strip.split(",").map(&:to_i)
      assert_equal [ 800, 480 ], [ width, height ]
      assert_operator frames, :<, 75 # 125 frames in the mp4 per 5 s of change; 10 fps and the still 10 s kept to 2
      duration, = Open3.capture2("ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", gif)
      assert_in_delta 7.0, duration.to_f, 0.6 # 3 + 2 (the 10 s still stretch) + 2
    end
  end
end
