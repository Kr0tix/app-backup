#!/usr/bin/env bash
# app-backup: backs up Docker apps to S3 and puts them back on a new server.
#
# An app = its folders (Compose file, .env, own files) + a dump of its Postgres database.
# Backup  = folders + dump in one file, encrypted with your public age key, uploaded to S3.
# Restore = folders back to the same places, "docker compose create", load the dump, start.
#
#   bash app-backup.sh               menu
#   bash app-backup.sh backup        back up all apps of the list, no questions
#   bash app-backup.sh backup bot    back up one app
set -euo pipefail
shopt -s inherit_errexit nullglob
umask 077
export HOME=/root

ETC=/etc/app-backup             # settings.conf and apps.conf, the list of apps
APPS=$ETC/apps.conf
STORE=/var/backups/app-backup   # the last encrypted files of every app
KEEP=3
WORK=$STORE/work                # unencrypted; exists only while a backup or restore runs
NOTE=$WORK/app-backup/note.txt  # goes into every backup: versions, names of containers and volumes
LOG=$STORE/last-error.log       # full texts of the last run; can contain client data
RESULT=$STORE/.result           # the current step, or the summary after success
SETTINGS=(S3_URL S3_REGION S3_BUCKET S3_FOLDER S3_KEY S3_SECRET AGE_KEY)
RCLONE=rclone-v1.76.0-linux-amd64
RCLONE_SHA256=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
KEY="" # the private age key: only in this variable, only until the menu is closed

exec 3>&1 4<&0 # 3 = the operator's screen, 4 = the keyboard. Inside attempt() everything else goes to the log

say() { echo "  $*" >&3; }

die() { say "$*"; exit 1; }

step() { echo "$1" > "$RESULT" && say "$1"; } # shown, and remembered for the FAILED line

