( set -o pipefail; stop() { echo "STOP: $1"; exit 1; }; C="remnawave remnawave-db remnawave-redis remnawave-subscription-page"; cd /opt/remnawave 2> /dev/null || stop "no /opt/remnawave here"
F=$(find . -type f 2> /dev/null | wc -l) && H=$({ find . -printf '%p %y %m %U:%G %l\n' && find . -type f -exec sha256sum {} +; } 2> /dev/null | LC_ALL=C sort | sha256sum | cut -c1-12) || stop "not all files could be read"
I=$(docker container inspect -f '{{.Image}}' $C 2> /dev/null) && I=$(docker image inspect -f 'image {{index .RepoDigests 0}}' $I 2> /dev/null) || stop "Docker does not name the version of all four images"
S=$(docker container inspect -f '{{slice .Name 1}} {{.State.Status}}' $C 2> /dev/null) || stop "one of the four containers is missing"
echo "files $F $H"; echo "$I"; echo "$S"
if ! grep -qx 'remnawave-db running' <<< "$S"; then echo "database stopped, not asked"; exit; fi
D=$(docker exec -i remnawave-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -XAt' 2> /dev/null <<< "select (select count(*) from nodes) || ' nodes, ' || (select count(*) from users) || ' users'") && [ -n "$D" ] && echo "$D" || stop "the database does not answer" )
