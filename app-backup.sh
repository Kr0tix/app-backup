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
#   app-backup night         what the schedule starts, every day, week or month
#   app-backup logs          what the timer of a node starts every hour: its logs, encrypted, to S3
# shellcheck disable=SC2013,SC2016,SC2032,SC2033 # words, not lines; templates of Docker; undo_restore has a docker() of its own
set -euo pipefail
shopt -s inherit_errexit nullglob
umask 077
export HOME=/root

VERSION=1.2
PROGRAM=/usr/local/sbin/app-backup # the schedule starts it there, the update replaces it there
GITHUB=https://raw.githubusercontent.com/SlopMole/app-backup/main/app-backup.sh # only tested versions
ETC=/etc/app-backup             # settings.conf, apps.conf (the list of apps), sources.conf
APPS=$ETC/apps.conf
SOURCES=$ETC/sources.conf       # where the code of a folder comes from, one line per folder
STORE=/var/backups/app-backup   # the last encrypted files of every app, and code from Git for comparison, see keep_code
WORK=$STORE/work                # unencrypted; exists only while a backup or restore runs
NOTE=$WORK/app-backup/note.txt  # goes into every backup: versions, names of containers and volumes
CODE=$WORK/app-backup/code.txt  # goes into the backup if folders come from Git: <folder> <commit> <branch> <address>
LOGS=/var/log/app-backup        # two files for every run, see open_run
RESULT=$STORE/.result           # the current step, or the summary after success
SETTINGS=(MENU_LANG S3_URL S3_REGION S3_BUCKET S3_FOLDER S3_KEY S3_SECRET AGE_KEY APPS_SEEN COPIES NIGHT_OFF) # APPS_SEEN: see remember. COPIES: how many of every app stay in STORE
UNIT=/etc/systemd/system/app-backup # .service and .timer. Only systemd knows if the schedule is on, and when it runs
STAMP=/var/lib/systemd/timers/stamp-app-backup.timer # when the timer has run last, for systemd
ALARM=/etc/profile.d/app-backup.sh  # the red line at the login after a run by schedule that went wrong
LAST_RUN=$ETC/last-run          # the last run by schedule: "<date>|<what failed>"
NIGHT=""                        # the start of a run by schedule
LOG_UNIT=/etc/systemd/system/log-upload # .service and .timer for the logs of a node, see "node logs"
OLD_SENDER=/usr/local/sbin/log-upload   # the program that they started before
NODE=""                         # "page" or "hourly" in a process that has loaded the settings of the node logs, not those of the backups
RUN=""                          # set while a run writes its log: the name of its files
FAILED=""                       # which apps are not saved, or what else went wrong in this run. "" = nothing
HIDE=""                         # secrets, one per line: they never get into the log
MENU_LANG=ru                    # ru or en
GIT_LIMIT=600                   # seconds for one download of code
IDLE=1800                       # seconds without a key, then the menu ends by itself and gives the lock back
BYTES='* -text -ident -filter !working-tree-encoding' # tells Git to compare and write bytes, and to convert nothing
RCLONE=rclone-v1.76.0-linux-amd64
RCLONE_SHA256=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
KEY=""   # the private age key: only in this variable, only while one restore runs
TTY=""   # the settings of the terminal, only in the menu
TICKER="" # the process that shows the time of a step
TITLE=""   # the app that is worked on, or what else attempt() does
HEADING="" # what attempt() writes above its steps, if it is more than the name of the app

exec 3>&1 4<&0 # 3 = the operator's screen, 4 = the keyboard. Inside attempt() everything else goes to the log: 6 = its full part, 7 = the short one

t() { if [ "$MENU_LANG" = en ]; then wrap "$2"; else wrap "$1"; fi; } # <Russian> <English>

wrap() { # <text>: on the screen, lines wider than the window are broken at a space. The terminal would do it in the middle of a word
  if ! [ -t 1 ] || [ -z "${FACE:-}" ]; then echo "$1"; return; fi # never a line to copy: a command, one that begins with a folder, "/folder = https://..."
  LC_ALL=C.UTF-8 sed -E -e '/ && |^ *\/| = https/b' -e "/.{$((FACE + 1))}/ { s/(.{1,$((FACE - 2))})( +|$)/\1\n/g; s/\n$//; /^  /s/\n/\n  /g }" <<< "$1"
}

tell() { t "$1" "$2"; own "$(t "${3:-$1}" "${4:-$2}")" "$(t "$1" "$2")"; } # <Russian> <English> [the same for the short part of the log, if a name or an address must not be in it]
say() { ticker_off "•"; wrap "  $(tell "$@")" >&3; }
die() { ticker_off "${R}✘$N"; say "$@"; exit 1; }

step() { # <Russian> <English>: shown, remembered for the FAILED line, and watched until something else is said
  local me=$BASHPID text
  text=$(t "$@")
  echo "$text" > "$RESULT" # first, so that Ctrl-C right after the line on the screen names the right step
  ticker_off
  LAST=$text
  own "$TITLE: $text"
  [ -n "$FACE" ] || echo "  $text" >&3
  if [ -t 3 ]; then ticker "$me" "$text" 4<&- 9>&- & TICKER=$!; fi
}

ticker() { # <process of the step> <text>: only in a terminal, on one line
  local began=$EPOCHSECONDS now="" time="" pause=5 i=0 signs=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
  [ -z "$FACE" ] || { pause=0.1; fit "$2" "$((FACE - 14))"; } # a line that wraps would be written anew ten times a second
  exec 5<> <(:) # nothing ever comes from here: "read" is a sleep that leaves no process behind
  while read -rt "$pause" -u 5 || kill -0 "$1"; do
    if [ "$now" != "$EPOCHSECONDS" ]; then now=$EPOCHSECONDS time=$(took "$began"); fi
    if [ -z "$FACE" ]; then printf '\r\e[K  %s: %s' "$2" "$time" >&3; else
      printf '\r\e[K  %s %s  %s' "$G${signs[i++ % 10]}$N" "$FIT" "$D$time$N" >&3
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

clean_work() { # a run of the node logs cleans up only its own: a backup can be under way
  if [ "$NODE" = hourly ]; then rm -f /var/lib/log-upload/upload.tmp; else rm -rf /var/backups/app-backup/work /var/backups/app-backup/*.part; fi
}

unstick() { # <process>: a fault of Bash ("wait_sigint_handler" in its jobs.c): Ctrl-C just when it begins to wait makes it send itself Ctrl-C for ever. Only such a Bash keeps Ctrl-C blocked, two thirds of the time: one look is not enough
  local child
  for child in $(pgrep -P "$1"); do unstick "$child"; done
  if [ "/proc/$1/exe" -ef "/proc/$BASHPID/exe" ] && [ "$(for _ in {1..20}; do grep '^SigBlk:.*[2367abef]$' "/proc/$1/status"; done | wc -l)" -ge 5 ]; then kill -KILL "$1"; fi
}

attempt() { # <function> [app]: any failing command ends the function. Never call attempt after "if", "&&" or "||"
  local text
  echo "$B${HEADING:-$TITLE}:$N"
  HEADING=""
  BEGAN=$EPOCHSECONDS
  set +e
  ( # nothing stops this shell, so it always cleans up. The one inside could fail to: if Ctrl-C comes just when a command starts, Bash can break off the EXIT trap
    exec < /dev/null >&6 2>&1
    trap '' INT TERM HUP
    (
      set -e
      trap 'if [ $? = 0 ]; then ticker_off; else ticker_off "${R}✘$N"; fi' EXIT
      trap 'exit 130' INT TERM HUP
      "$@"
    ) &
    trap : INT TERM HUP # it ends only "wait". Before the "&" it would keep Ctrl-C from the shell inside
    wait "$!"
    while kill -0 "$!"; do # only after Ctrl-C, and then until it has ended: a look can come at the wrong moment
      for _ in {1..30}; do sleep 0.1; kill -0 "$!" || break; done
      unstick "$!"
    done 2> /dev/null
    trap '' INT TERM HUP
    wait "$!"
    RC=$?
    if [ "$1" = restore_app ] && [ -e "$WORK/created" ]; then undo_restore; fi # the hourly run of the node logs must never do that
    clean_work
    exit "$RC"
  )
  RC=$?
  set -e
  text="$TITLE: $(cat "$RESULT")"
  if [ "$RC" = 0 ]; then own "OK ${text%%$'\n'*}" "OK $text"; echo "${G}OK$N $text"; return; fi
  text="$TITLE, $(t шаг step): $(cat "$RESULT"), $(t код "exit code") $RC"
  own "$(t ОШИБКА FAILED) $text"
  wrap "$R$(t ОШИБКА FAILED)$N $text"
  details
}

details() { t "Подробности: пункт 7, верхняя строка." "Details: item 7, the first line."; }

# ---------- the log ----------

# Every run has two files. The short part may go into a chat: only lines that the script itself has written, no word of another program,
# no argument, no address, bucket or name of a server. The full part stays here: every command with all it has said, so client data too
open_run() { # <Russian> <English> [what has failed]: a run of this kind begins. Until it says otherwise it has failed
  local name old
  close_run
  # shellcheck disable=SC2046 # every folder is a word of its own
  HIDE=$(printf '%s\n' "$S3_KEY" "$S3_SECRET"; values $(sed -n 's/^copy *= *//p' "$APPS"))
  find "$LOGS" -name '*.full.log' -printf '%f %s\n' 2> /dev/null | sort -r |
    awk '{ sub(/\.full\.log$/, "", $1) } /_node-logs/ { if (++days > 14) print $1; next } (sum += $2) > 19000000 || ++runs > 99 { print $1 }' |
    while read -r old; do rm -f /var/log/app-backup/"${old:?}".log /var/log/app-backup/"${old:?}".full.log; done || true # the 100 newest runs, 20 MB, and 14 days of node logs
  printf -v name '%(%Y-%m-%d)T_node-logs' -1 # the hourly runs of a day share their files
  [ "$NODE" = hourly ] || until printf -v name '%(%Y-%m-%d_%H-%M-%S)T' -1; [ ! -e "$LOGS/$name.log" ]; do sleep 0.2; done
  if ! { install -d -m 700 "$LOGS" && exec 6>> "$LOGS/$name.full.log" 7>> "$LOGS/$name.log"; } 2> /dev/null; then
    exec 6> /dev/null 7>&6
    t "Лог не пишется: нет доступа к $LOGS. Работа идёт дальше." "No log is written: $LOGS is not accessible. The work goes on."
  fi
  RUN=$name FAILED=${3:--}
  own "$(t "$@")"
  own "app-backup $VERSION"
}

close_run() { # the last line is the same in every language. A run without it was cut off. FAILED=back: nothing was done, so nothing stays
  [ -n "$RUN" ] || return 0
  if [ "$FAILED" = back ]; then rm -f /var/log/app-backup/"${RUN:?}".log /var/log/app-backup/"${RUN:?}".full.log; fi
  { echo "${FAILED:+FAILED }${FAILED:-OK}" >&7; echo "${FAILED:+FAILED }${FAILED:-OK}" >&6; } 2> /dev/null || true
  RUN=""
  exec 6>&- 7>&-
}

own() { # <text> [the same for the full part]: a line of the script itself, in both parts. "": only in the full one. A full disk stops nothing
  [ -n "$RUN" ] || return 0
  [ -z "$1" ] || printf '%(%T)T  %s\n' -1 "${1//$'\n'/ }" >&7 || true
  printf '%(%T)T  %s\n' -1 "${2:-$1}" >&6 || true
} 2> /dev/null

values() { # <folder> ...: every line and every value in the .env files there, without quotes
  find /dev/null "$@" \( -name .git -o -name node_modules \) -prune -o -type f -name '*.env*' -exec cat {} + 2> /dev/null |
    awk 'function out(text) { gsub(/^[ \t"\047]+|[ \t\r"\047]+$/, "", text); print text }
      /^[ \t]*#/ { next } { out($0) } /=/ { sub(/^[^=]*=/, ""); out($0); if (sub(/[ \t]#.*/, "")) out($0) }' || true
}

hide() { # what a command says: its last 1000 lines, 1000 characters each, without the words of HIDE, and only when it has ended. So nothing else ever lies on the disk
  trap '' INT TERM HUP # also after Ctrl-C it writes what it has
  awk 'NR == FNR { if (length > 3) { i = ++n; while (i > 1 && length(word[i - 1]) < length) { word[i] = word[i - 1]; i-- } word[i] = $0 }; next }
    { line[m++ % 1000] = substr($0, 1, 9000) }
    END {
      if (m > 1000) print "(" m - 1000 " lines left out)"
      for (i = (m > 1000 ? m - 1000 : 0); i < m; i++) {
        text = line[i % 1000]; sub(/level=warning msg=.*/, "level=warning ***", text) # of Compose: they can name a part of a password
        for (k = 1; k <= n; k++) while (at = index(text, word[k])) text = substr(text, 1, at - 1) "***" substr(text, at + length(word[k]))
        print substr(text, 1, 1000)
      }
    }' <(printf '%s\n' "$HIDE") -
}

ran() { # <name for the short part> <command> ...: every command of another program. The data that it delivers go their way untouched, what else it says goes into the full part
  local rc=(0) name=$1 began=$EPOCHSECONDS
  shift
  if [ -z "$RUN" ]; then command "$@"; return; fi # a question for the page
  own "" "\$ ${*//$'\n'/ }"
  if [ -n "${QUIET:-}" ]; then command "$@" 2> /dev/null || rc=($?)
  elif [ /dev/stdout -ef /dev/fd/6 ]; then { command "$@" 2>&1 | hide >&6; } || rc=("${PIPESTATUS[@]}")
  else { { command "$@" 2>&1 >&5 5>&- | hide >&6 5>&-; } || rc=("${PIPESTATUS[@]}"); } 5>&1; fi
  own "  $name: $(t код code) ${rc[0]}, $((EPOCHSECONDS - began)) $(t с s)"
  if [ -n "${QUIET:-}" ] && [ "${rc[0]}" != 0 ]; then own "  $(t "Причину покажет" "This shows the reason"): cd $PWD && docker compose config -q"; fi
  return "${rc[0]}"
}

docker() {
  local name="docker $1" QUIET=""
  case $1 in
    compose | container | image | volume | network) name+=" $2" ;;
    exec) name="${8:-$4} $(t в in) $3" ;; # exec -i <container> <command>, or as in_db does it
  esac
  if [ "$name" = "docker compose config" ]; then QUIET=yes; fi # it prints whole lines of .env if one is wrong
  ran "$name" docker "$@"
}
tar() { ran tar tar "$@"; }
age() { ran age age "$@"; }
curl() { ran curl curl "$@"; }
unzip() { ran unzip unzip "$@"; }
apt-get() { ran "apt-get $1" apt-get "$@"; }
systemctl() { ran "systemctl $1" systemctl "$@"; }
logrotate() { ran logrotate logrotate "$@"; }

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
  echo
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
  [ "$FAILED" != back ] || close_run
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

