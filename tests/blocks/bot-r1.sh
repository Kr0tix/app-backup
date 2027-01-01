if [ ! -e /etc/sys-backup ]; then echo "STOP: this is not bot-1"; elif ! echo "e177a0c1b9454a19a6c4ee60533cf407a833d70b8f8a1126fa05a0f6cff51479  /root/app-backup-old.sh" | sha256sum -c --status 2> /dev/null; then echo "NO COPY OF THE 2a SCRIPT HERE, nothing was changed"
else mv /root/app-backup-old.sh /root/app-backup.sh && echo "OLD SCRIPT IS BACK"; fi
