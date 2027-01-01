( P=/usr/local/sbin/app-backup; N=$P.new
[ -s $N ] || curl -fsSL -m 60 -o $N https://raw.githubusercontent.com/SlopMole/app-backup/dev/app-backup.sh
if echo "9918db130c75e783a87101b7175425558df3d4a4e36a2f4c4e0020450bd047cc  $N" | sha256sum -c --status 2> /dev/null; then chmod 755 $N; [ ! -e $P ] || cp -p $P $P.old; mv -f $N $P && echo "SCRIPT OK" && $P
else rm -f $N; echo "NOT LOADED, nothing was changed. Wait 5 minutes and paste this block again"; fi )