agreed() { # <Russian> <English>: a question that needs a typed word. Anything else changes nothing, and says so
  local answer=""
  read -rp "$(t "$1 Напиши «да»: " "$2 Type yes: ")" answer || true
  drop 0.5
  [ "$answer" = "$(t да yes)" ] || { t "Ничего не изменено." "Nothing was changed."; return 1; }
}

place() { echo "$S3_BUCKET${S3_FOLDER:+/$S3_FOLDER}"; } # where the backups lie: the bucket, or a folder in it

load() { # A new setting never gets a name that an older version uses for itself, like KEEP: after a way back that one would believe the file
  local name
  for name in "${SETTINGS[@]}"; do printf -v "$name" ''; done
  COPIES=3 LOG_DIR=/var/log/remnanode # if the file has no line for it
  # shellcheck source=/dev/null
  if [ -e "$ETC/settings.conf" ]; then . "$ETC/settings.conf"; fi
  if [ "$MENU_LANG" != en ]; then MENU_LANG=ru; fi
  S3_FOLDER=${S3_FOLDER%/} # saved by an earlier version
}

save() { # complete or not at all. If it fails, the script ends here: "set -e" is off below "||", and what is in memory now is not what the next run will load
  local name all=""
  for name in "${SETTINGS[@]}"; do printf -v name '%s=%q\n' "$name" "${!name}"; all+=$name; done
  if install -d -m 700 "$ETC" && printf %s "$all" > "$ETC/settings.new" && mv -f "$ETC/settings.new" "$ETC/settings.conf"; then return; fi
  FAILED=-
  tell "НЕ сохранено, причина выше. Действуют прежние настройки. Есть ли место на диске, показывает главная страница." "NOT saved, see above. The settings of before still count. Is the disk full? The main page shows it."
  close_run
  exit 1
}

ask_s3() { # asks again until the values are valid, so rejected values are never used. Ctrl-C ends the script and saves nothing
  local wrong="" folder
  folder=$(t "Папка в бакете (/ = без папки)" "Folder in the bucket (/ = no folder)")
  if [ -n "$NODE" ]; then
    folder=$(t "Папка этой ноды в бакете" "Folder of this node in the bucket")
    t "S3 для логов ноды. Настройки копий (пункт 4) это не меняет." "S3 for the logs of the node. The settings of the backups (item 4) stay as they are."
  fi
  t "Enter оставляет значение в скобках. Ключи при вводе не видны." "Enter keeps the value in brackets. Keys stay invisible while you type."
  ask S3_URL "$(t "Адрес S3 (https://...)" "S3 address (https://...)")"
  ask S3_REGION "$(t "Регион S3" "S3 region")"
  ask S3_BUCKET "$(t "Бакет S3" "S3 bucket")"
  ask S3_FOLDER "$folder"
  ask S3_KEY "$(t "Ключ доступа S3 (access key)" "S3 access key")" hidden
  ask S3_SECRET "$(t "Секретный ключ S3 (secret key)" "S3 secret key")" hidden
  while [[ $S3_FOLDER == */ ]]; do S3_FOLDER=${S3_FOLDER%/}; done
  [[ $S3_URL =~ ^https?://[^[:space:]]+$ ]] || wrong+=" $(t "адрес S3" "S3 address"),"
  [[ $S3_BUCKET =~ ^[a-z0-9][a-z0-9.-]+$ ]] || wrong+=" $(t бакет bucket),"
  [[ $S3_FOLDER =~ ^([A-Za-z0-9][A-Za-z0-9._/-]*)?$ && ( -z $NODE || -n $S3_FOLDER ) ]] || wrong+=" $(t папка folder),"
  [[ $S3_KEY =~ ^[[:graph:]]+$ && $S3_SECRET =~ ^[[:graph:]]+$ ]] || wrong+=" $(t "ключи S3" "S3 keys"),"
  if [ -n "$wrong" ]; then
    t "НЕ сохранено, исправь:${wrong%,}. Ctrl-C = выход." "NOT saved, please correct:${wrong%,}. Ctrl-C = stop."
    ask_s3; return
  fi
  if [ -n "$NODE" ] && ! check_s3 "настройка S3 логов" "S3 settings of the logs"; then # the timer goes on with what is saved
    t "НЕ сохранено. Действуют прежние настройки." "NOT saved. The settings of before still count."; return 1
  fi
  save
  t "Сохранено." "Saved."
  [ -n "$NODE" ] || check_s3 "настройка S3" "S3 settings"
}

check_s3() { # <Russian> <English>, the kind of run. Good only if a file could be written and read back
  local text="$SRANDOM $SRANDOM $SRANDOM" # new each time: only a real write can bring it back
  open_run "$@"
  if ! LIMIT=20 s3 lsf "store:$(place)" > /dev/null; then
    tell "S3 НЕ ответил. Проверь значения S3." "S3 did NOT answer. Check the S3 values."
  elif LIMIT=60 s3 rcat "store:$(place)/app-backup-test.txt" <<< "$text" && [ "$(LIMIT=60 s3 cat "store:$(place)/app-backup-test.txt")" = "$text" ]; then
    FAILED=""
    tell "S3 отвечает. Записал и прочитал файл в $(place)" "S3 answers. Wrote and read a file in $(place)" "S3 отвечает. Записал и прочитал файл" "S3 answers. Wrote and read a file"
  else
    tell "S3 отвечает, но записать файл и прочитать его НЕ вышло: отправлять туда нельзя." "S3 answers, but writing a file and reading it back FAILED: nothing can be uploaded there."
  fi
  close_run
  [ -z "$FAILED" ] || { details; return 1; }
}

ask_public() { # the public key for new backups. Fails if there is none afterwards
  local old=$AGE_KEY
  while ask AGE_KEY "$(t "Открытый ключ age (age1...)" "Public age key (age1...)")" hidden; [ "$AGE_KEY" != "$old" ]; do
    open_run "настройка ключа${NODE:+ логов}" "encryption key${NODE:+ of the logs}"
    if [[ $AGE_KEY == age1* ]] && age -r "$AGE_KEY" < /dev/null > /dev/null; then
      FAILED=""
      save
      tell "Сохранено: $(short_key)" "Saved: $(short_key)"
      [ -z "$old" ] || t "Копии и логи, отправленные раньше, открываются только прежним закрытым ключом. Не выбрасывай его." \
        "Backups and logs of before open only with the earlier private key. Do not throw it away."
      return
    fi
    AGE_KEY=$old # it could be the private key, so it is forgotten
    tell "НЕ сохранено: это не открытый ключ age. Он начинается с age1. Ctrl-C = выход." "NOT saved: this is not a public age key. It begins with age1. Ctrl-C = stop."
  done
  if [ -n "$old" ]; then t "Ключ остался прежним." "The key is the same as before."; else t "Ключ не задан, без него ничего не отправляется." "No key is set, and nothing is uploaded without one."; return 1; fi
}

limited() { [[ $COPIES =~ ^[1-7]$ ]]; } # only then old copies on this server are removed. With any other value all stay, it is never replaced by a guess

s3_page() {
  local none text colour=$Y
  none=$(t "не задан" "not set")
  row "$(t Адрес Address)" "${S3_URL:-$none}"
  row "$(t Регион Region)" "${S3_REGION:-$none}"
  row "$(t Бакет Bucket)" "${S3_BUCKET:-$none}"
  text=$none
  [ -z "$S3_BUCKET" ] || text=${S3_FOLDER:-$(t "нет, копии лежат прямо в бакете" "none, the backups lie directly in the bucket")}
  row "$(t Папка Folder)" "$text"
  row "$(t "Ключ доступа" "Access key")" "$(if [ -n "$S3_KEY" ]; then t "задан, не показывается" "set, not shown"; else echo "$none"; fi)"
  case $S3_STATE in ok) text=$(t "S3 отвечает" "S3 answers") colour=$G ;; none) text=$(t "S3 ещё не настроен" "S3 is not set up yet") ;; *) text=$(t "S3 НЕ отвечает" "S3 does NOT answer") colour=$R ;; esac
  row "$(t Связь Connection)" "$text" "$colour"
  box "$(t "Настройка S3" "S3 settings")"
  menu 1 "1|$(t Изменить Change)" "2|$(t "Проверить связь" "Test the connection")" "" "0|$(t Назад Back)"
  case $CHOICE in
    1) ask_s3 || true ;;
    2) if [ -n "$S3_BUCKET" ]; then check_s3 "проверка S3" "S3 test" || true; else t "S3 ещё не настроен. Сначала пункт 1." "S3 is not set up yet. First choose 1."; fi ;;
    *) DONE="" ;;
  esac
}

