#!/usr/bin/env bash
# Tests app-backup.sh with a made-up app: real Docker, Postgres, Redis, Caddy and age; "rclone serve s3" plays S3.
# ONLY for the throwaway machine of GitHub Actions: it deletes Docker data and folders in /opt, /etc and /var/backups.
# The script under test is used only the way an operator uses it: through its menu in a terminal, or "backup".
# shellcheck disable=SC2317 # the tests are called by name at the end of the file
set -euo pipefail
export LC_ALL=C.UTF-8 # expect waits for Russian texts too

if [ "${GITHUB_ACTIONS:-}" != true ] || [ "$EUID" != 0 ]; then
  echo "Only for GitHub Actions, as root."
  exit 1
fi

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=/root/app-backup.sh
OUT=/tmp/app-backup-test       # results, read by the workflow
STATE=/root/app-backup-test    # keys and notes of the test, survives wipe()
SCREEN=$OUT/screen.txt         # what the operator has seen last
S3=/srv/test-s3
FOLDER=$S3/test-bucket/backups # the folder in "S3"
STORE=/var/backups/app-backup
NEVER=0001-01-01T00:00:00Z     # Docker's StartedAt of a container that was never started
GIT=git://127.0.0.1            # our "GitHub"
PLACE=/usr/local/sbin/app-backup            # where the schedule and the update need the script
UNIT=/etc/systemd/system/app-backup         # .service and .timer of the schedule
ALARM=/etc/profile.d/app-backup.sh          # the red line at the login
STAMP=/var/lib/systemd/timers/stamp-app-backup.timer # systemd's memory: when the timer has run last
LOGS=/var/log/app-backup       # two files for every run: a short part, which may go into a chat, and the full one
PASSWORD=quietriver            # of the made-up databases: small letters only, so nobody could tell by its look that it is one
SECRETS="AGE-SECRET-KEY-1[0-9A-Z]|test-key|test-secret|wrong-secret|made-up-token|made-up-secret|$PASSWORD" # in no part of the log
# In no short part either: where S3 is, how this server or another one is called, a typed address, a row of a client, and what programs say (MARK)
NOT_FOR_CHAT="test-bucket|top-bucket|my-backups|test-region|127\.0\.0\.1:9000|s3\.twcstorage|panel\.demo\.test|client[0-9]+@|secret-note|second-line|MARK-|sed: cannot|\b(x-)?bot-10?\b|\bpanel-1\b|new-server|srv-2025|$(hostname -s)"

# ---------- helpers ----------

menu() { # <wait for this text> <type this> ...: in a terminal without colours, where the script shows plain lines (with colours: see window).
  # "BACKUP <file>" stands for the two questions of a restore, which app and which of its backups. "КОПИЯ" is the same in Russian
  local rc=0 all=()
  while [ $# -gt 0 ]; do
    case $1 in
      BACKUP) all+=("Number: " "$(s3_number "$2")" "Number: " "$(number_of "$2")") ;;
      КОПИЯ) all+=("Номер: " "$(s3_number "$2")" "Номер: " "$(number_of "$2")") ;;
      *) all+=("$1" "$2") ;;
    esac
    shift 2
  done
  TERM=dumb expect "$HERE/menu.exp" "$SCRIPT" "${all[@]}" > "$SCREEN.raw" 2>&1 || rc=$?
  sed 's/\r\x1b\[K/\n/g; s/\x1b\[[0-9]*H//g; s/\r//g' "$SCREEN.raw" > "$SCREEN" # every update of the minutes becomes a line of its own
  cat "$SCREEN"
  return "$rc"
}

run_backup() { # [app]: without the menu; sets CODE
  set +e
  bash "$SCRIPT" backup "$@" > "$SCREEN" 2>&1
  CODE=$?
  set -e
  cat "$SCREEN"
}

screen_has() { grep -qF -- "$1" "$SCREEN"; }
screen_lacks() { if grep -qF -- "$1" "$SCREEN"; then return 1; fi; }

SETTINGS=("S3 address" http://127.0.0.1:9000 "S3 region" test-region "S3 bucket" test-bucket "Folder in" backups
  "S3 access key" test-key "S3 secret key" test-secret)

restore() { # <file> <key file> [<wait for> <type> ...]: menu 2; asks for S3 first on a new server, never for the public key
  local first=()
  grep -q '^S3_URL=h' /etc/app-backup/settings.conf || first=("${SETTINGS[@]}")
  menu "Choose: " 2 "${first[@]}" BACKUP "$1" "stays invisible" "$(cat "$2")" "${@:3}" "Choose: " 0
  with_key
}
with_key() { # the public key for the next backup, as if it had been typed on page 6. That is done in B0, M1 and by back_up
  sed -i "s/^AGE_KEY=''$/AGE_KEY=$(cat "$STATE/public")/" /etc/app-backup/settings.conf
}

restore_both() { # <answer for demo> <answer for web>: one after the other in one menu, the key is asked each time
  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" "$1" \
    "Choose: " 2 BACKUP "$(cat "$STATE/web")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Caddy web server now?" "$2"
  screen_has "OK demo: in place"
  screen_has "OK Caddy web server: in place"
}

title() { case $1 in admin) echo "Remnawave Admin" ;; web) echo "Caddy web server" ;; panel) echo "Remnawave panel" ;; sub) echo "Subscription Page" ;; bot) echo "Bedolaga bot" ;; *) echo "$1" ;; esac; }
label() { case $1 in admin) echo remnawave-admin ;; web) echo web-caddy ;; panel) echo remnawave-panel ;; sub) echo subscription-page ;; bot) echo bot-bedolaga ;; *) echo "$1" ;; esac; }

in_s3() { # lines "<date>_<time> <server> <app> <file>", newest first like the restore list: names of today and all older ones. <app> is the short name
  find "$FOLDER" -name '*.age' -printf '%f\n' | sed -nE -e 's/^([a-z0-9_-]+)_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})_([^_]+)\.tar\.gz\.age$/\2 \3 \1 &/p' \
    -e 's/^([A-Za-z0-9-]+)-([a-z0-9_]+)-([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})\.tar\.gz\.age$/\3-\4-\5_\6-\7-\8 \1 \2 &/p' |
    sed -E 's/^(\S+ \S+) (admin-remnawave|remnawave-admin) /\1 admin /; s/^(\S+ \S+) (panel-remnawave|remnawave-panel) /\1 panel /; s/^(\S+ \S+) subscription-page /\1 sub /
      s/^(\S+ \S+) web-caddy /\1 web /; s/^(\S+ \S+) bot-bedolaga /\1 bot /' | sort -r
}
path_of() { find "$FOLDER" -name "$1" | grep .; } # <file>: in the folder of its app, or without a folder like the files of earlier versions
by_time() { in_s3 | cut -d' ' -f4; }
app_of() { in_s3 | awk -v file="$1" '$4 == file { print $3 }' | grep .; } # <file>
s3_apps() { in_s3 | cut -d' ' -f3 | sort -u; }                            # as the restore asks for them
s3_number() { s3_apps | grep -nx "$(app_of "$1")" | cut -d: -f1; }        # <file>: the number of its app there
number_of() { in_s3 | awk -v app="$(app_of "$1")" -v file="$1" '$3 == app { n++; if ($4 == file) print n }' | grep .; } # <file>: its number among the backups of its app
newest() { in_s3 | awk -v app="$1" '$3 == app && !n++ { print $4 }' | grep .; } # <app>
minute_of() { # <file> [:%S]: its time as on the page, on the clock of this machine
  local time
  time=$(in_s3 | awk -v file="$1" '$4 == file { print substr($1, 1, 10), substr($1, 12, 2) ":" substr($1, 15, 2) ":" substr($1, 18, 2) }' | grep .)
  date -d "$time UTC" "+%d.%m.%Y %H:%M${2:-}"
}
second_of() { minute_of "$1" :%S; } # <file>: as in the list of a restore and in its heading
SIZE='[0-9.]+ [KMG]?B'
on_page() { grep -E "^$(title "$1") +$(minute_of "$2")( \([A-Z]+\))? · $SIZE$"; } # <app> <file>: the line of the app names this backup
listed() { # <app>: opens its list at a restore, and goes back
  menu "Choose: " 2 "Number: " "$(s3_apps | grep -nx "$1" | cut -d: -f1)" "Number: " 0 "Choose: " 0
}
app_number() { sed -nE 's/^\[([a-z0-9_]+)\]$/\1/p' /etc/app-backup/apps.conf | grep -nx "$1" | cut -d: -f1; } # <app>: at the question what to save

counted() { # <app> <file>: the page takes this file for the newest backup of the app, and the restore list shows it
  listed "$1"
  on_page "$1" "$2" < "$SCREEN"
  grep -qE "^ +$(number_of "$2")  $(second_of "$2") +$SIZE  [A-Za-z0-9-]+$" "$SCREEN"
}

# ---------- the log: page 7 and its files ----------

short_part() { find "$LOGS" -name '*.log' ! -name '*.full.log' | sort | tail -n 1; } # of the newest run: what page 7 prints first
full_part() { local file; file=$(short_part); echo "${file%.log}.full.log"; }
in_full() { grep -F -- "$1" "$(full_part)"; }
only_full() { # <text>: the newest run has it, but not in the part for the chat
  in_full "$1"
  if grep -F -- "$1" "$(short_part)"; then return 1; fi
}
nowhere() { if grep -rF -- "$1" "$LOGS"; then return 1; fi; } # <text>: no run has it, in no part
run_is() { # <kind> <last line>: the newest run, in both parts
  local file
  for file in "$(short_part)" "$(full_part)"; do
    [[ $(head -n 1 "$file") =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}\ \ "$1"$ ]]
    [ "$(tail -n 1 "$file")" = "$2" ]
  done
}
failed_command() { # <name> <code, a pattern> <text of its message>: the part for the chat names exactly this command and its code, the message stands only in the full one
  grep -E "^[0-9:]{8}    $1: (code|код) ($2), [0-9]+ (s|с)$" "$(short_part)"
  only_full "$3"
}
log_is_clean() { # after every test, and before the log is gone with everything else
  local found=""
  [ -d "$LOGS" ] || return 0
  if grep -raE -- "$SECRETS" "$LOGS"; then found="a secret"; fi
  if grep -raE --exclude='*.full.log' -- "$NOT_FOR_CHAT" "$LOGS"; then found+=" something that must not go into a chat"; fi
  if grep -ravE --exclude='*.full.log' '^[0-9]{2}:[0-9]{2}:[0-9]{2}  |^(OK|FAILED .+)$' "$LOGS"; then found+=" a line that is not one of the script"; fi
  [ -n "$found" ] || return 0
  echo "TEST: in the log: $found"
  mv "$LOGS" "$OUT/log-$EPOCHREALTIME" # so that the next tests do not find it again
  return 1
}

english() { # what an install command for the English version would do: nothing but the language is set
  install -d -m 700 /etc/app-backup
  echo MENU_LANG=en > /etc/app-backup/settings.conf
}

start_s3() { # [--read-only]
  setsid rclone serve s3 "$@" --dir-cache-time 1s --addr 127.0.0.1:9000 --auth-key test-key,test-secret "$S3" >> "$OUT/s3.log" 2>&1 &
  wait_for curl -s -o /dev/null http://127.0.0.1:9000/
}

wait_for() { # <command>: up to 60 seconds, or WAIT
  for _ in $(seq "${WAIT:-60}"); do
    if "$@" > /dev/null 2>&1; then return 0; fi
    sleep 1
  done
  echo "waited ${WAIT:-60} seconds for: $*"
  return 1
}

sql() { docker exec -i demo_db psql -U demo_user -d demo_base -XAt -v ON_ERROR_STOP=1 -c "$1" < /dev/null; }
rows() { sql "select md5(string_agg(c::text, ',' order by id)) || ' ' || count(*) from clients c"; }
started_at() { docker container inspect -f '{{.Name}} {{.Id}} {{.State.StartedAt}}' "$@"; }

files_of() { # <folder relative to /> ...: names, types, rights, owners, links and contents; not the skipped contents, not .git
  local but=('(' -path 'opt/demo/logs/*' -o -path 'opt/demo-files/node_modules/*' -o -path 'opt/code-a/logs/*' -o -path 'opt/code-*/.git' \
    -o -path 'opt/remnawave-admin/logs/*' -o -path 'opt/remnawave-admin/backups/*' -o -path 'opt/remnawave-admin/update/*' ')')
  (
    cd /
    find "$@" "${but[@]}" -prune -o -printf '%p %y %m %U:%G %l\n'
    find "$@" "${but[@]}" -prune -o -type f -exec sha256sum {} +
  ) | sort
}

docker_lists() { # everything Docker has, also volumes without a name
  { docker container ls -aq; docker volume ls -q; docker network ls -q; } | sort
}

no_schedule() { # as if page 5 had never been used
  systemctl disable -q --now app-backup.timer || true
  systemctl stop app-backup.service || true
  systemctl clean --what=state app-backup.timer || true
  rm -rf "$UNIT.timer" "$UNIT.service" "$UNIT.service.d" "$ALARM"
  systemctl daemon-reload
  systemctl reset-failed app-backup.service 2> /dev/null || true
  umount /proc/uptime 2> /dev/null || true # see uptime_is
}

wipe() { # like a new server: apps, settings, local copies and the log are gone, S3 stays
  log_is_clean
  if [ -e "$UNIT.service" ]; then no_schedule; fi
  docker container ls -aq --filter name=demo_ --filter name=code_ --filter name=remnawave | xargs -r docker container rm -f -v
  docker volume ls -q | { grep -E '^(demo_|web_|bot_|remnawave-db-data$|remnawave-admin_)' || true; } | xargs -r docker volume rm
  docker volume prune -f # those without a name: "rm -v" leaves them if Compose has made the container anew in the meantime
  docker network ls -q --filter name=demo_net --filter name=code-a_default --filter name=remnawave --filter name=mix_default |
    xargs -r docker network rm
  rm -rf /opt/demo /opt/demo-files /opt/web /opt/code-* /opt/m1 /opt/mix /opt/n-* /opt/caddy /opt/remnawave /opt/remnawave-admin /opt/bedolaga-cabinet /etc/app-backup /var/backups/app-backup /var/log/app-backup
  english
  docker_lists > "$STATE/lists"
}

nothing_of_demo() { # after wipe() and a failed restore
  docker_lists | diff "$STATE/lists" -
  [ -z "$(docker container ls -aq --filter name=demo_)" ]
  [ -z "$(docker volume ls -q --filter name=demo_)" ]
  [ -z "$(docker network ls -q --filter name=demo_net)" ]
  [ ! -e /opt/demo ]
  [ ! -e /opt/demo-files ]
  [ ! -e "$STORE/work" ]
}

no_plain_files() { # the script leaves only encrypted files, its last step and code that everybody can get, see G6. The log lies elsewhere
  [ -z "$(find "$STORE" -mindepth 1 -name 'code%*' -prune -o ! -name '*.tar.gz.age' ! -name .result -print)" ]
}

https_page() { curl -sS --fail --cacert "$STATE/cert.pem" --resolve demo.test:8443:127.0.0.1 "https://demo.test:8443$1"; }
serial() { openssl s_client -connect 127.0.0.1:8443 -servername demo.test < /dev/null 2> /dev/null | openssl x509 -noout -serial; }

# ---------- tests ----------

B0() { # first start, tools, settings, and the made-up apps
  local same secret
  mkdir -p "$FOLDER"
  english
  menu "Choose: " 0
  screen_has "OK tools: installed"
  run_is "installing of tools" OK
  grep -qx "App Backup  v[0-9.]*" "$SCREEN" # the heading, without the name of the server
  static Apps
  grep -qx "Apps         none found. A new server? Restore: 2" "$SCREEN" # apps that it knows: see L1
  grep -qx "Not saved    nothing" "$SCREEN"
  grep -qx "Node logs    no node on this server" "$SCREEN"
  grep -qx "Schedule     off, choose 5" "$SCREEN"
  grep -qx "Copies       3 newest backups on the server, all in S3" "$SCREEN"
  grep -qx "Encryption   no key yet, choose 6" "$SCREEN"
  grep -qx "Upload       S3 is not set up yet, choose 4" "$SCREEN"
  grep -qx "Used in S3   unknown without S3" "$SCREEN"
  grep -qx "Update       not checked, GitHub did not answer" "$SCREEN"
  grep -qE "^Server disk  [0-9]+ of [0-9]+ GB \([0-9]+%\) · [0-9]+ GB free$" "$SCREEN"
  rclone version | grep -x 'rclone v1.76.0' > /dev/null # "grep -q" stops reading at once, and rclone would fail while it still writes
  start_s3
  age-keygen -o "$STATE/key.txt"
  age-keygen -o "$STATE/other.txt"
  age-keygen -y "$STATE/key.txt" > "$STATE/public"

  cp -r "$HERE/demo" /opt/demo
  printf 'DB_USER=demo_user\nDB_PASSWORD=%s\nDB_NAME=demo_base\n' "$PASSWORD" > /opt/demo/.env
  chmod 600 /opt/demo/.env
  ln -s www /opt/demo/current
  echo "belongs to another user" > /opt/demo/own.txt
  chown 1234:1235 /opt/demo/own.txt
  chmod 640 /opt/demo/own.txt
  install -d -o 1000 -g 1000 /opt/demo/logs
  mkdir -p /opt/demo-files/dist /opt/demo-files/node_modules/big
  echo "page from the backup" > /opt/demo-files/dist/index.html
  echo "not needed" > /opt/demo-files/node_modules/big/file
  (cd /opt/demo && docker compose up -d --build)
  sql "create table clients (id serial primary key, email text not null unique, paid int)"
  sql "insert into clients (email, paid) select 'client' || g || '@example.invalid', g * 10 from generate_series(1, 1000) g"
  sql "create view payers as select * from clients where paid > 500"
  docker exec demo_redis redis-cli set dialog unfinished

  cp -r "$HERE/web" /opt/web
  (cd /opt/web && docker compose create)
  local data
  data=$(docker volume inspect -f '{{.Mountpoint}}' web_data)
  mkdir "$data/test"
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=demo.test -addext subjectAltName=DNS:demo.test \
    -keyout "$data/test/key.pem" -out "$data/test/cert.pem"
  cp "$data/test/cert.pem" "$STATE/cert.pem"
  (cd /opt/web && docker compose up -d)
  wait_for https_page /app/
  serial > "$STATE/serial"

  cat > /etc/app-backup/apps.conf << 'EOF'
[demo]
copy = /opt/demo /opt/demo-files
start = /opt/demo
db = demo_db
volumes = demo_redis_data
skip = /opt/demo/logs /opt/demo-files/node_modules

[web]
copy = /opt/web
start = /opt/web
volumes = web_data
EOF
  # Restore on a new server with a wrong bucket name: it is asked again and never used, Ctrl-C saves nothing
  menu "Choose: " 2 "S3 address" http://127.0.0.1:9000 "S3 region" "" "S3 bucket" "Wrong Bucket" "Folder in" backups \
    "S3 access key" test-key "S3 secret key" test-secret "S3 address" CTRL-C || true
  screen_has "NOT saved, please correct: bucket. Ctrl-C = stop."
  screen_lacks "S3 did not answer"
  screen_lacks "S3 did NOT answer"
  screen_lacks "Public age key" # a restore does not need it
  screen_lacks "What to restore?"
  screen_lacks "TEST:"
  [ "$(grep -c "^\(S3_[A-Z]*\|AGE_KEY\)=''$" /etc/app-backup/settings.conf)" = 7 ] # nothing was added

  menu "Choose: " 4 "Choose: " 1 "${SETTINGS[@]}" "Choose: " 6 "Choose: " 1 "Public age key" age1wrong "Public age key" "$(cat "$STATE/public")" "Choose: " 0
  screen_has "S3 answers. Wrote and read a file in test-bucket/backups"
  screen_has "NOT saved: this is not a public age key. It begins with age1. Ctrl-C = stop."
  grep -qxE 'Saved: age1.{4}\.\.\..{4}' "$SCREEN"
  screen_lacks "Backups and logs of before open only" # there are none yet
  [ -s "$FOLDER/app-backup-test.txt" ]
  screen_lacks test-secret
  run_is "encryption key" OK

  # the PRIVATE key at the question for the public one, alone and as the whole key file: it is refused and forgotten.
  # Looks at the raw output, with everything the terminal has shown. The key from before stays
  secret=$(grep AGE-SECRET-KEY "$STATE/key.txt")
  same=("S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" "" "S3 access key" "" "S3 secret key" "")
  sed -i "s/^AGE_KEY=.*/AGE_KEY=''/" /etc/app-backup/settings.conf
  cp /etc/app-backup/settings.conf "$STATE/settings"
  menu "Choose: " 4 "Choose: " 1 "S3 address" "" "S3 region" $'test-region\nspill-1\nspill-2' "${same[@]:4}" "Choose: " 6 "Choose: " 1 "Public age key" "$secret" \
    "Public age key" "$(cat "$STATE/key.txt")" "Public age key" "$(cat "$STATE/public")" "Choose: " 6 "Choose: " 1 "Public age key" "$secret" "Public age key" "" "Choose: " 0
  [ "$(grep -cxF "NOT saved: this is not a public age key. It begins with age1. Ctrl-C = stop." "$SCREEN")" = 3 ]
  [ "$(grep -cF "Public age key (age1...) []:" "$SCREEN")" = 3 ] # no line of the key file has become an answer
  [ "$(grep -cF "Public age key (age1...) [saved]:" "$SCREEN")" = 2 ]
  screen_has "The key is the same as before."
  screen_has "S3 bucket [test-bucket]:" # nor the lines after the region
  [ "$(shown "$secret")" = 0 ]
  sed "s/^AGE_KEY=.*/AGE_KEY=$(cat "$STATE/public")/" "$STATE/settings" | diff - /etc/app-backup/settings.conf
  if grep -rlF -- "${secret:0:20}" /etc/app-backup "$STORE" "$LOGS"; then return 1; fi
  run_is "encryption key" "FAILED -"
  grep -F "NOT saved: this is not a public age key." "$(short_part)"

  # the same look at the version before finds it twice, so it would notice. Not into the log: B4 looks for the key there
  old_version f48a085 > /root/old.sh
  SCRIPT=/root/old.sh menu "Choose: " 3 "Choose: " 1 "${same[@]}" "Public age key" "$secret" "${same[@]}" "Public age key" CTRL-C > /dev/null || true
  [ "$(shown "$secret")" = 2 ]

  # another key: the script says what that means for the backups of before
  menu "Choose: " 6 "Choose: " 1 "Public age key" "$(age-keygen -y "$STATE/other.txt")" "Choose: " 6 "Choose: " 1 "Public age key" "$(cat "$STATE/public")" "Choose: " 0
  [ "$(grep -cx "Backups and logs of before open only with the earlier private key. Do not throw it away." "$SCREEN")" = 2 ]
  grep -qxF "AGE_KEY=$(cat "$STATE/public")" /etc/app-backup/settings.conf
}
shown() { { grep -oF -- "${1:0:20}" "$SCREEN.raw" || true; } | wc -l; } # <key>: how often the terminal has shown its beginning

B1() { # backup, wipe, restore without starting
  local files_before rows_before
  files_before=$(files_of opt/demo opt/demo-files)
  rows_before=$(rows)
  started_at demo_db demo_redis demo_app demo_web > "$STATE/started"
  menu "Choose: " 1 "(Enter = all): " "" "Choose: " 0
  screen_has "OK demo: "
  screen_has ", 1 tables, "
  screen_has "OK Caddy web server: "
  screen_has "  in S3: test-bucket/backups/demo/$(newest demo)"
  screen_has "  in S3: test-bucket/backups/web-caddy/$(newest web)"
  grep -qx "Done, everything is saved." "$SCREEN"
  screen_has "  on this server: $STORE"
  started_at demo_db demo_redis demo_app demo_web | diff "$STATE/started" - # the backup restarts nothing
  no_plain_files
  run_is "backup by hand" OK
  only_full "$(newest demo)" # with its place in S3, so it holds the name of the server too
  grep -E '^[0-9:]{8}  OK demo: ' "$(short_part)"
  newest demo > "$STATE/demo"
  newest web > "$STATE/web"
  wipe

  cp -r "$HERE/demo" "$STATE/old" # an image with the same name, but from another version
  echo "marker of an OLD image" > "$STATE/old/www/index.html"
  docker build -t demo-app "$STATE/old"

  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" ""
  cp "$SCREEN" "$STATE/screen-b1"
  screen_has "OK demo: in place, not started, 1 tables"
  docker container cp demo_app:/app/www/index.html "$STATE/marker"
  grep -qx 'marker from the backup' "$STATE/marker"
  diff <(echo "$files_before") <(files_of opt/demo opt/demo-files)
  [ -z "$(find /opt/demo/logs /opt/demo-files/node_modules -mindepth 1)" ]
  [ "$(stat -c '%u:%g %a' /opt/demo/logs)" = "1000:1000 755" ]
  [ "$(docker container inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Destination}}{{end}}{{end}}' demo_app)" = /app/cache ]
  no_plain_files
  grep -qx '\[demo\]' /etc/app-backup/apps.conf # the new server can make backups at once

  for _ in before after; do # a restart of Docker must not start the app either
    [ "$(docker container inspect -f '{{.State.StartedAt}}' demo_app)" = "$NEVER" ]
    [ "$(docker container inspect -f '{{.State.StartedAt}}' demo_redis)" = "$NEVER" ]
    [ -z "$(docker container ls -q --filter name=demo_)" ]
    systemctl restart docker
    wait_for docker info
    sleep 5
  done
  docker start demo_db
  wait_for docker exec demo_db pg_isready -h 127.0.0.1 -U demo_user -d demo_base
  [ "$(rows)" = "$rows_before" ]
}

B2() { # the order of a real move: demo stays off, web starts, demo starts last
  wipe
  restore_both "" start
  wait_for https_page /
  [ "$(https_page /)" = "page from the backup" ]
  serial | diff "$STATE/serial" -
  [ "$(docker container inspect -f '{{.State.StartedAt}}' demo_app)" = "$NEVER" ]
  bash -c "$(grep -o 'cd /opt/demo && docker compose up -d' "$SCREEN")" # the command from the screen
  wait_for https_page /app/
  [ "$(https_page /app/)" = "marker from the backup" ]
  [ "$(stat -c %u /opt/demo/logs/app.log)" = 1000 ]
  [ "$(docker exec demo_redis redis-cli get dialog)" = unfinished ]
  docker restart demo_redis
  wait_for docker exec demo_redis redis-cli ping
  [ "$(docker exec demo_redis redis-cli config get appendonly | tail -n 1)" = yes ]
  [ "$(docker exec demo_redis redis-cli get dialog)" = unfinished ]
}

B3() { # every failed backup says so and leaves nothing unencrypted
  local uploaded local_copies start
  wipe
  restore_both start start
  uploaded=$(by_time)

  docker stop demo_db
  run_backup
  docker start demo_db
  [ "$CODE" = 1 ]
  screen_has "FAILED demo, step: dump the database, exit code 1"
  screen_has "Details: item 7, the first line."
  run_is "backup by hand" "FAILED demo"
  failed_command "pg_dump in demo_db" 1 "is not running"
  screen_lacks "OK demo"
  screen_has "OK Caddy web server: " # the other app is still saved
  no_plain_files
  uploaded=$(by_time)

  mv /opt/demo-files /opt/demo-files.away
  run_backup demo
  mv /opt/demo-files.away /opt/demo-files
  [ "$CODE" = 1 ]
  screen_has "Not all folders of the list could be read."
  screen_has "FAILED demo, step: pack and encrypt"
  failed_command tar 2 "Cannot stat"
  no_plain_files

  cp /opt/demo/docker-compose.yml "$STATE/compose"
  echo "not: [valid" >> /opt/demo/docker-compose.yml # the app runs on, but no restore could use this file
  run_backup demo
  cp "$STATE/compose" /opt/demo/docker-compose.yml
  unreadable demo

  cp /etc/app-backup/settings.conf "$STATE/settings"
  sed -i 's/^AGE_KEY=age1.../AGE_KEY=age1qqq/' /etc/app-backup/settings.conf
  run_backup demo
  cp "$STATE/settings" /etc/app-backup/settings.conf
  [ "$CODE" = 1 ]
  screen_has "The backup could not be encrypted."
  failed_command age 1 "age: error:"
  screen_lacks "OK demo"
  no_plain_files
  [ -z "$(find "$STORE" -name '*demo*')" ] # no local file from a failed run
  [ "$(by_time)" = "$uploaded" ]             # and nothing new in S3

  pkill -f 'rclone serve s3'
  start=$SECONDS
  run_backup demo
  start=$((SECONDS - start))
  start_s3
  [ "$start" -lt 180 ] # the operator does not wait forever for the bad news
  [ "$CODE" = 1 ]
  screen_has "FAILED demo, step: upload to S3"
  failed_command "rclone copyto" "[1-9]" "connection refused"
  no_plain_files
  local_copies=$(find "$STORE" -name 'demo_*.tar.gz.age')
  [ "$(wc -l <<< "$local_copies")" = 1 ]
  age -d -i "$STATE/key.txt" "$local_copies" | tar -tz > /dev/null
  [ "$(by_time)" = "$uploaded" ]

  # one byte less than 1 GB is free: no backup, and nothing that is there is lost. With exactly 1 GB there is one
  mkdir -p /root/fault
  # shellcheck disable=SC2016 # for the shell of the stand-in
  printf '#!/bin/sh\ncase "$*" in *-B1*) printf "Avail\\n%%s\\n" "$AVAIL" ;; *) exec /usr/bin/df "$@" ;; esac\n' > /root/fault/df
  chmod 755 /root/fault/df
  run_backup web
  uploaded=$(by_time)
  local_copies=$(find "$STORE" -name '*.age' | sort)
  sleep 1 # another second = another file name
  AVAIL=1073741823 PATH=/root/fault:$PATH run_backup web
  [ "$CODE" = 1 ]
  screen_has "Less than 1 GB is free: no backup was made"
  screen_has "FAILED Caddy web server, step: read the list"
  no_plain_files
  [ "$(find "$STORE" -name '*.age' | sort)" = "$local_copies" ]
  [ "$(by_time)" = "$uploaded" ]
  AVAIL=1073741824 PATH=/root/fault:$PATH run_backup web
  [ "$CODE" = 0 ]
  [ "$(by_time | wc -l)" = $(($(wc -l <<< "$uploaded") + 1)) ]
  rm /root/fault/df

  for _ in 1 2 3 4; do sleep 1; run_backup web; done # another second = another file name
  [ "$CODE" = 0 ]
  [ "$(find "$STORE" -name 'web-caddy_*.tar.gz.age' | wc -l)" = 3 ]
}

unreadable() { # <app>: what run_backup must say if Docker cannot read its Compose file
  [ "$CODE" = 1 ]
  screen_has ": Docker cannot read the Compose file."
  screen_has "FAILED $(title "$1"), step: note containers, volumes and versions, exit code 1"
  screen_lacks "OK $(title "$1")"
  no_plain_files
  # what Compose has said can hold lines of .env, so it is in no part. The log names the command that shows it
  grep -E '^[0-9:]{8}    docker compose config: code [1-9][0-9]*, [0-9]+ s$' "$(short_part)"
  grep -E '^[0-9:]{8}    This shows the reason: cd /[^ ]+ && docker compose config -q$' "$(short_part)"
}

