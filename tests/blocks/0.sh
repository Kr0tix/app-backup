( set -o pipefail; stop() { echo "STOP: $1"; exit 1; }; same() { if [ "$2" = "$3" ]; then echo "$1 OK"; else echo "$1 DIFFERENT"; fi; }; C="remnawave remnawave-db remnawave-redis remnawave-subscription-page"
sql() { docker exec -i remnawave-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -XAt' 2> /dev/null; }
[ -d /opt/rw-backup-restore ] && [ ! -e /root/RENTED-SERVER ] && cd /opt/remnawave 2> /dev/null || stop "this is not the panel server"
V=$(docker version -f '{{.Server.Version}}' 2> /dev/null) && W=$(docker compose version --short 2> /dev/null) || stop "Docker does not answer"
echo "docker $V compose $W free$(df -h --output=avail / | tail -n 1)"
A=$(du -sh . 2> /dev/null | cut -f1) && F=$(find . -type f 2> /dev/null | wc -l) && O=$(find . -mindepth 1 -maxdepth 1 ! -name .env ! -name docker-compose.yml ! -name subscription 2> /dev/null | wc -l) && echo "folder $A, $F files, $O things beside .env, docker-compose.yml, subscription" || stop "the folder cannot be read"
G=$(docker container inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}} {{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' $C 2> /dev/null) || stop "one of the four containers is missing"
same "containers" "$(sort <<< "$G" | uniq -c | xargs)" "3 /opt/remnawave remnawave-network 1 /opt/remnawave/subscription remnawave-network"
I=$(docker container inspect -f '{{.Image}}' $C 2> /dev/null) && I=$(docker image inspect -f 'image {{index .RepoDigests 0}}' $I 2> /dev/null) && echo "$I" || stop "Docker does not name the version of all four images"
N=$(docker network inspect -f '{{.Driver}} {{.Internal}} {{.EnableIPv6}} {{range .IPAM.Config}}{{.Subnet}} {{.Gateway}} {{end}}{{index .Labels "com.docker.compose.network"}}' remnawave-network 2> /dev/null) || stop "no network"
same "network" "$N" "bridge false false 172.18.0.0/16 172.18.0.1 remnawave-network"
T=$(sql <<< "select 'tables ' || (select count(*) from pg_tables where schemaname not in ('pg_catalog', 'information_schema')) || ', other extensions ' || (select count(*) from pg_extension where extname <> 'plpgsql')") && [ -n "$T" ] && echo "$T" || stop "the database does not answer"
D=$(docker exec remnawave-db printenv POSTGRES_DB 2> /dev/null) && U=$(docker exec remnawave printenv DATABASE_URL 2> /dev/null) && [ -n "$D" ] && [ -n "$U" ] || stop "no database name"
U=${U##*/}; same "database name" "${U%%\?*}" "$D"
E=$(cat subscription/.env 2> /dev/null) || stop "the settings of the page cannot be read"
P=$(sed -n 's/^REMNAWAVE_PANEL_URL=//p' <<< "$E" | tr -d "\"'\r"); same "address in the page" "${P%/}" "http://remnawave:3000"
K=$(sed -nE "s/^(APP_PORT|REMNAWAVE_PANEL_URL|REMNAWAVE_API_TOKEN)=[\"']?[^\"'[:space:]].*/\1/p" <<< "$E" | sort -u | wc -l); O=$(($(grep -cvE '^[[:space:]]*(#|$)' <<< "$E") - K)) # O: all other lines, also a second one of the same setting
same "page settings ($K of 3 filled, $O others)" "$K $O" "3 0"; echo "LOOK DONE" )