settings() {
  row "$(t "Ключ шифрования" "Encryption key")" "$(short_key)" "$([ -n "$AGE_KEY" ] || echo "$Y")"
  row "$(t Язык Language)" "$(t русский English)"
  box "$(t Настройки Settings)"
  menu 1 "1|$(t "Ключ шифрования" "Encryption key")" "2|$(t "Язык / Language" "Language / Язык")" "" "0|$(t Назад Back)"
  case $CHOICE in
    1) ask_public || true ;;
    2) MENU_LANG=$(t en ru); save; DONE="" ;;
    *) DONE="" ;;
  esac
}

short_key() { if [ -n "$AGE_KEY" ]; then echo "${AGE_KEY:0:8}...${AGE_KEY: -4}"; else t "ещё не задан" "not set yet"; fi; }

s3() { # rclone with the saved settings, without a config file. With its default of 10 retries a dead S3 takes 12 minutes
  local tries=${LIMIT:+2} # with a limit fewer, so that it can still say why
  RCLONE_LOW_LEVEL_RETRIES=${tries:-3} RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true \
    RCLONE_CONFIG_STORE_ENDPOINT=$S3_URL RCLONE_CONFIG_STORE_REGION=$S3_REGION \
    RCLONE_CONFIG_STORE_ACCESS_KEY_ID=$S3_KEY RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY=$S3_SECRET \
    ran "rclone $1" timeout --foreground "${LIMIT:-0}" rclone "$@" # LIMIT: seconds, 0 = none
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
  if ! docker compose version > /dev/null 2>&1; then tell "Сначала установи Docker с compose." "Install Docker with the compose plugin first."; return; fi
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
  DOCKER=""
  if [ ! -e "$APPS" ]; then
    [ -z "$APPS_SEEN" ] || { APPS_SEEN=""; save; } # at once: if Docker is silent now, the next start must not know the old names
    echo "# [app]: small letters, digits, _. copy: folders to save. start: folders where docker compose runs.
# db: Postgres container. volumes: other Docker volumes to save. skip: folders to save empty. No spaces in names.
# ask: file and name of the setting with the address of another app. Asked for at a restore if that app is not there.
# login: registry, user, file and name of the token in it. For images that can only be downloaded after a login." > "$APPS"
  fi
  remember
  HERE=$(timeout --foreground 20 docker container ls -a --format '{{.Names}} {{.Label "com.docker.compose.project"}} {{.Label "com.docker.compose.project.working_dir"}}' 2> /dev/null) ||
    return 0 # no Docker, or no answer: the next start asks again
  DOCKER=ok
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

name_app() { # <any name an app has or had>: APP = in the list and inside a backup, LABEL = in the names of new files, TITLE = on the screen. An app of your own: the same everywhere
  case $1 in
    bot | bot-bedolaga) APP=bot LABEL=bot-bedolaga TITLE=$(t "Бот Бедолага" "Bedolaga bot") ;;
    panel | panel-remnawave | remnawave-panel) APP=panel LABEL=remnawave-panel TITLE=$(t "Remnawave панель" "Remnawave panel") ;;
    sub | subscription-page) APP=sub LABEL=subscription-page TITLE="Subscription Page" ;;
    admin | admin-remnawave | remnawave-admin) APP=admin LABEL=remnawave-admin TITLE="Remnawave Admin" ;;
    web | web-caddy) APP=web LABEL=web-caddy TITLE=$(t "Веб-сервер Caddy" "Caddy web server") ;;
    *) APP=$1 LABEL=$1 TITLE=$1 ;;
  esac
}

by_time() { # lines "<bytes> <file>" -> "<date_time> <server> <app> <bytes> <file>", newest first. <app> is the name in the list, whatever the file calls it
  local n='[0-9]{2}' time rest='([A-Za-z0-9-]+)\.tar\.gz\.age$' list app names="" # the names: app/app_date_time_server, the same without a folder, and the old server-app-date-time
  time="([0-9]{4}-$n-${n}_$n-$n-$n)"
  list=$(sed -nE -e "s/^[0-9]+ ([a-z0-9_-]+)\/\1_${time}_$rest/\2 \3 \1 &/p" -e "s/^[0-9]+ ([a-z0-9_-]+)_${time}_$rest/\2 \3 \1 &/p" \
    -e "s/^[0-9]+ ([A-Za-z0-9-]+)-([a-z0-9_]+)-([0-9]{4})($n)($n)-($n)($n)($n)\.tar\.gz\.age$/\3-\4-\5_\6-\7-\8 \1 \2 &/p")
  for app in $(awk '{ print $3 }' <<< "$list" | sort -u); do name_app "$app"; names+=" $app $APP"; done
  awk -v names="$names" 'BEGIN { n = split(names, name); for (i = 1; i < n; i += 2) app[name[i]] = name[i + 1] } NF { $3 = app[$3]; print }' <<< "$list" | sort -r
}

ours() { awk -v server="$SERVER" -v app="$1" '$2 == server && $3 == app'; } # <app>: only its files of this server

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
  verb=""
  for verb; do [[ $verb == [-/]* ]] || break; done # behind the folders comes what it has to do
  ran "git $verb" timeout --foreground "$GIT_LIMIT" git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=120 -c core.quotePath=false "$@" 4<&- 9>&-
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
  local dir ids path name names volume images project tables="" skip=() code=() i list time rc=(0 0) COMMIT BRANCH URL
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
    ran "docker container inspect" xargs docker container inspect -f 'project {{index .Config.Labels "com.docker.compose.project"}}
container {{slice .Name 1}}
image {{.Config.Image}} {{.Image}}{{range .Mounts}}{{if eq .Type "volume"}}
volume {{.Name}}{{end}}{{end}}{{range $name, $_ := .NetworkSettings.Networks}}
uses {{$name}}{{end}}' <<< "$ids" >> "$NOTE"
    ids=$(sed -n 's/^image .* //p' "$NOTE" | sort -u) # of the images
    ran "docker image inspect" xargs docker image inspect -f 'digest {{.Id}} {{.RepoDigests}}' <<< "$ids" >> "$NOTE" || echo "digest unknown" >> "$NOTE"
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
  cat "$NOTE" || true # only in the full part of the log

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
  while read -r time _ _ _ path; do
    [ -z "$path" ] || { own "$(t "удаляю с этого сервера копию от" "remove from this server the backup of") $(when "$time" ":%S")"; rm "$STORE/$path"; }
  done <<< "$list"

  step "отправляю файл в S3" "upload to S3"
  s3 copyto "$STORE/$name" "store:$(place)/$LABEL/$name"
  printf '%s, %s\n  %s\n  %s\n' "$(size "$(stat -c %s "$STORE/$name")")${tables:+, $tables $(t таблиц tables)}" "$(took)" \
    "$(t "в S3" "in S3"): $(place)/$LABEL/$name" "$(t "на сервере" "on this server"): $STORE" > "$RESULT"
}

complete() { # is all there that a backup needs?
  if [ -z "$(list_apps)" ]; then tell "Приложений на этом сервере не найдено, сохранять нечего." "No app was found on this server, there is nothing to back up."
  elif [ -z "$S3_BUCKET" ]; then tell "S3 ещё не настроен: app-backup, пункт 4." "S3 is not set up yet: app-backup, 4."
  elif [ -z "$AGE_KEY" ]; then tell "Ключ шифрования ещё не задан: app-backup, пункт 6." "There is no encryption key yet: app-backup, 6."
  else return 0; fi
  return 1
}

