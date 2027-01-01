( cd /root || exit; [ -d /opt/rw-backup-restore ] && [ -e /opt/remnawave/docker-compose.yml ] && [ ! -e RENTED-SERVER ] || { echo "STOP: this is not the panel server"; exit; }
ok() { echo "<SHA256>  $1" | sha256sum -c --status 2> /dev/null; }
if ! ok app-backup.sh; then read -rsp 'Paste the Raw address and press Enter (it stays invisible): ' U; echo
  [[ $U =~ ^https://[A-Za-z0-9./_?=%-]+$ ]] && printf 'url = "%s"\n' "$U" | curl -fsSL -m 60 -o app-backup.new -K - 2> /dev/null
  ok app-backup.new && { [ ! -e app-backup.sh ] || cp -p app-backup.sh app-backup-old.sh; } && mv -f app-backup.new app-backup.sh; rm -f app-backup.new; fi
if ok app-backup.sh; then echo "SCRIPT OK"; bash app-backup.sh; else echo "NOT LOADED, the script was not changed. Take a fresh Raw address, or upload the file with SFTP, then paste this block again"; fi )
