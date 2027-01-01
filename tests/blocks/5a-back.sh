( F=/root/app-backup.sh; [ -s $F ] || { echo "STOP: the older script is not here, nothing was changed"; exit; }
rm -f /usr/local/sbin/app-backup; echo "OLDER SCRIPT $(sha256sum $F | cut -c1-8)"; bash $F )
