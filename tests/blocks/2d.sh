( stop() { echo "STOP: $1"; exit 1; }; C="remnawave-db remnawave-redis remnawave remnawave-subscription-page"
[ -e /root/RENTED-SERVER ] && [ ! -e /etc/sys-backup ] && [ ! -e /opt/rw-backup-restore ] || stop "this is not the rented server"
A="$(docker network inspect -f '{{.Internal}}' remnawave-network 2> /dev/null) $(docker container inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' $C 2> /dev/null | sort | uniq -c | xargs)"
[ "$A" = "true 4 remnawave-network" ] || stop "nothing was started: the four containers are not all in the cut-off network, and only there"
for c in $C; do docker start "$c" > /dev/null 2>&1; for _ in $(seq 40); do S=$(docker container inspect -f '{{.State.Status}}{{if .State.Health}} {{.State.Health.Status}}{{end}}' "$c" 2> /dev/null); [ "$S" != "running healthy" ] || break; sleep 5; done
  echo "$c: ${S:-no answer}"; [ "$S" = "running healthy" ] || stop "$c did not become healthy"; done
V=$(docker logs remnawave-subscription-page 2>&1 | grep -ao 'Connected to Remnawave v[0-9.]*' | tail -n 1); [ -n "$V" ] || stop "the page does not say that it is connected"
D=$(docker exec -i remnawave-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -XAt' 2> /dev/null <<< "select (select count(*) from nodes) || ' nodes, ' || (select count(*) from users) || ' users'") && [ -n "$D" ] || stop "the database does not answer"
echo "$V, $D"; echo "REHEARSAL OK" )
