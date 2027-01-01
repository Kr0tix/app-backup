if [ -e /root/RENTED-SERVER ] && [ ! -e /etc/sys-backup ] && ! flock -n /run/app-backup.lock true; then echo "STOP: NOT WIPED, the script still runs here. Leave its menu; if its window is gone, type reboot and log in again after a minute. Then paste this block again"
elif [ -e /root/RENTED-SERVER ] && [ ! -e /etc/sys-backup ]; then E=""; D="/opt/remnawave-bedolaga-telegram-bot /opt/bedolaga-cabinet /opt/caddy /etc/app-backup /var/backups/app-backup"
  docker ps -aq | xargs -r docker rm -f -v; docker volume ls -q | xargs -r docker volume rm; docker system prune -af || E=1; rm -rf $D /root/app-backup-list.txt.* || E=1; fstrim -av; ls -A /opt
  if L=$(docker ps -aq && docker volume ls -q) && [ -z "$E$L$(ls -d $D /root/app-backup-list.txt.* 2> /dev/null)" ]; then echo "WIPED: no containers, no volumes, no folders of the copy"; else echo "STOP: NOT WIPED, or Docker does not answer. Wait a minute, then paste this block again"; fi
else echo "STOP: this is not the rented server"; fi
