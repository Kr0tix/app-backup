#!/usr/bin/env bash
# app-backup: backs up Docker apps to S3 and puts them back on a new server.
#
# An app = its folders (Compose file, .env, own files) + a dump of its Postgres database.
# Backup  = folders + dump in one file, encrypted with your public age key, uploaded to S3.
#           Code that comes from Git is not stored, only its address and version.
# Restore = folders back to the same places, code from Git, "docker compose create", load the dump, start.
#
#   bash app-backup.sh               menu
#   bash app-backup.sh backup        back up all apps of the list, no questions
#   bash app-backup.sh backup bot    back up one app
set -euo pipefail
shopt -s inherit_errexit nullglob
umask 077
export HOME=/root

ETC=/etc/app-backup             # settings.conf, apps.conf (the list of apps), sources.conf
APPS=$ETC/apps.conf
SOURCES=$ETC/sources.conf       # where the code of a folder comes from, one line per folder
STORE=/var/backups/app-backup   # the last encrypted files of every app
KEEP=3
WORK=$STORE/work                # unencrypted; exists only while a backup or restore runs
NOTE=$WORK/app-backup/note.txt  # goes into every backup: versions, names of containers and volumes
CODE=$WORK/app-backup/code.txt  # goes into the backup if folders come from Git: <folder> <commit> <branch> <address>
LOG=$STORE/last-error.log       # full texts of the last run; can contain client data
RESULT=$STORE/.result           # the current step, or the summary after success
SETTINGS=(MENU_LANG S3_URL S3_REGION S3_BUCKET S3_FOLDER S3_KEY S3_SECRET AGE_KEY)
MENU_LANG=ru                    # ru or en
GIT_LIMIT=600                   # seconds for one download of code
RCLONE=rclone-v1.76.0-linux-amd64
RCLONE_SHA256=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
KEY=""   # the private age key: only in this variable, only while one restore runs
TICKER="" # the process that shows the minutes of a long step

exec 3>&1 4<&0 # 3 = the operator's screen, 4 = the keyboard. Inside attempt() everything else goes to the log

t() { if [ "$MENU_LANG" = en ]; then echo "$2"; else echo "$1"; fi; } # <Russian> <English>

say() { ticker_off; echo "  $(t "$@")" >&3; }

die() { say "$@"; exit 1; }

step() { # <Russian> <English> [build]: shown, remembered for the FAILED line, and watched until something else is said
  local me=$BASHPID text size
  text=$(t "$@")
  size=$(stat -c %s "$LOG")
  say "$text" "$text"
  echo "$text" > "$RESULT"
  if [ -t 3 ]; then ticker "$me" "$text" "$size" "${3:-}" 4<&- 9>&- & TICKER=$!; fi
}

ticker() { # <process of the step> <text> <size of the log at the start> [build]: only in a terminal, on one line
  local began=$EPOCHSECONDS last=""
  exec 5<> <(:) # nothing ever comes from here: "read" is a sleep that leaves no process behind
  while read -rt 5 -u 5 || kill -0 "$1"; do
    # Only the build shows its last line. Other steps can write client data to the log
    [ "${4:-}" != build ] || last=$(tail -c "+$(($3 + 1))" "$LOG" | grep -a . | tail -n 1 | tr -cd '[:print:]' | cut -c 1-45) || true
    printf '\r\e[K  %s: %s%s' "$2" "$(took "$began")" "${last:+, $last}" >&3
  done
}

ticker_off() {
  [ -n "$TICKER" ] || return 0
  { kill "$TICKER"; wait "$TICKER"; } || true
  TICKER=""
  printf '\r\e[K' >&3 || true
}

took() { # [start]: the time since then, or since the start of attempt()
  local seconds=$((EPOCHSECONDS - ${1:-$BEGAN}))
  if [ "$seconds" -lt 60 ]; then echo "$seconds $(t с s)"; else echo "$((seconds / 60)) $(t мин min)"; fi
}

