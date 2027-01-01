( cd /root || exit; stop() { echo "STOP: $1"; exit 1; }; N=remnawave-network V=lic.nexuslink.ru
[ -e RENTED-SERVER ] && [ ! -e /etc/sys-backup ] && [ ! -e /opt/rw-backup-restore ] || stop "this is not the rented server"
L=$(docker ps -aq && docker volume ls -q && docker network ls -q --filter type=custom) || stop "Docker does not answer"
if [ -z "$L$(ls -d /opt/remnawave /opt/remnawave-admin /opt/remnawave-bedolaga-telegram-bot /opt/bedolaga-cabinet /opt/caddy /etc/app-backup /var/backups/app-backup 2> /dev/null)" ]; then
  docker network create --internal --subnet 172.18.0.0/16 --gateway 172.18.0.1 --label com.docker.compose.network=$N $N > /dev/null || stop "the network was not created"; fi
[ "$(docker network inspect -f '{{.Driver}} {{.Internal}} {{range .IPAM.Config}}{{.Subnet}} {{end}}{{index .Labels "com.docker.compose.network"}}' $N 2> /dev/null)" = "bridge true 172.18.0.0/16 $N" ] || stop "something is left here from before: paste block 2e, then this block again"
echo "checking that nothing can get out, up to 5 minutes"
out() { docker run --rm --network "$1" --entrypoint bash postgres:17.6 -c 'if timeout 5 bash -c "exec 3<> /dev/tcp/1.1.1.1/443" 2> /dev/null; then echo open; else echo closed; fi' 2> /dev/null; }
A="$(out bridge) $(out $N)"; [ "$A" = "open closed" ] || stop "not proven that the way out is closed ($A)"; echo "CUT OFF: the copy has no way out"
mkdir -p rehearsal; grep -qx "127.0.0.1 $V" /etc/hosts || echo "127.0.0.1 $V" >> /etc/hosts
docker image inspect rehearsal-empty > /dev/null 2>&1 || tar -c -T /dev/null | docker import -c 'CMD ["/not-the-vendor"]' - rehearsal-empty > /dev/null 2>&1
cat > rehearsal/docker << 'END'
#!/bin/sh
case "$1 $2 $3" in "login lic.nexuslink.ru "*) cat > /dev/null; echo STAND-IN ;; "pull -q lic.nexuslink.ru/"*) echo STAND-IN ;;
"tag lic.nexuslink.ru/"*) exec /usr/bin/docker tag rehearsal-empty "$3" ;; *) exec /usr/bin/docker "$@" ;; esac
END
chmod 700 rehearsal/docker; PATH=/root/rehearsal:$PATH
A="$(getent ahosts $V | cut -d' ' -f1 | sort -u | xargs) $(echo x | docker login $V -u rwa --password-stdin 2>&1) $(docker pull -q $V/x 2>&1) $(docker tag $V/x $V/x 2>&1 && docker image inspect -f '{{.Config.Cmd}}' $V/x 2>&1)"
[ "$A" = "127.0.0.1 STAND-IN STAND-IN [/not-the-vendor]" ] || stop "the vendor is not kept out ($A)"; echo "NO VENDOR: his address leads nowhere, empty images stand in for his"
ok() { echo "<SHA256>  $1" | sha256sum -c --status 2> /dev/null; }
if ! ok app-backup.sh; then read -rsp 'Paste the Raw address and press Enter (it stays invisible): ' U; echo
  [[ $U =~ ^https://[A-Za-z0-9./_?=%-]+$ ]] && printf 'url = "%s"\n' "$U" | curl -fsSL -m 60 -o app-backup.new -K - 2> /dev/null
  ok app-backup.new && mv -f app-backup.new app-backup.sh; rm -f app-backup.new; fi
if ok app-backup.sh; then echo "SCRIPT OK"; bash app-backup.sh; else echo "NOT LOADED. Take a fresh Raw address, or upload the file with SFTP, then paste this block again"; fi )
