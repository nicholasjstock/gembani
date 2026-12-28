---
description: Makes the setup video on a fresh Docker machine, asking the operator through request_operator for each sign-in. Changes no code.
starts_from: base
requires:
  recorded: true
---
Your task is to make the setup video, not to change code. Commit nothing.

Run `script/record-setup` on this machine, from gembani's checkout within this job's worktree. A job spans several
repositories, so the script is not at the worktree's top: find the directory that holds both `script/record-setup` and
`bin/gembani`, and run it from there. It needs only Docker (it runs vhs in its own Docker image). First check
`docker info`. If it fails, say so plainly, write result.json with `recorded` false and that reason, and stop: do not
try to install anything.

Run it as `RECORD_SETUP_NO_TTY=1 script/record-setup --out recording` from gembani's checkout, in the background, with its output going to a
file, and read that file as it goes (the build takes a while). RECORD_SETUP_NO_TTY=1 makes the script ask for the Claude
code by file, never from a terminal. Every sign-in is a line starting `>>> WAITING FOR YOUR APPROVAL`; when one
appears, call `request_operator` once, with exactly what the person must do, and wait for its answer:

- **GitHub**: open https://github.com/login/device and enter the code the script printed. Quote the code.
  A device code shown to be approved is not a secret.
- **Factory**: open the link the script printed and approve the code shown. Quote both.
- **Claude**: open the link the script printed and sign in. The page gives a code. The person must write it into the
  throwaway machine themselves, with this command typed where they can enter it, the code going in on its input:
  `docker exec -i <container> sh -c 'umask 077; cat > /tmp/claude-login.code'`, with the container's real name
  (the script prints the command; copy it). Ask them to answer when it is done.

Never ask the person to send a password, a token or the Claude sign-in code back through the answer, and never write
any of them down yourself. In each request, say that the approval times out after 10 minutes, and that the script then
stops. If the answer is a decline, or the script says nobody approved in time, stop and say so.

When the script has written `recording/gembani-setup.mp4` and `.gif` (under gembani's checkout), copy them to `out/out.mp4` and `out/out.gif` in
this job's own out/ directory that the brief names (not one inside gembani's checkout), so they are the run's result files, and say where in your last message.
Write result.json with `recorded` true and the two paths. If the script fails, put its last lines in your message and
write `recorded` false.