B4() { # wrong key, cut-off file, and the whole key file pasted
  local good cut secret
  good=$(cat "$STATE/demo")
  secret=$(grep AGE-SECRET-KEY "$STATE/key.txt")
  wipe
  restore "$good" "$STATE/other.txt"
  screen_has "FAILED demo, step: decrypt and check the whole file"
  nothing_of_demo

  cut=demo_2099-12-31_23-59-59_${good##*_}
  head -c -5000 "$(path_of "$good")" > "$FOLDER/$cut"
  sleep 2 # our "S3" remembers its last listing for one second
  restore "$cut" "$STATE/key.txt"
  rm -f "$FOLDER/$cut"
  sleep 2
  screen_has "FAILED demo, step: decrypt and check the whole file"
  nothing_of_demo

  # three lines of the key file and one more line: "start" must not reach the question about starting
  [ "$(wc -l < "$STATE/key.txt")" = 3 ]
  { cat "$STATE/key.txt"; echo start; } > "$STATE/long-paste.txt"
  restore "$good" "$STATE/long-paste.txt" "Start demo now?" ""
  screen_has "OK demo: in place, not started"
  screen_lacks "$secret"
  screen_lacks "${secret:0:30}"
  if grep -rlF -- "$secret" /etc/app-backup "$STORE" "$LOGS" /opt/demo /opt/demo-files "$OUT"; then return 1; fi

  # a second try in the same menu, and one after a wrong paste: the hidden question comes again each time,
  # so a pasted key never meets a visible prompt
  wipe
  restore "$good" "$STATE/key.txt" "start only the database" CTRL-C \
    "Choose: " 2 BACKUP "$good" "stays invisible" "AGE-SECRET-KEY-1TOO-SHORT" \
    "stays invisible" "$secret" "Start demo now?" ""
  screen_has "This is not a private age key."
  screen_lacks TOO-SHORT
  screen_has "FAILED demo, step: start only the database"
  screen_has "OK demo: in place, not started"
  screen_lacks "${secret:0:30}"

  # the end of input at the hidden question ends the script, and the keyboard is visible again
  printf 'bash %s; echo "exit $?"; stty -a | grep -ow -- "-*echo"\n' "$SCRIPT" > /root/then.sh
  SCRIPT=/root/then.sh menu "Choose: " 2 BACKUP "$good" "stays invisible" "EOF "
  [ "$(tail -n 2 "$SCREEN" | xargs)" = "exit 1 echo" ]
  # a keyboard that is gone, without the signal that usually ends the script: it does not ask forever
  printf 'trap "" HUP\nexec bash %s\n' "$SCRIPT" > /root/nohup.sh
  SCRIPT=/root/nohup.sh menu "Choose: " 2 BACKUP "$good" "stays invisible" HANGUP
  nobody_left
}

B5() { # the load fails after rows are in; nothing stays, no row on the screen or in the part for the chat, the next restore works
  local bad_role bad_row
  wipe
  restore_both start start
  sql "create role extra_role"
  sql "grant select on clients to extra_role"
  run_backup demo
  [ "$CODE" = 0 ]
  bad_role=$(newest demo)
  sql "revoke select on clients from extra_role"
  sql "create function allowed() returns boolean language sql as \$\$ select coalesce(current_setting('demo.allowed', true), 'no') = 'yes' \$\$"
  sql "create table zz_notes (id int, note text, check (public.allowed()))"
  sql "set demo.allowed = 'yes'; insert into zz_notes values (1, E'secret-note-4711\\nsecond-line-4712')" # the message of Postgres has this line break too
  sleep 1 # another second = another file name
  run_backup demo
  [ "$CODE" = 0 ]
  bad_row=$(newest demo)
  [ "$bad_role" != "$bad_row" ]

  wipe
  restore "$bad_role" "$STATE/key.txt"
  screen_has "FAILED demo, step: load the database, exit code 1"
  screen_has "All removed. Restore can be repeated."
  run_is restore "FAILED demo"
  failed_command "pg_restore in demo_db" 1 'role "extra_role" does not exist'
  nothing_of_demo

  restore "$bad_row" "$STATE/key.txt"
  screen_has "FAILED demo, step: load the database, exit code 1"
  screen_lacks secret-note
  screen_lacks second-line
  screen_lacks zz_notes
  menu "Choose: " 0
  failed_command "pg_restore in demo_db" 1 secret-note-4711 # a text that must stay on the server, still there after a new start
  only_full second-line-4712
  grep -E '^second-line-4712' "$(full_part)" # a line without any mark: no filter could know it
  only_full zz_notes
  [ "$(stat -c '%u %a' "$LOGS" "$(short_part)" "$(full_part)" | paste -sd,)" = "0 700,0 600,0 600" ]
  nothing_of_demo

  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" ""
  screen_has "OK demo: in place, not started, 1 tables"
}

B6() { # an app that is already there is never touched
  local before
  wipe
  restore_both start start
  before=$(started_at demo_db demo_redis demo_app demo_web; files_of opt/demo opt/demo-files; rows)
  restore "$(cat "$STATE/demo")" "$STATE/key.txt"
  screen_has "Already here, nothing was changed: "
  screen_has "FAILED demo, step: check that this app is not on the server yet"
  diff <(echo "$before") <(started_at demo_db demo_redis demo_app demo_web; files_of opt/demo opt/demo-files; rows)

  docker container rm -f demo_app demo_redis demo_db demo_web
  docker volume rm demo_redis_data
  docker network rm demo_net
  rm -rf /opt/demo /opt/demo-files
  restore "$(cat "$STATE/demo")" "$STATE/key.txt"
  grep -qx '  Already here, nothing was changed: volume demo_db_data' "$SCREEN"
  docker volume inspect demo_db_data
  [ ! -e /opt/demo ]
  [ -z "$(docker container ls -aq --filter name=demo_)" ]

  systemctl stop docker.socket docker # no answer from Docker is not the same as "nothing is here"
  restore "$(cat "$STATE/demo")" "$STATE/key.txt"
  systemctl start docker
  screen_has "Docker does not answer. Nothing was changed."
  [ ! -e /opt/demo ]
}

B7() { # a second start while the menu is open
  menu "Choose: " SECOND-START
  screen_has "SECOND START: app-backup is already running."
}

B8() { # interrupted restores, a cleanup that cannot finish, and a failed restore of web after demo
  local bad_web before again=/root/again
  # Bash can lose a Ctrl-C, about 1 of 80 just when "docker start" ends. So here it is pressed up to three times, a second apart, until the script reacts.
  # A copy of menu.exp, only for this test
  mkdir -p "$again"
  cat > "$again/menu.exp" << 'EOF'
proc press {} {
  foreach n {1 2 3} {
    send "\003"
    expect -timeout 1 -ex "remove what this restore has created" { puts "\nCTRL-C, presses needed: $n"; return } -ex "FAILED " { puts "\nCTRL-C, presses needed: $n"; return }
  }
  puts "\nCTRL-C, presses needed: more than 3"
}
EOF
  sed 's/^      send "\\003"$/      press/' "$HERE/menu.exp" >> "$again/menu.exp"
  [ "$(grep -cx '      press' "$again/menu.exp")" = 2 ]
  pressed() { grep '^CTRL-C, presses needed: [123]$' "$SCREEN" | sed "s/^/B8, $1: /" | tee -a "$OUT/summary.txt"; } # <which one>
  # shellcheck disable=SC2016 # for the stand-in, which loses the first two
  printf 'n=0\ntrap "n=\$((n + 1))" INT\necho "fill the volumes"\nuntil [ "$n" = 3 ]; do sleep 0.1; done\necho "remove what this restore has created"\n' > "$again/deaf.sh"
  SCRIPT=$again/deaf.sh HERE=$again menu "fill the volumes" CTRL-C
  [ "$(pressed "a stand-in that loses two")" = "B8, a stand-in that loses two: CTRL-C, presses needed: 3" ]

  wipe
  restore_both start start
  # web gets a second container whose name is already taken by demo: created halfway, then an error
  sed -i 's/^services:$/&\n  extra:\n    image: redis:7.4.7-alpine@sha256:02f2cc4882f8bf87c79a220ac958f58c700bdec0dfb9b9ea61b62fb0e8f1bfcf\n    container_name: demo_redis/' /opt/web/docker-compose.yml
  run_backup web
  [ "$CODE" = 0 ]
  bad_web=$(newest web)

  wipe
  HERE=$again restore "$(cat "$STATE/demo")" "$STATE/key.txt" "start only the database" CTRL-C
  pressed "in the step"
  screen_has "All removed. Restore can be repeated."
  screen_has "FAILED demo, step: start only the database"
  nothing_of_demo

  menu "Choose: " 2 BACKUP "$(cat "$STATE/demo")" "stays invisible" "$(cat "$STATE/key.txt")" \
    "build and create the containers" HANGUP
  sleep 1
  flock -w 120 /run/app-backup.lock true # the script still cleans up without its terminal
  nothing_of_demo

  # a foreign container sits in the network of demo: the network cannot be removed, and the script must say so
  HERE=$again restore "$(cat "$STATE/demo")" "$STATE/key.txt" "fill the volumes" \
    "CTRL-C after docker run -d --name guest --network demo_net redis:7-alpine"
  pressed "with a foreign container"
  screen_has "NOT all could be removed. Reinstall this server before the next try."
  failed_command "docker network rm" 1 "active endpoints"
  restore "$(cat "$STATE/demo")" "$STATE/key.txt"
  grep -qx '  Already here, nothing was changed: network demo_net' "$SCREEN"
  [ "$(docker container inspect -f '{{.State.Running}}' guest)" = true ] # it is not ours, so it was not touched
  docker container rm -f guest
  docker network rm demo_net

  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" ""
  before=$(started_at demo_db demo_redis demo_app; files_of opt/demo opt/demo-files; docker_lists)
  restore "$bad_web" "$STATE/key.txt"
  screen_has "FAILED Caddy web server, step: build and create the containers"
  screen_has "All removed. Restore can be repeated."
  [ ! -e /opt/web ]
  [ -z "$(docker container ls -aq --filter name=demo_web)" ]
  [ -z "$(docker volume ls -q --filter name=web_data)" ]
  diff <(echo "$before") <(started_at demo_db demo_redis demo_app; files_of opt/demo opt/demo-files; docker_lists)

  restore "$(cat "$STATE/web")" "$STATE/key.txt" "Start Caddy web server now?" start
  screen_has "OK Caddy web server: in place and started"
  wait_for https_page /

  # Docker hangs from the middle of a restore on: the cleanup still comes to an end and says the truth
  wipe
  sed 's/timeout -s KILL 60 docker/timeout -s KILL 5 docker/' "$SCRIPT" > /root/short.sh
  grep -q 'timeout -s KILL 5 docker' /root/short.sh
  HERE=$again SCRIPT=/root/short.sh restore "$(cat "$STATE/demo")" "$STATE/key.txt" "start only the database" "CTRL-C after systemctl kill -s STOP docker.service"
  systemctl kill -s CONT docker.service
  pressed "while Docker hangs"
  screen_has "NOT all could be removed. Reinstall this server before the next try."
  screen_lacks "All removed."
  wait_for docker info
  sleep 5
}

B9() { # Ctrl-C at 500 random moments of a restore with made-up programs: Bash can lose the EXIT trap of a shell that is hit just when a command starts
  bash "$HERE/interrupt.sh" "$SCRIPT" 500
}

# ---------- code from Git ----------

start_git() {
  setsid git daemon --base-path=/srv/test-git --export-all --reuseaddr --listen=127.0.0.1 /srv/test-git >> "$OUT/git.log" 2>&1 &
  wait_for git ls-remote "$GIT/code"
}

stop_git() {
  pkill -f 'git-daemon|git daemon'
  sleep 1
}

commit_all() { git -c user.name=test -c user.email=test@example.invalid commit -q -m "$1"; }
as_root() { git -c safe.directory='*' "$@"; } # one checkout belongs to another user
old_version() { cat "$HERE/older/$1.sh"; } # <name>: a program of before, whose backups this one must still restore. The names are commits of a history that is not here

# "git status" also marks a file whose size differs from its last checkout although Git sees no change in it (app/crlf.txt).
# That mark is gone after a new checkout, so the changes are compared by content. files_of compares every byte anyway
git_state() { # <checkout>: commit, branch or none, address, owner of .git, and changes of tracked files outside the skipped folder
  as_root -C "$1" rev-parse HEAD
  as_root -C "$1" symbolic-ref -q HEAD || echo "no branch"
  as_root -C "$1" config remote.origin.url
  stat -c '%U:%G' "$1/.git"
  as_root -C "$1" diff HEAD --name-status -- . ':!logs'
}

in_backup() { age -d -i "$STATE/key.txt" "$(path_of "$1")" | tar -tz --quoting-style=literal > "$STATE/list"; } # <file>: its names go to $STATE/list
has_file() { grep -qxF -- "$1" "$STATE/list"; }
lacks_file() { if grep -qxF -- "$1" "$STATE/list"; then echo "should not be in the backup: $1"; cat "$STATE/list"; return 1; fi; }

restore_code() { restore "$1" "$STATE/key.txt" "${@:2}"; } # <file> [<wait for> <type> ...]

nothing_of_code() { # after new_server() and a failed restore; sources.conf must be as before too
  docker_lists | diff "$STATE/lists" -
  [ -z "$(find /opt -maxdepth 1 -name 'code-*')" ]
  [ ! -e "$STORE/work" ]
  diff "$STATE/sources" /etc/app-backup/sources.conf
}

new_server() { # [line for sources.conf] ...: an empty server, the operator has already written these lines
  wipe
  menu "Choose: " 0 # writes sources.conf without any address
  if [ $# -gt 0 ]; then printf '%s\n' "$@" >> /etc/app-backup/sources.conf; fi
  cp /etc/app-backup/sources.conf "$STATE/sources"
}

make_code() { # a made-up project in our "GitHub" and two checkouts with own changes, like a bot and its cabinet
  rm -rf /srv/test-git
  git init -q -b main /srv/test-git/code
  cd /srv/test-git/code
  mkdir -p app logs sub
  printf 'services:\n  app:\n    build: .\n    container_name: code_app\n' > docker-compose.yml
  printf 'FROM busybox:1.37\nCOPY app /app\nCMD ["sleep", "1000"]\n' > Dockerfile
  cp docker-compose.yml sub/docker-compose.yml
  echo EXAMPLE=1 > .env.example
  printf '.env\ndata/\n' > .gitignore
  printf '*.txt text\n*.bat text eol=crlf\n' > .gitattributes
  for name in same changed deleted owner private crlf 'name with space' '[x]*' 'файл' 'q"uote'; do echo "$name" > "app/$name.txt"; done
  echo 'trailing space' > 'app/end '
  echo echo > app/run.sh
  chmod 755 app/run.sh
  echo rem > app/win.bat
  ln -s same.txt app/link
  mkdir app/many # from 100 objects on Git keeps a download as one pack, as with the real projects
  for name in $(seq 120); do echo "$name" > "app/many/$name"; done
  echo code > logs/same.txt
  echo code > logs/changed.txt
  git add -A
  commit_all one
  cd /
  start_git

  git clone -q "$GIT/code" /opt/code-a
  cd /opt/code-a
  [ "$(stat -c '%u:%g %a' Dockerfile app/run.sh | tr '\n' ' ')" = "0:0 644 0:0 755 " ] # as on a server; other rights are stored
  echo "our change" >> app/changed.txt
  rm app/deleted.txt
  chown 1234:1235 app/owner.txt
  chmod 640 app/private.txt
  sed -i 's/$/\r/' app/crlf.txt # Git does not count this as a change, but it is another file
  echo "our file" > app/added.txt
  printf 'services: {}\n' > docker-compose.override.yml
  echo SECRET=made-up > .env
  chmod 600 .env
  mkdir -p data/empty
  echo client > data/file
  chown -R 1000:1000 data
  echo "log line" >> logs/changed.txt
  docker compose create --build
  cd /

  git clone -q "$GIT/code" /opt/code-b
  as_root -C /opt/code-b checkout -q --detach
  echo "our change" >> /opt/code-b/app/changed.txt
  chown -R 1000:1000 /opt/code-b

  printf '\n[code]\ncopy = /opt/code-a /opt/code-b\nstart = /opt/code-a\nskip = /opt/code-a/logs /opt/code-a/.git\n' >> /etc/app-backup/apps.conf
  { git_state /opt/code-a; git_state /opt/code-b; } > "$STATE/git"
  files_of opt/code-a opt/code-b > "$STATE/files"
}

code_is_back() { # everything as on the old server
  files_of opt/code-a opt/code-b | diff "$STATE/files" -
  { git_state /opt/code-a; git_state /opt/code-b; } | diff "$STATE/git" -
}

G1() { # Git gives back what it has, the backup holds everything else
  local file name
  new_server
  make_code
  back_up code
  screen_has "OK code: "
  screen_lacks "stored whole"
  no_plain_files
  file=$(newest code)
  echo "$file" > "$STATE/code"
  [ "$(grep -c "^/opt/code-[ab] = $GIT/code$" /etc/app-backup/sources.conf)" = 2 ]

  in_backup "$file"
  for name in .env .env.example docker-compose.yml docker-compose.override.yml app/changed.txt app/added.txt app/owner.txt \
    app/private.txt app/crlf.txt app/win.bat app/link 'app/end ' 'app/q"uote.txt' data/file data/empty/ logs/; do has_file "opt/code-a/$name"; done
  for name in Dockerfile sub/docker-compose.yml app/same.txt app/run.sh 'app/name with space.txt' 'app/[x]*.txt' 'app/файл.txt' \
    logs/same.txt logs/changed.txt .git/ .git/HEAD; do lacks_file "opt/code-a/$name"; done
  lacks_file opt/code-b/.git/HEAD
  has_file opt/code-b/app/same.txt # belongs to user 1000: Git does not know that, so it is stored

  new_server
  restore_code "$file" "Start code now?" ""
  screen_has "OK code: in place, not started"
  code_is_back
  [ "$(ls /opt/code-a/logs)" = same.txt ] # a skipped folder: only what Git has unchanged comes back
  [ "$(cat /opt/code-a/logs/same.txt)" = code ]
  [ "$(grep -c "^/opt/code-[ab] = $GIT/code$" /etc/app-backup/sources.conf)" = 2 ]
  no_plain_files

  (cd /srv/test-git/code && echo new > app/new.txt && git add -A && commit_all two)
  git -C /opt/code-a pull -q --ff-only
  [ "$(cat /opt/code-a/app/new.txt)" = new ]
  grep -qx "our change" /opt/code-a/app/changed.txt
}

G2() { # another address in sources.conf: a fork that has the version, and one that does not
  local file
  file=$(cat "$STATE/code")
  git clone -q --bare /srv/test-git/code /srv/test-git/fork
  git init -q -b main /srv/test-git/other
  (cd /srv/test-git/other && echo other > other.txt && git add -A && commit_all other)

  new_server "/opt/code-a = $GIT/other"
  restore_code "$file"
  screen_has "Nothing was changed. The code of /opt/code-a, version $(head -c 8 "$STATE/git"), cannot be downloaded from $GIT/other."
  grep -qx '  /opt/code-a = https://...' "$SCREEN"
  screen_has "FAILED code, step: download the code: /opt/code-a"
  nothing_of_code

  sed -i "s|$GIT/other|$GIT/fork|" /etc/app-backup/sources.conf
  restore_code "$file" "Start code now?" ""
  screen_has "OK code: in place, not started"
  files_of opt/code-a opt/code-b | diff "$STATE/files" -
  [ "$(git -C /opt/code-a config remote.origin.url)" = "$GIT/fork" ]
  [ "$(as_root -C /opt/code-b config remote.origin.url)" = "$GIT/code" ]
  grep -qx "/opt/code-a = $GIT/fork" /etc/app-backup/sources.conf # the operator's line stays
  grep -qx "/opt/code-b = $GIT/code" /etc/app-backup/sources.conf # the other one was added
}

G3() { # the Git server is silent or gone
  local good whole mixed start
  good=$(cat "$STATE/code")

  # a server that accepts and never answers. The time limit is shorter in this copy of the script
  sed 's/^GIT_LIMIT=600 /GIT_LIMIT=8 /' "$SCRIPT" > /root/short.sh
  grep -q '^GIT_LIMIT=8 ' /root/short.sh
  setsid python3 -c 'import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 9419)); s.listen(); time.sleep(3600)' &
  sed -i "s|^/opt/code-b = .*|/opt/code-b = git://127.0.0.1:9419/code|" /etc/app-backup/sources.conf
  sleep 1
  start=$SECONDS
  SCRIPT=/root/short.sh run_backup code
  [ "$CODE" = 0 ]
  [ $((SECONDS - start)) -lt 60 ]
  screen_has "/opt/code-b: version $(head -c 8 "$STATE/git") could not be downloaded completely from git://127.0.0.1:9419/code. The folder is stored whole."
  screen_lacks "/opt/code-a: version"
  if pgrep -af 'fetch -q --depth'; then return 1; fi
  mixed=$(newest code)
  in_backup "$mixed"
  lacks_file opt/code-a/.git/HEAD
  has_file opt/code-b/.git/HEAD
  sleep 1

  # no server at all, and no address in sources.conf
  stop_git
  sed -i '/code-/d' /etc/app-backup/sources.conf
  cp /etc/app-backup/sources.conf "$STATE/sources"
  run_backup code
  [ "$CODE" = 0 ]
  [ "$(grep -c 'The folder is stored whole.' "$SCREEN")" = 2 ]
  diff "$STATE/sources" /etc/app-backup/sources.conf # no address that did not work
  whole=$(newest code)
  in_backup "$whole"
  has_file opt/code-a/.git/HEAD # although ".git" is in the skip line of this app
  has_file opt/code-b/.git/HEAD
  has_file opt/code-a/app/same.txt

  new_server
  restore_code "$whole" "Start code now?" ""
  screen_has "OK code: in place, not started"
  files_of opt/code-a opt/code-b | diff "$STATE/files" -
  [ "$(git -C /opt/code-a config remote.origin.url)" = "$GIT/fork" ] # its own .git came back
  start_git

  new_server
  restore_code "$mixed" "Start code now?" ""
  screen_has "OK code: in place, not started"
  files_of opt/code-a opt/code-b | diff "$STATE/files" -

  # the second of two downloads fails
  new_server "/opt/code-b=git://127.0.0.1:1/code  " # without the usual spaces, and with some at the end
  restore_code "$good"
  screen_has "  download the code: /opt/code-a"
  screen_has "Nothing was changed. The code of /opt/code-b, version "
  nothing_of_code

  # Ctrl-C while a download hangs: nothing was created, so nothing is removed
  sed -i 's|=git://127.0.0.1:1/|=git://127.0.0.1:9419/|' /etc/app-backup/sources.conf
  cp /etc/app-backup/sources.conf "$STATE/sources"
  restore_code "$good" "download the code: /opt/code-b: " CTRL-C
  screen_has "FAILED code, step: download the code: /opt/code-b, exit code 130"
  screen_lacks "remove what this restore has created"
  nothing_of_code
  if pgrep -af 'fetch -q --depth'; then return 1; fi
  nobody_left

  # Ctrl-C at the question: everything is in place and stays
  sed -i '/code-b/d' /etc/app-backup/sources.conf
  restore_code "$good" "Start code now?" CTRL-C
  screen_lacks "remove what this restore has created"
  code_is_back
  [ "$(docker container inspect -f '{{.State.StartedAt}}' code_app)" = "$NEVER" ]
  [ "$(grep -c "^/opt/code-[ab] = $GIT/code$" /etc/app-backup/sources.conf)" = 2 ]
}

G4() { # what Git cannot give back is stored whole, and a login or a token never shows
  local file commit address
  # a commit that was never pushed
  (cd /opt/code-a && git add app/added.txt && commit_all "not pushed")
  commit=$(git -C /opt/code-a rev-parse HEAD)
  run_backup code
  [ "$CODE" = 0 ]
  screen_has "/opt/code-a: version ${commit:0:8} could not be downloaded completely from $GIT/code. The folder is stored whole."
  screen_lacks "/opt/code-b: version"
  file=$(newest code)
  new_server
  restore_code "$file" "Start code now?" ""
  screen_has "OK code: in place, not started"
  [ "$(git -C /opt/code-a rev-parse HEAD)" = "$commit" ]
  files_of opt/code-a opt/code-b | diff "$STATE/files" -

  # a submodule, an SSH address, no address, an address with a login, with a token at the end
  printf '\n[sub]\ncopy = /opt/code-sub\n' >> /etc/app-backup/apps.conf
  git init -q -b main /srv/test-git/sub
  (cd /srv/test-git/sub && echo x > x.txt && git add x.txt && git update-index --add --cacheinfo "160000,$commit,module" && commit_all sub)
  git clone -q "$GIT/sub" /opt/code-sub
  mkdir -p /opt/code-sub/module
  echo "file of the submodule" > /opt/code-sub/module/file
  for address in "$GIT/sub" git@example.invalid:a/b.git none git://user:made-up-token@127.0.0.1/sub \
    "$GIT/sub?token=made-up-token" "$GIT/sub#made-up-token"; do
    sleep 1 # another second = another file name
    if [ "$address" = none ]; then git -C /opt/code-sub remote remove origin; else
      git -C /opt/code-sub remote set-url origin "$address" || git -C /opt/code-sub remote add origin "$address"
    fi
    run_backup sub
    [ "$CODE" = 0 ]
    screen_has "The folder is stored whole."
    in_backup "$(newest sub)"
    has_file opt/code-sub/.git/HEAD
    has_file opt/code-sub/x.txt
    has_file opt/code-sub/module/file
    lacks_file app-backup/code.txt
    case $address in
      none) screen_has "from (no address)." ;;
      *made-up*) screen_has "from (the address contains a login or a token)." ;;
      *) screen_has "from $address." ;;
    esac
    if grep -rF made-up-token "$SCREEN" "$LOGS" "$STORE/.result" /etc/app-backup; then return 1; fi
  done

  # the same in a line that the operator has written into sources.conf, at a backup and at a restore
  for address in git://user:made-up-token@127.0.0.1/code "$GIT/code?token=made-up-token"; do
    new_server
    restore_code "$(cat "$STATE/code")" "Start code now?" ""
    screen_has "OK code: in place, not started"
    sed -i '/code-b/d' /etc/app-backup/sources.conf
    echo "/opt/code-b = $address" >> /etc/app-backup/sources.conf
    run_backup code
    [ "$CODE" = 0 ]
    screen_has "/opt/code-b: version $(head -c 8 "$STATE/git") could not be downloaded completely from (the address contains a login or a token)."
    if grep -rF made-up-token "$SCREEN" "$LOGS"; then return 1; fi
    file=$(newest code) # its notes: one folder from Git, no trace of the address
    age -d -i "$STATE/key.txt" "$(path_of "$file")" | tar -xz -C "$STATE" app-backup
    [ "$(cut -d' ' -f1 "$STATE/app-backup/code.txt")" = /opt/code-a ]
    if grep -rF made-up-token "$STATE/app-backup"; then return 1; fi
    rm -r "$STATE/app-backup"

    new_server "/opt/code-b = $address"
    restore_code "$(cat "$STATE/code")"
    screen_has "cannot be downloaded from (the address contains a login or a token)."
    nothing_of_code
    if grep -rF made-up-token "$SCREEN" "$LOGS"; then return 1; fi
  done
}

G5() { # a backup made by the first version of the script, which stored everything
  local file
  old_version d6b348e > /root/old.sh
  echo "bf121d6f99610948d1d8a330d359f41e6c69a70c89f00c1cc6aab715fd7f9037  /root/old.sh" | sha256sum -c -
  new_server
  restore_code "$(cat "$STATE/code")" "Start code now?" ""
  code_is_back
  SCRIPT=/root/old.sh run_backup code
  [ "$CODE" = 0 ]
  file=$(newest code)
  in_backup "$file"
  lacks_file app-backup/code.txt
  has_file opt/code-a/app/same.txt

  new_server
  stop_git # not needed for an old backup
  restore_code "$file" "Start code now?" ""
  start_git
  screen_has "OK code: in place, not started"
  grep -qx "code, backup $(second_of "$file"):" "$SCREEN" # an old name too
  files_of opt/code-a opt/code-b | diff "$STATE/files" -
  git_state /opt/code-b > "$STATE/git-b"
  tail -n "$(wc -l < "$STATE/git-b")" "$STATE/git" | diff - "$STATE/git-b"
  diff "$STATE/sources" /etc/app-backup/sources.conf
  [[ $file == *-code-20[0-9]*-[0-9]*.tar.gz.age ]] # an old name
  counted code "$file"

  sleep 1
  run_backup code # the first version saved .git of code-a empty: said openly, and the files are all there
  [ "$CODE" = 0 ]
  screen_has "/opt/code-a: version unknown could not be downloaded completely from (no address). The folder is stored whole."
  screen_lacks "/opt/code-b: version"

  # and one made by the second version, which already left out the code
  old_version f48a085 > /root/old.sh
  echo "e177a0c1b9454a19a6c4ee60533cf407a833d70b8f8a1126fa05a0f6cff51479  /root/old.sh" | sha256sum -c -
  new_server
  restore_code "$(cat "$STATE/code")" "Start code now?" ""
  SCRIPT=/root/old.sh run_backup code
  [ "$CODE" = 0 ]
  file=$(newest code)
  in_backup "$file"
  has_file app-backup/code.txt
  new_server
  restore_code "$file" "Start code now?" ""
  screen_has "OK code: in place, not started"
  code_is_back
  counted code "$file"
}

COPY_A=$STORE/code%opt%code-a
COPY_B=$STORE/code%opt%code-b
code_backup() { # one that must succeed. Git writes down every pack it receives
  sleep 1 # another second = another file name
  rm -f "$STATE/packs"
  GIT_TRACE_PACKFILE=$STATE/packs run_backup code
  [ "$CODE" = 0 ]
  no_plain_files
}
received() { # the number of objects in each of these packs. No answer from the server = no pack
  touch "$STATE/packs"
  python3 -c 'import re, sys
data = open(sys.argv[1], "rb").read()
print(*(int.from_bytes(data[m.end():m.end() + 4], "big") for m in re.finditer(rb"PACK\x00\x00\x00\x02", data)))' "$STATE/packs"
}
ways() { sed -nE 's/^  (download|compare) the code .*(code-[ab])$/\1 \2/p' "$SCREEN" | sort -u | paste -sd,; } # what the step lines say
same_list() { # the newest backup holds the same files as the first one
  in_backup "$(newest code)"
  sort "$STATE/list" | diff "$STATE/first-list" -
}
nothing_downloaded() { [ "$(ways)" = "compare code-a,compare code-b" ] && [ "$(received)" = "0 0" ] && screen_lacks "stored whole"; }
place_of() { # <file of the code>: where its contents stand in $pack. The names of the files can still be read after a change there
  git verify-pack -v "$pack" | awk -v id="$(git -C /opt/code-a rev-parse "HEAD:$1")" '$1 == id { print $5 + 3 }' | grep .
}
silent() { # <port>: a server that accepts and never answers. Sets SILENT
  setsid python3 -c 'import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(3600)' "$1" &
  SILENT=$!
  sleep 1
}

G6() { # the code is downloaded once, then the folders are compared with the kept copy
  local first second before damage number pack file
  new_server
  by_time > "$STATE/in-s3"
  restore_code "$(cat "$STATE/code")" "Start code now?" ""
  code_is_back
  [ -z "$(find "$STORE" -name 'code%*')" ] # a restore keeps no copy
  before=$(find /opt/code-a /opt/code-b -printf '%p %s %T@ %C@ %m %U:%G %l\n' | sort | sha256sum)
  code_backup
  [ "$(ways)" = "download code-a,download code-b" ]
  [[ $(received) =~ ^[1-9][0-9]+\ [1-9][0-9]+$ ]]
  first=$(newest code)
  in_backup "$first"
  sort "$STATE/list" > "$STATE/first-list"
  grep '^app-backup/' "$STATE/first-list" | diff - <(printf 'app-backup/%s\n' "" app.conf code%opt%code-{a,b}.list code.txt note.txt | sort)
  [ "$(ls -A "$COPY_A") $(ls -A "$COPY_B")" = ".git .git" ]
  code_backup
  nothing_downloaded
  same_list
  second=$(newest code)
  [ "$(find /opt/code-a /opt/code-b -printf '%p %s %T@ %C@ %m %U:%G %l\n' | sort | sha256sum)" = "$before" ] # the app was only read

  # compared by content, whatever the copy remembers of the last time: a file with the same size and date, and one that differs only in line ends
  git -C /opt/code-a --git-dir="$COPY_A/.git" --work-tree=/opt/code-a update-index --assume-unchanged app/same.txt
  touch -r /opt/code-a/app/same.txt "$STATE/date"
  echo SAME > /opt/code-a/app/same.txt
  touch -r "$STATE/date" /opt/code-a/app/same.txt
  code_backup
  nothing_downloaded
  in_backup "$(newest code)"
  has_file opt/code-a/app/same.txt
  echo same > /opt/code-a/app/same.txt
  rm "$COPY_A/.git/info/attributes" "$COPY_B/.git/index"
  code_backup
  nothing_downloaded
  same_list
  has_file opt/code-a/app/crlf.txt

  # a copy that is not whole is noticed and downloaded again, only this one. The next backup uses the new one
  # shellcheck disable=SC2016 # for "eval"
  for damage in 'printf XXXX | dd of="$pack" bs=1 seek="$(place_of app/many/7)" conv=notrunc' 'truncate -s -100 "$pack"' ': > "$COPY_A/.git/HEAD"' 'rm -r "$COPY_A"' \
    'touch "$COPY_A/.git/index.lock"' 'touch "$COPY_A/.git/shallow.lock"'; do
    echo "damage: $damage"
    pack=$(ls "$COPY_A/.git/objects/pack/"*.pack) # one pack, like the real ones
    chmod u+w "$pack"
    eval "$damage"
    code_backup
    [ "$(ways)" = "compare code-b,download code-a" ]
    [[ $(received) =~ ^[1-9][0-9]+\ 0$ ]]
    screen_lacks "stored whole"
    same_list
    code_backup
    nothing_downloaded
    same_list
  done

  # the version is gone from the server, then the whole repository, then the server is silent: the copy is good, and still the folder is stored whole
  before=$(sha256sum "$COPY_A/.git/objects/pack/"* | sort)
  mv /srv/test-git/code /srv/test-git/away
  git init -q --bare /srv/test-git/code
  code_backup
  failed_command "git fetch" 128 "not our ref"
  whole_both
  rm -r /srv/test-git/code
  code_backup
  whole_both
  mv /srv/test-git/away /srv/test-git/code
  code_backup
  nothing_downloaded
  same_list
  stop_git
  silent 9418
  sed 's/^GIT_LIMIT=600 /GIT_LIMIT=8 /' "$SCRIPT" > /root/short.sh
  grep -q '^GIT_LIMIT=8 ' /root/short.sh
  SCRIPT=/root/short.sh code_backup
  whole_both

  # Ctrl-C and a lost connection while the server is silent, at the question and at a download: no half copy
  # each time after the first "<step>: <n> s": that is 5 s, or 6 s if a second was just about to end
  number=$(app_number code)
  menu "Choose: " 1 "(Enter = all): " "$number" "compare the code with the kept copy: /opt/code-a: " CTRL-C "Choose: " 0
  screen_has "FAILED code, step: compare the code with the kept copy: /opt/code-a, exit code 130"
  nobody_left
  menu "Choose: " 1 "(Enter = all): " "$number" "compare the code with the kept copy: /opt/code-a: " HANGUP
  sleep 1
  flock -w 60 /run/app-backup.lock true
  [ "$(sha256sum "$COPY_A/.git/objects/pack/"* | sort)" = "$before" ]
  rm -r "$COPY_B"
  sed -i "s|^/opt/code-a = .*|/opt/code-a = $GIT/fork|" /etc/app-backup/sources.conf
  menu "Choose: " 1 "(Enter = all): " "$number" "download the code and compare: /opt/code-a: " CTRL-C "Choose: " 0
  screen_has "FAILED code, step: download the code and compare: /opt/code-a, exit code 130"
  nobody_left
  menu "Choose: " 1 "(Enter = all): " "$number" "download the code and compare: /opt/code-a: " HANGUP
  sleep 1
  flock -w 60 /run/app-backup.lock true
  [ ! -e "$STORE/work" ]
  [ "$(sha256sum "$COPY_A/.git/objects/pack/"* | sort)" = "$before" ] # the old one stays until the new one is complete
  [ ! -e "$COPY_B" ]
  kill "$SILENT"
  start_git

  # the new address from above: one download, then nothing any more
  [ -d /srv/test-git/fork ] || git clone -q --bare /srv/test-git/code /srv/test-git/fork
  code_backup
  [ "$(ways)" = "download code-a,download code-b" ]
  same_list
  code_backup
  nothing_downloaded
  [ "$(git --git-dir="$COPY_A/.git" config remote.origin.url)" = "$GIT/fork" ]
  sed -i "s|^/opt/code-a = .*|/opt/code-a = $GIT/code|" /etc/app-backup/sources.conf
  code_backup
  [ "$(ways)" = "compare code-b,download code-a" ]
  code_backup
  nothing_downloaded

  # an update of the app, and nothing but the version is different: one download of the new version, the old one is gone
  before=$(git -C /opt/code-a rev-parse HEAD)
  (cd /srv/test-git/code && { [ -e app/new.txt ] || { echo new > app/new.txt && git add -A && commit_all two; }; })
  git -C /opt/code-a pull -q --ff-only
  [ "$(git -C /opt/code-a rev-parse HEAD)" != "$before" ]
  # without its look at the version, a copy of the script would compare with the old one: so the lines below do show this look
  cp -a "$COPY_A" "$STATE/copy-a"
  # shellcheck disable=SC2016 # texts of the script
  sed -e 's/ && "${git\[@\]}" fsck "$2" &&/ \&\&/' -e 's/"${git\[@\]}" read-tree "$2" && echo/"${git[@]}" read-tree refs\/kept \&\& echo/' "$SCRIPT" > /root/blind.sh
  [ "$({ diff "$SCRIPT" /root/blind.sh || true; } | grep -c '^>')" = 2 ]
  SCRIPT=/root/blind.sh code_backup
  [ "$(ways)" = "compare code-a,compare code-b" ]
  rm -r "$COPY_A"
  mv "$STATE/copy-a" "$COPY_A"
  code_backup
  [ "$(ways)" = "compare code-b,download code-a" ]
  in_backup "$(newest code)"
  lacks_file opt/code-a/app/new.txt
  code_backup
  nothing_downloaded
  [ "$(find "$STORE" -maxdepth 1 -name 'code%*' | wc -l)" = 2 ]
  git --git-dir="$COPY_A/.git" cat-file -e "$(git -C /opt/code-a rev-parse HEAD)"
  if git --git-dir="$COPY_A/.git" cat-file -e "$before"; then return 1; fi

  # a backup made with the kept copy is as good as the first one, and a restore does not look at copies: here lies a wrong one
  rm -rf "$STATE/wrong"
  mv "$COPY_A" "$STATE/wrong"
  new_server
  mv "$STATE/wrong" "$COPY_A"
  before=$(find "$COPY_A" -type f -exec sha256sum {} + | sort)
  # the restore list shows the newest 20 files of an app: the many of this test would push this one out, and those of the next tests too
  while read -r file; do rm "$(path_of "$file")"; done < <(by_time | grep -vxF -f "$STATE/in-s3" | grep -vxF "$second")
  restore_code "$second" "Start code now?" ""
  screen_has "OK code: in place, not started"
  code_is_back
  [ "$(find "$COPY_A" -type f -exec sha256sum {} + | sort)" = "$before" ]
  rm "$(path_of "$second")"
}
whole_both() {
  [ "$(ways)" = "compare code-a,compare code-b" ] # the copy itself was found good
  [ -z "$(received)" ]
  [ "$(grep -c 'The folder is stored whole.' "$SCREEN")" = 2 ]
  in_backup "$(newest code)"
  has_file opt/code-a/.git/HEAD
  has_file opt/code-b/.git/HEAD
  has_file opt/code-a/app/same.txt
  lacks_file app-backup/code.txt
}

# ---------- menu and long steps ----------

RUSSIAN=("Адрес S3" http://127.0.0.1:9000 "Регион S3" test-region "Бакет S3" test-bucket "Папка в бакете" backups
  "Ключ доступа S3" test-key "Секретный ключ S3" test-secret)
UNCHANGED=("Адрес S3" "" "Регион S3" "" "Бакет S3" "" "Папка в бакете" "" "Ключ доступа S3" "" "Секретный ключ S3" "")

M1() { # a new server without any settings: Russian, status, language, a dead and a read-only S3, a wrong key
  local start file
  wipe
  rm -rf /etc/app-backup /usr/local/bin/rclone
  menu "Выбери: " 0
  screen_has "OK Нужные программы: установлено"
  run_is "установка программ" OK
  static Приложения
  grep -qxE "Отправка +S3 ещё не настроен, пункт 4" "$SCREEN"
  grep -qxE "Шифрование +ключ ещё не задан, пункт 6" "$SCREEN"
  grep -qxE "Расписание +выключено, пункт 5" "$SCREEN"
  grep -qxE "Хранение +на сервере 3 последних копии, в S3 все" "$SCREEN"
  grep -qxE "Логи ноды +ноды на этом сервере нет" "$SCREEN"
  grep -qxE "Не сохраняется +нет" "$SCREEN"
  grep -qx "   1. Сделать копию" "$SCREEN"
  [ ! -e /etc/app-backup/settings.conf ]

  menu "Выбери: " 6 "Выбери: " 2 "Choose: " 0
  menu "Choose: " 0
  grep -qx "   1. Back up now" "$SCREEN"
  menu "Choose: " 6 "Choose: " 2 "Выбери: " 0
  menu "Выбери: " 0
  grep -qx "   1. Сделать копию" "$SCREEN"

  # S3 on page 4, then 1 asks for the key itself. Without a key it does nothing
  mkdir /opt/m1
  echo "made-up" > /opt/m1/file
  printf '[m1]\ncopy = /opt/m1\n' > /etc/app-backup/apps.conf
  menu "Выбери: " 4 "Выбери: " 1 "${RUSSIAN[@]}" "Выбери: " 1 "Открытый ключ age" "" "Выбери: " 0
  screen_has "S3 отвечает. Записал и прочитал файл в test-bucket/backups"
  page 1 | grep -xE "Отправка +S3 ещё не настроен, пункт 4"
  page 1 | grep -xE "m1 +неизвестно без S3"
  page 2 | grep -xE "Отправка +S3 · 127\.0\.0\.1:9000 · test-bucket/backups"
  page 2 | grep -xE "Занято в S3 +[0-9,]+ [КМГ]?Б · [0-9]+ копи[йяи]"
  page 2 | grep -xE "Шифрование +ключ ещё не задан, пункт 6"
  page 2 | grep -xE "m1 +с этого сервера копии ещё нет"
  screen_has "Ключ не задан, без него ничего не отправляется."
  screen_lacks "Что сохранить?"
  screen_lacks "OK m1"

  menu "Выбери: " 1 "Открытый ключ age" "$(cat "$STATE/public")" "(Enter = всё): " "" "Выбери: " 0
  grep -qxE 'Сохранено: age1.{4}\.\.\..{4}' "$SCREEN"
  grep -qE '^OK m1: [0-9,]+ [КМ]?Б, [0-9]+ (с|мин)$' "$SCREEN"
  run_is "копия вручную" OK
  file=$(newest m1)
  grep -qE "^m1 +$(minute_of "$file") \([A-Z]+\) · [0-9,]+ [КМ]?Б$" "$SCREEN"
  grep -qE '^Шифрование +включено, age1.{4}\.\.\..{4}$' "$SCREEN"
  static m1

  pkill -f 'rclone serve s3'
  start=$SECONDS
  menu "Выбери: " 0
  [ $((SECONDS - start)) -lt 30 ]
  static m1
  grep -qxE "Отправка +S3 НЕ отвечает · 127\.0\.0\.1:9000 · test-bucket, пункт 4" "$SCREEN"
  grep -qxE 'm1 +неизвестно без S3' "$SCREEN"
  grep -qxE 'Занято в S3 +неизвестно без S3' "$SCREEN"
  menu "Выбери: " 2 "Выбери: " 4 "Выбери: " 2 "Выбери: " 0
  screen_has "S3 не ответил."
  screen_has "S3 НЕ ответил. Проверь значения S3."
  screen_has "Подробности: пункт 7, верхняя строка."
  run_is "проверка S3" "FAILED -"
  failed_command "rclone lsf" "[1-9]" "connection refused"

  start_s3 --read-only # the test file of the last time is still there and must not count
  [ -s "$FOLDER/app-backup-test.txt" ]
  menu "Выбери: " 4 "Выбери: " 1 "${UNCHANGED[@]}" "Выбери: " 0
  screen_has "S3 отвечает, но записать файл и прочитать его НЕ вышло: отправлять туда нельзя."
  screen_lacks "Записал и прочитал"
  run_is "настройка S3" "FAILED -"
  pkill -f 'rclone serve s3'
  sleep 1
  start_s3
  menu "Выбери: " 4 "Выбери: " 2 "Выбери: " 0
  screen_has "S3 отвечает. Записал и прочитал файл в test-bucket/backups"
  run_is "проверка S3" OK

  rm -rf /opt/m1
  menu "Выбери: " 2 КОПИЯ "$file" "На экране его не видно" "$(cat "$STATE/other.txt")" \
    "Выбери: " 2 КОПИЯ "$file" "На экране его не видно" "$(cat "$STATE/key.txt")" "Выбери: " 0
  screen_has "m1, последние копии (по часам этого сервера):"
  grep -qE "^   1  $(second_of "$file") +[0-9,]+ [КМ]?Б  [A-Za-z0-9-]+$" "$SCREEN"
  screen_has "ОШИБКА m1, шаг: расшифровываю и проверяю файл, код 1"
  run_is восстановление OK
  screen_has "OK m1: на месте, не запущено"
  [ "$(cat /opt/m1/file)" = made-up ]
  screen_lacks "$(grep AGE-SECRET-KEY "$STATE/key.txt")"
}

