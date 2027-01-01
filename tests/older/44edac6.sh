#!/usr/bin/env bash
# app-backup: backs up Docker apps to S3 and puts them back on a new server.
#
# An app = its folders (Compose file, .env, own files) + a dump of its Postgres database.
# Backup  = folders + dump in one file, encrypted with your public age key, uploaded to S3.
#           Code that comes from Git is not stored, only its address and version.
# Restore = folders back to the same places, code from Git, the same images, "docker compose create", load the dump, start.
#
#   app-backup               menu
#   app-backup backup        back up all apps of the list, no questions
#   app-backup backup bot    back up one app
#   app-backup night         what the schedule starts
# shellcheck disable=SC2013,SC2016,SC2032,SC2033 # words, not lines; templates of Docker; undo_restore has a docker() of its own
set -euo pipefail
shopt -s inherit_errexit nullglob
umask 077
export HOME=/root

VERSION=1.1
PROGRAM=/usr/local/sbin/app-backup # the schedule starts it there, the update replaces it there
GITHUB=https://raw.githubusercontent.com/SlopMole/app-backup/main/app-backup.sh # only tested versions
ETC=/etc/app-backup             # settings.conf, apps.conf (the list of apps), sources.conf
APPS=$ETC/apps.conf
SOURCES=$ETC/sources.conf       # where the code of a folder comes from, one line per folder
STORE=/var/backups/app-backup   # the last encrypted files of every app, and code from Git for comparison, see keep_code
WORK=$STORE/work                # unencrypted; exists only while a backup or restore runs
NOTE=$WORK/app-backup/note.txt  # goes into every backup: versions, names of containers and volumes
CODE=$WORK/app-backup/code.txt  # goes into the backup if folders come from Git: <folder> <commit> <branch> <address>
LOG=$STORE/last-error.log       # full texts of the last run; can contain client data
RESULT=$STORE/.result           # the current step, or the summary after success
SETTINGS=(MENU_LANG S3_URL S3_REGION S3_BUCKET S3_FOLDER S3_KEY S3_SECRET AGE_KEY APPS_SEEN COPIES NIGHT_OFF) # APPS_SEEN: see remember. COPIES: how many of every app stay in STORE
UNIT=/etc/systemd/system/app-backup # .service and .timer. Only systemd knows if the schedule is on, and when it runs
ALARM=/etc/profile.d/app-backup.sh  # the red line at the login after a night that went wrong. The page shows its first line
NIGHT=""                        # the start of a night run
MENU_LANG=ru                    # ru or en
GIT_LIMIT=600                   # seconds for one download of code
IDLE=1800                       # seconds without a key, then the menu ends by itself and gives the lock back
BYTES='* -text -ident -filter !working-tree-encoding' # tells Git to compare and write bytes, and to convert nothing
RCLONE=rclone-v1.76.0-linux-amd64
RCLONE_SHA256=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
KEY=""   # the private age key: only in this variable, only while one restore runs
TTY=""   # the settings of the terminal, only in the menu
TICKER="" # the process that shows the time of a step
HEADING="" # what attempt() writes above its steps, if it is more than the name of the app

exec 3>&1 4<&0 # 3 = the operator's screen, 4 = the keyboard. Inside attempt() everything else goes to the log

t() { if [ "$MENU_LANG" = en ]; then echo "$2"; else echo "$1"; fi; } # <Russian> <English>

say() { ticker_off "•"; echo "  $(t "$@")" >&3; }

die() { ticker_off "${R}✘$N"; say "$@"; exit 1; }

step() { # <Russian> <English> [build]: shown, remembered for the FAILED line, and watched until something else is said
  local me=$BASHPID text size
  text=$(t "$@")
  size=$(stat -c %s "$LOG")
  echo "$text" > "$RESULT" # first, so that Ctrl-C right after the line on the screen names the right step
  ticker_off
  LAST=$text
  [ -n "$FACE" ] || echo "  $text" >&3
  if [ -t 3 ]; then ticker "$me" "$text" "$size" "${3:-}" 4<&- 9>&- & TICKER=$!; fi
}

ticker() { # <process of the step> <text> <size of the log at the start> [build]: only in a terminal, on one line
  local began=$EPOCHSECONDS now="" time="" last="" room=45 pause=5 i=0 signs=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  if [ -n "$FACE" ]; then
    pause=0.1
    fit "$2" "$((FACE - 14))" # a line that wraps would be written anew ten times a second
    room=$((FACE - 15 - LETTERS)); [ "$room" -gt 0 ] || room=0
  fi
  exec 5<> <(:) # nothing ever comes from here: "read" is a sleep that leaves no process behind
  while read -rt "$pause" -u 5 || kill -0 "$1"; do
    if [ "$now" != "$EPOCHSECONDS" ]; then
      now=$EPOCHSECONDS time=$(took "$began")
      # Only the build shows its last line. Other steps can write client data to the log
      [ "${4:-}" != build ] || last=$(tail -c "+$(($3 + 1))" "$LOG" | grep -a . | tail -n 1 | tr -cd '[:print:]') || true
      last=${last:0:room}
    fi
    if [ -z "$FACE" ]; then printf '\r\e[K  %s: %s%s' "$2" "$time" "${last:+, $last}" >&3; else
      printf '\r\e[K  %s %s  %s' "$G${signs[i++ % 10]}$N" "$FIT" "$D$time${last:+  $last}$N" >&3
    fi
  done
}

ticker_off() { # [sign]: the moving line ends. With colours it stays as "✔ step", or with this sign; "none" = nothing stays
  [ -n "$TICKER" ] || return 0
  { kill "$TICKER"; wait "$TICKER"; } || true
  TICKER=""
  printf '\r\e[K' >&3 || true
  [ -z "$FACE" ] || [ "${1:-}" = none ] || echo "  ${1:-${G}✔$N} $LAST" >&3 || true
}

took() { # [start]: the time since then, or since the start of attempt()
  local seconds=$((EPOCHSECONDS - ${1:-$BEGAN}))
  if [ "$seconds" -lt 60 ]; then echo "$seconds $(t с s)"; else echo "$((seconds / 60)) $(t мин min)"; fi
}

