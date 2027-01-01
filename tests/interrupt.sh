#!/usr/bin/env bash
# Ctrl-C at random moments of a restore, many times: nothing of the app and nothing of the work folder may stay.
#   interrupt.sh <program> [<rounds>]
# The real functions of the program with everything below a folder of its own, so the rounds run side by side and need no root. Made up: docker, whose
# database never answers, rclone, age. Bash can lose the EXIT trap of a shell that is hit just when a command starts. That is why the pauses are short here.
# Or it sends itself Ctrl-C for ever, if it is hit just when it begins to wait. The first three rounds play that: a Bash that keeps Ctrl-C blocked and never ends.
# A real one does not show it at every look (measured: 65 to 75 of 100 see it). So in the second round every third look misses it, in the third the first 30
set -euo pipefail
PROGRAM=$1
T=$(mktemp -d)
export T
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/miss"
# shellcheck disable=SC2016 # for the made-up programs
{
  printf '#!/bin/sh\ncase "$1 $2" in "container ls") [ ! -e "$ROOT/made" ] || echo "container demo_db demo" ;; "container rm") rm "$ROOT/made" ;; "compose create") touch "$ROOT/made" ;; exec*) exit 1 ;; esac\n' > "$T/bin/docker"
  printf '#!/bin/sh\n[ "$1" = copyto ] && cp "$ROOT/backup" "$3"\n' > "$T/bin/rclone"
  printf '#!/bin/sh\ncat > /dev/null\n[ -z "$STUCK" ] || [ ! -e "$ROOT/checked" ] || exec python3 "$T/stuck.py"\ntouch "$ROOT/checked"\ncat "$4"\n' > "$T/bin/age"
}
# shellcheck disable=SC2016
printf '#!/bin/sh\nfor last; do :; done\ncase "$*" in *SigBlk*) looks=$ROOT/looks-$(echo "$last" | tr -dc 0-9); echo >> "$looks"; n=$(wc -l < "$looks")\n  case $STUCK in third) [ $((n %% 3)) != 1 ] || exit 1 ;; first) [ "$n" -gt 30 ] || exit 1 ;; esac ;; esac\nexec /usr/bin/grep "$@"\n' > "$T/miss/grep"
chmod 755 "$T/bin/"* "$T/miss/grep"
{
  echo 'set -euo pipefail; shopt -s inherit_errexit nullglob; umask 077'
  # shellcheck disable=SC2016
  sed -n '/^VERSION=/,/^# ---------- start/p' "$PROGRAM" | sed -E 's#/(etc|var|run)/#$ROOT/\1/#g; s/^( +)sleep 1$/\1sleep 0.01/; s/^( +)sleep 3 /\1sleep 0.4 /'
  cat << 'END'
exec 3>&1 4<&0
MENU_LANG=en FACE="" R="" G="" Y="" B="" D="" N="" TTY=yes KEY=made-up-key
S3_URL=http://made-up S3_REGION=x S3_BUCKET=my-backups S3_FOLDER="" S3_KEY=made-up-key S3_SECRET=made-up-secret AGE_KEY=age1x
mkdir -p "$ETC" "$STORE" "$LOGS" "$ROOT/opt/demo" "$ROOT/new/app-backup"
: > "$APPS"
echo made-up > "$ROOT/opt/demo/file"
printf '[demo]\ncopy = %s\nstart = %s\ndb = demo_db\n' "$ROOT/opt/demo" "$ROOT/opt/demo" > "$ROOT/new/app-backup/app.conf"
printf 'container demo_db\nproject demo\ntables 1\n' > "$ROOT/new/app-backup/note.txt"
command tar -czf "$ROOT/backup" -C "$ROOT/new" app-backup -C / "${ROOT#/}/opt/demo"
rm -r "$ROOT/opt/demo" "$ROOT/new"
FILE=demo/demo_2026-01-01_00-00-00_server.tar.gz.age
echo - > "$RESULT"
name_app demo
open_run восстановление restore demo
echo BEGIN
attempt restore_app demo
close_run
echo "END $RC"
END
} > "$T/main.sh"
bash -n "$T/main.sh"
cat > "$T/stuck.py" << 'END'
import os, signal
signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGINT])
os.execvp("bash", ["bash", "-c", "while :; do :; done"])
END
cat > "$T/drive.py" << 'END'
import collections, os, pty, random, select, signal, sys, time
from concurrent.futures import ProcessPoolExecutor

T = os.environ["T"]


def one(number):
    root = "%s/%d" % (T, number)
    os.mkdir(root)
    stuck = number < 3
    wait = 0.5 if stuck else random.Random(number).random() * 0.8
    pid, screen = pty.fork()
    if pid == 0:
        signal.signal(signal.SIGINT, signal.SIG_DFL)  # also if the test runs in the background, where Bash ignores Ctrl-C
        os.execvpe("bash", ["bash", T + "/main.sh"], dict(os.environ, ROOT=root, STUCK=("always", "third", "first")[number] if stuck else "", TERM="dumb",
                                                                     PATH=(T + "/miss:" if stuck else "") + T + "/bin:" + os.environ["PATH"]))
    out, sent, presses, end = b"", None, 0, time.time() + 60
    while time.time() < end:
        if select.select([screen], [], [], 0.001)[0]:
            try:
                out += os.read(screen, 65536)
            except OSError:  # it has ended
                break
        if sent is None and (b"unpack the folders" if stuck else b"BEGIN") in out:
            sent = time.time() + wait
        if sent and time.time() >= sent:
            os.write(screen, b"\003")
            sent, presses = time.time() + (30 if stuck else 5), presses + 1  # Bash can lose one. Then nothing happens, and one presses it again
    else:
        os.kill(pid, 9)
    os.waitpid(pid, 0)
    text = out.decode(errors="replace")
    left = [name for name in ("made", "opt/demo/file", "var/backups/app-backup/work") if os.path.exists(root + "/" + name)]  # an empty folder is not in the way
    if left:
        return "LEFT BEHIND: " + ", ".join(left), text
    if stuck and presses > 1:
        return "ONE Ctrl-C WAS NOT ENOUGH", text
    if "END " not in text and "download from S3" not in text:
        return "good, before the first step: the program just ends", ""
    if "END " not in text or "END 0" in text:
        return "WRONG END", text
    if "unpack the folders" in text and "All removed. Restore can be repeated." not in text:
        return "NOT SAID", text
    return ("good, a Bash that is stuck, at: " if stuck else "good, at: ") + text.split("FAILED demo, step: ")[1].split(",")[0] + (", pressed %d times" % presses if presses > 1 else ""), ""


count, shown = collections.Counter(), 0
with ProcessPoolExecutor(2 * os.cpu_count()) as pool:
    for word, text in pool.map(one, range(int(sys.argv[1]))):
        count[word] += 1
        if text and shown < 2:
            shown += 1
            print("---- " + word + "\n" + text[-900:])
for word, number in sorted(count.items()):
    print("%5d  %s" % (number, word))
sys.exit(any(not word.startswith("good") for word in count))
END
python3 "$T/drive.py" "${2:-500}"