nobody_left() { # no process of the script, and its lock is free
  sleep 1
  if pgrep -af "bash $SCRIPT"; then return 1; fi
  flock -n /run/app-backup.lock true
}

M2() { # a build of more than a minute: only the time is shown, what it says stands in the log. Nothing disturbs the question
  local slow
  wipe
  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" start
  # shellcheck disable=SC2016 # for the shell of the build
  sed -i 's/^FROM .*/&\nRUN echo MARK-slow-$((40+2)) \&\& sleep 65/' /opt/demo/Dockerfile
  run_backup demo
  [ "$CODE" = 0 ]
  slow=$(newest demo)
  wipe
  docker builder prune -af

  # interrupted while the minutes are on the screen
  restore "$slow" "$STATE/key.txt" "build and create the containers: 1" CTRL-C
  screen_has "All removed. Restore can be repeated."
  screen_has "FAILED demo, step: build and create the containers, exit code 130"
  run_is restore "FAILED demo"
  only_full MARK-slow-42 # what it had said until then
  nothing_of_demo
  nobody_left
  menu "Choose: " 2 BACKUP "$slow" "stays invisible" "$(cat "$STATE/key.txt")" \
    "build and create the containers: 1" HANGUP
  sleep 1
  flock -w 120 /run/app-backup.lock true
  nothing_of_demo
  nobody_left

  restore "$slow" "$STATE/key.txt" "Start demo now?" "WAIT 12"
  grep -qxE '  build and create the containers: [1-5][0-9] s' "$SCREEN"
  grep -qx '  build and create the containers: 1 min' "$SCREEN"
  screen_lacks MARK-slow
  only_full MARK-slow-42
  # the wait for the database starts a count of its own inside the script; the whole duration must not suffer from it
  screen_has "OK demo: in place, not started, 1 tables, 1 min"
  if sed '1,/Start demo now?/d' "$SCREEN" | grep -E ': [0-9]+ (s|min)'; then return 1; fi
  # no step shows more than its name and the time
  if grep -E ': [0-9]+ (s|min)[^0-9]' "$SCREEN"; then return 1; fi
  nobody_left
}

# ---------- two apps in one network, exact versions: a made-up Remnawave panel and its subscription page ----------

REGISTRY=127.0.0.1:5000 # our "Docker Hub" for images whose tags can be moved
TOKEN=made-up-token-4711
PAGE=/opt/remnawave/subscription
MAKES=" does not name the exact version." # the question at a restore
UNKNOWN="the exact version could not be read." # the line at a backup
NOT_LIVED="cannot be downloaded in the version noted in the backup."

start_registry() {
  docker run -d --name registry --restart always -p "$REGISTRY:5000" -v /srv/test-registry:/var/lib/registry registry:2.8.3
  wait_for registry_answers
}
registry_answers() { curl -fsS "http://$REGISTRY/v2/"; }

release() { # <image> <version>: a new version appears in the registry. Nothing of it stays on this server
  docker build -q --build-arg "VERSION=$2" -t "$REGISTRY/$1:$2" "$HERE/service"
  docker push -q "$REGISTRY/$1:$2"
  docker image rm "$REGISTRY/$1:$2"
}

manifest() { # <image> <version>: the list of its parts in the registry
  curl -fsS -D "$STATE/head" -H "Accept: application/vnd.oci.image.index.v1+json" -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" "http://$REGISTRY/v2/$1/manifests/$2"
}
parts_of() { # <image> <version>: the checksum of the list and of every part
  { manifest "$@"; sed -n 's/^docker-content-digest://Ip' "$STATE/head"; } | grep -oE 'sha256:[0-9a-f]{64}' | cut -d: -f2 | sort -u
}
moves() { # <image> <version> <tag>: from now on the tag means this version, in the registry and as the image on this server
  local type
  manifest "$1" "$2" > "$STATE/manifest"
  type=$(sed -nE 's/^content-type: *([^[:space:]]+).*/\1/Ip' "$STATE/head")
  curl -fsS -X PUT -H "Content-Type: $type" --data-binary "@$STATE/manifest" "http://$REGISTRY/v2/$1/manifests/$3"
  docker pull -q "$REGISTRY/$1:$3"
}

make_registry() {
  [ -z "$(docker container ls -aq --filter name=registry)" ] || return 0
  start_registry
  release panel 3.1.0
  release panel 3.2.0
  release page 8.0.0
  release page 8.1.0
}

faulty() { # <fault, see faulty-docker.sh> <command> ...
  mkdir -p /root/fault
  install -m 755 "$HERE/faulty-docker.sh" /root/fault/docker
  PATH=/root/fault:$PATH FAULT=$1 "${@:2}"
}

containerd_store() { docker info -f '{{.DriverStatus}}' | grep io.containerd.snapshotter > /dev/null; } # as on the real servers
healthy() { [ "$(docker container inspect -f '{{.State.Health.Status}}' "$1")" = healthy ]; }
image_of() { docker container inspect -f '{{.Image}}' "$@"; }                     # <container> ...
runs_version() { # <container> <image:version>: made from exactly this image, whatever the tag in the Compose file means
  docker pull -q "$REGISTRY/$2" > /dev/null
  [ "$(image_of "$1")" = "$(docker image inspect -f '{{.Id}}' "$REGISTRY/$2")" ]
  docker container cp "$1:/version" "$STATE/version" # works for a container that was never started too
  [ "$(cat "$STATE/version")" = "${2#*:}" ]
}
network_id() { docker network inspect -f '{{.Id}}' remnawave-network; }
network_state() {
  docker network inspect -f '{{.Driver}} {{.Internal}} {{.EnableIPv6}}{{range .IPAM.Config}} {{.Subnet}} {{.Gateway}}{{end}}{{range $key, $value := .Options}}
{{$key}}={{$value}}{{end}}
{{index .Labels "com.docker.compose.network"}}' remnawave-network
}
panel_sql() { docker exec -i remnawave-db psql -U made_user -d made_base -XAt -v ON_ERROR_STOP=1 -c "$1" < /dev/null; }
panel_rows() { panel_sql "select md5(string_agg(u::text, ',' order by id)) || ' ' || count(*) from users u"; }
page_state() { started_at remnawave-subscription-page; files_of opt/remnawave/subscription; }
in_list() { grep -cxF "[$1]" /etc/app-backup/apps.conf; } # <app>: how often

forget_images() { # <registry>: its images on this server
  docker image ls -q --no-trunc | sort -u | xargs docker image inspect -f '{{.Id}} {{.RepoTags}} {{.RepoDigests}}' |
    { grep -F "$1/" || true; } | cut -d' ' -f1 | xargs -r docker image rm -f
}

make_panel() { # the panel 3.1.0 and the page 8.0.0 run on this server
  make_registry
  wipe
  forget_images "$REGISTRY" # only the moving tags are here, as on a real server
  moves panel 3.1.0 3
  moves page 8.0.0 latest
  cp -r "$HERE/panel" /opt/remnawave
  cp -r "$HERE/sub" "$PAGE"
  printf 'POSTGRES_USER=made_user\nPOSTGRES_PASSWORD=%s\nPOSTGRES_DB=made_base\nTOKEN=%s\n' "$PASSWORD" "$TOKEN" > /opt/remnawave/.env
  echo "DATABASE_URL=\"postgresql://made_user:$PASSWORD@remnawave-db:5432/made_base\"" >> /opt/remnawave/.env
  printf '# settings of the page\nAPP_PORT=3010\nREMNAWAVE_PANEL_URL=http://remnawave:3000\nREMNAWAVE_API_TOKEN=%s\n' "$TOKEN" > "$PAGE/.env"
  chmod 600 /opt/remnawave/.env
  chown 1234:1235 "$PAGE/.env"
  chmod 640 "$PAGE/.env"
  ln -s .env "$PAGE/link"
  (cd /opt/remnawave && docker compose up -d)
  panel_sql "create table nodes (id serial primary key, is_connected boolean, is_disabled boolean)"
  panel_sql "insert into nodes (is_connected, is_disabled) values (true, false), (true, false), (false, true)"
  panel_sql "create table users (id serial primary key, name text)"
  panel_sql "insert into users (name) select 'user' || g from generate_series(1, 200) g"
  (cd "$PAGE" && docker compose up -d)
  wait_for healthy remnawave-subscription-page
}

only_these() { # <file> ...: the menu shows the newest 20 backups of an app, so the files of finished tests go
  find "$FOLDER" -name '*.age' | { grep -vF "$(printf '/%s\n' "$@")" || true; } | xargs -r rm
  sleep 2 # our "S3" remembers its last listing for one second
}

nothing_of_panel() { # after wipe() and a failed restore; only the empty parent folder of the page may stay
  docker_lists | diff "$STATE/lists" -
  [ -z "$(find /opt/remnawave ! -type d 2> /dev/null || true)" ]
  [ ! -e "$PAGE" ]
  [ ! -e "$STORE/work" ]
}

start_https() { # the panel "on another server", at https://panel.demo.test:9443. It also plays the page "Raw" of GitHub
  if [ ! -e "$STATE/panel.pem" ]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=panel.demo.test -addext subjectAltName=DNS:panel.demo.test,DNS:raw.githubusercontent.com \
      -keyout "$STATE/panel.key" -out "$STATE/panel.pem"
    cp "$STATE/panel.pem" /usr/local/share/ca-certificates/panel-demo-test.crt
    update-ca-certificates
    echo "127.0.0.1 panel.demo.test" >> /etc/hosts
  fi
  pkill -f 'service.py panel 9443' || true
  TOKEN=$TOKEN VERSION=3.1.0 RAW=$STATE/raw.sh setsid python3 -u "$HERE/service/service.py" panel 9443 "$STATE/panel.pem" "$STATE/panel.key" >> "$OUT/https.log" 2>&1 &
  wait_for curl -fsS https://panel.demo.test:9443/ || { tail -n 5 "$OUT/https.log"; curl -fsS https://panel.demo.test:9443/ || true; return 1; }
}
accepted() { grep -cx '/api 200' "$OUT/https.log" || true; } # requests of the page with the right token
one_more() { [ "$(accepted)" -gt "$1" ]; }

make_blocks() { # the blocks of the operator's instruction, word for word. load.sh has the checksum of the program itself, the older ones get it here
  local file
  mkdir -p /root/blocks
  for file in "$HERE/blocks/"*.sh; do sed "s/<SHA256>/$(sha256sum "$SCRIPT" | cut -d' ' -f1)/" "$file" > "/root/blocks/${file##*/}"; done
}
block() { # <name>: runs it without a keyboard, so a menu that should not open cannot wait for anything
  case $1 in *2e) log_is_clean ;; esac # it takes the log away
  bash "/root/blocks/$1.sh" < /dev/null > "$SCREEN" 2>&1 || true
  cat "$SCREEN"
}
block_menu() { SCRIPT=/root/blocks/$1.sh "${@:2}"; } # <name> <menu or restore> ...: a block that opens the menu

back_up() { # <app, or nothing for all>: in the menu, where 1 asks for S3 and the key by itself if they are missing
  local first=()
  grep -q '^S3_URL=h' /etc/app-backup/settings.conf || first=("${SETTINGS[@]}")
  grep -q '^AGE_KEY=age1' /etc/app-backup/settings.conf || first+=("Public age key" "$(cat "$STATE/public")")
  if [ -n "$1" ] && [ ! -e /etc/app-backup/apps.conf ]; then menu "Choose: " 0; fi # the first start writes the list
  menu "Choose: " 1 "${first[@]}" "(Enter = all): " "${1:+$(app_number "$1")}" "Choose: " 0
}

restore_panel() { restore "$(cat "$STATE/panel")" "$STATE/key.txt" "$@"; } # [<wait for> <type> ...]
restore_sub() { restore "$(cat "$STATE/sub")" "$STATE/key.txt" "$@"; }

apps_in_list() { { grep -o '^\[.*\]$' /etc/app-backup/apps.conf || true; } | xargs; }
seen() { sed -n 's/^APPS_SEEN=//p' /etc/app-backup/settings.conf | tr -d "\\\\'"; }
take_off() { sed -i "/^\[$1\]/,/^\$/d" /etc/app-backup/apps.conf; } # <app>: as the operator does it, with an editor

L1() { # the list: at every start the known apps that Docker has here get into it, each one only once
  local list=/etc/app-backup/apps.conf web=/opt/m1/web bot=/opt/m1/bot before file version start
  only_these "$(cat "$STATE/demo")" "$(cat "$STATE/web")" "$(cat "$STATE/code")"
  make_panel
  systemctl stop docker.socket docker
  menu "Choose: " 0 # the very first start, and Docker does not answer
  systemctl start docker
  wait_for registry_answers
  static Apps
  grep -qx "Not saved    unknown, Docker does not answer" "$SCREEN"
  grep -qx "Apps         none found. A new server? Restore: 2" "$SCREEN"
  grep -qx "   1. Back up now" "$SCREEN"
  if grep -v '^#' "$list"; then return 1; fi
  menu "Choose: " 0
  grep -v '^#' "$list" | diff - <(printf '\n[panel]\ncopy = %s\nstart = %s\ndb = remnawave-db\n\n[sub]\ncopy = %s\nstart = %s\nask = %s/.env REMNAWAVE_PANEL_URL\n' \
    /opt/remnawave /opt/remnawave "$PAGE" "$PAGE" "$PAGE")
  grep -qxE 'Remnawave panel +unknown without S3' "$SCREEN"
  grep -qxE 'Encryption +no key yet, choose 6' "$SCREEN"
  static "Remnawave panel" "Subscription Page"

  # a web server that was installed later, in some other folder, with two volumes and one without a name
  mkdir -p "$web"
  printf 'services:\n  caddy:\n    image: %s\n    container_name: demo_caddy\n    network_mode: host\n    volumes: [".:/etc/caddy", "data:/data", "config:/config", "/cache"]\nvolumes:\n  data:\n  config:\n' \
    "$(sed -n 's/^ *image: //p' "$HERE/web/docker-compose.yml")" > "$web/docker-compose.yml"
  (cd "$web" && docker compose create)
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [sub] [web]" ]
  back_up web
  screen_has "OK Caddy web server: "
  screen_lacks "$UNKNOWN"
  sed -n '/^\[web\]/,$p' "$list" | diff - <(printf '[web]\ncopy = %s\nstart = %s\nvolumes = web_config web_data\n' "$web" "$web")
  file=$(newest web)
  before=$(by_time)
  echo "not: [valid" >> "$web/docker-compose.yml"
  run_backup web
  unreadable web
  [ "$(by_time)" = "$before" ]

  # taken off the list: it stays off, also after the settings were saved. Docker hangs: nothing changes, and the menu works
  take_off web
  menu "Choose: " 6 "Choose: " 2 "Выбери: " 6 "Выбери: " 2 "Choose: " 0
  cp "$list" "$STATE/apps-before"
  systemctl kill -s STOP docker.service
  start=$SECONDS
  menu "Choose: " 1 "(Enter = all): " 0 "Choose: " 0
  start=$((SECONDS - start))
  systemctl kill -s CONT docker.service
  [ "$start" -lt 60 ]
  grep -qx "   2  Subscription Page" "$SCREEN"
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [sub]" ]
  diff "$STATE/apps-before" "$list"
  [ "$(seen)" = "panel sub web" ]
  rm "$list" # a new list
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [sub] [web]" ]

  # a new list that is made while Docker is down: the names of before are forgotten at once, not only in memory. The version before did not
  old_version 466cf88 > /root/old.sh
  cp /etc/app-backup/settings.conf "$STATE/settings"
  for version in /root/old.sh "$SCRIPT"; do
    cp "$STATE/settings" /etc/app-backup/settings.conf
    rm "$list"
    systemctl stop docker.socket docker
    SCRIPT=$version menu "Choose: " 0
    systemctl start docker
    wait_for docker info
    SCRIPT=$version menu "Choose: " 0
    if [ "$version" = /root/old.sh ]; then [ -z "$(apps_in_list)" ]; fi
  done
  [ "$(apps_in_list)" = "[panel] [sub] [web]" ]

  # an entry of the operator for the same folder: no second one
  english
  printf '\n[mine]\ncopy = %s\n' "$web" > "$list"
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[mine] [panel] [sub]" ]

  # an app that came with a restore, then the settings are saved in the same menu: it stays off too
  docker container rm -f -v demo_caddy
  docker volume rm web_data web_config
  rm -r "$web" "$list"
  english
  restore "$file" "$STATE/key.txt" "Start Caddy web server now?" "" "Choose: " 6 "Choose: " 2 "Выбери: " 6 "Выбери: " 2
  screen_has "OK Caddy web server: in place, not started"
  [ "$(apps_in_list)" = "[panel] [sub] [web]" ]
  [ "$(seen)" = "panel sub web" ]
  take_off web
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [sub]" ]

  # the page in the Compose project of the panel: one folder, one entry, the panel. A bot in another folder, with its cabinet and without
  wipe
  mkdir -p /opt/remnawave "$bot" /opt/bedolaga-cabinet
  printf 'services:\n  db: {image: "busybox:1.37", container_name: remnawave-db}\n  page: {image: "busybox:1.37", container_name: remnawave-subscription-page}\n' > /opt/remnawave/docker-compose.yml
  (cd /opt/remnawave && docker compose create db && sleep 1 && docker compose create page)
  docker container ls -a --format '{{.Names}}' | grep '^remnawave' | paste -sd' ' | grep -x "remnawave-subscription-page remnawave-db" # Docker names the page first
  printf 'services:\n  db: {image: "busybox:1.37", container_name: remnawave_bot_db}\n' > "$bot/docker-compose.yml"
  (cd "$bot" && docker compose create)
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[bot] [panel]" ]
  sed -n '/^\[bot\]/,/^$/p' "$list" | diff - <(printf '[bot]\ncopy = %s /opt/bedolaga-cabinet\nstart = %s\ndb = remnawave_bot_db\nvolumes = bot_redis_data\nskip = %s\n\n' \
    "$bot" "$bot" "$bot/logs $bot/data/backups $bot/backups /opt/bedolaga-cabinet/node_modules")
  rmdir /opt/bedolaga-cabinet
  rm "$list"
  menu "Choose: " 0
  grep -qx "copy = $bot" "$list"
  grep -qx "skip = $bot/logs $bot/data/backups $bot/backups" "$list"

  # a web server that keeps its data in its folder: no volumes in the entry, and it is saved
  mkdir -p "$web"
  printf 'services:\n  caddy: {image: "busybox:1.37", container_name: demo_caddy, network_mode: host, volumes: [".:/etc/caddy"]}\n' > "$web/docker-compose.yml"
  (cd "$web" && docker compose create)
  menu "Choose: " 0
  sed -n '/^\[web\]/,$p' "$list" | diff - <(printf '[web]\ncopy = %s\nstart = %s\nvolumes = \n' "$web" "$web")
  back_up web
  screen_has "OK Caddy web server: "
  screen_lacks "$UNKNOWN"
  wipe
}

P1() { # one server, first the panel, then the page inside its folder. The instruction for the panel server, block by block
  local rows_before
  make_panel
  mkdir -p /opt/rw-backup-restore
  make_blocks
  block 0
  for name in "containers" "network" "database name" "address in the page"; do grep -qx "$name OK" "$SCREEN"; done
  grep -qx 'page settings (3 of 3 filled, 0 others) OK' "$SCREEN"
  grep -qx 'tables 2, other extensions 0' "$SCREEN"
  [ "$(grep -cE '^image [^ ]+@sha256:[0-9a-f]{64}$' "$SCREEN")" = 4 ]
  [ "$(tail -n 1 "$SCREEN")" = "LOOK DONE" ]
  if sed -E 's/@sha256:[0-9a-f]{64}$//' "$SCREEN" | grep -E "DIFFERENT|STOP|172\.|made|4711|$PASSWORD"; then return 1; fi # a checksum can have any digits in it

  block_menu 1a back_up ""
  screen_has "SCRIPT OK"
  screen_has "OK Remnawave panel: "
  screen_has ", 2 tables, "
  screen_has "OK Subscription Page: "
  screen_lacks "$UNKNOWN"
  newest panel > "$STATE/panel"
  newest sub > "$STATE/sub"
  block 1b
  cp "$SCREEN" "$STATE/1b"
  grep -qxF '3 nodes, 200 users' "$STATE/1b"
  [ "$(grep -c ' running$' "$STATE/1b")" = 4 ]

  in_backup "$(cat "$STATE/panel")"
  has_file opt/remnawave/.env
  if grep -E '^opt/remnawave/subscription|^app-backup/network-' "$STATE/list"; then return 1; fi
  in_backup "$(cat "$STATE/sub")"
  has_file opt/remnawave/subscription/.env
  has_file app-backup/network-remnawave-network
  if grep '^opt/' "$STATE/list" | grep -v '^opt/remnawave/subscription/'; then return 1; fi
  files_of opt/remnawave > "$STATE/panel-files"
  network_state > "$STATE/network"
  rows_before=$(panel_rows)
  block e2 # the emergency block for the panel server: about 70 seconds
  grep -qx 'panel: healthy' "$SCREEN"
  [ "$(tail -n 1 "$SCREEN")" = "2 of 2 switched-on nodes are connected" ]
  rm -r /opt/rw-backup-restore

  wipe
  restore_panel "Start Remnawave panel now?" start "Choose: " 2 BACKUP "$(cat "$STATE/sub")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Subscription Page now?" start
  screen_has "OK Remnawave panel: in place and started, 2 tables"
  screen_has "OK Subscription Page: in place and started"
  screen_lacks "talks to another app"
  screen_lacks "$MAKES"
  wait_for healthy remnawave-subscription-page
  files_of opt/remnawave | diff "$STATE/panel-files" -
  network_state | diff "$STATE/network" -
  [ "$(panel_rows)" = "$rows_before" ]
  [ "$(in_list panel) $(in_list sub)" = "1 1" ]
}

P2() { # one server, first the page: it takes the network along, and the panel takes it over
  local network page
  wipe
  restore_sub "Address: " "" "Start Subscription Page now?" start
  screen_has "Subscription Page talks to another app at http://remnawave:3000."
  screen_has "create the network remnawave-network"
  network_state | diff "$STATE/network" -
  network=$(network_id)
  page=$(docker container inspect -f '{{.Id}}' remnawave-subscription-page; files_of opt/remnawave/subscription)
  diff <(files_of opt/remnawave/subscription) <(grep opt/remnawave/subscription "$STATE/panel-files")
  restore_panel "Start Remnawave panel now?" start
  screen_has "OK Remnawave panel: in place and started, 2 tables"
  WAIT=150 wait_for healthy remnawave-subscription-page # it was restarted again and again, with growing pauses
  [ "$(network_id)" = "$network" ]
  diff <(echo "$page") <(docker container inspect -f '{{.Id}}' remnawave-subscription-page; files_of opt/remnawave/subscription)
  files_of opt/remnawave | diff "$STATE/panel-files" -
  [ "$(in_list panel) $(in_list sub)" = "1 1" ]

  # this state once more: now the network has no owner
  back_up ""
  screen_has "OK Remnawave panel: "
  screen_has "OK Subscription Page: "
  newest panel > "$STATE/panel2"
  newest sub > "$STATE/sub2"
  wipe
  restore "$(cat "$STATE/sub2")" "$STATE/key.txt" "Address: " "" "Start Subscription Page now?" ""
  restore "$(cat "$STATE/panel2")" "$STATE/key.txt" "Start Remnawave panel now?" ""
  screen_has "OK Remnawave panel: in place, not started, 2 tables"
  network_state | diff "$STATE/network" -
  files_of opt/remnawave | diff "$STATE/panel-files" -
  [ "$(in_list panel) $(in_list sub)" = "1 1" ]
  [ -z "$(docker container ls -q --filter name=remnawave)" ]
}

P3() { # the page on a server of its own
  local before wrong=() text
  start_https
  wipe
  for text in panel.demo.test http://panel.demo.test https://nodots https://user:made-up@panel.demo.test https://panel.demo.test/path 'https://panel.demo.test x'; do
    wrong+=("Address: " "$text")
  done
  before=$(accepted)
  restore_sub "${wrong[@]}" "Address: " https://panel.demo.test:9443/ "Start Subscription Page now?" start
  [ "$(grep -c 'This is not an address like https://...' "$SCREEN")" = 6 ]
  screen_has "Written to $PAGE/.env"
  screen_lacks "does not open from here"
  screen_lacks "$TOKEN"
  nowhere "$TOKEN"
  wait_for healthy remnawave-subscription-page
  one_more "$before"
  [ "$(stat -c '%u:%g %a' "$PAGE/.env")" = "1234:1235 640" ]
  printf '# settings of the page\nAPP_PORT=3010\nREMNAWAVE_PANEL_URL=https://panel.demo.test:9443\nREMNAWAVE_API_TOKEN=%s\n' "$TOKEN" | diff - "$PAGE/.env"
  docker logs remnawave-subscription-page | grep -x 'Connected to Remnawave v3.1.0'

  back_up sub
  screen_has "OK Subscription Page: "
  newest sub > "$STATE/sub3"
  wipe
  before=$(accepted)
  restore "$(cat "$STATE/sub3")" "$STATE/key.txt" "Start Subscription Page now?" start # it moves once more: nothing is asked
  screen_lacks "talks to another app"
  screen_has "create the network remnawave-network"
  wait_for healthy remnawave-subscription-page
  one_more "$before"

  wipe
  restore_sub "Address: " https://panel.demo.test "Start Subscription Page now?" "" # nothing of ours answers without the port
  screen_has "But this address does not open from here now."
  screen_has "OK Subscription Page: in place, not started"

  # no keyboard at the question is the same as Enter. An old network is there, the panel is not: asked all the same
  docker container rm -f remnawave-subscription-page
  rm -r /opt/remnawave
  restore_sub "Address: " "EOF " "Start Subscription Page now?" ""
  screen_lacks "create the network"
  screen_has "OK Subscription Page: in place, not started"
  grep -qx 'REMNAWAVE_PANEL_URL=http://remnawave:3000' "$PAGE/.env"
}

P4() { # failures: what the restore has made goes away, all else stays
  local bad_sub bad_panel before network port folder=opt/remnawave/subscription
  # a second container whose name is taken by our registry: created halfway, then an error
  make_panel
  sed -i "s|^services:\$|&\n  extra:\n    image: $REGISTRY/panel:3\n    container_name: registry|" /opt/remnawave/docker-compose.yml
  sed -i "s|^services:\$|&\n  extra:\n    image: $REGISTRY/page:latest\n    container_name: registry|" "$PAGE/docker-compose.yml"
  back_up ""
  screen_has "OK Remnawave panel: "
  screen_has "OK Subscription Page: "
  bad_panel=$(newest panel)
  bad_sub=$(newest sub)

  wipe
  restore "$bad_sub" "$STATE/key.txt" "Address: " ""
  screen_has "create the network remnawave-network"
  screen_has "FAILED Subscription Page, step: build and create the containers"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  restore_sub "Address: " CTRL-C
  screen_has "FAILED Subscription Page, step: create the network remnawave-network, exit code 130"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  restore_panel "Start Remnawave panel now?" "" # an empty parent folder of the page does not block the panel
  screen_has "OK Remnawave panel: in place, not started, 2 tables"

  wipe
  restore_sub "Address: " "" "Start Subscription Page now?" start
  docker stop remnawave-subscription-page # without the panel it restarts all the time, and the times would differ
  docker_lists > "$STATE/lists"
  before=$(page_state)
  network=$(network_id)
  restore "$bad_panel" "$STATE/key.txt"
  screen_has "FAILED Remnawave panel, step: build and create the containers"
  screen_has "All removed. Restore can be repeated."
  docker_lists | diff "$STATE/lists" -
  diff <(echo "$before") <(page_state)
  [ "$(network_id)" = "$network" ]
  [ "$(find /opt/remnawave -mindepth 1 -maxdepth 1)" = "$PAGE" ] # nothing of the panel is left around it

  wipe
  docker network create --subnet 172.18.0.0/16 taken
  docker_lists > "$STATE/lists"
  restore_sub
  screen_has "Not created. If another app has taken its addresses, restore this app first."
  screen_has "FAILED Subscription Page, step: create the network remnawave-network"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  docker network rm taken

  # Docker does not list its networks: the unused one with our name is not taken for ours
  docker network create remnawave-network
  docker_lists > "$STATE/lists"
  faulty no-list restore_sub
  screen_has "FAILED Subscription Page, step: "
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  docker network rm remnawave-network

  # only the start at the end fails, because the port is taken: the panel stays in place, and the way of the README works
  wipe
  python3 -m http.server 3000 --bind 127.0.0.1 > /dev/null 2>&1 &
  port=$!
  wait_for curl -fsS http://127.0.0.1:3000/
  restore_panel "Start Remnawave panel now?" start
  kill "$port"
  screen_has "FAILED Remnawave panel, step: start, "
  screen_lacks "All removed."
  (cd /opt/remnawave && docker compose up -d)
  wait_for healthy remnawave

  # Docker does not tell whether the panel is here: it is not taken for missing, so no question for its address
  docker_lists > "$STATE/lists"
  faulty no-peer restore_sub
  screen_lacks "talks to another app"
  screen_has "FAILED Subscription Page, step: "
  screen_has "All removed. Restore can be repeated."
  docker_lists | diff "$STATE/lists" -
  [ -z "$(find "$PAGE" ! -type d 2> /dev/null || true)" ]

  # an empty folder is not in the way; a link or a file is, and stays
  wipe
  mkdir -p "/$folder"
  restore_sub "Address: " "" "Start Subscription Page now?" ""
  screen_has "OK Subscription Page: in place, not started"
  # shellcheck disable=SC2086 # two words
  for before in "ln -s /etc" "cp /etc/hostname"; do
    wipe
    mkdir -p /opt/remnawave
    $before "/$folder"
    restore_sub
    grep -qx "  Already here, nothing was changed: folder /$folder" "$SCREEN"
    [ -L "/$folder" ] || [ -f "/$folder" ]
  done
}

P5() { # the versions of the backup, whatever a tag means today
  local part text repo=/srv/test-registry/docker/registry/v2/repositories/panel
  make_registry
  wipe
  moves panel 3.2.0 3 # in the registry and on this server
  moves page 8.1.0 latest
  restore_panel "Start Remnawave panel now?" ""
  restore_sub "Start Subscription Page now?" ""
  screen_has "download $REGISTRY/page:latest"
  screen_lacks "$MAKES"
  runs_version remnawave panel:3.1.0
  runs_version remnawave-subscription-page page:8.0.0
  bash -c "$(grep -o "cd $PAGE && docker compose up -d" "$SCREEN")" # the command from the screen; without the panel the page restarts
  (cd /opt/remnawave && docker compose up -d) # the same command for the panel
  WAIT=150 wait_for healthy remnawave-subscription-page
  runs_version remnawave panel:3.1.0
  runs_version remnawave-subscription-page page:8.0.0

  # the version is gone, the tag is not: in the registry and on this server it means another version
  # With the older image store Docker remembers the list of parts of what it once had and would still get exactly this version from the
  # parts in the registry. So all that only this version has goes away: its image here, its list and its parts there
  wipe
  docker image rm -f "$(docker image inspect -f '{{.Id}}' "$REGISTRY/panel:3.1.0")"
  moves panel 3.2.0 3
  cp -a "$repo" "$STATE/panel-repo"
  parts_of panel 3.1.0 > "$STATE/old-parts"
  parts_of panel 3.2.0 > "$STATE/new-parts"
  comm -23 "$STATE/old-parts" "$STATE/new-parts" > "$STATE/gone"
  while read -r part; do rm -rf "$repo/_manifests/revisions/sha256/$part" "$repo/_layers/sha256/$part"; done < "$STATE/gone"
  if diff -rq "$repo" "$STATE/panel-repo" > /dev/null; then return 1; fi
  docker restart registry
  wait_for registry_answers
  restore_panel
  rm -r "$repo"
  mv "$STATE/panel-repo" "$repo"
  docker restart registry
  wait_for registry_answers
  screen_has "$REGISTRY/panel:3 $NOT_LIVED"
  screen_has "FAILED Remnawave panel, step: download $REGISTRY/panel:3"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel

  docker stop registry
  restore_panel
  failed_command "docker pull" 1 "connection refused"
  docker start registry
  wait_for registry_answers
  screen_has "$REGISTRY/panel:3 $NOT_LIVED"
  nothing_of_panel

  restore_panel "Start Remnawave panel now?" start # the other way to start
  wait_for healthy remnawave
  runs_version remnawave panel:3.1.0
  [ "$(docker exec remnawave cat /version)" = 3.1.0 ]

  # own builds with and without a name, and a reference with a digest: no download by the script, no question
  wipe
  mkdir /opt/mix
  printf 'FROM busybox:1.37\nCMD ["sleep", "1000"]\n' > /opt/mix/Dockerfile
  text=busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
  printf 'services:\n  a:\n    build: .\n    container_name: demo_mix_a\n  b:\n    image: demo-mix:1\n    container_name: demo_mix_b\n    build: .\n  c:\n    container_name: demo_mix_c\n    command: sleep 1000\n    image: %s\n' \
    "$text" > /opt/mix/docker-compose.yml
  (cd /opt/mix && docker compose up -d --build)
  menu "Choose: " 0
  printf '\n[mix]\ncopy = /opt/mix\nstart = /opt/mix\n' >> /etc/app-backup/apps.conf
  back_up mix
  screen_has "OK mix: "
  screen_lacks "$UNKNOWN"
  wipe
  docker image rm -f demo-mix:1
  restore "$(newest mix)" "$STATE/key.txt" "Start mix now?" start
  screen_has "OK mix: in place and started"
  screen_lacks "$MAKES"
  if grep '^  download ' "$SCREEN" | grep -v 'download from S3'; then return 1; fi
  [ "$(docker container ls -q --filter name=demo_mix_ | wc -l)" = 3 ]
}

P6() { # backups of both earlier versions of the script
  local old demo web
  only_these "$(cat "$STATE/demo")" "$(cat "$STATE/web")" "$(cat "$STATE/panel")" "$(cat "$STATE/sub")"
  for old in d6b348e:bf121d6f99610948d1d8a330d359f41e6c69a70c89f00c1cc6aab715fd7f9037 \
    f48a085:e177a0c1b9454a19a6c4ee60533cf407a833d70b8f8a1126fa05a0f6cff51479; do
    old_version "${old%:*}" > /root/old.sh
    echo "${old#*:}  /root/old.sh" | sha256sum -c -
    wipe
    restore_both start start
    SCRIPT=/root/old.sh run_backup
    [ "$CODE" = 0 ]
    demo=$(newest demo)
    web=$(newest web)
    [ "$demo" != "$(cat "$STATE/demo")" ]
    wipe
    restore "$demo" "$STATE/key.txt" "Start demo now?" ""
    screen_has "OK demo: in place, not started, 1 tables"
    screen_lacks "$MAKES"
    restore "$web" "$STATE/key.txt" "Start Caddy web server now?" ""
    screen_has "OK Caddy web server: in place, not started"
    screen_lacks "$MAKES"
    counted demo "$demo"
    counted web "$web"
  done

  # the second one, when Docker told nothing about the images: "digest unknown" in its notes
  docker start demo_db
  wait_for docker exec demo_db pg_isready -h 127.0.0.1 -U demo_user -d demo_base
  faulty look-all bash /root/old.sh backup demo
  demo=$(newest demo)
  wipe
  docker pull -q postgres:18-alpine # today's versions are on this server
  docker pull -q redis:7-alpine
  restore "$demo" "$STATE/key.txt" "Version: " 18.1-alpine "Version: " 7.4.7-alpine "Start demo now?" start
  screen_has "postgres:18-alpine: the backup$MAKES"
  screen_has "redis:7-alpine: the backup$MAKES"
  screen_has "OK demo: in place and started, 1 tables"
  [ "$(image_of demo_db)" = "$(docker image inspect -f '{{.Id}}' postgres:18.1-alpine)" ]
  [ "$(image_of demo_redis)" = "$(docker image inspect -f '{{.Id}}' redis:7.4.7-alpine)" ]
}

typed_version() { # <file>: nothing exists before the right number, and then the containers have exactly this image
  wipe
  moves panel 3.2.0 3
  rm -f "$STATE/at-question"
  restore "$1" "$STATE/key.txt" "Version: " latest "Version: " 3 "Version: " "3.1.0 x" "Version: " "x/y:3.1.0" "Version: " 9.9.9 \
    "Version: " "TYPE 3.1.0 after docker stop registry" "Version: " "TYPE 3.1.0 after docker start registry; sleep 3
{ docker container ls -aq; docker volume ls -q; docker network ls -q; } | sort > $STATE/at-question" "Start Remnawave panel now?" "$2"
  [ "$(grep -c "$MAKES" "$SCREEN")" = 1 ] # one question, only for this image
  screen_has "$REGISTRY/panel:3: the backup$MAKES"
  [ "$(grep -c 'The full version number is needed.' "$SCREEN")" = 4 ]
  [ "$(grep -c 'It cannot be downloaded. Check the number, or try again later.' "$SCREEN")" = 2 ]
  diff "$STATE/lists" "$STATE/at-question"
  runs_version remnawave panel:3.1.0
  image_of remnawave-db remnawave-redis | diff "$STATE/other-images" -
}

one_line_for_panel() { # the backup is complete and names only this image
  [ "$CODE" = 0 ]
  screen_has "OK Remnawave panel: "
  [ "$(grep -c "$UNKNOWN" "$SCREEN")" = 1 ]
  grep -qx "  $REGISTRY/panel:3: $UNKNOWN Write its number down: a restore will ask for it." "$SCREEN"
}

