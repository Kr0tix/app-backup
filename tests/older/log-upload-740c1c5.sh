#!/usr/bin/env bash
# log-upload: puts the finished logs of a VPN node into S3 every hour, encrypted with your public age key.
#   bash log-upload.sh       set up: asks, installs itself with a timer, does the first run
#   log-upload               one run now, shows whether it works
#   log-upload settings      asks the questions again; log-upload en | ru: language
# It cuts the log only if no logrotate rule does; its own archives leave the node after 7 days, once S3 has them. It never changes an existing rule, deletes nothing in S3 and restarts nothing.
# Open a log on your PC: age -d -i key.txt -o access.log.gz access.log-<date>-<time>.gz.age
set -euo pipefail
umask 077 # settings, own rule and temporary files: only for root
ETC=/etc/log-upload
VAR=/var/lib/log-upload
TMP=$VAR/upload.tmp # the one encrypted file that is on its way
BIN=/usr/local/sbin/log-upload
RCLONE=rclone-v1.76.0-linux-amd64
RCLONE_SHA256=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
SETTINGS=(MENU_LANG LOG_DIR S3_URL S3_REGION S3_BUCKET S3_FOLDER S3_KEY S3_SECRET AGE_KEY)
MENU_LANG=ru LOG_DIR=/var/log/remnanode S3_URL="" S3_REGION="" S3_BUCKET="" S3_FOLDER="" S3_KEY="" S3_SECRET="" AGE_KEY="" STEP=""
t() { if [ "$MENU_LANG" = en ]; then echo "$2"; else echo "$1"; fi; } # <Russian> <English>
step() { STEP=$(t "$@"); echo "  $STEP"; }
stop() { STEP=""; t "$@"; exit 1; }
finish() { # at every end of the run that has the lock, also after Ctrl-C: no error without the step where it happened
  local rc=$?; trap '' INT HUP TERM # a second signal must not end the clean-up
  rm -f "$TMP"
  if [ "$rc" = 0 ]; then rc="0, $(t прервано interrupted)"; fi # after a signal bash keeps the code of the last command
  if [ -n "$STEP" ]; then t "ОШИБКА, шаг: $STEP, код $rc" "FAILED, step: $STEP, exit code $rc"; fi
}

s3() { # rclone with the settings in the environment, not in its arguments. Its default of 10 retries makes a dead S3 take 12 minutes
  RCLONE_LOG_LEVEL=ERROR RCLONE_LOW_LEVEL_RETRIES=3 RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other \
    RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true RCLONE_CONFIG_STORE_ENDPOINT=$S3_URL RCLONE_CONFIG_STORE_REGION=$S3_REGION \
    RCLONE_CONFIG_STORE_ACCESS_KEY_ID=$S3_KEY RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY=$S3_SECRET rclone "$@"
}

