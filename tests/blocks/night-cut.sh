( S=app-backup.service; systemctl start --no-block $S; sleep 2; systemctl kill -s KILL $S; sleep 1
echo "CUT OFF on purpose. Open a new connection now: the red line must be there" )
