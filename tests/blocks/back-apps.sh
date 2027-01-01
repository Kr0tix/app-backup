( F=/root/app-backup.sh; T=/etc/systemd/system/app-backup
if ! sha256sum $F | grep -qE '^(4ec0f667|c708f984)'; then echo "STOP: the older script is not here, nothing was changed"
elif [ -e $T.timer ] && ! { systemctl disable -q --now app-backup.timer && systemctl stop app-backup.service; }; then echo "STOP: the schedule does not go off, nothing was removed"
else rm -f $T.timer $T.service /etc/profile.d/app-backup.sh /usr/local/sbin/app-backup; systemctl daemon-reload; echo "OLDER SCRIPT IS BACK"; bash $F; fi )
