# The recording of a whole first start, as a new person does it: the install line, then `gembani setup`, on a machine
# with neither gh nor Claude Code. Setup says what is missing and prints the command; the tape types that command, and
# runs setup again. Everything else is setup asking and the person answering.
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

# Setup: the whole list first, then the first thing missing is gh. It says the command and waits; a single terminal
# cannot run it beside setup, so the person quits, installs it, and runs setup again.
Type "gembani setup @FACTORY@@NOCLAUDE@"
Sleep 500ms
Enter
Wait+Screen@60s /q to quit/
Sleep 8s
Type "q"
Sleep 500ms
Enter
Wait+Screen@30s /Stopped/
Sleep 3s
Type "sudo apt install gh"
Sleep 500ms
Enter
Wait+Screen@120s /Do you want to continue/
Sleep 2s
Type "y"
Sleep 500ms
Enter
Wait+Line@5m /^\$\s*$/
Sleep 2s

# Again: gh is passed over, and setup offers to sign it in.
Hide
Type "clear"
Enter
Show
Type "gembani setup @FACTORY@@NOCLAUDE@"
Sleep 500ms
Enter
Wait+Screen@60s /Do this now \(`gh auth login`\)/
Sleep 3s
Enter
Wait+Screen@60s /What account do you want to log into/
Sleep 1s
Enter
Wait+Screen@60s /preferred protocol/
Sleep 1s
Enter
Wait+Screen@60s /Authenticate Git with your GitHub credentials/
Sleep 1s
Enter
Wait+Screen@60s /How would you like to authenticate/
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

# claude: Claude Code is the next thing missing (WITH_CLAUDE=0 leaves this out). The same: the command, quit, run it, again.
Wait+Screen@60s /q to quit/
Sleep 5s
Type "q"
Sleep 500ms
Enter
Wait+Screen@30s /Stopped/
Sleep 3s
Type "curl -fsSL https://claude.ai/install.sh | bash -s @CLAUDE_VERSION@"
Sleep 500ms
Enter
# The download is not shown; the command is.
Hide
Wait+Line@10m /^\$\s*$/
Type "claude-shim"
Enter
Sleep 1s
Type "clear"
Enter
Sleep 1s
Show
Type "gembani setup @FACTORY@@NOCLAUDE@"
Sleep 500ms
Enter
Wait+Screen@60s /Do this now \(`claude auth login`\)/
Sleep 3s
Enter
# The page's code is typed into the script's terminal, passed in by it and never shown here.
Wait+Screen@60s /Paste code here|sign-in failed/
Sleep 5s
Hide
Wait+Screen@@WAIT@ /Claude is signed in|sign-in failed/
Show
Sleep 3s
# end claude

# Factory: the person approves its code too.
Wait+Screen@60s /It expires in/
Sleep 5s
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