P9() { # Docker could not tell the version at the backup: the operator types it at the restore
  local id fails empty newer all twice watcher answer
  make_panel
  menu "Choose: " 4 "Choose: " 1 "${SETTINGS[@]}" "Choose: " 6 "Choose: " 1 "Public age key" "$(cat "$STATE/public")" "Choose: " 0
  id=$(image_of remnawave)
  image_of remnawave-db remnawave-redis > "$STATE/other-images"
  FAULT_ID=$id faulty look-fails run_backup panel < /dev/null
  one_line_for_panel
  fails=$(newest panel)
  sleep 1 # another second = another file name
  FAULT_ID=$id faulty look-empty run_backup panel
  one_line_for_panel
  empty=$(newest panel)
  sleep 1
  faulty look-all run_backup panel
  [ "$CODE" = 0 ]
  [ "$(grep -c "$UNKNOWN" "$SCREEN")" = 3 ]
  failed_command "docker image inspect" 123 MARK-inspect
  run_is "backup by hand" OK # it is a backup all the same
  all=$(newest panel)
  sleep 1
  moves panel 3.2.0 3 # a newer image was downloaded, the app was not restarted
  run_backup panel
  if containerd_store; then one_line_for_panel; else
    [ "$CODE" = 0 ] # the older image store still knows the digest
    screen_lacks "$UNKNOWN"
  fi
  newer=$(newest panel)
  # two containers with one tag, only one of them was made anew since
  sed -i "s|^services:\$|&\n  worker:\n    image: $REGISTRY/panel:3\n    container_name: remnawave-worker\n    env_file: .env\n    command: [panel, '3001']\n    networks: [remnawave-network]|" \
    /opt/remnawave/docker-compose.yml
  (cd /opt/remnawave && docker compose up -d --no-deps worker)
  [ "$(image_of remnawave)" = "$id" ]
  [ "$(image_of remnawave-worker)" != "$id" ]
  sleep 1
  run_backup panel
  one_line_for_panel
  twice=$(newest panel)

  typed_version "$fails" ""
  screen_has "OK Remnawave panel: in place, not started, 2 tables"
  bash -c "$(grep -o 'cd /opt/remnawave && docker compose up -d' "$SCREEN")" # the command from the screen
  wait_for healthy remnawave
  runs_version remnawave panel:3.1.0
  [ "$(docker exec remnawave cat /version)" = 3.1.0 ]
  run_backup panel # it has a digest again
  [ "$CODE" = 0 ]
  screen_lacks "$UNKNOWN"

  typed_version "$empty" start
  screen_has "OK Remnawave panel: in place and started, 2 tables"
  wait_for healthy remnawave
  runs_version remnawave panel:3.1.0
  [ "$(docker exec remnawave cat /version)" = 3.1.0 ]

  wipe
  moves panel 3.2.0 3
  if containerd_store; then restore "$newer" "$STATE/key.txt" "Version: " 3.1.0 "Start Remnawave panel now?" ""; else
    restore "$newer" "$STATE/key.txt" "Start Remnawave panel now?" ""
    screen_lacks "$MAKES"
  fi
  runs_version remnawave panel:3.1.0

  # Docker downloads the image but cannot give it the tag: no way around it, asked again
  wipe
  moves panel 3.2.0 3
  rm -rf /root/fault
  faulty tag-once restore "$twice" "$STATE/key.txt" "Version: " 3.1.0 "Version: " 3.1.0 "Start Remnawave panel now?" start
  [ -d /root/fault/once ]
  [ "$(grep -c 'It cannot be downloaded.' "$SCREEN")" = 1 ]
  screen_has "OK Remnawave panel: in place and started"
  runs_version remnawave panel:3.1.0
  runs_version remnawave-worker panel:3.1.0 # both containers have the typed one

  # no number: no container and no network is ever created, and the same restore works afterwards
  wipe
  moves panel 3.2.0 3
  docker events --filter type=container --filter type=network --filter event=create --format '{{.Type}} {{.Actor.Attributes.name}}' > "$STATE/created" &
  watcher=$!
  sleep 1
  for answer in "" "EOF " "EOF 3.1.0" CTRL-C; do
    restore "$fails" "$STATE/key.txt" "Version: " "$answer"
    if [ "$answer" != CTRL-C ]; then screen_has "Without a version number the restore does not go on."; fi
    screen_has "FAILED Remnawave panel, step: download $REGISTRY/panel:3"
    screen_has "All removed. Restore can be repeated."
    nothing_of_panel
  done
  menu "Choose: " 2 BACKUP "$fails" "stays invisible" "$(cat "$STATE/key.txt")" "Version: " HANGUP
  sleep 1
  flock -w 120 /run/app-backup.lock true
  nothing_of_panel
  # the first of three images is answered, the second one is not
  restore "$all" "$STATE/key.txt" "Version: " 3.1.0 "Version: " CTRL-C
  screen_has "download $REGISTRY/panel:3.1.0"
  screen_has "FAILED Remnawave panel, step: download postgres:18-alpine, exit code 130"
  nothing_of_panel
  [ ! -s "$STATE/created" ]
  restore "$all" "$STATE/key.txt" "Version: " 3.1.0 "Version: " 18.1-alpine "Version: " 7.4.7-alpine "Start Remnawave panel now?" ""
  screen_has "OK Remnawave panel: in place, not started, 2 tables"
  runs_version remnawave panel:3.1.0
  sleep 1
  kill "$watcher"
  grep -qx 'container remnawave' "$STATE/created" # the watcher does see what is created
  grep -qx 'network remnawave-network' "$STATE/created"
}

P10() { # the page needs the network of the panel: a backup that does not bring it along is no backup
  local before fault
  make_panel
  back_up sub
  screen_has "OK Subscription Page: "
  before=$(by_time)
  sleep 1 # another second = another file name
  for fault in no-network no-details; do
    rm -rf /root/fault
    faulty "$fault" run_backup sub
    [ "$CODE" = 1 ]
    screen_lacks "OK Subscription Page"
    screen_has "FAILED Subscription Page, step: note containers, volumes and versions, exit code 1"
    [ "$(by_time)" = "$before" ]
    no_plain_files
  done
  docker network disconnect remnawave-network remnawave-subscription-page # now only the Compose file still names it
  run_backup sub
  [ "$CODE" = 1 ]
  screen_lacks "OK Subscription Page"
  screen_has "  remnawave-network: $NOT_THERE $PAGE"
  [ "$(by_time)" = "$before" ]
}
NOT_THERE="the backup lacks this network, and"

P11() { # the panel runs, but its .env is gone, so Docker cannot read its Compose file: no backup of it, and the page is still saved
  local before
  make_panel
  back_up panel
  screen_has "OK Remnawave panel: "
  before=$(newest panel)
  sleep 1 # another second = another file name
  mv /opt/remnawave/.env "$STATE/away.env"
  run_backup
  mv "$STATE/away.env" /opt/remnawave/.env
  healthy remnawave
  unreadable panel
  [ "$(newest panel)" = "$before" ]
  screen_has "OK Subscription Page: "
  run_backup
  [ "$CODE" = 0 ]
}

# ---------- names, the choice by number, the result until Enter ----------

small_apps() { # <app> ...: apps of one folder without containers, all settings are there. FOLDER of the caller = their folder in "S3"
  local app
  wipe
  for app in "$@"; do
    mkdir "/opt/n-$app"
    echo "file of $app" > "/opt/n-$app/file"
    printf '[%s]\ncopy = /opt/n-%s\n\n' "$app" "$app" >> /etc/app-backup/apps.conf
  done
  printf 'MENU_LANG=en\nS3_URL=http://127.0.0.1:9000\nS3_REGION=test-region\nS3_BUCKET=test-bucket\nS3_FOLDER=%s\nS3_KEY=test-key\nS3_SECRET=test-secret\nAGE_KEY=%s\n' \
    "${FOLDER##*/}" "$(cat "$STATE/public")" > /etc/app-backup/settings.conf
  rm -rf "$S3/test-bucket/n-"*
  mkdir "$FOLDER"
  sleep 2 # our "S3" remembers its last listing for one second
}
language() { sed -i "s/^MENU_LANG=.*/MENU_LANG=$1/" /etc/app-backup/settings.conf; }

on_server() { # <host name> <menu or run_backup> ...: as if this machine had this name
  printf 'exec unshare --uts bash -c '\''hostname %s && exec bash %s "$@"'\'' bash "$@"\n' "$1" "$SCRIPT" > /root/server.sh
  SCRIPT=/root/server.sh "${@:2}"
}

BACK="Press Enter to go back to the menu."
page() { awk -v number="$1" '/^App Backup  v/ { n++ } n == number' "$SCREEN"; } # <number>: the page and all that comes before the next one
pages() { grep -c '^App Backup  v' "$SCREEN"; }
app_lines() { page 1 | sed -nE '2,/^(Not saved|Не сохраняется) /p' | sed '$d'; } # of the first page
MENU_EN=("1. Back up now" "2. Restore" "3. Node logs" "4. S3 settings" "5. Schedule and copies" "6. Settings" "7. Logs of the script" "8. Update this script" "9. Remove this script" "0. Exit")
MENU_RU=("1. Сделать копию" "2. Восстановить" "3. Логи ноды" "4. Настройка S3" "5. Расписание и хранение" "6. Настройки" "7. Логи скрипта" "8. Обновить скрипт" "9. Удалить скрипт" "0. Выход")
ROWS_EN=("Not saved" "Node logs" Schedule Copies Encryption Upload "Used in S3" "Server disk" Update)
ROWS_RU=("Не сохраняется" "Логи ноды" Расписание Хранение Шифрование Отправка "Занято в S3" "Диск сервера" Обновление)
static_page() { # <its number> <title of every app, or "Apps" if there is none>: it has exactly the usual rows and items, by their names, whatever is on this server
  local rows=("${ROWS_EN[@]}") items=("${MENU_EN[@]}")
  page "$1" | sed '/^Choose: /,$d; /^Выбери: /,$d' > "$STATE/page" # without a page that was opened below it
  shift
  if grep '^Диск сервера ' "$STATE/page" > /dev/null; then rows=("${ROWS_RU[@]}") items=("${MENU_RU[@]}"); fi
  sed '1d; /^$/,$d; s/  .*//' "$STATE/page" | diff <(printf '%s\n' "$@" "${rows[@]}") -
  sed -nE 's/^   ([0-9]\. )/\1/p' "$STATE/page" | diff <(printf '%s\n' "${items[@]}") -
}
static() { static_page "$(pages)" "$@"; } # the last page
restore_list() { sed -nE '/(the newest backups|последние копии) \(/,/^   0  /p' "$SCREEN" | sed '1d;$d'; } # of one app
pauses() { grep -cE '^(Press Enter to go back to the menu|Нажми Enter, чтобы вернуться в меню)\.$' "$SCREEN" || true; }
saved() { sed -nE 's/^OK ([^:]+): .*/\1/p' "$SCREEN" | paste -sd,; } # the apps that were saved, in their order
nothing_started() { [ -z "$(saved)" ] && screen_lacks "read the list" && screen_lacks "stays invisible" && [ "$(pauses)" = 0 ]; }

