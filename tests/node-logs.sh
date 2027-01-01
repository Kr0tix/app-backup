#!/usr/bin/env bash
# Tests page 3 and "app-backup logs" on a made-up node: real logrotate, systemd, age and rclone; "rclone serve s3" plays S3.
# The program before is the real log-upload.sh (older/log-upload-740c1c5.sh), and what the operator pastes comes from tests/blocks.
# ONLY for the throwaway machine of GitHub Actions: it writes into /etc, /usr/local, /var/lib and /var/log.
# shellcheck disable=SC2016,SC2034,SC2317 # code for the stand-ins; variables and tests are used by name, see "eval" and the end of the file
set -euo pipefail
export LC_ALL=C.UTF-8 # expect waits for Russian texts too

if [ "${GITHUB_ACTIONS:-}" != true ] || [ "$EUID" != 0 ]; then
  echo "Only for GitHub Actions, as root."
  exit 1
fi

HERE=$(cd "$(dirname "$0")" && pwd)
PLACE=/usr/local/sbin/app-backup
SCRIPT=$PLACE                  # what menu() and window() start
OLD=/usr/local/sbin/log-upload # the program before
OUT=/tmp/app-backup-test       # results, read by the workflow
STATE=/root/app-backup-test    # keys and notes of the test
SCREEN=$OUT/screen.txt         # what the operator has seen last
S3=/srv/test-s3
FOLDER=$S3/test-bucket/node-a  # the folder of this node in "S3"
STORE=/var/backups/app-backup
LOGS=/var/log/app-backup       # the log of the program
UNIT=/etc/systemd/system/app-backup
UNITS=/etc/systemd/system/log-upload
CONF=/etc/log-upload/settings.conf
XRAY=/var/log/remnanode
LOG=$XRAY/access.log
RULE=/etc/logrotate.d/na-node-logs
DAY0=$(($(date +%s) - 9 * 86400)) # the made-up logs are from the last days
TOKEN=unused                      # for start_https
SECRETS="AGE-SECRET-KEY-1[0-9A-Z]|test-key|test-secret|wrong-secret" # in no part of the log, on no screen, in no argument
NOT_FOR_CHAT="test-bucket|node-[ab]\b|test-region|127\.0\.0\.1:9000|made-up-client|$(hostname -s)"

# ---------- helpers ----------

# those of the main tests: menu, windows, the look into the log of the program, the made-up GitHub
eval "$(sed -n -e '/^# -* helpers/,/^# -* tests/p' -e '/^as_root()/p' -e '/^start_https()/,/^}/p' -e '/^language()/p' -e '/^page()/p' \
  -e '/^# -* in a terminal with colours/,/^T1()/{/^T1()/d;p}' "$HERE/run.sh")"

