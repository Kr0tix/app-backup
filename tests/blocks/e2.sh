( stop() { echo "STOP: $1"; exit 1; }; [ -d /opt/rw-backup-restore ] && [ -e /opt/remnawave/docker-compose.yml ] && [ ! -e /root/RENTED-SERVER ] || stop "this is not the panel server"
docker restart remnawave > /dev/null 2>&1 || stop "the panel could not be restarted"; echo "restarted, waiting up to 4 minutes"
for _ in $(seq 36); do sleep 5; S=$(docker container inspect -f '{{.State.Health.Status}}' remnawave 2> /dev/null); [ "$S" != healthy ] || break; done; echo "panel: ${S:-no answer}"; sleep 60
docker exec -i remnawave-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -XAt' 2> /dev/null <<< "select count(*) filter (where is_connected) || ' of ' || count(*) || ' switched-on nodes are connected' from nodes where not is_disabled" || stop "the database does not answer" )
