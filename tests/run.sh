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

# ---------- helpers ----------

menu() { # <wait for this text> <type this> ...
  local rc=0
  expect "$HERE/menu.exp" "$SCRIPT" "$@" > "$SCREEN.raw" 2>&1 || rc=$?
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

restore() { # <file> <key file> [<wait for> <type> ...]: menu 2; asks for the settings first on a new server
  local first=()
  grep -q '^S3_URL=h' /etc/app-backup/settings.conf || first=("${SETTINGS[@]}" "Public age key" "$(cat "$STATE/public")")
  menu "Choose: " 2 "${first[@]}" "Number: " "$(number_of "$1")" "stays invisible" "$(cat "$2")" "${@:3}" "Choose: " 0
}

restore_both() { # <answer for demo> <answer for web>: one after the other in one menu, the key is asked each time
  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" "$1" \
    "Choose: " 2 "Number: " "$(number_of "$(cat "$STATE/web")")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Caddy web server now?" "$2"
  screen_has "OK demo: in place"
  screen_has "OK Caddy web server: in place"
}

title() { case $1 in admin) echo "Remnawave Admin Pro" ;; web) echo "Caddy web server" ;; panel) echo "Remnawave panel" ;; sub) echo "Subscription page" ;; bot) echo "Bedolaga bot" ;; *) echo "$1" ;; esac; }
label() { case $1 in admin) echo admin-remnawave ;; web) echo web-caddy ;; panel) echo panel-remnawave ;; sub) echo subscription-page ;; bot) echo bot-bedolaga ;; *) echo "$1" ;; esac; }

in_s3() { # lines "<date>_<time> <server> <app> <file>", newest first like the restore list: names of today and the old ones, server-app-date-time
  find "$FOLDER" -name '*.age' -printf '%f\n' | sed -nE -e 's/^([a-z0-9_-]+)_([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})_([^_]+)\.tar\.gz\.age$/\2 \3 \1 &/p' \
    -e 's/^([A-Za-z0-9-]+)-([a-z0-9_]+)-([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})\.tar\.gz\.age$/\3-\4-\5_\6-\7-\8 \1 \2 &/p' | sort -r
}
path_of() { find "$FOLDER" -name "$1" | grep .; } # <file>: in the folder of its app, or without a folder like the files of earlier versions
by_time() { in_s3 | cut -d' ' -f4; }
number_of() { by_time | grep -nxF -- "$1" | cut -d: -f1; }                                       # <file>: in the restore list
newest() { in_s3 | awk -v app="$1" -v label="$(label "$1")" '($3 == app || $3 == label) && !n++ { print $4 }' | grep .; } # <app>
minute_of() { in_s3 | awk -v file="$1" '$4 == file { print substr($1, 1, 10), substr($1, 12, 2) ":" substr($1, 15, 2) }' | grep .; } # <file>: its time as on the screen
app_number() { sed -nE 's/^\[([a-z0-9_]+)\]$/\1/p' /etc/app-backup/apps.conf | grep -nx "$1" | cut -d: -f1; } # <app>: at the question what to save

