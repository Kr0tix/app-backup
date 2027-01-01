( . /etc/log-upload/settings.conf; export RCLONE_CONFIG_S_TYPE=s3 RCLONE_CONFIG_S_PROVIDER=Other RCLONE_CONFIG_S_ENDPOINT=$S3_URL RCLONE_CONFIG_S_REGION=$S3_REGION RCLONE_CONFIG_S_ACCESS_KEY_ID=$S3_KEY RCLONE_CONFIG_S_SECRET_ACCESS_KEY=$S3_SECRET
if L=$(rclone lsf --files-only "s:$S3_BUCKET/$S3_FOLDER"); then L=$(grep '^access' <<< "$L" | sort); echo "in S3: $(grep -c . <<< "$L") parts, the newest $(tail -n 1 <<< "$L")"; else echo "STOP: S3 gave no list, compare nothing"; fi
echo "on the node: $(ls $LOG_DIR/access.log-* 2> /dev/null | wc -l) parts, access.log $(du -h $LOG_DIR/access.log | cut -f 1)"
F=$(sed -n 's/^ExecStart=//p' /etc/systemd/system/log-upload.service); P=$(systemctl show -p ExecStart --value log-upload.service | sed 's/.*argv\[\]=\([^;]*\) ;.*/\1/')
echo "the timer starts: $P, it is $(systemctl is-active log-upload.timer), last run: $(systemctl show -p Result --value log-upload.service)"
[ "$P" = "$F" ] || echo "STOP: the change is not finished, the file names $F" )