look() { # what does this node have? Sets RULE to the file of an existing rule. Stops before anything is changed
  local old
  step "состояние ноды" "state of the node"
  if [ ! -f "$LOG_DIR/access.log" ]; then
    stop "Нет файла access.log в $LOG_DIR. Ничего не изменено. Сначала проверь, подключена ли эта папка к контейнеру ноды, и только потом настройку лога в профиле панели: в обратном порядке Xray может не запуститься. Сейчас ничего не меняй, пришли эту строку." \
      "There is no access.log in $LOG_DIR. Nothing was changed. First check whether the node container has this folder mounted, only then the log setting in the panel profile: in the wrong order Xray may not start. Do not change either now, send this line."
  fi
  old=$(grep -lsE "^[^#]*rclone.*[[:space:]\"']$LOG_DIR([/[:space:]\"']|$)" /etc/crontab /etc/cron.*/* /var/spool/cron/crontabs/* | head -n 1) || true
  if [ -n "$old" ]; then
    stop "Старая отправка этой папки ещё работает: $old. Каждый лог лежал бы в S3 дважды. Ничего не изменено, пришли эту строку." \
      "The old upload of this folder is still active: $old. Every log would be stored twice. Nothing was changed, send this line."
  fi
  RULE=$(grep -lsE "^[^#]*$LOG_DIR/" /etc/logrotate.conf /etc/logrotate.d/* | head -n 1) || true
  if [ -n "$RULE" ] && ! sed -n "\|^[^#]*$LOG_DIR/|,/}/p" "$RULE" | grep -E '^[[:space:]]*copytruncate' > /dev/null; then # only its own block
    stop "Правило $RULE режет этот лог без copytruncate: Xray писал бы дальше в переименованный файл, и строки терялись бы. Ничего не изменено. Не правь правило, пришли эту строку." \
      "The rule $RULE cuts this log without copytruncate: Xray would go on writing into the renamed file and lines would be lost. Nothing was changed. Do not edit the rule, send this line."
  fi
}

ask() { # <variable> <question> [hidden]: Enter keeps the old value
  local answer old=${!1}
  if [ $# = 3 ]; then read -rsp "$2 [${old:+$(t скрыто hidden)}]: " answer; echo; else read -rp "$2 [$old]: " answer; fi
  while read -rsn 1000 -t 0.2; do :; done # the rest of a pasted key file must not become the next answer, which could be visible
  if [ -n "$answer" ]; then printf -v "$1" %s "$answer"; fi
}

save() { # a full disk must not destroy the old settings
  for name in "${SETTINGS[@]}"; do printf '%s=%q\n' "$name" "${!name}"; done > "$ETC/settings.new"
  mv "$ETC/settings.new" "$ETC/settings.conf"
}

install_tools() { # only what is missing
  step "установка age из Ubuntu и rclone с rclone.org" "install age from Ubuntu and rclone from rclone.org"
  if ! command -v age > /dev/null || ! command -v rclone > /dev/null; then
    ( # without the lock, and without needrestart, which could restart services
      umask 022
      export NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive
      apt-get update || true
      apt-get install -y --no-upgrade age unzip
    ) > /dev/null 9>&-
  fi
  if ! command -v rclone > /dev/null; then
    curl -fsSL -m 900 -o "$VAR/rclone.zip" "https://downloads.rclone.org/v1.76.0/$RCLONE.zip"
    echo "$RCLONE_SHA256  $VAR/rclone.zip" | sha256sum --quiet -c -
    unzip -q -o -j "$VAR/rclone.zip" "$RCLONE/rclone" -d "$VAR"
    install -m 755 "$VAR/rclone" /usr/local/bin/rclone
    rm "$VAR/rclone.zip" "$VAR/rclone"
  fi
}

set_up() { # asks until age and S3 accept the values. Ctrl-C ends the script and saves nothing
  t "Enter оставляет значение в скобках." "Enter keeps the value in brackets."
  ask LOG_DIR "$(t "Папка с логами Xray" "Folder with the Xray logs")"
  LOG_DIR=${LOG_DIR%/}
  look
  install -d -m 700 "$ETC" "$VAR"
  install_tools
  STEP="" # Ctrl-C at a question is no error
  while true; do
    ask S3_URL "$(t "Адрес S3 (https://...)" "S3 address (https://...)")"
    ask S3_REGION "$(t "Регион S3" "S3 region")"
    ask S3_BUCKET "$(t "Бакет S3" "S3 bucket")"
    ask S3_FOLDER "$(t "Папка этой ноды в бакете" "Folder of this node in the bucket")"
    ask S3_KEY "$(t "Ключ доступа S3 (access key)" "S3 access key")" hidden
    ask S3_SECRET "$(t "Секретный ключ S3 (secret key)" "S3 secret key")" hidden
    ask AGE_KEY "$(t "Открытый ключ age (age1...)" "Public age key (age1...)")" hidden # somebody may paste the private one
    if ! [[ $AGE_KEY =~ ^age1[a-z0-9]+$ ]] || ! age -r "$AGE_KEY" < /dev/null > /dev/null 2>&1; then
      AGE_KEY=""
      t "НЕ сохранено: это не открытый ключ age. Ещё раз, Ctrl-C = выход." "NOT saved: this is not a public age key. Once more, Ctrl-C = stop."
    elif date -u | s3 rcat "store:$S3_BUCKET/$S3_FOLDER/log-upload-test.txt" && s3 lsf "store:$S3_BUCKET/$S3_FOLDER" > /dev/null; then break
    else t "НЕ сохранено: S3 не принял тестовый файл. Проверь значения S3, Ctrl-C = выход." "NOT saved: S3 refused the test file. Check the S3 values, Ctrl-C = stop."; fi
  done
  step "сохранение и таймер" "save and switch the timer on"
  save
  printf '%s\n' "[Unit]" "Description=Encrypt finished logs and upload them to S3" "[Service]" "Type=oneshot" "ExecStart=$BIN" \
    "Nice=19" "TimeoutStartSec=50min" > /etc/systemd/system/log-upload.service
  printf '%s\n' "[Unit]" "Description=log-upload every hour" "[Timer]" "OnCalendar=*:20" "[Install]" "WantedBy=timers.target" \
    > /etc/systemd/system/log-upload.timer
  if ! [ "$0" -ef "$BIN" ]; then install -m 755 "$0" "$BIN"; fi
  systemctl daemon-reload
  systemctl enable --quiet --now log-upload.timer
  t "Сохранено, тестовый файл в S3 записан. Таймер включён: каждый час в 20 минут." "Saved, test file written to S3. Timer on: every hour at minute 20."
}

run() { # cut the log if nobody else does, then encrypt and upload every finished log that S3 does not have
  local file name time size free list newest left="" new=0
  look
  if [ -z "$RULE" ]; then
    step "ротация" "rotation"
    size=$(du -cb "$LOG_DIR"/*.log | tail -n 1 | cut -f 1)
    free=$(df -B1 --output=avail "$LOG_DIR" | tail -n 1)
    if ((free < 2 * size)); then
      stop "ОШИБКА: мало места для ротации. Нужно $((2 * size >> 20)) МБ, свободно $((free >> 20)) МБ. Лог не тронут." \
        "FAILED: not enough space for the rotation. Needed $((2 * size >> 20)) MB, free $((free >> 20)) MB. The log was not touched."
    fi
    printf '%s\n' "$LOG_DIR/*.log {" "    su root root" "    daily" "    maxsize 50M" "    rotate -1" "    missingok" "    notifempty" \
      "    compress" "    dateext" "    dateformat -%Y%m%d-%H%M%S" "    copytruncate" "}" > "$ETC/logrotate.conf"
    (trap '' INT HUP; logrotate -s "$VAR/logrotate.state" "$ETC/logrotate.conf") # Ctrl-C here would leave half a copy
  fi
  step "список файлов в S3" "list of the files in S3"
  list=$(s3 lsf --files-only "store:$S3_BUCKET/$S3_FOLDER")
  for file in "$LOG_DIR"/*.log[-.]*; do
    if [[ $file == *.backup ]] || ! { exec 8< "$file"; } 2> /dev/null; then continue; fi # opened first: a rename cannot mix up two logs
    if [[ $file == *.gz && -e ${file%.gz} ]]; then continue; fi                         # still being compressed
    time=$(stat -c %Y - <&8)
    if [[ $file != *.gz ]] && ((EPOCHSECONDS - time < 300)); then continue; fi          # still being copied
    name=${file##*/}
    name=${name%%.log*}.log-$(date -u -d "@$time" +%Y%m%d-%H%M%S).gz.age # renaming and compressing do not change the time
    if grep -qxF -- "$name" <<< "$list"; then # S3 has it: our own archive leaves the node after 7 days
      if [ -z "$RULE" ] && [[ $file =~ \.log-[0-9]{8}-[0-9]{6}\.gz$ ]] && ((EPOCHSECONDS - time > 7 * 86400)); then rm -f -- "$file"; fi
      continue
    fi
    if [[ $file != *.gz && $file != *.log.1 ]]; then left=$file; continue; fi # an interrupted rotation, perhaps only half a log
    step "шифрование ${file##*/}" "encrypt ${file##*/}"
    if [[ $file == *.gz ]]; then cat; else gzip; fi <&8 | age -r "$AGE_KEY" > "$TMP"
    step "отправка $name" "upload $name"
    s3 copyto --checksum "$TMP" "store:$S3_BUCKET/$S3_FOLDER/$name"
    list+=$'\n'$name new=$((new + 1))
  done
  if [ -n "$left" ]; then
    stop "ОШИБКА: несжатый лог $left остался от прерванной ротации. Может быть, это половина лога, а может быть, единственная копия. Не удаляй его, пришли эту строку. Остальные логи отправлены." \
      "FAILED: the unpacked log $left was left by an interrupted rotation. It can be half a log or the only copy. Do not delete it, send this line. All other logs are uploaded."
  fi
  STEP="" newest=$(grep '^access\.log-' <<< "$list" | sort | tail -n 1) || true
  t "OK: новых файлов $new, последний в S3: ${newest:-пока нет}, ротация: ${RULE:-своя}" \
    "OK: new files $new, newest in S3: ${newest:-none yet}, rotation: ${RULE:-own}"
}

# shellcheck source=/dev/null
load() { if [ -e "$ETC/settings.conf" ]; then . "$ETC/settings.conf"; fi; }
if [ "$EUID" != 0 ]; then t "Запусти от root: sudo bash $0" "Run it as root: sudo bash $0"; exit 1; fi
exec 9> /run/log-upload.lock
if ! flock -n 9; then load; t "Другой запуск ещё работает, жду." "Another run is still working, waiting."; flock 9; fi
load             # only now: the other run may have changed the settings
trap finish EXIT # only now: until here upload.tmp belongs to the other run
case ${1:-} in
  ru | en) MENU_LANG=$1; if [ "$0" -ef "$BIN" ]; then save; t "Язык: русский" "Language: English"; exit; fi ;;
  '' | settings) ;;
  *) sed -n '2,7p' "$0"; exit 2 ;;
esac
if [ "${1:-}" = settings ] || ! [ "$0" -ef "$BIN" ]; then set_up; fi
run
