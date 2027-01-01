( P=/usr/local/sbin/app-backup; U=/etc/systemd/system/app-backup; cd /root || exit
ok() { echo "6ed52045b842cd25a07825355b0d8609d82054117b245d6d490fbcd56934e8f1  $1" | sha256sum -c --status 2> /dev/null; }
if ! ok $P.old && ! ok app-backup.new; then read -rsp 'Paste the Raw address of the older version and press Enter (it stays invisible): ' A; echo
  [[ $A =~ ^https://[A-Za-z0-9./_?=%-]+$ ]] && printf 'url = "%s"\n' "$A" | curl -fsSL -m 60 -o app-backup.new -K - 2> /dev/null; fi
if ! ok $P.old && ! ok app-backup.new; then echo "NOT LOADED, nothing was changed. Take a fresh Raw address and paste this block again. Or upload the file with SFTP as /root/app-backup.new, then paste the block again"; exit; fi
if [ -e $U.timer ]; then systemctl disable -q --now app-backup.timer; systemctl stop app-backup.service; fi
rm -f /etc/profile.d/app-backup.sh $U.timer $U.service; systemctl daemon-reload
if ok $P.old; then mv -f $P.old $P; else install -m 755 app-backup.new $P.new && mv -f $P.new $P && rm app-backup.new; fi
if ok $P; then echo "OLDER SCRIPT IS BACK"; $P; else echo "STOP: the older script is not in its place"; fi )