backup() { # [app]: this one; in the menu it asks. If nobody names one: all that are not switched off. FAILED = which not, "" = all is saved
  local app apps=() i failed="" kind=("копия вручную" "backup by hand" "$(t "не начата" "not started")")
  [ -z "$NIGHT" ] || kind[0]="копия по расписанию" kind[1]="backup by schedule"
  [ -n "$TTY" ] || open_run "${kind[@]}" # nobody sees the screen, so the log also says why nothing was begun
  if [ -n "$TTY" ] && [ -n "$(list_apps)" ]; then # the menu asks for what is missing
    [ -n "$S3_BUCKET" ] || ask_s3 || return 0
    [ -n "$AGE_KEY" ] || ask_public || return 0
  fi
  complete || return 0
  if [ -n "$TTY" ]; then
    mapfile -t apps < <(list_apps)
    t "Что сохранить?" "What to back up?"
    app_items
    choose all || return 0
    for i in "${!apps[@]}"; do [[ " ${NUMBERS[*]} " == *" $((i + 1)) "* ]] || unset "apps[i]"; done
    open_run "${kind[@]}"
  elif [ -n "${1:-}" ]; then apps=("$1"); fi
  if [ "${#apps[@]}" = 0 ]; then mapfile -t apps < <(due); fi
  if [ "${#apps[@]}" = 0 ]; then tell "Все приложения выключены, сохранять нечего." "All apps are switched off, there is nothing to save."; return; fi
  need_docker
  [ "$RC" = 0 ] || return 0
  for app in "${apps[@]}"; do
    name_app "$app"
    attempt backup_app "$app"
    if [ "$RC" = 130 ]; then FAILED=$(t прервана interrupted); t "Прервано, дальше не сохраняю." "Interrupted, the rest is not saved."; return; fi
    if [ "$RC" != 0 ]; then failed+="${failed:+, }$TITLE"; fi
  done
  FAILED=$failed
  if [ -n "$failed" ]; then t "НЕ сохранено: $failed. Причина выше, у слова ОШИБКА." "NOT saved: $failed. See FAILED above."; return; fi
  t "Готово, всё сохранено." "Done, everything is saved."
  for app in $(due); do [[ " ${apps[*]} " == *" $app "* ]] || return 0; done
  if [ -n "$NIGHT" ] || ! waiting; then rm -f "$ALARM"; fi # everything is saved. A run by schedule that waits still needs its line, and removes it itself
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

undo_restore() { # only if existing() had found nothing: what it finds now was created by this run
  local kind name left
  # shellcheck source=/dev/null
  . "$WORK/created" # COPY and OWN
  HIDE+=$'\n'$(values "${COPY[@]}")
  docker() { ran "docker $1 $2" timeout -s KILL 60 docker "$@"; } # a Docker that hangs must not hide the result from the operator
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
  Check it letter by letter: $1 will send its access token there." \
    "$1 обращается к другому приложению, а его здесь ещё нет. Спрашиваю его адрес." "$1 talks to another app that is not here yet. Asking for its address."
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
    token=${token//[[:space:]]/} new=yes HIDE+=$'\n'$token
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

  declare -p COPY OWN > "$WORK/created" # from here on a failure or Ctrl-C removes what was created, see attempt
  step "раскладываю папки по местам" "unpack the folders"
  unlock | tar -C / --numeric-owner --anchored "${INSIDE[@]}" -xzp "${COPY[@]#/}"
  HIDE+=$'\n'$(values "${COPY[@]}")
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

  step "собираю и создаю контейнеры" "build and create the containers"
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

  rm "$WORK/created" # everything is in place, from here on nothing is removed
  grep -qxF "[$1]" "$APPS" || cat "$WORK/app-backup/app.conf" >> "$APPS"
  for i in "${code[@]}"; do read -r path _ _ url <<< "$i"; add_source "$path" "$url"; done
  summary="${tables:+, $tables $(t таблиц tables)}, $(took)"
  echo "$(t "на месте, не запущено" "in place, not started")$summary" > "$RESULT"
  [ "${#START[@]}" -gt 0 ] || return 0
  ticker_off
  say "Запустить сейчас: $TITLE? Только если на старом сервере оно выключено." "Start $TITLE now? Only if the old copy is off."
  printf '  %s ' "$(t "Напиши start, или нажми Enter, чтобы не запускать:" "Type start, or press Enter to leave it stopped:")" >&3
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
  local apps files i time server bytes text count=20 # after 21: 99, more than that choose() does not take
  [ -n "$S3_BUCKET" ] || ask_s3 || true
  open_run восстановление restore # before the first question to S3, so that the log says why it failed
  TITLE=S3 look
  if [ "$S3_STATE" != ok ]; then tell "S3 не ответил." "S3 did not answer."; details; return; fi
  FAILED=back
  if [ -z "$FOUND" ]; then t "В S3 ещё нет копий." "There are no backups in S3 yet."; return; fi
  mapfile -t apps < <(awk '{ print $3 }' <<< "$FOUND" | sort -u)
  drop 0.1 # what was typed while S3 was asked
  t "Что восстановить?" "What to restore?"
  app_items restore
  choose || return 0
  name_app "${apps[NUMBERS[0] - 1]}"
  mapfile -t files < <(awk -v app="$APP" '$3 == app' <<< "$FOUND")
  while true; do
    t "$TITLE, последние копии (по часам этого сервера):" "$TITLE, the newest backups (clock of this server):"
    ITEMS=()
    for ((i = 0; i < ${#files[@]} && i < count; i++)); do
      read -r time server _ bytes _ <<< "${files[i]}"
      text=$(size "$bytes"); letters "$text"
      printf -v "ITEMS[i]" '%s  %*s%s  %s' "$(when "$time" ":%S")" "$((8 - LETTERS))" "" "$text" "$server"
    done
    if [ "${#files[@]}" -gt 99 ] && [ "$count" = 99 ]; then t "  (показаны 99 последних, остальные лежат в S3)" "  (these are the 99 newest, the others are in S3)"
    elif [ "${#files[@]}" -gt "$count" ]; then ITEMS+=("$(t "Показать более старые (ещё $((${#files[@]} - 20)))" "Show older ones ($((${#files[@]} - 20)) more)")"); fi
    choose || return 0
    if [ "$count" = 99 ] || [ "${NUMBERS[0]}" != 21 ]; then break; fi
    count=99
  done
  read -r time _ _ _ FILE <<< "${files[NUMBERS[0] - 1]}"
  FAILED=-
  need_docker
  [ "$RC" = 0 ] || return 0
  until ask_key; do t "Это не закрытый ключ age." "This is not a private age key."; done
  HIDE+=$'\n'$KEY
  HEADING="$TITLE, $(t копия backup) $(when "$time" ":%S")"
  own "$HEADING"
  attempt restore_app "$APP"
  KEY=""
  if [ "$RC" = 0 ]; then FAILED=""; else FAILED=$TITLE; fi
  remember
}

# ---------- schedule ----------

alarm() { # <what is missing>: silent as long as a run by schedule lives, only in a shell that somebody looks at
  echo "$NIGHT|$1" > "$LAST_RUN"
  install -m 644 /dev/stdin "$ALARM.new" << END
case \$- in *i*) [ ! -t 1 ] || [ "\$(timeout 2 systemctl is-active app-backup.service)" = activating ] ||
  printf '\033[31m%s\033[0m\n' '$(t "app-backup: копия по расписанию $NIGHT НЕ вышла: $1. Сделай копию сейчас: app-backup, пункт 1, Enter = всё." \
    "app-backup: backup by schedule $NIGHT FAILED: $1. Back up now: app-backup, 1, Enter = all.")' ;; esac
END
  mv "$ALARM.new" "$ALARM"
}

night() { # everything that comes before a run by schedule. The red line comes first, so a run that is killed or loses its power leaves it there
  NIGHT=$(date "+%d.%m.%Y %H:%M")
  alarm "$(t прервана interrupted)"
  sleep "$(awk '{ print ($1 < 300) ? 300 - $1 : 0 }' /proc/uptime)" # after a start of the server Docker, network and databases need a while
  if flock -w 3600 9; then load; return; fi # again: what was changed in an open menu meanwhile counts
  open_run "копия по расписанию" "backup by schedule" "$(t "не начата" "not started")" # its files are its own, so it needs no lock
  alarm "$FAILED"
  tell "app-backup был занят больше часа: открытое меню или другая копия." "app-backup was busy for more than an hour: an open menu or another backup."
  close_run
  exit 1
}

waiting() { [ "$(command systemctl is-active app-backup.service)" = activating ]; } # a run by schedule. The menu has the lock, so it can only wait

last_run() { # DATE TEXT COLOUR: when the last run by schedule was, and how it went
  local failed="" more
  DATE="" COLOUR="" TEXT=$(t "ещё не было" "none yet")
  IFS='|' read -r DATE failed 2> /dev/null < "$LAST_RUN" || true
  more=${failed//[^,]/}
  if waiting; then DATE="" TEXT=$(t "ждёт, пока это меню закроют" "waits until this menu is closed") COLOUR=$Y
  elif [ -n "$failed" ] && [ -e "$ALARM" ]; then TEXT="$(t "НЕ вышла" FAILED): ${failed%%,*}${more:+ $(t "и ещё ${#more}" "and ${#more} more")}" COLOUR=$R
  elif [ -n "$failed" ]; then TEXT=$(t "НЕ вышла, потом сохранено вручную" "FAILED, saved by hand since")
  elif [ -n "$DATE" ]; then TEXT=$(t "всё сохранено" "all is saved"); fi
}

read_plan() { # WHEN, TIME: what stands in the timer, also if it is off. Without one: every day at 03:00
  IFS='|' read -r WHEN TIME < <(sed -nE 's/^OnCalendar=(.*) (..:..):00$/\1|\2/p' "$UNIT.timer" 2> /dev/null) || WHEN='*-*-*' TIME=03:00
}

plan() { # the same in words
  local day=${WHEN##*-}
  case $WHEN in
    '*-*-*') t "каждый день в $TIME" "every day at $TIME" ;; *[0-9]) t "каждый месяц, ${day#0} числа, в $TIME" "every month on day ${day#0} at $TIME" ;;
    Mon*) t "каждый понедельник в $TIME" "every Monday at $TIME" ;; Tue*) t "каждый вторник в $TIME" "every Tuesday at $TIME" ;;
    Wed*) t "каждую среду в $TIME" "every Wednesday at $TIME" ;; Thu*) t "каждый четверг в $TIME" "every Thursday at $TIME" ;;
    Fri*) t "каждую пятницу в $TIME" "every Friday at $TIME" ;; Sat*) t "каждую субботу в $TIME" "every Saturday at $TIME" ;; *) t "каждое воскресенье в $TIME" "every Sunday at $TIME" ;;
  esac
}

next_run() { # its date as systemd says, or nothing
  local day clock
  day=$(systemctl show -p NextElapseUSecRealtime --value app-backup.timer) || true # not "< <(...)": that ends later than the log
  read -r _ day clock _ <<< "$day"
  [ -z "$clock" ] || echo "${day:8:2}.${day:5:2}.${day:0:4} ${clock:0:5}"
}

timer_on() { # WHEN TIME. systemd counts from the last run and starts at once what it takes for overdue. So a timer that runs is stopped first, and its memory gets the time of now:
  # without it systemd would count from the moment the old timer was switched on. A start of the server changes nothing there, so a missed run is still made up
  printf '[Unit]\nDescription=app-backup: backup by schedule\n\n[Service]\nType=oneshot\nExecStart=%s night\nNice=19\nTimeoutStartSec=3h\n' "$PROGRAM" > "$ETC/service.new" &&
    printf '[Unit]\nDescription=app-backup: schedule\n\n[Timer]\nOnCalendar=%s %s:00\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n' "$WHEN" "$TIME" > "$ETC/timer.new" &&
    chmod 644 "$ETC/service.new" "$ETC/timer.new" && # whatever fails before here, the old schedule goes on. One that is not there cannot be stopped:
    { [ "$(systemctl show -p ActiveState --value app-backup.timer)" = inactive ] || systemctl stop app-backup.timer; } &&
    mv -f "$ETC/service.new" "$UNIT.service" && mv -f "$ETC/timer.new" "$UNIT.timer" && systemctl daemon-reload &&
    install -d "${STAMP%/*}" && touch "$STAMP" && systemctl enable -q --now app-backup.timer
}

timer_off() { # and a run that waits. Good only if systemd says of both that they do not run
  systemctl disable -q --now app-backup.timer && systemctl stop app-backup.service &&
    [ "$(systemctl is-active app-backup.timer app-backup.service | grep -cxE 'inactive|failed|unknown')" = 2 ] && { [ ! -e "$ALARM" ] || rm -f "$ALARM" "$LAST_RUN"; } # or the page would say that somebody has saved it by hand
}

change() { # <timer_on, timer_off, logs_on or logs_off> [<Russian> <English>]: what to say if it was done
  local next
  open_run "настройка расписания" "schedule settings"
  if ! "$1"; then tell "Не получилось. Что сейчас включено, показывает страница." "It did not work. The page shows what is on now."; details; return; fi
  FAILED=""
  if [ $# = 3 ]; then tell "$2" "$3"; return; fi
  next=$(next_run)
  tell "Сохранено: $(plan) ($(date +%Z)). Следующая копия $next" "Saved: $(plan) ($(date +%Z)). Next backup $next"
}

keep() { open_run "настройка расписания" "schedule settings"; save; FAILED=""; } # a change of page 5 that systemd has no part in

number() { # <variable> <question> <highest>: fails if it is something else
  ask "$1" "$2"
  if [[ ${!1} =~ ^[1-9][0-9]?$ ]] && [ "${!1}" -le "$3" ]; then return; fi
  t "Нужно число от 1 до $3. Ничего не изменено." "It has to be a number from 1 to $3. Nothing was changed."; return 1
}

schedule() { # one change, then back to the main page, which shows it
  local app apps saved="" off="" on="" day="" days=MonTueWedThuFriSatSun DATE TEXT COLOUR WHEN TIME
  read_plan
  if systemctl is-active -q app-backup.timer; then on=yes; fi
  if [ -n "$on" ]; then row "$(t Расписание Schedule)" "$(plan) ($(date +%Z))" "$G"; else row "$(t Расписание Schedule)" "$(t выключено off)" "$Y"; fi
  row "$(t Следующая Next)" "$(if [ -n "$on" ]; then next_run; else t нет none; fi)"
  last_run
  row "$(t Последняя Last)" "${DATE:+$DATE · }$TEXT" "$COLOUR"
  for app in $(list_apps); do name_app "$app"; if is_off "$app"; then off+=", $TITLE"; else saved+=", $TITLE"; fi; done
  saved=${saved:2}
  row "$(t Сохраняются Saved)" "${saved:-$(t нет none)}${off:+. $(t Выключены "Switched off"): ${off:2}}"
  row "$(t "На сервере" "On the server")" "$(kept)$(! limited || t " каждого приложения" " of every app")" "$(limited || echo "$Y")"
  row "$(t "В S3" "In S3")" "$(t "все копии, скрипт там ничего не удаляет" "all backups, the script deletes nothing there")"
  box "$(t "Расписание и хранение" "Schedule and copies")"
  menu 1 "1|$(t "Как часто" "How often")" "2|$(t Время Time)" "3|$(t "Какие приложения сохранять" "Which apps to save")" \
    "4|$(t "Сколько копий хранить на сервере" "How many backups stay on the server")" "" "0|$(t Назад Back)"
  case $CHOICE in
    1)
      t "Как часто делать копию?" "How often to make a backup?"
      ITEMS=("$(t "Каждый день" "Every day")" "$(t "Каждую неделю" "Every week")" "$(t "Каждый месяц" "Every month")" "$(t "Выключить расписание" "Switch the schedule off")")
      choose || return 0
      if [ "${NUMBERS[0]}" = 4 ]; then change timer_off "Расписание выключено." "The schedule is off."; return; fi
      complete || return 0
      case ${NUMBERS[0]} in
        1) WHEN='*-*-*' ;;
        2)
          day=${days%%"${WHEN:0:3}"*} day=$((${#day} / 3 % 7 + 1)) # the one of now, or Monday
          number day "$(t "День недели (1 = понедельник, 7 = воскресенье)" "Day of the week (1 = Monday, 7 = Sunday)")" 7 || return 0
          WHEN="${days:day * 3 - 3:3} *-*-*" ;;
        3)
          day=1; [[ $WHEN != *[0-9] ]] || day=$((10#${WHEN: -2}))
          number day "$(t "День месяца, 1-28 (29, 30 и 31 есть не в каждом месяце)" "Day of the month, 1-28 (not every month has 29, 30 and 31)")" 28 || return 0
          printf -v WHEN '*-*-%02d' "$day" ;;
      esac
      ;&
    2) # and 1 goes on here
      if [ "$CHOICE$on" = 2 ]; then t "Расписание выключено. Сначала пункт 1." "The schedule is off. First choose 1."; return; fi
      t "Лучше всего 03:00. Не 02:xx: в ночь перевода часов этого времени нет, и копии не будет." \
        "Best is 03:00. Not 02:xx: this time does not exist in the night when the clocks change, and there would be no backup."
      ask TIME "$(t "Время по часам этого сервера" "Time on the clock of this server")"
      if [[ $TIME =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then change timer_on; else t "Нужно время вида 03:00. Ничего не изменено." "It has to be a time like 03:00. Nothing was changed."; fi ;;
    3)
      DONE=""
      mapfile -t apps < <(list_apps)
      t "Номер выключает приложение или включает его снова." "The number switches an app off, or on again."
      app_items
      choose || return 0
      name_app "${apps[NUMBERS[0] - 1]}"
      if is_off "$APP"; then NIGHT_OFF=" $NIGHT_OFF "; NIGHT_OFF=$(xargs <<< "${NIGHT_OFF/" $APP "/ }"); else NIGHT_OFF+="${NIGHT_OFF:+ }$APP"; fi
      keep
      own "$TITLE: $(if is_off "$APP"; then t выключено "switched off"; else t включено "switched on"; fi)" ;;
    4)
      if limited; then day=$COPIES; fi
      number day "$(t "Сколько последних копий каждого приложения хранить на этом сервере (1-7)" "How many newest backups of every app stay on this server (1-7)")" 7 || return 0
      COPIES=$day
      keep
      tell "Сохранено: $(kept) каждого приложения. Более старые удалятся с сервера при следующей копии. Из S3 ничего не удаляется." \
        "Saved: $(kept) of every app. Older ones are removed from the server at the next backup. Nothing is removed from S3." ;;
    *) DONE="" ;;
  esac
}

kept() { # COPIES in words
  case $COPIES in
    1) t "1 последняя копия" "1 newest backup" ;; [2-4]) t "$COPIES последних копии" "$COPIES newest backups" ;; [5-7]) t "$COPIES последних копий" "$COPIES newest backups" ;;
    *) t "число копий не задано, на сервере остаются все" "the number of backups is not set, all stay on the server" ;;
  esac
}