NODE_S3=("S3 address" http://127.0.0.1:9000 "S3 region" test-region "S3 bucket" test-bucket "Folder of this node" node-a "S3 access key" test-key "S3 secret key" test-secret)

fails() { # <command>: it has to fail. Not in an "if": there Bash would go on after an error inside of it
  local code
  set +e
  (set -e; "$@")
  code=$?
  set -e
  if [ "$code" = 0 ]; then echo "TEST: should have failed: $*"; return 1; fi
}
note() { echo "   $*" | tee -a "$OUT/summary.txt"; }

node() { # <item of page 3> [<wait for> <type> ...]: opens page 3, chooses this, and leaves the menu from the main page. No secret may be on the screen, whatever was typed
  menu "Choose: " 3 "Choose: " "$@" "Choose: " 0
  no_secret_in "$SCREEN.raw"
}
no_secret_in() { if grep -aoE -- "$SECRETS|made-up-client" "$1"; then echo "TEST: found in $1"; return 1; fi; }
node_rows() { awk '/^Node logs  v/ { hit = 1; next } /^$/ { hit = 0 } hit' "$SCREEN"; } # of page 3
row_is() { node_rows | grep -xE "$1 +$2" || { node_rows; echo "TEST: no such row: $*"; return 1; }; } # <name> <pattern>
main_row() { page "$1" | grep -xE "Node logs +$2" || { page "$1"; echo "TEST: no such row: $*"; return 1; }; } # <number of the page> <pattern>

run_now() { # what the timer starts, by hand; sets CODE
  CODE=0
  "$PLACE" logs > "$SCREEN" 2>&1 < /dev/null || CODE=$?
  cat "$SCREEN"
  no_secret_in "$SCREEN"
}
run_service() { # as the timer does it; sets CODE
  CODE=0
  systemctl reset-failed log-upload.service 2> /dev/null || true # systemd allows only 5 starts in 10 seconds, the timer makes one an hour
  systemctl start log-upload.service || CODE=$?
}
day_file() { find "$LOGS" -name '*_node-logs.log' | sort | tail -n 1; }
last_run() { awk '/  upload of node logs$/ { text = "" } { text = text $0 "\n" } END { printf "%s", text }' "$(day_file)"; } # what the file of the day has of the newest run
clock() { date -d "@$1" '+%d.%m.%Y %H:%M'; } # <time>: as the program shows it
good() { # <new parts> [<time of the newest one>]: the run that has just ended, by its code and in the file of the day; on the screen too if it was run_now
  local text="OK Node logs: new parts $1, newest in S3: "
  [ $# = 1 ] || text+="$(clock "$2") · "
  [ "$CODE" = 0 ]
  last_run | grep -F "  $text"
  [ "$(last_run | tail -n 1)" = OK ]
}
bad() { # <step> [<another text>]: the last run has failed there, and its file of the day says so
  [ "$CODE" != 0 ]
  last_run | grep -E "^[0-9:]{8}  FAILED Node logs, step: $1, exit code [0-9]+$"
  [ "$(last_run | tail -n 1)" = "FAILED -" ]
  if last_run | grep -E '  OK Node logs|^OK$'; then return 1; fi
  [ $# = 1 ] || last_run | grep -F -- "$2"
}
cut_off() { # <step>: it was killed there. Nothing after the step, so no OK either
  last_run | grep -F "  Node logs: $1"
  if last_run | grep -E '  OK Node logs|^OK$'; then return 1; fi
}

far_away() { # the timer is on in many tests and must not start a run in the middle of one
  mkdir -p /run/systemd/system/log-upload.timer.d
  printf '[Timer]\nOnCalendar=\nOnCalendar=2035-01-01 00:00:00\n' > /run/systemd/system/log-upload.timer.d/test.conf
  systemctl daemon-reload
}
timer_is_on() { # and without the line above it starts at minute 20
  [ "$(systemctl is-active log-upload.timer) $(systemctl is-enabled log-upload.timer)" = "active enabled" ]
  rm -r /run/systemd/system/log-upload.timer.d
  systemctl daemon-reload
  [[ $(systemctl show log-upload.timer -p NextElapseUSecRealtime) == *:20:00* ]]
  far_away
}

start_s3() { # [--read-only]: its log names every request
  setsid rclone serve s3 "$@" -vv --dir-cache-time 1s --addr 127.0.0.1:9000 --auth-key test-key,test-secret "$S3" >> "$OUT/s3.log" 2>&1 &
  wait_for curl -s -o /dev/null http://127.0.0.1:9000/
}
stop_s3() { pkill -CONT -f 'rclone serve s3' || true; pkill -f 'rclone serve s3' || true; sleep 1; }

fresh() { # an empty log folder, no rule, nothing in S3. Settings and timer stay
  flock -w 120 /run/log-upload.lock true
  rm -rf "$XRAY" "$RULE" /var/lib/log-upload/* "$FOLDER"
  mkdir -p "$XRAY" "$FOLDER"
  sleep 1.1 # the test S3 remembers its folders for a second
  : > "$OUT/s3.log"
}

lines() { # <first> <last>: numbered lines like those of Xray; 192.0.2.1 is an address for documentation
  seq "$1" "$2" | awk '{ printf "%09d 2026/01/01 00:00:00 from 192.0.2.1:50000 accepted tcp:example.com:443 [made-up -> direct] email: made-up-client\n", $1 }'
}
big_log() { lines 1 $(($1 * 9000)) > "$LOG"; } # <MB>: about 120 bytes per line
day() { echo $((DAY0 + $1 * 86400)); }         # <number>: the time of the made-up log of this day. Days 0 to 2 are 7 days ago or more
finished() { # <number> [<time>]: a log of 1000 lines that the rotation has finished: number 1 has the lines 1 to 1000, and so on
  local file
  file=$XRAY/access.log-20260101-$(printf %06d "$1").gz
  lines $(($1 * 1000 - 999)) $(($1 * 1000)) | gzip > "$file"
  touch -d "@${2:-$(($(day 3) + $1 * 60))}" "$file"
}
name_of() { echo "access.log-$(date -u -d "@$1" +%Y%m%d-%H%M%S).gz.age"; } # <time>
stored() { find "$FOLDER" -name '*.gz.age' -printf '%f\n' | sort; }
opened_log() { age -d -i "$STATE/key.txt" "$FOLDER/$1" | gzip -dc; } # <file in S3>
numbers() { local file; for file in $(stored); do opened_log "$file"; done | cut -d ' ' -f 1; }
writes() { grep -c 'CREATE OBJECT.*access\.log.*\.gz\.age' "$OUT/s3.log" || true; } # how often a log was sent to S3, not only what lies there
s3_has_exactly() { # <last number> <files>: every line once, and every file was sent only once
  diff <(numbers | sort) <(seq -f '%09.0f' 1 "$1") > "$OUT/diff.txt" || { head -n 5 "$OUT/diff.txt"; return 1; }
  [ "$(stored | wc -l)" = "$2" ]
  [ "$(writes)" = "$2" ]
}

numbered_rule() { # the original rule of node-accelerator
  printf '%s\n' "/var/log/nginx/*.log $XRAY/*.log {" "    su root root" "    daily" "    rotate 4" "    maxsize 200M" "    missingok" \
    "    notifempty" "    compress" "    delaycompress" "    copytruncate" "    }" > "$RULE"
}
dated_rule() { # the second rule on the nodes
  printf '%s\n' "$XRAY/*.log {" "    su root root" "    daily" "    rotate 7" "    maxsize 200M" "    missingok" "    notifempty" \
    "    compress" "    dateext" "    dateformat -%Y%m%d-%H%M%S" "    copytruncate" "    }" > "$RULE"
}
rotate() { logrotate -f -s "$STATE/system.state" "$RULE"; } # what the timer of the node does

hold_age() { # the next encryption waits until go_on: so things can happen exactly there
  touch "$STATE/hold"
  printf '%s\n' '#!/bin/sh' "while [ -e $STATE/hold ]; do sleep 0.05; done" 'exec /usr/bin/age "$@"' > /usr/local/bin/age
  chmod 755 /usr/local/bin/age
}
go_on() { rm -f "$STATE/hold"; }
end_hold() { rm -f "$STATE/hold" /usr/local/bin/age; }

snapshot() { # all that page 3 or a run could change
  { find /etc /usr/local /var/lib/log-upload /var/spool/cron /root "$XRAY" -path "$STATE" -prune -o -printf '%p %s %T@ %m\n' 2> /dev/null || true; } | sort
}
unchanged() { snapshot | diff "$STATE/before" -; }

start_line() { # what systemd has loaded
  systemctl show -p ExecStart --value log-upload.service | sed -E 's/.*argv\[\]=([^;]*) ;.*/\1/'
}
old_program() { # the upload as the node has it today: the real program of 740c1c5, set up by its own questions
  cat "$HERE/older/log-upload-740c1c5.sh" > /root/log-upload.sh
  [ "$(sha256sum < /root/log-upload.sh | cut -c1-8)" = 30ae2f99 ]
  echo "exec bash /root/log-upload.sh en" > /root/start.sh
  SCRIPT=/root/start.sh menu "Folder with the Xray logs" "" "${NODE_S3[@]}" "Public age key" "$(cat "$STATE/public")"
  screen_has "Saved, test file written to S3. Timer on: every hour at minute 20."
  [ "$(start_line)" = "$OLD" ]
  rm /root/log-upload.sh /root/start.sh
}
no_node_service() { # as if page 3 had never been used, and log-upload had never been there
  systemctl disable -q --now log-upload.timer 2> /dev/null || true
  systemctl stop log-upload.service 2> /dev/null || true
  rm -rf "$UNITS.timer" "$UNITS.service" "$UNITS.service.d" /etc/log-upload /var/lib/log-upload "$OLD"
  systemctl daemon-reload
  systemctl reset-failed log-upload.service 2> /dev/null || true
}

# ---------- tests ----------

X1() { # first start; then every state in which page 3 and the hourly run have to stop: nothing may be changed
  local file rule
  english
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  [ ! -e "$XRAY" ]
  menu "Choose: " 3 "Choose: " 0
  screen_has "OK tools: installed"
  main_row 1 "no node on this server"
  screen_has "There is no node on this server: neither a container remnanode nor /var/log/remnanode/access.log."
  age-keygen -o "$STATE/key.txt"
  age-keygen -y "$STATE/key.txt" > "$STATE/public"
  age-keygen -o "$STATE/other.txt"
  mkdir -p "$S3/test-bucket"
  start_s3

  stops() { # <text>: with 1 and 4 on page 3, and in the hourly run
    local item
    snapshot > "$STATE/before"
    for item in 1 4; do
      node "$item"
      main_row 1 "upload by app-backup not set up, choose 3"
      row_is Upload "by app-backup not set up"
      screen_has "$1"
      screen_lacks "S3 address"
      unchanged
    done
    run_now
    screen_has "$1"
    bad "look at the node" "$1"
    rm -r /etc/log-upload /var/lib/log-upload # empty folders of the run
  }

  # a node whose container does not write its log here
  tar -cf - --files-from /dev/null | docker import - made-up-node
  docker container create --name remnanode made-up-node /none
  stops "There is no access.log in $XRAY. First check whether the node container has this folder mounted, only then the log setting in the panel profile"
  node 0
  row_is File "no access.log in $XRAY"
  mkdir "$XRAY"
  stops "There is no access.log in $XRAY."
  lines 1 10 > "$XRAY/rclone.log"
  stops "There is no access.log in $XRAY."
  language ru
  menu "Выбери: " 3 "Выбери: " 1 "Выбери: " 0
  screen_has "Нет файла access.log в $XRAY. Сначала проверь, видит ли контейнер ноды эту папку, и только потом включай лог в профиле панели"
  english
  docker container rm remnanode
  docker image rm made-up-node

  # the nodes with the upload by rclone of before: as a file in cron.d, in the table of root, as an hourly script
  lines 1 1000 > "$LOG"
  mkdir -p /var/spool/cron/crontabs
  for file in /etc/cron.d/earlier-upload /var/spool/cron/crontabs/root /etc/cron.hourly/old-upload; do
    printf '%s\n' 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
      "20 * * * * root flock -n /run/old.lock timeout 50m rclone --config /root/none.conf copy $XRAY"' crypt:made-up/$(date +\%Y/\%m) --include "access.log-*.gz" --min-age 5m --immutable' > "$file"
    stops "An earlier rclone job uploads this folder already: $file. With both, every log would be stored twice. Nothing was changed."
    rm "$file"
  done

  # a rule that would let Xray write into the renamed file. copytruncate of other blocks in the same file, or behind a "#", does not count
  for rule in alone between hidden; do
    numbered_rule
    sed -i /copytruncate/d "$RULE"
    [ "$rule" = alone ] || {
      { printf '%s\n' '/var/log/other-a.log {' '    copytruncate' '}'; cat "$RULE"; printf '%s\n' '/var/log/other-b.log {' '    copytruncate' '}'; } > "$STATE/rule"
      cp "$STATE/rule" "$RULE"
    }
    [ "$rule" != hidden ] || sed -i 's/^    compress/    #copytruncate\n&/' "$RULE"
    stops "The rule $RULE cuts this log without copytruncate"
  done
  rm "$RULE"
  [ ! -e "$UNITS.service" ]

  # nothing is set up, and somebody starts the hourly run by hand
  run_now
  bad "look at the node" "The upload is not set up yet: app-backup, 3."
  [ -s "$LOG" ]
  rm -r /etc/log-upload /var/lib/log-upload
}

X2() { # page 3 sets everything up, also after wrong answers. The settings of the backups and those of the logs never touch each other
  local before way
  fresh
  lines 1 1000 > "$LOG"
  menu "Choose: " 4 "Choose: " 1 "${SETTINGS[@]}" "Choose: " 6 "Choose: " 1 "Public age key" "$(age-keygen -y "$STATE/other.txt")" "Choose: " 0
  cp /etc/app-backup/settings.conf "$STATE/backups.conf"

  # a bucket with a wrong name and no folder; then a bucket that is not there; then a wrong secret: nothing is saved
  node 4 "S3 address" http://127.0.0.1:9000 "S3 region" test-region "S3 bucket" "Wrong Bucket" "Folder of this node" "" "S3 access key" test-key "S3 secret key" test-secret \
    "S3 address" "" "S3 region" "" "S3 bucket" no-such-bucket "Folder of this node" node-a "S3 access key" "" "S3 secret key" ""
  row_is "Where to" "not set yet, choose 2"
  row_is Encryption "no key yet, choose 3"
  row_is "S3 and key" "its own, not those of the backups \(items 4 and 6\)"
  row_is Cut "while the upload is on: once a day, or from 50 MB"
  screen_has "S3 for the logs of the node. The settings of the backups (item 4) stay as they are."
  screen_has "NOT saved, please correct: bucket, folder. Ctrl-C = stop."
  screen_has "NOT saved. The settings of before still count."
  screen_lacks "Public age key"
  [ ! -e "$CONF" ]
  node 2 "${NODE_S3[@]:0:10}" "S3 secret key" wrong-secret
  screen_has "NOT saved. The settings of before still count."
  [ ! -e "$CONF" ]
  [ ! -e "$UNITS.timer" ]

  # 4 asks for what is missing, makes one run and switches the upload on. The private key at the question for the public one is refused and forgotten
  node 4 "${NODE_S3[@]}" "Public age key" "$(grep AGE-SECRET-KEY "$STATE/key.txt")" "Public age key" "$(cat "$STATE/key.txt")" "Public age key" "$(cat "$STATE/public")"
  [ "$(grep -cxF "NOT saved: this is not a public age key. It begins with age1. Ctrl-C = stop." "$SCREEN")" = 2 ]
  screen_has "S3 answers. Wrote and read a file in test-bucket/node-a"
  screen_has "OK Node logs: new parts 0, newest in S3: none yet"
  screen_has "The upload is on: every hour, at minute 20."
  main_row 2 "upload on · none yet"
  timer_is_on
  [ "$(start_line)" = "$PLACE logs" ]
  [ "$(systemctl show log-upload.service -p TimeoutStartUSec)" = "TimeoutStartUSec=50min" ]
  [ "$(stat -c '%a %U' /etc/log-upload /var/lib/log-upload "$CONF" /etc/log-upload/logrotate.conf "$UNITS.service" "$UNITS.timer" | sort | uniq -c | tr -s ' ' | paste -sd ,)" = " 2 600 root, 2 644 root, 2 700 root" ]
  grep -qx S3_FOLDER=node-a "$CONF"
  grep -qxF "AGE_KEY=$(cat "$STATE/public")" "$CONF"
  if grep -E 'AGE-SECRET|created|S3_FOLDER=backups' "$CONF"; then return 1; fi
  cmp /etc/app-backup/settings.conf "$STATE/backups.conf"
  node 0
  row_is Upload "on, every hour"
  row_is "Where to" "S3 · 127\.0\.0\.1:9000 · test-bucket/node-a"
  row_is Encryption "on, age1.{4}\.\.\..{4}"
  row_is Cut "once a day, or from 50 MB"
  row_is "Kept on the node" "7 days, and until S3 has it"

  # every change on page 3 leaves the settings of the backups alone, byte for byte, and the other way round
  cp "$CONF" "$STATE/logs.conf"
  node 2 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder of this node" node-b "S3 access key" "" "S3 secret key" "" \
    "Choose: " 3 "Choose: " 3 "Public age key" "$(age-keygen -y "$STATE/other.txt")"
  screen_has "Backups and logs of before open only with the earlier private key. Do not throw it away."
  grep -qx S3_FOLDER=node-b "$CONF"
  if grep -F "$(cat "$STATE/public")" "$CONF"; then return 1; fi
  cmp /etc/app-backup/settings.conf "$STATE/backups.conf"
  node 2 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder of this node" node-a "S3 access key" "" "S3 secret key" "" \
    "Choose: " 3 "Choose: " 3 "Public age key" "$(cat "$STATE/public")" "Choose: " 3 "Choose: " 1
  cmp /etc/app-backup/settings.conf "$STATE/backups.conf"
  cmp "$CONF" "$STATE/logs.conf"
  menu "Choose: " 4 "Choose: " 1 "S3 address" "" "S3 region" other-region "S3 bucket" "" "Folder in" other-backups "S3 access key" "" "S3 secret key" "" \
    "Choose: " 6 "Choose: " 1 "Public age key" "$(cat "$STATE/public")" "Choose: " 6 "Choose: " 2 "Выбери: " 3 "Выбери: " 0 "Выбери: " 6 "Выбери: " 2 "Choose: " 0
  grep -qx S3_FOLDER=other-backups /etc/app-backup/settings.conf
  cmp "$CONF" "$STATE/logs.conf"

  # Ctrl-C at a hidden question: nothing is saved
  menu "Choose: " 3 "Choose: " 2 "S3 address" http://127.0.0.1:1 "S3 region" "" "S3 bucket" "" "Folder of this node" "" "S3 access key" "" "S3 secret key" CTRL-C || true
  screen_lacks "TEST:"
  cmp "$CONF" "$STATE/logs.conf"

  # no secret in the arguments of any program, while the page and the hourly run send a log
  for way in "" logs; do
    finished "$((${#way} + 1))"
    echo "exec strace -f -qq -s 9999 -e trace=execve -o $OUT/execve.txt bash $PLACE $way" > /root/traced.sh
    if [ -z "$way" ]; then SCRIPT=/root/traced.sh node 1; else bash /root/traced.sh; fi
    grep 'execve.*copyto' "$OUT/execve.txt" > /dev/null
    no_secret_in "$OUT/execve.txt"
  done
  rm "$OUT/execve.txt" /root/traced.sh
  [ "$(stored | wc -l)" = 2 ]

  # 4 switches the upload off, and on again without a question. 1 only makes a run
  node 4
  screen_has "The upload is off. Nothing cuts the log of this node now, it grows."
  main_row 2 "upload off, choose 3"
  [ "$(systemctl is-active log-upload.timer || true) $(systemctl is-enabled log-upload.timer || true)" = "inactive disabled" ]
  node 1
  screen_has "OK Node logs: new parts 0"
  row_is Upload off
  row_is "Kept on the node" "while the upload is on: 7 days, and until S3 has it"
  [ "$(systemctl is-active log-upload.timer || true)" = inactive ]
  numbered_rule
  node 4
  screen_lacks "S3 address"
  screen_has "The upload is on: every hour, at minute 20."
  row_is Cut "by the rule of the system $RULE"
  row_is "Kept on the node" "by the rule of the system $RULE"
  node 4
  grep -qx "The upload is off." "$SCREEN" # the rule of the system goes on
  rm "$RULE"
  node 4
  systemctl stop log-upload.timer

  # page 7 has one line for the hourly runs of a day, and every run stands in it
  [ "$(find "$LOGS" -name '*_node-logs.log' | wc -l)" = 1 ]
  menu "Choose: " 7 "Number: " "$(find "$LOGS" -name '*.log' ! -name '*.full.log' -printf '%T@ %f\n' | sort -rn | grep -n _node-logs | cut -d: -f1)" "0 = back: " 0 "Choose: " 0
  grep -E '^ +[0-9]+  [0-9.]{10} [0-9:]{8}  upload of node logs +OK$' "$SCREEN"
  [ "$(grep -c '  upload of node logs$' "$SCREEN")" -ge 6 ]
  before=$(find "$LOGS" -name '*_node-logs.log' -printf '%f\n')
  # 14 days of them stay, and they do not count among the 100 runs
  for way in $(seq 1 20); do
    for file in log full.log; do cp "$LOGS/$before" "$LOGS/$(date -d "$way days ago" +%Y-%m-%d)_node-logs.$file"; done
  done
  run_now
  good 0
  [ "$(find "$LOGS" -name '*_node-logs.log' | wc -l) $(find "$LOGS" -name '*_node-logs.full.log' | wc -l)" = "14 14" ]
  [ -e "$LOGS/$(date -d "13 days ago" +%Y-%m-%d)_node-logs.log" ]
  for way in $(seq 1 20); do rm -f "$LOGS/$(date -d "$way days ago" +%Y-%m-%d)_node-logs."*; done
}

check_order() { # <files in their order>: sets LAST, LOST and DOUBLE from the numbers
  read -r LAST LOST DOUBLE <<< "$(cat "$@" | cut -d ' ' -f 1 | awk '
    $1 + 0 <= last { double++; next } { lost += $1 - last - 1; last = $1 + 0 } END { print last, lost + 0, double + 0 }')"
}

X3() { # a big log is cut at once; a writer that plays Xray never notices
  local writer sum inode file
  fresh
  python3 "$STATE/writer.py" "$LOG" 210 1000 &
  writer=$!
  wait_for test -e "$STATE/writing"
  kill -STOP "$writer"
  sum=$(sha256sum < "$LOG")
  inode=$(stat -c %i "$LOG")
  [ "$(stat -c %s "$LOG")" -gt $((210 << 20)) ]
  run_now
  good 1
  file=$(stored)
  [ "$(wc -l <<< "$file")" = 1 ]
  [ "$(opened_log "$file" | sha256sum)" = "$sum" ]
  [ "$(find "$XRAY" -name 'access.log-*' | wc -l)" = 1 ]
  [ "$(find "$XRAY" -name 'access.log-*.gz' | wc -l)" = 1 ]
  [ ! -e /var/lib/log-upload/upload.tmp ]
  kill -CONT "$writer"
  sleep 2
  kill "$writer"
  [ "$(stat -c %i "$LOG")" = "$inode" ]
  [ -s "$LOG" ]
  [ "$(tr -dc '\0' < "$LOG" | wc -c)" = 0 ]
  opened_log "$file" > "$STATE/archive"
  check_order "$STATE/archive" "$LOG"
  note "X3 writer paused during the rotation of 210 MB: $LAST lines, lost $LOST, double $DOUBLE"
  [ "$LOST $DOUBLE" = "0 0" ]

  # the same without a pause, with the size seen on the first node
  fresh
  rm "$STATE/writing"
  python3 "$STATE/writer.py" "$LOG" 302 1000 &
  writer=$!
  wait_for test -e "$STATE/writing"
  run_now
  good 1
  sleep 1
  kill "$writer"
  [ -s "$LOG" ]
  [ "$(tr -dc '\0' < "$LOG" | wc -c)" = 0 ]
  opened_log "$(stored)" > "$STATE/archive"
  # counted are the gaps between the line numbers. A line that was cut in its middle at the end of the copy would not be noticed
  check_order "$STATE/archive" "$LOG"
  note "X3 writer with 1000 lines a second during the rotation of 302 MB: $LAST lines, lost $LOST, double $DOUBLE"
  [ "$DOUBLE" = 0 ]
  [ "$LOST" -lt 30000 ] # half a minute would be a different problem
  rm "$STATE/archive"
}

X4() { # both real rules: every line once in S3, whatever the rule does with the files
  local i sum
  fresh
  numbered_rule
  sum=$(sha256sum "$RULE")
  for i in 1 2 3 4 5 6; do
    lines $((i * 1000 - 999)) $((i * 1000)) >> "$LOG"
    rotate
    run_now # the new .1 has just been copied: it waits, and .2.gz is the .1 of last time
    good 0
    screen_lacks "cut the log"
    s3_has_exactly $((i * 1000 - 1000)) $((i - 1))
    touch -d "@$(day "$i")" "$LOG.1" # as if this rotation had been on that day
    run_now
    good 1 "$(day "$i")"
    s3_has_exactly $((i * 1000)) "$i"
  done
  [ "$(find "$XRAY" -name 'access.log.*' -printf '%f\n' | sort | paste -sd ' ')" = "access.log.1 access.log.2.gz access.log.3.gz access.log.4.gz" ]
  [ "$(sha256sum "$RULE")" = "$sum" ]
  [ ! -e /var/lib/log-upload/logrotate.state ] # our own rotation has never run

  fresh
  dated_rule
  sum=$(sha256sum "$RULE")
  for i in 1 2 3 4 5 6; do
    lines $((i * 1000 - 999)) $((i * 1000)) >> "$LOG"
    touch -d "@$(day "$i")" "$LOG" # the last line of that day
    rotate
    run_now
    good 1 "$(day "$i")"
    s3_has_exactly $((i * 1000)) "$i"
    run_service
    good 0 "$(day "$i")"
    s3_has_exactly $((i * 1000)) "$i"
    sleep 1.1 # the rule uses the second in its names
  done
  [ "$(sha256sum "$RULE")" = "$sum" ]
  [ ! -e /var/lib/log-upload/logrotate.state ]

  # what is not a rule for this folder: then the program cuts the log itself
  sed -i 's/^/#/' "$RULE"
  run_now
  screen_has "cut the log"
  dated_rule
  sed -i "s|$XRAY/|$XRAY-other/|" "$RULE"
  run_now
  screen_has "cut the log"
  # the good block between others without copytruncate
  dated_rule
  { printf '%s\n' '/var/log/other-a.log {' '    daily' '}'; cat "$RULE"; printf '%s\n' '/var/log/other-b.log {' '    daily' '}'; } > "$STATE/rule"
  cp "$STATE/rule" "$RULE"
  run_now
  good 0
  screen_lacks "cut the log"
}

X5() { # the rule renames everything while a file is being encrypted
  local i runner
  fresh
  numbered_rule
  for i in 1 2 3; do
    lines $((i * 1000 - 999)) $((i * 1000)) >> "$LOG"
    rotate
    touch -d "@$(day "$i")" "$LOG.1"
  done
  hold_age
  "$PLACE" logs > "$SCREEN" 2>&1 < /dev/null &
  runner=$!
  wait_for screen_has "encrypt access.log.1"
  wait_for test -e /var/lib/log-upload/upload.tmp
  [ "$(stat -c '%a %U' /var/lib/log-upload/upload.tmp)" = "600 root" ]
  lines 3001 4000 >> "$LOG"
  rotate
  touch -d "@$(day 4)" "$LOG.1"
  go_on
  wait "$runner"
  end_hold
  cat "$SCREEN"
  run_now
  [ "$CODE" = 0 ]
  s3_has_exactly 4000 4
  for i in 1 2 3 4; do # name and content belong together
    [ "$(opened_log "$(name_of "$(day "$i")")" | sha256sum)" = "$(lines $((i * 1000 - 999)) $((i * 1000)) | sha256sum)" ]
  done
}

plain_copy() { find "$XRAY" -name 'access.log-*' ! -name '*.gz'; }
archives() { find "$XRAY" -name 'access.log-*.gz'; }
wait_for_copy() { # without a pause: the copy lasts only a moment
  local end=$((EPOCHSECONDS + 60))
  until [ -n "$(plain_copy)" ]; do [ "$EPOCHSECONDS" -lt "$end" ]; done
}

X6() { # nothing unfinished may look like a finished log
  local half sum good_one moment
  fresh
  numbered_rule
  lines 1 1000 > "$LOG"
  rotate
  touch -d "@$(day 1)" "$LOG.1"
  gzip -c "$LOG.1" > "$STATE/whole.gz"
  head -c 500 "$STATE/whole.gz" > "$LOG.1.gz" # as if gzip was at work
  touch -d "@$(day 2)" "$LOG.1.gz"
  run_now
  good 1 "$(day 1)"
  s3_has_exactly 1000 1

  # our own rotation, killed during the copy
  fresh
  big_log 600
  sum=$(sha256sum < "$LOG")
  finished 1 "$(day 3)"
  good_one=$(archives)
  systemctl start --no-block log-upload.service
  wait_for_copy
  systemctl kill -s KILL log-upload.service
  wait_for systemctl is-failed log-upload.service
  cut_off "cut the log"
  half=$(plain_copy)
  [ "$(wc -l <<< "$half")" = 1 ]
  note "X6 killed during the copy: $(($(stat -c %s "$half") >> 20)) of $(($(stat -c %s "$LOG") >> 20)) MB copied"
  [ "$(stat -c %s "$half")" -lt "$(stat -c %s "$LOG")" ]
  [ "$(sha256sum < "$LOG")" = "$sum" ]
  head -c 500 "$good_one" > "$half.gz" # and a partial .gz next to it
  touch -d "@$(day 5)" "$half.gz"
  touch -d "@$(day 4)" "$half" # an hour later, or some days
  sleep 1.1 # the names of the rotation have seconds: a second try in the same second would stop at the existing file
  run_now
  bad "upload .*" "The unpacked log $half was left by an interrupted rotation."
  screen_has "It can be half a log or the only copy, do not delete it. All other logs are uploaded."
  [ -e "$half" ]
  [ "$(stored | wc -l)" = 2 ]
  [ "$(writes)" = 2 ]
  stored | grep -qx "$(name_of "$(day 3)")" # the good neighbour
  [ "$(opened_log "$(stored | grep -v "$(name_of "$(day 3)")")" | sha256sum)" = "$sum" ] # and the whole log, cut in the second try
  run_service # the message stays, nothing is sent twice
  bad "look at what S3 has" "The unpacked log $half"
  systemctl is-failed log-upload.service
  [ "$(writes)" = 2 ]
  rm "$half" "$half.gz"
  run_service
  good 0
  [ "$(writes)" = 2 ]

  # the copy was complete and the live log is empty: only the compression is missing
  fresh
  : > "$LOG"
  half=$XRAY/access.log-20260102-000000
  lines 1 1000 > "$half"
  run_now # still fresh: it could be at work
  good 0
  [ -z "$(stored)" ]
  touch -d "@$(day 3)" "$half"
  run_now
  bad "look at what S3 has" "The unpacked log $half"
  [ -z "$(stored)" ]
  gzip "$half"
  run_now
  good 1 "$(day 3)"
  s3_has_exactly 1000 1

  # Ctrl-C while the log is cut, during the copy and during the compression: this is finished first. Then the run ends, and the next one sends the log
  echo "exec bash $PLACE logs" > /root/logs.sh
  for moment in "access.log-*" "access.log-*.gz"; do
    fresh
    big_log 600
    sum=$(sha256sum < "$LOG")
    SCRIPT=/root/logs.sh menu "  cut the log" "CTRL-C after until ls $XRAY/$moment > /dev/null 2>&1; do :; done; ls -s $XRAY > $OUT/moment.txt" || true
    cat "$OUT/moment.txt"
    grep -qE ' access\.log-[0-9-]+$' "$OUT/moment.txt" # Ctrl-C came while the uncompressed copy was there
    [ "$moment" != "access.log-*" ] || fails grep -qE '^ *0 access\.log$' "$OUT/moment.txt" # and before the live log was emptied
    [ -z "$(plain_copy)" ]
    run_now
    [ "$CODE" = 0 ]
    [ "$(opened_log "$(stored)" | sha256sum)" = "$sum" ]
    [ "$(writes)" = 1 ]
  done
  # the same with a lost connection
  fresh
  big_log 600
  sum=$(sha256sum < "$LOG")
  TERM=dumb expect -c "set timeout 60; spawn -noecho bash /root/logs.sh; expect -ex {  cut the log}; exec timeout 60 sh -c {until ls $XRAY/access.log-* > /dev/null 2>&1; do :; done}; close"
  ls -s "$XRAY"
  [ -n "$(plain_copy)" ]
  fails flock -n /run/log-upload.lock true # the rotation goes on and keeps the lock
  flock -w 120 /run/log-upload.lock true
  [ -z "$(plain_copy)" ]
  run_now
  [ "$CODE" = 0 ]
  [ "$(opened_log "$(stored)" | sha256sum)" = "$sum" ]

  # at another step Ctrl-C ends the run at once, and TERM ends even the rotation
  fresh
  : > "$LOG"
  finished 1
  pkill -STOP -f 'rclone serve s3'
  SECONDS=0
  # a second after the text, like a person: in the millisecond in which Bash starts a program a Ctrl-C can get lost, a second one then works
  SCRIPT=/root/logs.sh menu "look at what S3 has" "CTRL-C after sleep 1" || true
  [ "$SECONDS" -lt 20 ]
  CODE=130 bad "look at what S3 has"
  flock -n /run/log-upload.lock true
  pkill -CONT -f 'rclone serve s3'
  fresh
  big_log 600
  systemctl start --no-block log-upload.service
  wait_for_copy
  SECONDS=0
  systemctl stop log-upload.service
  [ "$SECONDS" -lt 10 ]
  fails pgrep -x logrotate
  cut_off "cut the log"
  rm /root/logs.sh
}

X7() { # S3 is gone, refuses, hangs, or the upload is killed: the file of the day, page 3 and the main page say so
  local sum
  red() { # page 3 and the main page name the failed run
    local date
    date=$(date -r "$(day_file)" "+%d.%m.%Y %H:%M")
    node 0
    row_is Newest "FAILED $date, choose 7"
    main_row 1 "upload on · FAILED $date, choose 7"
  }
  fresh
  : > "$LOG"
  head -c 40000000 /dev/urandom | gzip > "$XRAY/access.log-20260101-000000.gz"
  touch -d "@$(day 3)" "$XRAY/access.log-20260101-000000.gz"
  sum=$(sha256sum < "$XRAY/access.log-20260101-000000.gz")
  systemctl start log-upload.timer
  stop_s3
  SECONDS=0
  run_service
  [ "$SECONDS" -lt 180 ]
  systemctl is-failed log-upload.service
  bad "look at what S3 has"
  last_run | grep -E '^[0-9:]{8}    rclone lsf: code [1-9]'
  red
  systemctl stop log-upload.timer

  start_s3 --read-only
  sleep 1
  run_service
  bad "upload $(name_of "$(day 3)")"
  last_run | grep -E '^[0-9:]{8}    rclone copyto: code [1-9]'
  [ -z "$(stored)" ]
  stop_s3
  start_s3

  # rclone is killed while it waits for an S3 that does not answer; the next run sends the file again. Whether S3 had received a part is not known here
  sleep 1
  hold_age
  systemctl reset-failed log-upload.service
  systemctl start --no-block log-upload.service
  wait_for test -e /var/lib/log-upload/upload.tmp
  pkill -STOP -f 'rclone serve s3'
  go_on
  wait_for pgrep -f 'rclone copyto'
  sleep 2
  [ -s /var/lib/log-upload/upload.tmp ]
  systemctl kill -s KILL log-upload.service
  wait_for systemctl is-failed log-upload.service
  pkill -CONT -f 'rclone serve s3'
  sleep 2
  cut_off "upload $(name_of "$(day 3)")"
  [ -e /var/lib/log-upload/upload.tmp ] # nobody could remove it, it is encrypted

  # S3 takes the connection and never answers: the service ends the run by itself. 50 minutes are shortened for the test
  mkdir -p /run/systemd/system/log-upload.service.d
  printf '%s\n' '[Service]' 'TimeoutStartSec=12' > /run/systemd/system/log-upload.service.d/test.conf
  systemctl daemon-reload
  pkill -STOP -f 'rclone serve s3'
  run_service
  [ "$CODE" != 0 ]
  [ "$(systemctl show log-upload.service -p Result)" = Result=timeout ]
  cut_off "look at what S3 has"
  fails pgrep -f 'rclone (lsf|copyto)'
  pkill -CONT -f 'rclone serve s3'
  rm -r /run/systemd/system/log-upload.service.d
  systemctl daemon-reload
  end_hold
  systemctl start log-upload.timer
  red

  run_service
  good 1 "$(day 3)"
  node 0
  row_is Newest "$(clock "$(day 3)") · .*MB"
  main_row 1 "upload on · $(clock "$(day 3)") · .*MB"
  systemctl stop log-upload.timer
  [ "$(stored)" = "$(name_of "$(day 3)")" ]
  [ "$(age -d -i "$STATE/key.txt" "$FOLDER/$(stored)" | sha256sum)" = "$sum" ]
  [ ! -e /var/lib/log-upload/upload.tmp ]
}

X8() { # full disks, on small disks made for this test
  local sum before
  fresh
  truncate -s 100M "$STATE/disk"
  mkfs.ext4 -q "$STATE/disk"
  mount -o loop "$STATE/disk" "$XRAY"
  big_log 45 # fits once, but not a second and third time
  sum=$(sha256sum < "$LOG")
  before=$(find "$XRAY" -type f | sort)
  run_now
  bad "cut the log"
  grep -qE 'Not enough space to cut the log: [0-9]+ MB needed, [0-9]+ MB free\. The log was not touched\.$' "$SCREEN"
  [ "$(find "$XRAY" -type f | sort)" = "$before" ]
  [ "$(sha256sum < "$LOG")" = "$sum" ]
  big_log 10
  run_now
  [ "$CODE" = 0 ]
  umount "$XRAY"
  rm "$STATE/disk"

  # no room for the encrypted file
  fresh
  lines 1 1000 > "$LOG"
  sum=$(sha256sum < "$LOG")
  head -c 3000000 /dev/urandom | gzip > "$XRAY/access.log-20260101-000000.gz"
  touch -d "@$(day 3)" "$XRAY/access.log-20260101-000000.gz"
  before=$(find "$XRAY" -type f | sort)
  mount -t tmpfs -o size=1m,mode=700 tmpfs /var/lib/log-upload
  run_now
  bad "encrypt access.log-20260101-000000.gz"
  [ ! -e /var/lib/log-upload/upload.tmp ]
  [ -z "$(stored)" ]
  [ "$(find "$XRAY" -type f | sort)" = "$before" ]
  [ "$(sha256sum < "$LOG")" = "$sum" ]
  umount /var/lib/log-upload
  run_now
  good 1 "$(day 3)"
}

X9() { # other runs at the same time, a backup among them, and a rule that appears later
  local holder runner second last state waits="The logs are being uploaded already, waiting for the end."
  fresh
  big_log 210
  # another logrotate run holds the common state file: the system's run fails, ours does not care
  flock /var/lib/logrotate/status sleep 60 &
  holder=$!
  wait_for fails flock -n /var/lib/logrotate/status true
  fails systemctl start logrotate.service
  run_now
  good 1
  pkill -P "$holder" || true
  kill "$holder" 2> /dev/null || true
  wait "$holder" || true
  systemctl reset-failed logrotate.service

  # the system's run while ours is at work, and a second start of ours
  fresh
  : > "$LOG"
  finished 1
  hold_age
  "$PLACE" logs > "$OUT/first.txt" 2>&1 < /dev/null &
  runner=$!
  wait_for grep -q 'encrypt access.log' "$OUT/first.txt"
  systemctl start logrotate.service
  "$PLACE" logs > "$OUT/second.txt" 2>&1 < /dev/null &
  second=$!
  wait_for grep -qx "$waits" "$OUT/second.txt"
  sleep 1
  [ "$(wc -l < "$OUT/second.txt")" = 1 ]
  # two more starts are ended while they wait, one with Ctrl-C and one by systemd: the encrypted file of the first run must stay
  wait_for test -e /var/lib/log-upload/upload.tmp
  echo "exec bash $PLACE logs" > /root/logs.sh
  SCRIPT=/root/logs.sh menu "$waits" "CTRL-C after sleep 1" || true
  screen_lacks FAILED
  [ -e /var/lib/log-upload/upload.tmp ]
  systemctl start --no-block log-upload.service
  sleep 3
  [ "$(systemctl is-active log-upload.service || true)" = activating ]
  systemctl stop log-upload.service
  [ -e /var/lib/log-upload/upload.tmp ]
  # a start of the menu cleans up what a backup has left, and nothing of this run
  menu "Choose: " 0
  [ -e /var/lib/log-upload/upload.tmp ]
  go_on
  wait "$runner"
  wait "$second"
  end_hold
  cat "$OUT/first.txt" "$OUT/second.txt"
  grep -q '^OK Node logs: new parts 1' "$OUT/first.txt"
  grep -q '^OK Node logs: new parts 0' "$OUT/second.txt"
  s3_has_exactly 1000 1
  rm /root/logs.sh

  # neither the menu nor a backup waits for the logs, and the other way round. A run of the logs does not touch the work of a backup
  exec 5> /run/app-backup.lock
  flock 5
  mkdir -p "$STORE/work"
  echo made-up > "$STORE/work/dump"
  finished 2
  CODE=0
  "$PLACE" logs > "$SCREEN" 2>&1 < /dev/null 5>&- || CODE=$?
  good 1
  [ -s "$STORE/work/dump" ]
  exec 5>&-
  rm -r "$STORE/work"

  # first our own rotation, then node-accelerator is installed and brings its rule
  fresh
  big_log 210
  run_now
  good 1
  last=$(tail -n 1 <(numbers))
  last=$((10#$last))
  numbered_rule
  lines $((last + 1)) $((last + 1000)) >> "$LOG"
  rotate
  touch -d "@$(day 8)" "$LOG.1"
  state=$(stat -c %Y /var/lib/log-upload/logrotate.state)
  run_now
  good 1
  [ "$(stat -c %Y /var/lib/log-upload/logrotate.state)" = "$state" ] # ours was silent
  s3_has_exactly $((last + 1000)) 2
  rm "$RULE"
  # and a bad rule that appears later stops the hourly run
  numbered_rule
  sed -i /copytruncate/d "$RULE"
  run_service
  bad "look at the node" "The rule $RULE cuts this log without copytruncate"
  rm "$RULE"
  mv "$LOG" "$LOG-away"
  run_now
  bad "look at the node" "There is no access.log in $XRAY."
}

X10() { # 50 MB a part; ten cuts without S3; 7 days on the node; settings that change while a run waits; Russian
  local i sum all young runner
  fresh
  lines 1 1000 > "$LOG"
  run_now
  : > "$LOG"
  big_log 45 # still the same day: only the size counts
  run_now
  good 0
  [ -z "$(archives)" ]
  big_log 60
  sum=$(sha256sum < "$LOG")
  run_now
  good 1
  [ "$(archives | wc -l)" = 1 ]
  [ ! -s "$LOG" ]
  [ "$(opened_log "$(stored)" | sha256sum)" = "$sum" ]

  # S3 is gone during ten cuts: every part stays on the node, and all of them are sent when S3 is back
  fresh
  stop_s3
  for i in $(seq 10); do
    lines $((i * 1000 - 999)) $((i * 1000)) >> "$LOG"
    touch -d "@$(($(day 3) + i * 3600))" "$LOG"
    # the last cut was yesterday
    (umask 077; printf '%s\n' "logrotate state -- version 2" "\"$LOG\" $(date -d yesterday +%Y-%-m-%-d-0:0:0)" > /var/lib/log-upload/logrotate.state)
    run_now
    bad "look at what S3 has"
    [ "$(archives | wc -l)" = "$i" ]
    sleep 1.1 # the rule uses the second in its names
  done
  start_s3
  sleep 1
  run_now
  good 10 $(($(day 3) + 36000))
  s3_has_exactly 10000 10
  run_now
  good 0
  s3_has_exactly 10000 10
  [ "$(archives | wc -l)" = 10 ]

  # a part leaves the node only when S3 has it and it is older than 7 days, and only where the program cuts the log itself
  fresh
  : > "$LOG"
  finished 1 "$(day 1)"
  finished 2 "$(day 3)"
  young=$(archives | sort | tail -n 1)
  lines 2001 3000 > "$LOG.1" # left by a rule that is gone
  touch -d "@$(day 0)" "$LOG.1"
  all=$(find "$XRAY" -type f | sort)
  stop_s3
  start_s3 --read-only
  sleep 1
  run_now
  bad "upload .*"
  [ -z "$(stored)" ]
  [ "$(find "$XRAY" -type f | sort)" = "$all" ]
  stop_s3
  : > "$OUT/s3.log" # it also names the refused uploads
  start_s3
  sleep 1
  run_now
  good 3
  s3_has_exactly 3000 3
  [ "$(find "$XRAY" -type f | sort)" = "$all" ]
  dated_rule # an existing rule: its archives are not ours
  run_now
  good 0
  [ "$(find "$XRAY" -type f | sort)" = "$all" ]
  rm "$RULE"
  run_now
  good 0
  [ "$(find "$XRAY" -type f | sort)" = "$(printf '%s\n' "$LOG" "$young" "$LOG.1" | sort)" ]
  s3_has_exactly 3000 3

  # the settings change while a run waits: it takes the new ones
  finished 4
  mkdir -p "$S3/test-bucket/node-b"
  sleep 1.1
  exec 5> /run/log-upload.lock
  flock 5
  "$PLACE" logs > "$OUT/first.txt" 2>&1 < /dev/null 5>&- &
  runner=$!
  wait_for grep -q 'waiting for the end' "$OUT/first.txt"
  node 2 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder of this node" node-b "S3 access key" "" "S3 secret key" ""
  exec 5>&-
  wait "$runner"
  cat "$OUT/first.txt"
  [ "$(find "$S3/test-bucket/node-b" -name 'access.log-*.gz.age' | wc -l)" = 3 ] # what is still on the node
  [ "$(stored | wc -l)" = 3 ]
  node 2 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder of this node" node-a "S3 access key" "" "S3 secret key" ""
  rm -r "$S3/test-bucket/node-b"

  language ru
  run_now
  screen_has "OK Логи ноды: новых частей 1, последняя в S3: "
  lines 1 10 > "$XRAY/access.log-20260101-000000"
  touch -d "@$(($(day 3) + 7))" "$XRAY/access.log-20260101-000000" # a time of its own: with the one of another log it would be that log
  run_now
  screen_has "Несжатый лог $XRAY/access.log-20260101-000000 остался от прерванной ротации. Это может быть половина лога или единственная копия, не удаляй его."
  screen_has "ОШИБКА Логи ноды, шаг: смотрю, что уже есть в S3, код 1"
  english
}

# ---------- the move from log-upload, and back ----------

block() { bash "/root/blocks/$1.sh" < /dev/null > "$SCREEN" 2>&1 || true; cat "$SCREEN"; no_secret_in "$SCREEN"; }
wrong_block() { # <file>: the block that loads, with the checksum of this file instead of the program
  sed -E "s/[0-9a-f]{64}/$(sha256sum < "$1" | cut -d' ' -f1)/" "$HERE/blocks/load.sh" > /root/blocks/load-wrong.sh
}
MOVE=("Choose: " 3 "Choose: " 1 "Move it? Type yes: ")

X11() { # the whole way of the operator: look, load, move, look, back, and again. Each block word for word
  local parts way before
  no_node_service
  rm -rf "$PLACE" "$PLACE.old" /etc/app-backup "$STORE" "$LOGS"
  mkdir -p /root/blocks
  cp "$HERE/blocks/"*.sh /root/blocks/
  start_https
  echo 'connect-to = "raw.githubusercontent.com:443:127.0.0.1:9443"' > /root/.curlrc # the block asks the real address, our server answers
  fresh
  lines 1 10 > "$LOG"
  finished 1
  old_program
  s3_has_exactly 1000 1
  finished 2 # these two wait for the next run
  finished 3
  block look-node
  grep -x "in S3: 1 parts, the newest $(name_of $(($(day 3) + 60)))" "$SCREEN"
  grep -E "^on the node: 3 parts, access.log [0-9.]+K$" "$SCREEN"
  grep -x "the timer starts: $OLD, it is active, last run: success" "$SCREEN"
  # S3 gives no list: that is not "0 parts"
  cp "$CONF" "$STATE/logs.conf"
  sed -i 's/^S3_SECRET=.*/S3_SECRET=made-up-wrong/' "$CONF"
  block look-node
  grep -x "STOP: S3 gave no list, compare nothing" "$SCREEN"
  if grep "^in S3: " "$SCREEN"; then return 1; fi
  cp "$STATE/logs.conf" "$CONF"

  # nothing is loaded, or something else, or a program that does not start: the old one goes on
  rm -f "$STATE/raw.sh"
  block load
  [ "$(tail -n 1 "$SCREEN")" = "NOT LOADED, nothing was changed. Wait 5 minutes and paste this block again" ]
  { cat "$HERE/../app-backup.sh"; echo "# another program"; } > "$STATE/raw.sh"
  block load
  [ "$(tail -n 1 "$SCREEN")" = "NOT LOADED, nothing was changed. Wait 5 minutes and paste this block again" ]
  [ -z "$(find /usr/local/sbin -name 'app-backup*')" ]
  sed '2i exit 3' "$HERE/../app-backup.sh" > "$STATE/raw.sh"
  wrong_block "$STATE/raw.sh"
  block load-wrong
  grep -x "SCRIPT OK" "$SCREEN"
  run_service
  [ "$CODE" = 0 ]
  s3_has_exactly 3000 3
  block back-node
  [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
  [ "$(start_line)" = "$OLD" ]

  # the right one: main page and page 3 name the program before; any other answer than yes changes nothing
  cp "$HERE/../app-backup.sh" "$STATE/raw.sh"
  english # the operator has Russian, see X16
  finished 4
  sleep 1
  SCRIPT=/root/blocks/load.sh menu "Choose: " 3 "Choose: " 0 "Choose: " 0
  grep -x "SCRIPT OK" "$SCREEN"
  cmp "$PLACE" "$HERE/../app-backup.sh"
  [ "$(stat -c '%U:%G %a' "$PLACE")" = "root:root 755" ]
  main_row 1 "upload on, by the earlier program log-upload, choose 3"
  row_is Upload "on, by the earlier program log-upload"
  row_is Newest "shown after the move to this program, 1"
  row_is "Where to" "S3 · 127\.0\.0\.1:9000 · test-bucket/node-a"
  row_is "Kept on the node" "7 days, and until S3 has it"
  snapshot > "$STATE/before"
  menu "${MOVE[@]}" "" "${MOVE[@]}" n "Choose: " 0
  [ "$(grep -cx "Nothing was changed." "$SCREEN")" = 2 ]
  unchanged
  [ "$(stored | wc -l)" = 3 ]

  for way in first again; do
    parts=$(stored | wc -l)
    menu "${MOVE[@]}" yes "Choose: " 0
    screen_has "OK Node logs: new parts 1, newest in S3: "
    screen_has "The upload is on: every hour, at minute 20."
    main_row 2 "upload on · $(clock $(($(day 3) + (parts + 1) * 60))) · .*B"
    cmp "$CONF" "$STATE/logs.conf"
    [ -x "$OLD" ]
    [ "$(start_line)" = "$PLACE logs" ]
    timer_is_on
    [ "$(find "$LOGS" -name '*_node-logs.log' | wc -l)" = 1 ]
    finished $((parts + 2))
    sleep 1
    run_service
    good 1 $(($(day 3) + (parts + 2) * 60))
    s3_has_exactly $(((parts + 2) * 1000)) $((parts + 2))
    block look-node
    grep -x "in S3: $((parts + 2)) parts, the newest $(name_of $(($(day 3) + (parts + 2) * 60)))" "$SCREEN"
    grep -x "the timer starts: $PLACE logs, it is active, last run: success" "$SCREEN"
    no_secret_in "$(day_file)"

    # back: with the new program still there, and with one that does not start any more
    finished $((parts + 3))
    [ "$way" = first ] || sed -i '2i exit 3' "$PLACE"
    sleep 1
    block back-node
    [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
    [ "$(start_line)" = "$OLD" ]
    [ -e "$PLACE" ]
    s3_has_exactly $(((parts + 3) * 1000)) $((parts + 3))
    cmp "$CONF" "$STATE/logs.conf"
    finished $((parts + 4))
  done
  # a STOP: the old program is gone
  mv "$OLD" "$OLD.away"
  before=$(cat "$UNITS.service")
  block back-node
  [ "$(cat "$SCREEN")" = "STOP: nothing was removed. Paste this" ]
  [ "$(cat "$UNITS.service")" = "$before" ]
  mv "$OLD.away" "$OLD"
  # loaded once more over the broken one: the line for the program before is not needed on a node, but the file stays
  sleep 1
  SCRIPT=/root/blocks/load.sh menu "Choose: " 0
  cmp "$PLACE" "$HERE/../app-backup.sh"
  [ -e "$PLACE.old" ]
  rm "$PLACE.old" /root/.curlrc
}

# From here on every test begins with the old program at work, one sent log and one that waits. "well" is what has to be true after everything that can happen
keep_state() { # the old program has been set up, the new one lies in its place
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  english
  [ ! -d "$STATE/kept" ] || return 0
  no_node_service
  fresh
  lines 1 10 > "$LOG"
  old_program
  mkdir "$STATE/kept"
  cp -p "$UNITS.service" "$UNITS.timer" "$OLD" "$CONF" "$STATE/kept/"
}
old_at_work() {
  chattr -i "$UNITS.service" 2> /dev/null || true
  systemctl stop log-upload.timer log-upload.service 2> /dev/null || true
  install -d -m 700 /etc/log-upload /var/lib/log-upload
  fresh
  cp -p "$STATE/kept/log-upload.service" "$STATE/kept/log-upload.timer" /etc/systemd/system/
  cp -p "$STATE/kept/log-upload" "$OLD"
  cp -p "$STATE/kept/settings.conf" "$CONF"
  mkdir -p /run/systemd/system/log-upload.service.d
  printf '[Unit]\nStartLimitIntervalSec=0\n' > /run/systemd/system/log-upload.service.d/test.conf # these tests start it more often than once an hour
  systemctl daemon-reload
  systemctl enable -q --now log-upload.timer
  : > "$LOG"
  finished 1
  systemctl start log-upload.service
  finished 2
  PARTS=2
  sleep 1.1
}
well() { # both programs are there; the line in the file and the one in memory name one of them; the next hourly run is good, also after systemd has read its files anew, as at a start
  local line   # of the server; every finished log is in S3 exactly once
  cmp "$PLACE" "$HERE/../app-backup.sh"
  cmp "$OLD" "$STATE/kept/log-upload"
  for line in "$(sed -n 's/^ExecStart=//p' "$UNITS.service")" "$(start_line)"; do
    [[ $line == "$OLD" || $line == "$PLACE logs" ]] || { echo "TEST: the service starts: $line"; return 1; }
  done
  [ "$(systemctl is-active log-upload.timer)" = active ]
  for line in now later; do
    [ "$line" = now ] || systemctl daemon-reload
    PARTS=$((PARTS + 1))
    finished "$PARTS"
    sleep 1.1
    flock -w 60 /run/log-upload.lock true
    systemctl start log-upload.service
    s3_has_exactly $((PARTS * 1000)) "$PARTS"
  done
}

split_shown() { # <program that systemd has loaded> <the one in the file>: the change broke off between the two. Both pages and the block say so, before anything reads the file anew
  [ "$(start_line)" = "$1" ]
  grep -x "ExecStart=$2" "$UNITS.service"
  menu "Choose: " 3 "Choose: " 0 "Choose: " 0
  main_row 1 "upload on, the change of the program is not finished, choose 3"
  row_is Upload "on, the change of the program is not finished: 1, or the block of the way back"
  row_is Newest "[0-9.]{10} [0-9:]{5} · .*B" # what this program has seen last: a failed run would stand here too
  block look-node
  grep -xE "the timer starts: $1, it is active, last run: [a-z-]+" "$SCREEN"
  [ "$(tail -n 1 "$SCREEN")" = "STOP: the change is not finished, the file names $2" ]
  [ "$(start_line)" = "$1" ]
}

stand_ins() { # <code> <command> ...: from the first call of the first command on, every call of these commands is counted as n and goes through the code. It knows
  # real "$@": the true command; refuse: it fails and has done nothing; lost: the connection is lost, all that belongs to this terminal is killed
  local code=$1 name
  shift
  rm -rf /root/fault
  mkdir -p /root/fault/count
  for name; do
    cat > "/root/fault/$name" << END
#!/bin/bash
real() { "/usr/bin/$name" "\$@"; }
refuse() { echo "made-up: refused" >&2; exit 1; }
lost() { pkill -KILL -s "\$(ps -o sid= -p \$\$ | tr -d ' ')"; sleep 5; }
me=$name
if [ $name = $1 ]; then touch /root/fault/count/begun; fi
if [ -e /root/fault/count/begun ]; then
  n=\$((\$(wc -l < /root/fault/count/calls) + 1))
  echo "\$n \$me \$*" >> /root/fault/count/calls
  $code
fi
real "\$@"
END
    chmod 755 "/root/fault/$name"
  done
  : > /root/fault/count/calls
}
move_it() { PATH=/root/fault:$PATH menu "${MOVE[@]}" yes "Choose: " 0 || true; } # it may be cut off
not_done="It did not work. The page shows what is on now."
not_sure="It is not confirmed that the earlier program is back. Both are there, no log was removed. Choose 3, then 1 again."

X12() { # the move goes wrong in every way that the plan names: the program before goes on, and the page says so
  local holder way
  keep_state
  # S3 does not answer at the trial: nothing is touched
  old_at_work
  menu "Choose: " 0 # the first time it makes files of its own, like the list of apps
  other_files() { snapshot | grep -vE '^/(etc/log-upload|var/lib/log-upload)(/logrotate\.(conf|state)|/result)? '; } # a run writes these anew
  other_files > "$STATE/before"
  cp /etc/log-upload/logrotate.conf "$STATE/rotation"
  stop_s3
  move_it
  screen_has "FAILED Node logs, step: look at what S3 has"
  screen_lacks "check the start through systemd"
  other_files | diff "$STATE/before" -
  cmp /etc/log-upload/logrotate.conf "$STATE/rotation" # the rule of both programs is the same
  start_s3
  main_row 2 "upload on, by the earlier program log-upload, choose 3"
  well

  # the line cannot be written
  old_at_work
  chattr +i "$UNITS.service"
  move_it
  screen_has "$not_done"
  screen_has "$not_sure" # the way back cannot write it either
  chattr -i "$UNITS.service"
  [ "$(start_line)" = "$OLD" ]
  main_row 2 "upload on, by the earlier program log-upload, choose 3"
  well

  # systemd refuses to read its files anew; it says yes and keeps the old line; the service fails because S3 is gone at the check; the timer has stopped,
  # once or for good
  for way in "daemon-reload) refuse" "daemon-reload) [ \$n -gt 4 ] || exit 0" "'start log-upload.service') pkill -f 'rclone serve s3'; sleep 1" "enable*) real \"\$@\"; [ \$n -gt 8 ] || real stop log-upload.timer; exit 0" \
    "enable*) real \"\$@\"; real stop log-upload.timer; exit 0"; do
    old_at_work
    stand_ins "case \"\$*\" in $way ;; esac" chmod mv systemctl
    move_it
    cat /root/fault/count/calls
    screen_has "$not_done"
    if [ "$way" = "daemon-reload) refuse" ]; then screen_has "$not_sure"; else screen_lacks "$not_sure"; fi
    [ "$(start_line)" = "$OLD" ]
    grep -x "ExecStart=$OLD" "$UNITS.service"
    pgrep -f 'rclone serve s3' > /dev/null || start_s3
    if [[ $way != enable* || $way == *"-gt 8"* ]]; then main_row 2 "upload on, by the earlier program log-upload, choose 3"; well; else
      main_row 2 "upload off, choose 3" # the page does not say more than is true
      systemctl start log-upload.timer
      well
    fi
    # and the same move again, now without a fault
    rm -rf /root/fault
    finished $((PARTS + 1))
    PARTS=$((PARTS + 1))
    sleep 1.1
    move_it
    screen_has "The upload is on: every hour, at minute 20."
    [ "$(start_line)" = "$PLACE logs" ]
    well
  done

  # a run of the old program is under way when the trial begins
  old_at_work
  hold_age
  systemctl start --no-block log-upload.service
  wait_for test -e /var/lib/log-upload/upload.tmp
  { sleep 12; go_on; } &
  holder=$!
  move_it
  wait "$holder"
  end_hold
  screen_has "The logs are being uploaded already, waiting for the end."
  screen_has "The upload is on: every hour, at minute 20."
  s3_has_exactly 2000 2
  well
  # and when the service is checked: the first start only waits for that one
  old_at_work
  stand_ins '[ $n != 1 ] || { lines=$(cat /root/fault/part); eval "$lines"; }' chmod mv systemctl
  finished 3
  mv "$XRAY/access.log-20260101-000003.gz" "$STATE/part.gz"
  cat > /root/fault/part << END
/usr/bin/mv $STATE/part.gz $XRAY/access.log-20260101-000003.gz
touch $STATE/hold; printf '%s\n' '#!/bin/sh' 'while [ -e $STATE/hold ]; do sleep 0.05; done' 'exec /usr/bin/age "\$@"' > /usr/local/bin/age; /usr/bin/chmod 755 /usr/local/bin/age
/usr/bin/systemctl start --no-block log-upload.service
until [ -e /var/lib/log-upload/upload.tmp ]; do sleep 0.1; done
(sleep 6; rm $STATE/hold) > /dev/null 2>&1 &
END
  PARTS=3
  move_it
  end_hold
  screen_has "The upload is on: every hour, at minute 20."
  [ "$(start_line)" = "$PLACE logs" ]
  s3_has_exactly 3000 3
  well
  rm -rf /root/fault
}

X13() { # the move breaks off after every single command, or every single command fails, or systemd does nothing any more from there on
  local way n
  keep_state
  mkdir -p /root/blocks
  cp "$HERE/blocks/"*.sh /root/blocks/
  old_at_work
  stand_ins ':' chmod mv systemctl
  move_it
  screen_has "The upload is on: every hour, at minute 20."
  cat /root/fault/count/calls
  # chmod, two mv, daemon-reload, show, start, start, enable, is-active; then the page asks three times
  [ "$(cut -d' ' -f2,3 /root/fault/count/calls | head -n 9 | paste -sd ,)" = "chmod 644,mv -f,mv -f,systemctl daemon-reload,systemctl show,systemctl start,systemctl start,systemctl enable,systemctl is-active" ]
  for way in lost refuse dead; do
    for n in $(seq 9); do
      old_at_work
      case $way in
        lost) stand_ins "[ \$n != $n ] || { real \"\$@\"; lost; }" chmod mv systemctl ;;
        refuse) stand_ins "[ \$n != $n ] || refuse" chmod mv systemctl ;;
        dead) stand_ins "[ \$n -lt $n ] || refuse" chmod mv systemctl ;;
      esac
      move_it
      rm -rf /root/fault
      if [ "$way $n" = "refuse 6" ]; then screen_has "The upload is on: every hour" # the first of the two starts only waits for a run that may be under way
      else screen_lacks "The upload is on: every hour"; fi
      if [[ "$way $n" == lost\ [23] ]]; then split_shown "$OLD" "$PLACE logs"; fi
      if [ "$way $n" = "lost 3" ]; then # 1 finishes it from there
        move_it
        screen_has "The upload is on: every hour, at minute 20."
        [ "$(start_line)" = "$PLACE logs" ]
      fi
      well
      echo "X13 $way at step $n: good" >> "$OUT/steps.txt"
    done
  done
  # the way back by itself: the service fails at the check, and the connection is lost after every command that follows
  old_at_work
  stand_ins 'case "$*" in "start log-upload.service") refuse ;; esac' chmod mv systemctl
  move_it
  cat /root/fault/count/calls
  [ "$(cut -d' ' -f2,3 /root/fault/count/calls | sed -n 6,13p | paste -sd ,)" = "systemctl start,systemctl start,chmod 644,mv -f,mv -f,systemctl daemon-reload,systemctl show,systemctl enable" ]
  for n in $(seq 6 13); do
    old_at_work
    stand_ins "case \"\$n \$*\" in $n\ *) [[ \$* == start* ]] || real \"\$@\"; lost ;; *' start log-upload.service') refuse ;; esac" chmod mv systemctl
    move_it
    rm -rf /root/fault
    if [[ $n == @(9|10) ]]; then split_shown "$PLACE logs" "$OLD"; fi
    well
    echo "X13 way back, lost at step $n: good" >> "$OUT/steps.txt"
  done
  note "$(wc -l < "$OUT/steps.txt") breaks of the move, each good"
}

X14() { # the block that brings the old program back: the same breaks. The block of the first plan, without any check, must fail here
  local way n holder
  keep_state
  mkdir -p /root/blocks
  cp "$HERE/blocks/"*.sh /root/blocks/
  new_at_work() {
    old_at_work
    move_it
    [ "$(start_line)" = "$PLACE logs" ]
    PARTS=$((PARTS + 1))
    finished "$PARTS"
    sleep 1.1
  }
  back_it() { PATH=/root/fault:$PATH setsid -w bash "/root/blocks/$1.sh" < /dev/null > "$SCREEN" 2>&1 || true; cat "$SCREEN"; }
  rm -rf /root/fault
  new_at_work
  stand_ins ':' sed systemctl
  back_it back-node
  cat /root/fault/count/calls
  [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
  [ "$(cut -d' ' -f2,3 /root/fault/count/calls | paste -sd ,)" = "sed -i,systemctl daemon-reload,systemctl show,systemctl start,systemctl start,systemctl enable,systemctl is-active" ]
  [ "$(start_line)" = "$OLD" ]
  # the timer itself is off: the block switches it on again
  new_at_work
  systemctl disable -q --now log-upload.timer
  back_it back-node
  [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
  timer_is_on
  well
  : > "$OUT/steps.txt"
  for way in lost refuse dead; do
    for n in 1 2 3 4 5 6 7; do
      rm -rf /root/fault
      new_at_work
      case $way in
        lost) stand_ins "[ \$n != $n ] || { real \"\$@\"; lost; }" sed systemctl ;;
        refuse) stand_ins "[ \$n != $n ] || refuse" sed systemctl ;;
        dead) stand_ins "[ \$n -lt $n ] || refuse" sed systemctl ;;
      esac
      back_it back-node
      rm -rf /root/fault
      if [ "$way $n" = "refuse 4" ]; then # the first of the two starts only waits for a run that may be under way
        [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
      elif [ "$way" != lost ]; then [ "$(tail -n 1 "$SCREEN")" = "STOP: nothing was removed. Paste this" ]; else screen_lacks BACK; fi
      case "$way $n" in "lost 1" | "refuse 2" | "dead 2") split_shown "$PLACE logs" "$OLD" ;; esac
      if [ "$way $n" = "refuse 2" ]; then # and pasted at once, not only after a reload
        block back-node
        [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
      fi
      well
      block back-node # pasted once more, it always gets there
      [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
      [ "$(start_line)" = "$OLD" ]
      well
      echo "X14 $way at step $n: good" >> "$OUT/steps.txt"
    done
  done
  note "$(wc -l < "$OUT/steps.txt") breaks of the way back, each good"

  # a run of the new program is under way
  new_at_work
  hold_age
  systemctl start --no-block log-upload.service
  wait_for test -e /var/lib/log-upload/upload.tmp
  { sleep 5; go_on; } &
  holder=$!
  block back-node
  wait "$holder"
  end_hold
  [ "$(tail -n 1 "$SCREEN")" = "BACK: the old program sends the logs" ]
  [ "$(start_line)" = "$OLD" ]
  well

  # the control: without a look at what systemd has loaded, and with the new program taken away, the next hourly run finds nothing to start
  new_at_work
  printf '%s\n' "sed -i 's|^ExecStart=.*|ExecStart=$OLD|' $UNITS.service; systemctl daemon-reload; rm $PLACE; echo DONE" > /root/blocks/first-plan.sh
  stand_ins '[ "$1" != daemon-reload ] || refuse' sed systemctl
  back_it first-plan
  [ "$(tail -n 1 "$SCREEN")" = DONE ]
  rm -rf /root/fault
  fails systemctl start log-upload.service
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  fails test "$(start_line)" = "$OLD"
  note "X14 the block of the first plan leaves a node whose hourly run fails, as expected"
  systemctl daemon-reload
}

X15() { # removal on a node: it names what goes. The upload of another program stays
  local before way
  keep_state
  # the old program does the upload: it and its settings stay
  old_at_work
  menu "Choose: " 9 "Type yes: " no "Choose: " 0
  screen_has "The upload of the node logs stays, another program does it."
  screen_has "Nothing was changed."
  menu "Choose: " 9 "Type yes: " yes
  screen_has "Removed."
  [ ! -e "$PLACE" ]
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  english
  well

  # this program does it, and the backups have a schedule too
  old_at_work
  move_it
  mkdir -p /opt/n-one
  echo file > /opt/n-one/file
  printf '[one]\ncopy = /opt/n-one\n' >> /etc/app-backup/apps.conf
  printf 'MENU_LANG=en\nS3_URL=http://127.0.0.1:9000\nS3_REGION=test-region\nS3_BUCKET=test-bucket\nS3_FOLDER=backups\nS3_KEY=test-key\nS3_SECRET=test-secret\nAGE_KEY=%s\n' \
    "$(cat "$STATE/public")" > /etc/app-backup/settings.conf
  menu "Choose: " 5 "Choose: " 1 "Number: " 1 "Time on the clock" "" "Choose: " 1 "(Enter = all): " "" "Choose: " 0
  screen_has "OK one: "
  # an upload is under way
  PARTS=$((PARTS + 1))
  finished "$PARTS"
  hold_age
  systemctl start --no-block log-upload.service
  wait_for test -e /var/lib/log-upload/upload.tmp
  menu "Choose: " 9 "Type yes: " yes "Choose: " 0
  screen_has "I will also remove the upload of the node logs: timer, settings, the program log-upload. The logs stay on the node and in S3, but nothing cuts or uploads them any more."
  screen_has "The logs of the node are being uploaded. Nothing was removed, try again in some minutes."
  [ "$(systemctl is-active app-backup.timer) $(systemctl is-active log-upload.timer)" = "active active" ]
  go_on
  wait_for flock -n /run/log-upload.lock true
  end_hold
  well
  # systemd does not stop the timer or the service: nothing is deleted
  for way in "disable -q --now log-upload.timer" "stop log-upload.service"; do
    stand_ins "[ \"\$*\" != '$way' ] || refuse" systemctl
    PATH=/root/fault:$PATH menu "Choose: " 9 "Type yes: " yes "Choose: " 0
    rm -rf /root/fault
    screen_has "The schedule could not be stopped, see above. Nothing was removed, but it may already be off. Choose 9 again."
    screen_lacks "Removed."
    systemctl start log-upload.timer
    well
  done
  before=$(find "$XRAY" "$S3" "$STORE" -type f ! -name .result | sort)
  log_is_clean
  menu "Choose: " 9 "Type yes: " yes
  screen_has "Removed."
  [ "$(find "$XRAY" "$S3" "$STORE" -type f | sort)" = "$before" ]
  [ -z "$(find /etc /usr/local /var/lib /var/log \( -name 'log-upload*' -o -name 'app-backup*' \) ! -path '/var/lib/systemd/*' ! -path '/run/*')" ]
  rm -r /run/systemd/system/log-upload.{service,timer}.d # of these tests
  systemctl daemon-reload
  fails systemctl cat log-upload.timer
  fails systemctl cat log-upload.service
  far_away
  rm -r /opt/n-one
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
}

X16() { # what the operator sees, in Russian, with frame and colours
  keep_state
  page3() { typed $'3\r'; soon shows "Куда отправлять логи"; sleep 0.5; }
  no_node_service
  rm -rf "$LOGS" "$XRAY"
  english
  language ru
  menu "Выбери: " 0 # the list of apps is there from now on
  window 118 46
  cursor_at 1
  even
  shot 30-server-without-node
  typed $'3\r'; until_shown "Ноды на этом сервере нет"
  until_shown "Нажми Enter"
  shot 31-page-3-without-node 30
  typed $'\r'; soon opened 2
  typed $'0\r'; left 0
  fresh
  big_log 3
  finished 1
  window 118 46
  cursor_at 1
  even
  shot 32-node-not-set-up
  page3
  even
  shot 33-page-3-not-set-up
  typed $'0\r'; soon opened 2
  typed $'0\r'; left 0

  old_at_work
  window 118 46
  cursor_at 1
  shot 34-node-before-the-move
  page3
  even
  shot 35-page-3-before-the-move
  typed $'1\r'; until_shown "Перевести? Напиши «да»:"
  typed $'да\r'; until_shown "Отправка включена: каждый час, в 20 минут."
  until_shown "Нажми Enter"
  shot 36-the-move 30
  typed $'\r'; soon opened 2
  cursor_at 1
  even
  shot 37-node-after-the-move
  page3
  even
  shot 38-page-3-set-up
  typed $'1\r'; until_shown "OK Логи ноды: новых частей 0"
  until_shown "Нажми Enter"
  typed $'\r'; soon opened 3
  typed $'7\r'; until_shown "отправка логов ноды"
  shot 39-page-7-on-a-node
  typed $'0\r'; soon opened 4
  typed $'0\r'; left 0
  stop_s3
  fails systemctl start log-upload.service
  start_s3
  window 118 46
  cursor_at 1
  tm capture-pane -p -e | grep -E $'Логи ноды.*\e\\[([0-9;]*;)?31m.*НЕ вышла' > /dev/null # in red
  even
  shot 40-node-after-a-failed-run
  page3
  even
  shot 41-page-3-after-a-failed-run
  typed $'0\r'; soon opened 2
  typed $'9\r'; until_shown "Удалить? Напиши «да»:"
  shot 42-removal-on-a-node 30
  typed $'\r'; until_shown "Ничего не изменено."
  close_window
  flock -w 5 /run/app-backup.lock true # it has ended
  numbered_rule
  window 118 46
  cursor_at 1
  page3
  shot 43-page-3-with-a-rule-of-the-system
  close_window
  flock -w 5 /run/app-backup.lock true # it has ended
  # a narrow window: no frame, the same words
  window 60 50
  cursor_at 1
  page3
  shows "Хранится на ноде"
  close_window
  flock -w 5 /run/app-backup.lock true # it has ended
  rm "$RULE"
  systemctl start log-upload.service
}

# ---------- run all, write the summary ----------

rm -rf "$OUT" "$STATE"
mkdir -p "$OUT"
mkdir -m 700 "$STATE"
echo "127.0.0.1 raw.githubusercontent.com" >> /etc/hosts # nothing answers there: the look for a new version does not depend on the real GitHub. See X11
ln -sf /usr/share/zoneinfo/Europe/Amsterdam /etc/localtime # a clock that is not UTC

cat > "$STATE/writer.py" << END
# plays Xray: opens the log once in append mode, one write per line. <log> <MB at once> <lines a second>
import os, sys, time
log, size, rate = sys.argv[1], int(sys.argv[2]) << 20, int(sys.argv[3])
line = "%09d 2026/01/01 00:00:00 from 192.0.2.1:50000 accepted tcp:example.com:443 [made-up -> direct] email: made-up-client %s\n"
fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
n = written = 0
while written <= size:
    block = "".join(line % (n + i + 1, "x" * 80) for i in range(5000)).encode()
    os.write(fd, block)
    n += 5000
    written += len(block)
open("$STATE/writing", "w").close()
start, first = time.time(), n
while True:
    while n - first < (time.time() - start) * rate:
        n += 1
        os.write(fd, (line % (n, "x" * 80)).encode())
    time.sleep(0.0005)
END

# shellcheck source=/dev/null
{ (. /etc/os-release; echo "$PRETTY_NAME, bash $BASH_VERSION"); logrotate --version 2>&1 | head -n 1; systemctl --version | head -n 1; } >> "$OUT/summary.txt"
# Three machines for each Ubuntu. Every one begins with X1, which installs the tools. X2 sets page 3 up for the tests behind it. tests/report.sh reads the names of the tests
declare -A GROUP_TESTS=(
  [logs]="X1 X2 X3 X4 X5 X6 X7 X8 X9 X10"
  [move]="X1 X11 X12 X13"
  [back]="X1 X14 X15 X16"
)
far_away
failed=0
for test in ${TESTS:-${GROUP_TESTS[$GROUP]}}; do
  echo "::group::$test"
  began=$EPOCHSECONDS
  set +e
  (
    set -eE
    trap 'echo "TEST: line $LINENO failed: $BASH_COMMAND"' ERR
    "$test"
    log_is_clean
  ) > "$OUT/$test.log" 2>&1
  code=$?
  set -e
  no_window >> "$OUT/$test.log" 2>&1 || code=1
  cat "$OUT/$test.log"
  echo "::endgroup::"
  if [ "$code" = 0 ]; then
    echo "$test OK $((EPOCHSECONDS - began))s" | tee -a "$OUT/summary.txt"
  else
    failed=1
    echo "$test FAILED $((EPOCHSECONDS - began))s" | tee -a "$OUT/summary.txt"
    { echo "--- last lines of $test"; tail -n 45 "$OUT/$test.log" | cut -c1-300; echo "--- the newest run in the file of the day"; last_run | tail -n 25 | cut -c1-300
      echo "--- S3"; tail -n 8 "$OUT/s3.log" | cut -c1-200; } >> "$OUT/details.txt" 2>&1 || true
    if [ "$test" = X1 ]; then echo "The other tests need what X1 makes: not run" | tee -a "$OUT/summary.txt"; break; fi
    end_hold
    rm -rf /root/fault /run/systemd/system/log-upload.service.d
    chattr -i "$UNITS.service" 2> /dev/null || true
    for folder in "$XRAY" /var/lib/log-upload; do if mountpoint -q "$folder"; then umount "$folder"; fi; done
    stop_s3
    start_s3
  fi
done
{ sha256sum "$HERE/../app-backup.sh" | sed 's|/.*/||'; dpkg-query -W age logrotate; } >> "$OUT/summary.txt"
exit "$failed"
