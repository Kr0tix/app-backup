( stop() { echo "STOP: $1"; exit 1; }; C=remnawave-admin-db; cd /opt/remnawave-admin 2> /dev/null || stop "no admin panel here"
H=$(sha256sum .env docker-compose.yml 2> /dev/null) || stop "the two files cannot be read"; sed -E 's/^(.{12})\S+ +/file \1 /' <<< "$H"
I=$(docker container ls -aq --filter label=com.docker.compose.project.working_dir=/opt/remnawave-admin 2> /dev/null) && [ -n "$I" ] || stop "no containers of the admin panel, or Docker does not answer"
docker container inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{if eq .State.StartedAt "0001-01-01T00:00:00Z"}}never started{{else}}{{.State.Status}}{{end}}' $I | sort
R=$(docker container inspect -f '{{.State.Running}}' $C 2> /dev/null); if [ "$R" = false ] && [ -e /root/RENTED-SERVER ]; then docker start $C > /dev/null 2>&1; fi
for _ in $(seq 60); do docker exec $C pg_isready -q -h 127.0.0.1 2> /dev/null && break; sleep 1; done
D=$(docker exec -i $C sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -XAt' 2> /dev/null <<< "select count(*) || ' tables, ' || sum((xpath('/row/n/text()', query_to_xml(format('select count(*) as n from %I.%I', schemaname, tablename), false, true, '')))[1]::text::bigint) || ' rows' from pg_tables where schemaname not in ('pg_catalog', 'information_schema')")
if [ "$R" = false ] && [ -e /root/RENTED-SERVER ]; then docker stop $C > /dev/null 2>&1; fi; [ -n "$D" ] || stop "the database does not answer"; echo "$D"
L=$(sed -n '/"lic.nexuslink.ru"/,/}/s/.*"auth": *"\([^"]*\)".*/\1/p' /root/.docker/config.json 2> /dev/null | base64 -d 2> /dev/null); T=$(sed -n 's/^RWA_INSTALL_TOKEN=//p' .env | tail -n 1 | tr -d "\"'\r")
if [ -z "$L" ]; then echo "vendor login: none saved here"; elif [ "$L" = "rwa:$T" ]; then echo "vendor login: same token as in .env"; else echo "vendor login: different token"; fi; echo "COMPARE DONE" )