# ---------- node logs ----------

# Page 3 and "app-backup logs" go on where log-upload.sh, the program before, has stopped, or it where they have: the same settings, lock, timer, rotation
# and names in S3. They share nothing with the backups: if one half fails, the other goes on
node_settings() { # <page or hourly>: from here on this process knows only the settings of the logs, so it can never save them over those of the backups, or the other way round
  local lang=$MENU_LANG
  NODE=$1 ETC=/etc/log-upload TITLE=$(t "Логи ноды" "Node logs") SETTINGS=(MENU_LANG LOG_DIR S3_URL S3_REGION S3_BUCKET S3_FOLDER S3_KEY S3_SECRET AGE_KEY)
  load
  MENU_LANG=$lang
}

on_node() { is_node || [ -e /etc/log-upload/settings.conf ]; }
log_rule() { grep -lsE "^[^#]*$LOG_DIR/" /etc/logrotate.conf /etc/logrotate.d/* | head -n 1 || true; } # the file of a rule of the system that cuts the log already

logs_fit() { # sets the caller's "rule". Ends the run, and nothing has been changed, if this node must not be touched
  local job
  [ -f "$LOG_DIR/access.log" ] || die "Нет файла access.log в $LOG_DIR. Сначала проверь, видит ли контейнер ноды эту папку, и только потом включай лог в профиле панели: в обратном порядке Xray может не запуститься." \
    "There is no access.log in $LOG_DIR. First check whether the node container has this folder mounted, only then the log setting in the panel profile: in the wrong order Xray may not start."
  job=$(grep -lsE "^[^#]*rclone.*[[:space:]\"']$LOG_DIR([/[:space:]\"']|$)" /etc/crontab /etc/cron.*/* /var/spool/cron/crontabs/* | head -n 1) || true
  [ -z "$job" ] || die "Эту папку уже отправляет прежнее задание rclone: $job. Вместе с ним каждый лог лежал бы в S3 дважды. Ничего не изменено." \
    "An earlier rclone job uploads this folder already: $job. With both, every log would be stored twice. Nothing was changed."
  rule=$(log_rule)
  [ -z "$rule" ] || sed -n "\|^[^#]*$LOG_DIR/|,/}/p" "$rule" | grep -E '^[[:space:]]*copytruncate' > /dev/null || # only its own block counts
    die "Правило $rule режет этот лог без copytruncate: Xray писал бы дальше в переименованный файл, и строки терялись бы. Ничего не изменено." \
      "The rule $rule cuts this log without copytruncate: Xray would go on writing into the renamed file, and lines would be lost. Nothing was changed."
}

send_logs() { # cuts the log if nobody else does, then encrypts and uploads every finished log that S3 does not have
  local file name time size free list left="" new=0 rule tmp=${RESULT%/*}/upload.tmp
  step "смотрю, что есть на ноде" "look at the node"
  logs_fit
  [[ -n $S3_BUCKET && -n $AGE_KEY ]] || die "Отправка ещё не настроена: app-backup, пункт 3." "The upload is not set up yet: app-backup, 3."
  if [ -z "$rule" ]; then
    step "режу лог" "cut the log"
    size=$(du -cb "$LOG_DIR"/*.log | tail -n 1 | cut -f 1)
    free=$(df -B1 --output=avail "$LOG_DIR" | tail -n 1)
    ((free >= 2 * size)) || die "Мало места, чтобы разрезать лог: нужно $((2 * size >> 20)) МБ, свободно $((free >> 20)) МБ. Лог не тронут." \
      "Not enough space to cut the log: $((2 * size >> 20)) MB needed, $((free >> 20)) MB free. The log was not touched."
    printf '%s\n' "$LOG_DIR/*.log {" "    su root root" "    daily" "    maxsize 50M" "    rotate -1" "    missingok" "    notifempty" \
      "    compress" "    dateext" "    dateformat -%Y%m%d-%H%M%S" "    copytruncate" "}" > "$ETC/logrotate.conf"
    (trap '' INT HUP; logrotate -s "${RESULT%/*}/logrotate.state" "$ETC/logrotate.conf") # Ctrl-C here would leave half a copy
  fi
  step "смотрю, что уже есть в S3" "look at what S3 has"
  list=$(s3 lsf --files-only --format sp --separator ' ' "store:$(place)")
  for file in "$LOG_DIR"/*.log[-.]*; do
    if [[ $file == *.backup ]] || ! { exec 8< "$file"; } 2> /dev/null; then continue; fi # opened first: a rename cannot mix up two logs
    if [[ $file == *.gz && -e ${file%.gz} ]]; then continue; fi                         # still being compressed
    time=$(stat -c %Y - <&8)
    if [[ $file != *.gz ]] && ((EPOCHSECONDS - time < 300)); then continue; fi          # still being copied
    name=${file##*/} name=${name%%.log*}.log-$(date -u -d "@$time" +%Y%m%d-%H%M%S).gz.age # renaming and compressing do not change the time
    if [[ $'\n'$list$'\n' == *" $name"$'\n'* ]]; then # S3 has it: our own archive leaves the node after 7 days
      if [ -z "$rule" ] && [[ $file =~ \.log-[0-9]{8}-[0-9]{6}\.gz$ ]] && ((EPOCHSECONDS - time > 7 * 86400)); then rm -f -- "$file"; fi
      continue
    fi
    if [[ $file != *.gz && $file != *.log.1 ]]; then left=$file; continue; fi # an interrupted rotation, perhaps only half a log
    step "шифрую ${file##*/}" "encrypt ${file##*/}"
    if [[ $file == *.gz ]]; then cat; else gzip; fi <&8 | age -r "$AGE_KEY" > "$tmp"
    step "отправляю $name" "upload $name"
    s3 copyto --checksum "$tmp" "store:$(place)/$name"
    list+=$'\n'"$(stat -c %s "$tmp") $name" new=$((new + 1))
  done
  [ -z "$left" ] || die "Несжатый лог $left остался от прерванной ротации. Это может быть половина лога или единственная копия, не удаляй его. Остальные логи отправлены." \
    "The unpacked log $left was left by an interrupted rotation. It can be half a log or the only copy, do not delete it. All other logs are uploaded."
  read -r name size <<< "$(awk '$2 ~ /^access\.log-/ { print substr($2, 12), $1 }' <<< "$list" | sort | tail -n 1)"
  name=${name:+$(when "${name:0:4}-${name:4:2}-${name:6:2}_${name:9:2}-${name:11:2}-${name:13:2}") · $(size "$size")}
  t "новых частей $new, последняя в S3: ${name:-пока нет}" "new parts $new, newest in S3: ${name:-none yet}" > "$RESULT"
}