clean_work() { if [ $? = 0 ]; then ticker_off; else ticker_off "${R}✘$N"; fi; rm -rf /var/backups/app-backup/work /var/backups/app-backup/*.part; }

attempt() { # <function> [app]: any failing command ends the function. Never call attempt after "if", "&&" or "||"
  echo "$B${HEADING:-$TITLE}:$N"
  HEADING=""
  BEGAN=$EPOCHSECONDS
  set +e
  (
    set -e
    exec < /dev/null >> "$LOG" 2>&1
    trap clean_work EXIT
    trap 'exit 130' INT TERM HUP
    "$@"
  )
  RC=$?
  set -e
  if [ "$RC" = 0 ]; then echo "${G}OK$N $TITLE: $(cat "$RESULT")"; return; fi
  t "${R}ОШИБКА$N $TITLE, шаг: $(cat "$RESULT"), код $RC" "${R}FAILED$N $TITLE, step: $(cat "$RESULT"), exit code $RC"
  t "Полный текст ошибки: $LOG. Никому не отправляй этот файл, в нём могут быть данные клиентов." \
    "Full error text: $LOG. Never send this file to anyone, it can contain client data."
}

# ---------- the face ----------

face() { # frame, colours and a cursor only in a terminal that can show them. Everywhere else the same words come as plain lines
  local rows columns
  FACE="" R="" G="" Y="" D="" B="" SEL="" N=""
  if ! [ -t 0 ] || ! [ -t 1 ] || [ "${TERM:-dumb}" = dumb ]; then return; fi
  read -r rows columns < <(stty size)
  if [ "$rows" -lt 16 ] || [ "$columns" -lt 40 ]; then return; fi
  FACE=$columns N=$'\e[0m' SEL=$'\e[7m'
  if [ -z "${NO_COLOR:-}" ]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' D=$'\e[90m' B=$'\e[1m' SEL=$'\e[42;30m'; fi
}

letters() { # <text>: LETTERS = how many. printf and ${#} can count bytes, a Russian letter has two
  local LC_ALL=C text
  text=${1//[$'\x80'-$'\xbf']/}
  LETTERS=${#text}
}

fit() { # <text> <columns>: FIT = as much of it as there is room for
  FIT=$1
  letters "$FIT"
  while [ "$LETTERS" -gt "$2" ]; do FIT=${FIT%?}; letters "$FIT"; done
}

row() { ROWS+=("$1" "$2" "${3:-}"); } # <name> <value> [colour]: one line of the next box

box() { # <title>: the rows in a frame, or without it if the terminal is too narrow
  local i left=0 wide bar side="" end="" gap fill=0
  letters "$1  v$VERSION"; wide=$LETTERS
  for ((i = 0; i < ${#ROWS[@]}; i += 3)); do letters "${ROWS[i]}"; if [ "$LETTERS" -gt "$left" ]; then left=$LETTERS; fi; done
  for ((i = 0; i < ${#ROWS[@]}; i += 3)); do
    letters "${ROWS[i + 1]}"; if [ "$((left + 2 + LETTERS))" -gt "$wide" ]; then wide=$((left + 2 + LETTERS)); fi
  done
  if [ -n "$FACE" ] && [ "$((wide + 4))" -le "$FACE" ]; then side="${G}│$N " end=" ${G}│$N"; printf -v bar '%*s' "$((wide + 2))" ""; bar=${bar// /─}; fi
  letters "$1  v$VERSION"
  [ -z "$side" ] || { fill=$((wide - LETTERS)); echo "${G}╭$bar╮$N"; }
  printf '%s%s  %s%*s%s\n' "$side" "$G$B$1$N" "${D}v$VERSION$N" "$fill" "" "$end"
  [ -z "$side" ] || echo "${G}├$bar┤$N"
  for ((i = 0; i < ${#ROWS[@]}; i += 3)); do
    letters "${ROWS[i]}"; gap=$((left + 2 - LETTERS))
    letters "${ROWS[i + 1]}"; [ -z "$side" ] || fill=$((wide - left - 2 - LETTERS))
    printf '%s%s%*s%s%*s%s\n' "$side" "$D${ROWS[i]}$N" "$gap" "" "${ROWS[i + 2]}${ROWS[i + 1]}$N" "$fill" "" "$end"
  done
  [ -z "$side" ] || echo "${G}╰$bar╯$N"
  ROWS=()
}

menu() { # <number under the cursor> <"number|text|colour", or "" for a gap> ...: sets CHOICE. A digit only moves the cursor, or the Enter behind it would answer the next question
  local at=$1 i key keys="" text colour drawn=""
  shift
  for i; do keys+=${i%%|*}; done
  [ -z "$FACE" ] || { stty -echo -icanon; printf '\e[?25l'; }
  while true; do
    [ -z "$drawn" ] || printf '\e[%dA' "$drawn"
    for i; do
      IFS='|' read -r key text colour <<< "$i"
      if [ -z "$key" ]; then echo
      elif [ -n "$FACE" ] && [ "$key" = "$at" ]; then printf '\r\e[K%s %s %s. %s %s\n' "${G}▸$N" "$SEL" "$key" "$text" "$N"
      else printf '%s   %s\n' "${FACE:+$'\r\e[K'}" "$colour$key. $text$N"; fi
    done
    drawn=$(($# + 2))
    if [ -z "$FACE" ]; then
      echo
      read -rt "$IDLE" -p "$(t "Выбери: " "Choose: ")" CHOICE || exit 0
      if IFS= read -rsN 1 -t 0.1 _; then drop 0.3; CHOICE=""; fi # more than one line: something was pasted, none of it counts
      return
    fi
    printf '\n\r\e[K   %s\n' "$D$(t "↑/↓ или цифра, потом Enter" "↑/↓ or a number, then Enter")$N"
    IFS= read -rsN 1 -t "$IDLE" key || exit 0
    IFS= read -rsN 1000 -t 0.03 text || true
    text=$key$text
    while [[ $text == $'\e'[[O][AB]* ]]; do # an arrow, or several while the key is held down
      i=${keys%%"$at"*}; i=${#i}
      if [ "${text:2:1}" = A ]; then i=$((i + ${#keys} - 1)); else i=$((i + 1)); fi
      at=${keys:i % ${#keys}:1} text=${text:3}
    done
    case $text in
      [0-9] | [0-9]$'\n') at=${text:0:1} ;; # a number that is not there takes the cursor away, and Enter does nothing
      ??*) drop 0.3; text="" ;; # pasted into the menu: none of it counts
    esac
    [[ $text != *$'\n' || $keys != *"$at"* ]] || break
  done
  stty "$TTY"
  printf '\e[?25h\n'
  CHOICE=$at
}

leave() { # at every end of the menu, also after Ctrl-C at a hidden question: keyboard and cursor are visible again
  ticker_off none
  stty "$TTY" || true
  [ -z "$FACE" ] || printf '\e[?25h' || true
}

# ---------- settings ----------

drop() { while read -r -n 1000 -t "$1" _; do :; done; } # <seconds>: forgets what is typed or pasted, until nothing comes for so long

ask() { # <variable> <question> [hidden]: Enter keeps the old value
  local answer old=${!1}
  if [ $# = 3 ]; then old=${old:+$(t сохранено saved)}; stty -echo; fi
  read -rp "$2 [$old]: " answer
  drop 0.5 # the rest of a longer paste, like a whole key file, must not answer the next question
  if [ $# = 3 ]; then stty "$TTY"; echo; fi
  if [ -n "$answer" ]; then printf -v "$1" %s "$answer"; fi
}

place() { echo "$S3_BUCKET${S3_FOLDER:+/$S3_FOLDER}"; } # where the backups lie: the bucket, or a folder in it

load() { # A new setting never gets a name that an older version uses for itself, like KEEP: after a way back that one would believe the file
  local name
  for name in "${SETTINGS[@]}"; do printf -v "$name" ''; done
  COPIES=3 # if the file has no line for it. What stands there is never replaced by a guess, see limited
  # shellcheck source=/dev/null
  if [ -e "$ETC/settings.conf" ]; then . "$ETC/settings.conf"; fi
  if [ "$MENU_LANG" != en ]; then MENU_LANG=ru; fi
  S3_FOLDER=${S3_FOLDER%/} # saved by an earlier version
}

save() { # complete or not at all: find_apps saves without anybody watching
  local name; for name in "${SETTINGS[@]}"; do printf '%s=%q\n' "$name" "${!name}"; done > "$ETC/settings.new"
  mv "$ETC/settings.new" "$ETC/settings.conf"
}

settings() { # asks again until the values are valid, so rejected values are never used. Ctrl-C ends the script and saves nothing
  local wrong="" place text key=$AGE_KEY
  t "Enter оставляет значение в скобках. Ключи при вводе не видны." "Enter keeps the value in brackets. Keys stay invisible while you type."
  ask S3_URL "$(t "Адрес S3 (https://...)" "S3 address (https://...)")"
  ask S3_REGION "$(t "Регион S3" "S3 region")"
  ask S3_BUCKET "$(t "Бакет S3" "S3 bucket")"
  ask S3_FOLDER "$(t "Папка в бакете (/ = без папки)" "Folder in the bucket (/ = no folder)")"
  ask S3_KEY "$(t "Ключ доступа S3 (access key)" "S3 access key")" hidden
  ask S3_SECRET "$(t "Секретный ключ S3 (secret key)" "S3 secret key")" hidden
  ask AGE_KEY "$(t "Открытый ключ age (age1..., без него нельзя делать копии)" "Public age key (age1..., needed for backups)")" hidden
  while [[ $S3_FOLDER == */ ]]; do S3_FOLDER=${S3_FOLDER%/}; done
  [[ $S3_URL =~ ^https?://[^[:space:]]+$ ]] || wrong+=" $(t "адрес S3" "S3 address"),"
  [[ $S3_BUCKET =~ ^[a-z0-9][a-z0-9.-]+$ ]] || wrong+=" $(t бакет bucket),"
  [[ $S3_FOLDER =~ ^([A-Za-z0-9][A-Za-z0-9._/-]*)?$ ]] || wrong+=" $(t папка folder),"
  [[ $S3_KEY =~ ^[[:graph:]]+$ && $S3_SECRET =~ ^[[:graph:]]+$ ]] || wrong+=" $(t "ключи S3" "S3 keys"),"
  [ -z "$AGE_KEY" ] || { [[ $AGE_KEY == age1* ]] && age -r "$AGE_KEY" < /dev/null > /dev/null 2>&1; } ||
    { wrong+=" $(t "открытый ключ age" "public age key"),"; AGE_KEY=$key; } # it could be the private key, so it is forgotten
  if [ -n "$wrong" ]; then
    t "НЕ сохранено, исправь:${wrong%,}. Ctrl-C = выход." "NOT saved, please correct:${wrong%,}. Ctrl-C = stop."
    settings; return
  fi
  save
  place=$(place)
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

limited() { [[ $COPIES =~ ^[1-9][0-9]?$ ]]; } # only then old copies on this server are removed. 0, or a value that makes no sense: all stay

settings_menu() {
  local number=$COPIES text=$COPIES colour=""
  if [ "$COPIES" = 0 ]; then text=$(t все all); elif ! limited; then text=$(t "не задано, пока хранятся все" "not set, all are kept for now") colour=$Y; fi
  printf '%s\n\n' "$B$(t Настройки Settings)$N"
  menu 1 "1|$(t "S3 и открытый ключ" "S3 and public key")" "2|$(t "Language: English" "Язык: русский")" \
    "3|$(t "Копий на этом сервере" "Backups on this server"): $text|$colour" "" "0|$(t Назад Back)"
  case $CHOICE in
    1) settings ;;
    2) MENU_LANG=$(t en ru); save; DONE="" ;;
    3)
      ask number "$(t "Сколько последних копий каждого приложения хранить на этом сервере (1-99, 0 = все)" "How many newest backups of every app stay on this server (1-99, 0 = all)")"
      if ! [[ $number =~ ^(0|[1-9][0-9]?)$ ]]; then t "Нужно число от 0 до 99." "It has to be a number from 0 to 99."; return; fi
      COPIES=$number
      save
      if [ "$COPIES" = 0 ]; then t "Сохранено. На этом сервере остаются все копии. Следи за строкой «Диск сервера»." "Saved. All backups stay on this server. Keep an eye on the line \"Server disk\"."; else
        t "Сохранено. Последних копий каждого приложения на этом сервере: $COPIES. Более старые удалятся отсюда при следующей копии. Из S3 ничего не удаляется." \
          "Saved. Newest backups of every app on this server: $COPIES. Older ones are removed from here at the next backup. Nothing is removed from S3."
      fi ;;
    *) DONE="" ;;
  esac
}

s3() { # rclone with the saved settings, without a config file. With its default of 10 retries a dead S3 takes 12 minutes
  RCLONE_LOW_LEVEL_RETRIES=3 RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true \
    RCLONE_CONFIG_STORE_ENDPOINT=$S3_URL RCLONE_CONFIG_STORE_REGION=$S3_REGION \
    RCLONE_CONFIG_STORE_ACCESS_KEY_ID=$S3_KEY RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY=$S3_SECRET \
    timeout --foreground "${LIMIT:-0}" rclone "$@" # LIMIT: seconds, 0 = none
}