clean_work() { rm -rf /var/backups/app-backup/work /var/backups/app-backup/*.part; }

attempt() { # <app> <function>: any failing command ends the function. Never call attempt after "if", "&&" or "||"
  echo "$1:"
  set +e
  (
    set -e
    exec < /dev/null >> "$LOG" 2>&1
    trap clean_work EXIT
    trap 'exit 130' INT TERM HUP
    "$2" "$1"
  )
  RC=$?
  set -e
  LINE="OK $1: $(cat "$RESULT")"
  if [ "$RC" != 0 ]; then LINE="FAILED $1, step: $(cat "$RESULT"), exit code $RC"; fi
  echo "$LINE"
  if [ "$RC" != 0 ]; then echo "Full error text: $LOG. Never send this file to anyone, it can contain client data."; fi
}

# ---------- settings ----------

ask() { # <variable> <question> [hidden]: Enter keeps the old value
  local answer old=${!1}
  if [ $# = 3 ]; then old=${old:+saved}; stty -echo; fi
  read -rp "$2 [$old]: " answer
  if [ $# = 3 ]; then stty "$TTY"; echo; fi
  if [ -n "$answer" ]; then printf -v "$1" %s "$answer"; fi
}

settings() { # asks again until the values are valid, so rejected values are never used. Ctrl-C ends the script and saves nothing
  local name wrong=""
  echo "Enter keeps the value in brackets."
  ask S3_URL "S3 address (https://...)"
  ask S3_REGION "S3 region"
  ask S3_BUCKET "S3 bucket"
  ask S3_FOLDER "Folder in the bucket"
  ask S3_KEY "S3 access key" hidden
  ask S3_SECRET "S3 secret key" hidden
  ask AGE_KEY "Public age key (age1..., needed for backups)"
  [[ $S3_URL =~ ^https?://[^[:space:]]+$ ]] || wrong+=" S3 address,"
  [[ $S3_BUCKET =~ ^[a-z0-9][a-z0-9.-]+$ ]] || wrong+=" bucket,"
  [[ $S3_FOLDER =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || wrong+=" folder,"
  [[ $S3_KEY =~ ^[[:graph:]]+$ && $S3_SECRET =~ ^[[:graph:]]+$ ]] || wrong+=" S3 keys,"
  [ -z "$AGE_KEY" ] || age -r "$AGE_KEY" < /dev/null > /dev/null 2>&1 || wrong+=" public age key,"
  if [ -n "$wrong" ]; then echo "NOT saved, please correct:${wrong%,}. Ctrl-C = stop."; settings; return; fi
  for name in "${SETTINGS[@]}"; do printf '%s=%q\n' "$name" "${!name}"; done > "$ETC/settings.conf"
  if s3 lsf "store:$S3_BUCKET/$S3_FOLDER" > /dev/null 2> "$LOG"; then echo "Saved. S3 answers."; else
    echo "Saved, but S3 did NOT answer. Check the S3 values. Details: $LOG"
  fi
}

s3() { # rclone with the saved settings, without a config file. With its default of 10 retries a dead S3 takes 12 minutes
  RCLONE_LOW_LEVEL_RETRIES=3 RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true \
    RCLONE_CONFIG_STORE_ENDPOINT=$S3_URL RCLONE_CONFIG_STORE_REGION=$S3_REGION \
    RCLONE_CONFIG_STORE_ACCESS_KEY_ID=$S3_KEY RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY=$S3_SECRET rclone "$@"
}

install_tools() {
  umask 022
  step "install age from Ubuntu"
  export NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive # do not restart services, do not ask
  apt-get update || echo "apt-get update had errors"
  apt-get install -y age unzip
  if ! command -v rclone; then
    step "install $RCLONE from rclone.org"
    [ "$(uname -m)" = x86_64 ] || die "Only for x86_64. Install rclone yourself."
    mkdir -p "$WORK"
    curl -fsSL -o "$WORK/rclone.zip" "https://downloads.rclone.org/v1.76.0/$RCLONE.zip"
    echo "$RCLONE_SHA256  $WORK/rclone.zip" | sha256sum -c -
    unzip -q -j "$WORK/rclone.zip" "$RCLONE/rclone" -d "$WORK"
    install -m 755 "$WORK/rclone" /usr/local/bin/rclone
  fi
  echo "installed" > "$RESULT"
}

# ---------- the list of apps ----------

first_list() { # at the first start: the known apps whose folder is on this server
  local bot=/opt/remnawave-bedolaga-telegram-bot cabinet=/opt/bedolaga-cabinet
  echo "# [app]: small letters, digits, _. copy: folders to save. start: folders where docker compose runs."
  echo "# db: Postgres container. volumes: other Docker volumes to save. skip: folders to save empty. No spaces in names."
  if [ -d "$bot" ]; then
    printf '\n[bot]\ncopy = %s\nstart = %s\ndb = remnawave_bot_db\nvolumes = %s\nskip = %s\n' \
      "$bot $cabinet" "$bot" remnawave-bedolaga-telegram-bot_redis_data \
      "$bot/logs $bot/data/backups $bot/backups $cabinet/node_modules $cabinet/.git"
  fi
  [ ! -d /opt/caddy ] ||
    printf '\n[web]\ncopy = /opt/caddy\nstart = /opt/caddy\nvolumes = caddy_caddy_data caddy_caddy_config\n'
}

list_apps() { sed -nE 's/^\[([a-z0-9_]+)\]$/\1/p' "$APPS"; }

load_app() { # <app> <list file>: fills COPY START DB VOLUMES SKIP
  local line section="" words path
  COPY=() START=() VOLUMES=() SKIP=() DB=""
  while IFS= read -r line; do
    if [[ $line =~ ^\[(.+)\]$ ]]; then section=${BASH_REMATCH[1]}; fi
    [[ $section == "$1" && $line =~ ^([a-z]+)\ *=\ *(.*)$ ]] || continue
    read -ra words <<< "${BASH_REMATCH[2]}"
    case ${BASH_REMATCH[1]} in
      copy) COPY=("${words[@]}") ;;
      start) START=("${words[@]}") ;;
      db) DB=${words[0]:-} ;;
      volumes) VOLUMES=("${words[@]}") ;;
      skip) SKIP=("${words[@]}") ;;
    esac
  done < "$2"
  [ "${#COPY[@]}" -gt 0 ] || die "[$1] has no line: copy = /folder"
  for path in "${COPY[@]}" "${START[@]}" "${SKIP[@]}"; do # two levels at least: a failed restore removes these folders
    [[ $path =~ ^(/[._-]*[A-Za-z0-9][A-Za-z0-9._-]*){2,}$ ]] || die "[$1]: not a full path like /opt/app: $path"
  done
}

in_db() { # <command>: runs in the database container, with the user and database of that container
  # shellcheck disable=SC2016 # the variables belong to the container
  docker exec -i "$DB" sh -c 'exec "$@" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"' sh "$@"
}

count_tables() {
  in_db psql -XAtc "select count(*) from pg_tables where schemaname not in ('pg_catalog', 'information_schema')"
}

# ---------- backup ----------

backup_app() { # <app>
  local dir ids path name volume tables="" skip=() files i rc=(0 0)
  step "read the list"
  load_app "$1" "$APPS"
  mkdir -p "$WORK/app-backup"
  printf '\n[%s]\ncopy = %s\nstart = %s\ndb = %s\nvolumes = %s\nskip = %s\n' "$1" "${COPY[*]}" "${START[*]}" \
    "$DB" "${VOLUMES[*]}" "${SKIP[*]}" > "$WORK/app-backup/app.conf"

  step "note containers, volumes and versions"
  printf 'app %s\nserver %s\ncreated %s\n' "$1" "$SERVER" "$(date -u +%FT%TZ)" > "$NOTE"
  for dir in "${START[@]}"; do
    ids=$(docker container ls -aq --filter "label=com.docker.compose.project.working_dir=$dir")
    [ -n "$ids" ] || die "No containers of $dir. Start the app there once, then back it up."
    xargs docker container inspect -f 'project {{index .Config.Labels "com.docker.compose.project"}}
container {{slice .Name 1}}
image {{.Config.Image}} {{.Image}}{{range .Mounts}}{{if eq .Type "volume"}}
volume {{.Name}}{{end}}{{end}}' <<< "$ids" >> "$NOTE"
    xargs docker container inspect -f '{{.Image}}' <<< "$ids" | sort -u |
      xargs docker image inspect -f 'digest {{.Id}} {{.RepoDigests}}' >> "$NOTE" || echo "digest unknown" >> "$NOTE"
  done

  if [ -n "$DB" ]; then
    step "dump the database"
    in_db pg_dump -Fc > "$WORK/app-backup/db.dump"
    docker exec -i "$DB" pg_restore --list < "$WORK/app-backup/db.dump" > /dev/null
    tables=$(count_tables)
    echo "tables $tables" >> "$NOTE"
  fi

  step "copy the volumes" # tar: 1 = a file changed while it was read, normal for a running app
  for volume in "${VOLUMES[@]}"; do
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
    tar -C "$path" --numeric-owner -cf "$WORK/app-backup/volume-$volume.tar" . || [ $? = 1 ]
  done

  step "pack and encrypt"
  for path in "${SKIP[@]}"; do skip+=(--exclude="${path#/}/*"); done
  name="$SERVER-$1-$(date -u +%Y%m%d-%H%M%S).tar.gz.age"
  tar --numeric-owner --anchored "${skip[@]}" -czf - -C "$WORK" app-backup -C / "${COPY[@]#/}" |
    age -r "$AGE_KEY" > "$STORE/$name.part" || rc=("${PIPESTATUS[@]}")
  [ "${rc[1]}" = 0 ] || die "The backup could not be encrypted. Is the public age key right?"
  [ "${rc[0]}" -le 1 ] || die "Not all folders of the list could be read."
  [ "${rc[0]}" = 0 ] || say "(some files changed while they were read, normal for a running app)"
  mv "$STORE/$name.part" "$STORE/$name"
  files=("$STORE/$SERVER-$1-"*.tar.gz.age) # sorted by name = by time
  for ((i = 0; i < ${#files[@]} - KEEP; i++)); do rm -f "${files[i]:?}"; done

  step "upload to S3"
  s3 copyto "$STORE/$name" "store:$S3_BUCKET/$S3_FOLDER/$name"
  echo "$(numfmt --to=iec-i --suffix=B "$(stat -c %s "$STORE/$name")")${tables:+, $tables tables}, $name" > "$RESULT"
}

backup() { # [app]: one or all
  local app
  : > "$LOG"
  FAILED=1
  if [ -z "$S3_BUCKET" ] || [ -z "$AGE_KEY" ]; then echo "Fill in the settings first: S3 and public age key."; return; fi
  if [ -z "$(list_apps)" ]; then echo "The list of apps is empty: $APPS"; return; fi
  FAILED=0
  for app in ${1:-$(list_apps)}; do
    attempt "$app" backup_app
    if [ "$RC" != 0 ]; then FAILED=1; fi
  done
}

# ---------- restore ----------

ask_key() { # the whole saved key file may be pasted: comments and empty lines are skipped, all after the key is thrown away
  local line=""
  stty -echo
  echo "Paste the private age key, the line AGE-SECRET-KEY-1..., and press Enter. It stays invisible. Ctrl-C = stop."
  while read -r line && [[ $line == \#* || -z $line ]]; do :; done
  while read -r -n 1000 -t 1 _; do :; done
  stty "$TTY"
  KEY=${line//[[:space:]]/}
  [[ $KEY =~ ^AGE-SECRET-KEY-1[0-9A-Z]{58}$ ]] || KEY=""
}

unlock() { printf '%s\n' "$KEY" | age -d -i - "$WORK/$FILE"; } # printf is part of bash: the key is in no command line

existing() { # what this server has of the app in NOTE and COPY, one per line. Fails if the note or Docker gives no answer
  local all kind name project path label='{{.Label "com.docker.compose.project"}}'
  all=$([ -s "$NOTE" ] && docker container ls -a --format "container {{.Names}} $label" &&
    docker volume ls --format "volume {{.Name}} $label" &&
    docker network ls --format "network {{.Name}} $label") || return 1
  while read -r kind name project; do
    if grep -qxF -e "$kind $name" -e "project ${project:--}" "$NOTE"; then echo "$kind $name"; fi
  done <<< "$all"
  for path in "${COPY[@]}"; do
    if [ -e "$path" ] || [ -L "$path" ]; then echo "folder $path"; fi
  done
}

undo_restore() { # armed only after existing() has found nothing: what it finds now was created by this run
  local kind name left
  set +e
  trap '' INT TERM HUP
  say "remove what this restore has created"
  cd /
  for _ in 1 2; do
    while read -r kind name; do
      case $kind in
        container) docker container rm -f -v "$name" ;;
        volume | network) docker "$kind" rm "$name" ;;
        folder) rm -rf --one-file-system "${name:?}" ;;
      esac
    done <<< "$(existing)"
    sleep 3 # Docker may still be finishing what an interrupted command had asked for
  done
  if left=$(existing) && [ -z "$left" ]; then say "All removed. Restore can be repeated."; else
    say "NOT all could be removed. Reinstall this server before the next try."
  fi
  clean_work
}

restore_app() { # <app>, from FILE
  local left dir path volume tables="" answer=""
  step "download from S3"
  mkdir -p "$WORK"
  s3 copyto "store:$S3_BUCKET/$S3_FOLDER/$FILE" "$WORK/$FILE"

  step "decrypt and check the whole file"
  unlock | tar -C "$WORK" -xz app-backup || die "Wrong key, or the file is damaged. Nothing was changed."

  step "check that this app is not on the server yet"
  load_app "$1" "$WORK/app-backup/app.conf"
  left=$(existing) || die "Docker does not answer. Nothing was changed."
  [ -z "$left" ] || die "Already here, nothing was changed: ${left//$'\n'/, }"

  trap undo_restore EXIT # from here on a failure or Ctrl-C removes what was created
  step "unpack the folders"
  unlock | tar -C / --numeric-owner -xzp "${COPY[@]#/}"

  step "build and create the containers"
  for dir in "${START[@]}"; do
    cd "$dir"
    docker compose create --build || die "Not created. If it uses the network of another app, restore that app first."
  done
  cd /

  step "fill the volumes"
  for volume in "${VOLUMES[@]}"; do
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
    tar -C "$path" --numeric-owner -xpf "$WORK/app-backup/volume-$volume.tar"
  done

  if [ -n "$DB" ]; then
    step "start only the database"
    docker start "$DB"
    SECONDS=0 # ask over the network port: during its first setup Postgres answers only locally
    until in_db pg_isready -q -h 127.0.0.1; do
      [ "$SECONDS" -lt 120 ] || die "The database did not answer for 2 minutes."
      sleep 1
    done
    step "load the database"
    in_db pg_restore --single-transaction --exit-on-error < "$WORK/app-backup/db.dump"
    tables=$(count_tables)
    grep -qx "tables $tables" "$NOTE" || die "Wrong number of tables: $tables."
    docker stop "$DB"
  fi

  trap clean_work EXIT # everything is in place, from here on nothing is removed
  grep -qxF "[$1]" "$APPS" || cat "$WORK/app-backup/app.conf" >> "$APPS"
  echo "in place, not started${tables:+, $tables tables}" > "$RESULT"
  [ "${#START[@]}" -gt 0 ] || return 0
  printf 'Start %s now? Only if the old copy is off. Type start, or press Enter to leave it stopped: ' "$1" >&3
  read -r answer <&4 || answer=""
  if [ "$answer" != start ]; then
    say "Not started. To start it later:"
    for dir in "${START[@]}"; do say "cd $dir && docker compose up -d"; done
    return 0
  fi
  step "start"
  for dir in "${START[@]}"; do
    cd "$dir"
    docker compose up -d
  done
  echo "in place and started${tables:+, $tables tables}" > "$RESULT"
}

restore() {
  local list files i number app
  : > "$LOG"
  if [ -z "$S3_BUCKET" ]; then settings; fi
  if ! list=$(s3 lsf --files-only "store:$S3_BUCKET/$S3_FOLDER" 2>> "$LOG"); then
    echo "S3 did not answer. Check the settings. Details: $LOG"; return
  fi
  mapfile -t files < <(sed -nE 's/^([A-Za-z0-9-]+-[a-z0-9_]+-([0-9]{8}-[0-9]{6})\.tar\.gz\.age)$/\2 \1/p' <<< "$list" |
    sort -r | cut -d' ' -f2 | sed -n 1,30p)
  echo "The newest backups in S3 (server-app-date-time, UTC):"
  for i in "${!files[@]}"; do echo "  $((i + 1))  ${files[i]}"; done
  read -rp "Number: " number
  if ! [[ $number =~ ^[1-9][0-9]?$ && $number -le ${#files[@]} ]]; then echo "There is no such number."; return; fi
  FILE=${files[number - 1]}
  if [ -z "$KEY" ]; then ask_key; fi
  if [ -z "$KEY" ]; then echo "This is not a private age key."; return; fi
  app=${FILE%-*-*} # server-app-date-time.tar.gz.age -> server-app -> app
  attempt "${app##*-}" restore_app
  if [[ $LINE == *"step: decrypt"* ]]; then KEY=""; fi # ask again next time
}

# ---------- start ----------

if [ "$EUID" != 0 ]; then echo "Run it as root: sudo bash $0"; exit 1; fi
if [ "${1:-backup}" != backup ]; then sed -n '2,10p' "$0"; exit 2; fi
if ! docker compose version > /dev/null; then echo "Install Docker with the compose plugin first."; exit 1; fi
exec 9> /run/app-backup.lock
if ! flock -n 9; then echo "app-backup is already running."; exit 1; fi
install -d -m 700 "$ETC" "$STORE"
clean_work # only a power cut leaves something there
SERVER=$(hostname -s)
SERVER=${SERVER//[^A-Za-z0-9-]/-}
for name in "${SETTINGS[@]}"; do printf -v "$name" ''; done
# shellcheck source=/dev/null
if [ -e "$ETC/settings.conf" ]; then . "$ETC/settings.conf"; fi
if [ ! -e "$APPS" ]; then first_list > "$APPS"; fi
if ! command -v age > /dev/null || ! command -v rclone > /dev/null; then
  attempt tools install_tools
  if [ "$RC" != 0 ]; then exit 1; fi
fi
if [ "${1:-}" = backup ]; then
  backup "${2:-}"
  exit "$FAILED"
fi

if ! TTY=$(stty -g); then echo "The menu needs a terminal. Without one: bash $0 backup"; exit 1; fi
trap 'stty "$TTY"' EXIT # after Ctrl-C at a hidden question the keyboard must be visible again
while true; do
  printf '\nApps in %s: %s\n' "$APPS" "$(list_apps | xargs)"
  printf '  %s\n' "1  Back up now" "2  Restore" "3  Settings (S3, public key)" "0  Exit"
  read -rp "Choose: " choice || exit 0
  case $choice in
    1) read -rp "Which app? Enter = all: " choice; backup "$choice" ;;
    2) restore ;;
    3) settings ;;
    0) exit 0 ;;
  esac
done