N1() { # file names of both kinds, servers with similar names in one folder, clean-up of the local files
  local FOLDER=$S3/test-bucket/n-names size file bot_file app gone keep
  small_apps bot web my_app
  while read -r size file; do truncate -s "$size" "$FOLDER/$file"; done << 'END'
8388608 bot-bedolaga_2025-11-27_08-15-30_bot-1.tar.gz.age
8388608 bot-10-bot-20251127-081529.tar.gz.age
12288 bot-bedolaga_2025-11-26_23-59-59_x-bot-1.tar.gz.age
119537664 bot-1-bot-20251126-065917.tar.gz.age
12288 x-bot-1-web-20251126-065916.tar.gz.age
12288 web-caddy_2025-11-25_22-40-00_bot-10.tar.gz.age
500 srv-20251124-101112-my_app-20251125-120000.tar.gz.age
500 my_app_2025-11-25_11-00-00_srv-20251124-101112.tar.gz.age
500 bot-1-my_app-20251125-100000.tar.gz.age
12288 panel-remnawave_2025-11-24_09-00-12_panel-1.tar.gz.age
12288 panel-1-sub-20251124-090011.tar.gz.age
12288 subscription-page_2025-11-24_09-00-10_panel-1.tar.gz.age
12288 my_app_2025-11-28_bot-1.tar.gz.age
12288 bot-1-bot-20251228-manual.tar.gz.age
12288 bot-bedolaga_2025-12-28_10-00-0x_bot-1.tar.gz.age
12288 bot-bedolaga_2025-12-28_10-0-000_bot-1.tar.gz.age
12288 copy of bot-1-bot-20251128-000000.tar.gz.age
12288 notes.tar.gz.age
12288 notes.txt
END
  sleep 2
  # the clock of this machine is one hour ahead of the names in S3 at that time of the year
  on_server bot-1 listed bot
  restore_list | diff <(echo "   1  27.11.2025 09:15:30    8.0 MB  bot-1
   2  27.11.2025 09:15:29    8.0 MB  bot-10
   3  27.11.2025 00:59:59     12 KB  x-bot-1
   4  26.11.2025 07:59:17    114 MB  bot-1") -
  app_lines | diff <(echo "Bedolaga bot      27.11.2025 09:15 (CET) · 8.0 MB
Caddy web server  no backup of this server yet
my_app            25.11.2025 11:00 · 500 B") -
  sed -n '/^What to restore?$/,/^   0  Back$/p' "$SCREEN" | diff <(echo "What to restore?
   1  Bedolaga bot
   2  my_app
   3  Remnawave panel
   4  Subscription Page
   5  Caddy web server
   0  Back") -
  grep -qx "Used in S3        131 MB · 12 backups" "$SCREEN" # of all servers, and nothing else that lies there
  grep -qx "Upload            S3 · 127.0.0.1:9000 · test-bucket/n-names" "$SCREEN"
  on_server bot-10 listed web
  restore_list | diff <(echo "   1  26.11.2025 07:59:16     12 KB  x-bot-1
   2  25.11.2025 23:40:00     12 KB  bot-10") -
  app_lines | diff <(echo "Bedolaga bot      27.11.2025 09:15 (CET) · 8.0 MB
Caddy web server  25.11.2025 23:40 · 12 KB
my_app            no backup of this server yet") -
  on_server x-bot-1 listed my_app
  restore_list | diff <(echo "   1  25.11.2025 13:00:00     500 B  srv-20251124-101112
   2  25.11.2025 12:00:00     500 B  srv-20251124-101112
   3  25.11.2025 11:00:00     500 B  bot-1") -
  app_lines | diff <(echo "Bedolaga bot      27.11.2025 00:59 (CET) · 12 KB
Caddy web server  26.11.2025 07:59 · 12 KB
my_app            no backup of this server yet") -
  on_server srv-20251124-101112 listed panel
  restore_list | diff <(echo "   1  24.11.2025 10:00:12     12 KB  panel-1") -
  app_lines | diff <(echo "Bedolaga bot      no backup of this server yet
Caddy web server  no backup of this server yet
my_app            25.11.2025 13:00 (CET) · 500 B") -
  listed sub
  restore_list | diff <(echo "   1  24.11.2025 10:00:11     12 KB  panel-1
   2  24.11.2025 10:00:10     12 KB  panel-1") -

  language ru # a letter of two bytes takes one place
  on_server bot-1 menu "Выбери: " 2 "Номер: " 1 "Номер: " 0 "Выбери: " 0
  restore_list | diff <(echo "   1  27.11.2025 09:15:30    8,0 МБ  bot-1
   2  27.11.2025 09:15:29    8,0 МБ  bot-10
   3  27.11.2025 00:59:59     12 КБ  x-bot-1
   4  26.11.2025 07:59:17    114 МБ  bot-1") -
  app_lines | diff <(echo "Бот Бедолага      27.11.2025 09:15 (CET) · 8,0 МБ
Веб-сервер Caddy  с этого сервера копии ещё нет
my_app            25.11.2025 11:00 · 500 Б") -
  grep -qx "   4  Subscription Page" "$SCREEN"
  grep -qx "Занято в S3       131 МБ · 12 копий" "$SCREEN"
  language en

  # of an app with many backups the newest 20 are shown, whichever server they are from. The other apps keep their place
  mkdir "$FOLDER/my_app"
  for app in $(seq 10 34); do truncate -s 500 "$FOLDER/my_app/my_app_2025-11-26_10-$app-00_night.tar.gz.age"; done
  sleep 2
  listed my_app
  restore_list | sed -n '1p;20,$p' | diff <(echo "   1  26.11.2025 11:34:00     500 B  night
  20  26.11.2025 11:15:00     500 B  night
  21  Show older ones (8 more)") - # see N7
  grep -qx "   3  Remnawave panel" "$SCREEN"
  rm -r "$FOLDER/my_app"
  sleep 2

  # of the local files the newest three of each app stay, both kinds counted together. Nothing else is touched, nothing is removed in S3
  gone=(bot-1-my_app-20251001-100000 my_app_2025-10-02_10-00-00_bot-1 bot-1-web-20251001-100000 web-caddy_2025-10-02_10-00-00_bot-1)
  keep=(bot-1-my_app-20251003-100000 my_app_2025-10-04_10-00-00_bot-1 bot-1-web-20251003-100000 web-caddy_2025-10-04_10-00-00_bot-1
    bot-1-bot-20250901-100000 bot-10-my_app-20250901-100000 x-bot-1-my_app-20250901-100000 my_app_2025-09-01_10-00-00_bot-10
    my_app_2025-09-01_10-00-00_x-bot-1 web-caddy_2025-09-01_10-00-00_bot-10 bot-1-app-20250901-100000 app_2025-09-01_10-00-00_bot-1
    my_app_2025-09-01_bot-1 bot-1-my_app-20991231-manual my_app_2099-12-31_10-00-0x_bot-1 notes)
  for file in "${gone[@]}" "${keep[@]}"; do echo "made-up" > "$STORE/$file.tar.gz.age"; done
  mkdir "$STORE/bot-1-my_app-20250901-100000.tar.gz.age" # a folder with such a name
  find "$FOLDER" -type f -printf '%f %s\n' | sort > "$STATE/in-s3"
  on_server bot-1 menu "Choose: " 1 "(Enter = all): " "" "Choose: " 0
  [ "$(saved)" = "Bedolaga bot,Caddy web server,my_app" ]
  { printf '%s.tar.gz.age\n' "${keep[@]}" bot-1-my_app-20250901-100000; newest bot; newest web; newest my_app; } | sort |
    diff - <(find "$STORE" -mindepth 1 -name '*.age' -printf '%f\n' | sort)
  find "$FOLDER" -type f ! -name "$(newest bot)" ! -name "$(newest web)" ! -name "$(newest my_app)" -printf '%f %s\n' | sort | diff "$STATE/in-s3" -
  for app in bot web my_app; do
    [[ $(newest "$app") =~ ^$(label "$app")_20[0-9]{2}(-[0-9]{2}){2}_[0-9]{2}(-[0-9]{2}){2}_bot-1\.tar\.gz\.age$ ]]
    screen_has "  in S3: test-bucket/n-names/$(label "$app")/$(newest "$app")"
    page 2 | on_page "$app" "$(newest "$app")"
  done

  # back again on a new server: the app is found by the new name, and a file with the name of another app is refused
  file=$(newest my_app)
  bot_file=$(newest bot)
  cp "$(path_of "$file")" "$FOLDER/bot-bedolaga_2099-12-31_23-59-59_bot-1.tar.gz.age"
  cp /etc/app-backup/settings.conf "$STATE/settings"
  wipe
  cp "$STATE/settings" /etc/app-backup/settings.conf
  sleep 2
  restore bot-bedolaga_2099-12-31_23-59-59_bot-1.tar.gz.age "$STATE/key.txt"
  screen_has "[bot] has no line: copy = /folder"
  screen_has "FAILED Bedolaga bot, step: check that this app is not on the server yet"
  [ -z "$(find /opt -maxdepth 1 -name 'n-*')" ]
  restore "$file" "$STATE/key.txt"
  screen_has "OK my_app: in place"
  restore "$bot_file" "$STATE/key.txt"
  screen_has "OK Bedolaga bot: in place"
  [ "$(cat /opt/n-my_app/file /opt/n-bot/file | paste -sd,)" = "file of my_app,file of bot" ]
  [ "$(in_list my_app) $(in_list bot)" = "1 1" ]
}

N2() { # the choice by number, right and wrong, at both questions. One of several apps fails
  local FOLDER=$S3/test-bucket/n-choice pair files secret key_file
  local hint="There is no such number. Take one from the list, 0 = back."
  small_apps one two web
  for pair in "2=two" "3 1=one,Caddy web server" "1,3=one,Caddy web server" "2, 1=one,two" "2 2=two" "=one,two,Caddy web server"; do
    files=$(by_time | wc -l)
    menu "Choose: " 1 "(Enter = all): " "${pair%%=*}" "Choose: " 0
    [ "$(saved)" = "${pair#*=}" ]
    [ $(($(by_time | wc -l) - files)) = "$(tr , '\n' <<< "${pair#*=}" | wc -l)" ]
    grep -qx "Done, everything is saved." "$SCREEN"
    [ "$(pauses)" = 1 ]
    sleep 1 # another second = another file name
  done
  grep -qx "   3  Caddy web server" "$SCREEN"
  grep -qx "   0  Back" "$SCREEN"

  # nothing starts after 0 or a wrong answer. A key pasted here is on the screen once, as typed, and nowhere else
  files=$(by_time)
  secret=$(grep AGE-SECRET-KEY "$STATE/other.txt")
  key_file=$(sed 1G "$STATE/other.txt") # the whole file, with an empty line in it
  menu "Choose: " 1 "(Enter = all): " 0 "Choose: " 0
  nothing_started
  screen_lacks "$hint"
  menu "Choose: " 1 "(Enter = all): " 4 "(Enter = all): " two "(Enter = all): " "*" "(Enter = all): " "1 4" "(Enter = all): " "2 0" "(Enter = all): " 01 \
    "(Enter = all): " 1-2 "(Enter = all): " , "(Enter = all): " 1, "(Enter = all): " 1,,2 "(Enter = all): " "$secret" "(Enter = all): " "$key_file" "(Enter = all): " 0 "Choose: " 0
  nothing_started
  [ "$(grep -cxF "$hint" "$SCREEN")" = 12 ]
  [ "$(shown "$secret")" = 2 ]
  menu "Choose: " 2 "Number: " 99 "Number: " "" "Number: " "$(s3_apps | grep -nx two | cut -d: -f1)" "Number: " "" "Number: " 99 "Number: " one "Number: " "*" "Number: " "1 2" "Number: " 01 "Number: " , "Number: " 1, \
    "Number: " "$secret" "Number: " "$key_file" "Number: " 0 "Choose: " 0
  nothing_started
  [ "$(grep -cxF "$hint" "$SCREEN")" = 12 ]
  [ "$(shown "$secret")" = 2 ]
  if grep -rlF -- "${secret:0:20}" /etc/app-backup "$STORE" "$LOGS"; then return 1; fi
  [ "$(by_time)" = "$files" ]
  menu "Choose: " 1 "(Enter = all): " 9 "(Enter = all): " 1 "Choose: " 0 # a right one after a wrong one
  [ "$(saved)" = one ]
  language ru
  menu "Выбери: " 1 "(Enter = всё): " 4 "(Enter = всё): " 0 "Выбери: " 0
  grep -qx "Такого номера нет. Нужен номер из списка, 0 = назад." "$SCREEN"
  grep -qx "   3  Веб-сервер Caddy" "$SCREEN"

  # one fails, the others are saved, and the last line names it
  rm -r /opt/n-one
  sleep 1
  run_backup
  [ "$CODE" = 1 ]
  [ "$(saved)" = "two,Веб-сервер Caddy" ]
  [ "$(tail -n 1 "$SCREEN")" = "НЕ сохранено: one. Причина выше, у слова ОШИБКА." ]
  run_is "копия вручную" "FAILED one"
  language en
  sleep 1
  files=$(by_time | wc -l)
  menu "Choose: " 1 "(Enter = all): " "1 2" "Choose: " 0
  [ "$(saved)" = two ]
  screen_has "FAILED one, step: pack and encrypt"
  grep -qx "NOT saved: one. See FAILED above." "$SCREEN"
  screen_lacks "Done, everything is saved."
  [ "$(by_time | wc -l)" = $((files + 1)) ]
  [ "$(number_of "$(newest two)")" = 1 ]
  rm -r /opt/n-web
  sleep 1
  run_backup
  [ "$CODE" = 1 ]
  [ "$(saved)" = two ]
  [ "$(tail -n 1 "$SCREEN")" = "NOT saved: one, Caddy web server. See FAILED above." ]
  run_is "backup by hand" "FAILED one, Caddy web server"
  sleep 1
  run_backup two # without the menu: the name as in the list
  [ "$CODE" = 0 ]
  [ "$(tail -n 1 "$SCREEN")" = "Done, everything is saved." ]
}

N3() { # a result stays until an Enter that comes after it, then a fresh page
  local FOLDER=$S3/test-bucket/n-pause secret
  small_apps one two
  menu "Choose: " 2 "Choose: " 0
  screen_has "There are no backups in S3 yet."
  [ "$(pauses)" = 1 ]

  # Enter typed too early, together with the number and during a step, does not skip the result
  menu "Choose: " 1 "(Enter = all): " $'1\n\n' "read the list" "" "$BACK" "WAIT 3" "Choose: " 0
  [ "$(pauses)" = 1 ]
  screen_has "(the wait is over)"
  [ -z "$(sed -n "/^$BACK\$/,/^(the wait is over)\$/p" "$SCREEN" | sed '1d;$d' | tr -d '[:space:]')" ]
  [ "$(pages)" = 2 ]
  page 1 | grep -xE 'one +no backup of this server yet'
  page 2 | on_page one "$(newest one)" # the new page has asked S3 again
  page 2 | grep -x "Choose: 0"                                            # the keyboard is visible again

  # the old page is pushed up by as many lines as the window has, not wiped. Before the first page nothing is moved
  printf 'stty rows 7 cols 90\nexec bash %s\n' "$SCRIPT" > /root/then.sh
  SCRIPT=/root/then.sh menu "Choose: " 1 "(Enter = all): " 1 "$BACK" 0 "Choose: " 0
  [ "$(pages)" = 2 ]
  tr -d '\r' < "$SCREEN.raw" | tr '\n' '~' > "$STATE/raw"
  [ "$(grep -oF $'\x1b[7H~~~~~~~\x1b[H  look at the backups in S3~\x1b[K~App Backup  v' "$STATE/raw" | wc -l)" = 1 ]
  [ "$(grep -oE $'\x1b\\[[0-9;]*[A-JST]' "$STATE/raw" | wc -l)" = 2 ] # and no other sequence that moves or wipes

  # what is pasted there is not shown and answers nothing
  secret=$(grep AGE-SECRET-KEY "$STATE/other.txt")
  menu "Choose: " 1 "(Enter = all): " 2 "$BACK" "$(sed 1G "$STATE/other.txt")"$'\n1\n1\n3' "Choose: " 0
  [ "$(shown "$secret")" = 0 ]
  [ "$(pages) $(pauses) $(grep -cx "What to back up?" "$SCREEN")" = "2 1 1" ]
  screen_lacks "There is no node on this server"

  # the end of input and a lost connection end the script
  printf 'bash %s; echo "exit $?"; stty -a | grep -ow -- "-*echo"\n' "$SCRIPT" > /root/then.sh
  SCRIPT=/root/then.sh menu "Choose: " 1 "(Enter = all): " 1 "$BACK" "EOF "
  [ "$(tail -n 2 "$SCREEN" | xargs)" = "exit 0 echo" ]
  sleep 1 # another second = another file name
  menu "Choose: " 1 "(Enter = all): " 1 "$BACK" HANGUP
  nobody_left

  # where else: after the settings and after everything that has failed. Not after "back", a wrong key in the menu and the language
  menu "Choose: " 4 "Choose: " 1 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" "" "S3 access key" "" "S3 secret key" "" "Choose: " 0
  screen_has "S3 answers. Wrote and read a file in test-bucket/n-pause"
  [ "$(pauses)" = 1 ]
  restore "$(newest one)" "$STATE/other.txt"
  screen_has "FAILED one, step: decrypt and check the whole file"
  [ "$(pauses)" = 1 ]
  mv /opt/n-two /opt/n-two.away
  menu "Choose: " 1 "(Enter = all): " 2 "Choose: " 0
  mv /opt/n-two.away /opt/n-two
  screen_has "FAILED two, step: pack and encrypt"
  [ "$(pauses)" = 1 ]
  pkill -f 'rclone serve s3'
  menu "Choose: " 2 "Choose: " 0
  start_s3
  screen_has "S3 did not answer."
  screen_has "Details: item 7, the first line."
  [ "$(pauses)" = 1 ]
  menu "Choose: " x "Choose: " "" "Choose: " 1 "(Enter = all): " 0 "Choose: " 2 "Number: " 0 "Choose: " 4 "Choose: " 0 \
    "Choose: " 6 "Choose: " 2 "Выбери: " 6 "Выбери: " 2 "Choose: " 0
  [ "$(pages) $(pauses)" = "8 0" ]
  [ "$(grep -cx "  look at the backups in S3" "$SCREEN")" = 2 ] # S3 is asked at the start and by the restore, not for every page

  # without the menu nothing waits, and there are only plain lines
  run_backup < /dev/null
  [ "$CODE" = 0 ]
  [ "$(saved)" = one,two ]
  [ "$(pauses)" = 0 ]
  screen_lacks "What to back up?"
  if LC_ALL=C grep '[[:cntrl:]]' "$SCREEN"; then return 1; fi
}

N6() { # an app whose files were called differently by every version: it is one app, each of its backups comes back, and they are counted together
  local FOLDER=$S3/test-bucket/n-allnames version app file files=()
  small_apps panel admin
  for version in f48a085 f72fe2c 466cf88 now; do
    if [ "$version" = now ]; then
      find "$FOLDER" -type f -exec sha256sum {} + | sort > "$STATE/in-s3"
      cp "$HERE/../app-backup.sh" /root/old.sh
    else old_version "$version" > /root/old.sh; fi
    for app in panel admin; do echo "$app by $version" > "/opt/n-$app/file"; done
    sleep 1 # another second = another file name
    SCRIPT=/root/old.sh run_backup
    [ "$CODE" = 0 ]
    for app in panel admin; do files+=("$app $version $(newest "$app")"); done
  done
  [ "$(printf '%s\n' "${files[@]}" | sort -u | wc -l)" = 8 ]
  [ "$(by_time | wc -l)" = 8 ]
  find "$FOLDER" -type f -exec sha256sum {} + | sort | comm -13 "$STATE/in-s3" - | sed 's|.*/n-allnames/||' | sort |
    diff - <(printf '%s\n' "remnawave-admin/$(newest admin)" "remnawave-panel/$(newest panel)") # nothing else is new, nothing was changed or moved
  find "$FOLDER" -type f -exec sha256sum {} + | sort | comm -23 "$STATE/in-s3" - | diff /dev/null -
  for app in panel admin; do # on this server the three newest of all names together
    find "$STORE" -maxdepth 1 -name '*.age' -printf '%f\n' | grep -xF "$(in_s3 | awk -v app="$app" '$3 == app { print $4 }')" | sort |
      diff - <(in_s3 | awk -v app="$app" '$3 == app { print $4 }' | head -n 3 | sort)
  done
  [ "$(find "$STORE" -maxdepth 1 -name '*.age' | wc -l)" = 6 ]
  sleep 2 # our "S3" remembers its last listing for one second

  menu "Choose: " 2 "Number: " 1 "Number: " 0 "Choose: " 0
  sed -n '/^What to restore?$/,/^   0  Back$/p' "$SCREEN" | diff - <(printf '%s\n' "What to restore?" "   1  Remnawave Admin" "   2  Remnawave panel" "   0  Back")
  [ "$(restore_list | wc -l)" = 4 ]
  static "Remnawave panel" "Remnawave Admin"
  page 1 | on_page panel "$(newest panel)"
  page 1 | on_page admin "$(newest admin)"
  for file in "${files[@]}"; do
    read -r app version file <<< "$file"
    rm -r "/opt/n-$app"
    restore "$file" "$STATE/key.txt"
    screen_has "OK $(title "$app"): in place"
    [ "$(cat "/opt/n-$app/file")" = "$app by $version" ]
  done
  [ "$(apps_in_list)" = "[panel] [admin]" ]
}

N7() { # more backups than the list shows: 21 opens the older ones, and the number then takes the right file
  local FOLDER=$S3/test-bucket/n-many real count server
  lines() { restore_list | grep -cE '^ +[0-9]+  [0-9.]{10} [0-9:]{8} '; }
  fill() { # <how many>: one every minute, the newest at noon. Number 57 is a real one
    local i
    rm -rf "$FOLDER/many"
    mkdir "$FOLDER/many"
    for i in $(seq "$1"); do
      if [ "$i" = 57 ]; then cp "$STATE/real.age" "$FOLDER/many/many_$(date -u -d "2026-11-30 12:00 UTC $((i - 1)) minutes ago" +%F_%H-%M-%S)_$server.tar.gz.age"; else
        truncate -s "$((1000 + i))" "$FOLDER/many/many_$(date -u -d "2026-11-30 12:00 UTC $((i - 1)) minutes ago" +%F_%H-%M-%S)_$server.tar.gz.age"
      fi
    done
    [ "$(by_time | wc -l)" = "$1" ]
    sleep 2 # our "S3" remembers its last listing for one second
  }
  server=$(hostname -s)
  small_apps many
  echo "number 57" > /opt/n-many/file
  run_backup
  [ "$CODE" = 0 ]
  real=$(path_of "$(newest many)")
  mv "$real" "$STATE/real.age"

  fill 20
  menu "Choose: " 2 "Number: " 1 "Number: " 21 "Number: " 0 "Choose: " 0
  screen_lacks "Show older ones"
  screen_has "There is no such number. Take one from the list, 0 = back."
  [ "$(lines)" = 20 ]
  for count in 21 99 105; do
    fill "$count"
    menu "Choose: " 2 "Number: " 1 "Number: " 0 "Choose: " 2 "Number: " 1 "Number: " 21 "Number: " 0 "Choose: " 0
    [ "$(grep -cx "  21  Show older ones ($((count - 20)) more)" "$SCREEN")" = 2 ]
    [ "$(lines)" = $((20 + 20 + (count > 99 ? 99 : count))) ]
    if [ "$count" -gt 99 ]; then screen_has "  (these are the 99 newest, the others are in S3)"; else screen_lacks "the others are in S3"; fi
  done
  menu "Choose: " 2 "Number: " 1 "Number: " 21 "Number: " 100 "Number: " 99 "stays invisible" "$(cat "$STATE/key.txt")" "Choose: " 0
  screen_has "FAILED many, step: decrypt and check the whole file" # a made-up file
  rm -r /opt/n-many
  menu "Choose: " 2 "Number: " 1 "Number: " 21 "Number: " 57 "stays invisible" "$(cat "$STATE/key.txt")" "Choose: " 0
  grep -qx "many, backup $(second_of "$(by_time | sed -n 57p)"):" "$SCREEN"
  screen_has "OK many: in place"
  [ "$(cat /opt/n-many/file)" = "number 57" ]
  rm "$STATE/real.age"
}

restored_lines() { restore_list | sed -nE 's/^ +([0-9]+)  ([0-9.]{10} [0-9:]{8}) .*/\1 \2/p'; } # number and time, also of several lists behind each other

F1() { # a folder in S3 for each app, beside the files of earlier versions: one list by time, and both kinds can be restored
  local FOLDER=$S3/test-bucket/n-folders old_app old_web new_app new_web file before=()
  small_apps web my_app
  old_version f72fe2c > /root/old.sh
  echo "4ec0f667692a25e0abaa6dba39ea3d0ec9d21f5aa6c9a6472bb3f7af5f51fef5  /root/old.sh" | sha256sum -c -
  SCRIPT=/root/old.sh run_backup web
  sleep 1 # another second = another file name
  SCRIPT=/root/old.sh run_backup my_app
  [ -e "$STORE/last-error.log" ] # nothing was filtered in it, so the first start of this version takes it away
  old_web=$(newest web)
  old_app=$(newest my_app)
  [ "$(find "$FOLDER" -type f -printf '%P\n' | sort)" = "$(printf '%s\n' "$old_app" "$old_web" | sort)" ]
  echo "second version" > /opt/n-my_app/file
  sleep 1

  # a "/" at the end of the folder: saved by an earlier version, and typed today
  sed -i 's|^S3_FOLDER=.*|S3_FOLDER=n-folders/|' /etc/app-backup/settings.conf
  run_backup my_app
  [ "$CODE" = 0 ]
  new_app=$(newest my_app)
  screen_has "  in S3: test-bucket/n-folders/my_app/$new_app"
  [ ! -e "$STORE/last-error.log" ]
  sleep 1
  menu "Choose: " 4 "Choose: " 1 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" n-folders// "S3 access key" "" "S3 secret key" "" \
    "Choose: " 1 "(Enter = all): " 1 "Choose: " 0
  screen_has "S3 answers. Wrote and read a file in test-bucket/n-folders"
  grep -qxE "Upload +S3 · 127\.0\.0\.1:9000 · test-bucket/n-folders" "$SCREEN"
  grep -qx 'S3_FOLDER=n-folders' /etc/app-backup/settings.conf
  new_web=$(newest web)
  find "$FOLDER" -type f -printf '%P\n' | sort > "$STATE/in-s3"
  printf '%s\n' app-backup-test.txt "$old_app" "$old_web" "my_app/$new_app" "web-caddy/$new_web" | sort | diff - "$STATE/in-s3"

  # files of others, a second level, copies in the folder of another app, made-up times: not shown and not counted
  for file in my_app/deeper/my_app_2099-12-31_10-00-00_x.tar.gz.age my/my_app_2099-12-31_10-00-00_x.tar.gz.age app/my_app_2099-12-31_10-00-00_x.tar.gz.age \
    web-caddy/my_app_2099-12-31_10-00-00_x.tar.gz.age my_app/x-my_app-20991231-100000.tar.gz.age my_app/my_app_2099-12-31_10-00-0x_x.tar.gz.age \
    my_app/my_app_2099-12-31.tar.gz.age my_app/notes.txt other/report_2099-12-31.tar.gz x-my_app-20991231-manual.tar.gz.age; do
    mkdir -p "$(dirname "$FOLDER/$file")"
    truncate -s 12288 "$FOLDER/$file"
  done
  sleep 2 # our "S3" remembers its last listing for one second
  menu "Choose: " 2 "Number: " 1 "Number: " 0 "Choose: " 2 "Number: " 2 "Number: " 0 "Choose: " 0
  find "$FOLDER" -type f -printf '%P\n' | grep -vxF -f "$STATE/in-s3" | sed "s|^|$FOLDER/|" | xargs rm
  sed -n '/^What to restore?$/,/^   0  Back$/p' "$SCREEN" | sort -u | diff - <(printf '%s\n' "   0  Back" "   1  my_app" "   2  Caddy web server" "What to restore?")
  restored_lines | diff - <(echo "1 $(second_of "$new_app")
2 $(second_of "$old_app")
1 $(second_of "$new_web")
2 $(second_of "$old_web")")
  page 1 | on_page my_app "$new_app"
  page 1 | on_page web "$new_web"

  # a new server knows none of these names. The heading says which backup it is
  grep -v '^APPS_SEEN' /etc/app-backup/settings.conf > "$STATE/settings"
  wipe
  cp "$STATE/settings" /etc/app-backup/settings.conf
  restore "$old_app" "$STATE/key.txt"
  grep -qx "my_app, backup $(second_of "$old_app"):" "$SCREEN"
  grep -qE '^OK my_app: in place, not started, [0-9]+ s$' "$SCREEN"
  [ "$(cat /opt/n-my_app/file)" = "file of my_app" ]
  rm -r /opt/n-my_app
  restore "$new_app" "$STATE/key.txt"
  grep -qx "my_app, backup $(second_of "$new_app"):" "$SCREEN"
  [ "$(cat /opt/n-my_app/file)" = "second version" ]
  language ru
  menu "Выбери: " 2 КОПИЯ "$new_web" "На экране его не видно" "$(cat "$STATE/key.txt")" "Выбери: " 0
  grep -qx "Веб-сервер Caddy, копия $(second_of "$new_web"):" "$SCREEN"
  grep -qE '^OK Веб-сервер Caddy: на месте, не запущено, [0-9]+ с$' "$SCREEN"
  [ "$(cat /opt/n-web/file)" = "file of web" ]
  [ "$(find "$FOLDER" -type f -printf '%P\n' | sort)" = "$(cat "$STATE/in-s3")" ] # nothing was moved or removed

  # an Enter while S3 is asked does not answer the next question. The version before shows that this test would notice it
  mkdir -p /root/fault
  printf '#!/bin/sh\nsleep 2\nexec /usr/local/bin/rclone "$@"\n' > /root/fault/rclone
  chmod 755 /root/fault/rclone
  before=("Choose: " 2 "${SETTINGS[@]/backups/n-folders}")
  wipe
  SCRIPT=/root/old.sh PATH=/root/fault:$PATH menu "${before[@]}" "Public age key" "$(cat "$STATE/public")" "Saved. Wrote" "WAIT 1" "There is no such number. Take one from the list, 0 = back." "" "Number: " 0 "Choose: " 0
  wipe
  PATH=/root/fault:$PATH menu "${before[@]}" "S3 answers. Wrote" "WAIT 1" "Number: " 0 "Choose: " 0
  screen_lacks "There is no such number."
  rm /root/fault/rclone
}

F2() { # no folder in the settings: the folders of the apps lie directly in the bucket, beside everything else that is there
  local top=$S3/top-bucket FOLDER=$S3/top-bucket web app old key file
  local first=("S3 address" http://127.0.0.1:9000 "S3 region" test-region "S3 bucket" top-bucket "Folder in" ""
    "S3 access key" test-key "S3 secret key" test-secret)
  local before=("S3 address" "" "S3 region" "" "S3 bucket" "") after=("S3 access key" "" "S3 secret key" "")
  key=$(cat "$STATE/key.txt")
  uploaded_as() { sed -nE "s|^  in S3: top-bucket/$1||p" "$SCREEN"; } # <folder>/: the name of the file behind it
  FOLDER=$S3/test-bucket/n-top small_apps web my_app
  english
  rm -rf "$top"
  cp -r "$S3/test-bucket" "$top" # the folders of all other tests
  for file in remnawave_backup_panel_2026-12-27_00_00_12.tar.gz.age rw-backup/remnawave_backup_panel_2026-12-27_00_00_12.tar.gz.age \
    rw-backup/a/b/c/d/my_app_2099-12-31_10-00-00_x.tar.gz.age my_app/deeper/my_app_2099-12-31_10-00-00_x.tar.gz.age notes.txt; do
    mkdir -p "$(dirname "$top/$file")"
    truncate -s 12288 "$top/$file"
  done
  find "$top" -type f -printf '%P\n' | sort > "$STATE/in-s3"
  mkdir -p /root/fault # our "S3" keeps the files in ordinary folders, where a//b is a/b. So this notes the addresses themselves
  # shellcheck disable=SC2016 # for the shell of the stand-in
  printf '#!/bin/sh\nfor word; do case $word in store:*) echo "$word" >> /root/fault/addresses ;; esac; done\nexec /usr/local/bin/rclone "$@"\n' > /root/fault/rclone
  chmod 755 /root/fault/rclone
  rm -f /root/fault/addresses

  # the first setup, Enter at the folder
  PATH=/root/fault:$PATH menu "Choose: " 4 "Choose: " 1 "${first[@]}" "Choose: " 1 "Public age key" "$(cat "$STATE/public")" "(Enter = all): " "" "Choose: " 0
  screen_has "Folder in the bucket (/ = no folder) []: "
  grep -qx "S3 answers. Wrote and read a file in top-bucket" "$SCREEN"
  web=$(uploaded_as web-caddy/)
  app=$(uploaded_as my_app/)
  find "$top" -type f -printf '%P\n' | sort | comm -13 "$STATE/in-s3" - | diff - <(printf '%s\n' app-backup-test.txt "my_app/$app" "web-caddy/$web" | sort)
  sort -u /root/fault/addresses | diff - <(printf 'store:top-bucket%s\n' "" /app-backup-test.txt "/my_app/$app" "/web-caddy/$web" | sort)
  page 3 | grep -x "Upload            S3 · 127.0.0.1:9000 · top-bucket"
  page 3 | grep -xF "Used in S3        $(stat -c %s "$top/my_app/$app" "$top/web-caddy/$web" | paste -sd+ | bc | numfmt --to=iec --suffix=B | sed -E 's/[KM]?B$/ &/') · 2 backups"

  # a new server, set up the same way
  wipe
  PATH=/root/fault:$PATH menu "Choose: " 2 "${first[@]}" "Number: " 2 "Number: " 1 "stays invisible" "$key" "Choose: " 2 "Number: " 1 "Number: " 1 "stays invisible" "$key" "Choose: " 0
  sed -n '/^What to restore?$/,/^   0  Back$/p' "$SCREEN" | sort -u | diff - <(printf '%s\n' "   0  Back" "   1  my_app" "   2  Caddy web server" "What to restore?")
  screen_has "OK my_app: in place"
  screen_has "OK Caddy web server: in place"
  [ "$(cat /opt/n-my_app/file /opt/n-web/file | paste -sd,)" = "file of my_app,file of web" ]
  if grep -E '//|/$' /root/fault/addresses; then return 1; fi

  # a server that has a folder, and backups in it
  FOLDER=$S3/test-bucket/n-moved small_apps web my_app
  sed -i 's/^S3_BUCKET=.*/S3_BUCKET=top-bucket/' /etc/app-backup/settings.conf
  mkdir "$top/n-moved"
  sleep 2 # our "S3" remembers its last listing for one second
  run_backup
  [ "$CODE" = 0 ]
  old=$(uploaded_as n-moved/my_app/)
  echo "second version" > /opt/n-my_app/file
  find "$top" -type f ! -name app-backup-test.txt -exec sha256sum {} + | sort > "$STATE/in-s3"
  menu "Choose: " 4 "Choose: " 1 "${before[@]}" "Folder in" / "${after[@]}" "Choose: " 4 "Choose: " 1 "${before[@]}" "Folder in" "" "${after[@]}" \
    "Choose: " 1 "(Enter = all): " 2 "Choose: " 2 "Number: " 1 "Number: " 0 "Choose: " 0
  screen_has "Folder in the bucket (/ = no folder) [n-moved]: "
  screen_has "Folder in the bucket (/ = no folder) []: "
  grep -qx "S3_FOLDER=''" /etc/app-backup/settings.conf
  [ -s "$top/my_app/$(uploaded_as my_app/)" ]
  find "$top" -type f ! -name app-backup-test.txt -exec sha256sum {} + | sort | comm -23 "$STATE/in-s3" - | diff /dev/null - # what was there is unchanged
  [ "$(restore_list | wc -l)" = 2 ] # the first one of this test and the new one, not the one in the folder

  # the folder typed again: the older ones are back in the list
  rm -r /opt/n-my_app
  menu "Choose: " 4 "Choose: " 1 "${before[@]}" "Folder in" n-moved "${after[@]}" "Choose: " 2 "Number: " 1 "Number: " 1 "stays invisible" "$key" "Choose: " 0
  [ "$(restore_list | wc -l)" = 1 ]
  screen_has "OK my_app: in place"
  [ "$(cat /opt/n-my_app/file) $(path_of "$old")" = "file of my_app $top/n-moved/my_app/$old" ]
  rm -r /root/fault/rclone "$top"
}

# ---------- the log: what is never in it, and what happens without it ----------

builds() { # <app> <line of its Dockerfile> ...: small_apps with a container that is built here. It never starts
  small_apps "$1"
  echo "start = /opt/n-$1" >> /etc/app-backup/apps.conf
  printf '%s\n' "FROM busybox:1.37" "${@:2}" 'CMD ["sleep", "1000000"]' > "/opt/n-$1/Dockerfile"
  # shellcheck disable=SC2016 # Docker Compose warns about this one
  printf 'name: %s\nservices:\n  app: {build: ., container_name: demo_%s, network_mode: none, environment: {NOTE: "abc$quietmeadow"}}\n' "$1" "$1" > "/opt/n-$1/docker-compose.yml"
}
taken_away() { # <app>: as on a server that does not know it, also nothing of its build. S3 and the settings stay
  docker container rm -f "demo_$1" || true
  rm -rf "/opt/n-$1"
  docker builder prune -af
}

R1() { # secrets, on purpose: a build that prints its settings, wrong keys, broken files. The log names the command and its code, and has none of them
  local FOLDER=$S3/test-bucket/n-loud good word
  local s3=("Choose: " 4 "Choose: " 1 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" "" "S3 access key" "" "S3 secret key")
  # shellcheck disable=SC2016 # for the shell of the build
  builds loud "COPY .env /settings" 'RUN cat /settings && echo MARK-build-$((40+2))'
  cat > /opt/n-loud/.env << 'END'
DB_PASSWORD=quietriver
MODE=production # of the made-up app
ODD='pa$$ word "100%s"'
END
  (cd /opt/n-loud && docker compose create --build)
  run_backup
  [ "$CODE" = 0 ]
  good=$(newest loud)
  taken_away loud
  restore "$good" "$STATE/key.txt" "Start loud now?" ""
  screen_has "OK loud: in place, not started"
  only_full MARK-build-42
  only_full "level=warning ***"
  # shellcheck disable=SC2016 # the dollar signs of the password
  for word in quietriver production 'pa$$ word' quietmeadow; do nowhere "$word"; done

  # what a program of others says stays on the server
  mkdir -p /root/fault
  # shellcheck disable=SC2016
  printf '#!/bin/sh\n[ "$1" != copyto ] || { echo "MARK-rclone quietriver" >&2; exit 9; }\nexec /usr/local/bin/rclone "$@"\n' > /root/fault/rclone
  chmod 755 /root/fault/rclone
  PATH=/root/fault:$PATH run_backup
  [ "$CODE" = 1 ]
  run_is "backup by hand" "FAILED loud"
  failed_command "rclone copyto" 9 "MARK-rclone ***"
  sed -i 's/ quietriver//' /root/fault/rclone # a new server cannot know a password that is still in the encrypted file
  taken_away loud
  PATH=/root/fault:$PATH restore "$good" "$STATE/key.txt"
  run_is restore "FAILED loud"
  failed_command "rclone copyto" 9 MARK-rclone
  rm /root/fault/rclone

  menu "${s3[@]}" wrong-secret-4711 "Choose: " 0
  screen_has "S3 did NOT answer. Check the S3 values."
  screen_lacks wrong-secret
  run_is "S3 settings" "FAILED -"
  failed_command "rclone lsf" "[1-9]" "Failed to lsf"
  nowhere wrong-secret
  menu "${s3[@]}" test-secret "Choose: " 0
  run_is "S3 settings" OK

  # Docker Compose prints the broken line. The log has only the line that shows it
  restore "$good" "$STATE/key.txt" "Start loud now?" ""
  for word in env compose; do
    # shellcheck disable=SC2016
    if [ "$word" = env ]; then echo 'quietriver!' >> /opt/n-loud/.env; else
      sed -i '/quietriver!/d' /opt/n-loud/.env
      sed -i 's/abc$quietmeadow/${quietriver/' /opt/n-loud/docker-compose.yml
    fi
    run_backup
    [ "$CODE" = 1 ]
    screen_has "/opt/n-loud: Docker cannot read the Compose file. Correct it, then back up again."
    grep -E '^[0-9:]{8}    docker compose config: code [1-9][0-9]*, [0-9]+ s$' "$(short_part)"
    grep -E '^[0-9:]{8}    This shows the reason: cd /opt/n-loud && docker compose config -q$' "$(short_part)"
    nowhere quietriver
    { bash -c "$(sed -n 's/.*This shows the reason: //p' "$(short_part)")" 2>&1 || true; } | grep quietriver
  done
}

R2() { # a build with 200 000 lines, one that is killed in the middle, and a log that cannot be written: the work goes on without it
  local FOLDER=$S3/test-bucket/n-big big way step="build and create the containers"
  # shellcheck disable=SC2016
  builds big "RUN seq 200000 && sleep 14" 'RUN echo MARK-end-$((40+3))'
  (cd /opt/n-big && docker compose create --build)
  run_backup
  [ "$CODE" = 0 ]
  big=$(newest big)
  # shellcheck disable=SC2016
  printf 'file=$(ls %s/*.full.log | tail -n 1)\nfor i in 1 2 3 4 5 6 7 8; do sleep 1; wc -c < "$file"; done > %s/sizes\n' "$LOGS" "$STATE" > /root/sizes.sh
  # shellcheck disable=SC2016
  echo 'sleep 6; pkill -KILL -s "$(pgrep -o -f "^bash /root/app-backup\.sh$")"' > /root/kill.sh

  # nothing is written before the build has ended, then its last 1000 lines
  taken_away big
  restore "$big" "$STATE/key.txt" "$step" "TYPE  after bash /root/sizes.sh" # the Enter answers the question about the start
  screen_has "OK big: in place, not started"
  [ "$(wc -l < "$STATE/sizes") $(sort -u "$STATE/sizes" | wc -l)" = "8 1" ]
  run_is restore OK
  in_full " lines left out)"
  only_full MARK-end-43
  [ "$(wc -l < "$(full_part)")" -lt 1200 ]

  # interrupted: what it had said is there. Killed: both parts end where it was, and nothing unfiltered lies around
  taken_away big
  restore "$big" "$STATE/key.txt" "$step" "CTRL-C after sleep 8"
  screen_has "All removed. Restore can be repeated."
  run_is restore "FAILED big"
  in_full " lines left out)"
  grep "  FAILED big, step: $step, exit code 130$" "$(short_part)"
  taken_away big
  menu "Choose: " 2 BACKUP "$big" "stays invisible" "$(cat "$STATE/key.txt")" "$step" "TYPE  after bash /root/kill.sh" || true
  flock -w 20 /run/app-backup.lock true
  [ "$(tail -n 1 "$(short_part)" | cut -c11-)" = "big: $step" ]
  [ "$(tail -n 1 "$(full_part)" | cut -c11-)" = "\$ docker compose create --build" ]
  [ "$(wc -l < "$(full_part)")" -lt 100 ]
  menu "Choose: " 7 "Number: " 0 "Choose: " 0
  grep -E '^   1  [0-9.]{10} [0-9:]{8}  restore +  cut off$' "$SCREEN"
  [ ! -e "$STORE/work" ]
  taken_away big

  small_apps one two
  rm -r /opt/n-two
  for way in file full; do
    rm -rf "$LOGS"
    if [ "$way" = file ]; then echo "made-up" > "$LOGS"; else
      mkdir -m 700 "$LOGS"
      mount -t tmpfs -o size=64k,mode=700 made-up "$LOGS"
      dd if=/dev/zero of="$LOGS/filler" bs=1k || true
    fi
    sleep 1 # another second = another file name
    run_backup one
    [ "$CODE" = 0 ]
    [ "$way" = full ] || screen_has "No log is written: $LOGS is not accessible. The work goes on."
    cmp "$STORE/$(newest one)" "$(path_of "$(newest one)")"
    rm -r /opt/n-one
    restore "$(newest one)" "$STATE/key.txt"
    screen_has "OK one: in place"
    [ "$(cat /opt/n-one/file)" = "file of one" ]
    if grep -iE "no space left|write error|write failure" "$SCREEN"; then return 1; fi
    run_backup two
    [ "$CODE" = 1 ]
    screen_has "NOT saved: two."
    if grep -iE "no space left|write error|write failure" "$SCREEN"; then return 1; fi
    [ "$way" = file ] || umount "$LOGS"
  done
  rm -r "$LOGS"
}

R3() { # every kind of run is written down, good or failed; who may read it, how many stay, and page 7 without colours
  local FOLDER=$S3/test-bucket/n-runs SCRIPT=$PLACE number name
  at_place one two
  rm -r /opt/n-two
  menu "Choose: " 7 "Choose: " 0
  screen_has "There are no records yet."
  [ ! -e "$LOGS" ]

  run_backup one
  run_is "backup by hand" OK
  run_backup
  [ "$CODE" = 1 ]
  run_is "backup by hand" "FAILED two"
  failed_command tar 2 "Cannot stat"
  menu "${SWITCH_ON[@]}" "Choose: " 0
  run_is "schedule settings" OK
  at_night
  [ "$CODE" = 1 ]
  run_is "backup by schedule" "FAILED two"
  menu "Choose: " 5 "Choose: " 3 "Number: " 2 "Choose: " 0
  at_night
  [ "$CODE" = 0 ]
  run_is "backup by schedule" OK
  menu "Choose: " 4 "Choose: " 2 "Choose: " 0
  run_is "S3 test" OK
  pkill -f 'rclone serve s3'
  menu "Choose: " 4 "Choose: " 2 "Choose: " 0
  run_is "S3 test" "FAILED -"
  start_s3
  menu "Choose: " 8 "Choose: " 0
  run_is update "FAILED -"
  failed_command curl 7 "curl: (7)"
  restore "$(newest one)" "$STATE/key.txt"
  run_is restore "FAILED one" # it is here already
  rm -r /opt/n-one
  restore "$(newest one)" "$STATE/key.txt"
  run_is restore OK
  mkdir -p /root/fault
  printf '#!/bin/sh\necho MARK-curl >&2\nexit 22\n' > /root/fault/curl
  chmod 755 /root/fault/curl
  mv /usr/local/bin/rclone /usr/local/bin/rclone.away
  PATH=/root/fault:$PATH run_backup one
  mv /usr/local/bin/rclone.away /usr/local/bin/rclone
  rm /root/fault/curl
  [ "$CODE" = 1 ]
  run_is "installing of tools" "FAILED -"
  failed_command curl 22 MARK-curl
  [ "$(stat -c '%U %a' "$LOGS") $(find "$LOGS" -type f ! \( -uid 0 -perm 600 \) | wc -l)" = "root 700 0" ]

  # the 100 newest runs stay, and not more than 20 MB
  for number in $(seq 120); do
    name=$LOGS/2026-09-01_10-$(printf '%02d-%02d' "$((number / 60))" "$((number % 60))")
    printf '10:00:00  made-up run\nOK\n' | tee "$name.log" > "$name.full.log"
  done
  touch -d "2026-09-01 10:03" "$LOGS"/2026-09-01_* # page 7 looks at the time of the last change
  sleep 1
  run_backup one
  run_is "backup by hand" OK
  [ "$(find "$LOGS" -name '*.full.log' | wc -l) $(find "$LOGS" -type f | wc -l)" = "100 200" ]
  [ ! -e "$LOGS/2026-09-01_10-00-01.log" ]
  [ -e "$LOGS/2026-09-01_10-02-00.log" ]
  menu "Choose: " 7 "Number: " 21 "Number: " 0 "Choose: " 0 # page 7 shows the newest 20
  screen_has "There is no such number. Take one from the list, 0 = back."
  [ "$(grep -cE '^ +[0-9]+  [0-9.]{10} [0-9:]{8}  ' "$SCREEN")" = 20 ]
  for number in 1 2 3 4 5; do
    printf '10:00:00  made-up run\nOK\n' > "$LOGS/2026-10-0${number}_10-00-00.log"
    truncate -s 6000000 "$LOGS/2026-10-0${number}_10-00-00.full.log"
  done
  touch -d "2026-10-05 10:00" "$LOGS"/2026-10-0*
  sleep 1
  run_backup two
  run_is "backup by hand" "FAILED two"
  [ "$(find "$LOGS" -type f -printf '%s\n' | awk '{ sum += $1 } END { print (sum < 20000000) }') $(find "$LOGS" -size +5M | wc -l)" = "1 3" ]

  # first what may go into a chat, then everything
  menu "Choose: " 7 "Number: " 1 "0 = back: " "" "Choose: " 7 "Number: " 2 "0 = back: " 0 "Choose: " 0
  page 1 | grep -E '^   1  [0-9.]{10} [0-9:]{8}  backup by hand +  FAILED: two$'
  page 1 | grep -E '^   2  [0-9.]{10} [0-9:]{8}  backup by hand +  OK$'
  page 1 | grep -E '^ +[0-9]+  [0-9.]{10} [0-9:]{8}  installing of tools +  FAILED$'
  page 1 | sed '/^FAILED two$/,$d' | grep -E '^[0-9:]{8}    tar: code 2, '
  if page 1 | sed '/^This may go into a chat/,$d' | grep "Cannot stat"; then return 1; fi
  page 1 | sed '1,/^This may go into a chat/d' | grep "Cannot stat"
  if page 2 | grep "Cannot stat"; then return 1; fi
  [ "$(pauses)" = 1 ]
  no_schedule
}

R4() { # a restore whose first question to S3 fails: page 7 says why, also after S3 has answered again. Who only looks at the list leaves nothing there
  local FOLDER=$S3/test-bucket/n-asks runs
  small_apps one
  run_backup
  mkdir -p /root/fault
  # shellcheck disable=SC2016
  printf '#!/bin/sh\nif [ "$1" = lsf ] && rm /root/fault/broken 2> /dev/null; then echo "MARK-lsf refused" >&2; exit 7; fi\nexec /usr/local/bin/rclone "$@"\n' > /root/fault/rclone
  chmod 755 /root/fault/rclone
  sleep 1 # another second = another file name
  PATH=/root/fault:$PATH menu "Choose: " "TYPE 2 after touch /root/fault/broken" "Choose: " 7 "Number: " 0 "Choose: " 0
  screen_has "S3 did not answer."
  page 2 | on_page one "$(newest one)" # S3 answers again
  run_is restore "FAILED -"
  failed_command "rclone lsf" 7 "MARK-lsf refused"
  page 2 | grep -E '^   1  [0-9.]{10} [0-9:]{8}  restore +  FAILED$'

  runs=$(find "$LOGS" -type f | wc -l)
  sleep 1
  menu "Choose: " 2 "Number: " 0 "Choose: " 2 "Number: " 1 "Number: " 0 "Choose: " 0
  menu "Choose: " 2 "Number: " CTRL-C || true
  mv "$FOLDER" "$FOLDER.away"
  mkdir "$FOLDER"
  sleep 2 # our "S3" remembers its last listing for one second
  menu "Choose: " 2 "Choose: " 0
  screen_has "There are no backups in S3 yet."
  rmdir "$FOLDER"
  mv "$FOLDER.away" "$FOLDER"
  sleep 2
  [ "$(find "$LOGS" -type f | wc -l)" = "$runs" ]

  rm -r /opt/n-one
  restore "$(newest one)" "$STATE/key.txt"
  run_is restore OK
  [ "$(grep -cE '^[0-9:]{8}    rclone (lsf|copyto): code 0, ' "$(short_part)")" = 2 ]
  rm /root/fault/rclone
  wipe
}

# ---------- in a terminal with colours: tmux plays the window of the operator ----------

tm() { tmux -u -L test "$@"; }
close_window() { # and wait for the end of its tmux: a new one that starts before that fails now and then with "server exited unexpectedly"
  local pid
  pid=$(tm display-message -p '#{pid}') || return 1 # there must be one
  timeout 60 tmux -L test kill-server || return 1
  for _ in $(seq 600); do if ! kill -0 "$pid" 2> /dev/null; then return 0; fi; sleep 0.1; done
  echo "TEST: tmux $pid has not ended within a minute"
  return 1
}
no_window() { if tm has-session 2> /dev/null; then close_window; fi; } # one that is still open is closed
window() { # <columns> <rows> [<name=value> ...]: SCRIPT in a new window. After its end the window says what is left of the terminal
  no_window || return 1
  # shellcheck disable=SC2016 # for the shell in the window
  printf 'trap : INT\n"$@"\necho "exit $?, $(stty -a | grep -oE -- "-?\\b(icanon|echo)\\b" | xargs)"\nexec sleep 1000\n' > /root/window.sh
  tm -f /dev/null start-server \; set -g status off \; new-session -d -x "$1" -y "$2" "bash /root/window.sh env ${*:3} bash $SCRIPT"
}
shows() { tm capture-pane -p | grep -F -- "$1" > /dev/null; }      # <text>
gone() { ! shows "$1"; }
shows_line() { tm capture-pane -p | grep -xE -- "$1" > /dev/null; } # <pattern>: for what also stands in a command on the screen
soon() { # <command> ...: within a minute, looked at ten times a second
  for _ in $(seq 600); do if "$@"; then return 0; fi; sleep 0.1; done
  tm capture-pane -p
  echo "TEST: not within a minute: $*"
  return 1
}
last_line() { tm capture-pane -p | grep . | tail -n 1 | grep -xE -- "$1" > /dev/null; } # <pattern>
opened() { [ "$(tm capture-pane -p -S - | grep -c 'App Backup')" = "$1" ]; }            # <how many> in the window, also above what it shows now
until_shown() { soon shows "$1"; }
typed() { tm send-keys -l -- "$1"; } # all at once. "\r" is the key Enter
at() { [ "$(tm capture-pane -p | sed -nE 's/^▸ +([0-9])\. .*/\1/p' | tail -n 1)" = "$1" ]; } # a menu of the settings stands below the first one
cursor_at() { soon at "$1"; }                                                                # <number>
no_cursor() { shows "then Enter" && tm capture-pane -p | awk '/╰/ { hit = 0 } /▸/ { hit = 1 } END { exit hit }'; } # in the last menu
visible() { [ "$(tm display-message -p '#{cursor_flag}')" = 1 ]; } # the cursor of the terminal
left() { # <exit code>: the script has ended, keyboard and cursor are as before, the next start is possible
  until_shown "exit $1, icanon echo"
  visible
  flock -w 5 /run/app-backup.lock true
}
frame() { tm capture-pane -p | awk '/╭/ { text = "" } { text = text $0 "\n" } /╰/ { last = text } END { printf "%s", last }'; } # the last one: a page stands below the main page
frame_rows() { frame | sed -nE 's/^│ (.*[^ ]) +│$/\1/p'; }
even() { # the frame is closed, and all its lines are equally wide
  local line wide=""
  [ "$(frame | wc -l)" -ge 6 ]
  while IFS= read -r line; do
    [[ $line =~ ^[╭├│╰].*[╮┤│╯]$ && ${#line} = "${wide:=${#line}}" ]] || { echo "TEST: not even: $line"; return 1; }
  done < <(frame)
}
coloured() { tm capture-pane -p -e | grep -E $'\e\\[[0-9;]*(3|4|9)[0-7]m' > /dev/null; }
shot() { # <name> [<how many lines above it>]: the window as it is now, for the instruction, as text and with its colours
  mkdir -p "$OUT/pages"
  tm capture-pane -p -S "-${2:-0}" > "$OUT/pages/$1.txt"
  tm capture-pane -p -e -S "-${2:-0}" > "$OUT/pages/$1.ansi"
}

T1() { # frame, colours, keys, both languages, small windows
  local FOLDER=$S3/test-bucket/n-look wide size
  docker run --rm -v "$SCRIPT:/script:ro" bash:5.1 bash -n /script # the Bash of Ubuntu 22.04
  small_apps web my_app
  window 100 40
  cursor_at 1
  even
  coloured
  frame_rows | sed 's/  .*//' | diff - <(printf '%s\n' "App Backup" "Caddy web server" my_app "${ROWS_EN[@]}")
  wide=$(frame | head -n 1 | tr -d '\n' | wc -m)
  if visible; then return 1; fi

  # arrows, both kinds of code, over the end, three at once. A digit moves too, other keys do nothing
  for size in 2 3 4 5 6 7 8 9 0 1; do tm send-keys Down; cursor_at "$size"; done
  tm send-keys Up; cursor_at 0
  typed 4; cursor_at 4
  typed x; typed $'\e'; typed $'\e[C'; sleep 1; cursor_at 4
  typed $'\eOA'; cursor_at 3
  typed $'\eOB'; cursor_at 4
  typed $'\e[B\e[B\e[B'; cursor_at 7
  typed 2; cursor_at 2
  tm set-buffer $'four lines\n1\n\n2\nof a paste'
  tm paste-buffer
  sleep 1
  cursor_at 2
  tm set-buffer $'1\n1\n'
  tm paste-buffer
  sleep 1
  cursor_at 2
  [ "$(tm capture-pane -p -S - | grep -c 'App Backup')" = 1 ] # nothing has started, and moving leaves nothing behind
  [ "$(tm capture-pane -p -S - | grep -c 'then Enter')" = 1 ]

  # a digit and Enter, also in one go, open a page. It is a menu of the same kind, below its own frame
  typed 4; tm send-keys Enter
  until_shown "2. Test the connection"
  cursor_at 1
  even
  # a number that is not there takes the cursor away, and Enter starts nothing, in one go and one after the other. An arrow or a right number brings it back
  typed 5; soon no_cursor
  tm send-keys Enter; sleep 1; no_cursor
  tm send-keys Down; cursor_at 2
  typed $'9\r'; soon no_cursor; sleep 1; no_cursor
  typed 1; cursor_at 1
  opened 1
  gone "S3 address (https"
  typed $'0\r'; soon opened 2
  gone "2. Test the connection"
  cursor_at 1

  typed $'6\r'; until_shown "2. Language / Язык"
  cursor_at 1
  even
  typed $'2\r'
  until_shown "1. Сделать копию"
  cursor_at 1
  even
  typed $'6\r'; until_shown "2. Язык / Language"
  typed $'0\r'; soon gone "2. Язык / Language" # two answers at once would be a paste
  cursor_at 1
  typed $'0\r'
  left 0

  # exactly as wide as the frame, one column less, and all that gets plain lines
  language en
  window "$wide" 40; cursor_at 1; even
  window "$((wide - 1))" 40; cursor_at 1; [ -z "$(frame)" ]; coloured
  shows "Upload            S3 · 127.0.0.1:9000 · test-bucket/n-look"
  typed $'0\r'; left 0
  for size in "39 40" "100 15" "100 40 TERM=dumb"; do
    # shellcheck disable=SC2086 # three words
    window $size
    until_shown "Choose:"
    if coloured || shows ▸ || [ -n "$(frame)" ]; then return 1; fi
    visible
    typed $'0\r'; left 0
  done
  window 100 40 NO_COLOR=1; cursor_at 1; even
  if coloured; then return 1; fi
  language ru
  window 100 40 LC_ALL=C; cursor_at 1; even
  shows "Веб-сервер Caddy"
  close_window
  nobody_left
}

make_stack() { # <folder> <project> <container>: a project of Docker Compose with one container that never ran
  mkdir -p "$1"
  printf 'name: %s\nservices:\n  app: {image: "busybox:1.37", container_name: %s, network_mode: none}\n' "$2" "$3" > "$1/docker-compose.yml"
  (cd "$1" && docker compose create)
}

make_admin_server() { # panel, page, paid admin panel, web server and a program that nobody saves, as far as a backup needs them
  local name
  wipe
  mkdir -p /opt/remnawave/subscription /opt/remnawave-admin
  printf 'services:\n  db: {image: "postgres:18-alpine", container_name: remnawave-db, environment: {POSTGRES_PASSWORD: %s}}\n' "$PASSWORD" > /opt/remnawave/docker-compose.yml
  printf 'services:\n  db: {image: "postgres:18-alpine", container_name: remnawave-admin-db, environment: {POSTGRES_PASSWORD: %s}, volumes: ["mail_certs:/certs"]}\nvolumes: {mail_certs: {}}\n' "$PASSWORD" \
    > /opt/remnawave-admin/docker-compose.yml
  printf 'services:\n  page: {image: "busybox:1.37", container_name: remnawave-subscription-page}\nnetworks: {default: {name: remnawave-page}}\n' > /opt/remnawave/subscription/docker-compose.yml
  echo REMNAWAVE_PANEL_URL=http://remnawave:3000 > /opt/remnawave/subscription/.env
  printf 'API_BASE_URL=http://remnawave:3000\nRWA_INSTALL_TOKEN=made-up\n' > /opt/remnawave-admin/.env
  for name in remnawave remnawave-admin remnawave/subscription; do (cd "/opt/$name" && docker compose up -d); done
  make_stack /opt/caddy caddy demo_caddy
  make_stack /opt/n-beszel beszel demo_beszel
  for name in remnawave-db=37 remnawave-admin-db=64; do
    wait_for docker exec "${name%=*}" pg_isready -h 127.0.0.1 -U postgres
    docker exec "${name%=*}" psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -c "do \$\$ begin for i in 1..${name#*=} loop
      execute 'create table t' || i || ' as select g, md5(g::text) from generate_series(1, 700) g'; end loop; end \$\$"
  done
}

T2() { # a backup as the operator sees it, a failed one, Ctrl-C and a lost connection. The server looks like a real one, for the pages of the instruction
  local FOLDER=$S3/my-backups day app signs="" seconds="" line
  make_admin_server
  for day in $(seq 24 -1 1); do
    for app in "panel 921340" "sub 14210" "admin 2411200" "web 18530"; do
      [ "$day" -le 4 ] || [ "${app% *}" = panel ] || continue
      line=$(label "${app% *}")
      if [ "$day" -gt 2 ]; then line=${line/remnawave-panel/panel-remnawave} line=${line/remnawave-admin/admin-remnawave}; fi # the names of the versions before
      mkdir -p "$FOLDER/$line"
      truncate -s "$((${app#* } - day * 311))" "$FOLDER/$line/${line}_$(date -u -d "$day days ago" +%F)_18-04-1$((day % 10))_panel-1.tar.gz.age"
    done
  done
  echo "127.0.0.1 s3.twcstorage.ru" >> /etc/hosts # the address of Timeweb leads to our "S3"
  setsid rclone serve s3 --dir-cache-time 1s --addr 127.0.0.1:80 --auth-key test-key,test-secret "$S3" >> "$OUT/s3.log" 2>&1 &
  wait_for curl -s -o /dev/null http://127.0.0.1:80/
  printf 'MENU_LANG=ru\nS3_URL=http://s3.twcstorage.ru\nS3_REGION=ru-1\nS3_BUCKET=my-backups\nS3_FOLDER=\nS3_KEY=test-key\nS3_SECRET=test-secret\nAGE_KEY=%s\n' \
    "$(cat "$STATE/public")" > /etc/app-backup/settings.conf
  mkdir -p /root/fault # a dump that takes a while
  printf '#!/bin/sh\ncase "$*" in *pg_dump*) sleep 4 ;; esac\nexec /usr/bin/docker "$@"\n' > /root/fault/docker
  chmod 755 /root/fault/docker

  on_server panel-1 window 100 60 "PATH=/root/fault:$PATH"
  cursor_at 1
  even
  shot 1-main-page
  frame_rows | sed 's/  .*//' | diff - <(printf '%s\n' "App Backup" "Remnawave панель" "Subscription Page" "Remnawave Admin" "Веб-сервер Caddy" "${ROWS_RU[@]}")
  frame_rows | grep -x "Не сохраняется     beszel"
  frame_rows | grep -x "Отправка           S3 Timeweb · s3.twcstorage.ru · my-backups"
  frame_rows | grep -xE "Занято в S3        [0-9]+ МБ · 36 копий"
  typed $'1\r'; until_shown "Что сохранить?"
  typed $'\r'; until_shown "делаю копию базы данных"
  for _ in $(seq 25); do
    line=$(tm capture-pane -p | sed -nE 's/^  ([^ ✔•]) делаю копию базы данных  ([0-9]+) с$/\1 \2/p')
    signs+="${line% *} " seconds+="${line#* } "
    sleep 0.1
  done
  shot 2-backup-running
  [ "$(tr ' ' '\n' <<< "$signs" | grep . | sort -u | wc -l)" -ge 5 ]   # it turns
  [ "$(tr ' ' '\n' <<< "$seconds" | grep . | sort -u | wc -l)" -ge 2 ] # and counts
  until_shown "Готово, всё сохранено."
  shot 3-backup-done
  for app in "Remnawave панель" "Subscription Page" "Remnawave Admin" "Веб-сервер Caddy"; do shows "OK $app: "; done
  shows ", 37 таблиц, "
  [ "$(tm capture-pane -p | grep -c '^  ✔ отправляю файл в S3$')" = 4 ]
  [ "$(tm capture-pane -p | grep -c 'делаю копию базы данных')" = 2 ] # one line stays of each step
  if tm capture-pane -p | grep -E '^  [⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏✘]'; then return 1; fi
  until_shown "Нажми Enter" # what is typed before this line does not count
  typed $'\r'; until_shown " · 40 копий"
  cursor_at 1
  even
  typed $'2\r'; until_shown "Что восстановить?"
  typed $'2\r'; until_shown "Remnawave панель, последние копии (по часам этого сервера):" # first: the question before it also ends with "Номер:"
  soon shows_line "Номер:"
  shot 4-restore-choice
  [ "$(tm capture-pane -p | grep -cE '^ +[1-9][0-9]?  [0-9.]{10} [0-9:]{8} +[0-9,]+ [КМ]Б  panel-1$')" = 20 ]
  shows "  21  Показать более старые (ещё 5)"
  typed $'0\r'; soon gone "Что восстановить?"; cursor_at 1

  # a step that fails, and one that is cancelled
  docker stop remnawave-db
  typed $'1\r'; until_shown "(Enter = всё):"
  typed $'1\r'; until_shown "ОШИБКА Remnawave панель, шаг: делаю копию базы данных, код 1"
  shows "  ✘ делаю копию базы данных"
  shows "Подробности: пункт 7, верхняя строка."
  docker start remnawave-db
  wait_for docker exec remnawave-db pg_isready -h 127.0.0.1 -U postgres
  until_shown "Нажми Enter"
  typed $'\r'; soon gone ОШИБКА; cursor_at 1
  typed $'1\r'; until_shown "(Enter = всё):"
  typed $'1 2\r'; until_shown "делаю копию базы данных"
  sleep 1
  tm send-keys C-c; until_shown "ОШИБКА Remnawave панель, шаг: делаю копию базы данных, код 130"
  shows "  ✘ делаю копию базы данных"
  until_shown "Прервано, дальше не сохраняю." # the second app is not begun
  gone "Subscription Page:"
  gone Готово
  until_shown "Нажми Enter"
  no_plain_files
  typed $'\r'; soon gone ОШИБКА; cursor_at 1

  tm send-keys C-c; left 130

  # the pages below the main page, for the instruction. The server gets its name also for the runs by schedule
  install -m 755 "$SCRIPT" "$PLACE"
  uptime_is 1000
  SCRIPT=$PLACE on_server panel-1 window 100 60
  cursor_at 1
  typed $'5\r'; until_shown "4. Сколько копий хранить на сервере"
  cursor_at 1
  even
  shot 6-schedule-off
  typed $'1\r'; until_shown "Как часто делать копию?"
  soon shows_line "Номер:"
  typed $'2\r'; until_shown "День недели (1 = понедельник, 7 = воскресенье) [1]:"
  typed $'\r'; until_shown "Время по часам этого сервера [03:00]:"
  shot 7-every-week
  typed $'\r'; until_shown "Сохранено: каждый понедельник в 03:00 ("
  until_shown "Нажми Enter"
  typed $'\r'; soon gone "Сохранено:"; cursor_at 1
  even
  frame_rows | grep -E '^Расписание +каждый понедельник в 03:00 \([A-Z]+\) · ещё не было$'
  typed $'5\r'; until_shown "4. Сколько копий хранить на сервере"
  typed $'1\r'; soon shows_line "Номер:"
  typed $'3\r'; until_shown "День месяца, 1-28 (29, 30 и 31 есть не в каждом месяце) [1]:"
  typed $'28\r'; until_shown "Время по часам этого сервера [03:00]:"
  shot 8-every-month
  typed $'\r'; until_shown "Сохранено: каждый месяц, 28 числа, в 03:00 ("
  until_shown "Нажми Enter"
  typed $'\r'; soon gone "Сохранено:"; cursor_at 1
  typed $'5\r'; until_shown "4. Сколько копий хранить на сервере"
  typed $'1\r'; soon shows_line "Номер:"
  typed $'1\r'; until_shown "Время по часам этого сервера [03:00]:"
  typed $'\r'; until_shown "Сохранено: каждый день в 03:00 ("
  until_shown "Нажми Enter"
  typed $'\r'; soon gone "Сохранено:"; cursor_at 1
  tm send-keys C-c; left 130

  # a run by schedule in which the panel fails: the red row, and the three views of its log
  mkdir -p "$UNIT.service.d"
  printf 'exec unshare --uts bash -c "hostname panel-1 && exec %s night"\n' "$PLACE" > /root/night.sh
  printf '[Service]\nExecStart=\nExecStart=/bin/bash /root/night.sh\n' > "$UNIT.service.d/test.conf"
  systemctl daemon-reload
  docker stop remnawave-db
  if systemctl start app-backup.service; then return 1; fi
  docker start remnawave-db
  wait_for docker exec remnawave-db pg_isready -h 127.0.0.1 -U postgres
  SCRIPT=$PLACE on_server panel-1 window 100 60
  cursor_at 1
  even
  shot 9-after-a-failed-run
  frame_rows | grep -E '^Расписание +каждый день в 03:00 · [0-9]{2}\.[0-9]{2} НЕ вышла: Remnawave панель$'
  typed $'4\r'; until_shown "2. Проверить связь"
  cursor_at 1
  even
  shot 10-s3-settings
  typed $'0\r'; soon gone "2. Проверить связь"; cursor_at 1
  typed $'5\r'; until_shown "4. Сколько копий хранить на сервере"
  cursor_at 1
  even
  shot 11-schedule-on
  typed $'0\r'; soon gone "4. Сколько копий хранить"; cursor_at 1
  typed $'6\r'; until_shown "2. Язык / Language"
  cursor_at 1
  even
  shot 12-settings
  typed $'0\r'; soon gone "2. Язык / Language"; cursor_at 1
  typed $'7\r'; soon shows_line "Номер:"
  shows_line '   1  [0-9.]{10} [0-9:]{8}  копия по расписанию +НЕ вышла: Remnawave панель'
  shot 13-log-list
  typed $'1\r'; until_shown "Enter = полный вывод, 0 = назад:"
  shot 14-log-short 60
  shows "    pg_dump в remnawave-db: код 1, "
  shows "ОШИБКА Remnawave панель, шаг: делаю копию базы данных, код 1"
  shows_line 'FAILED Remnawave панель'
  gone "is not running"
  typed $'\r'; until_shown ".full.log"
  typed $'/is not running\r'; until_shown "Error response from daemon"
  tm capture-pane -p -J | grep "Error response from daemon.*is not running" # joined: the line is wider than the window
  shot 15-log-full
  typed q; soon opened 5
  cursor_at 1
  if tm capture-pane -p -S - | grep "Error response from daemon"; then return 1; fi # what he can copy from the window is the short part
  typed $'9\r'; until_shown "Удалить? Напиши «да»:"
  shot 16-removal
  # every line ends with a whole word, also where the window is too narrow for the sentence
  [ "$(tm capture-pane -p | sed -n '/^Удалю с/,/^Удалить/p' | paste -sd' ' | sed 's/ (файлов.*//')" = "Удалю с этого сервера: app-backup, расписание, настройки вместе с ключом S3, список приложений, логи скрипта. НЕ трону: приложения, age, git, rclone, копии в S3 и в /var/backups/app-backup" ]
  shows_line "логи скрипта\."
  typed $'\r'; until_shown "Ничего не изменено."
  until_shown "Нажми Enter"
  typed $'\r'; soon gone "Ничего не изменено."; cursor_at 1
  tm send-keys C-c; left 130
  mv /usr/bin/less /usr/bin/less.away # a server without it
  SCRIPT=$PLACE on_server panel-1 window 100 60
  cursor_at 1
  typed $'7\r'; soon shows_line "Номер:"
  typed $'1\r'; until_shown "Enter = полный вывод, 0 = назад:"
  typed $'\r'; until_shown "Нажми Enter"
  mv /usr/bin/less.away /usr/bin/less
  tm capture-pane -p -J -S - | grep "Error response from daemon.*is not running"
  typed $'\r'; soon opened 2; cursor_at 1
  tm send-keys C-c; left 130
  no_schedule
  rm "$PLACE" /root/night.sh

  # Ctrl-C at a question where the keyboard is invisible, a lost connection in the menu and in a step
  on_server panel-1 window 100 60
  cursor_at 1
  typed $'4\r'; until_shown "2. Проверить связь"
  typed $'1\r'; until_shown "Адрес S3 (https://...)"
  typed $'\r'; until_shown "Регион S3"
  typed $'\r'; until_shown "Бакет S3"
  typed $'\r'; until_shown "Папка в бакете (/ = без папки) []:"
  typed $'\r'; until_shown "Ключ доступа S3"
  sleep 0.5
  tm send-keys C-c; left 130
  on_server panel-1 window 100 60
  cursor_at 1
  close_window
  nobody_left
  on_server panel-1 window 100 60 "PATH=/root/fault:$PATH"
  cursor_at 1
  typed $'1\r'; until_shown "(Enter = всё):"
  typed $'1\r'; until_shown "делаю копию базы данных"
  close_window
  flock -w 60 /run/app-backup.lock true
  no_plain_files
  nobody_left

  rm /root/fault/docker
  pkill -f 'addr 127.0.0.1:80 '
  sed -i '/ s3\.twcstorage\.ru$/d' /etc/hosts
  wipe
  rm -r "$FOLDER"
}

T3() { # a menu that is left alone ends by itself, also below a result. A question inside an action waits
  local FOLDER=$S3/test-bucket/n-alone SCRIPT=/root/short.sh
  sed 's/^IDLE=1800 /IDLE=3 /' "$HERE/../app-backup.sh" > "$SCRIPT"
  grep -q '^IDLE=3 ' "$SCRIPT"
  small_apps one
  window 100 40
  cursor_at 1
  sleep 2
  tm send-keys Down; cursor_at 2 # a key starts the time anew
  sleep 2
  cursor_at 2
  left 0
  window 100 40
  cursor_at 1
  typed $'1\r'; until_shown "(Enter = all):"
  sleep 5
  typed $'\r'; until_shown "OK one:"
  until_shown "$BACK"
  left 0
  window 100 40
  cursor_at 1
  typed $'2\r'; until_shown "What to restore?"
  sleep 4
  typed $'1\r'; until_shown "one, the newest backups"
  sleep 4
  typed $'1\r'; until_shown "Paste the private age key"
  sleep 5
  if flock -n /run/app-backup.lock true; then return 1; fi
  tm send-keys C-c; left 130
  close_window

  menu "Choose: " x # plain lines: the menu, and below a result
  [ "$(pages)" = 2 ]
  sleep 1 # another second = another file name
  menu "Choose: " 1 "(Enter = all): " 1
  screen_has "OK one: "
  [ "$(pages) $(pauses)" = "1 1" ]
  nobody_left
}

T8() { # page 7 is left open, in each of its three views, while a run by schedule waits: the menu ends by itself, and the backup is made
  local FOLDER=$S3/test-bucket/n-reads SCRIPT=$PLACE way result bad=""
  at_place one
  sed -i 's/^IDLE=1800 /IDLE=6 /' "$PLACE"
  grep '^IDLE=6 ' "$PLACE"
  menu "${SWITCH_ON[@]}" "Choose: " 0
  for way in list short full; do
    journal > /dev/null
    window 100 40
    cursor_at 1
    typed $'7\r'; until_shown "0  Back"
    [ "$way" = list ] || { typed $'1\r'; until_shown "0 = back:"; }
    [ "$way" != full ] || { typed $'\r'; until_shown ".full.log"; }
    sleep 1 # another second = another file name
    systemctl start --no-block app-backup.service
    result="waits for ever"
    if WAIT=25 wait_for shows "exit 0, icanon echo"; then
      visible
      [ "$(tm display-message -p '#{alternate_on}')" = 0 ] # less has given the window back
      result="has run"
    fi
    close_window
    wait_for night_over
    journal
    [ "$(saved)" = one ]
    good_night
    echo "T8, the $way is left open: the backup by schedule $result" | tee -a "$OUT/summary.txt"
    [ "$result" = "has run" ] || bad=yes
  done
  nobody_left
  wipe
  [ -z "$bad" ]
}

T4() { # what is on this server: a node with its own Caddy, only Caddy, a node with an app, and programs that nobody saves
  local list=/etc/app-backup/apps.conf SCRIPT=$PLACE way names # page 3 opens only in the program at its place
  wipe
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  make_stack /opt/caddy caddy demo_caddy
  for way in container log; do
    if [ "$way" = container ]; then make_stack /opt/n-node node remnanode; names="caddy, node"; else
      docker container rm -f remnanode
      mkdir /var/log/remnanode
      touch /var/log/remnanode/access.log
      names=caddy
    fi
    menu "Choose: " 3 "Choose: " 0 "Choose: " 0
    [ -z "$(apps_in_list)" ]
    static Apps
    grep -qx "Apps         none found. A new server? Restore: 2" "$SCREEN"
    grep -qx "Not saved    $names" "$SCREEN"
    grep -qx "Node logs    upload by app-backup not set up, choose 3" "$SCREEN"
    grep -qE "^Upload +by app-backup not set up$" "$SCREEN" # page 3 itself: see tests/node-logs.sh
    window 100 40
    cursor_at 1
    even
    typed $'0\r'; left 0
    rm "$list"
  done
  language ru
  window 100 40
  cursor_at 1
  shot 17-node
  frame_rows | sed 's/  .*//' | diff - <(printf '%s\n' "App Backup" Приложения "${ROWS_RU[@]}")
  close_window
  english
  rm -r /var/log/remnanode "$list"
  menu "Choose: " 3 "Choose: " 0
  [ "$(apps_in_list)" = "[web]" ]
  static "Caddy web server"
  grep -qx "Not saved         nothing" "$SCREEN"
  screen_has "There is no node on this server: neither a container remnanode nor /var/log/remnanode/access.log."

  make_stack /opt/n-node node remnanode
  make_stack /opt/remnawave remnawave remnawave-db
  for way in gamma alpha beta; do make_stack "/opt/n-$way" "$way" "demo_$way"; done
  rm "$list"
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [web]" ]
  grep -qx "Not saved         alpha, beta, gamma and 1 more" "$SCREEN"
  static "Remnawave panel" "Caddy web server"
  printf '\n[mine]\ncopy = /opt/n-beta\n' >> "$list"
  menu "Choose: " 0
  grep -qx "Not saved         alpha, gamma, node" "$SCREEN"
  language ru
  sed -i 's|/opt/n-beta|/opt/elsewhere|' "$list"
  menu "Выбери: " 0
  grep -qx "Не сохраняется    alpha, beta, gamma и ещё 1" "$SCREEN"
  docker container rm -f remnanode
  rm "$PLACE"
  wipe
}

whole() { # <pattern>: a line of the window that can be copied in one piece: only what the terminal itself has wrapped is joined again
  if tm capture-pane -p -J -S - | sed 's/ *$//' | grep -xE -- "$1" > /dev/null; then echo "T9, in one piece: $1" | tee -a "$OUT/summary.txt"; return; fi
  echo "T9, BROKEN: $1" | tee -a "$OUT/summary.txt"
  tm capture-pane -p
  bad=yes
}

T9() { # what he may copy is never broken by the script, also where the window is narrower than the line. The path is that of the bot on its server
  local FOLDER=$S3/test-bucket/n-copy SCRIPT=$PLACE dir=/opt/remnawave-bedolaga-telegram-bot bad=""
  at_place copy
  mkdir "$dir"
  echo made-up > "$dir/file"
  printf 'FROM scratch\nCOPY file /file\nCMD ["/file"]\n' > "$dir/Dockerfile"
  printf 'services:\n  app:\n    build: .\n' > "$dir/compose.yaml"
  cp "$dir/compose.yaml" "$STATE/compose.yaml"
  printf '[copy]\ncopy = %s\nstart = %s\n' "$dir" "$dir" > /etc/app-backup/apps.conf
  (cd "$dir" && docker compose create --build)

  window 60 50
  cursor_at 1
  typed $'1\r'; until_shown "(Enter = all):"
  typed $'1\r'; until_shown "Done, everything is saved."
  whole "  (in S3: )?test-bucket/n-copy/copy/$(newest copy)"
  until_shown "Press Enter"
  typed $'\r'; soon gone "Done, everything is saved."; cursor_at 1

  echo "broken: [" >> "$dir/compose.yaml"
  typed $'1\r'; until_shown "(Enter = all):"
  typed $'1\r'; until_shown "NOT saved: copy."
  until_shown "Press Enter"
  typed $'\r'; soon gone "NOT saved: copy."; cursor_at 1
  typed $'7\r'; until_shown "0  Back"
  typed $'1\r'; until_shown "0 = back:"
  whole "[0-9:]{8}    This shows the reason: cd $dir && docker compose config -q"
  typed $'0\r'; soon gone "0 = back:"; cursor_at 1

  cp "$STATE/compose.yaml" "$dir/compose.yaml"
  (cd "$dir" && docker compose down --rmi local)
  rm -r "$dir"
  typed $'2\r'; until_shown "What to restore?"; soon shows_line "Number:"
  typed $'1\r'; until_shown "the newest backups"; soon shows_line "Number:"
  typed $'1\r'; until_shown "stays invisible"
  typed "$(grep AGE-SECRET-KEY "$STATE/key.txt")"$'\r'; until_shown "Type start, or press Enter"
  typed $'\r'; until_shown "Not started. To start it later:"
  until_shown "OK copy: in place, not started"
  whole "  cd $dir && docker compose up -d"
  shot 27-start-later
  # as it is copied: the terminal joins only its own lines
  tm capture-pane -p -J -S - | sed -n '/To start it later:/,/^ *OK\|^OK/p' | sed '1d;$d' > /root/copied.sh
  sed 's/docker compose up -d/docker compose ps -aq/' /root/copied.sh | bash | grep -xE '[0-9a-f]{64}' || bad=yes
  until_shown "Press Enter"
  typed $'\r'; soon gone "OK copy: in place"; cursor_at 1
  typed $'7\r'; until_shown "0  Back"
  typed $'1\r'; until_shown "0 = back:"
  whole "[0-9:]{8}  cd $dir && docker compose up -d"
  close_window
  nobody_left
  (cd "$dir" && docker compose down --rmi local)
  rm -r "$dir" "$PLACE" /root/copied.sh
  wipe
  [ -z "$bad" ]
}

T7() { # the main page never changes its rows and items: what each item says on every kind of server
  local FOLDER=$S3/test-bucket/n-static SCRIPT=$PLACE way items=() list="(Enter = all): "
  every_page() { # <title of every app, or "Apps">
    local number
    for number in $(seq "$(pages)"); do static_page "$number" "$@"; done
  }
  says() { grep -qxF -- "$1" "$SCREEN"; }
  wipe
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  # nothing here, on a node too, and nothing is set up: 2 asks for S3, everything else says what is missing
  for way in empty node; do
    if [ "$way" = node ]; then mkdir /var/log/remnanode; touch /var/log/remnanode/access.log; fi
    items=("Choose: " 3)
    [ "$way" = empty ] || items+=("Choose: " 0) # page 3 opens
    menu "Choose: " 1 "${items[@]}" "Choose: " 4 "Choose: " 2 "Choose: " 5 "Choose: " 1 "Number: " 1 "Choose: " 6 "Choose: " 0 "Choose: " 7 "Choose: " 8 "Choose: " 9 "Type yes: " "" \
      "Choose: " 2 "S3 address" CTRL-C || true
    every_page Apps
    [ "$(pages)" = 9 ]
    [ "$(grep -cx "No app was found on this server, there is nothing to back up." "$SCREEN")" = 2 ]
    if [ "$way" = node ]; then grep -E "^Upload +by app-backup not set up$" "$SCREEN"; else
      says "There is no node on this server: neither a container remnanode nor /var/log/remnanode/access.log."
    fi
    says "S3 is not set up yet. First choose 1."
    says "There are no records yet."
    says "Cannot check: GitHub does not answer."
    says "Nothing was changed."
    page 1 | grep -xE "Encryption +no key yet, choose 6"
    page 1 | grep -xE "Upload +S3 is not set up yet, choose 4"
    page 1 | grep -xE "Schedule +off, choose 5"
    page 1 | grep -xE "Used in S3 +unknown without S3"
    rm -r "$LOGS"
    language ru
    menu "Выбери: " 0
    every_page Приложения
    english
  done
  rm -r /var/log/remnanode

  # two apps; both switched off; S3 silent; Docker stopped
  small_apps one two
  for way in on off silent stopped; do
    case $way in
      off) echo "NIGHT_OFF='one two'" >> /etc/app-backup/settings.conf ;;
      silent) pkill -f 'rclone serve s3' ;;
      stopped) start_s3; systemctl stop docker.socket docker ;;
    esac
    if [ "$way" = silent ]; then items=("Choose: " 2); else items=("Choose: " 2 "Number: " 1 "Number: " 0); fi
    [ "$way" != on ] || items=("Choose: " 2 "Choose: " 1 "$list" "")
    menu "${items[@]}" "Choose: " 3 "Choose: " 4 "Choose: " 2 "Choose: " 5 "Choose: " 0 "Choose: " 6 "Choose: " 0 "Choose: " 7 "Number: " 0 "Choose: " 8 "Choose: " 9 "Type yes: " "" \
      "Choose: " 1 "$list" "$([ "$way" = off ] || echo 0)" "Choose: " 0
    every_page one two
    case $way in
      on)
        says "There are no backups in S3 yet."
        says "Done, everything is saved." ;;
      off)
        page 1 | grep -E '^one .* · switched off$'
        says "All apps are switched off, there is nothing to save." ;;
      silent)
        says "S3 did not answer."
        says "S3 did NOT answer. Check the S3 values."
        page 1 | grep -xE "Upload +S3 does NOT answer · 127\.0\.0\.1:9000 · test-bucket, choose 4" ;;
      stopped) page 1 | grep -xE "Not saved +unknown, Docker does not answer" ;;
    esac
    [ "$way" = silent ] || screen_has "S3 answers. Wrote and read a file in test-bucket/n-static"
    language ru
    menu "Выбери: " 1 "(Enter = всё): " 0 "Выбери: " 3 "Выбери: " 0
    every_page one two
    language en
  done
  systemctl start docker
  wait_for docker info
  rm "$PLACE"
}

T5() { # an empty server without Docker and Git: the menu opens and shows what is in S3. The restore says what is missing before it asks for the key
  local FOLDER=$S3/test-bucket/n-empty app
  small_apps my_app
  run_backup
  app=$(newest my_app)
  mkdir "$FOLDER/web-caddy"
  truncate -s 500 "$FOLDER/bot-1-web-20251125-100000.tar.gz.age" "$FOLDER/web-caddy/web-caddy_2025-11-26_10-00-00_bot-1.tar.gz.age"
  wipe
  language ru
  on_server new-server window 100 40
  cursor_at 1
  even
  shot 5-empty-server
  frame_rows | sed 's/  .*//' | diff - <(printf '%s\n' "App Backup" Приложения "${ROWS_RU[@]}")
  close_window

  english
  trap 'mv /usr/bin/docker.away /usr/bin/docker' EXIT
  mv /usr/bin/docker /usr/bin/docker.away
  menu "Choose: " 2 "${SETTINGS[@]/backups/n-empty}" "Number: " 2 "Number: " 1 "Choose: " 1 "Choose: " 0
  mv /usr/bin/docker.away /usr/bin/docker
  trap - EXIT
  sed -n '/^What to restore?$/,/^   0  Back$/p' "$SCREEN" | diff - <(printf '%s\n' "What to restore?" "   1  my_app" "   2  Caddy web server" "   0  Back")
  [ "$(restore_list | wc -l)" = 2 ] # the old name and the new one
  screen_has "Install Docker with the compose plugin first."
  run_is restore "FAILED -"
  screen_has "No app was found on this server, there is nothing to back up."
  screen_lacks "stays invisible"
  static Apps
  page 2 | grep -x "Not saved    unknown, Docker does not answer"
  page 2 | grep -x "Apps         none found. A new server? Restore: 2"
  page 2 | grep -x "Upload       S3 · 127.0.0.1:9000 · test-bucket/n-empty"

  apt-get remove -y -q git git-man # GitHub's machine has a newer one than Ubuntu
  if command -v git; then return 1; fi
  restore "$app" "$STATE/key.txt"
  screen_has "install from Ubuntu: git"
  screen_has "OK tools: installed"
  screen_has "OK my_app: in place"
  git --version
}

older_page() { # <app> <file>: the page of the older program names this backup, in UTC
  local time
  time=$(in_s3 | awk -v file="$2" '$4 == file { print substr($1, 1, 10) " " substr($1, 12, 2) ":" substr($1, 15, 2) }' | grep .)
  grep -E "^  $(title "$1") +$time UTC " "$SCREEN"
}
all_s3() { find "$S3" -type f ! -name app-backup-test.txt | sort; }
blocks_ready() { # the older program lies in /root as on the servers, and our server plays the real address of GitHub
  start_https
  make_blocks
  echo 'connect-to = "raw.githubusercontent.com:443:127.0.0.1:9443"' > /root/.curlrc
  rm -f "$PLACE" "$PLACE.old" "$STATE/raw.sh"
}
older_program() { old_version "$1" > "$SCRIPT"; } # <version>
new_program() { install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"; }             # where the other tests expect it
NOT_LOADED="NOT LOADED, nothing was changed. Wait 5 minutes and paste this block again"
OLD_S3=("S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in") # the questions about S3, up to the folder, with the values of before

T6() { # the blocks for the servers, word for word: from both programs that really run there to this one, a run by schedule that is cut off, a good one, and back
  local FOLDER=$S3/test-bucket/n-blocks version own before first page
  blocks_ready
  for version in f72fe2c 466cf88; do
    small_apps web my_app
    english
    rm -f "$PLACE" "$PLACE.old"
    older_program "$version"
    menu "Choose: " 3 "Choose: " 1 "${SETTINGS[@]/backups/n-blocks}" "Public age key" "$(cat "$STATE/public")" "Choose: " 1 "(Enter = all): " "" "Choose: " 0
    own=$(newest web)
    older_page web "$own"
    block look-apps
    [ "$(head -n 1 "$SCREEN")" = "$([ "$version" = f72fe2c ] && echo 4ec0f667 || echo c708f984)" ]

    cp "$HERE/../app-backup.sh" "$STATE/raw.sh"
    first=() page=2
    if [ "$version" = 466cf88 ]; then # there the backups move into the bucket itself, and the older ones can be shown again
      first=("Choose: " 4 "Choose: " 1 "${OLD_S3[@]}" / "S3 access key" "" "S3 secret key" "" "Choose: " 4 "Choose: " 1 "${OLD_S3[@]}" n-blocks "S3 access key" "" "S3 secret key" ""
        "Choose: " 4 "Choose: " 1 "${OLD_S3[@]}" / "S3 access key" "" "S3 secret key" "")
      page=5
    fi
    while [ "$(date "+%d.%m.%Y %H:%M")" = "$(minute_of "$own")" ]; do sleep 1; done # the page tells the older one from the new one by the minute
    block_menu load menu "${first[@]}" "Choose: " 1 "(Enter = all): " "" "${SWITCH_ON[@]}" "Choose: " 0
    grep -x "SCRIPT OK" "$SCREEN"
    [ "$(stat -c '%U:%G %a' "$PLACE") $(sha256sum < "$PLACE")" = "root:root 755 $(sha256sum < "$HERE/../app-backup.sh")" ]
    [ ! -e "$PLACE.old" ]
    page 1 | on_page web "$own"
    if [ "$version" = 466cf88 ]; then
      page 2 | grep -xE "Caddy web server +no backup of this server yet"
      page 3 | on_page web "$own"
      page 4 | grep -xE "Caddy web server +no backup of this server yet"
      [ "$(find "$S3/test-bucket/web-caddy" "$S3/test-bucket/my_app" -name '*.age' | wc -l)" = 2 ]
    fi
    if page "$page" | on_page web "$own"; then return 1; fi # the one of just now
    page "$page" | grep -E "^my_app +[0-9.]{10} [0-9:]{5} · "
    screen_has "Done, everything is saved."
    page "$((page + 1))" | grep -E "^Schedule +every day at 03:00 "

    uptime_is 1000
    stand_in rclone 'sleep 30; real "$@"' # these apps are so small that the run would be over before it is cut off
    block night-cut
    [ "$(tail -n 1 "$SCREEN")" = "CUT OFF on purpose. Open a new connection now: the red line must be there" ]
    bad_night interrupted
    no_stand_in
    sleep 1
    block night-good
    [ "$(tail -n 1 "$SCREEN")" = "RUN BY SCHEDULE OK" ]
    good_night
    before=$(all_s3)

    # back: the older menu lists its own backups and makes new ones, in its old folder. Nothing that has come since is missing
    first=()
    [ "$version" = f72fe2c ] || first=("Choose: " 3 "Choose: " 1 "${OLD_S3[@]}" n-blocks "S3 access key" "" "S3 secret key" "" "Public age key" "")
    sleep 1
    block_menu back-apps menu "${first[@]}" "Choose: " 1 "(Enter = all): " "" "Choose: " 0
    grep -x "OLDER SCRIPT IS BACK" "$SCREEN"
    older_page web "$own"
    screen_has "OK Caddy web server: "
    screen_has "OK my_app: "
    [ ! -e "$PLACE" ]
    [ -z "$(find /etc/systemd/system /etc/profile.d -name 'app-backup*')" ]
    if systemctl is-active app-backup.timer; then return 1; fi
    all_s3 | comm -13 <(echo "$before") - > "$STATE/came"
    [ -z "$(all_s3 | comm -23 <(echo "$before") -)" ]
    [ "$(wc -l < "$STATE/came") $(grep -cE "^$FOLDER/" "$STATE/came")" = "2 2" ]
    older_page web "$(newest web)"
    rm -rf "$S3/test-bucket/web-caddy" "$S3/test-bucket/my_app"
  done

  # both pasted into the command line, like the operator does it
  sleep 2
  no_window
  tm -f /dev/null start-server \; set -g status off \; new-session -d -x 160 -y 60 "bash -i"
  tm set-buffer -- "$(cat /root/blocks/load.sh)"
  tm paste-buffer -p
  typed $'\r'; soon shows_line "SCRIPT OK"
  cursor_at 1
  even
  typed $'0\r'; soon last_line '.*#'
  typed $'app-backup\r'; soon opened 2; soon last_line " +↑/↓ or a number, then Enter"
  typed $'0\r'; soon last_line '.*#'
  tm set-buffer -- "$(cat /root/blocks/back-apps.sh)"
  tm paste-buffer -p
  typed $'\r'; soon shows_line "OLDER SCRIPT IS BACK"
  soon last_line 'Choose: *'
  typed $'0\r'; soon last_line '.*#'
  if tm capture-pane -p -S - | grep -E 'event not found|syntax error'; then return 1; fi
  close_window
  [ ! -e "$PLACE" ]
  new_program
  rm /root/.curlrc
  wipe
}

# ---------- how many copies stay, the schedule, update and removal ----------

older() { # <app>: five older copies of this server, only here
  local day
  install -d -m 700 "$STORE"
  for day in 1 2 3 4 5; do echo "made-up" > "$STORE/$1_2026-10-0${day}_10-00-00_$(hostname -s).tar.gz.age"; done
}
copies() { find "$STORE" -maxdepth 1 -name "$1_*_$(hostname -s).tar.gz.age" | wc -l; } # <app>: how many of this server are here

N5() { # how many copies stay on this server: typed, wrong in the file, and next to a copy from the future. S3 keeps all
  local FOLDER=$S3/test-bucket/n-copies SCRIPT=$PLACE value before runs=0 typing=()
  saves() { # <number>: a backup of "one", then so many are here. The new one is one of them, and the same in S3
    local file
    sleep 1 # another second = another file name
    run_backup one
    [ "$CODE" = 0 ]
    runs=$((runs + 1))
    file=$(newest one)
    [ "$(copies one)" = "$1" ]
    cmp "$STORE/$file" "$(path_of "$file")"
    [ "$(by_time | wc -l)" = "$runs" ]
  }
  small_apps one two
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  older one
  older two
  echo "made-up" > "$STORE/one_2026-10-01_10-00-00_another-server.tar.gz.age"

  # settings like those of the version before, without a line for it: three
  if grep COPIES /etc/app-backup/settings.conf; then return 1; fi
  saves 3
  saves 3
  listed one
  restored_lines | cut -d' ' -f2- | diff - <(for value in $(by_time); do second_of "$value"; done) # two copies of one minute differ
  menu "Choose: " 5 "Choose: " 4 "(1-7) [3]: " 1 "Choose: " 5 "Choose: " 0 "Choose: " 0
  page 1 | grep -xE "Copies +3 newest backups on the server, all in S3"
  page 1 | grep -x "On the server  3 newest backups of every app"
  screen_has "Saved: 1 newest backup of every app. Older ones are removed from the server at the next backup. Nothing is removed from S3."
  page 2 | grep -xE "Copies +1 newest backup on the server, all in S3"
  page 2 | grep -x "On the server  1 newest backup of every app"
  [ "$(copies one)" = 3 ] # not before the next backup
  saves 1
  menu "Choose: " 5 "Choose: " 4 "(1-7) [1]: " 7 "Choose: " 0
  screen_has "Saved: 7 newest backups of every app."
  saves 2
  older one
  saves 7
  menu "Choose: " 5 "Choose: " 4 "(1-7) [7]: " 3 "Choose: " 0
  [ "$(copies one)" = 7 ]
  saves 3
  cp /etc/app-backup/settings.conf "$STATE/settings"
  for value in 0 8 abc 03 -1; do typing+=("Choose: " 5 "Choose: " 4 "(1-7) [3]: " "$value"); done
  menu "${typing[@]}" "Choose: " 5 "Choose: " 4 "(1-7) [3]: " "" "Choose: " 0
  [ "$(grep -cx "It has to be a number from 1 to 7. Nothing was changed." "$SCREEN")" = 5 ]
  screen_has "Saved: 3 newest backups of every app." # Enter keeps it
  diff "$STATE/settings" /etc/app-backup/settings.conf

  # any other value in the file removes nothing, also after the script itself has saved the settings, and no guess takes its place
  for value in "" 0 8 99 03 00 08 abc; do
    sed -i "s/^COPIES=.*/COPIES=$value/; /^APPS_SEEN=/d" /etc/app-backup/settings.conf
    older one
    before=$(copies one)
    [ "$before" -gt 5 ]
    menu "Choose: " 5 "Choose: " 4 "(1-7) []: " "" "Choose: " 0
    screen_has "It has to be a number from 1 to 7. Nothing was changed."
    [ "$(grep -cE "^(Copies|On the server) +the number of backups is not set, all stay on the server$" "$SCREEN")" = 3 ] # twice on the main page
    grep '^APPS_SEEN=one' /etc/app-backup/settings.conf
    grep -x "COPIES=${value:-''}" /etc/app-backup/settings.conf
    saves $((before + 1))
  done

  # the clock was wrong once: a copy from the future does not push the new one out
  sed -i "s/^COPIES=.*/COPIES=1/" /etc/app-backup/settings.conf
  echo "made-up" > "$STORE/one_2099-01-01_10-00-00_$(hostname -s).tar.gz.age"
  saves 1
  [ "$(copies two)" = 5 ]
  [ -s "$STORE/one_2026-10-01_10-00-00_another-server.tar.gz.age" ]
}

at_place() { # <app> ...: apps of one folder, and the script where the schedule and the update need it
  small_apps "$@"
  install -m 755 "$HERE/../app-backup.sh" "$PLACE"
  rm -f "$PLACE.old" "$PLACE.new"
  uptime_is 1000
  journal > /dev/null
}
uptime_is() { # <seconds>: a run by schedule waits until the server has been up for five minutes
  echo "$1.00 $1.00" > "$STATE/uptime"
  grep -q ' /proc/uptime ' /proc/self/mountinfo || mount --bind "$STATE/uptime" /proc/uptime
}
stand_in() { # <command> <shell code>: what the service starts instead of it. "real" = the true one
  mkdir -p /root/fault "$UNIT.service.d"
  printf '#!/bin/bash\nreal() { exec %s "$@"; }\n%s\n' "$(command -v "$1")" "$2" > "/root/fault/$1"
  chmod 755 "/root/fault/$1"
  printf '[Service]\nEnvironment=PATH=/root/fault:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin\n' > "$UNIT.service.d/test.conf"
  systemctl daemon-reload
}
no_stand_in() { rm -rf /root/fault "$UNIT.service.d"; systemctl daemon-reload; }
journal() { # what systemd and the runs by schedule have written since the last look
  journalctl --sync
  journalctl -q -u app-backup.service -o cat --no-pager --cursor-file="$STATE/cursor" > "$SCREEN"
  cat "$SCREEN"
}
at_night() { # a run from its start to its end, as the timer starts it. Sets CODE
  sleep 1 # another second = another file name
  systemctl reset-failed app-backup.service 2> /dev/null || true # systemd counts the starts of the last seconds
  CODE=0
  systemctl start app-backup.service || CODE=$?
  journal
}
night_runs() { [ "$(systemctl is-active app-backup.service || true)" = activating ]; }
night_over() { ! night_runs; }
bad_night() { # <what>: the last run as it is written down, the red line, and what a new login in a terminal shows. Every other shell stays silent
  local date failed
  IFS='|' read -r date failed < /etc/app-backup/last-run
  [[ $date =~ ^[0-9.]{10}\ [0-9:]{5}$ ]]
  [ "$failed" = "$1" ]
  [ "$(at_login)" = "app-backup: backup by schedule $date FAILED: $1. Back up now: app-backup, 1, Enter = all." ]
  [ "$(stat -c '%U %a' "$ALARM")" = "root 644" ]
  if { bash -lc true; setsid -w bash -li < /dev/null; } 2>&1 | grep 'app-backup: '; then return 1; fi
}
good_night() { # nothing is left of it, not at the login either
  [ ! -e "$ALARM" ]
  [ -z "$(at_login)" ]
}
at_login() { # what a new login shell in a terminal says about the backups
  no_window
  tm -f /dev/null start-server \; set -g status off \; new-session -d -x 170 -y 30 "bash -li"
  soon last_line '.*#' >&2 || echo "no prompt"
  tm capture-pane -p | { grep -F 'app-backup: ' || true; }
  close_window
}

SWITCH_ON=("Choose: " 5 "Choose: " 1 "Number: " 1 "Time on the clock" "") # page 5: every day, at the time it proposes
rows_below() { page "$1" | awk '/^(Schedule and copies|S3 settings|Settings)  v/ { hit = 1; next } /^$/ { hit = 0 } hit'; } # <number of the main page>: the rows of the page that was opened there

W1() { # the page of the schedule: on, another time, off. It starts no backup by surprise, and a run that was missed is made up for
  local FOLDER=$S3/test-bucket/n-schedule SCRIPT=$PLACE past next zone
  zone=$(date +%Z)
  at_place web my_app
  cp /etc/app-backup/settings.conf "$STATE/settings"
  cp /etc/app-backup/apps.conf "$STATE/apps"
  sed -i "/^AGE_KEY=/d" /etc/app-backup/settings.conf
  menu "Choose: " 5 "Choose: " 1 "Number: " 1 "Choose: " 0
  screen_has "There is no encryption key yet: app-backup, 6."
  english
  menu "Choose: " 5 "Choose: " 1 "Number: " 3 "Choose: " 0
  screen_has "S3 is not set up yet: app-backup, 4."
  cp "$STATE/settings" /etc/app-backup/settings.conf
  rm /etc/app-backup/apps.conf
  menu "Choose: " 5 "Choose: " 1 "Number: " 2 "Choose: " 5 "Choose: " 1 "Number: " 0 "Choose: " 5 "Choose: " 2 "Choose: " 0
  screen_has "No app was found on this server, there is nothing to back up."
  screen_has "The schedule is off. First choose 1."
  screen_lacks "Time on the clock"
  cp "$STATE/settings" /etc/app-backup/settings.conf
  cp "$STATE/apps" /etc/app-backup/apps.conf
  SCRIPT=/root/app-backup.sh menu "Choose: " 5 "Choose: " 8 "Choose: " 9 "Choose: " 0
  [ "$(grep -cx "This is another file: /root/app-backup.sh. For this, open the program with the command app-backup." "$SCREEN")" = 3 ]
  [ ! -e "$UNIT.timer" ]
  [ ! -e "$LOGS" ] # nothing of this was a run

  menu "${SWITCH_ON[@]}" "Choose: " 5 "Choose: " 0 "Choose: " 0
  page 1 | grep -x "Schedule          off, choose 5"
  rows_below 1 | grep -x "Schedule       off"
  rows_below 1 | grep -x "Next           none"
  page 2 | grep -xF "Schedule          every day at 03:00 ($zone) · none yet"
  next=$(date -d "03:00$([ "$(date +%H)" -lt 3 ] || echo " tomorrow")" "+%d.%m.%Y %H:%M")
  screen_has "Saved: every day at 03:00 ($zone). Next backup $next"
  rows_below 2 | diff - <(printf '%-15s%s\n' Schedule "every day at 03:00 ($zone)" Next "$next" Last "none yet" Saved "Caddy web server, my_app" \
    "On the server" "3 newest backups of every app" "In S3" "all backups, the script deletes nothing there")
  [ "$(systemctl is-enabled app-backup.timer) $(systemctl is-active app-backup.timer)" = "enabled active" ]
  [ "$(systemctl show -p Nice -p TimeoutStartUSec app-backup.service | sort | xargs)" = "Nice=19 TimeoutStartUSec=3h" ]

  # the time is moved to one that is already past today, and systemd believes that the server was off for two days: page 5 starts no run
  menu "Choose: " 5 "Choose: " 2 "Time on the clock" 3:00 "Choose: " 5 "Choose: " 2 "Time on the clock" 24:00 "Choose: " 0
  [ "$(grep -cx "It has to be a time like 03:00. Nothing was changed." "$SCREEN")" = 2 ]
  [ -e "$STAMP" ]
  touch -d '2 days ago' "$STAMP"
  past=$(date -d '2 minutes ago' +%H:%M)
  menu "Choose: " 5 "Choose: " 2 "Time on the clock" "$past" "Choose: " 0
  page 2 | grep -xF "Schedule          every day at $past ($zone) · none yet"
  sleep 5
  journal
  screen_lacks Starting
  [ ! -e "$ALARM" ]

  # the same memory at a start of the server: the run is made up for, but not before the server has been up for five minutes
  systemctl stop app-backup.timer
  touch -d '2 days ago' "$STAMP"
  uptime_is 280
  systemctl start app-backup.timer
  wait_for night_runs
  sleep 5
  grep "FAILED: interrupted" "$ALARM"
  [ -z "$(at_login)" ] # silent as long as the run lives
  night_runs
  [ -z "$(by_time)" ]
  wait_for night_over
  journal
  [ "$(grep -c '^Starting ' "$SCREEN")" = 1 ]
  [ "$(saved)" = "Caddy web server,my_app" ]
  [ "$(by_time | wc -l)" = 2 ]
  good_night

  # switched off while a run waits for this menu: no run, no red line
  uptime_is 1000
  menu "Choose: " "TYPE 5 after systemctl start --no-block app-backup.service; sleep 3" "Choose: " 1 "Number: " 4 "Choose: " 5 "Choose: " 0 "Choose: " 0
  rows_below 1 | grep -x "Last           waits until this menu is closed"
  screen_has "The schedule is off."
  page 2 | grep -x "Schedule          off, choose 5"
  rows_below 2 | grep -x "Last           none yet" # nobody has saved by hand what this run did not
  sleep 3
  night_over
  if systemctl is-enabled app-backup.timer || systemctl is-active app-backup.timer; then return 1; fi
  [ "$(by_time | wc -l)" = 2 ]
  good_night
  nobody_left
  wipe
}

W2() { # runs that systemd starts: a good one leaves nothing behind, after a bad one the login is red until everything is saved
  local FOLDER=$S3/test-bucket/n-night SCRIPT=$PLACE night
  at_place my_app outer
  mkdir /opt/n-outer/inner
  echo "file of inner" > /opt/n-outer/inner/file
  printf '[inner]\ncopy = /opt/n-outer/inner\n\n' >> /etc/app-backup/apps.conf
  menu "${SWITCH_ON[@]}" "Choose: " 0
  make_stack /opt/caddy caddy demo_caddy # a known app that came after the last look into the menu
  at_night
  [ "$CODE" = 0 ]
  [ "$(saved)" = "my_app,outer,inner,Caddy web server" ]
  [ "$(by_time | wc -l)" = 4 ]
  no_plain_files
  good_night

  # two are switched off, one of them lies in the folder of another app, the other one has left the server
  menu "Choose: " 5 "Choose: " 3 "Number: " 3 "Choose: " 5 "Choose: " 3 "Number: " 4 "Choose: " 1 "(Enter = all): " 0 "Choose: " 5 "Choose: " 0 "Choose: " 0
  page 1 | grep -E '^Schedule +every day at 03:00 \([A-Z]+\) · last: all is saved$'
  rows_below 2 | grep -x "Saved          my_app, outer, Caddy web server. Switched off: inner"
  rows_below 4 | grep -x "Saved          my_app, outer. Switched off: inner, Caddy web server"
  page 3 | grep -E '^inner .* · switched off$'
  page 3 | grep -x "   4  Caddy web server · switched off"
  docker container rm -f demo_caddy
  rm -r /opt/caddy
  at_night
  [ "$CODE" = 0 ]
  [ "$(saved)" = "my_app,outer" ]
  in_backup "$(newest outer)"
  has_file opt/n-outer/file
  lacks_file opt/n-outer/inner/file
  good_night

  # one fails, the others are saved. A backup by hand of one app changes nothing at the line, one of all apps takes it away
  menu "Choose: " 5 "Choose: " 3 "Number: " 4 "Choose: " 0
  at_night
  [ "$CODE" = 1 ]
  [ "$(saved)" = "my_app,outer" ]
  bad_night "Caddy web server"
  menu "Choose: " 1 "(Enter = all): " 1 "Choose: " 5 "Choose: " 0 "Choose: " 0
  night=$(cut -d'|' -f1 /etc/app-backup/last-run)
  page 1 | grep -xF "Schedule          every day at 03:00 · ${night:0:5} FAILED: Caddy web server"
  page 2 | grep -xF "Schedule          every day at 03:00 · ${night:0:5} FAILED: Caddy web server"
  rows_below 2 | grep -xF "Last           $night · FAILED: Caddy web server"
  bad_night "Caddy web server"
  sleep 1
  menu "Choose: " 5 "Choose: " 3 "Number: " 4 "Choose: " 1 "(Enter = all): " "" "Choose: " 5 "Choose: " 0 "Choose: " 0
  screen_has "Done, everything is saved."
  page 3 | grep -E '^Schedule +every day at 03:00 \([A-Z]+\) · last: FAILED, saved by hand since$'
  rows_below 3 | grep -xF "Last           $night · FAILED, saved by hand since"
  good_night

  # S3 is silent, then Docker does not answer
  pkill -f 'rclone serve s3'
  at_night
  start_s3
  [ "$CODE" = 1 ]
  bad_night "my_app, outer"
  menu "Choose: " 0
  page 1 | grep -E '^Schedule +every day at 03:00 · [0-9]{2}\.[0-9]{2} FAILED: my_app and 1 more$'
  stand_in docker 'exit 1'
  at_night
  [ "$CODE" = 1 ]
  bad_night "not started"

  # killed in the middle of its work: silent before, red after it. The next good run takes the line away
  stand_in rclone '[[ $* != *copyto* ]] || sleep 30; real "$@"'
  rm /root/fault/docker
  systemctl start --no-block app-backup.service
  wait_for grep -x "upload to S3" "$STORE/.result"
  [ -z "$(at_login)" ]
  night_runs
  systemctl kill -s KILL app-backup.service
  wait_for night_over
  bad_night interrupted
  no_stand_in
  at_night
  [ "$CODE" = 0 ]
  no_plain_files
  good_night
  nobody_left
  wipe
}

W3() { # a run by schedule while the menu is open: it waits, then takes the settings of that moment, and nobody else gets the lock before its end
  local FOLDER=$S3/test-bucket/n-waits SCRIPT=$PLACE end
  at_place one two
  sed -i 's/^IDLE=1800 /IDLE=8 /' "$PLACE" # the menu ends by itself
  grep '^IDLE=8 ' "$PLACE"
  menu "${SWITCH_ON[@]}" "Choose: " 1 "(Enter = all): " "" "Choose: " 0
  older one
  older two
  stand_in rclone '[[ $* != *copyto* ]] || sleep 4; real "$@"'
  menu "Choose: " "TYPE 5 after systemctl start --no-block app-backup.service; sleep 3" "Choose: " 4 "(1-7) [3]: " 1 "Choose: " 5 "Choose: " 3 "Number: " 2
  rows_below 1 | grep -x "Last           waits until this menu is closed"
  page 2 | grep -E '^Schedule +every day at 03:00 \([A-Z]+\) · waits until this menu is closed$'
  [ "$(copies one)" = 6 ]
  sleep 1
  night_runs
  if bash "$SCRIPT" backup > "$STATE/busy"; then return 1; fi
  grep "^app-backup is already running" "$STATE/busy"
  end=$((SECONDS + 60))
  while night_runs; do
    [ "$SECONDS" -lt "$end" ]
    if flock -n /run/app-backup.lock true; then sleep 0.5; night_over; fi # free only because the run has just ended
  done
  journal
  [ "$(saved)" = one ]
  [ "$(copies one) $(copies two)" = "1 6" ]
  good_night

  # everything is saved by hand while the run waits, then the run is killed: still red, for this run was a bad one
  no_stand_in
  sleep 1
  menu "Choose: " "TYPE 1 after systemctl start --no-block app-backup.service; sleep 3" "(Enter = all): " "" "Choose: " "TYPE 0 after systemctl kill -s KILL app-backup.service"
  screen_has "Done, everything is saved."
  bad_night interrupted

  # somebody has the lock for too long
  sed 's/flock -w 3600 9/flock -w 3 9/' "$HERE/../app-backup.sh" > "$PLACE"
  grep 'flock -w 3 9' "$PLACE"
  menu "Choose: " "TYPE 0 after systemctl start app-backup.service || true"
  bad_night "not started"
  run_is "backup by schedule" "FAILED not started"
  grep -E '^[0-9:]{8}  app-backup was busy for more than an hour: an open menu or another backup\.$' "$(short_part)"
  nobody_left
  wipe
}

W6() { # the settings cannot be written, or the new file cannot take the place of the old one: the old ones stay byte for byte, and nobody says "saved"
  local FOLDER=$S3/test-bucket/n-writes SCRIPT=$PLACE way what bad="" file=/etc/app-backup/settings.conf before after kept said log expected
  local s3=("Choose: " 4 "Choose: " 1 "S3 address" "" "S3 region" other-region "S3 bucket" "" "Folder in" "" "S3 access key" "" "S3 secret key" "")
  same_timer() { systemctl show -p ActiveState -p NextElapseUSecRealtime app-backup.timer | cat - "$UNIT.timer" "$UNIT.service"; }
  at_place one
  menu "${SWITCH_ON[@]}" "Choose: " 0
  cp "$file" "$STATE/settings"
  trap 'chattr -i /etc/app-backup/settings.conf; umount /etc/app-backup || true' EXIT
  for way in "refused rename" "full disk"; do
    if [ "$way" = "full disk" ]; then
      cp -aT /etc/app-backup "$STATE/writes"
      mount -t tmpfs -o size=64k,mode=700 made-up /etc/app-backup
      cp -a "$STATE/writes/." /etc/app-backup/
      dd if=/dev/zero of=/etc/app-backup/filler bs=1k || true
    else chattr +i "$file"; fi
    # the refused rename has left a file settings.new. On the full disk its room is enough for one more: that one must be saved as a whole
    for what in $([ "$way" = "refused rename" ] || echo leftover) S3 key copies language; do
      sleep 1 # another second = another file name
      rm -rf "$LOGS"
      case $what in
        leftover | S3) menu "${s3[@]}" "Choose: " 0 || true ;;
        key) menu "Choose: " 6 "Choose: " 1 "Public age key" "$(age-keygen -y "$STATE/other.txt")" "Choose: " 0 || true ;;
        copies) menu "Choose: " 5 "Choose: " 4 "(1-7) [3]: " 2 "Choose: " 0 || true ;;
        language) menu "Choose: " 6 "Choose: " 2 "ыбери: " 0 || true ;;
      esac
      kept=kept said="does not say saved"
      if ! cmp "$file" "$STATE/settings"; then
        kept=DAMAGED
        if sed 's/^S3_REGION=other-region$/S3_REGION=test-region/' "$file" | cmp - "$STATE/settings"; then kept="replaced as a whole"; fi
      fi
      if grep -E "Saved[.:]|S3 answers\. Wrote|Сохранено[.:]" "$SCREEN" || grep -rx OK "$LOGS"; then said="SAYS SAVED"; fi
      grep -E "NOT saved, see above|НЕ сохранено, причина выше" "$SCREEN" || said+=", no clear error"
      expected="kept, does not say saved, "
      case $what in
        leftover) expected="replaced as a whole, SAYS SAVED, no clear error, S3 settings, OK" ;;
        key) expected+="encryption key, FAILED -" ;; copies) expected+="schedule settings, FAILED -" ;; *) expected+=nothing ;;
      esac
      log=nothing
      if [ -d "$LOGS" ]; then log="$(head -n 1 "$(short_part)" | cut -c11-), $(tail -n 1 "$(short_part)")"; fi
      echo "W6, $way, $what: the old settings are $kept, the screen $said, the log has: $log" | tee -a "$OUT/summary.txt"
      [ "$kept, $said, $log" = "$expected" ] || bad=yes
      if [ "$kept" != kept ]; then # for the next one
        rm -f /etc/app-backup/filler
        cp "$STATE/settings" "$file"
        dd if=/dev/zero of=/etc/app-backup/filler bs=1k count=64 || true
      fi
    done
    menu "Choose: " 4 "Choose: " 0 "Choose: " 0 # opened again: the values that count
    rows_below 1 | grep -xE "Region +test-region"
    run_backup
    [ "$CODE" = 0 ]
    if [ "$way" = "full disk" ]; then # and a schedule that cannot be written leaves the one that is on
      before=$(same_timer)
      menu "Choose: " 5 "Choose: " 2 "Time on the clock" 04:44 "Choose: " 0
      screen_has "It did not work. The page shows what is on now."
      after=$(same_timer)
      [ "$before" = "$after" ]
      grep -x ActiveState=active <<< "$after"
      umount /etc/app-backup
    else chattr -i "$file"; fi
  done
  trap - EXIT
  menu "${s3[@]}" "Choose: " 0 # and when it can be written again
  screen_has "S3 answers. Wrote and read a file"
  grep -x S3_REGION=other-region "$file"
  nobody_left
  wipe
  [ -z "$bad" ]
}

W7() { # page 7 also has the changes of page 5 that systemd has no part in, and why a run by schedule did not even begin
  local FOLDER=$S3/test-bucket/n-notes SCRIPT=$PLACE
  at_place one web
  menu "${SWITCH_ON[@]}" "Choose: " 5 "Choose: " 3 "Number: " 2 "Choose: " 0
  run_is "schedule settings" OK
  grep -E '^[0-9:]{8}  Caddy web server: switched off$' "$(short_part)"
  sleep 1 # another second = another file name
  menu "Choose: " 5 "Choose: " 4 "(1-7) [3]: " 2 "Choose: " 0
  run_is "schedule settings" OK
  grep -E '^[0-9:]{8}  Saved: 2 newest backups of every app\. ' "$(short_part)"
  sleep 1
  menu "Choose: " 5 "Choose: " 3 "Number: " 1 "Choose: " 0
  at_night
  [ "$CODE" = 1 ]
  bad_night "not started"
  run_is "backup by schedule" "FAILED not started"
  grep -E '^[0-9:]{8}  All apps are switched off, there is nothing to save\.$' "$(short_part)"
  sleep 1
  menu "Choose: " 5 "Choose: " 3 "Number: " 1 "Choose: " 0
  run_is "schedule settings" OK
  grep -E '^[0-9:]{8}  one: switched on$' "$(short_part)"
  cp /etc/app-backup/settings.conf "$STATE/settings"
  sed -i "/^AGE_KEY=/d" /etc/app-backup/settings.conf
  at_night
  [ "$CODE" = 1 ]
  run_is "backup by schedule" "FAILED not started"
  grep -E '^[0-9:]{8}  There is no encryption key yet: app-backup, 6\.$' "$(short_part)"
  menu "Choose: " 7 "Number: " 0 "Choose: " 0
  page 1 | grep -E '^   1  [0-9.]{10} [0-9:]{8}  backup by schedule +  FAILED: not started$'
  cp "$STATE/settings" /etc/app-backup/settings.conf
  at_night
  [ "$CODE" = 0 ]
  run_is "backup by schedule" OK
  good_night
  nobody_left
  wipe
}

timer_is() { # <OnCalendar> <when it has run last>: a timer that really runs, with this memory. Its next date lies ahead, so it is quiet
  systemctl stop app-backup.timer
  sed -i "s|^OnCalendar=.*|OnCalendar=$1|" "$UNIT.timer"
  systemctl daemon-reload
  touch -d "$2" "$STAMP"
  systemctl start app-backup.timer
}
runs_started() { sleep 6; journal > /dev/null; grep -c '^Starting ' "$SCREEN" || true; } # how many since the last look
next_date() { systemctl show -p NextElapseUSecRealtime --value app-backup.timer | cut -d' ' -f2,3; }
first_date() { # <format of date> <its value> <hh:mm>: the first such moment after now, as on the page
  local day date
  for day in $(seq 0 40); do
    date=$(date -d "$day days" +%F)
    if [ "$(date -d "$date" "+$1")" = "$2" ] && [ "$(date -d "$date $3" +%s)" -gt "$EPOCHSECONDS" ]; then date -d "$date $3" "+%d.%m.%Y %H:%M"; return; fi
  done
  return 1
}

W4() { # another day or time never starts a run by itself, however long ago the last one was. The version before did, which shows that this test would notice it.
  # And if systemd refuses to stop the timer, nothing was changed yet
  local FOLDER=$S3/test-bucket/n-order SCRIPT=$PLACE program way typed next runs state
  at_place web my_app
  type_time() { # <hh:mm>: every day at this time
    if [ "$program" = before ]; then menu "Choose: " 3 "Choose: " 2 "Time on the clock" "$1" "Choose: " 0; else
      menu "Choose: " 5 "Choose: " 1 "Number: " 1 "Time on the clock" "$1" "Choose: " 0
    fi
  }
  switched_on() { # for the first time, there is no file of the timer
    no_schedule
    uptime_is 1000
    [ -z "$(find /etc/systemd/system -name 'app-backup*')" ]
    if [ "$program" = before ]; then menu "Choose: " 3 "Choose: " 1 "Choose: " 0; else menu "${SWITCH_ON[@]}" "Choose: " 0; fi
    [ "$(systemctl is-enabled app-backup.timer) $(systemctl is-active app-backup.timer)" = "enabled active" ]
  }
  for program in before now; do
    if [ "$program" = before ]; then old_version 44edac6 > "$PLACE"; else install -m 755 "$HERE/../app-backup.sh" "$PLACE"; fi
    switched_on
    for way in month week time minute; do
      typed=03:00
      case $way in
        month) timer_is "*-*-$(date -d tomorrow +%d) 03:00:00" '8 days ago' ;;
        week) timer_is "$(LC_ALL=C date -d tomorrow +%a) *-*-* 03:00:00" '5 days ago' ;;
        time) timer_is "*-*-* $(date -d '1 hour' +%H:%M):00" '22 hours ago'; typed=$(date -d '1 hour ago' +%H:%M) ;;
        minute) # switched on just now, and it runs over the change of a minute: this minute is past, but not for a timer that is older
          switched_on
          typed=$(date -d '1 minute' +%H:%M)
          while [ "$(date +%H:%M)" != "$typed" ]; do sleep 1; done
          sleep 3 ;;
      esac
      [ "$(date -d "$(next_date)" +%s)" -gt "$EPOCHSECONDS" ]
      [ "$(runs_started)" = 0 ]
      type_time "$typed"
      next=$(next_date)
      runs=$(runs_started) # the menu has been left, so a run that waited for it has begun
      echo "W4, the program $program, $way: $runs started" | tee -a "$OUT/summary.txt"
      if [ "$program" = before ]; then
        [ "$runs" -ge 1 ]
        wait_for night_over
      else
        [ "$runs" = 0 ]
        [ "$(date -d "$next" "+%d.%m.%Y %H:%M")" = "$(first_date x x "$typed")" ] # today, or tomorrow if that is past
        [ ! -e "$ALARM" ]
      fi
      journal > /dev/null
    done

    type_time 03:00
    wait_for night_over
    state=$(cat "$UNIT.timer" "$UNIT.service"; next_date)
    mkdir -p /root/fault
    # shellcheck disable=SC2016
    printf '#!/bin/sh\n[ "$*" != "stop app-backup.timer" ] || { echo "made-up: refused" >&2; exit 1; }\nexec /usr/bin/systemctl "$@"\n' > /root/fault/systemctl
    chmod 755 /root/fault/systemctl
    PATH=/root/fault:$PATH type_time 04:44
    rm -r /root/fault
    if cat "$UNIT.timer" "$UNIT.service" <(next_date) | cmp -s - <(echo "$state"); then way=unchanged; else way=changed; fi
    echo "W4, the program $program, the stop refused: files and next date $way" | tee -a "$OUT/summary.txt"
    if [ "$program" = before ]; then [ "$way" = changed ]; else
      [ "$way" = unchanged ]
      screen_has "It did not work. The page shows what is on now."
      page 2 | grep -E '^Schedule +every day at 03:00 '
      run_is "schedule settings" "FAILED -"
      failed_command "systemctl stop" 1 "made-up: refused"
      [ "$(systemctl is-active app-backup.timer)" = active ]
    fi
    [ "$(runs_started)" = 0 ] || wait_for night_over
  done
  nobody_left
  wipe
}

W5() { # every day of the week or the month: what may be typed, the line, the date that systemd counts, a run, "old", and the red line that stays until all is saved
  local FOLDER=$S3/test-bucket/n-days SCRIPT=$PLACE typing=() value zone way hours night
  every() { # <2 = week, 3 = month> <what it proposes> <typed> <what it proposes as time> <typed>
    menu "Choose: " 5 "Choose: " 1 "Number: " "$1" "[$2]: " "$3" "Time on the clock of this server [$4]: " "$5" "Choose: " 0
    run_is "schedule settings" OK
  }
  line_is() { [ "$(grep '^OnCalendar=' "$UNIT.timer")" = "OnCalendar=$1" ]; }
  zone=$(date +%Z)
  at_place one two
  for value in 0 8 x 3,4; do typing+=("Choose: " 5 "Choose: " 1 "Number: " 2 "Day of the week (1 = Monday, 7 = Sunday) [1]: " "$value"); done
  for value in 0 29 31 -1 x; do typing+=("Choose: " 5 "Choose: " 1 "Number: " 3 "Day of the month, 1-28 (not every month has 29, 30 and 31) [1]: " "$value"); done
  menu "${typing[@]}" "Choose: " 0
  [ "$(grep -cx "It has to be a number from 1 to 7. Nothing was changed." "$SCREEN")" = 4 ]
  [ "$(grep -cx "It has to be a number from 1 to 28. Nothing was changed." "$SCREEN")" = 5 ]
  screen_lacks "Time on the clock"
  [ ! -e "$UNIT.timer" ]

  every 2 1 "" 03:00 ""
  line_is "Mon *-*-* 03:00:00"
  screen_has "Saved: every Monday at 03:00 ($zone). Next backup $(first_date %u 1 03:00)"
  page 2 | grep -E '^Schedule +every Monday at 03:00 \([A-Z]+\) · none yet$'
  every 2 1 3 03:00 04:15
  line_is "Wed *-*-* 04:15:00"
  screen_has "Saved: every Wednesday at 04:15 ($zone). Next backup $(first_date %u 3 04:15)"
  every 2 3 "" 04:15 "" # Enter keeps both
  line_is "Wed *-*-* 04:15:00"
  every 2 3 7 04:15 23:59
  line_is "Sun *-*-* 23:59:00"
  screen_has "Saved: every Sunday at 23:59 ($zone). Next backup $(first_date %u 7 23:59)"
  every 3 1 28 23:59 03:00
  line_is "*-*-28 03:00:00"
  screen_has "Saved: every month on day 28 at 03:00 ($zone). Next backup $(first_date %-d 28 03:00)"
  every 3 28 5 03:00 ""
  line_is "*-*-05 03:00:00"
  screen_has "Saved: every month on day 5 at 03:00 ($zone). Next backup $(first_date %-d 5 03:00)"
  page 2 | grep -E '^Schedule +every month on day 5 at 03:00 \([A-Z]+\) · none yet$'
  menu "Choose: " 5 "Choose: " 1 "Number: " 4 "Choose: " 5 "Choose: " 0 "Choose: " 0
  screen_has "The schedule is off."
  rows_below 2 | grep -x "Schedule       off"
  every 3 5 "" 03:00 "" # switched off, it still proposes what was chosen
  line_is "*-*-05 03:00:00"
  menu "Choose: " 5 "Choose: " 2 "Time on the clock of this server [03:00]: " 05:30 "Choose: " 0 # only the time
  line_is "*-*-05 05:30:00"
  [ -z "$(by_time)" ]
  journal
  screen_lacks Starting

  # systemd starts each of them: the last run is too long ago
  for way in "week 1 8" "month 5 33"; do
    read -r way value hours <<< "$way"
    if [ "$way" = week ]; then every 2 1 "$value" 05:30 03:00; else every 3 1 "$value" 03:00 ""; fi
    systemctl stop app-backup.timer
    touch -d "$hours days ago" "$STAMP"
    systemctl start app-backup.timer
    sleep 3
    wait_for night_over
    journal
    [ "$(saved)" = "one,two" ]
    good_night
    menu "Choose: " 0
    page 1 | grep -E '^Schedule +every (Monday|month on day 5) at 03:00 \([A-Z]+\) · last: all is saved$'
    sleep 1 # another second = another file name
  done
  [ "$(by_time | wc -l)" = 4 ]

  # "old" is what is older than the longest time between two runs and two hours more: ten minutes below and above
  for way in "26 *-*-*" "170 Mon *-*-*" "746 *-*-05"; do
    hours=${way%% *}
    timer_is "${way#* } 03:00:00" now
    rm -rf "${FOLDER:?}/one" "${FOLDER:?}/two"
    mkdir "$FOLDER/one" "$FOLDER/two"
    truncate -s 500 "$FOLDER/one/one_$(date -u -d "$((hours * 60 - 10)) minutes ago" +%F_%H-%M-%S)_$(hostname -s).tar.gz.age" \
      "$FOLDER/two/two_$(date -u -d "$((hours * 60 + 10)) minutes ago" +%F_%H-%M-%S)_$(hostname -s).tar.gz.age"
    sleep 2 # our "S3" remembers its last listing for one second
    menu "Choose: " 0
    page 1 | grep -E '^one .* · 500 B$'
    page 1 | grep -E '^two .* · 500 B · old$'
  done
  menu "Choose: " 5 "Choose: " 1 "Number: " 4 "Choose: " 0
  page 2 | grep -E '^two .* · 500 B$' # without a schedule nothing is too old

  # a weekly run fails: red until everything is saved, by hand or by the next run
  every 2 1 2 03:00 ""
  mv /opt/n-two "$STATE/n-two"
  at_night
  [ "$CODE" = 1 ]
  bad_night two
  menu "Choose: " 1 "(Enter = all): " 1 "Choose: " 0
  night=$(cut -d'|' -f1 /etc/app-backup/last-run)
  page 2 | grep -xF "Schedule     every Tuesday at 03:00 · ${night:0:5} FAILED: two"
  bad_night two
  mv "$STATE/n-two" /opt/n-two
  sleep 1
  menu "Choose: " 1 "(Enter = all): " "" "Choose: " 0
  page 2 | grep -E '^Schedule +every Tuesday at 03:00 \([A-Z]+\) · last: FAILED, saved by hand since$'
  good_night
  nobody_left
  wipe
}

U1() { # update: only a whole and newer file replaces the script, the one before stays, and the line on the screen brings it back
  local FOLDER=$S3/test-bucket/n-update SCRIPT=$PLACE raw=$STATE/raw.sh version way asked
  start_https
  echo 'connect-to = "raw.githubusercontent.com:443:127.0.0.1:9443"' > /root/.curlrc # the script asks the real address, our server answers
  at_place one
  version=$(sed -n 's/^VERSION=//p' "$PLACE")
  as_version() { sed "s/^VERSION=.*/VERSION=$1/" "$HERE/../app-backup.sh"; }
  unchanged() {
    cmp "$PLACE" "$HERE/../app-backup.sh"
    [ ! -e "$PLACE.old" ]
    [ ! -e "$PLACE.new" ]
  }
  rm -f "$raw"
  menu "Choose: " 8 "Choose: " 0
  screen_has "Cannot check: GitHub does not answer."
  page 2 | grep -xE "Update +not checked, GitHub did not answer"
  unchanged
  for way in "$version" 0.9 1.0.9; do
    as_version "$way" > "$raw"
    menu "Choose: " 8 "Choose: " 0
    screen_has "There is no new version: $version here, $way on GitHub."
    screen_lacks "● new version"
    run_is update OK
    unchanged
  done
  for way in cut page broken; do
    as_version 99.1 > "$raw"
    case $way in
      cut) sed -i '$d' "$raw" ;;
      page) printf '<html>\n<p>made-up</p>\n# end of app-backup\n' > "$raw" ;;
      broken) sed -i '$i if then' "$raw" ;;
    esac
    menu "Choose: " 8 "Choose: " 0
    screen_has "The file on GitHub is cut off or broken. Nothing was changed."
    run_is update "FAILED -"
    unchanged
  done

  # what "main" holds until this program goes there: an older one without a version. It is neither offered nor taken
  old_version 466cf88 > "$raw"
  rm /etc/app-backup/newest
  menu "Choose: " 8 "Choose: " 0
  [ "$(stat -c %s /etc/app-backup/newest)" = 0 ] # asked, and no version found
  screen_has "The file on GitHub is cut off or broken. Nothing was changed."
  screen_lacks "● new version"
  page 1 | grep -xE "Update +not checked, GitHub did not answer"
  page 2 | grep -xE "Update +not checked, GitHub did not answer"
  run_is update "FAILED -"
  unchanged

  # a newer one: the page names it, once a day the script asks. The new version starts at once
  as_version 99.1 > "$raw"
  rm /etc/app-backup/newest
  menu "Choose: " 0
  asked=$(grep -c '^/SlopMole/' "$OUT/https.log")
  page 1 | grep -xE "Update +● new version 99\.1, choose 8"
  menu "Choose: " 8 "Choose: " 0
  screen_has "Updated: $version → 99.1. If the new version does not start, bring the old one back with this line:"
  grep -x "App Backup  v99.1" "$SCREEN"
  run_is update OK
  page 2 | grep -xE "Update +this is the newest version"
  [ "$(grep -c '^/SlopMole/' "$OUT/https.log")" = $((asked + 1)) ] # only for the update itself
  cmp "$PLACE" "$raw"
  cmp "$PLACE.old" "$HERE/../app-backup.sh"
  [ "$(stat -c '%U:%G %a' "$PLACE") $(stat -c '%U:%G %a' "$PLACE.old")" = "root:root 755 root:root 755" ]

  # one that ends at once: the shown line brings the version before back, and the schedule works with it
  menu "${SWITCH_ON[@]}" "Choose: " 0
  as_version 99.2 | sed '2i exit 3' > "$raw"
  menu "Choose: " 8 || true
  screen_has "Updated: 99.1 → 99.2."
  if bash "$PLACE" backup; then return 1; fi
  bash -c "$(grep '^mv -f ' "$SCREEN")"
  grep -x "VERSION=99.1" "$PLACE"
  at_night
  [ "$CODE" = 0 ]
  [ "$(saved)" = one ]
  good_night

  # a run by schedule waits while the file is replaced: it goes on with the version it began with
  as_version 99.3 > "$raw"
  sleep 1
  window 60 46
  cursor_at 1
  systemctl start --no-block app-backup.service
  sleep 3
  typed $'8\r'; until_shown "Updated: 99.1 → 99.3."
  tm capture-pane -p -J -S - | sed 's/ *$//' | grep -xF "mv -f $PLACE.old $PLACE" # in one piece
  sleep 3
  if shows "App Backup  v99.3"; then typed $'0\r'; fi # either of the two gets the lock first
  wait_for night_over
  close_window
  journal
  [ "$(saved)" = one ]
  good_night
  [ "$(by_time | wc -l)" = 2 ]
  grep -x "VERSION=99.3" "$PLACE"
  nobody_left
  rm /root/.curlrc

  # once from the real GitHub, without a login: the file of this very commit. It answers its own test machines with 503 now and then: then again, as a person does
  sed '/ raw\.githubusercontent\.com$/d' /etc/hosts > "$STATE/hosts"
  cp /etc/hosts "$STATE/hosts-before"
  cat "$STATE/hosts" > /etc/hosts
  as_version 0.9 | sed "s|^GITHUB=\S*|GITHUB=https://raw.githubusercontent.com/SlopMole/app-backup/$(as_root -C "$HERE/.." rev-parse HEAD)/app-backup.sh|" > "$PLACE"
  cp -p "$PLACE" "$STATE/program-0.9"
  for way in 1 2 3 4 5 6; do
    rm -f /etc/app-backup/newest
    menu "Choose: " 8 "Choose: " 0
    if page 1 | grep "● new version $version" && screen_lacks "GitHub does not answer"; then break; fi
    if screen_has "GitHub does not answer"; then cmp "$PLACE" "$STATE/program-0.9"; fi # and nothing has changed
    cp -p "$STATE/program-0.9" "$PLACE"
    sleep 20
  done
  cat "$STATE/hosts-before" > /etc/hosts
  echo "U1, the real GitHub: answered at try $way" | tee -a "$OUT/summary.txt"
  page 1 | grep "● new version $version"
  screen_has "Updated: 0.9 → $version."
  cmp "$PLACE" "$HERE/../app-backup.sh"
  wipe
}

