( P=/usr/local/sbin/app-backup; cd /root || exit; [ -s /etc/app-backup/settings.conf ] || { echo "STOP: no settings of app-backup here, is this the right server?"; exit; }
ok() { echo "<SHA256>  $1" | sha256sum -c --status 2> /dev/null; }
if ! ok $P && ! ok app-backup.new; then read -rsp 'Paste the Raw address and press Enter (it stays invisible): ' U; echo
  [[ $U =~ ^https://[A-Za-z0-9./_?=%-]+$ ]] && printf 'url = "%s"\n' "$U" | curl -fsSL -m 60 -o app-backup.new -K - 2> /dev/null; fi
if ! ok $P && ok app-backup.new; then { [ ! -e $P ] || cp -p $P $P.old; } && install -m 755 app-backup.new $P.new && mv -f $P.new $P; fi
if ok $P; then rm -f app-backup.new; echo "SCRIPT OK"; $P
else echo "NOT LOADED, nothing was changed. Take a fresh Raw address and paste this block again. Or upload the file with SFTP as /root/app-backup.new, then paste the block again"; fi )