install_tools() { # <package of Ubuntu> ...
  umask 022
  step "ставлю из Ubuntu: $*" "install from Ubuntu: $*"
  export NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive # do not restart services, do not ask
  apt-get update || echo "apt-get update had errors"
  apt-get install -y "$@"
  if ! command -v rclone; then
    step "ставлю $RCLONE с rclone.org" "install $RCLONE from rclone.org"
    [ "$(uname -m)" = x86_64 ] || die "Только для x86_64. Установи rclone сам." "Only for x86_64. Install rclone yourself."
    mkdir -p "$WORK"
    curl -fsSL -o "$WORK/rclone.zip" "https://downloads.rclone.org/v1.76.0/$RCLONE.zip"
    echo "$RCLONE_SHA256  $WORK/rclone.zip" | sha256sum -c -
    unzip -q -j "$WORK/rclone.zip" "$RCLONE/rclone" -d "$WORK"
    install -m 755 "$WORK/rclone" /usr/local/bin/rclone
  fi
  t установлено installed > "$RESULT"
}

need_docker() { # Docker and git: only a backup or a restore needs them, the menu opens without. RC: 0 = both are there
  local TITLE
  RC=1
  if ! docker compose version > /dev/null 2>&1; then t "Сначала установи Docker с compose." "Install Docker with the compose plugin first."; return; fi
  if command -v git > /dev/null; then RC=0; return; fi
  TITLE=$(t "Нужные программы" tools)
  attempt install_tools git
}

# ---------- the list of apps ----------

entry() { # <app> <container> <project> <folder>: what to save of a known app. Folder and project as Docker names them
  local dir=$4 cabinet="" volumes
  case $1 in
    bot)
      [ ! -d /opt/bedolaga-cabinet ] || cabinet=/opt/bedolaga-cabinet
      printf '\n[bot]\ncopy = %s\nstart = %s\ndb = %s\nvolumes = %s\nskip = %s\n' "$dir${cabinet:+ $cabinet}" "$dir" "$2" "${3}_redis_data" \
        "$dir/logs $dir/data/backups $dir/backups${cabinet:+ $cabinet/node_modules}" ;;
    panel) printf '\n[panel]\ncopy = %s\nstart = %s\ndb = %s\n' "$dir" "$dir" "$2" ;;
    sub) printf '\n[sub]\ncopy = %s\nstart = %s\nask = %s\n' "$dir" "$dir" "$dir/.env REMNAWAVE_PANEL_URL" ;;
    admin)
      printf '\n[admin]\ncopy = %s\nstart = %s\ndb = %s\nvolumes = %s\nskip = %s\nask = %s\nlogin = %s\n' "$dir" "$dir" "$2" "${3}_mail_certs" \
        "$dir/logs $dir/backups $dir/update" "$dir/.env API_BASE_URL" "lic.nexuslink.ru rwa $dir/.env RWA_INSTALL_TOKEN" ;;
    web) # its data is in volumes on one server and in the folder on another. A volume without a name (64 letters) cannot come back
      volumes=$(docker container inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' "$2") || return 1
      printf '\n[web]\ncopy = %s\nstart = %s\nvolumes = %s\n' "$dir" "$dir" "$(awk 'length && length != 64' <<< "$volumes" | sort | xargs)" ;;
  esac
}

find_apps() { # at every start: the known apps that Docker has here get into the list
  local app mark name project dir new
  if [ ! -e "$APPS" ]; then
    [ -z "$APPS_SEEN" ] || { APPS_SEEN=""; save; } # at once: if Docker is silent now, the next start must not know the old names
    echo "# [app]: small letters, digits, _. copy: folders to save. start: folders where docker compose runs.
# db: Postgres container. volumes: other Docker volumes to save. skip: folders to save empty. No spaces in names.
# ask: file and name of the setting with the address of another app. Asked for at a restore if that app is not there.
# login: registry, user, file and name of the token in it. For images that can only be downloaded after a login." > "$APPS"
  fi
  remember
  HERE=$(timeout --foreground 20 docker container ls -a --format '{{.Names}} {{.Label "com.docker.compose.project"}} {{.Label "com.docker.compose.project.working_dir"}}' 2>> "$LOG") ||
    return 0 # no Docker, or no answer: the next start asks again
  for app in bot:remnawave_bot_db panel:remnawave-db sub:remnawave-subscription-page admin:remnawave-admin-db 'web:*caddy*'; do # panel before sub: they can share a folder
    mark=${app#*:} app=${app%%:*}
    if [ "$app" = web ] && [ -z "$(list_apps)" ] && is_node; then continue; fi # there Caddy belongs to the node
    while read -r name project dir; do
      # shellcheck disable=SC2053 # a pattern
      [[ $name == $mark && -n $dir && " $APPS_SEEN " != *" $app "* && " $(sed -n 's/^copy *= *//p' "$APPS" | xargs) " != *" $dir "* ]] || continue
      new=$(entry "$app" "$name" "$project" "$dir") || continue
      printf '%s\n' "$new" >> "$APPS"
      break
    done <<< "$HERE"
  done
  remember
}

is_node() { grep -q '^remnanode ' <<< "$HERE" || [ -e /var/log/remnanode/access.log ]; }

not_saved() { # projects of Docker Compose here whose folder no app of the list has
  local project dir known
  known=" $(sed -nE 's/^(copy|start) *= *//p' "$APPS" | xargs) "
  while read -r _ project dir; do [[ -z $dir || $known == *" $dir "* ]] || echo "$project"; done <<< "$HERE" | sort -u
}

remember() { # APPS_SEEN: all names that are or were in the list, so find_apps does not bring back an app that was taken off
  local seen # a restore adds its app in a process of its own, so this looks into the file
  seen=$({ tr ' ' '\n' <<< "$APPS_SEEN"; list_apps; } | sort -u | xargs)
  [ "$seen" = "$APPS_SEEN" ] || { APPS_SEEN=$seen; save; }
}

name_app() { # <app of the list, or first part of a file name>: APP = in the list, LABEL = in the file name, TITLE = on the screen. An app of your own: the same everywhere
  case $1 in
    bot | bot-bedolaga) APP=bot LABEL=bot-bedolaga TITLE=$(t "Бот Бедолага" "Bedolaga bot") ;;
    panel | panel-remnawave) APP=panel LABEL=panel-remnawave TITLE=$(t "Панель Remnawave" "Remnawave panel") ;;
    sub | subscription-page) APP=sub LABEL=subscription-page TITLE=$(t "Страница подписки" "Subscription page") ;;
    admin | admin-remnawave) APP=admin LABEL=admin-remnawave TITLE=$(t "Платная админка" "Remnawave Admin Pro") ;;
    web | web-caddy) APP=web LABEL=web-caddy TITLE=$(t "Веб-сервер Caddy" "Caddy web server") ;;
    *) APP=$1 LABEL=$1 TITLE=$1 ;;
  esac
}

by_time() { # lines "<bytes> <file>" -> "<date_time> <server> <app> <bytes> <file>", newest first
  local n='[0-9]{2}' time rest='([A-Za-z0-9-]+)\.tar\.gz\.age$' # the names: app/app_date_time_server, the same without a folder, and the old server-app-date-time
  time="([0-9]{4}-$n-${n}_$n-$n-$n)"
  sed -nE -e "s/^[0-9]+ ([a-z0-9_-]+)\/\1_${time}_$rest/\2 \3 \1 &/p" -e "s/^[0-9]+ ([a-z0-9_-]+)_${time}_$rest/\2 \3 \1 &/p" \
    -e "s/^[0-9]+ ([A-Za-z0-9-]+)-([a-z0-9_]+)-([0-9]{4})($n)($n)-($n)($n)($n)\.tar\.gz\.age$/\3-\4-\5_\6-\7-\8 \1 \2 &/p" | sort -r
}

ours() { name_app "$1"; awk -v server="$SERVER" -v app="$1" -v label="$LABEL" '$2 == server && ($3 == app || $3 == label)'; } # <app>: only its files of this server

is_off() { [[ " $NIGHT_OFF " == *" $1 "* ]]; } # <app>: not at night, and not if nobody names it
due() { local app; for app in $(list_apps); do is_off "$app" || echo "$app"; done; }

list_apps() { sed -nE 's/^\[([a-z0-9_]+)\]$/\1/p' "$APPS"; }

