# The recording of a whole first start: install, GitHub, Claude, gembani setup, status, Claude using Factory.
# script/record-setup fills in the @...@ words and runs it, and drops the marked parts it does not want.
Output out.mp4
Output out.gif

Set Shell bash
Set FontSize 18
Set Width 1200
Set Height 720
Set Padding 20
Set Framerate 24
Set TypingSpeed 60ms

# Off camera: a shell on the fresh machine, kept in a log so the script can read the code.
Hide
Type "exec docker exec -it -e TERM=xterm-256color @MACHINE@ script -qfc 'bash --norc' /tmp/session.log"
Enter
Sleep 2s
Type "PS1='$ '; clear"
Enter
Sleep 1s
Show

Sleep 1s
Type "curl -fsSL @FACTORY@/client/install.sh | sh"
Sleep 500ms
Enter
Wait+Screen@90s /Next: gembani setup/
Sleep 2s

# The check on a bare machine: everything not yet done, each with its fix, before any sign-in.
Type "gembani check"
Sleep 500ms
Enter
Wait+Screen@60s /things? to fix/
Sleep 8s

# GitHub: a one-time code the person approves in their browser (device flow).
Type "gh auth login --web --hostname github.com --git-protocol https"
Sleep 500ms
Enter
Wait+Screen@60s /Authenticate Git with your GitHub credentials/
Sleep 1s
Enter
Wait+Screen@60s /one-time code/
Sleep 5s
# approval: a dry run ends here, at the first code
Enter
# Not recorded while the person approves, so the video does not depend on how long they take.
Hide
Wait+Screen@@WAIT@ /Logged in as|failed|expired/
Show
Sleep 3s
Type "gh auth setup-git"
Sleep 500ms
Enter
Sleep 2s
Type "gh auth status"
Sleep 500ms
Enter
Sleep 4s

# claude: Claude's own sign-in (WITH_CLAUDE=0 leaves this out). The code the page gives is typed into the
# script's terminal, passed in by it and never shown here.
Type "claude-login"
Sleep 500ms
Enter
Wait+Screen@60s /Paste code here|sign-in failed/
Sleep 5s
Hide
Wait+Screen@@WAIT@ /Claude is signed in|sign-in failed/
Show
Sleep 3s
# end claude

Type "gembani setup @FACTORY@ --no-browser"
Sleep 500ms
Enter
Wait+Screen@60s /It expires in/
Sleep 5s
# Factory: the person approves its code too.
Hide
Wait+Screen@@WAIT@ /use Factory from Claude now|Setup is not finished/
Show
Sleep 6s

Type "gembani status"
Sleep 500ms
Enter
Wait+Screen@60s /This machine can:/
Sleep 8s

# claude: one short real use of Claude with Factory on this machine.
Type "claude -p 'Using the gembani MCP, name the Factory projects you can see, one short line.' --allowedTools 'mcp__gembani'"
Sleep 500ms
Enter
Wait+Line@3m /^\$\s*$/
Sleep 8s
# end claude

# Once more at the end: all ready.
Type "gembani check"
Sleep 500ms
Enter
Wait+Screen@60s /Everything this machine needs is ready|things? to fix/
Sleep 8s
