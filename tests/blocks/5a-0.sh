( S=/etc/app-backup; echo "shell of root: $(getent passwd root | cut -d: -f7), bash $BASH_VERSION"
echo "profile.d in /etc/profile: $(grep -c 'profile\.d' /etc/profile) lines"; echo "clock: $(date '+%d.%m.%Y %H:%M %Z')"
sha256sum /root/app-backup*.sh /usr/local/sbin/app-backup* 2> /dev/null | cut -c1-8,65-
echo "apps in the list: $(grep -o '^\[[a-z0-9_]*\]' $S/apps.conf | xargs)"
echo "folder in the settings: $(if grep -q '^S3_FOLDER=[A-Za-z0-9]' $S/settings.conf; then echo yes; else echo none; fi)"
echo "projects in Docker: $(docker ps -a --format '{{.Label "com.docker.compose.project"}}' | sort -u | xargs)"
echo "tools: $(for T in git age rclone; do command -v $T; done | xargs), compose $(docker compose version --short)"
df -h / | tail -n 1; if [ ! -e /run/app-backup.lock ] || flock -n /run/app-backup.lock true; then echo "LOOK DONE"; else echo "LOOK DONE, but the script is still open in another window: leave its menu"; fi )