logs_run() { # "app-backup logs": one run, started by the timer or by page 3
  exec 9> /run/log-upload.lock # not the lock of the backups: neither waits for the other
  if ! flock -n 9; then t "Логи уже отправляются, жду конца." "The logs are being uploaded already, waiting for the end."; flock 9; fi
  node_settings hourly # only now: what was changed meanwhile counts
  RESULT=/var/lib/log-upload/result
  install -d -m 700 "$ETC" "${RESULT%/*}"
  open_run "отправка логов ноды" "upload of node logs"
  attempt send_logs
  if [ "$RC" = 0 ]; then FAILED=""; fi
  close_run
  exit "$RC"
}

sender() { # SENDER = what the timer starts: new = this program, old = another one, mixed = the file and what systemd has loaded differ, "" = nothing
  local line loaded
  line=$(sed -n 's/^ExecStart=//p' "$LOG_UNIT.service" 2> /dev/null) || true
  loaded=$(command systemctl show -p ExecStart --value log-upload.service) || true
  if [[ $line$loaded != *"$PROGRAM logs"* ]]; then SENDER=${line:+old}
  elif [[ $line == "$PROGRAM logs" && $loaded == *"argv[]=$line ;"* ]]; then SENDER=new; else SENDER=mixed; fi
}

logs_state() { # for the pages. ON = SENDER, if the timer runs. SENDS and COLOUR say it in words, SENT and MARK what the last run has seen in S3, or that it failed
  local days=("" "$LOGS"/*_node-logs.log)
  sender
  SENDS=$(t "через app-backup не настроена" "by app-backup not set up") COLOUR=$Y ON="" MARK=""
  [ -z "$SENDER" ] || SENDS=$(t выключена off)
  if systemctl is-active -q log-upload.timer; then ON=$SENDER; fi
  case $ON in new) SENDS=$(t включена on) COLOUR=$G ;;
    mixed) SENDS=$(t "включена, смена программы не закончена" "on, the change of the program is not finished") COLOUR=$R ;; ?*) SENDS=$(t "включена, через прежнюю программу log-upload" "on, by the earlier program log-upload") ;; esac
  SENT=$(sed -nE 's/^[0-9:]+  OK .* S3: //p' /dev/null "${days[@]:1}" | tail -n 1)
  if [ "$SENDER" = old ]; then SENT=$(t "видна после перевода сюда, пункт 1" "shown after the move to this program, 1")
  elif [ -n "${days[-1]}" ] && [ "$(tail -n 1 "${days[-1]}")" != OK ] && [ "$(command systemctl is-active log-upload.service)" != activating ]; then
    SENT="$(t "НЕ вышла" FAILED) $(date -r "${days[-1]}" "+%d.%m.%Y %H:%M"), $(t "пункт 7" "choose 7")" MARK=$R
  else SENT=${SENT:-$(t "app-backup ещё ничего не отправлял" "app-backup has uploaded nothing yet")}; fi
}

log_unit() { # <command>: this is what the timer starts from now on. Good only if that program is there and systemd itself names the line. The way back is the same with the other program
  [ -x "${1%% *}" ] &&
    printf '%s\n' "[Unit]" "Description=Encrypt finished logs and upload them to S3" "[Service]" "Type=oneshot" "ExecStart=$1" "Nice=19" "TimeoutStartSec=50min" > "$ETC/service.new" &&
    printf '%s\n' "[Unit]" "Description=log-upload every hour" "[Timer]" "OnCalendar=*:20" "[Install]" "WantedBy=timers.target" > "$ETC/timer.new" &&
    chmod 644 "$ETC/service.new" "$ETC/timer.new" && mv -f "$ETC/service.new" "$LOG_UNIT.service" && mv -f "$ETC/timer.new" "$LOG_UNIT.timer" &&
    systemctl daemon-reload && [[ $(systemctl show -p ExecStart --value log-upload.service) == *"argv[]=$1 ;"* ]]
}

logs_on() { # after a good run of its own. No program is moved or deleted: wherever this breaks off, the file and systemd name one that is there and works
  local days
  step "проверяю запуск через systemd" "check the start through systemd"
  if log_unit "$PROGRAM logs" && { systemctl start log-upload.service || true; } && systemctl start log-upload.service && # the first can have waited for a run under way, the second is one of its own
    days=("" "$LOGS"/*_node-logs.log) && [ "${days[-1]}" -nt "$LOG_UNIT.service" ] && [ "$(tail -n 1 "${days[-1]}")" = OK ] &&
    systemctl enable -q --now log-upload.timer && systemctl is-active -q log-upload.timer; then ticker_off; return; fi
  ticker_off "${R}✘$N"
  [ -n "$ON" ] || systemctl disable -q --now log-upload.timer || true
  if [[ $SENDER != @(old|mixed) ]] || { log_unit "$OLD_SENDER" && { [ -z "$ON" ] || systemctl enable -q --now log-upload.timer; }; }; then return 1; fi
  printf %s "$R"
  tell "Не подтверждено, что вернулась прежняя программа. Обе на месте, ни один лог не удалён. Выбери пункт 3, потом 1 ещё раз." "It is not confirmed that the earlier program is back. Both are there, no log was removed. Choose 3, then 1 again."
  printf %s "$N"
  return 1
}

logs_off() { systemctl disable -q --now log-upload.timer && ! systemctl is-active -q log-upload.timer; }

node_page() { # page 3, in a process of its own, see node_settings. It ends there
  local rule later="" SENDER SENDS COLOUR SENT MARK ON
  node_settings page
  logs_state
  [ -n "$ON" ] || later=$(t "когда отправка включена: " "while the upload is on: ")
  rule=$(log_rule) rule=${rule:+$(t "по правилу системы $rule" "by the rule of the system $rule")}
  row "$(t Файл File)" "$(if [ -f "$LOG_DIR/access.log" ]; then echo "access.log · $(t сейчас now) $(size "$(stat -c %s "$LOG_DIR/access.log")")"; else t "нет access.log в $LOG_DIR" "no access.log in $LOG_DIR"; fi)"
  row "$(t Отправка Upload)" "$SENDS$(case $ON in new) t ", каждый час" ", every hour" ;; mixed) t ": 1 или блок возврата" ": 1, or the block of the way back" ;; esac)" "$COLOUR"
  row "$(t Последняя Newest)" "$SENT" "$MARK"
  row "$(t Куда "Where to")" "$(if [ -n "$S3_BUCKET" ]; then s3_name; else t "ещё не задано, пункт 2" "not set yet, choose 2"; fi)"
  row "$(t Шифрование Encryption)" "$(if [ -n "$AGE_KEY" ]; then echo "$(t включено on), $(short_key)"; else t "ключ ещё не задан, пункт 3" "no key yet, choose 3"; fi)"
  row "$(t "S3 и ключ" "S3 and key")" "$(t "свои, отдельно от копий (пункты 4 и 6)" "its own, not those of the backups (items 4 and 6)")"
  row "$(t "Когда режется" "Cut")" "${rule:-$later$(t "раз в день или с 50 МБ" "once a day, or from 50 MB")}"
  row "$(t "Хранится на ноде" "Kept on the node")" "${rule:-$later$(t "7 дней; пока лога нет в S3, не удаляется" "7 days, and until S3 has it")}"
  disk_row
  box "$(t "Логи ноды" "Node logs")"
  menu 1 "1|$(t "Отправить сейчас" "Upload now")" "2|$(t "Куда отправлять логи (S3)" "Where to upload the logs (S3)")" "3|$(t "Ключ шифрования логов" "Encryption key of the logs")" \
    "4|$(t "Включить или выключить отправку" "Switch the upload on or off")" "" "0|$(t Назад Back)"
  case $CHOICE:$ON in
    2:*) ask_s3 || true ;;
    3:*) ask_public || true ;;
    1:* | 4:) # one run, as the timer does it. If it was good: 4, and the move from the program before, switch the timer
      if (logs_fit) && { [ -n "$S3_BUCKET" ] || ask_s3; } && { [ -n "$AGE_KEY" ] || ask_public; } && { [[ $CHOICE$SENDER != 1@(old|mixed) ]] || {
        t "Отправлю логи один раз этой программой. Если вышло, дальше каждый час это делает она, а не log-upload. S3, ключ и время те же, прежняя программа останется на диске." \
          "I will upload the logs once with this program. If that works, it does so every hour from now on, not log-upload. S3, key and time stay the same, the earlier program stays on the disk."
        agreed "Перевести?" "Move it?"; }; } &&
        "$PROGRAM" logs && [[ $CHOICE$SENDER != 1@(new|) ]]; then change logs_on "Отправка включена: каждый час, в 20 минут." "The upload is on: every hour, at minute 20."; fi ;;
    4:*) change logs_off "Отправка выключена.$([ -n "$rule" ] || echo " Лог на этой ноде теперь никто не режет, он растёт.")" \
      "The upload is off.$([ -n "$rule" ] || echo " Nothing cuts the log of this node now, it grows.")" ;;
    *) DONE="" ;;
  esac
  close_run
  [ -n "$DONE" ] || exit 11
  exit 10
}

# ---------- update and removal ----------

newer() { NEWEST=$(sed -nE 's/^VERSION=([0-9.]+)$/\1/p' "$1") && ! printf '%s\n' "$NEWEST" "$VERSION" | sort -CV; } # <file>: is the version in it newer than this one?

update() { # nothing is changed before all checks are good
  local new=$PROGRAM.new
  open_run обновление update
  if ! curl -fsSL -m 60 -o "$new" "$GITHUB"; then
    tell "Не могу проверить: GitHub не отвечает." "Cannot check: GitHub does not answer."
  elif [ "$(head -n 1 "$new")" != "#!/usr/bin/env bash" ] || [ "$(tail -n 1 "$new")" != "# end of app-backup" ] || ! ran "bash -n" bash -n "$new"; then
    tell "Файл на GitHub неполный или с ошибкой. Ничего не изменено." "The file on GitHub is cut off or broken. Nothing was changed."
  elif FAILED=""; ! newer "$new"; then tell "Новой версии нет: здесь $VERSION, на GitHub $NEWEST." "There is no new version: $VERSION here, $NEWEST on GitHub."; else
    chmod 755 "$new"
    ln -f "$PROGRAM" "$PROGRAM.old"
    mv "$new" "$PROGRAM" # a program that runs goes on with the file it began with
    tell "Обновлено: $VERSION → $NEWEST. Если новая версия не запустится, верни прежнюю этой строкой:" \
      "Updated: $VERSION → $NEWEST. If the new version does not start, bring the old one back with this line:"
    echo "mv -f $PROGRAM.old $PROGRAM"
    close_run
    exec "$PROGRAM"
  fi
  rm -f "$new"
}

remove() { # the apps and all backups stay. Nothing is deleted before the schedule stands still; the menu has the lock, so no backup is cut off
  local count bytes old=(/root/app-backup*.sh) node="" more="" SENDER
  sender
  if [ "$SENDER" = old ]; then more=$'\n'$(t "Отправка логов ноды останется, её делает другая программа." "The upload of the node logs stays, another program does it.")
  elif [ -n "$SENDER" ] || [ -e /etc/log-upload/settings.conf ]; then
    node=yes more=$'\n'$(t "Удалю и отправку логов ноды: таймер, настройки, программу log-upload. Логи останутся на ноде и в S3, но резать и отправлять их будет некому." \
      "I will also remove the upload of the node logs: timer, settings, the program log-upload. The logs stay on the node and in S3, but nothing cuts or uploads them any more.")
  fi
  read -r count bytes < <(find "$STORE" -maxdepth 1 -name '*.tar.gz.age' -printf '%s\n' | awk '{ n++; sum += $1 } END { printf "%d %.0f\n", n, sum }')
  t "Удалю с этого сервера: app-backup, расписание, настройки вместе с ключом S3, список приложений, логи скрипта.
НЕ трону: приложения, age, git, rclone, копии в S3 и в $STORE (файлов: $count, $(size "$bytes")).$more" \
    "I will remove from this server: app-backup, the schedule, the settings with the S3 key, the list of apps, the logs of the script.
I will NOT touch: the apps, age, git, rclone, the backups in S3 and in $STORE (files: $count, $(size "$bytes")).$more"
  agreed "Удалить?" "Remove?" || return 0
  if [ -n "$node" ] && exec 8> /run/log-upload.lock && ! flock -n 8; then # with the lock no upload is under way, and none begins
    t "Сейчас отправляются логи ноды. Ничего не удалено, повтори через несколько минут." "The logs of the node are being uploaded. Nothing was removed, try again in some minutes."; return
  fi
  if { [ -e "$UNIT.timer" ] && ! { timer_off && systemctl clean --what=state app-backup.timer; }; } ||
    { [ -n "$node" ] && [ -e "$LOG_UNIT.timer" ] && ! { systemctl disable -q --now log-upload.timer && systemctl stop log-upload.service; }; }; then
    exec 8>&-
    t "Расписание не удалось остановить, причина выше. Ничего не удалено, но оно могло уже выключиться. Выбери пункт 9 ещё раз." \
      "The schedule could not be stopped, see above. Nothing was removed, but it may already be off. Choose 9 again."; return
  fi
  rm -f "$UNIT.timer" "$UNIT.service" "$ALARM" ${node:+"$LOG_UNIT.timer" "$LOG_UNIT.service"}
  systemctl daemon-reload
  [ -z "$node" ] || rm -rf /etc/log-upload /var/lib/log-upload "$OLD_SENDER" # only now: nothing is left that starts one of the programs
  clean_work
  rm -rf /etc/app-backup /var/log/app-backup /var/backups/app-backup/{code%*,.result}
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

app_items() { # ["restore"]: ITEMS = the apps of the caller, and which are switched off
  local i
  ITEMS=()
  for i in "${!apps[@]}"; do
    name_app "${apps[i]}"
    if [ $# = 0 ] && is_off "$APP"; then TITLE+=" · $(t выключено "switched off")"; fi
    ITEMS[i]=$TITLE
  done
}

choose() { # [all]: shows ITEMS with numbers and sets NUMBERS, asks until they are right. Fails for 0 = back. "all": several are allowed, Enter = none is named
  local answer number wrong i question
  question=$(t "Номер: " "Number: ")
  [ $# = 0 ] || question=$(t "Номер, можно несколько через пробел (Enter = всё): " "Number, or several with spaces (Enter = all): ")
  for i in "${!ITEMS[@]}"; do printf '  %2d  %s\n' "$((i + 1))" "${ITEMS[i]}"; done
  t "   0  Назад" "   0  Back"
  while read -r ${LIMIT:+-t "$LIMIT"} -p "$question" answer || exit 0; do
    if [ $# = 1 ] && [[ $answer =~ ^[0-9]+(\ *[,\ ]\ *[0-9]+)*$ ]]; then answer=${answer//,/ }; fi # a comma only between numbers
    read -ra NUMBERS <<< "$answer"
    if [ $# = 0 ]; then NUMBERS=("$answer"); fi
    if [ "${NUMBERS[*]}" = 0 ]; then DONE=""; return 1; fi
    wrong=""
    for number in "${NUMBERS[@]}"; do [[ $number =~ ^[1-9][0-9]?$ && $number -le ${#ITEMS[@]} ]] || wrong=yes; done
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
  if list=$(LIMIT=20 s3 lsf -R --max-depth 2 --files-only --format sp --separator ' ' "store:$(place)" 2> /dev/null); then
    S3_STATE=ok
    FOUND=$(by_time <<< "$list")
  fi
  ticker_off none
}

disk_row() {
  local used total free percent colour=""
  read -r used total free percent <<< "$(df -BG --output=used,size,avail,pcent / | tail -n 1 | tr -d G%)"
  if [ "$percent" -ge 90 ]; then colour=$R; elif [ "$percent" -ge 80 ]; then colour=$Y; fi
  row "$(t "Диск сервера" "Server disk")" \
    "$(t "$used из $total ГБ ($percent%) · свободно $free ГБ" "$used of $total GB ($percent%) · $free GB free")" "$colour"
}

s3_name() { local host=${S3_URL#*://}; host=${host%/}; if [[ $host == *twcstorage.ru ]]; then host="Timeweb · $host"; else host="· $host"; fi; echo "S3 $host · $(place)"; }

page() { # always the same rows: what is on this server, what is saved, where to
  local apps app line time bytes zone=" (%Z)" names count colour limit="" mark DATE TEXT COLOUR WHEN TIME SENDER ON SENDS SENT MARK
  read_plan
  if systemctl is-active -q app-backup.timer; then # old = older than the longest time between two runs, and 2 hours
    case $WHEN in '*-*-*') limit=26 ;; [A-Z]*) limit=170 ;; *) limit=746 ;; esac
    limit=$(date -u -d "$limit hours ago" +%Y-%m-%d_%H-%M-%S)
  fi
  apps=$(list_apps)
  [ -n "$apps" ] || row "$(t Приложения Apps)" "$(t "не найдены. Новый сервер? Восстановить: пункт 2" "none found. A new server? Restore: 2")"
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
  mapfile -t names < <(not_saved)
  line=$(printf ', %s' "${names[@]:0:3}")
  if [ "${#names[@]}" -gt 3 ]; then line+=$(t " и ещё $((${#names[@]} - 3))" " and $((${#names[@]} - 3)) more"); fi
  if [ -z "$DOCKER" ]; then line=", $(t "неизвестно, Docker не отвечает" "unknown, Docker does not answer")"; elif [ "${#names[@]}" = 0 ]; then line=", $(t нет nothing)"; fi
  row "$(t "Не сохраняется" "Not saved")" "${line:2}"
  if ! on_node; then row "$(t "Логи ноды" "Node logs")" "$(t "ноды на этом сервере нет" "no node on this server")"; else
    logs_state
    if [ "$ON" = new ]; then SENDS+=" · $SENT" COLOUR=${MARK:-$COLOUR}; else SENDS+=", $(t "пункт 3" "choose 3")"; fi
    row "$(t "Логи ноды" "Node logs")" "$(t отправка upload) $SENDS" "$COLOUR"
  fi
  last_run
  line=" $(date "+(%Z)") · ${DATE:+$(t "последняя: " "last: ")}$TEXT"
  if [[ $TEXT == *:* ]]; then line=" · ${DATE:0:5} $TEXT"; fi # shorter, or it would be wider than most windows
  if [ -n "$limit" ]; then row "$(t Расписание Schedule)" "$(plan)$line" "${COLOUR:-$G}"; else row "$(t Расписание Schedule)" "$(t "выключено, пункт 5" "off, choose 5")" "$Y"; fi
  if limited; then row "$(t Хранение Copies)" "$(t "на сервере $(kept), в S3 все" "$(kept) on the server, all in S3")"; else row "$(t Хранение Copies)" "$(kept)" "$Y"; fi
  if [ -n "$AGE_KEY" ]; then row "$(t Шифрование Encryption)" "$(t включено on), $(short_key)"
  else row "$(t Шифрование Encryption)" "$(t "ключ ещё не задан, пункт 6" "no key yet, choose 6")" "$Y"; fi
  case $S3_STATE in
    ok) row "$(t Отправка Upload)" "$(s3_name)" ;;
    none) row "$(t Отправка Upload)" "$(t "S3 ещё не настроен, пункт 4" "S3 is not set up yet, choose 4")" "$Y" ;;
    *) line=$(S3_FOLDER="" s3_name); row "$(t Отправка Upload)" "S3 $(t "НЕ отвечает" "does NOT answer") ·${line#*·}, $(t "пункт 4" "choose 4")" "$R" ;;
  esac
  read -r count bytes <<< "$(awk 'NF { n++; sum += $4 } END { printf "%d %.0f\n", n, sum }' <<< "$FOUND")"
  case $count in *1[1-4]) line=копий ;; *1) line=копия ;; *[234]) line=копии ;; *) line=копий ;; esac
  row "$(t "Занято в S3" "Used in S3")" "$(if [ "$S3_STATE" = ok ]; then echo "$(size "$bytes") · $count $(t "$line" "$(if [ "$count" = 1 ]; then echo backup; else echo backups; fi)")"
    else t "неизвестно без S3" "unknown without S3"; fi)"
  disk_row
  if newer "$ETC/newest"; then row "$(t Обновление Update)" "● $(t "есть версия $NEWEST, пункт 8" "new version $NEWEST, choose 8")" "$Y"
  elif [ -n "$NEWEST" ]; then row "$(t Обновление Update)" "$(t "стоит последняя версия" "this is the newest version")"
  else row "$(t Обновление Update)" "$(t "не проверено, GitHub не ответил" "not checked, GitHub did not answer")"; fi
  echo
  box "App Backup"
}

log_page() { # the newest runs, then one of them: first what may go into a chat, then everything
  local runs i text end
  mapfile -t runs < <(find "$LOGS" -name '*.log' ! -name '*.full.log' -printf '%T@ %p\n' 2> /dev/null | sort -rn | cut -d' ' -f2 | head -n 20) # what has ended last comes first
  if [ "${#runs[@]}" = 0 ]; then t "Записей ещё нет." "There are no records yet."; return; fi
  printf '%s\n\n' "$B$(t "Логи скрипта" "Logs of the script")$N"
  ITEMS=()
  for i in "${!runs[@]}"; do
    text=${runs[i]##*/}
    text="${text:8:2}.${text:5:2}.${text:0:4} $(head -n 1 "${runs[i]}")" end=$(tail -n 1 "${runs[i]}")
    letters "$text"
    case $end in
      OK) end="${G}OK" ;;
      FAILED*) end="$R$(if [[ $text == *ние ]]; then echo "НЕ вышло"; else t "НЕ вышла" FAILED; fi): ${end#FAILED }" end=${end%: -} ;;
      *) end="$Y$(t "не до конца" "cut off")" ;;
    esac
    printf -v "ITEMS[i]" '%s%*s  %s' "$text" "$((42 - LETTERS))" "" "$end$N"
  done
  LIMIT=$IDLE choose || return 0 # nothing is at stake on this page, and a run by schedule may be waiting
  text=${runs[NUMBERS[0] - 1]}
  DONE=""
  echo
  wrap "$(cat "$text")"
  t $'\n'"Это можно прислать в чат. Полный вывод команд остаётся на сервере: в нём могут быть данные клиентов." \
    $'\n'"This may go into a chat. All that the commands have said stays on the server: it can hold data of clients."
  read -rt "$IDLE" -p "$(t "Enter = полный вывод, 0 = назад: " "Enter = all of it, 0 = back: ")" end || exit 0
  if [ "$end" = 0 ]; then return; fi
  if [ -n "$FACE" ] && command -v less > /dev/null; then
    LESS="" LESSHISTFILE=- timeout --foreground "$IDLE" less -f "${text%.log}.full.log" || [ $? != 124 ] || exit 0
  else cat "${text%.log}.full.log" || true; DONE=yes; fi
}