load_app() { # <app> <list file>: fills COPY START DB VOLUMES SKIP ASK LOGIN, and INSIDE OWN about folders of other apps
  local line section="" path other
  COPY=() START=() VOLUMES=() SKIP=() ASK=() LOGIN=() INSIDE=() OWN=() DB=""
  while IFS= read -r line; do
    if [[ $line =~ ^\[(.+)\]$ ]]; then section=${BASH_REMATCH[1]}; fi
    [[ $section == "$1" && $line =~ ^(copy|start|db|volumes|skip|ask|login)\ *=\ *(.*)$ ]] || continue
    read -ra "${BASH_REMATCH[1]^^}" <<< "${BASH_REMATCH[2]}" # "copy = a b" fills COPY
  done < "$2"
  DB=${DB:-}
  [ "${#COPY[@]}" -gt 0 ] || die "[$1]: нет строки copy = /папка" "[$1] has no line: copy = /folder"
  for path in "${COPY[@]}" "${START[@]}" "${SKIP[@]}" "${ASK[@]:0:1}" "${LOGIN[@]:2:1}"; do # two levels at least: a failed restore removes these folders
    [[ $path =~ ^(/[._-]*[A-Za-z0-9][A-Za-z0-9._-]*){2,}$ ]] || die "[$1]: не полный путь: $path" "[$1]: not a full path like /opt/app: $path"
  done
  for other in $(awk -F= '/^copy *=/ { print $2 }' "$APPS"); do # a folder of another app inside of ours is never saved, counted or removed
    for path in "${COPY[@]}"; do
      [[ $other == "$path"/* && " ${COPY[*]} " != *" $other "* ]] || continue
      INSIDE+=(--exclude="${other#/}") OWN+=(! -path "$other" ! -path "$other/*") # for tar, for find
    done
  done
}

in_db() { # <command>: runs in the database container, with the user and database from the variables of that container
  docker exec -i "$DB" sh -c 'exec "$@" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"' sh "$@"
}

count_tables() {
  in_db psql -XAtc "select count(*) from pg_tables where schemaname not in ('pg_catalog', 'information_schema')"
}

moving_images() { # <folder>: images its Compose file loads by a tag. Not own builds, not those that name the digest themselves
  (cd "$1" && docker compose config) | awk 'function out() { if (image && !own) print image; image = own = "" }
    /^ ? ?[^ ]/ { out() } /^    build:/ { own = 1 } /^    image: / && !/@/ { image = $2 } END { out() }' | sort -u # "image" can come before or after "build"
}

check_networks() { # the backup must bring along every network that the Compose files take from another app
  local dir name names
  for dir in "${START[@]}"; do
    names=$(cd "$dir" && docker compose config | awk '/^[^ ]/ { here = /^networks:/ } here && /^    name: / { name = $2 }
      here && /^    external: true/ { print name }')
    for name in $names; do
      [ -s "$WORK/app-backup/network-$name" ] || die "$name: этой сети нет в копии, а без неё $dir на новом сервере не заработает. Сделай новую копию." \
        "$name: the backup lacks this network, and $dir does not work without it on a new server. Make a new backup."
    done
  done
}

digest_of() { # <image>: its exact version as noted in the backup. Nothing if it is missing, or if two containers had different ones
  awk -v image="$1" '$1 == "image" && $2 == image && !($3 in ids) { ids[$3]; n++ }
    $1 == "digest" && ($2 in ids) { gsub(/[][]/, "", $3); digest = $3 } END { if (n == 1) print digest }' "$NOTE"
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
    echo "$BYTES" > "$3/.git/info/attributes"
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

keep_code() { # <folder> <commit> <address>: the code as Git gave it, for comparison. It is downloaded once and used as long as version and address are the same
  local kept=$STORE/code${1//\//%} new=$WORK/code$1
  local git=(g --git-dir="$kept/.git")
  if [ "$("${git[@]}" config --get remote.origin.url)" = "$3" ] && [ -z "$(find "$kept" -name '*.lock')" ] && "${git[@]}" fsck "$2" &&
    "${git[@]}" read-tree "$2" && echo "$BYTES" > "$kept/.git/info/attributes"; then # read-tree: a new list of files, without the dates of the last comparison
    step "сравниваю код с образцом: $1" "compare the code with the kept copy: $1"
    "${git[@]}" fetch -q --depth 1 origin "$2" # brings no code, it only asks what a restore will ask: is this version still there?
  else
    step "скачиваю код с GitHub и сравниваю: $1" "download the code and compare: $1"
    fetch_code "$3" "$2" "$new" && g -C "$new" update-ref refs/kept "$2" && # by this ref the server learns later that the code is here
      rm -rf "$kept" && mkdir "$kept" && mv "$new/.git" "$kept"
  fi
}

store_whole() { # <folder> <commit> <address>
  say "$1: версию ${2:0:8} не удалось полностью скачать с $(shown "$3"). Папка сохранена целиком." \
    "$1: version ${2:0:8} could not be downloaded completely from $(shown "$3"). The folder is stored whole."
}

backup_app() { # <app>
  local dir ids path name names volume images project tables="" skip=() code=() i list rc=(0 0) COMMIT BRANCH URL
  step "смотрю, что входит в копию" "read the list"
  [ "$(df -B1 --output=avail "$STORE" | tail -n 1)" -ge 1073741824 ] || die "Свободно меньше 1 ГБ: копия не сделана, иначе остановятся базы данных. Освободи место." \
    "Less than 1 GB is free: no backup was made, or the databases would stop. Free some space."
  load_app "$1" "$APPS"
  mkdir -p "$WORK/app-backup"
  printf '\n[%s]\ncopy = %s\nstart = %s\ndb = %s\nvolumes = %s\nskip = %s\nask = %s\nlogin = %s\n' "$1" "${COPY[*]}" "${START[*]}" \
    "$DB" "${VOLUMES[*]}" "${SKIP[*]}" "${ASK[*]}" "${LOGIN[*]}" > "$WORK/app-backup/app.conf"

  for path in "${COPY[@]}"; do
    [ -e "$path/.git" ] || continue
    read_code "$path"
    if keep_code "$path" "$COMMIT" "$URL"; then code+=("$path $COMMIT $BRANCH $URL"); else store_whole "$path" "$COMMIT" "$URL"; fi
  done

  step "записываю контейнеры и версии" "note containers, volumes and versions"
  printf 'app %s\nserver %s\ncreated %s\n' "$1" "$SERVER" "$(date -u +%FT%TZ)" > "$NOTE"
  for dir in "${START[@]}"; do
    ids=$(docker container ls -aq --filter "label=com.docker.compose.project.working_dir=$dir")
    [ -n "$ids" ] || die "Нет контейнеров из $dir. Запусти там приложение один раз, потом делай копию." \
      "No containers of $dir. Start the app there once, then back it up."
    xargs docker container inspect -f 'project {{index .Config.Labels "com.docker.compose.project"}}
container {{slice .Name 1}}
image {{.Config.Image}} {{.Image}}{{range .Mounts}}{{if eq .Type "volume"}}
volume {{.Name}}{{end}}{{end}}{{range $name, $_ := .NetworkSettings.Networks}}
uses {{$name}}{{end}}' <<< "$ids" >> "$NOTE"
    ids=$(sed -n 's/^image .* //p' "$NOTE" | sort -u) # of the images
    xargs docker image inspect -f 'digest {{.Id}} {{.RepoDigests}}' <<< "$ids" >> "$NOTE" || echo "digest unknown" >> "$NOTE"
    images=$(moving_images "$dir") || die "$dir: Docker не может прочитать Compose-файл. Исправь его и сделай копию ещё раз." \
      "$dir: Docker cannot read the Compose file. Correct it, then back up again." # a restore would stop there
    for name in $images; do
      [ -n "$(digest_of "$name")" ] || say "$name: точную версию узнать не удалось. Запиши её номер: при восстановлении скрипт его спросит." \
        "$name: the exact version could not be read. Write its number down: a restore will ask for it."
    done
  done
  names=$([ "${#ASK[@]}" = 0 ] || sed -n 's/^uses //p' "$NOTE" | sort -u)
  for name in $names; do # the network of the other app, for a server without it
    project=$(docker network inspect -f '{{index .Labels "com.docker.compose.project"}}' "$name")
    grep -qxF "project ${project:--}" "$NOTE" || docker network inspect -f '--driver={{.Driver}}
--internal={{.Internal}}
--ipv6={{.EnableIPv6}}{{range .IPAM.Config}}
--subnet={{.Subnet}}{{if .Gateway}}
--gateway={{.Gateway}}{{end}}{{end}}{{range $key, $value := .Options}}
--opt={{$key}}={{$value}}{{end}}{{with index .Labels "com.docker.compose.network"}}
--label=com.docker.compose.network={{.}}{{end}}' "$name" | sed -E '/=(invalid IP)?$/d' > "$WORK/app-backup/network-$name" # Docker 29 shows a missing gateway like this
  done
  if [ "${#ASK[@]}" -gt 0 ]; then check_networks; fi

  if [ -n "$DB" ]; then
    step "делаю копию базы данных" "dump the database"
    in_db pg_dump -Fc > "$WORK/app-backup/db.dump"
    docker exec -i "$DB" pg_restore --list < "$WORK/app-backup/db.dump" > /dev/null
    tables=$(count_tables)
    echo "tables $tables" >> "$NOTE"
  fi

  step "копирую данные из томов Docker" "copy the volumes" # tar: 1 = a file changed while it was read, normal for a running app
  for volume in "${VOLUMES[@]}"; do
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
    tar -C "$path" --numeric-owner -cf "$WORK/app-backup/volume-$volume.tar" . || [ $? = 1 ]
  done

  step "собираю всё в один файл и шифрую" "pack and encrypt"
  skip=("${INSIDE[@]}")
  for path in "${SKIP[@]}"; do [ "${path##*/}" = .git ] || skip+=(--exclude="${path#/}/*"); done
  : > "$WORK/left-out"
  for i in "${!code[@]}"; do
    read -r path COMMIT BRANCH URL <<< "${code[i]}"
    list=$WORK/app-backup/code${path//\//%}.list
    if same_as_git "$path" "$STORE/code${path//\//%}/.git" > "$list"; then
      echo "${code[i]}" >> "$CODE"
      sed "s|^|${path#/}/|" "$list" >> "$WORK/left-out"
      skip+=(--exclude="${path#/}/.git")
      add_source "$path" "$URL"
    else
      rm "$list"
      store_whole "$path" "$COMMIT" "$URL"
    fi
  done
  name="${LABEL}_$(date -u +%Y-%m-%d_%H-%M-%S)_$SERVER.tar.gz.age"
  tar --numeric-owner --anchored "${skip[@]}" --no-wildcards -X "$WORK/left-out" -czf - -C "$WORK" app-backup -C / "${COPY[@]#/}" |
    age -r "$AGE_KEY" > "$STORE/$name.part" || rc=("${PIPESTATUS[@]}")
  [ "${rc[1]}" = 0 ] || die "Не удалось зашифровать копию. Верный ли открытый ключ age?" \
    "The backup could not be encrypted. Is the public age key right?"
  [ "${rc[0]}" -le 1 ] || die "Не все папки из списка удалось прочитать." "Not all folders of the list could be read."
  [ "${rc[0]}" = 0 ] || say "(часть файлов менялась во время чтения, для работающего приложения это нормально)" \
    "(some files changed while they were read, normal for a running app)"
  mv "$STORE/$name.part" "$STORE/$name"
  list=$(if limited; then find "$STORE" -maxdepth 1 -type f ! -name "$name" -printf '%s %f\n' | by_time | ours "$1" | tail -n "+$COPIES"; fi) # never the new one, whatever the dates of the others say
  while read -r _ _ _ _ path; do [ -z "$path" ] || rm "$STORE/$path"; done <<< "$list"

  step "отправляю файл в S3" "upload to S3"
  s3 copyto "$STORE/$name" "store:$(place)/$LABEL/$name"
  printf '%s, %s\n  %s\n  %s\n' "$(size "$(stat -c %s "$STORE/$name")")${tables:+, $tables $(t таблиц tables)}" "$(took)" \
    "$(t "в S3" "in S3"): $(place)/$LABEL/$name" "$(t "на сервере" "on this server"): $STORE" > "$RESULT"
}

ready() {
  if [ -z "$S3_BUCKET" ] || [ -z "$AGE_KEY" ]; then t "Сначала заполни настройки: S3 и открытый ключ age." "Fill in the settings first: S3 and public age key."; return 1; fi
}

backup() { # [app]: this one; in the menu it asks. If nobody names one: all that are not switched off. FAILED = what the red line says, "" = all is saved
  local app apps=() i failed=""
  FAILED=$(t "не начата" "not started")
  ready || return 0
  if [ -z "$(list_apps)" ]; then t "Список приложений пуст: $APPS" "The list of apps is empty: $APPS"; return; fi
  need_docker
  [ "$RC" = 0 ] || return 0
  : > "$LOG"
  if [ -n "$TTY" ]; then
    mapfile -t apps < <(list_apps)
    t "Что сохранить?" "What to back up?"
    list_titles off
    choose "$(t "Номер, можно несколько через пробел (Enter = всё): " "Number, or several with spaces (Enter = all): ")" "${#apps[@]}" all || return 0
    for i in "${!apps[@]}"; do [[ " ${NUMBERS[*]} " == *" $((i + 1)) "* ]] || unset "apps[i]"; done
  elif [ -n "${1:-}" ]; then apps=("$1"); fi
  if [ "${#apps[@]}" = 0 ]; then mapfile -t apps < <(due); fi
  if [ "${#apps[@]}" = 0 ]; then t "Все приложения выключены, сохранять нечего." "All apps are switched off, there is nothing to save."; return; fi
  for app in "${apps[@]}"; do
    name_app "$app"
    attempt backup_app "$app"
    if [ "$RC" = 130 ]; then t "Прервано, дальше не сохраняю." "Interrupted, the rest is not saved."; return; fi
    if [ "$RC" != 0 ]; then failed+="${failed:+, }$TITLE"; fi
  done
  if [ -n "$failed" ]; then FAILED=$failed; t "НЕ сохранено: $failed. Причина выше, у слова ОШИБКА." "NOT saved: $failed. See FAILED above."; return; fi
  FAILED=""
  t "Готово, всё сохранено." "Done, everything is saved."
  for app in $(due); do [[ " ${apps[*]} " == *" $app "* ]] || return 0; done
  if [ -n "$NIGHT" ] || ! waiting; then rm -f "$ALARM"; fi # everything is saved. A night run that waits still needs its line, and removes it itself
}

# ---------- restore ----------

ask_key() { # at every restore, so that nobody pastes the key where no hidden question waits for it
  # The whole saved key file may be pasted: comments and empty lines are skipped, all after the key is thrown away
  local line="" # "exit 1": the caller's "until" switches "set -e" off, and a dead keyboard must not be asked forever
  stty -echo || exit 1
  t "Вставь закрытый ключ age, строку AGE-SECRET-KEY-1..., и нажми Enter. На экране его не видно. Ctrl-C = выход." \
    "Paste the private age key, the line AGE-SECRET-KEY-1..., and press Enter. It stays invisible. Ctrl-C = stop."
  while { read -r line || exit 1; } && [[ $line == \#* || -z $line ]]; do :; done
  drop 1
  stty "$TTY" || exit 1
  KEY=${line//[[:space:]]/}
  [[ $KEY =~ ^AGE-SECRET-KEY-1[0-9A-Z]{58}$ ]]
}

unlock() { printf '%s\n' "$KEY" | age -d -i - "$WORK/${FILE##*/}"; } # printf is part of bash: the key is in no command line

existing() { # what this server has of the app in NOTE and COPY, one per line. Fails if the note or Docker gives no answer
  local all kind name project path label='{{.Label "com.docker.compose.project"}}'
  all=$([ -s "$NOTE" ] && docker container ls -a --format "container {{.Names}} $label" &&
    docker volume ls --format "volume {{.Name}} $label" &&
    docker network ls --format "network {{.Name}} $label") || return 1
  while read -r kind name project; do
    if grep -qxF -e "$kind $name" -e "project ${project:--}" "$NOTE"; then echo "$kind $name"; fi
  done <<< "$all"
  for path in "${COPY[@]}"; do
    [ -z "$(find "$path" ! \( -path "$path" -type d \) "${OWN[@]}" -print -quit)" ] || echo "folder $path" # an empty one is not in the way
  done
}

undo_restore() { # armed only after existing() has found nothing: what it finds now was created by this run
  local kind name left
  ticker_off "${R}✘$N"
  docker() { timeout -s KILL 60 docker "$@"; } # a Docker that hangs must not hide the result from the operator
  set +e
  trap '' INT TERM HUP
  say "удаляю всё, что создало это восстановление" "remove what this restore has created"
  cd /
  for _ in 1 2; do
    while read -r kind name; do
      case $kind in
        container) docker container rm -f -v "$name" ;;
        volume | network) docker "$kind" rm "$name" ;;
        folder) find "${name:?}" -xdev "${OWN[@]}" -delete ;;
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

ask_address() { # <app> <file> <name>: only if the other app is not on this server
  local old answer names
  old=$(sed -nE "s/^$3=//p" "$2" | tr -d "\"'\r")
  [[ $old =~ ^https?://([^.:/@]+)(:[0-9]+)?/?$ ]] || return 0 # a name without a dot is a container
  names=$(docker container ls -a --format '{{.Names}}') # no answer from Docker ends here: it does not mean that the other app is missing
  ! grep -qxF "${BASH_REMATCH[1]}" <<< "$names" || return 0
  say "$1 обращается к другому приложению по адресу $old. Это работает, только когда они на одном сервере, а его здесь ещё нет.
  Если оно тоже будет на этом сервере, нажми Enter. Если на другом, впиши его адрес, например https://panel.example.com
  Проверь адрес по буквам: $1 отправит туда свой ключ доступа." \
    "$1 talks to another app at $old. That works only if both are on one server, and the other one is not here yet.
  If it will be on this server too, press Enter. If it is on another one, type its address, for example https://panel.example.com
  Check it letter by letter: $1 will send its access token there."
  while printf '  %s: ' "$(t Адрес Address)" >&3 && read -r answer <&4 && answer=${answer%/} && [ -n "$answer" ]; do
    if ! [[ $answer =~ ^https://([A-Za-z0-9-]+\.)+[A-Za-z0-9-]+(:[0-9]+)?$ ]]; then say "Это не адрес вида https://..." "This is not an address like https://..."; continue; fi
    sed -i "s|^$3=.*|$3=$answer|" "$2"
    say "Записано в $2" "Written to $2"
    curl -4 -sSf -m 15 -o /dev/null "$answer" ||
      say "Но сейчас этот адрес отсюда не открывается. Проверь его. Если он закрыт белым списком, добавь туда IP этого сервера." \
        "But this address does not open from here now. Check it. If an allow-list protects it, add the IP of this server."
    return 0
  done
}

ask_version() { # <image>: the backup does not name its version. Takes what the operator types, never a version by itself
  local name=$1 version
  if [[ ${1##*/} == *:* ]]; then name=${1%:*}; fi
  say "$1: точной версии в копии нет. Введи полный номер той, что стояла на старом сервере, например 3.4.11, у Postgres 17.6.
  Имя вроде 8.1-alpine со временем значит разные версии, поэтому впиши 8.1.10-alpine. Пустой ответ остановит восстановление." \
    "$1: the backup does not name the exact version. Type the full number of the one on the old server, for example 3.4.11, for Postgres 17.6.
  A name like 8.1-alpine means different versions over time, so type 8.1.10-alpine. An empty answer stops the restore."
  while printf '  %s: ' "$(t Версия Version)" >&3 && read -r version <&4 && [ -n "$version" ]; do
    if ! [[ $version =~ ^[A-Za-z0-9._-]+$ && $version == *[0-9][.-]*[0-9]* ]]; then say "Нужен полный номер версии." "The full version number is needed."; continue; fi
    step "скачиваю $name:$version" "download $name:$version"
    if docker pull -q "$name:$version" && docker tag "$name:$version" "$1"; then return 0; fi
    say "Не скачивается. Проверь номер, или попробуй позже." "It cannot be downloaded. Check the number, or try again later."
  done
  die "Без номера версии восстановление не идёт дальше." "Without a version number the restore does not go on."
}

log_in() { # <registry> <user> <file> <name of the token in it>. The token is in no command line: printf and <<< are part of bash
  local token new=""
  step "вхожу в $1" "log in to $1"
  token=$(sed -n "s/^$4=//p" "$3" | tail -n 1 | tr -d "\"'\r")
  until printf %s "$token" | docker login "$1" -u "$2" --password-stdin; do # it ignores a login that Docker has saved before
    stty -echo <&4; drop 0.1 <&4 # invisible before the text is there: a paste can be quicker than "read"
    say "$1 не пустил с этим токеном. Или этот сервер там ещё не одобрен, или токен с тех пор выпустили заново, или нет связи.
  Есть новый токен: вставь его и нажми Enter, на экране его не видно. Нет: просто Enter, тогда я остановлюсь и всё уберу." \
      "$1 refused this token. Either this server is not approved there yet, or the token was issued anew since then, or there is no connection.
  If you have a new token, paste it and press Enter, it stays invisible. If not, just press Enter: then I stop and clean up."
    read -r token <&4 || token=""
    drop 0.5 <&4; stty "$TTY" <&4
    token=${token//[[:space:]]/} new=yes
    # Refused are the characters that Docker Compose or sed would change on the way into the file
    [[ -n $token && $token != *[\"\'\`\$\#\&\|\\]* ]] || die "Токена нет, или в нём лишние знаки. Без входа в $1 образы не скачать." \
      "No token, or it has characters that do not belong there. Without a login to $1 there are no images."
  done
  [ -n "$new" ] || return 0
  { sed -i -f - "$3" <<< "s|^$4=.*|$4=$token|" && grep -qxF -f - "$3" <<< "$4=$token"; } ||
    die "Новый токен не записался в $3." "The new token could not be written to $3."
  say "Новый токен записан в $3" "The new token is now in $3"
}

restore_app() { # <app>, from FILE
  local left dir i path commit branch url own volume images image digest networks name args code=() tables="" answer="" summary
  step "скачиваю копию из S3" "download from S3"
  mkdir -p "$WORK"
  s3 copyto "store:$(place)/$FILE" "$WORK/${FILE##*/}"

  step "расшифровываю и проверяю файл" "decrypt and check the whole file"
  unlock | tar -C "$WORK" -xz app-backup ||
    die "Неверный ключ, или файл повреждён. Ничего не изменено." "Wrong key, or the file is damaged. Nothing was changed."

  step "проверяю, что этого приложения здесь ещё нет" "check that this app is not on the server yet"
  load_app "$1" "$WORK/app-backup/app.conf"
  left=$(existing) || die "Docker не отвечает. Ничего не изменено." "Docker does not answer. Nothing was changed."
  [ -z "$left" ] || die "Уже есть на сервере, ничего не изменено: ${left//$'\n'/, }" "Already here, nothing was changed: ${left//$'\n'/, }"

  if [ -e "$CODE" ]; then mapfile -t code < "$CODE"; fi # old backups and folders without Git have no such list
  for i in "${!code[@]}"; do
    read -r path commit branch url <<< "${code[i]}"
    step "скачиваю код: $path" "download the code: $path"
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
  step "раскладываю папки по местам" "unpack the folders"
  unlock | tar -C / --numeric-owner --anchored "${INSIDE[@]}" -xzp "${COPY[@]#/}"
  for i in "${!code[@]}"; do
    read -r path commit branch url <<< "${code[i]}"
    put_code "$path" "$commit" "$branch" "$WORK/app-backup/code${path//\//%}.list"
  done

  if [ "${#ASK[@]}" -gt 0 ]; then check_networks; fi # also where the network is already there, or a rehearsal would not show it
  if [ "${#LOGIN[@]}" = 4 ]; then log_in "${LOGIN[@]}"; fi
  for dir in "${START[@]}"; do # exactly the images of the backup, whatever a tag like "latest" means today
    images=$(moving_images "$dir")
    for image in $images; do
      step "скачиваю $image" "download $image"
      digest=$(digest_of "$image")
      if [ -z "$digest" ]; then ask_version "$image"; continue; fi
      if docker pull -q "$digest" && docker tag "$digest" "$image"; then continue; fi
      say "$image не скачивается в той версии, что записана в копии. Другую версию скрипт сам не берёт. Попробуй позже." \
        "$image cannot be downloaded in the version noted in the backup. The script does not take another one by itself. Try again later."
      [ "${image%%/*}" != "${LOGIN[0]:-}" ] ||
        say "Если сервер новый: продавец отдаёт образы только на одобренный IP. Попроси его одобрить IP этого сервера и восстанови ещё раз." \
          "If this server is new: the vendor gives the images only to an approved IP. Ask him to approve the IP of this server, then restore again."
      exit 1
    done
  done

  networks=$(docker network ls --format '{{.Name}}') # no answer from Docker ends here, so only a missing network is noted as ours
  for path in "$WORK/app-backup/network-"*; do
    name=${path##*/network-}
    ! grep -qxF "$name" <<< "$networks" || continue
    step "создаю сеть $name" "create the network $name"
    echo "network $name" >> "$NOTE" # now undo_restore finds it
    mapfile -t args < "$path"
    docker network create "${args[@]}" "$name" ||
      die "Не создано. Если её адреса заняты другим приложением, восстанови сначала это." \
        "Not created. If another app has taken its addresses, restore this app first."
  done
  if [ "${#ASK[@]}" = 2 ]; then ticker_off; ask_address "$TITLE" "${ASK[@]}"; fi

  step "собираю и создаю контейнеры" "build and create the containers" build
  for dir in "${START[@]}"; do
    cd "$dir"
    docker compose create --build || die "Не создано. Если нужна сеть другого приложения, сначала восстанови его." \
      "Not created. If it uses the network of another app, restore that app first."
  done
  cd /

  step "возвращаю данные в тома Docker" "fill the volumes"
  for volume in "${VOLUMES[@]}"; do
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$volume")
    tar -C "$path" --numeric-owner -xpf "$WORK/app-backup/volume-$volume.tar"
  done

  if [ -n "$DB" ]; then
    step "запускаю только базу данных" "start only the database"
    docker start "$DB"
    SECONDS=0 # ask over the network port: during its first setup Postgres answers only locally
    until in_db pg_isready -q -h 127.0.0.1; do
      [ "$SECONDS" -lt 120 ] || die "База не отвечает уже 2 минуты." "The database did not answer for 2 minutes."
      sleep 1
    done
    step "загружаю базу данных" "load the database"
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
  printf '%s ' "$(t "Запустить сейчас: $TITLE? Только если на старом сервере оно выключено. Напиши start, или нажми Enter, чтобы не запускать:" \
    "Start $TITLE now? Only if the old copy is off. Type start, or press Enter to leave it stopped:")" >&3
  read -r answer <&4 || answer=""
  if [ "$answer" != start ]; then
    say "Не запущено. Чтобы запустить позже:" "Not started. To start it later:"
    for dir in "${START[@]}"; do say "cd $dir && docker compose up -d" "cd $dir && docker compose up -d"; done
    return 0
  fi
  step "запускаю приложение" "start"
  for dir in "${START[@]}"; do
    cd "$dir"
    docker compose up -d
  done
  echo "$(t "на месте и запущено" "in place and started")$summary" > "$RESULT"
}

restore() { # first the app, then one of its backups. Both come from the list in S3, so a new server knows them too
  local apps app files i time server bytes text
  if [ -z "$S3_BUCKET" ]; then settings; fi
  look
  if [ "$S3_STATE" != ok ]; then
    t "S3 не ответил. Проверь настройки. Подробности: $LOG" "S3 did not answer. Check the settings. Details: $LOG"
    return
  fi
  if [ -z "$FOUND" ]; then t "В S3 ещё нет копий." "There are no backups in S3 yet."; return; fi
  : > "$LOG"
  mapfile -t apps < <(for app in $(awk '{ print $3 }' <<< "$FOUND" | sort -u); do name_app "$app"; echo "$APP"; done | sort -u) # old and new names are one app
  drop 0.1 # what was typed while S3 was asked
  t "Что восстановить?" "What to restore?"
  list_titles
  choose "$(t "Номер: " "Number: ")" "${#apps[@]}" || return 0
  name_app "${apps[NUMBERS[0] - 1]}"
  mapfile -t files < <(awk -v app="$APP" -v label="$LABEL" '($3 == app || $3 == label) && n++ < 20' <<< "$FOUND")
  t "$TITLE, последние копии (по часам этого сервера):" "$TITLE, the newest backups (clock of this server):"
  for i in "${!files[@]}"; do
    read -r time server _ bytes _ <<< "${files[i]}"
    text=$(size "$bytes"); letters "$text"
    printf '  %2d  %s  %*s%s  %s\n' "$((i + 1))" "$(when "$time" ":%S")" "$((8 - LETTERS))" "" "$text" "$server"
  done
  t "   0  Назад" "   0  Back"
  choose "$(t "Номер: " "Number: ")" "${#files[@]}" || return 0
  read -r time _ _ _ FILE <<< "${files[NUMBERS[0] - 1]}"
  need_docker
  [ "$RC" = 0 ] || return 0
  until ask_key; do t "Это не закрытый ключ age." "This is not a private age key."; done
  HEADING="$TITLE, $(t копия backup) $(when "$time" ":%S")"
  attempt restore_app "$APP"
  KEY=""
  remember
}

# ---------- schedule ----------

alarm() { # <names, or what else is wrong>: silent as long as a night run lives, only in a shell that somebody looks at
  local text
  text="$NIGHT $(t "НЕ вышла" FAILED): $1"
  install -m 644 /dev/stdin "$ALARM.new" << END
# $text
case \$- in *i*) [ ! -t 1 ] || [ "\$(timeout 2 systemctl is-active app-backup.service)" = activating ] ||
  printf '\033[31m%s\033[0m\n' '$(t "app-backup: ночная копия $text. Открой app-backup." "app-backup: night backup $text. Open app-backup.")' ;; esac
END
  mv "$ALARM.new" "$ALARM"
}

night() { # everything that comes before a night backup. The red line comes first, so a run that is killed or loses its power leaves it there
  NIGHT=$(date "+%d.%m.%Y %H:%M") LOG=$STORE/night-error.log
  alarm "$(t прервана interrupted)"
  sleep "$(awk '{ print ($1 < 300) ? 300 - $1 : 0 }' /proc/uptime)" # after a start of the server Docker, network and databases need a while
  if ! flock -w 3600 9; then alarm "$(t "не начата" "not started")"; exit 1; fi
  load # again: what was changed in an open menu meanwhile counts
}

waiting() { [ "$(systemctl is-active app-backup.service)" = activating ]; } # a night run. The menu has the lock, so it can only wait
night_time() { sed -nE 's/^OnCalendar=.* (..:..):00$/\1/p' "$UNIT.timer" 2> /dev/null | grep . || echo 03:00; }

last_night() { # <name of the row>: only if there is something to say
  if waiting; then row "$1" "$(t "ждёт, пока это меню закроют" "waits until this menu is closed")" "$Y"
  elif [ -e "$ALARM" ]; then row "$1" "$(sed -n '1s/^# //p' "$ALARM")" "$R"; fi
}

timer_on() { # <hh:mm>. Without the memory of the timer: it would start a run at once if this time is already past today
  printf '[Unit]\nDescription=app-backup: night backup\n\n[Service]\nType=oneshot\nExecStart=%s night\nNice=19\nTimeoutStartSec=3h\n' "$PROGRAM" > "$UNIT.service" &&
    printf '[Unit]\nDescription=app-backup: every night\n\n[Timer]\nOnCalendar=*-*-* %s:00\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n' "$1" > "$UNIT.timer" &&
    chmod 644 "$UNIT.service" "$UNIT.timer" && systemctl daemon-reload && systemctl stop app-backup.timer &&
    systemctl clean --what=state app-backup.timer && systemctl enable -q --now app-backup.timer
}

timer_off() { # and a run that waits. Good only if systemd says of both that they do not run
  systemctl disable -q --now app-backup.timer && systemctl stop app-backup.service &&
    [ "$(systemctl is-active app-backup.timer app-backup.service | grep -cxE 'inactive|failed|unknown')" = 2 ] && rm -f "$ALARM"
}

schedule() { # one change, then back to the page, which shows it
  local time day clock app apps saved="" off="" first second change=true
  ready || return 0
  time=$(night_time)
  if systemctl is-active -q app-backup.timer; then
    row "$(t "Ночная копия" "Night backup")" "$(t "включена, каждый день в" "on, every day at") $time ($(date +%Z))"
    read -r _ day clock _ < <(systemctl show -p NextElapseUSecRealtime --value app-backup.timer) || true
    [ -z "$clock" ] || row "$(t Следующая Next)" "${day:8:2}.${day:5:2}.${day:0:4} ${clock:0:5}"
    first=$(t "Выключить ночную копию" "Switch the night backup off") second=$(t "Другое время" "Another time")
  else
    row "$(t "Ночная копия" "Night backup")" "$(t выключена off)" "$Y"
    first="$(t "Включить ночную копию в" "Switch the night backup on at") $time" second=$(t "Включить в другое время" "Switch it on at another time")
  fi
  last_night "$(t Последняя Last)"
  for app in $(list_apps); do name_app "$app"; if is_off "$app"; then off+=", $TITLE"; else saved+=", $TITLE"; fi; done
  saved=${saved:2} off=${off:2}
  row "$(t Сохраняются Saved)" "${saved:-$(t нет none)}"
  row "$(t Выключены "Switched off")" "${off:-$(t нет none)}"
  box "$(t Расписание Schedule)"
  echo
  menu 1 "1|$first" "2|$second" "3|$(t "Какие приложения сохранять" "Which apps to save")" "" "0|$(t Назад Back)"
  DONE=""
  case $CHOICE in
    1) if systemctl is-active -q app-backup.timer; then change=timer_off; else change="timer_on $time"; fi ;;
    2)
      t "Лучше всего 03:00. Не 02:xx: в ночь перевода часов этого времени нет, и копии не будет." \
        "Best is 03:00. Not 02:xx: this time does not exist in the night when the clocks change, and there would be no backup."
      ask time "$(t "Время по часам этого сервера" "Time on the clock of this server")"
      if ! [[ $time =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then DONE=yes; t "Нужно время вида 03:00. Ничего не изменено." "It has to be a time like 03:00. Nothing was changed."; return; fi
      change="timer_on $time" ;;
    3)
      mapfile -t apps < <(list_apps)
      t "Номер выключает приложение или включает его снова." "The number switches an app off, or on again."
      list_titles off
      choose "$(t "Номер: " "Number: ")" "${#apps[@]}" || return 0
      app=${apps[NUMBERS[0] - 1]}
      if is_off "$app"; then NIGHT_OFF=" $NIGHT_OFF "; NIGHT_OFF=$(xargs <<< "${NIGHT_OFF/" $app "/ }"); else NIGHT_OFF+="${NIGHT_OFF:+ }$app"; fi
      save ;;
  esac
  if ! $change; then DONE=yes; t "systemd этого не сделал, причина выше." "systemd did not do it, see above."; fi
}

# ---------- update and removal ----------

newer() { NEWEST=$(sed -nE 's/^VERSION=([0-9.]+)$/\1/p' "$1") && ! printf '%s\n' "$NEWEST" "$VERSION" | sort -CV; } # <file>: is the version in it newer than this one?

update() { # nothing is changed before all checks are good
  local new=$PROGRAM.new
  if ! curl -fsSL -m 60 -o "$new" "$GITHUB" 2> "$LOG"; then
    t "Не могу проверить: GitHub не отвечает или репозиторий закрыт. Пока обновляйся блоком команд." \
      "Cannot check: GitHub does not answer, or the repository is private. Until then, update with the block of commands."
  elif [ "$(head -n 1 "$new")" != "#!/usr/bin/env bash" ] || [ "$(tail -n 1 "$new")" != "# end of app-backup" ] || ! bash -n "$new" 2> "$LOG"; then
    t "Файл на GitHub неполный или с ошибкой. Ничего не изменено." "The file on GitHub is cut off or broken. Nothing was changed."
  elif ! newer "$new"; then t "Новой версии нет: здесь $VERSION, на GitHub $NEWEST." "There is no new version: $VERSION here, $NEWEST on GitHub."; else
    chmod 755 "$new"
    ln -f "$PROGRAM" "$PROGRAM.old"
    mv "$new" "$PROGRAM" # a program that runs goes on with the file it began with
    t "Обновлено: $VERSION → $NEWEST. Если новая версия не запустится, верни прежнюю этой строкой:" \
      "Updated: $VERSION → $NEWEST. If the new version does not start, bring the old one back with this line:"
    echo "mv -f $PROGRAM.old $PROGRAM"
    exec "$PROGRAM"
  fi
  rm -f "$new"
}

remove() { # the apps and all backups stay. Nothing is deleted before the schedule stands still; the menu has the lock, so no backup is cut off
  local answer count bytes old=(/root/app-backup*.sh)
  read -r count bytes < <(find "$STORE" -maxdepth 1 -name '*.tar.gz.age' -printf '%s\n' | awk '{ n++; sum += $1 } END { printf "%d %.0f\n", n, sum }')
  t "Удалю с этого сервера: app-backup, расписание, настройки вместе с ключом S3, список приложений.
НЕ трону: приложения, age, git, rclone, копии в S3 и в $STORE (файлов: $count, $(size "$bytes"))." \
    "I will remove from this server: app-backup, the schedule, the settings with the S3 key, the list of apps.
I will NOT touch: the apps, age, git, rclone, the backups in S3 and in $STORE (files: $count, $(size "$bytes"))."
  read -rp "$(t "Удалить? Напиши «да»: " "Remove? Type yes: ")" answer
  drop 0.5
  if [ "$answer" != "$(t да yes)" ]; then t "Ничего не удалено." "Nothing was removed."; return; fi
  if [ -e "$UNIT.timer" ] && ! { timer_off && systemctl clean --what=state app-backup.timer; }; then
    t "Ночную копию не удалось остановить, причина выше. Ничего не удалено, но расписание могло уже выключиться. Выбери пункт 7 ещё раз." \
      "The night backup could not be stopped, see above. Nothing was removed, but the schedule may already be off. Choose 7 again."; return
  fi
  rm -f "$UNIT.timer" "$UNIT.service" "$ALARM"
  systemctl daemon-reload
  clean_work
  rm -rf /etc/app-backup /var/backups/app-backup/{code%*,.result,last-error.log,night-error.log}
  rmdir "$STORE" 2> /dev/null || true # it stays as long as anything lies in it
  rm -f "$PROGRAM" "$PROGRAM.old" "$PROGRAM.new"
  t "Удалено." "Removed."
  [ "${#old[@]}" = 0 ] || t "Остались прежние файлы программы: ${old[*]}" "Older files of the program are still here: ${old[*]}"
  exit 0
}

# ---------- menu ----------

when() { # <time in a file name> [" (%Z)" or ":%S"]: 2026-12-25_19-11-57, which is UTC -> 25.12.2026 20:11 on the clock of this server, and its name or the seconds
  date -d "${1:0:10} ${1:11:2}:${1:14:2}:${1:17:2} UTC" "+%d.%m.%Y %H:%M${2:-}" 2> /dev/null || echo "$1 UTC"
}

list_titles() { # [off]: the apps of the caller, with numbers, and which are switched off
  local i
  for i in "${!apps[@]}"; do
    name_app "${apps[i]}"
    if [ $# = 1 ] && is_off "$APP"; then TITLE+=" · $(t выключено "switched off")"; fi
    printf '  %2d  %s\n' "$((i + 1))" "$TITLE"
  done
  t "   0  Назад" "   0  Back"
}

choose() { # <question> <how many> [all]: sets NUMBERS, asks until they are right. Fails for 0 = back. "all": several are allowed, Enter = none is named
  local answer number wrong
  while read -rp "$1" answer || exit 0; do
    if [ $# = 3 ] && [[ $answer =~ ^[0-9]+(\ *[,\ ]\ *[0-9]+)*$ ]]; then answer=${answer//,/ }; fi # a comma only between numbers
    read -ra NUMBERS <<< "$answer"
    if [ $# = 2 ]; then NUMBERS=("$answer"); fi
    if [ "${NUMBERS[*]}" = 0 ]; then DONE=""; return 1; fi
    wrong=""
    for number in "${NUMBERS[@]}"; do [[ $number =~ ^[1-9][0-9]?$ && $number -le $2 ]] || wrong=yes; done
    [ -n "$wrong" ] || return 0
    t "Такого номера нет. Нужен номер из списка, 0 = назад." "There is no such number. Take one from the list, 0 = back."; drop 0.5 # never repeats what was typed, it could be a key
  done
}

pause() { # the result stays until an Enter that comes after it. What is typed or pasted here is not shown and answers nothing else
  stty -echo
  drop 0.1
  printf '\n%s\n' "$(t "Нажми Enter, чтобы вернуться в меню." "Press Enter to go back to the menu.")"
  read -rt "$IDLE" _ || exit 0
  drop 0.5
  stty "$TTY"
}

size() { # <bytes>: 8.0 MB, 8,0 МБ
  numfmt --to=iec --suffix=B "$1" | sed -E "s/[KMGT]?B$/ &/; $(t 's/\./,/; s/K/К/; s/M/М/; s/G/Г/; s/T/Т/; s/B/Б/' '')"
}

look() { # asks S3 for its list: the folder and the folders of the apps in it. FOUND: see by_time
  local list
  FOUND="" S3_STATE=none
  [ -n "$S3_BUCKET" ] || return 0
  S3_STATE=silent
  step "смотрю копии в S3" "look at the backups in S3"
  if list=$(LIMIT=20 s3 lsf -R --max-depth 2 --files-only --format sp --separator ' ' "store:$(place)" 2>> "$LOG"); then
    S3_STATE=ok
    FOUND=$(by_time <<< "$list")
  fi
  ticker_off none
}

page() { # what is on this server, what is saved and where to. AT = where the cursor starts
  local apps app line time bytes zone=" (%Z)" names host count used total free percent colour limit="" mark
  apps=$(list_apps)
  if [ -n "$apps" ] && systemctl is-active -q app-backup.timer; then limit=$(date -u -d "26 hours ago" +%Y-%m-%d_%H-%M-%S); fi
  for app in $apps; do
    name_app "$app"
    line=$(ours "$app" <<< "$FOUND")
    read -r time _ _ bytes _ <<< "$line"
    mark="" colour=""
    if is_off "$app"; then mark=" · $(t выключено "switched off")"; elif [[ $time < $limit ]]; then mark=" · $(t старая old)" colour=$Y; fi
    if [ "$S3_STATE" != ok ]; then row "$TITLE" "$(t "неизвестно без S3" "unknown without S3")" "$Y"
    elif [ -z "$line" ]; then row "$TITLE" "$(t "с этого сервера копии ещё нет" "no backup of this server yet")" "$Y"
    else row "$TITLE" "$(when "$time" "$zone") · $(size "$bytes")$mark" "$colour"; zone=""; fi # the name of the clock once
  done
  AT=1
  last_night "$(t "Ночная копия" "Night backup")"
  if [ -n "$apps" ]; then
    if [ -z "$S3_BUCKET" ] || [ -z "$AGE_KEY" ]; then AT=4; fi
    mapfile -t names < <(not_saved)
    if [ "${#names[@]}" -gt 0 ]; then
      line=$(printf ', %s' "${names[@]:0:3}")
      if [ "${#names[@]}" -gt 3 ]; then line+=$(t " и ещё $((${#names[@]} - 3))" " and $((${#names[@]} - 3)) more"); fi
      row "$(t "Не сохраняется" "Not saved")" "${line:2}"
    fi
    if [ -n "$limit" ]; then row "$(t Расписание Schedule)" "$(t "каждый день в" "every day at") $(night_time) ($(date +%Z))"
    else row "$(t Расписание Schedule)" "$(t выключено off)" "$Y"; fi
  elif is_node; then AT=0; row "$(t Приложения Apps)" "$(t "не найдены" "none found")"
  else AT=2; row "$(t Приложения Apps)" "$(t "не найдены. Новый сервер? Восстановить: пункт 2" "none found. A new server? Restore: 2")"; fi
  if [ "$AT" != 0 ]; then
    if [ -n "$AGE_KEY" ]; then row "$(t Шифрование Encryption)" "$(t включено on), ${AGE_KEY:0:8}...${AGE_KEY: -4}"
    elif [ "$AT" = 2 ]; then row "$(t Шифрование Encryption)" "$(t "ключ ещё не задан" "no key yet")"
    else row "$(t Шифрование Encryption)" "$(t "ключ ещё не задан: восстановить можно, делать копии нельзя" "no key yet: restore works, backups do not")" "$Y"; fi
    host=${S3_URL#*://} host=${host%/}
    if [[ $host == *twcstorage.ru ]]; then host="Timeweb · $host"; else host="· $host"; fi
    if [ "$S3_STATE" != none ]; then row "$(t Отправка Upload)" "S3 $host · $(place)"
    elif [ "$AT" = 2 ]; then row "$(t Отправка Upload)" "$(t "S3 ещё не настроен, пункт 2 спросит сам" "S3 is not set up yet, 2 will ask")"
    else row "$(t Отправка Upload)" "$(t "S3 ещё не настроен, пункт 4" "S3 is not set up yet, choose 4")" "$Y"; fi
    if [ "$S3_STATE" = silent ]; then row S3 "$(t "НЕ отвечает. Подробности" "does NOT answer. Details"): $LOG" "$R"; fi
    if [ "$S3_STATE" = ok ]; then
      read -r count bytes <<< "$(awk 'NF { n++; sum += $4 } END { printf "%d %.0f\n", n, sum }' <<< "$FOUND")"
      case $count in *1[1-4]) line=копий ;; *1) line=копия ;; *[234]) line=копии ;; *) line=копий ;; esac
      row "$(t "Занято в S3" "Used in S3")" "$(size "$bytes") · $count $(t "$line" "$(if [ "$count" = 1 ]; then echo backup; else echo backups; fi)")"
    fi
  fi
  read -r used total free percent <<< "$(df -BG --output=used,size,avail,pcent / | tail -n 1 | tr -d G%)"
  if [ "$percent" -ge 90 ]; then colour=$R; elif [ "$percent" -ge 80 ]; then colour=$Y; else colour=""; fi
  row "$(t "Диск сервера" "Server disk")" \
    "$(t "$used из $total ГБ ($percent%) · свободно $free ГБ" "$used of $total GB ($percent%) · $free GB free")" "$colour"
  if newer "$ETC/newest"; then row "$(t Обновление Update)" "● $(t "есть версия" "new version") $NEWEST" "$Y"; fi
  echo
  box "App Backup"
  echo
}

# ---------- start ----------

if [ "$EUID" != 0 ]; then t "Запусти от root: sudo bash $0" "Run it as root: sudo bash $0"; exit 1; fi
case ${1:-backup} in backup | night) ;; *) sed -n '2,12p' "$0"; exit 2 ;; esac
load
face
exec 9> /run/app-backup.lock # opened only once: a second time would give the lock back
if [ "${1:-}" = night ]; then night
elif ! flock -n 9; then
  t "app-backup уже запущен: другое окно или ночная копия, подожди и повтори." "app-backup is already running. Another window or the night backup: wait and try again."
  exit 1
fi
install -d -m 700 "$ETC" "$STORE"
clean_work # only a power cut leaves something there
SERVER=$(hostname -s)
SERVER=${SERVER//[^A-Za-z0-9-]/-}
find_apps
[ -e "$SOURCES" ] || echo "# Where the code of a folder comes from, for example your own fork: /folder = https://address" > "$SOURCES"
if ! command -v age > /dev/null || ! command -v rclone > /dev/null; then
  TITLE=$(t "Нужные программы" tools)
  attempt install_tools age unzip
  if [ "$RC" != 0 ]; then exit 1; fi
fi
if [ -n "${1:-}" ]; then
  backup "${2:-}"
  [ -n "$FAILED" ] || exit 0
  [ -z "$NIGHT" ] || alarm "$FAILED"
  exit 1
fi

if ! TTY=$(stty -g); then t "Меню нужен терминал. Без него: bash $0 backup" "The menu needs a terminal. Without one: bash $0 backup"; exit 1; fi
trap leave EXIT
[ -n "$(find "$ETC/newest" -mmin -1440 2> /dev/null)" ] || curl -fsSL -m 3 "$GITHUB" 2> /dev/null | grep '^VERSION=' > "$ETC/newest" || true # once a day, 3 seconds at most
look
while true; do
  page
  DONE=yes # an action has a result to read
  menu "$AT" "1|$(t "Сделать копию" "Back up now")|$G$B" "2|$(t Восстановить Restore)|$G$B" "" \
    "3|$(t Расписание Schedule)" "4|$(t Настройки Settings)" "" "6|$(t "Обновить скрипт" "Update this script")" "7|$(t "Удалить скрипт" "Remove this script")" "" "0|$(t Выход Exit)"
  case $CHOICE in
    1) backup ;;
    2) restore ;;
    4) settings_menu ;;
    3 | 6) # the schedule starts the program at its place, and the update replaces it there
      if [ "$(readlink -f "$0")" != "$PROGRAM" ]; then t "Запущен другой файл: $0. Для этого пункта открой программу командой app-backup." "This is another file: $0. For this, open the program with the command app-backup."
      elif [ "$CHOICE" = 3 ]; then schedule; else update; fi ;;
    7) remove ;;
    0) exit 0 ;;
    *) DONE="" ;;
  esac
  [ -z "$DONE" ] || pause
  rows=$(stty size)
  printf '\e[%dH' "${rows% *}"; printf '\n%.0s' $(seq "${rows% *}"); printf '\e[H' # pushed up, not wiped: it stays in the history of the terminal
  [ -z "$DONE" ] || look
done
# end of app-backup