clean_work() { ticker_off; rm -rf /var/backups/app-backup/work /var/backups/app-backup/*.part; }

attempt() { # <app> <function>: any failing command ends the function. Never call attempt after "if", "&&" or "||"
  echo "$1:"
  BEGAN=$EPOCHSECONDS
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
  if [ "$RC" = 0 ]; then echo "OK $1: $(cat "$RESULT")"; return; fi
  t "ОШИБКА $1, шаг: $(cat "$RESULT"), код $RC" "FAILED $1, step: $(cat "$RESULT"), exit code $RC"
  t "Полный текст ошибки: $LOG. Никому не отправляй этот файл, в нём могут быть данные клиентов." \
    "Full error text: $LOG. Never send this file to anyone, it can contain client data."
}

# ---------- settings ----------

ask() { # <variable> <question> [hidden]: Enter keeps the old value
  local answer old=${!1}
  if [ $# = 3 ]; then old=${old:+$(t сохранено saved)}; stty -echo; fi
  read -rp "$2 [$old]: " answer
  if [ $# = 3 ]; then stty "$TTY"; echo; fi
  if [ -n "$answer" ]; then printf -v "$1" %s "$answer"; fi
}

save() { local name; for name in "${SETTINGS[@]}"; do printf '%s=%q\n' "$name" "${!name}"; done > "$ETC/settings.conf"; }

settings() { # asks again until the values are valid, so rejected values are never used. Ctrl-C ends the script and saves nothing
  local wrong="" place text
  t "Enter оставляет значение в скобках." "Enter keeps the value in brackets."
  ask S3_URL "$(t "Адрес S3 (https://...)" "S3 address (https://...)")"
  ask S3_REGION "$(t "Регион S3" "S3 region")"
  ask S3_BUCKET "$(t "Бакет S3" "S3 bucket")"
  ask S3_FOLDER "$(t "Папка в бакете" "Folder in the bucket")"
  ask S3_KEY "$(t "Ключ доступа S3 (access key)" "S3 access key")" hidden
  ask S3_SECRET "$(t "Секретный ключ S3 (secret key)" "S3 secret key")" hidden
  ask AGE_KEY "$(t "Открытый ключ age (age1..., без него нельзя делать копии)" "Public age key (age1..., needed for backups)")"
  [[ $S3_URL =~ ^https?://[^[:space:]]+$ ]] || wrong+=" $(t "адрес S3" "S3 address"),"
  [[ $S3_BUCKET =~ ^[a-z0-9][a-z0-9.-]+$ ]] || wrong+=" $(t бакет bucket),"
  [[ $S3_FOLDER =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || wrong+=" $(t папка folder),"
  [[ $S3_KEY =~ ^[[:graph:]]+$ && $S3_SECRET =~ ^[[:graph:]]+$ ]] || wrong+=" $(t "ключи S3" "S3 keys"),"
  [ -z "$AGE_KEY" ] || age -r "$AGE_KEY" < /dev/null > /dev/null 2>&1 || wrong+=" $(t "открытый ключ age" "public age key"),"
  if [ -n "$wrong" ]; then
    t "НЕ сохранено, исправь:${wrong%,}. Ctrl-C = выход." "NOT saved, please correct:${wrong%,}. Ctrl-C = stop."
    settings; return
  fi
  save
  place=$S3_BUCKET/$S3_FOLDER
  text="$SRANDOM $SRANDOM $SRANDOM" # new each time: only a real write can bring it back
  if ! LIMIT=20 s3 lsf "store:$place" > /dev/null 2> "$LOG"; then
    t "Сохранено, но S3 НЕ ответил. Проверь значения S3. Подробности: $LOG" \
      "Saved, but S3 did NOT answer. Check the S3 values. Details: $LOG"
  elif LIMIT=60 s3 rcat "store:$place/app-backup-test.txt" <<< "$text" 2>> "$LOG" &&
    [ "$(LIMIT=60 s3 cat "store:$place/app-backup-test.txt" 2>> "$LOG")" = "$text" ]; then
    t "Сохранено. Записал и прочитал файл в $place" "Saved. Wrote and read a file in $place"
  else
    t "Сохранено. S3 отвечает, но записать файл и прочитать его НЕ вышло: можно только восстанавливать. Подробности: $LOG" \
      "Saved. S3 answers, but writing a file and reading it back FAILED: only restore will work. Details: $LOG"
  fi
}

settings_menu() {
  local choice
  printf '  %s\n' "1  $(t "S3 и открытый ключ" "S3 and public key")" "2  $(t "Language: English" "Язык: русский")" "0  $(t Назад Back)"
  read -rp "$(t "Выбери: " "Choose: ")" choice
  case $choice in
    1) settings ;;
    2) MENU_LANG=$(t en ru); save ;;
  esac
}

s3() { # rclone with the saved settings, without a config file. With its default of 10 retries a dead S3 takes 12 minutes
  RCLONE_LOW_LEVEL_RETRIES=3 RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true \
    RCLONE_CONFIG_STORE_ENDPOINT=$S3_URL RCLONE_CONFIG_STORE_REGION=$S3_REGION \
    RCLONE_CONFIG_STORE_ACCESS_KEY_ID=$S3_KEY RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY=$S3_SECRET \
    timeout --foreground "${LIMIT:-0}" rclone "$@" # LIMIT: seconds, 0 = none
}

install_tools() {
  umask 022
  step "установка age и git из Ubuntu" "install age and git from Ubuntu"
  export NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive # do not restart services, do not ask
  apt-get update || echo "apt-get update had errors"
  apt-get install -y age unzip git
  if ! command -v rclone; then
    step "установка $RCLONE с rclone.org" "install $RCLONE from rclone.org"
    [ "$(uname -m)" = x86_64 ] || die "Только для x86_64. Установи rclone сам." "Only for x86_64. Install rclone yourself."
    mkdir -p "$WORK"
    curl -fsSL -o "$WORK/rclone.zip" "https://downloads.rclone.org/v1.76.0/$RCLONE.zip"
    echo "$RCLONE_SHA256  $WORK/rclone.zip" | sha256sum -c -
    unzip -q -j "$WORK/rclone.zip" "$RCLONE/rclone" -d "$WORK"
    install -m 755 "$WORK/rclone" /usr/local/bin/rclone
  fi
  t установлено installed > "$RESULT"
}

# ---------- the list of apps ----------

first_list() { # at the first start: the known apps whose folder is on this server
  local bot=/opt/remnawave-bedolaga-telegram-bot cabinet=/opt/bedolaga-cabinet
  echo "# [app]: small letters, digits, _. copy: folders to save. start: folders where docker compose runs."
  echo "# db: Postgres container. volumes: other Docker volumes to save. skip: folders to save empty. No spaces in names."
  if [ -d "$bot" ]; then
    printf '\n[bot]\ncopy = %s\nstart = %s\ndb = remnawave_bot_db\nvolumes = %s\nskip = %s\n' \
      "$bot $cabinet" "$bot" remnawave-bedolaga-telegram-bot_redis_data \
      "$bot/logs $bot/data/backups $bot/backups $cabinet/node_modules"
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
  [ "${#COPY[@]}" -gt 0 ] || die "[$1]: нет строки copy = /папка" "[$1] has no line: copy = /folder"
  for path in "${COPY[@]}" "${START[@]}" "${SKIP[@]}"; do # two levels at least: a failed restore removes these folders
    [[ $path =~ ^(/[._-]*[A-Za-z0-9][A-Za-z0-9._-]*){2,}$ ]] || die "[$1]: не полный путь: $path" "[$1]: not a full path like /opt/app: $path"
  done
}

in_db() { # <command>: runs in the database container, with the user and database of that container
  # shellcheck disable=SC2016 # the variables belong to the container
  docker exec -i "$DB" sh -c 'exec "$@" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"' sh "$@"
}

count_tables() {
  in_db psql -XAtc "select count(*) from pg_tables where schemaname not in ('pg_catalog', 'information_schema')"
}

# ---------- code from Git ----------

g() ( # git without the logins and settings of this server: what works here works on any server
  umask 022
  export HOME=/nonexistent GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=https:http:git
  exec timeout --foreground "$GIT_LIMIT" git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=120 -c core.quotePath=false "$@" 4<&- 9>&-
)

source_of() { # <folder>: its address in sources.conf, or nothing
  sed -nE 's/^\s*([^=[:space:]]+)\s*=\s*(\S+)\s*$/\1 \2/p' "$SOURCES" | awk -v folder="$1" '$1 == folder && !n++ { print $2 }'
}

add_source() { [ -n "$(source_of "$1")" ] || printf '\n%s = %s\n' "$1" "$2" >> "$SOURCES"; } # only an address that has just worked

shown() { # <address>: how it may appear on the screen
  if [[ $1 == *://*@* || $1 == *[?#]* ]]; then t "(в адресе есть логин или токен)" "(the address contains a login or a token)"; else
    echo "${1/#-/$(t "(адрес не указан)" "(no address)")}"
  fi
}

fetch_code() { # <address> <commit> <new folder>: this version without its history. Git checks the contents against the commit number
  [[ $1 =~ ^(https?|git)://[^@?#[:space:]]+$ && $2 =~ ^[0-9a-f]{40,64}$ ]] || return 1
  g init -q "$3" && g -C "$3" remote add origin "$1" && g -C "$3" fetch -q --depth 1 origin "$2" && g -C "$3" read-tree "$2" &&
    ! g -C "$3" ls-files -s | grep '^160000' && # submodules
    echo '* -text -ident -filter !working-tree-encoding' > "$3/.git/info/attributes" # compare and write bytes, convert nothing
}

changed_in() { # <folder> <git folder>: tracked files that differ or are missing
  g --git-dir="$2" --work-tree="$1" -C "$1" update-index -q --refresh > /dev/null || true
  g --git-dir="$2" --work-tree="$1" -C "$1" diff-files --name-only
}

same_as_git() { # <folder> <git folder>: the files that Git can give back exactly. Never .env and Compose files: those are always stored
  changed_in "$1" "$2" > "$WORK/stored" &&
    find "$1" -ignore_readdir_race -path "$1/.git" -prune -o ! -type d \
      ! \( -type f -uid 0 -gid 0 \( -perm 644 -o -perm 755 \) \) -printf '%P\n' >> "$WORK/stored" &&
    g --git-dir="$2" ls-files > "$WORK/tracked" || return 1
  LC_ALL=C grep -avxF -f "$WORK/stored" "$WORK/tracked" |
    LC_ALL=C grep -avE '^"|[[:space:]]$|^(\.env[^/]*|(docker-)?compose[^/]*\.ya?ml)$' || [ $? = 1 ]
}

put_code() { # <folder> <commit> <branch> <list>: the downloaded .git and the files of the list
  local git=(g --git-dir="$1/.git" --work-tree="$1" -C "$1")
  mv "$WORK/code$1/.git" "$1/.git"
  "${git[@]}" checkout-index -q -f --stdin < "$4"
  changed_in "$1" "$1/.git" > "$WORK/missing"
  if grep -xF -f "$4" "$WORK/missing"; then return 1; fi # every file of the list must be there now
  rm "$1/.git/info/attributes"
  if [ "$3" = - ]; then "${git[@]}" update-ref --no-deref HEAD "$2"; else
    "${git[@]}" symbolic-ref HEAD "refs/heads/$3"
    "${git[@]}" update-ref HEAD "$2"
    "${git[@]}" config "branch.$3.remote" origin
    "${git[@]}" config "branch.$3.merge" "refs/heads/$3"
  fi
  chown -R --reference="$1" "$1/.git"
}

# ---------- backup ----------

read_code() { # <folder>: fills COMMIT BRANCH URL from its .git; the line in sources.conf wins
  COMMIT=$(g --git-dir="$1/.git" rev-parse HEAD) || COMMIT=unknown
  BRANCH=$(g --git-dir="$1/.git" symbolic-ref -q --short HEAD) || BRANCH=-
  URL=$(source_of "$1")
  [ -n "$URL" ] || URL=$(g --git-dir="$1/.git" config --get remote.origin.url) || URL=-
}

store_whole() { # <folder> <commit> <address>
  say "$1: версию ${2:0:8} не удалось полностью скачать с $(shown "$3"). Папка сохранена целиком." \
    "$1: version ${2:0:8} could not be downloaded completely from $(shown "$3"). The folder is stored whole."
}

backup_app() { # <app>
  local dir ids path name volume tables="" skip=() code=() files i list rc=(0 0) COMMIT BRANCH URL
  step "чтение списка" "read the list"
  load_app "$1" "$APPS"
  mkdir -p "$WORK/app-backup"
  printf '\n[%s]\ncopy = %s\nstart = %s\ndb = %s\nvolumes = %s\nskip = %s\n' "$1" "${COPY[*]}" "${START[*]}" \
    "$DB" "${VOLUMES[*]}" "${SKIP[*]}" > "$WORK/app-backup/app.conf"

  for path in "${COPY[@]}"; do
    [ -e "$path/.git" ] || continue
    step "скачивание кода для сравнения: $path" "download the code to compare: $path"
    read_code "$path"
    if fetch_code "$URL" "$COMMIT" "$WORK/code$path"; then code+=("$path $COMMIT $BRANCH $URL"); else store_whole "$path" "$COMMIT" "$URL"; fi
  done

  step "запись контейнеров, томов и версий" "note containers, volumes and versions"
  printf 'app %s\nserver %s\ncreated %s\n' "$1" "$SERVER" "$(date -u +%FT%TZ)" > "$NOTE"
  for dir in "${START[@]}"; do
    ids=$(docker container ls -aq --filter "label=com.docker.compose.project.working_dir=$dir")
    [ -n "$ids" ] || die "Нет контейнеров из $dir. Запусти там приложение один раз, потом делай копию." \
      "No containers of $dir. Start the app there once, then back it up."
    xargs docker container inspect -f 'project {{index .Config.Labels "com.docker.compose.project"}}
container {{slice .Name 1}}
image {{.Config.Image}} {{.Image}}{{range .Mounts}}{{if eq .Type "volume"}}
volume {{.Name}}{{end}}{{end}}' <<< "$ids" >> "$NOTE"
    xargs docker container inspect -f '{{.Image}}' <<< "$ids" | sort -u |
      xargs docker image inspect -f 'digest {{.Id}} {{.RepoDigests}}' >> "$NOTE" || echo "digest unknown" >> "$NOTE"
  done

  if [ -n "$DB" ]; then
    step "дамп базы" "dump the database"
    in_db pg_dump -Fc > "$WORK/app-backup/db.dump"
    docker exec -i "$DB" pg_restore --list < "$WORK/app-backup/db.dump" > /dev/null
    tables=$(count_tables)
    echo "tables $tables" >> "$NOTE"
  fi

  step "копирование томов" "copy the volumes" # tar: 1 = a file changed while it was read, normal for a running app
  for volume in "${VOLUMES[@]}"; do
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
    tar -C "$path" --numeric-owner -cf "$WORK/app-backup/volume-$volume.tar" . || [ $? = 1 ]
  done

  step "упаковка и шифрование" "pack and encrypt"
  for path in "${SKIP[@]}"; do [ "${path##*/}" = .git ] || skip+=(--exclude="${path#/}/*"); done
  : > "$WORK/left-out"
  for i in "${!code[@]}"; do
    read -r path COMMIT BRANCH URL <<< "${code[i]}"
    list=$WORK/app-backup/code${path//\//%}.list
    if same_as_git "$path" "$WORK/code$path/.git" > "$list"; then
      echo "${code[i]}" >> "$CODE"
      sed "s|^|${path#/}/|" "$list" >> "$WORK/left-out"
      skip+=(--exclude="${path#/}/.git")
      add_source "$path" "$URL"
    else
      rm "$list"
      store_whole "$path" "$COMMIT" "$URL"
    fi
  done
  name="$SERVER-$1-$(date -u +%Y%m%d-%H%M%S).tar.gz.age"
  tar --numeric-owner --anchored "${skip[@]}" --no-wildcards -X "$WORK/left-out" -czf - -C "$WORK" app-backup -C / "${COPY[@]#/}" |
    age -r "$AGE_KEY" > "$STORE/$name.part" || rc=("${PIPESTATUS[@]}")
  [ "${rc[1]}" = 0 ] || die "Не удалось зашифровать копию. Верный ли открытый ключ age?" \
    "The backup could not be encrypted. Is the public age key right?"
  [ "${rc[0]}" -le 1 ] || die "Не все папки из списка удалось прочитать." "Not all folders of the list could be read."
  [ "${rc[0]}" = 0 ] || say "(часть файлов менялась во время чтения, для работающего приложения это нормально)" \
    "(some files changed while they were read, normal for a running app)"
  mv "$STORE/$name.part" "$STORE/$name"
  files=("$STORE/$SERVER-$1-"*.tar.gz.age) # sorted by name = by time
  for ((i = 0; i < ${#files[@]} - KEEP; i++)); do rm -f "${files[i]:?}"; done

  step "загрузка в S3" "upload to S3"
  s3 copyto "$STORE/$name" "store:$S3_BUCKET/$S3_FOLDER/$name"
  printf '%s, %s\n  %s\n  %s\n' "$(size "$(stat -c %s "$STORE/$name")")${tables:+, $tables $(t таблиц tables)}" "$(took)" \
    "$(t "в S3" "in S3"): $S3_BUCKET/$S3_FOLDER/$name" "$(t "на сервере" "on this server"): $STORE" > "$RESULT"
}

backup() { # [app]: one or all
  local app
  FAILED=1
  if [ -z "$S3_BUCKET" ] || [ -z "$AGE_KEY" ]; then
    t "Сначала заполни настройки: S3 и открытый ключ age." "Fill in the settings first: S3 and public age key."
    return
  fi
  if [ -z "$(list_apps)" ]; then t "Список приложений пуст: $APPS" "The list of apps is empty: $APPS"; return; fi
  : > "$LOG"
  FAILED=0
  for app in ${1:-$(list_apps)}; do
    attempt "$app" backup_app
    if [ "$RC" != 0 ]; then FAILED=1; fi
  done
}

# ---------- restore ----------

ask_key() { # at every restore, so that nobody pastes the key where no hidden question waits for it
  # The whole saved key file may be pasted: comments and empty lines are skipped, all after the key is thrown away
  local line=""
  stty -echo
  t "Вставь закрытый ключ age, строку AGE-SECRET-KEY-1..., и нажми Enter. На экране его не видно. Ctrl-C = выход." \
    "Paste the private age key, the line AGE-SECRET-KEY-1..., and press Enter. It stays invisible. Ctrl-C = stop."
  while read -r line && [[ $line == \#* || -z $line ]]; do :; done
  while read -r -n 1000 -t 1 _; do :; done
  stty "$TTY"
  KEY=${line//[[:space:]]/}
  [[ $KEY =~ ^AGE-SECRET-KEY-1[0-9A-Z]{58}$ ]]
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
  say "удаляю всё, что создало это восстановление" "remove what this restore has created"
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
  if left=$(existing) && [ -z "$left" ]; then say "Всё удалено. Восстановление можно повторить." "All removed. Restore can be repeated."; else
    say "Удалить удалось НЕ всё. Перед новой попыткой переустанови этот сервер." \
      "NOT all could be removed. Reinstall this server before the next try."
  fi
  clean_work
}

restore_app() { # <app>, from FILE
  local left dir i path commit branch url own volume code=() tables="" answer="" summary
  step "скачивание из S3" "download from S3"
  mkdir -p "$WORK"
  s3 copyto "store:$S3_BUCKET/$S3_FOLDER/$FILE" "$WORK/$FILE"

  step "расшифровка и проверка всего файла" "decrypt and check the whole file"
  unlock | tar -C "$WORK" -xz app-backup ||
    die "Неверный ключ, или файл повреждён. Ничего не изменено." "Wrong key, or the file is damaged. Nothing was changed."

  step "проверка, что этого приложения на сервере ещё нет" "check that this app is not on the server yet"
  load_app "$1" "$WORK/app-backup/app.conf"
  left=$(existing) || die "Docker не отвечает. Ничего не изменено." "Docker does not answer. Nothing was changed."
  [ -z "$left" ] || die "Уже есть на сервере, ничего не изменено: ${left//$'\n'/, }" "Already here, nothing was changed: ${left//$'\n'/, }"

  if [ -e "$CODE" ]; then mapfile -t code < "$CODE"; fi # old backups and folders without Git have no such list
  for i in "${!code[@]}"; do
    read -r path commit branch url <<< "${code[i]}"
    step "скачивание кода: $path" "download the code: $path"
    own=$(source_of "$path")
    url=${own:-$url}
    fetch_code "$url" "$commit" "$WORK/code$path" || die "Ничего не изменено. Код $path, версия ${commit:0:8}, не скачивается с $(shown "$url").
  Чтобы взять его с другого адреса, например из своего форка, впиши в $SOURCES строку и восстанови ещё раз:
  $path = https://..." "Nothing was changed. The code of $path, version ${commit:0:8}, cannot be downloaded from $(shown "$url").
  To use another address, for example your fork, put this line into $SOURCES and restore again:
  $path = https://..."
    code[i]="$path $commit $branch $url"
  done

  trap undo_restore EXIT # from here on a failure or Ctrl-C removes what was created
  step "распаковка папок" "unpack the folders"
  unlock | tar -C / --numeric-owner -xzp "${COPY[@]#/}"
  for i in "${!code[@]}"; do
    read -r path commit branch url <<< "${code[i]}"
    put_code "$path" "$commit" "$branch" "$WORK/app-backup/code${path//\//%}.list"
  done

  step "сборка и создание контейнеров" "build and create the containers" build
  for dir in "${START[@]}"; do
    cd "$dir"
    docker compose create --build || die "Не создано. Если нужна сеть другого приложения, сначала восстанови его." \
      "Not created. If it uses the network of another app, restore that app first."
  done
  cd /

  step "заполнение томов" "fill the volumes"
  for volume in "${VOLUMES[@]}"; do
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
    tar -C "$path" --numeric-owner -xpf "$WORK/app-backup/volume-$volume.tar"
  done

  if [ -n "$DB" ]; then
    step "запуск только базы" "start only the database"
    docker start "$DB"
    SECONDS=0 # ask over the network port: during its first setup Postgres answers only locally
    until in_db pg_isready -q -h 127.0.0.1; do
      [ "$SECONDS" -lt 120 ] || die "База не отвечает уже 2 минуты." "The database did not answer for 2 minutes."
      sleep 1
    done
    step "загрузка базы" "load the database"
    in_db pg_restore --single-transaction --exit-on-error < "$WORK/app-backup/db.dump"
    tables=$(count_tables)
    grep -qx "tables $tables" "$NOTE" || die "Неверное число таблиц: $tables." "Wrong number of tables: $tables."
    docker stop "$DB"
  fi

  trap clean_work EXIT # everything is in place, from here on nothing is removed
  grep -qxF "[$1]" "$APPS" || cat "$WORK/app-backup/app.conf" >> "$APPS"
  for i in "${code[@]}"; do read -r path _ _ url <<< "$i"; add_source "$path" "$url"; done
  summary="${tables:+, $tables $(t таблиц tables)}, $(took)"
  echo "$(t "на месте, не запущено" "in place, not started")$summary" > "$RESULT"
  [ "${#START[@]}" -gt 0 ] || return 0
  ticker_off
  printf '%s ' "$(t "Запустить $1 сейчас? Только если старая копия выключена. Напиши start, или нажми Enter, чтобы не запускать:" \
    "Start $1 now? Only if the old copy is off. Type start, or press Enter to leave it stopped:")" >&3
  read -r answer <&4 || answer=""
  if [ "$answer" != start ]; then
    say "Не запущено. Чтобы запустить позже:" "Not started. To start it later:"
    for dir in "${START[@]}"; do say "cd $dir && docker compose up -d" "cd $dir && docker compose up -d"; done
    return 0
  fi
  step "запуск" "start"
  for dir in "${START[@]}"; do
    cd "$dir"
    docker compose up -d
  done
  echo "$(t "на месте и запущено" "in place and started")$summary" > "$RESULT"
}

restore() {
  local files i number time bytes name app
  if [ "$S3_STATE" = none ]; then settings; look; fi
  if [ "$S3_STATE" != ok ]; then
    t "S3 не ответил. Проверь настройки. Подробности: $LOG" "S3 did not answer. Check the settings. Details: $LOG"
    return
  fi
  if [ -z "$FOUND" ]; then t "В S3 ещё нет копий." "There are no backups in S3 yet."; return; fi
  : > "$LOG"
  mapfile -t files < <(sed -n 1,30p <<< "$FOUND")
  t "Последние копии в S3 (время UTC):" "The newest backups in S3 (time in UTC):"
  for i in "${!files[@]}"; do
    read -r time bytes name <<< "${files[i]}"
    app=${name%-*-*} # server-app-date-time.tar.gz.age -> server-app
    printf '  %2d  %-5s %s %9s  %s\n' "$((i + 1))" "${app##*-}" "$(when "$time")" "$(size "$bytes")" "${app%-*}"
  done
  read -rp "$(t "Номер: " "Number: ")" number
  if ! [[ $number =~ ^[1-9][0-9]?$ && $number -le ${#files[@]} ]]; then t "Такого номера нет." "There is no such number."; return; fi
  FILE=${files[number - 1]##* }
  until ask_key; do t "Это не закрытый ключ age." "This is not a private age key."; done
  app=${FILE%-*-*}
  attempt "${app##*-}" restore_app
  KEY=""
}

# ---------- menu ----------

when() { echo "${1:0:4}-${1:4:2}-${1:6:2} ${1:9:2}:${1:11:2}"; } # 20261225-191157 -> 2026-12-25 19:11

size() { numfmt --to=iec-i --suffix=B "$1" | sed -E 's/[KMGT]?i?B$/ &/'; }

look() { # asks S3 for its list. FOUND: the newest first, <date-time> <bytes> <file>
  local list
  FOUND="" S3_STATE=none
  [ -n "$S3_BUCKET" ] || return 0
  S3_STATE=silent
  list=$(LIMIT=20 s3 lsf --files-only --format sp --separator ' ' "store:$S3_BUCKET/$S3_FOLDER" 2>> "$LOG") || return 0
  S3_STATE=ok
  FOUND=$(sed -nE 's/^([0-9]+) ([A-Za-z0-9-]+-[a-z0-9_]+-([0-9]{8}-[0-9]{6})\.tar\.gz\.age)$/\3 \1 \2/p' <<< "$list" | sort -k1,1r -k3,3r)
}

status() { # what is set up, and the newest backup of every app of this server
  local place=$S3_BUCKET/$S3_FOLDER key="${AGE_KEY:0:8}...${AGE_KEY: -4}" app line time bytes
  printf '\n%s %s\n' "$(t "app-backup, сервер" "app-backup, server")" "$SERVER"
  case $S3_STATE in
    none) t "  S3    не настроен, пункт 3" "  S3    not set up, choose 3" ;;
    ok) t "  S3    $place   отвечает" "  S3    $place   answers" ;;
    *) t "  S3    $place   НЕ отвечает. Подробности: $LOG" "  S3    $place   does NOT answer. Details: $LOG" ;;
  esac
  if [ -n "$AGE_KEY" ]; then t "  Ключ  $key" "  Key   $key"; else
    t "  Ключ  не задан: восстановить можно, делать копии нельзя" "  Key   not set: restore works, backups do not"
  fi
  [ -n "$(list_apps)" ] || t "  Список приложений пуст: $APPS" "  The list of apps is empty: $APPS"
  for app in $(list_apps); do
    if [ "$S3_STATE" != ok ]; then line=$(t "неизвестно без S3" "unknown without S3"); else
      line=$(grep -m1 -E " $SERVER-$app-[0-9]{8}-[0-9]{6}\." <<< "$FOUND") || line=""
      read -r time bytes _ <<< "$line"
      if [ -n "$line" ]; then line="$(when "$time") UTC   $(size "$bytes")"; else line=$(t "копии ещё нет" "no backup yet"); fi
    fi
    printf '  %-5s %s\n' "$app" "$line"
  done
}

# ---------- start ----------

if [ "$EUID" != 0 ]; then t "Запусти от root: sudo bash $0" "Run it as root: sudo bash $0"; exit 1; fi
if [ "${1:-backup}" != backup ]; then sed -n '2,11p' "$0"; exit 2; fi
for name in "${SETTINGS[@]}"; do printf -v "$name" ''; done
# shellcheck source=/dev/null
if [ -e "$ETC/settings.conf" ]; then . "$ETC/settings.conf"; fi
if [ "$MENU_LANG" != en ]; then MENU_LANG=ru; fi
if ! docker compose version > /dev/null; then t "Сначала установи Docker с compose." "Install Docker with the compose plugin first."; exit 1; fi
exec 9> /run/app-backup.lock
if ! flock -n 9; then t "app-backup уже запущен." "app-backup is already running."; exit 1; fi
install -d -m 700 "$ETC" "$STORE"
clean_work # only a power cut leaves something there
SERVER=$(hostname -s)
SERVER=${SERVER//[^A-Za-z0-9-]/-}
if [ ! -e "$APPS" ]; then first_list > "$APPS"; fi
[ -e "$SOURCES" ] || echo "# Where the code of a folder comes from, for example your own fork: /folder = https://address" > "$SOURCES"
if ! command -v age > /dev/null || ! command -v rclone > /dev/null || ! command -v git > /dev/null; then
  attempt tools install_tools
  if [ "$RC" != 0 ]; then exit 1; fi
fi
if [ "${1:-}" = backup ]; then
  backup "${2:-}"
  exit "$FAILED"
fi

if ! TTY=$(stty -g); then t "Меню нужен терминал. Без него: bash $0 backup" "The menu needs a terminal. Without one: bash $0 backup"; exit 1; fi
trap 'stty "$TTY"' EXIT # after Ctrl-C at a hidden question the keyboard must be visible again
while true; do
  look
  status
  printf '  %s\n' "1  $(t "Сделать копию" "Back up now")" "2  $(t Восстановить Restore)" "3  $(t Настройки Settings)" "0  $(t Выход Exit)"
  read -rp "$(t "Выбери: " "Choose: ")" choice || exit 0
  case $choice in
    1) read -rp "$(t "Какое приложение? Enter = все: " "Which app? Enter = all: ")" choice; backup "$choice" ;;
    2) restore ;;
    3) settings_menu ;;
    0) exit 0 ;;
  esac
done
