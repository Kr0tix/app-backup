( P=/usr/local/sbin/app-backup; N=$P.new
[ -s $N ] || curl -fsSL -m 60 -o $N https://raw.githubusercontent.com/SlopMole/app-backup/dev/app-backup.sh
if echo "2e56f4538851a2bab39d38e3959999e4a17a18491befe3a4bd9df76be7fd8edb  $N" | sha256sum -c --status 2> /dev/null; then chmod 755 $N; [ ! -e $P ] || cp -p $P $P.old; mv -f $N $P && echo "SCRIPT OK" && $P
else rm -f $N; echo "NOT LOADED, nothing was changed. Wait 5 minutes and paste this block again"; fi )