counted() { # <app> <file>: the page takes this file for the newest backup of the app, and the restore list shows it
  menu "Choose: " 2 "Number: " 0 "Choose: " 0
  grep -qE "^  $(title "$1") +$(minute_of "$2") UTC   [0-9.]+ [KM]?i?B$" "$SCREEN"
  grep -qE "^ +$(number_of "$2")  $(title "$1") +$(minute_of "$2") +[0-9.]+ [KM]?i?B  [A-Za-z0-9-]+$" "$SCREEN"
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

wipe() { # like a new server: apps, settings and local copies are gone, S3 stays
  docker container ls -aq --filter name=demo_ --filter name=code_ --filter name=remnawave | xargs -r docker container rm -f -v
  docker volume ls -q | { grep -E '^(demo_|web_|bot_|remnawave-db-data$|remnawave-admin_)' || true; } | xargs -r docker volume rm
  docker volume prune -f # those without a name: "rm -v" leaves them if Compose has made the container anew in the meantime
  docker network ls -q --filter name=demo_net --filter name=code-a_default --filter name=remnawave --filter name=mix_default |
    xargs -r docker network rm
  rm -rf /opt/demo /opt/demo-files /opt/web /opt/code-* /opt/m1 /opt/mix /opt/n-* /opt/caddy /opt/remnawave /opt/remnawave-admin /opt/bedolaga-cabinet /etc/app-backup /var/backups/app-backup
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

no_plain_files() { # the script leaves only encrypted files, its error text, its last step and code that everybody can get, see G6
  [ -z "$(find "$STORE" -mindepth 1 -name 'code%*' -prune -o ! -name '*.tar.gz.age' ! -name last-error.log ! -name .result -print)" ]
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
  screen_has "  S3    not set up, choose 3"
  grep -qx app-backup "$SCREEN" # the heading, without the name of the server
  screen_has "The list of apps is empty: /etc/app-backup/apps.conf" # apps that it knows: see L1
  rclone version | grep -x 'rclone v1.76.0' > /dev/null # "grep -q" stops reading at once, and rclone would fail while it still writes
  start_s3
  age-keygen -o "$STATE/key.txt"
  age-keygen -o "$STATE/other.txt"
  age-keygen -y "$STATE/key.txt" > "$STATE/public"

  cp -r "$HERE/demo" /opt/demo
  printf 'DB_USER=demo_user\nDB_PASSWORD=made-up\nDB_NAME=demo_base\n' > /opt/demo/.env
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
    "S3 access key" test-key "S3 secret key" test-secret "Public age key" "" "S3 address" CTRL-C || true
  screen_has "NOT saved, please correct: bucket. Ctrl-C = stop."
  screen_lacks "S3 did not answer"
  screen_lacks "The newest backups in S3"
  screen_lacks "TEST:"
  [ "$(grep -c "^\(S3_[A-Z]*\|AGE_KEY\)=''$" /etc/app-backup/settings.conf)" = 7 ] # nothing was added

  menu "Choose: " 3 "Choose: " 1 "${SETTINGS[@]}" "Public age key" age1wrong "S3 address" "" "S3 region" "" "S3 bucket" "" \
    "Folder in" "" "S3 access key" "" "S3 secret key" "" "Public age key" "$(cat "$STATE/public")" "Choose: " 0
  screen_has "NOT saved, please correct: public age key"
  screen_has "Saved. Wrote and read a file in test-bucket/backups"
  [ -s "$FOLDER/app-backup-test.txt" ]
  screen_lacks test-secret

  # the PRIVATE key at the question for the public one, alone and as the whole key file: it is refused and forgotten.
  # Looks at the raw output, with everything the terminal has shown. The key from before stays
  secret=$(grep AGE-SECRET-KEY "$STATE/key.txt")
  same=("S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" "" "S3 access key" "" "S3 secret key" "")
  sed -i /^AGE_KEY=/d /etc/app-backup/settings.conf
  menu "Choose: " 3 "Choose: " 1 "S3 address" "" "S3 region" $'test-region\nspill-1\nspill-2' "${same[@]:4}" "Public age key" "$secret" \
    "${same[@]}" "Public age key" "$(cat "$STATE/key.txt")" \
    "${same[@]}" "Public age key" "$(cat "$STATE/public")" "Choose: " 3 "Choose: " 1 \
    "${same[@]}" "Public age key" "$secret" "${same[@]}" "Public age key" "" "Choose: " 0
  [ "$(grep -cxF "NOT saved, please correct: public age key. Ctrl-C = stop." "$SCREEN")" = 3 ]
  [ "$(grep -cF "needed for backups) []:" "$SCREEN")" = 3 ]
  [ "$(grep -cF "needed for backups) [saved]:" "$SCREEN")" = 2 ]
  [ "$(grep -cF "S3 address (https://...) [http://127.0.0.1:9000]:" "$SCREEN")" = 5 ] # no line of the key file has become an answer
  [ "$(grep -cF "S3 region [test-region]:" "$SCREEN")" = 5 ]
  [ "$(grep -cF "S3 bucket [test-bucket]:" "$SCREEN")" = 5 ] # nor the lines after the region
  [ "$(shown "$secret")" = 0 ]
  grep -qxF "AGE_KEY=$(cat "$STATE/public")" /etc/app-backup/settings.conf
  if grep -rlF -- "${secret:0:20}" /etc/app-backup "$STORE"; then return 1; fi

  # the same look at the version before finds it twice, so it would notice. Not into the log: B4 looks for the key there
  as_root -C "$HERE/.." show f48a085:app-backup.sh > /root/old.sh
  SCRIPT=/root/old.sh menu "Choose: " 3 "Choose: " 1 "${same[@]}" "Public age key" "$secret" "${same[@]}" "Public age key" CTRL-C > /dev/null || true
  [ "$(shown "$secret")" = 2 ]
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
  no_plain_files
  local_copies=$(find "$STORE" -name 'demo_*.tar.gz.age')
  [ "$(wc -l <<< "$local_copies")" = 1 ]
  age -d -i "$STATE/key.txt" "$local_copies" | tar -tz > /dev/null
  [ "$(by_time)" = "$uploaded" ]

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
  if grep -rlF -- "$secret" /etc/app-backup "$STORE" /opt/demo /opt/demo-files "$OUT"; then return 1; fi

  # a second try in the same menu, and one after a wrong paste: the hidden question comes again each time,
  # so a pasted key never meets a visible prompt
  wipe
  restore "$good" "$STATE/key.txt" "start only the database" CTRL-C \
    "Choose: " 2 "Number: " "$(number_of "$good")" "stays invisible" "AGE-SECRET-KEY-1TOO-SHORT" \
    "stays invisible" "$secret" "Start demo now?" ""
  screen_has "This is not a private age key."
  screen_lacks TOO-SHORT
  screen_has "FAILED demo, step: start only the database"
  screen_has "OK demo: in place, not started"
  screen_lacks "${secret:0:30}"

  # the end of input at the hidden question ends the script, and the keyboard is visible again
  printf 'bash %s; echo "exit $?"; stty -a | grep -ow -- "-*echo"\n' "$SCRIPT" > /root/then.sh
  SCRIPT=/root/then.sh menu "Choose: " 2 "Number: " "$(number_of "$good")" "stays invisible" "EOF "
  [ "$(tail -n 2 "$SCREEN" | xargs)" = "exit 1 echo" ]
  # a keyboard that is gone, without the signal that usually ends the script: it does not ask forever
  printf 'trap "" HUP\nexec bash %s\n' "$SCRIPT" > /root/nohup.sh
  SCRIPT=/root/nohup.sh menu "Choose: " 2 "Number: " "$(number_of "$good")" "stays invisible" HANGUP
  nobody_left
}

B5() { # the load fails after rows are in; nothing stays, no row on the screen, the next restore works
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
  sql "set demo.allowed = 'yes'; insert into zz_notes values (1, 'secret-note-4711')"
  sleep 1 # another second = another file name
  run_backup demo
  [ "$CODE" = 0 ]
  bad_row=$(newest demo)
  [ "$bad_role" != "$bad_row" ]

  wipe
  restore "$bad_role" "$STATE/key.txt"
  screen_has "FAILED demo, step: load the database, exit code 1"
  screen_has "All removed. Restore can be repeated."
  grep -q 'role "extra_role" does not exist' "$STORE/last-error.log"
  nothing_of_demo

  restore "$bad_row" "$STATE/key.txt"
  screen_has "FAILED demo, step: load the database, exit code 1"
  screen_lacks secret-note
  screen_lacks zz_notes
  menu "Choose: " 0
  grep -q secret-note-4711 "$STORE/last-error.log" # a text that must stay on the server, still there after a new start
  [ "$(stat -c '%u %a' "$STORE/last-error.log")" = "0 600" ]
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
  local bad_web before
  wipe
  restore_both start start
  # web gets a second container whose name is already taken by demo: created halfway, then an error
  sed -i 's/^services:$/&\n  extra:\n    image: redis:7.4.7-alpine@sha256:02f2cc4882f8bf87c79a220ac958f58c700bdec0dfb9b9ea61b62fb0e8f1bfcf\n    container_name: demo_redis/' /opt/web/docker-compose.yml
  run_backup web
  [ "$CODE" = 0 ]
  bad_web=$(newest web)

  wipe
  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "start only the database" CTRL-C
  screen_has "All removed. Restore can be repeated."
  screen_has "FAILED demo, step: start only the database"
  nothing_of_demo

  menu "Choose: " 2 "Number: " "$(number_of "$(cat "$STATE/demo")")" "stays invisible" "$(cat "$STATE/key.txt")" \
    "build and create the containers" HANGUP
  sleep 1
  flock -w 120 /run/app-backup.lock true # the script still cleans up without its terminal
  nothing_of_demo

  # a foreign container sits in the network of demo: the network cannot be removed, and the script must say so
  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "fill the volumes" \
    "CTRL-C after docker run -d --name guest --network demo_net redis:7-alpine"
  screen_has "NOT all could be removed. Reinstall this server before the next try."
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
  SCRIPT=/root/short.sh restore "$(cat "$STATE/demo")" "$STATE/key.txt" "start only the database" "CTRL-C after systemctl kill -s STOP docker.service"
  systemctl kill -s CONT docker.service
  screen_has "NOT all could be removed. Reinstall this server before the next try."
  screen_lacks "All removed."
  wait_for docker info
  sleep 5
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
  menu "Choose: " 3 "Choose: " 1 "${SETTINGS[@]}" "Public age key" "$(cat "$STATE/public")" "Choose: " 1 "(Enter = all): " "$(app_number code)" "Choose: " 0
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
    if grep -rF made-up-token "$SCREEN" "$STORE/last-error.log" "$STORE/.result" /etc/app-backup; then return 1; fi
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
    if grep -F made-up-token "$SCREEN" "$STORE/last-error.log"; then return 1; fi
    file=$(newest code) # its notes: one folder from Git, no trace of the address
    age -d -i "$STATE/key.txt" "$(path_of "$file")" | tar -xz -C "$STATE" app-backup
    [ "$(cut -d' ' -f1 "$STATE/app-backup/code.txt")" = /opt/code-a ]
    if grep -rF made-up-token "$STATE/app-backup"; then return 1; fi
    rm -r "$STATE/app-backup"

    new_server "/opt/code-b = $address"
    restore_code "$(cat "$STATE/code")"
    screen_has "cannot be downloaded from (the address contains a login or a token)."
    nothing_of_code
    if grep -F made-up-token "$SCREEN" "$STORE/last-error.log"; then return 1; fi
  done
}

G5() { # a backup made by the first version of the script, which stored everything
  local file
  as_root -C "$HERE/.." show d6b348e:app-backup.sh > /root/old.sh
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
  grep -qx "code, backup $(minute_of "$file") UTC:" "$SCREEN" # an old name too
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
  as_root -C "$HERE/.." show f48a085:app-backup.sh > /root/old.sh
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
  grep -F 'not our ref' "$STORE/last-error.log"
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
  restore_code "$second" "Start code now?" ""
  screen_has "OK code: in place, not started"
  code_is_back
  [ "$(find "$COPY_A" -type f -exec sha256sum {} + | sort)" = "$before" ]

  # the restore list shows the newest 30 files: the many of this test would push those of the next tests out
  while read -r file; do rm "$(path_of "$file")"; done < <(by_time | grep -vxF -f "$STATE/in-s3")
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
  "Ключ доступа S3" test-key "Секретный ключ S3" test-secret "Открытый ключ age")
UNCHANGED=("Адрес S3" "" "Регион S3" "" "Бакет S3" "" "Папка в бакете" "" "Ключ доступа S3" "" "Секретный ключ S3" "" "Открытый ключ age")

M1() { # a new server without any settings: Russian, status, language, a dead and a read-only S3, a wrong key
  local start file
  wipe
  rm -rf /etc/app-backup /usr/local/bin/rclone
  menu "Выбери: " 0
  screen_has "OK Нужные программы: установлено"
  screen_has "  S3    не настроен, пункт 3"
  screen_has "  Ключ  не задан: восстановить можно, делать копии нельзя"
  screen_has "  1  Сделать копию"
  [ ! -e /etc/app-backup/settings.conf ]

  menu "Выбери: " 3 "Выбери: " 2 "Choose: " 0
  menu "Choose: " 0
  screen_has "  1  Back up now"
  menu "Choose: " 3 "Choose: " 2 "Выбери: " 0
  menu "Выбери: " 0
  screen_has "  1  Сделать копию"

  mkdir /opt/m1
  echo "made-up" > /opt/m1/file
  printf '[m1]\ncopy = /opt/m1\n' > /etc/app-backup/apps.conf
  menu "Выбери: " 3 "Выбери: " 1 "${RUSSIAN[@]}" "" "Выбери: " 1 "Выбери: " 0
  screen_has "Сохранено. Записал и прочитал файл в test-bucket/backups"
  screen_has "  S3    test-bucket/backups   отвечает"
  screen_has "  Ключ  не задан: восстановить можно, делать копии нельзя"
  grep -qxE '  m1 +с этого сервера копии ещё нет' "$SCREEN"
  screen_has "Сначала заполни настройки: S3 и открытый ключ age."
  screen_lacks "OK m1"

  menu "Выбери: " 3 "Выбери: " 1 "${UNCHANGED[@]}" "$(cat "$STATE/public")" "Выбери: " 1 "(Enter = всё): " "" "Выбери: " 0
  grep -qE '^OK m1: [0-9.]+ [KM]?i?B, [0-9]+ (с|мин)$' "$SCREEN"
  grep -qE '^  m1 +20[0-9]{2}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} UTC   [0-9.]+ [KM]?i?B$' "$SCREEN"
  grep -qE '^  Ключ  age1.{4}\.\.\..{4}$' "$SCREEN"
  file=$(newest m1)

  pkill -f 'rclone serve s3'
  start=$SECONDS
  menu "Выбери: " 0
  [ $((SECONDS - start)) -lt 30 ]
  screen_has "test-bucket/backups   НЕ отвечает."
  grep -qxE '  m1 +неизвестно без S3' "$SCREEN"
  menu "Выбери: " 2 "Выбери: " 0
  screen_has "S3 не ответил. Проверь настройки."

  start_s3 --read-only # the test file of the last time is still there and must not count
  [ -s "$FOLDER/app-backup-test.txt" ]
  menu "Выбери: " 3 "Выбери: " 1 "${UNCHANGED[@]}" "" "Выбери: " 0
  screen_has "Сохранено. S3 отвечает, но записать файл и прочитать его НЕ вышло"
  screen_lacks "Записал и прочитал"
  pkill -f 'rclone serve s3'
  sleep 1
  start_s3

  rm -rf /opt/m1
  menu "Выбери: " 2 "Номер: " "$(number_of "$file")" "На экране его не видно" "$(cat "$STATE/other.txt")" \
    "Выбери: " 2 "Номер: " "$(number_of "$file")" "На экране его не видно" "$(cat "$STATE/key.txt")" "Выбери: " 0
  screen_has "Последние копии в S3 (время UTC):"
  grep -qE '^ +[0-9]+  m1 +20[0-9-]{8} [0-9:]{5} +[0-9.]+ [KM]?i?B  [A-Za-z0-9-]+$' "$SCREEN"
  screen_has "ОШИБКА m1, шаг: расшифровываю и проверяю файл, код 1"
  screen_has "OK m1: на месте, не запущено"
  [ "$(cat /opt/m1/file)" = made-up ]
  screen_lacks "$(grep AGE-SECRET-KEY "$STATE/key.txt")"
}

nobody_left() { # no process of the script, and its lock is free
  sleep 1
  if pgrep -af "bash $SCRIPT"; then return 1; fi
  flock -n /run/app-backup.lock true
}

M2() { # a build of more than a minute: the minutes and its last line are shown, nothing disturbs the question
  local slow
  wipe
  restore "$(cat "$STATE/demo")" "$STATE/key.txt" "Start demo now?" start
  sed -i 's/^FROM .*/&\nRUN echo slow \&\& sleep 65/' /opt/demo/Dockerfile
  run_backup demo
  [ "$CODE" = 0 ]
  slow=$(newest demo)
  wipe
  docker builder prune -af

  # interrupted while the minutes are on the screen
  restore "$slow" "$STATE/key.txt" "build and create the containers: 1" CTRL-C
  screen_has "All removed. Restore can be repeated."
  screen_has "FAILED demo, step: build and create the containers, exit code 130"
  nothing_of_demo
  nobody_left
  menu "Choose: " 2 "Number: " "$(number_of "$slow")" "stays invisible" "$(cat "$STATE/key.txt")" \
    "build and create the containers: 1" HANGUP
  sleep 1
  flock -w 120 /run/app-backup.lock true
  nothing_of_demo
  nobody_left

  restore "$slow" "$STATE/key.txt" "Start demo now?" "WAIT 12"
  grep -qE '^  build and create the containers: [1-5][0-9] s, #[0-9]+ ' "$SCREEN"
  grep -qE '^  build and create the containers: 1 min, #[0-9]+ ' "$SCREEN"
  # the wait for the database starts a count of its own inside the script; the whole duration must not suffer from it
  screen_has "OK demo: in place, not started, 1 tables, 1 min"
  if sed '1,/Start demo now?/d' "$SCREEN" | grep -E ': [0-9]+ (s|min)'; then return 1; fi
  # only the build shows a line of the log
  if grep -E ': [0-9]+ (s|min), ' "$SCREEN" | grep -v 'build and create the containers'; then return 1; fi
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
  printf 'POSTGRES_USER=made_user\nPOSTGRES_PASSWORD=made-up\nPOSTGRES_DB=made_base\nTOKEN=%s\n' "$TOKEN" > /opt/remnawave/.env
  echo 'DATABASE_URL="postgresql://made_user:made-up@remnawave-db:5432/made_base"' >> /opt/remnawave/.env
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

only_these() { # <file> ...: the menu shows the newest 30 backups, so the files of finished tests go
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
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=panel.demo.test -addext subjectAltName=DNS:panel.demo.test \
      -keyout "$STATE/panel.key" -out "$STATE/panel.pem"
    cp "$STATE/panel.pem" /usr/local/share/ca-certificates/panel-demo-test.crt
    update-ca-certificates
    echo "127.0.0.1 panel.demo.test" >> /etc/hosts
  fi
  pkill -f 'service.py panel 9443' || true
  TOKEN=$TOKEN VERSION=3.1.0 RAW=$STATE/raw.sh setsid python3 -u "$HERE/service/service.py" panel 9443 "$STATE/panel.pem" "$STATE/panel.key" >> "$OUT/https.log" 2>&1 &
  wait_for curl -fsS https://panel.demo.test:9443/
}
accepted() { grep -cx '/api 200' "$OUT/https.log" || true; } # requests of the page with the right token
one_more() { [ "$(accepted)" -gt "$1" ]; }

make_blocks() { # the blocks of the operator's instruction, word for word, with the checksum of this script
  local file
  mkdir -p /root/blocks
  for file in "$HERE/blocks/"*.sh; do sed "s/<SHA256>/$(sha256sum "$SCRIPT" | cut -d' ' -f1)/" "$file" > "/root/blocks/${file##*/}"; done
}
block() { # <name>: runs it without a keyboard, so a menu that should not open cannot wait for anything
  bash "/root/blocks/$1.sh" < /dev/null > "$SCREEN" 2>&1 || true
  cat "$SCREEN"
}
block_menu() { SCRIPT=/root/blocks/$1.sh "${@:2}"; } # <name> <menu or restore> ...: a block that opens the menu

back_up() { # <app, or nothing for all>: in the menu, with the settings if they are missing
  local first=()
  grep -q '^S3_URL=h' /etc/app-backup/settings.conf || first=("Choose: " 3 "Choose: " 1 "${SETTINGS[@]}" "Public age key" "$(cat "$STATE/public")")
  if [ -n "$1" ] && [ ! -e /etc/app-backup/apps.conf ]; then menu "Choose: " 0; fi # the first start writes the list
  menu "${first[@]}" "Choose: " 1 "(Enter = all): " "${1:+$(app_number "$1")}" "Choose: " 0
}

restore_panel() { restore "$(cat "$STATE/panel")" "$STATE/key.txt" "$@"; } # [<wait for> <type> ...]
restore_sub() { restore "$(cat "$STATE/sub")" "$STATE/key.txt" "$@"; }

apps_in_list() { grep -o '^\[.*\]$' /etc/app-backup/apps.conf | xargs; }
seen() { sed -n 's/^APPS_SEEN=//p' /etc/app-backup/settings.conf | tr -d "\\\\'"; }
take_off() { sed -i "/^\[$1\]/,/^\$/d" /etc/app-backup/apps.conf; } # <app>: as the operator does it, with an editor

L1() { # the list: at every start the known apps that Docker has here get into it, each one only once
  local list=/etc/app-backup/apps.conf web=/opt/m1/web bot=/opt/m1/bot before file start
  only_these "$(cat "$STATE/demo")" "$(cat "$STATE/web")" "$(cat "$STATE/code")"
  make_panel
  systemctl stop docker.socket docker
  menu "Choose: " 0 # the very first start, and Docker does not answer
  systemctl start docker
  wait_for registry_answers
  screen_has "The list of apps is empty"
  screen_has "  1  Back up now"
  if grep -v '^#' "$list"; then return 1; fi
  menu "Choose: " 0
  grep -v '^#' "$list" | diff - <(printf '\n[panel]\ncopy = %s\nstart = %s\ndb = remnawave-db\n\n[sub]\ncopy = %s\nstart = %s\nask = %s/.env REMNAWAVE_PANEL_URL\n' \
    /opt/remnawave /opt/remnawave "$PAGE" "$PAGE" "$PAGE")
  grep -qxE '  Remnawave panel +unknown without S3' "$SCREEN"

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
  menu "Choose: " 3 "Choose: " 2 "Выбери: " 3 "Выбери: " 2 "Choose: " 0
  cp "$list" "$STATE/apps-before"
  systemctl kill -s STOP docker.service
  start=$SECONDS
  menu "Choose: " 1 "(Enter = all): " 0 "Choose: " 0
  start=$((SECONDS - start))
  systemctl kill -s CONT docker.service
  [ "$start" -lt 60 ]
  grep -qx "  2  Subscription page" "$SCREEN"
  menu "Choose: " 0
  [ "$(apps_in_list)" = "[panel] [sub]" ]
  diff "$STATE/apps-before" "$list"
  [ "$(seen)" = "panel sub web" ]
  rm "$list" # a new list
  menu "Choose: " 0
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
  restore "$file" "$STATE/key.txt" "Start Caddy web server now?" "" "Choose: " 3 "Choose: " 2 "Выбери: " 3 "Выбери: " 2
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
  if grep -E "DIFFERENT|STOP|172\.|made|4711" "$SCREEN"; then return 1; fi

  block_menu 1a back_up ""
  screen_has "SCRIPT OK"
  screen_has "OK Remnawave panel: "
  screen_has ", 2 tables, "
  screen_has "OK Subscription page: "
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
  restore_panel "Start Remnawave panel now?" start "Choose: " 2 "Number: " "$(number_of "$(cat "$STATE/sub")")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Subscription page now?" start
  screen_has "OK Remnawave panel: in place and started, 2 tables"
  screen_has "OK Subscription page: in place and started"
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
  restore_sub "Address: " "" "Start Subscription page now?" start
  screen_has "Subscription page talks to another app at http://remnawave:3000."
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
  screen_has "OK Subscription page: "
  newest panel > "$STATE/panel2"
  newest sub > "$STATE/sub2"
  wipe
  restore "$(cat "$STATE/sub2")" "$STATE/key.txt" "Address: " "" "Start Subscription page now?" ""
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
  restore_sub "${wrong[@]}" "Address: " https://panel.demo.test:9443/ "Start Subscription page now?" start
  [ "$(grep -c 'This is not an address like https://...' "$SCREEN")" = 6 ]
  screen_has "Written to $PAGE/.env"
  screen_lacks "does not open from here"
  screen_lacks "$TOKEN"
  if grep -F "$TOKEN" "$STORE/last-error.log"; then return 1; fi
  wait_for healthy remnawave-subscription-page
  one_more "$before"
  [ "$(stat -c '%u:%g %a' "$PAGE/.env")" = "1234:1235 640" ]
  printf '# settings of the page\nAPP_PORT=3010\nREMNAWAVE_PANEL_URL=https://panel.demo.test:9443\nREMNAWAVE_API_TOKEN=%s\n' "$TOKEN" | diff - "$PAGE/.env"
  docker logs remnawave-subscription-page | grep -x 'Connected to Remnawave v3.1.0'

  back_up sub
  screen_has "OK Subscription page: "
  newest sub > "$STATE/sub3"
  wipe
  before=$(accepted)
  restore "$(cat "$STATE/sub3")" "$STATE/key.txt" "Start Subscription page now?" start # it moves once more: nothing is asked
  screen_lacks "talks to another app"
  screen_has "create the network remnawave-network"
  wait_for healthy remnawave-subscription-page
  one_more "$before"

  wipe
  restore_sub "Address: " https://panel.demo.test "Start Subscription page now?" "" # nothing of ours answers without the port
  screen_has "But this address does not open from here now."
  screen_has "OK Subscription page: in place, not started"

  # no keyboard at the question is the same as Enter. An old network is there, the panel is not: asked all the same
  docker container rm -f remnawave-subscription-page
  rm -r /opt/remnawave
  restore_sub "Address: " "EOF " "Start Subscription page now?" ""
  screen_lacks "create the network"
  screen_has "OK Subscription page: in place, not started"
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
  screen_has "OK Subscription page: "
  bad_panel=$(newest panel)
  bad_sub=$(newest sub)

  wipe
  restore "$bad_sub" "$STATE/key.txt" "Address: " ""
  screen_has "create the network remnawave-network"
  screen_has "FAILED Subscription page, step: build and create the containers"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  restore_sub "Address: " CTRL-C
  screen_has "FAILED Subscription page, step: create the network remnawave-network, exit code 130"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  restore_panel "Start Remnawave panel now?" "" # an empty parent folder of the page does not block the panel
  screen_has "OK Remnawave panel: in place, not started, 2 tables"

  wipe
  restore_sub "Address: " "" "Start Subscription page now?" start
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
  screen_has "FAILED Subscription page, step: create the network remnawave-network"
  screen_has "All removed. Restore can be repeated."
  nothing_of_panel
  docker network rm taken

  # Docker does not list its networks: the unused one with our name is not taken for ours
  docker network create remnawave-network
  docker_lists > "$STATE/lists"
  faulty no-list restore_sub
  screen_has "FAILED Subscription page, step: "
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
  screen_has "FAILED Subscription page, step: "
  screen_has "All removed. Restore can be repeated."
  docker_lists | diff "$STATE/lists" -
  [ -z "$(find "$PAGE" ! -type d 2> /dev/null || true)" ]

  # an empty folder is not in the way; a link or a file is, and stays
  wipe
  mkdir -p "/$folder"
  restore_sub "Address: " "" "Start Subscription page now?" ""
  screen_has "OK Subscription page: in place, not started"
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
  restore_sub "Start Subscription page now?" ""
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
    as_root -C "$HERE/.." show "${old%:*}:app-backup.sh" > /root/old.sh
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
  menu "Choose: " 3 "Choose: " 1 "${SETTINGS[@]}" "Public age key" "$(cat "$STATE/public")" "Choose: " 0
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
  menu "Choose: " 2 "Number: " "$(number_of "$fails")" "stays invisible" "$(cat "$STATE/key.txt")" "Version: " HANGUP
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
  screen_has "OK Subscription page: "
  before=$(by_time)
  sleep 1 # another second = another file name
  for fault in no-network no-details; do
    rm -rf /root/fault
    faulty "$fault" run_backup sub
    [ "$CODE" = 1 ]
    screen_lacks "OK Subscription page"
    screen_has "FAILED Subscription page, step: note containers, volumes and versions, exit code 1"
    [ "$(by_time)" = "$before" ]
    no_plain_files
  done
  docker network disconnect remnawave-network remnawave-subscription-page # now only the Compose file still names it
  run_backup sub
  [ "$CODE" = 1 ]
  screen_lacks "OK Subscription page"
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
  screen_has "OK Subscription page: "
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
page() { awk -v number="$1" '$0 == "app-backup" { n++ } n == number' "$SCREEN"; } # <number>: the page and all that comes before the next one
pages() { grep -cx app-backup "$SCREEN"; }
app_lines() { page 1 | sed -n '/^  Key /,/^  1  Back up now$/p' | sed '1d;$d'; } # of the first page
restore_list() { sed -nE '/^(The newest|Последние)/,/^   0  /p' "$SCREEN" | sed '1d;$d'; }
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
  cat > "$STATE/expected" << 'END'
   1  Bedolaga bot        2025-11-27 08:15   8.0 MiB  bot-1
   2  Bedolaga bot        2025-11-27 08:15   8.0 MiB  bot-10
   3  Bedolaga bot        2025-11-26 23:59    12 KiB  x-bot-1
   4  Bedolaga bot        2025-11-26 06:59   114 MiB  bot-1
   5  Caddy web server    2025-11-26 06:59    12 KiB  x-bot-1
   6  Caddy web server    2025-11-25 22:40    12 KiB  bot-10
   7  my_app              2025-11-25 12:00     500 B  srv-20251124-101112
   8  my_app              2025-11-25 11:00     500 B  srv-20251124-101112
   9  my_app              2025-11-25 10:00     500 B  bot-1
  10  Remnawave panel     2025-11-24 09:00    12 KiB  panel-1
  11  Subscription page   2025-11-24 09:00    12 KiB  panel-1
  12  Subscription page   2025-11-24 09:00    12 KiB  panel-1
END
  on_server bot-1 menu "Choose: " 2 "Number: " 0 "Choose: " 0
  restore_list | diff "$STATE/expected" -
  app_lines | diff <(echo "  Bedolaga bot        2025-11-27 08:15 UTC   8.0 MiB
  Caddy web server    no backup of this server yet
  my_app              2025-11-25 10:00 UTC   500 B") -
  on_server bot-10 menu "Choose: " 0
  app_lines | diff <(echo "  Bedolaga bot        2025-11-27 08:15 UTC   8.0 MiB
  Caddy web server    2025-11-25 22:40 UTC   12 KiB
  my_app              no backup of this server yet") -
  on_server x-bot-1 menu "Choose: " 0
  app_lines | diff <(echo "  Bedolaga bot        2025-11-26 23:59 UTC   12 KiB
  Caddy web server    2025-11-26 06:59 UTC   12 KiB
  my_app              no backup of this server yet") -
  on_server srv-20251124-101112 menu "Choose: " 0
  app_lines | diff <(echo "  Bedolaga bot        no backup of this server yet
  Caddy web server    no backup of this server yet
  my_app              2025-11-25 12:00 UTC   500 B") -

  language ru # a letter of two bytes takes one place
  on_server bot-1 menu "Выбери: " 2 "Номер: " 0 "Выбери: " 0
  restore_list | diff <(sed 's/Bedolaga bot/Бот Бедолага/; s/Caddy web server/Веб-сервер Caddy/; s/Remnawave panel /Панель Remnawave/
    s/Subscription page/Страница подписки/' "$STATE/expected") -
  grep -qx '  Бот Бедолага        2025-11-27 08:15 UTC   8.0 MiB' "$SCREEN"
  grep -qx '  Веб-сервер Caddy    с этого сервера копии ещё нет' "$SCREEN"
  language en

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
    page 2 | grep -xE "  $(title "$app") +$(minute_of "$(newest "$app")") UTC   [0-9.]+ [K]?i?B"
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
  grep -qx "  3  Caddy web server" "$SCREEN"
  grep -qx "  0  Back" "$SCREEN"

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
  menu "Choose: " 2 "Number: " "" "Number: " 99 "Number: " one "Number: " "*" "Number: " "1 2" "Number: " 01 "Number: " , "Number: " 1, \
    "Number: " "$secret" "Number: " "$key_file" "Number: " 0 "Choose: " 0
  nothing_started
  [ "$(grep -cxF "$hint" "$SCREEN")" = 10 ]
  [ "$(shown "$secret")" = 2 ]
  if grep -rlF -- "${secret:0:20}" /etc/app-backup "$STORE"; then return 1; fi
  [ "$(by_time)" = "$files" ]
  menu "Choose: " 1 "(Enter = all): " 9 "(Enter = all): " 1 "Choose: " 0 # a right one after a wrong one
  [ "$(saved)" = one ]
  language ru
  menu "Выбери: " 1 "(Enter = всё): " 4 "(Enter = всё): " 0 "Выбери: " 0
  grep -qx "Такого номера нет. Нужен номер из списка, 0 = назад." "$SCREEN"
  grep -qx "  3  Веб-сервер Caddy" "$SCREEN"

  # one fails, the others are saved, and the last line names it
  rm -r /opt/n-one
  sleep 1
  run_backup
  [ "$CODE" = 1 ]
  [ "$(saved)" = "two,Веб-сервер Caddy" ]
  [ "$(tail -n 1 "$SCREEN")" = "НЕ сохранено: one. Причина выше, у слова ОШИБКА." ]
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
  page 1 | grep -xE '  one +no backup of this server yet'
  page 2 | grep -xE "  one +$(minute_of "$(newest one)") UTC   [0-9.]+ K?i?B" # the new page has asked S3 again
  page 2 | grep -x "Choose: 0"                                            # the keyboard is visible again

  # the old page is pushed up by as many lines as the window has, not wiped. Before the first page nothing is moved
  printf 'stty rows 7 cols 90\nexec bash %s\n' "$SCRIPT" > /root/then.sh
  SCRIPT=/root/then.sh menu "Choose: " 1 "(Enter = all): " 1 "$BACK" 0 "Choose: " 0
  [ "$(pages)" = 2 ]
  tr -d '\r' < "$SCREEN.raw" | tr '\n' '~' > "$STATE/raw"
  [ "$(grep -oF $'\x1b[7H~~~~~~~\x1b[H~app-backup~' "$STATE/raw" | wc -l)" = 1 ]
  [ "$(grep -oE $'\x1b\\[[0-9;]*[A-JST]' "$STATE/raw" | wc -l)" = 2 ] # and no other sequence that moves or wipes

  # what is pasted there is not shown and answers nothing
  secret=$(grep AGE-SECRET-KEY "$STATE/other.txt")
  menu "Choose: " 1 "(Enter = all): " 2 "$BACK" "$(sed 1G "$STATE/other.txt")"$'\n1\n1\n3' "Choose: " 0
  [ "$(shown "$secret")" = 0 ]
  [ "$(pages) $(pauses) $(grep -cx "What to back up?" "$SCREEN")" = "2 1 1" ]
  screen_lacks "S3 and public key"

  # the end of input and a lost connection end the script
  printf 'bash %s; echo "exit $?"; stty -a | grep -ow -- "-*echo"\n' "$SCRIPT" > /root/then.sh
  SCRIPT=/root/then.sh menu "Choose: " 1 "(Enter = all): " 1 "$BACK" "EOF "
  [ "$(tail -n 2 "$SCREEN" | xargs)" = "exit 0 echo" ]
  sleep 1 # another second = another file name
  menu "Choose: " 1 "(Enter = all): " 1 "$BACK" HANGUP
  nobody_left

  # where else: after the settings and after everything that has failed. Not after "back", a wrong key in the menu and the language
  menu "Choose: " 3 "Choose: " 1 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" "" "S3 access key" "" "S3 secret key" "" "Public age key" "" "Choose: " 0
  screen_has "Saved. Wrote and read a file in test-bucket/n-pause"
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
  screen_has "S3 did not answer. Check the settings."
  [ "$(pauses)" = 1 ]
  menu "Choose: " 7 "Choose: " "" "Choose: " 1 "(Enter = all): " 0 "Choose: " 2 "Number: " 0 "Choose: " 3 "Choose: " 0 \
    "Choose: " 3 "Choose: " 2 "Выбери: " 3 "Выбери: " 2 "Choose: " 0
  [ "$(pages) $(pauses)" = "8 0" ]

  # without the menu nothing waits, and there are only plain lines
  run_backup < /dev/null
  [ "$CODE" = 0 ]
  [ "$(saved)" = one,two ]
  [ "$(pauses)" = 0 ]
  screen_lacks "What to back up?"
  if LC_ALL=C grep '[[:cntrl:]]' "$SCREEN"; then return 1; fi
}

restored_lines() { restore_list | sed -E 's/^ +([0-9]+)  (.*[^ ]) +(20[0-9-]{8} [0-9:]{5}) .*/\1 \2 \3/'; } # of the restore list: number, name, time

F1() { # a folder in S3 for each app, beside the files of earlier versions: one list by time, and both kinds can be restored
  local FOLDER=$S3/test-bucket/n-folders old_app old_web new_app new_web file before=()
  small_apps web my_app
  as_root -C "$HERE/.." show f72fe2c:app-backup.sh > /root/old.sh
  echo "4ec0f667692a25e0abaa6dba39ea3d0ec9d21f5aa6c9a6472bb3f7af5f51fef5  /root/old.sh" | sha256sum -c -
  SCRIPT=/root/old.sh run_backup web
  sleep 1 # another second = another file name
  SCRIPT=/root/old.sh run_backup my_app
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
  sleep 1
  menu "Choose: " 3 "Choose: " 1 "S3 address" "" "S3 region" "" "S3 bucket" "" "Folder in" n-folders// "S3 access key" "" "S3 secret key" "" "Public age key" "" \
    "Choose: " 1 "(Enter = all): " 1 "Choose: " 0
  screen_has "Saved. Wrote and read a file in test-bucket/n-folders"
  screen_has "  S3    test-bucket/n-folders   answers"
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
  menu "Choose: " 2 "Number: " 0 "Choose: " 0
  find "$FOLDER" -type f -printf '%P\n' | grep -vxF -f "$STATE/in-s3" | sed "s|^|$FOLDER/|" | xargs rm
  restored_lines | diff - <(echo "1 Caddy web server $(minute_of "$new_web")
2 my_app $(minute_of "$new_app")
3 my_app $(minute_of "$old_app")
4 Caddy web server $(minute_of "$old_web")")
  page 1 | grep -E "^  my_app +$(minute_of "$new_app") UTC "
  page 1 | grep -E "^  Caddy web server +$(minute_of "$new_web") UTC "

  # a new server knows none of these names. The heading says which backup it is
  grep -v '^APPS_SEEN' /etc/app-backup/settings.conf > "$STATE/settings"
  wipe
  cp "$STATE/settings" /etc/app-backup/settings.conf
  restore "$old_app" "$STATE/key.txt"
  grep -qx "my_app, backup $(minute_of "$old_app") UTC:" "$SCREEN"
  grep -qE '^OK my_app: in place, not started, [0-9]+ s$' "$SCREEN"
  [ "$(cat /opt/n-my_app/file)" = "file of my_app" ]
  rm -r /opt/n-my_app
  restore "$new_app" "$STATE/key.txt"
  grep -qx "my_app, backup $(minute_of "$new_app") UTC:" "$SCREEN"
  [ "$(cat /opt/n-my_app/file)" = "second version" ]
  language ru
  menu "Выбери: " 2 "Номер: " "$(number_of "$new_web")" "На экране его не видно" "$(cat "$STATE/key.txt")" "Выбери: " 0
  grep -qx "Веб-сервер Caddy, копия $(minute_of "$new_web") UTC:" "$SCREEN"
  grep -qE '^OK Веб-сервер Caddy: на месте, не запущено, [0-9]+ с$' "$SCREEN"
  [ "$(cat /opt/n-web/file)" = "file of web" ]
  [ "$(find "$FOLDER" -type f -printf '%P\n' | sort)" = "$(cat "$STATE/in-s3")" ] # nothing was moved or removed

  # an Enter while S3 is asked does not answer the next question. The version before shows that this test would notice it
  mkdir -p /root/fault
  printf '#!/bin/sh\nsleep 2\nexec /usr/local/bin/rclone "$@"\n' > /root/fault/rclone
  chmod 755 /root/fault/rclone
  before=("Choose: " 2 "${SETTINGS[@]/backups/n-folders}" "Public age key" "$(cat "$STATE/public")" "Saved. Wrote" "WAIT 1")
  wipe
  SCRIPT=/root/old.sh PATH=/root/fault:$PATH menu "${before[@]}" "There is no such number. Take one from the list, 0 = back." "" "Number: " 0 "Choose: " 0
  wipe
  PATH=/root/fault:$PATH menu "${before[@]}" "Number: " 0 "Choose: " 0
  screen_lacks "There is no such number."
  rm /root/fault/rclone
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
  printf 'VENDOR=%s\nPOSTGRES_USER=made_admin\nPOSTGRES_PASSWORD=made-up\nPOSTGRES_DB=made_admin_base\nAPI_BASE_URL=http://remnawave:3000\nRWA_INSTALL_TOKEN=%s\nWEB_SECRET_KEY=made-up\n' \
    "$VENDOR" "${1:-$OLD_TOKEN}" > "$ADMIN/.env"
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

no_token_seen() { if grep -laF made-up-secret "$SCREEN" "$SCREEN.raw" "$STORE/last-error.log" /etc/app-backup/*; then return 1; fi; }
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
  screen_has "OK Subscription page: "
  screen_has "OK Remnawave Admin Pro: "
  screen_has ", 3 tables, "
  screen_lacks "$UNKNOWN"
  screen_has "  in S3: test-bucket/backups/admin-remnawave/$(newest admin)"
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
    "Choose: " 2 "Number: " "$(number_of "$(cat "$STATE/admin")")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Remnawave Admin Pro now?" start
  grep -qx "Remnawave Admin Pro, backup $(minute_of "$(cat "$STATE/admin")") UTC:" "$SCREEN"
  grep -qx "  log in to $VENDOR" "$SCREEN"
  screen_lacks "refused this token"
  screen_lacks "talks to another app"
  screen_lacks "create the network"
  screen_has "OK Remnawave Admin Pro: in place and started, 3 tables"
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
  restore "$(cat "$STATE/admin2")" "$STATE/key.txt" "Address: " https://panel.demo.test:9443 "Start Remnawave Admin Pro now?" ""
  screen_has "Remnawave Admin Pro talks to another app at http://remnawave:3000."
  screen_has "create the network remnawave-network"
  screen_has "Written to $ADMIN/.env"
  screen_lacks "does not open from here"
  screen_has "OK Remnawave Admin Pro: in place, not started, 3 tables"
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
    screen_has "FAILED Remnawave Admin Pro, step: log in to $VENDOR, exit code "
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
  grep -qx "sed: cannot write" "$STORE/last-error.log"
  screen_has "The new token could not be written to $ADMIN/.env."
  screen_has "FAILED Remnawave Admin Pro, step: log in to $VENDOR, exit code 1"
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
  screen_has "FAILED Remnawave Admin Pro, step: download $VENDOR/rwa/admin:latest, exit code 1"
  nothing_of_admin

  # a wrong one, then the right one: it goes into the file and the containers. Every command of the script is written down here, with all its settings
  command -v strace || apt-get install -y -q strace
  printf 'exec strace -f -v -s 5000 -e trace=execve -o %s bash %s\n' "$STATE/commands" "$SCRIPT" > /root/traced.sh
  SCRIPT=/root/traced.sh restore "$good" "$STATE/key.txt" "$ASKED" made-up-secret-wrong "$ASKED" "$NEW_TOKEN" "Address: " "" "Start Remnawave Admin Pro now?" ""
  [ "$(grep -cF "refused this token" "$SCREEN")" = 2 ]
  screen_has "The new token is now in $ADMIN/.env"
  screen_has "OK Remnawave Admin Pro: in place, not started, 3 tables"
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
  restore "$(newest admin)" "$STATE/key.txt" "Address: " "" "Start Remnawave Admin Pro now?" ""
  screen_lacks "refused this token"
  screen_has "OK Remnawave Admin Pro: in place, not started, 3 tables"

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
  restore "$(newest admin)" "$STATE/key.txt" "Address: " "" "Start Remnawave Admin Pro now?" ""
  screen_lacks "refused this token"
  screen_has "OK Remnawave Admin Pro: in place, not started, 3 tables"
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

  block_menu 2a menu "Paste the Raw address" "https://panel.demo.test/raw?token=made-up" "Выбери: " 2 "${RUSSIAN[@]}" "" "Номер: " "$(number_of "$file")" \
    "На экране его не видно" "$(cat "$STATE/key.txt")" "Адрес: " "" "Запустить сейчас" "" "Выбери: " 0
  screen_has "CUT OFF: the copy has no way out"
  screen_has "NO VENDOR: his address leads nowhere, empty images stand in for his"
  screen_has "SCRIPT OK"
  grep -qx "Платная админка, копия $(minute_of "$file") UTC:" "$SCREEN"
  grep -qx "  вхожу в $vendor" "$SCREEN"
  screen_lacks "не пустил с этим токеном"
  for name in admin admin-web-backend admin-web-frontend; do grep -qx "  скачиваю $vendor/rwa/$name:latest" "$SCREEN"; done
  screen_lacks "создаю сеть"
  screen_has "OK Платная админка: на месте, не запущено, 3 таблиц"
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
  [ -z "$(ls -d /opt/remnawave /opt/remnawave-admin /etc/app-backup /var/backups/app-backup /root/app-backup.sh /root/rehearsal /root/.docker/config.json 2> /dev/null || true)" ]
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
  block_menu 2a restore_panel "Start Remnawave panel now?" "" "Choose: " 2 "Number: " "$(number_of "$bad")" "stays invisible" "$(cat "$STATE/key.txt")"
  screen_has "CUT OFF: the copy has no way out"
  screen_has "OK Remnawave panel: in place, not started, 2 tables"
  screen_has "  remnawave-network: $NOT_THERE $PAGE"
  screen_has "FAILED Subscription page, step: "
  screen_has "All removed. Restore can be repeated."
  rm "$FOLDER/$bad"
  sleep 2
  block_menu 2a restore_sub "Start Subscription page now?" ""
  screen_has "CUT OFF: the copy has no way out"
  screen_has "OK Subscription page: in place, not started"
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
  block_menu 2a restore_panel "Start Remnawave panel now?" start "Choose: " 2 "Number: " "$(number_of "$(cat "$STATE/sub")")" "stays invisible" "$(cat "$STATE/key.txt")" "Start Subscription page now?" ""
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
  block 2e
  empty_server
  rm /root/RENTED-SERVER /root/.curlrc
  install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"
}

N4() { # the two blocks of the bot trial that no other test runs: put the script of piece 2a back, wipe the rented server
  local new old=/root/app-backup-old.sh nothing="NO COPY OF THE 2a SCRIPT HERE, nothing was changed"
  make_blocks
  new=$(sha256sum < "$SCRIPT")
  as_root -C "$HERE/.." show f48a085:app-backup.sh > "$old"
  block bot-r1
  [ "$(cat "$SCREEN")" = "STOP: this is not bot-1" ]
  mkdir /etc/sys-backup
  rm "$old"
  block bot-r1
  [ "$(cat "$SCREEN")" = "$nothing" ]
  as_root -C "$HERE/.." show d6b348e:app-backup.sh > "$old" # an even older one
  block bot-r1
  [ "$(cat "$SCREEN")" = "$nothing" ]
  [ -s "$old" ]
  [ "$(sha256sum < "$SCRIPT")" = "$new" ]
  as_root -C "$HERE/.." show f48a085:app-backup.sh > "$old"
  block bot-r1
  [ "$(cat "$SCREEN")" = "OLD SCRIPT IS BACK" ]
  [ ! -e "$old" ]
  [ "$(sha256sum < "$SCRIPT" | cut -d' ' -f1)" = e177a0c1b9454a19a6c4ee60533cf407a833d70b8f8a1126fa05a0f6cff51479 ]
  install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"

  # something of a restore is there: a container, a volume, folders, settings
  wipe
  mkdir -p /opt/remnawave-bedolaga-telegram-bot /opt/bedolaga-cabinet "$STORE"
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
  [ -z "$(find /opt/remnawave-bedolaga-telegram-bot /opt/bedolaga-cabinet /etc/app-backup "$STORE" /root/app-backup-list.txt.test 2> /dev/null || true)" ]
  [ -s "$SCRIPT" ] # the script itself stays
  rm /root/RENTED-SERVER
}

# ---------- run all, write the summary ----------

rm -rf /tmp/app-backup-test /root/app-backup-test
mkdir -p "$OUT"
mkdir -m 700 "$STATE"
install -m 700 "$HERE/../app-backup.sh" "$SCRIPT"
mkdir -p /etc/systemd/system/docker.service.d # these tests restart Docker more often than systemd allows by default
printf '[Unit]\nStartLimitIntervalSec=0\n' > /etc/systemd/system/docker.service.d/tests.conf
systemctl daemon-reload
setfacl -b -k /opt # some of GitHub's machines give every new file in /opt the rights 666 or 777, a server does not
{ stat -c '%n: %A' /opt; echo "umask $(umask), $(git --version)"; } >> "$OUT/summary.txt"
failed=0
for test in ${TESTS:-B0 B1 B2 B3 B4 B5 B6 B7 B8 G1 G2 G3 G4 G5 G6 M1 M2 L1 P1 P2 P3 P4 P5 P6 P9 P10 P11 F1 V1 V2 N1 N2 N3 P7 N4 V3}; do # P7, N4 and V3 empty Docker, so they are the last ones
  echo "::group::$test"
  SECONDS=0
  set +e
  (
    set -eE
    trap 'echo "TEST: line $LINENO failed: $BASH_COMMAND"' ERR
    "$test"
  ) > "$OUT/$test.log" 2>&1
  code=$?
  set -e
  cat "$OUT/$test.log"
  echo "::endgroup::"
  if [ "$code" = 0 ]; then
    echo "$test OK ${SECONDS}s" | tee -a "$OUT/summary.txt"
  else
    failed=1
    echo "$test FAILED ${SECONDS}s" | tee -a "$OUT/summary.txt"
    { echo "--- last lines of $test"; tail -n 45 "$OUT/$test.log" | cut -c1-300; echo "--- last-error.log"
      tail -n 25 "$STORE/last-error.log" | cut -c1-300; } >> "$OUT/details.txt" 2>&1 || true
    if [ "$test" = B0 ]; then echo "The other tests need what B0 makes: not run" | tee -a "$OUT/summary.txt"; break; fi
  fi
done
install -m 700 "$HERE/../app-backup.sh" "$SCRIPT" # P7, N4 and V3 put others there
{ sha256sum "$SCRIPT"; docker version -f 'docker {{.Server.Version}}'; docker compose version; docker info -f 'image store: {{.Driver}}'; } >> "$OUT/summary.txt"
exit "$failed"
