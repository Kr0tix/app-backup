( B=/usr/local/sbin/log-upload; S=log-upload.service
[ -x $B ] && sed -i "s|^ExecStart=.*|ExecStart=$B|" /etc/systemd/system/$S && systemctl daemon-reload &&
systemctl show -p ExecStart $S | grep -qF "path=$B ;" && { systemctl start $S; systemctl start $S; } &&
systemctl enable -q --now log-upload.timer && systemctl is-active -q log-upload.timer &&
echo "BACK: the old program sends the logs" || echo "STOP: nothing was removed. Paste this" )