# ---------- start ----------

if [ "$EUID" != 0 ]; then t "Запусти от root: sudo bash $0" "Run it as root: sudo bash $0"; exit 1; fi
case ${1:-backup} in backup | night | logs) ;; *) sed -n '2,13p' "$0"; exit 2 ;; esac
load
face
if [ "${1:-}" = logs ]; then logs_run; fi # it ends there
exec 9> /run/app-backup.lock # opened only once: a second time would give the lock back
install -d -m 700 "$ETC" "$STORE"
if [ "${1:-}" = night ]; then night
elif ! flock -n 9; then
  t "app-backup уже запущен: другое окно или копия по расписанию, подожди и повтори." "app-backup is already running. Another window or a backup by schedule: wait and try again."
  exit 1
fi
clean_work # only a power cut leaves something there
rm -f /var/backups/app-backup/last-error.log # of the versions before 1.2: it was not filtered
SERVER=$(hostname -s)
SERVER=${SERVER//[^A-Za-z0-9-]/-}
find_apps
[ -e "$SOURCES" ] || echo "# Where the code of a folder comes from, for example your own fork: /folder = https://address" > "$SOURCES"
if ! command -v age > /dev/null || ! command -v rclone > /dev/null; then
  TITLE=$(t "Нужные программы" tools)
  open_run "установка программ" "installing of tools"
  attempt install_tools age unzip
  if [ "$RC" = 0 ]; then FAILED=""; fi
  close_run
  if [ "$RC" != 0 ]; then exit 1; fi
fi
if [ -n "${1:-}" ]; then
  backup "${2:-}"
  close_run
  if [ -n "$NIGHT" ]; then if [ -n "$FAILED" ]; then alarm "$FAILED"; else echo "$NIGHT|" > "$LAST_RUN"; fi; fi
  if [ -n "$FAILED" ]; then exit 1; fi
  exit 0
fi

if ! TTY=$(stty -g); then t "Меню нужен терминал. Без него: bash $0 backup" "The menu needs a terminal. Without one: bash $0 backup"; exit 1; fi
trap leave EXIT
[ -n "$(find "$ETC/newest" -mmin -1440 2> /dev/null)" ] || curl -fsSL -m 3 "$GITHUB" 2> /dev/null | grep '^VERSION=' > "$ETC/newest" || true # once a day, 3 seconds at most
look
while true; do
  page
  DONE=yes # an action has a result to read
  menu 1 "1|$(t "Сделать копию" "Back up now")|$G$B" "2|$(t Восстановить Restore)|$G$B" "" "3|$(t "Логи ноды" "Node logs")" "4|$(t "Настройка S3" "S3 settings")" \
    "5|$(t "Расписание и хранение" "Schedule and copies")" "6|$(t Настройки Settings)" "7|$(t "Логи скрипта" "Logs of the script")" "" \
    "8|$(t "Обновить скрипт" "Update this script")|$Y" "9|$(t "Удалить скрипт" "Remove this script")|$R" "" "0|$(t Выход Exit)"
  case $CHOICE in
    1) backup ;;
    2) restore ;;
    4) s3_page ;;
    3 | 5 | 8 | 9) # both timers start the program at its place, the update replaces it there, the removal takes it away there
      if [ "$CHOICE" = 3 ] && ! on_node; then
        t "Ноды на этом сервере нет: нет ни контейнера remnanode, ни /var/log/remnanode/access.log." "There is no node on this server: neither a container remnanode nor /var/log/remnanode/access.log."
      elif [ "$(readlink -f "$0")" != "$PROGRAM" ]; then t "Запущен другой файл: $0. Для этого пункта открой программу командой app-backup." "This is another file: $0. For this, open the program with the command app-backup."
      elif [ "$CHOICE" = 3 ]; then
        set +e; (set -e; node_page); RC=$?; set -e
        case $RC in 10) ;; 11) DONE="" ;; *) exit "$RC" ;; esac # 0: nobody has touched a key, see menu. 1: see save
      else case $CHOICE in 5) schedule ;; 8) update ;; *) remove ;; esac; fi ;;
    6) settings ;;
    7) log_page ;;
    0) exit 0 ;;
    *) DONE="" ;;
  esac
  close_run
  [ -z "$DONE" ] || pause
  rows=$(stty size)
  printf '\e[%dH' "${rows% *}"; printf '\n%.0s' $(seq "${rows% *}"); printf '\e[H' # pushed up, not wiped: it stays in the history of the terminal
  [ -z "$DONE" ] || look
done
# end of app-backup