U2() { # removal: exactly what it names, and nothing as long as the schedule cannot be stopped
  local FOLDER=$S3/test-bucket/n-remove SCRIPT=$PLACE way before sums
  everything() { { find /etc/app-backup /etc/log-upload /etc/profile.d /etc/systemd/system /usr/local/sbin /usr/local/bin /var/lib/systemd/timers "$STORE" "$LOGS" /root/*.sh /opt/n-* -type f || true; } | sort; }
  at_place web my_app
  mkdir -p /etc/log-upload # another program of ours that is not a part of this one
  echo "made-up" > /etc/log-upload/settings
  printf '#!/bin/sh\n' > /usr/local/sbin/log-upload.sh
  printf '[Service]\nType=oneshot\nExecStart=/bin/sh /usr/local/sbin/log-upload.sh\n' > /etc/systemd/system/log-upload.service
  printf '[Timer]\nOnCalendar=*:20\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/log-upload.timer
  systemctl daemon-reload
  systemctl enable --now log-upload.timer
  cp "$PLACE" "$PLACE.old"
  menu "${SWITCH_ON[@]}" "Choose: " 1 "(Enter = all): " "" "Choose: " 0
  echo "not ours" > "$STORE/notes.txt"
  before=$(everything)
  sums=$(sha256sum "$STORE"/*.age)
  menu "Choose: " 9 "Type yes: " "" "Choose: " 9 "Type yes: " y "Choose: " 0
  [ "$(grep -cx "Nothing was changed." "$SCREEN")" = 2 ]
  grep -E "the backups in S3 and in $STORE \(files: 2, $SIZE\)\.$" "$SCREEN"
  everything | diff <(echo "$before") -

  mkdir -p /root/fault
  for way in "disable -q --now app-backup.timer" "stop app-backup.service"; do
    printf '#!/bin/sh\n[ "$*" != "%s" ] || { echo "made-up: refused" >&2; exit 1; }\nexec /usr/bin/systemctl "$@"\n' "$way" > /root/fault/systemctl
    chmod 755 /root/fault/systemctl
    PATH=/root/fault:$PATH menu "Choose: " 9 "Type yes: " yes "Choose: " 0
    screen_has "made-up: refused"
    screen_has "The schedule could not be stopped, see above. Nothing was removed, but it may already be off. Choose 9 again."
    screen_lacks "Removed."
    everything | diff <(echo "$before") -
  done
  rm -r /root/fault

  # a run comes due during the question: it ends too, and makes nothing anew
  menu "${SWITCH_ON[@]}" "Choose: " 0
  log_is_clean
  [ -n "$(find "$LOGS" -name '*.full.log')" ]
  menu "Choose: " 9 "Type yes: " "TYPE yes after systemctl start --no-block app-backup.service; sleep 3"
  screen_has "Removed."
  screen_has "Older files of the program are still here: /root/app-backup.sh"
  sleep 3
  night_over
  if systemctl is-active app-backup.timer; then return 1; fi
  grep -vE "^(/etc/app-backup/.*|$UNIT\.(service|timer)|$STAMP|$PLACE(\.old)?|$STORE/\.result|$LOGS/.*)$" <<< "$before" | diff - <(everything)
  [ ! -e /etc/app-backup ]
  [ ! -e "$LOGS" ]
  [ "$(find /etc/systemd/system -name 'app-backup*')" = "" ]
  sha256sum "$STORE"/*.age | diff <(echo "$sums") -
  [ "$(by_time | wc -l)" = 2 ]
  good_night
  [ "$(systemctl is-active log-upload.timer)" = active ]
  nobody_left

  systemctl disable --now log-upload.timer
  rm -r /etc/log-upload /usr/local/sbin/log-upload.sh /etc/systemd/system/log-upload.*
  systemctl daemon-reload
  wipe
}

U3() { # the blocks for the servers when something is wrong: nothing is loaded and nothing is lost, and the older program opens whatever has happened to the new one
  local FOLDER=$S3/test-bucket/n-back way before
  everything() { find "$SCRIPT" "$PLACE" "$PLACE.old" "$UNIT.timer" "$UNIT.service" /etc/app-backup "$STORE" -type f ! -name newest ! -name .result -exec sha256sum {} + 2> /dev/null || true; }
  blocks_ready
  small_apps one two
  older_program f72fe2c
  before=$(everything)
  for way in silent page longer cut; do
    case $way in
      page) printf '<html>\nmade-up\n' > "$STATE/raw.sh" ;;
      longer) { cat "$HERE/../app-backup.sh"; echo "# another program"; } > "$STATE/raw.sh" ;;
      cut) head -c 50000 "$HERE/../app-backup.sh" > "$STATE/raw.sh" ;;
    esac
    block load
    [ "$(tail -n 1 "$SCREEN")" = "$NOT_LOADED" ]
    screen_lacks "SCRIPT OK"
    everything | diff <(echo "$before") -
    [ -z "$(find /usr/local/sbin -name 'app-backup*')" ]
  done

  # still a cut file from GitHub, so the operator uploads the program there: a wrong file goes, the right one is taken
  echo made-up > "$PLACE.new"
  block load
  [ "$(tail -n 1 "$SCREEN")" = "$NOT_LOADED" ]
  everything | diff <(echo "$before") -
  [ -z "$(find /usr/local/sbin -name 'app-backup*')" ]
  cp "$HERE/../app-backup.sh" "$PLACE.new"
  block_menu load menu "Choose: " 0
  grep -x "SCRIPT OK" "$SCREEN"
  [ "$(stat -c '%U:%G %a' "$PLACE") $(sha256sum < "$PLACE")" = "root:root 755 $(sha256sum < "$HERE/../app-backup.sh")" ]
  rm "$PLACE"

  # a program that does not start at all: the way back does not need it
  sed '2i exit 3' "$HERE/../app-backup.sh" > "$STATE/raw.sh"
  sed -E "s/[0-9a-f]{64}/$(sha256sum < "$STATE/raw.sh" | cut -d' ' -f1)/" "$HERE/blocks/load.sh" > /root/blocks/load-broken.sh
  block load-broken
  [ "$(cat "$SCREEN")" = "SCRIPT OK" ]
  block_menu back-apps menu "Choose: " 1 "(Enter = all): " 1 "Choose: " 0
  screen_has "OLDER SCRIPT IS BACK"
  screen_has "OK one: "
  [ ! -e "$PLACE" ]

  # loaded over another version: that one stays next to it
  old_version c4e407d > "$PLACE"
  cp "$PLACE" "$STATE/before.sh"
  cp "$HERE/../app-backup.sh" "$STATE/raw.sh"
  block_menu load menu "${SWITCH_ON[@]}" "Choose: " 0
  cmp "$PLACE" "$HERE/../app-backup.sh"
  cmp "$PLACE.old" "$STATE/before.sh"
  before=$(everything)
  # pasted once more it does no harm
  block_menu load menu "Choose: " 0
  cmp "$PLACE" "$HERE/../app-backup.sh"
  [ "$(systemctl is-active app-backup.timer)" = active ]
  cp -p "$STATE/before.sh" "$PLACE.old"

  # the schedule cannot be stopped; the older program is another one, or is not there
  mkdir -p /root/fault
  for way in "disable -q --now app-backup.timer" "stop app-backup.service"; do
    printf '#!/bin/sh\n[ "$*" != "%s" ] || { echo "made-up: refused" >&2; exit 1; }\nexec /usr/bin/systemctl "$@"\n' "$way" > /root/fault/systemctl
    chmod 755 /root/fault/systemctl
    PATH=/root/fault:$PATH block back-apps
    [ "$(tail -n 1 "$SCREEN")" = "STOP: the schedule does not go off, nothing was removed" ]
    everything | diff <(echo "$before") -
  done
  rm -r /root/fault
  SCRIPT=$PLACE menu "${SWITCH_ON[@]}" "Choose: " 0
  for way in another none; do
    if [ "$way" = another ]; then echo "# changed" >> "$SCRIPT"; else rm "$SCRIPT"; fi
    block back-apps
    [ "$(tail -n 1 "$SCREEN")" = "STOP: the older script is not here, nothing was changed" ]
    cmp "$PLACE" "$HERE/../app-backup.sh"
    [ "$(systemctl is-active app-backup.timer)" = active ]
  done

  # the schedule is on, a red line stands at the login, and the new program does not start any more
  older_program 466cf88
  uptime_is 1000
  rm -r /opt/n-two
  at_night
  [ "$CODE" = 1 ]
  bad_night two
  sed -i '2i exit 3' "$PLACE"
  sleep 1
  block_menu back-apps menu "Choose: " 1 "(Enter = all): " 1 "Choose: " 0
  screen_has "OLDER SCRIPT IS BACK"
  screen_has "OK one: "
  [ ! -e "$PLACE" ]
  [ -z "$(find /etc/systemd/system /etc/profile.d -name 'app-backup*')" ]
  good_night
  new_program
  rm -f "$PLACE.old" /root/.curlrc
  wipe
}

# ---------- a made-up paid admin panel, and a registry that wants a login ----------

VENDOR=127.0.0.1:5001
OLD_TOKEN=made-up-secret-old
NEW_TOKEN='made-up-secret-(new);%^*,{x}[y]<z>?@~!:/+=' # signs that must arrive as they are
# shellcheck disable=SC2016 # a dollar sign
ODD_TOKEN='made-up-secret-p@ss$w&rd|#1'               # and signs that the script would not write, but takes from the backup
ADMIN=/opt/remnawave-admin
ASKED="paste it and press Enter, it stays invisible. If not"

allow() { htpasswd -nbB rwa "$1" > /srv/test-vendor/auth/htpasswd; } # <token>: the only one that the registry takes from now on
vendor_answers() { [ "$(curl -s -o /dev/null -w '%{http_code}' "http://$VENDOR/v2/")" = 401 ]; }

make_vendor() { # the registry and its three images. None of them stays on this server
  local name
  [ -z "$(docker container ls -aq --filter name=vendor)" ] || return 0
  command -v htpasswd || apt-get install -y -q apache2-utils
  mkdir -p /srv/test-vendor/auth
  allow "$OLD_TOKEN"
  docker run -d --name vendor --restart always -p "$VENDOR:5000" -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=vendor \
    -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd -v /srv/test-vendor/auth:/auth -v /srv/test-vendor/data:/var/lib/registry registry:2.8.3
  wait_for vendor_answers
  docker login "$VENDOR" -u rwa --password-stdin <<< "$OLD_TOKEN"
  for name in admin admin-web-backend admin-web-frontend; do
    printf 'FROM busybox:1.37\nLABEL made-up=%s\nCMD ["sleep", "1000000"]\n' "$name" | docker build -q -t "$VENDOR/rwa/$name:latest" -
    docker push -q "$VENDOR/rwa/$name:latest"
  done
  docker logout "$VENDOR"
  forget_images "$VENDOR"
}

make_admin() { # [<token as it stands in .env>]: it runs beside the panel of make_panel
  local name
  make_vendor
  cp -r "$HERE/admin" "$ADMIN"
  printf 'VENDOR=%s\nPOSTGRES_USER=made_admin\nPOSTGRES_PASSWORD=%s\nPOSTGRES_DB=made_admin_base\nAPI_BASE_URL=http://remnawave:3000\nRWA_INSTALL_TOKEN=%s\nWEB_SECRET_KEY=made-up\n' \
    "$VENDOR" "$PASSWORD" "${1:-$OLD_TOKEN}" > "$ADMIN/.env"
  chmod 600 "$ADMIN/.env"
  for name in logs backups update; do
    install -d -o 1000 -g 1001 "$ADMIN/$name"
    echo "not needed" > "$ADMIN/$name/file"
  done
  docker login "$VENDOR" -u rwa --password-stdin <<< "$OLD_TOKEN"
  (cd "$ADMIN" && docker compose up -d)
  docker logout "$VENDOR"
  admin_sql "create extension pg_trgm"
  admin_sql "create table settings (id int, name text); create table audit (id int); create table admins (id int)"
  admin_sql "insert into settings select g, 'made-up ' || g from generate_series(1, 300) g; insert into admins values (1)"
}
admin_sql() { docker exec -i remnawave-admin-db psql -h 127.0.0.1 -U made_admin -d made_admin_base -XAt -v ON_ERROR_STOP=1 -c "$1" < /dev/null; }
admin_rows() { admin_sql "select md5(string_agg(s::text, ',' order by id)) || ' ' || count(*) from settings s"; }
env_of() { docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n "s/^$2=//p"; } # <container> <name>
env_in() { age -d -i "$STATE/key.txt" "$(path_of "$1")" | tar -xzO opt/remnawave-admin/.env; }                  # <file>: the settings in this backup

no_token_seen() { if { grep -rlaF made-up-secret "$SCREEN" "$SCREEN.raw" "$LOGS" /etc/app-backup || true; } | grep .; then return 1; fi; }
nothing_of_admin() { # after wipe() and a failed restore. The keyboard is visible again
  screen_has "All removed. Restore can be repeated."
  docker_lists | diff "$STATE/lists" -
  [ ! -e "$ADMIN" ]
  [ ! -e "$STORE/work" ]
  page 2 | grep -x "Choose: 0"
  no_token_seen
}
new_admin_server() { # nothing of the app is here, and no image of the vendor
  wipe
  forget_images "$VENDOR"
}

V1() { # the admin panel is found and saved. Restored beside the panel, and alone on another server
  local list=/etc/app-backup/apps.conf rows_before name certs
  only_these "$(cat "$STATE/demo")" "$(cat "$STATE/web")" "$(cat "$STATE/code")" "$(cat "$STATE/panel")" "$(cat "$STATE/sub")"
  make_panel
  make_admin "\"$OLD_TOKEN\""$'\r' # with quotes and the line end of Windows
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [sub] [admin]" ]
  sed -n '/^\[admin\]/,$p' "$list" | diff - <(cat << 'END'
[admin]
copy = /opt/remnawave-admin
start = /opt/remnawave-admin
db = remnawave-admin-db
volumes = remnawave-admin_mail_certs
skip = /opt/remnawave-admin/logs /opt/remnawave-admin/backups /opt/remnawave-admin/update
ask = /opt/remnawave-admin/.env API_BASE_URL
login = lic.nexuslink.ru rwa /opt/remnawave-admin/.env RWA_INSTALL_TOKEN
END
)
  sed -i "s/^login = lic\.nexuslink\.ru /login = $VENDOR /" "$list" # our registry stands for the vendor's one
  back_up ""
  screen_has "OK Remnawave panel: "
  screen_has "OK Subscription Page: "
  screen_has "OK Remnawave Admin: "
  screen_has ", 3 tables, "
  screen_lacks "$UNKNOWN"
  screen_has "  in S3: test-bucket/backups/remnawave-admin/$(newest admin)"
  no_token_seen
  newest admin > "$STATE/admin"
  newest panel > "$STATE/admin-panel"
  in_backup "$(cat "$STATE/admin")"
  for name in .env docker-compose.yml logs/ backups/ update/; do has_file "opt/remnawave-admin/$name"; done
  for name in logs backups update; do lacks_file "opt/remnawave-admin/$name/file"; done
  grep '^app-backup/' "$STATE/list" | sort |
    diff - <(printf 'app-backup/%s\n' "" app.conf db.dump network-remnawave-network note.txt volume-remnawave-admin_mail_certs.tar | sort)
  files_of opt/remnawave-admin > "$STATE/admin-files"
  network_state > "$STATE/admin-network"
  rows_before=$(admin_rows)
  certs=$(docker volume inspect -f '{{.Mountpoint}}' remnawave-admin_mail_certs)
  [ -z "$(ls -A "$certs")" ] # saved and restored empty the first time
  mkdir "$certs/mail"
  echo "made-up certificate" > "$certs/mail/cert.pem"
  chown -R 1000:1001 "$certs/mail"
  sleep 1 # another second = another file name
  run_backup admin
  [ "$CODE" = 0 ]
  newest admin > "$STATE/admin2"

  # beside the panel: no question, the images come with the login of the backup
  new_admin_server
  restore "$(cat "$STATE/admin-panel")" "$STATE/key.txt" "Start Remnawave panel now?" start \
    "Choose: " 2 BACKUP "$(cat "$STATE/admin")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Remnawave Admin now?" start
  grep -qx "Remnawave Admin, backup $(second_of "$(cat "$STATE/admin")"):" "$SCREEN"
  grep -qx "  log in to $VENDOR" "$SCREEN"
  screen_lacks "refused this token"
  screen_lacks "talks to another app"
  screen_lacks "create the network"
  screen_has "OK Remnawave Admin: in place and started, 3 tables"
  no_token_seen
  files_of opt/remnawave-admin | diff "$STATE/admin-files" -
  [ -z "$(find "$ADMIN/logs" "$ADMIN/backups" "$ADMIN/update" -mindepth 1)" ]
  [ "$(stat -c '%u:%g' "$ADMIN/logs" "$ADMIN/backups" "$ADMIN/update" | sort -u)" = 1000:1001 ]
  [ "$(admin_rows)" = "$rows_before" ]
  [ "$(env_of remnawave-web-backend RWA_INSTALL_TOKEN)" = "$OLD_TOKEN" ]
  grep -qx "login = $VENDOR rwa $ADMIN/.env RWA_INSTALL_TOKEN" "$list" # the next backup knows it too
  [ "$(in_list admin)" = 1 ]

  # alone: the network comes along, the address of the panel is asked and written down
  start_https
  new_admin_server
  restore "$(cat "$STATE/admin2")" "$STATE/key.txt" "Address: " https://panel.demo.test:9443 "Start Remnawave Admin now?" ""
  screen_has "Remnawave Admin talks to another app at http://remnawave:3000."
  screen_has "create the network remnawave-network"
  screen_has "Written to $ADMIN/.env"
  screen_lacks "does not open from here"
  screen_has "OK Remnawave Admin: in place, not started, 3 tables"
  network_state | diff "$STATE/admin-network" -
  diff <(env_in "$(cat "$STATE/admin2")" | sed 's|^API_BASE_URL=.*|API_BASE_URL=https://panel.demo.test:9443|') "$ADMIN/.env"
  for name in remnawave-admin-bot-1 remnawave-web-backend remnawave-web-frontend; do
    [ "$(env_of "$name" API_BASE_URL)" = https://panel.demo.test:9443 ]
    [ "$(docker container inspect -f '{{.State.StartedAt}}' "$name")" = "$NEVER" ]
  done
  certs=$(docker volume inspect -f '{{.Mountpoint}}' remnawave-admin_mail_certs)
  [ "$(stat -c '%u:%g' "$certs/mail/cert.pem") $(cat "$certs/mail/cert.pem")" = "1000:1001 made-up certificate" ]
  no_token_seen
}

V2() { # the token of the backup: refused, issued anew, unusable, and the images refused after a good login
  local good answer name saved repo=/srv/test-vendor/data/docker/registry/v2/repositories/rwa/admin
  good=$(cat "$STATE/admin2")
  make_vendor
  allow "$NEW_TOKEN"
  docker login "$VENDOR" -u rwa --password-stdin <<< "$NEW_TOKEN" # a good login is saved: it must not hide that the one in the backup is refused
  saved=$(sha256sum /root/.docker/config.json)
  new_admin_server
  # shellcheck disable=SC2016 # a token with a dollar sign
  for answer in "" "EOF " CTRL-C '"made-up-secret-x"' 'made-up-secret$x' 'made-up-secret\x'; do
    restore "$good" "$STATE/key.txt" "$ASKED" "$answer"
    screen_has "$VENDOR refused this token."
    if [ "$answer" != CTRL-C ]; then screen_has "No token, or it has characters that do not belong there. Without a login to $VENDOR there are no images."; fi
    screen_has "FAILED Remnawave Admin, step: log in to $VENDOR, exit code "
    nothing_of_admin
  done
  [ "$(sha256sum /root/.docker/config.json)" = "$saved" ]

  # the new one is good, but it cannot be written into the file: nothing is created with the old one
  rm -rf /root/fault
  mkdir /root/fault
  # shellcheck disable=SC2016
  printf '#!/bin/sh\n[ "$1 $2" != "-i -f" ] || { echo "sed: cannot write" >&2; exit 4; }\nexec /usr/bin/sed "$@"\n' > /root/fault/sed
  chmod 755 /root/fault/sed
  PATH=/root/fault:$PATH restore "$good" "$STATE/key.txt" "$ASKED" "$NEW_TOKEN"
  only_full "sed: cannot write"
  screen_has "The new token could not be written to $ADMIN/.env."
  screen_has "FAILED Remnawave Admin, step: log in to $VENDOR, exit code 1"
  nothing_of_admin

  # the login is good, and still there is no image: the usual text and the hint about the approval
  mv "$repo" "$STATE/vendor-repo"
  docker restart vendor
  wait_for vendor_answers
  restore "$good" "$STATE/key.txt" "$ASKED" "$NEW_TOKEN"
  mv "$STATE/vendor-repo" "$repo"
  docker restart vendor
  wait_for vendor_answers
  screen_has "The new token is now in $ADMIN/.env"
  screen_has "$VENDOR/rwa/admin:latest $NOT_LIVED"
  screen_has "If this server is new: the vendor gives the images only to an approved IP."
  screen_has "FAILED Remnawave Admin, step: download $VENDOR/rwa/admin:latest, exit code 1"
  nothing_of_admin

  # a wrong one, then the right one: it goes into the file and the containers. Every command of the script is written down here, with all its settings
  command -v strace || apt-get install -y -q strace
  printf 'exec strace -f -v -s 5000 -e trace=execve -o %s bash %s\n' "$STATE/commands" "$SCRIPT" > /root/traced.sh
  SCRIPT=/root/traced.sh restore "$good" "$STATE/key.txt" "$ASKED" made-up-secret-wrong "$ASKED" "$NEW_TOKEN" "Address: " "" "Start Remnawave Admin now?" ""
  [ "$(grep -cF "refused this token" "$SCREEN")" = 2 ]
  screen_has "The new token is now in $ADMIN/.env"
  screen_has "OK Remnawave Admin: in place, not started, 3 tables"
  no_token_seen
  [ "$(grep -cF '"--password-stdin"' "$STATE/commands")" -ge 3 ]
  if grep -aF made-up-secret "$STATE/commands" | cut -c1-300; then return 1; fi
  env_in "$good" | awk -v new="RWA_INSTALL_TOKEN=$NEW_TOKEN" '{ print /^RWA_INSTALL_TOKEN=/ ? new : $0 }' | diff - "$ADMIN/.env"
  [ "$(stat -c '%u:%g %a' "$ADMIN/.env")" = "0:0 600" ]
  for name in remnawave-admin-bot-1 remnawave-web-backend remnawave-web-frontend; do [ "$(env_of "$name" RWA_INSTALL_TOKEN)" = "$NEW_TOKEN" ]; done
  (cd "$ADMIN" && docker compose up -d)
  sleep 1 # another second = another file name
  run_backup admin
  [ "$CODE" = 0 ]
  env_in "$(newest admin)" | diff - "$ADMIN/.env"
  new_admin_server
  restore "$(newest admin)" "$STATE/key.txt" "Address: " "" "Start Remnawave Admin now?" ""
  screen_lacks "refused this token"
  screen_has "OK Remnawave Admin: in place, not started, 3 tables"

  # signs that Docker Compose treats in its own way: such a token of the backup is used and kept letter by letter
  sed -i /^RWA_INSTALL_TOKEN=/d "$ADMIN/.env"
  echo "RWA_INSTALL_TOKEN='$ODD_TOKEN'" >> "$ADMIN/.env"
  (cd "$ADMIN" && docker compose up -d)
  allow "$ODD_TOKEN"
  sleep 1
  run_backup admin
  [ "$CODE" = 0 ]
  cp "$ADMIN/.env" "$STATE/odd.env"
  new_admin_server
  restore "$(newest admin)" "$STATE/key.txt" "Address: " "" "Start Remnawave Admin now?" ""
  screen_lacks "refused this token"
  screen_has "OK Remnawave Admin: in place, not started, 3 tables"
  no_token_seen
  diff "$STATE/odd.env" "$ADMIN/.env"
  [ "$(env_of remnawave-web-backend RWA_INSTALL_TOKEN)" = "$ODD_TOKEN" ]
  allow "$OLD_TOKEN"
  docker logout "$VENDOR"
  wipe
}

saved_login() { # <token>: as "docker login" writes it for the vendor's registry, after another one
  mkdir -p /root/.docker
  printf '{\n\t"auths": {\n\t\t"example.invalid": {\n\t\t\t"auth": "%s"\n\t\t},\n\t\t"lic.nexuslink.ru": {\n\t\t\t"auth": "%s"\n\t\t}\n\t}\n}' \
    "$(printf 'rwa:other' | base64 -w0)" "$(printf 'rwa:%s' "$1" | base64 -w0)" > /root/.docker/config.json
}

V3() { # the instruction for the admin panel, block by block, with the names of the vendor. He is kept out, and nothing of him is ever started
  local name file vendor=lic.nexuslink.ru
  make_panel
  make_admin
  for name in admin admin-web-backend admin-web-frontend; do docker tag "$VENDOR/rwa/$name:latest" "$vendor/rwa/$name:latest"; done
  sed -i /^VENDOR=/d "$ADMIN/.env"
  (cd "$ADMIN" && docker compose up -d)
  make_blocks
  start_https
  cp "$SCRIPT" "$STATE/raw.sh"
  echo 'connect-to = "panel.demo.test:443:127.0.0.1:9443"' > /root/.curlrc

  # the server of the panel
  mkdir -p /opt/rw-backup-restore
  faulty vendor-names block_menu 1a back_up ""
  screen_has "SCRIPT OK"
  for name in panel sub admin; do screen_has "OK $(title "$name"): "; done
  file=$(newest admin)
  block a1
  grep -qx "vendor login: none saved here" "$SCREEN"
  saved_login "$NEW_TOKEN"
  block a1
  grep -qx "vendor login: different token" "$SCREEN"
  saved_login "$OLD_TOKEN"
  block a1
  diff "$SCREEN" <(echo "file $(sha256sum "$ADMIN/.env" | cut -c1-12) .env
file $(sha256sum "$ADMIN/docker-compose.yml" | cut -c1-12) docker-compose.yml
bot running
remnawave-admin-db running
web-backend running
web-frontend running
3 tables, 301 rows
vendor login: same token as in .env
COMPARE DONE")
  cp "$SCREEN" "$STATE/a1"
  docker stop remnawave-admin-db
  block a1 # it starts nothing here
  [ "$(tail -n 1 "$SCREEN")" = "STOP: the database does not answer" ]
  [ "$(docker container inspect -f '{{.State.Running}}' remnawave-admin-db)" = false ]

  # the rented server: the wipe first. No menu as long as the vendor could be reached, or without the stand-in
  rm -r /opt/rw-backup-restore
  touch /root/RENTED-SERVER
  block 2e
  empty_server
  block a1
  [ "$(cat "$SCREEN")" = "STOP: no admin panel here" ]
  cp /etc/hosts "$STATE/hosts"
  echo "192.0.2.7 $vendor" >> /etc/hosts
  block 2a
  grep "^STOP: the vendor is not kept out (.*192\.0\.2\.7" "$SCREEN"
  screen_lacks "SCRIPT OK"
  cp "$STATE/hosts" /etc/hosts
  block 2e
  empty_server
  mkdir -p /root/fault
  printf '#!/bin/sh\nexit 1\n' > /root/fault/chmod # so the stand-in cannot be started
  chmod 755 /root/fault/chmod
  PATH=/root/fault:$PATH block 2a
  rm /root/fault/chmod
  grep "^STOP: the vendor is not kept out (127\.0\.0\.1 " "$SCREEN"
  screen_lacks "SCRIPT OK"
  block 2e
  empty_server

  block_menu 2a menu "Paste the Raw address" "https://panel.demo.test/raw?token=made-up" "Выбери: " 2 "${RUSSIAN[@]}" КОПИЯ "$file" \
    "На экране его не видно" "$(cat "$STATE/key.txt")" "Адрес: " "" "Запустить сейчас" "" "Выбери: " 0
  screen_has "CUT OFF: the copy has no way out"
  screen_has "NO VENDOR: his address leads nowhere, empty images stand in for his"
  screen_has "SCRIPT OK"
  grep -qx "Remnawave Admin, копия $(second_of "$file"):" "$SCREEN"
  grep -qx "  вхожу в $vendor" "$SCREEN"
  screen_lacks "не пустил с этим токеном"
  for name in admin admin-web-backend admin-web-frontend; do grep -qx "  скачиваю $vendor/rwa/$name:latest" "$SCREEN"; done
  screen_lacks "создаю сеть"
  screen_has "OK Remnawave Admin: на месте, не запущено, 3 таблиц"
  no_token_seen
  block a1
  diff "$SCREEN" <(sed 's/^\(bot\|web-backend\|web-frontend\) running$/\1 never started/; s/^remnawave-admin-db running$/remnawave-admin-db exited/
    s/^vendor login: .*/vendor login: none saved here/' "$STATE/a1")
  [ -z "$(docker container ls -q)" ] # the database was started for the look only

  # "start" typed by mistake: there is nothing of the vendor that could start, and no way out
  (cd "$ADMIN" && docker compose up -d) || true
  [ "$(image_of remnawave-admin-bot-1 remnawave-web-backend remnawave-web-frontend | sort -u)" = "$(docker image inspect -f '{{.Id}}' rehearsal-empty)" ]
  [ "$(docker container inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}} {{end}}' remnawave-admin-db remnawave-admin-bot-1 remnawave-web-backend \
    remnawave-web-frontend | sort | uniq -c | xargs) $(docker network inspect -f '{{.Internal}}' remnawave-network)" = "4 remnawave-network true" ]
  block 2e
  empty_server
  rm /root/RENTED-SERVER /root/.curlrc
  install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"
}

without_network() { # the backup of the page once more, but without the network. Prints the name of the file
  local good name
  good=$(cat "$STATE/sub")
  name=subscription-page_$(date -u +%Y-%m-%d_%H-%M-%S)_${good##*_}
  rm -rf "$STATE/unpacked"
  mkdir "$STATE/unpacked"
  age -d -i "$STATE/key.txt" "$(path_of "$good")" | tar -C "$STATE/unpacked" --numeric-owner -xzp
  rm "$STATE/unpacked/app-backup/network-remnawave-network"
  tar -C "$STATE/unpacked" --numeric-owner -cz app-backup opt | age -r "$(cat "$STATE/public")" > "$FOLDER/$name"
  echo "$name"
}

no_way_out() { # <container>
  docker exec "$1" python3 -c 'import socket, sys
try: socket.create_connection(("1.1.1.1", 443), 5)
except OSError: sys.exit(0)
sys.exit(1)'
}

empty_server() { # block 2e has left nothing
  [ "$(tail -n 1 "$SCREEN")" = "WIPED: no containers, no volumes, no networks, no folders of the copy" ]
  [ "$(docker ps -aq; docker volume ls -q; docker network ls -q --filter type=custom; docker image ls -q)" = "" ]
  [ -z "$(ls -d /opt/remnawave /opt/remnawave-admin /etc/app-backup /var/backups/app-backup /var/log/app-backup /root/app-backup.sh /usr/local/sbin/app-backup /usr/local/sbin/app-backup.old /root/rehearsal /root/.docker/config.json 2> /dev/null || true)" ]
  if grep nexuslink /etc/hosts; then return 1; fi
}

NOT_WIPED="STOP: NOT WIPED, the script still runs here. Leave its menu; if its window is gone, type reboot and log in again after a minute. Then paste this block again"
still_running() { # <block that wipes>: while the menu is open, and while only a child of an ended script still holds the lock, it removes nothing
  local before
  before=$(docker_lists; ls /opt /root)
  menu "Choose: " "TYPE 0 after bash /root/blocks/$1.sh < /dev/null > $STATE/busy 2>&1"
  [ "$(cat "$STATE/busy")" = "$NOT_WIPED" ]
  flock /run/app-backup.lock sleep 77 &
  sleep 1
  kill -9 $! # only "sleep" is left
  block "$1"
  pkill -f '^sleep 77$'
  [ "$(cat "$SCREEN")" = "$NOT_WIPED" ]
  diff <(echo "$before") <(docker_lists; ls /opt /root)
  flock -w 10 /run/app-backup.lock true
}

rented() { # a server that has passed block 2a, with an English menu. Our registry stands for the one on the internet
  block_menu 2a menu "Paste the Raw address" "https://panel.demo.test/raw?token=made-up" "Выбери: " 0
  screen_has "CUT OFF: the copy has no way out"
  screen_has "NO VENDOR: his address leads nowhere, empty images stand in for his"
  screen_has "SCRIPT OK"
  screen_lacks "token=made-up"
  [ "$(docker network inspect -f '{{.Internal}}' remnawave-network)" = true ]
  english
  start_registry
}

P7() { # the rehearsal of the instruction, block by block, in the cut-off network
  local network ids name bad
  make_registry
  start_https
  make_blocks
  cp "$SCRIPT" "$STATE/raw.sh"
  echo 'connect-to = "panel.demo.test:443:127.0.0.1:9443"' > /root/.curlrc # the block takes only addresses without a port, like those of GitHub
  mkdir -p /opt/rw-backup-restore
  touch /root/RENTED-SERVER
  for name in 0 1a e2; do block "$name"; grep -qx "STOP: this is not the panel server" "$SCREEN"; done
  for name in 2a 2d 2e; do block "$name"; grep -qx "STOP: this is not the rented server" "$SCREEN"; done
  rm -r /opt/rw-backup-restore
  block 2e
  empty_server

  # no menu without a cut-off network
  docker network create --subnet 172.18.0.0/16 --gateway 172.18.0.1 --label com.docker.compose.network=remnawave-network remnawave-network
  block 2a
  grep -qx "STOP: something is left here from before: paste block 2e, then this block again" "$SCREEN"
  docker network rm remnawave-network
  mkdir /opt/caddy
  block 2a
  grep -q "^STOP: something is left here from before" "$SCREEN"
  rmdir /opt/caddy
  faulty way-out block 2a
  grep -qxF "STOP: not proven that the way out is closed (open open)" "$SCREEN"
  faulty no-run block 2a
  grep -qxF "STOP: not proven that the way out is closed ( )" "$SCREEN"
  systemctl stop docker.socket docker
  block 2a
  grep -qx "STOP: Docker does not answer" "$SCREEN"
  block 2e
  [ "$(tail -n 1 "$SCREEN")" = "STOP: NOT WIPED, or Docker does not answer. Wait a minute, then paste this block again" ]
  systemctl start docker
  wait_for docker info
  echo "# another script" >> "$STATE/raw.sh"
  block_menu 2a menu "Paste the Raw address" "https://panel.demo.test/raw?token=made-up"
  screen_has "NOT LOADED."
  screen_lacks "SCRIPT OK"
  [ ! -e /root/app-backup.sh ]
  sed -i '$d' "$STATE/raw.sh"

  rented
  network=$(network_id)
  # block 2a has made the network, and still the rehearsal shows that a backup does not bring it along
  bad=$(without_network)
  sleep 2 # our "S3" remembers its last listing for one second
  block_menu 2a restore_panel "Start Remnawave panel now?" "" "Choose: " 2 BACKUP "$bad" "stays invisible" "$(cat "$STATE/key.txt")"
  screen_has "CUT OFF: the copy has no way out"
  screen_has "OK Remnawave panel: in place, not started, 2 tables"
  screen_has "  remnawave-network: $NOT_THERE $PAGE"
  screen_has "FAILED Subscription Page, step: "
  screen_has "All removed. Restore can be repeated."
  rm "$FOLDER/$bad"
  sleep 2
  block_menu 2a restore_sub "Start Subscription Page now?" ""
  screen_has "CUT OFF: the copy has no way out"
  screen_has "OK Subscription Page: in place, not started"
  screen_lacks "talks to another app"
  block 1b # = 2c
  diff <(grep -E '^(files|image) ' "$STATE/1b") <(grep -E '^(files|image) ' "$SCREEN")
  screen_has "database stopped, not asked"
  screen_has "remnawave created"
  [ "$(network_id)" = "$network" ]
  systemctl restart docker
  wait_for docker info
  sleep 3
  [ "$(docker container inspect -f '{{.State.StartedAt}}' remnawave remnawave-redis remnawave-subscription-page | sort -u)" = "$NEVER" ]
  ids=$(docker container ls -aq --no-trunc --filter name=remnawave | sort)
  block 2d
  [ "$(tail -n 1 "$SCREEN")" = "REHEARSAL OK" ]
  grep -qx "Connected to Remnawave v3.1.0, 3 nodes, 200 users" "$SCREEN"
  [ "$(grep -c ': running healthy$' "$SCREEN")" = 4 ]
  [ "$(docker container ls -q --no-trunc --filter name=remnawave | sort)" = "$ids" ]
  no_way_out remnawave
  systemctl restart docker
  wait_for healthy remnawave-subscription-page
  [ "$(network_id)" = "$network" ]
  no_way_out remnawave
  block 2e
  empty_server

  # "start" typed by mistake, and the printed start line
  rented
  network=$(network_id)
  block_menu 2a restore_panel "Start Remnawave panel now?" start "Choose: " 2 BACKUP "$(cat "$STATE/sub")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Subscription Page now?" ""
  screen_has "OK Remnawave panel: in place and started, 2 tables"
  no_way_out remnawave
  bash -c "$(grep -o "cd $PAGE && docker compose up -d" "$SCREEN")"
  wait_for healthy remnawave-subscription-page
  no_way_out remnawave-subscription-page
  (cd /opt/remnawave && docker compose down && docker compose up -d)
  no_way_out remnawave
  [ "$(network_id)" = "$network" ]
  block e1
  grep -qx "COPY REMOVED, now the block for the panel server" "$SCREEN"
  if docker container ls -a --format '{{.Names}}' | grep -x remnawave; then return 1; fi
  still_running 2e
  install -m 755 "$SCRIPT" /usr/local/sbin/app-backup # where the script lives from version 1.0 on
  install -m 755 "$SCRIPT" /usr/local/sbin/app-backup.old
  block 2e
  empty_server
  rm /root/RENTED-SERVER /root/.curlrc
  install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"
}

N4() { # the two blocks of the bot trial that no other test runs: put the script of piece 2a back, wipe the rented server
  local new old=/root/app-backup-old.sh nothing="NO COPY OF THE 2a SCRIPT HERE, nothing was changed"
  make_blocks
  new=$(sha256sum < "$SCRIPT")
  old_version f48a085 > "$old"
  block bot-r1
  [ "$(cat "$SCREEN")" = "STOP: this is not bot-1" ]
  mkdir /etc/sys-backup
  rm "$old"
  block bot-r1
  [ "$(cat "$SCREEN")" = "$nothing" ]
  old_version d6b348e > "$old" # an even older one
  block bot-r1
  [ "$(cat "$SCREEN")" = "$nothing" ]
  [ -s "$old" ]
  [ "$(sha256sum < "$SCRIPT")" = "$new" ]
  old_version f48a085 > "$old"
  block bot-r1
  [ "$(cat "$SCREEN")" = "OLD SCRIPT IS BACK" ]
  [ ! -e "$old" ]
  [ "$(sha256sum < "$SCRIPT" | cut -d' ' -f1)" = e177a0c1b9454a19a6c4ee60533cf407a833d70b8f8a1126fa05a0f6cff51479 ]
  install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"

  # something of a restore is there: a container, a volume, folders, settings
  wipe
  mkdir -p /opt/remnawave-bedolaga-telegram-bot /opt/bedolaga-cabinet "$STORE" "$LOGS"
  echo "00:00:00  made-up" > "$LOGS/2026-10-01_10-00-00.log"
  echo client > /opt/remnawave-bedolaga-telegram-bot/file
  echo list > /root/app-backup-list.txt.test
  docker run -d --name left -v left_data:/data busybox:1.37 sleep 1000
  touch /root/RENTED-SERVER
  block bot-2e # with the mark of bot-1
  [ "$(cat "$SCREEN")" = "STOP: this is not the rented server" ]
  rmdir /etc/sys-backup
  still_running bot-2e
  rm /root/RENTED-SERVER
  block bot-2e
  [ "$(cat "$SCREEN")" = "STOP: this is not the rented server" ]
  [ "$(docker container inspect -f '{{.State.Running}}' left) $(cat /opt/remnawave-bedolaga-telegram-bot/file)" = "true client" ]
  touch /root/RENTED-SERVER
  block bot-2e
  [ "$(tail -n 1 "$SCREEN")" = "WIPED: no containers, no volumes, no folders of the copy" ]
  [ -z "$(docker container ls -aq; docker volume ls -q; docker image ls -q)" ]
  [ -z "$(find /opt/remnawave-bedolaga-telegram-bot /opt/bedolaga-cabinet /etc/app-backup "$STORE" "$LOGS" /root/app-backup-list.txt.test 2> /dev/null || true)" ]
  [ -s "$SCRIPT" ] # the script itself stays
  rm /root/RENTED-SERVER
}

# ---------- run all, write the summary ----------

rm -rf /tmp/app-backup-test /root/app-backup-test
mkdir -p "$OUT"
mkdir -m 700 "$STATE"
install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"
echo "127.0.0.1 raw.githubusercontent.com" >> /etc/hosts # nothing answers there: the look for a new version does not depend on the real GitHub. See U1
mkdir -p /etc/systemd/system/docker.service.d # these tests restart Docker more often than systemd allows by default
printf '[Unit]\nStartLimitIntervalSec=0\n' > /etc/systemd/system/docker.service.d/tests.conf
systemctl daemon-reload
setfacl -b -k /opt # some of GitHub's machines give every new file in /opt the rights 666 or 777, a server does not
{ stat -c '%n: %A' /opt; echo "umask $(umask), $(git --version)"; } >> "$OUT/summary.txt"
ln -sf /usr/share/zoneinfo/Europe/Amsterdam /etc/localtime # a clock that is not UTC, like on a server
# The groups run at the same time, each on a machine of its own. Every one begins with B0 and B1: they make the keys, the tools and the first backups.
# "code" comes from G1, "panel" and "sub" from P1, the admin panel of V2 from V1. P7, N4 and V3 empty Docker, so they are the last ones.
# tests/report.sh reads these lines. A test that is in no group turns the result red
declare -A GROUP_TESTS=(
  [a]="B0 B1 B2 B3 B4 B5 B6 B7 B8 B9 M1 N1 N2 N3 N6 N7"
  [b]="B0 B1 G1 G2 G3 G4 G5 G6 L1 F1 F2 T1 T2 T3 T8 T9 T4 T6 T7 T5"
  [c]="B0 B1 G1 P1 P2 P3 P4 P5 P6 R1 R2 R3 R4"
  [d]="B0 B1 G1 P1 P9 P10 P11 V1 V2 V3"
  [e]="B0 B1 G1 P1 M2 N5 W1 W2 W3 W4 W5 W6 W7 U1 U2 U3 P7 N4"
)
failed=0
for test in ${TESTS:-${GROUP_TESTS[$GROUP]}}; do
  echo "::group::$test"
  SECONDS=0
  set +e
  (
    set -eE
    trap 'echo "TEST: line $LINENO failed: $BASH_COMMAND"' ERR
    "$test"
    log_is_clean
  ) > "$OUT/$test.log" 2>&1
  code=$?
  set -e
  no_window >> "$OUT/$test.log" 2>&1 || code=1 # a window that a failed test has left holds the lock
  cat "$OUT/$test.log"
  echo "::endgroup::"
  if [ "$code" = 0 ]; then
    echo "$test OK ${SECONDS}s" | tee -a "$OUT/summary.txt"
  else
    failed=1
    echo "$test FAILED ${SECONDS}s" | tee -a "$OUT/summary.txt"
    { echo "--- last lines of $test"; tail -n 45 "$OUT/$test.log" | cut -c1-300; echo "--- the newest log of the script"
      tail -n 25 "$(full_part)" | cut -c1-300; } >> "$OUT/details.txt" 2>&1 || true
    if [ "$test" = B0 ]; then echo "The other tests need what B0 makes: not run" | tee -a "$OUT/summary.txt"; break; fi
  fi
done
install -m 700 "$HERE/../app-backup.sh" "$SCRIPT" # P7, N4 and V3 put others there
{ sha256sum "$SCRIPT"; docker version -f 'docker {{.Server.Version}}'; docker compose version; docker info -f 'image store: {{.Driver}}'; } >> "$OUT/summary.txt"
exit "$failed"
