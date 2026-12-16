# The recording of gembani setup (script/record-setup fills in the @...@ words and runs it).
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

Type "gembani setup @FACTORY@ --no-browser"
Sleep 500ms
Enter
Wait+Screen@60s /It expires in/
Sleep 5s
# approval: a dry run ends here
# Not recorded while the person approves, so the video does not depend on how long they take.
Hide
Wait+Screen@@WAIT@ /use Factory from Claude now|Setup is not finished/
Show
Sleep 6s

Type "gembani status"
Sleep 500ms
Enter
Wait+Screen@60s /This machine can:/
Sleep 8s
