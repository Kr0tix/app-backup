# app-backup

One Bash script that backs up Docker apps to S3 and puts them back on a new server.

An app is its folders (Compose file, `.env`, own files) plus a dump of its Postgres database. Code that comes from GitHub is not stored, only its address and version. A restore puts the folders back, downloads the same versions of the images, creates the containers, loads the dump and starts the app. Every app goes through the same steps.

The menu is Russian. English: `3`, then `2`. An installer can set the language before the first start with the line `MENU_LANG=en` in `/etc/app-backup/settings.conf`.

Work in progress. The tests use made-up data only.

## What you need

- Ubuntu 24.04, x86_64, root, Docker with the compose plugin. The script installs `age`, `git` and `unzip` from Ubuntu and `rclone` 1.76.0 (with a checksum) if they are missing.
- An S3 folder and a key for it.
- An `age` key pair (`age-keygen -o key.txt` on your own computer). The server gets only the public key. Keep the private key somewhere else: without it no backup can be opened.

## Back up

1. `sudo bash app-backup.sh`, then `3 Settings`, `1 S3 and public key`. The script writes a small file `app-backup-test.txt` into the S3 folder and reads it back.
2. Look at the list of apps on the page. At every start the script asks Docker which of the apps it knows are on this server (Bedolaga bot, Remnawave panel, its subscription page, Remnawave Admin Pro, a Caddy web server) and adds new ones by itself, wherever their folder is. The list is `/etc/app-backup/apps.conf`. An app that you take out of this file stays out. If you delete the file, the script makes a new one. An app it does not know is never saved by itself: it is one more entry of yours:

   ```text
   [myapp]
   copy = /opt/myapp
   start = /opt/myapp
   db = myapp_db
   volumes = myapp_redis_data
   skip = /opt/myapp/logs
   ```

   `copy`: folders to save. `start`: folders where `docker compose` runs. `db`: the Postgres container. `volumes`: other Docker volumes to save. `skip`: folders whose contents are not saved. `ask`: see "Apps that belong together". `login`: see "Images behind a login". Only `copy` is required.
3. `1 Back up now`, then the numbers of the apps with spaces between them, or Enter for all. The apps keep running. Every app must say `OK`. `FAILED` means that there is no new backup of this app in S3, for example because Docker did not answer or cannot read the Compose file; the earlier ones stay. The last line names every app that was not saved. Press Enter, and the page above the menu shows the newest backup of every app of this server in S3.

Without the menu: `sudo bash app-backup.sh backup` for all apps, `sudo bash app-backup.sh backup myapp` for one, with its name from `apps.conf`. Nothing is asked. The exit code is 0 only if every app was saved and uploaded. The last 3 encrypted files per app also stay in `/var/backups/app-backup`.

## Folders and names of the backups

Every app has its own folder in the S3 folder of the settings: `<app>/<app>_<date>_<time>_<server>.tar.gz.age`, time in UTC, for example `myapp/myapp_2027-01-31_08-15-30_server-1.tar.gz.age`. The server is the host name. It only keeps two servers with the same app apart, so servers that share an S3 folder need different host names.

Five apps have a readable name on the screen and in the file: `[bot]` Bedolaga bot, `bot-bedolaga`; `[panel]` Remnawave panel, `panel-remnawave`; `[sub]` Subscription page, `subscription-page`; `[admin]` Remnawave Admin Pro, `admin-remnawave`; `[web]` Caddy web server, `web-caddy`. Your own apps are called as you write them in the square brackets.

Older backups lie directly in the S3 folder, some with older names (`<server>-<app>-<date>-<time>.tar.gz.age`). They stand in the same list and can be restored; the script does not move them. Do not rename or move files in S3: what has another kind of name, or lies in the folder of another app, is not shown.

## Folders that come from Git

If a folder of `copy` is a Git checkout, the script downloads its version (the commit) once, without any login, keeps it in `/var/backups/app-backup`, and compares the folder with it at every backup:

- Files that are identical are left out of the backup. Everything else is stored: changed and added files, ignored folders such as uploads, other owners and rights. `.env` and the Compose files are always stored.
- It is downloaded again only if the version or the address has changed, or if the kept copy is damaged or gone. You can delete it at any time. It never gets into a backup.
- At every backup the script still asks the Git server whether it has this version, without downloading any code, because a restore will need it from there.
- A restore downloads the same version first, before it changes anything, and puts the stored files over it. `git pull` works afterwards.
- If the version cannot be downloaded or is not there any more, the script says so and stores the whole folder. That is not an error. It happens with a commit that was never pushed, a private repository, an address that needs an SSH key or contains a login or a token, submodules, or when the Git server does not answer (a download may take 10 minutes at most).

The addresses are in `/etc/app-backup/sources.conf`, one line per folder. The script adds an address that has worked. Your own line always wins, for example your fork:

```text
/opt/myapp = https://github.com/me/myapp
```

A restore needs this address to answer and to still have the version. For code of others, make a fork and keep it up to date. Not kept: local Git history, other branches, `git stash`, local ignore rules. In `skip` folders only code files that nobody has changed come back.

## Apps that belong together

Example: the subscription page of Remnawave lies in the folder of the panel and uses its Docker network, but it is an app of its own.

- A folder of another app inside your folder is not saved with yours. Each app has its own backup and can be restored alone.
- An app that can also live on a server without the other one gets the line `ask = <file> <name of the setting>`, for example `ask = /opt/remnawave/subscription/.env REMNAWAVE_PANEL_URL`. Then its backup also holds the network it shares, and a restore creates this network if it is missing. If the other app is not on the server, the script asks for its address: Enter if it will come to the same server, otherwise `https://...`. Check the address letter by letter, the app will send its access token there.
- All other apps need the one whose network they use first: a bot before its web server. The web server must not come first, because Docker would create the missing folders of the bot, and its restore would find them.
- If networks have fixed addresses, restore those apps before others, so that Docker does not give the addresses away.

What the script does not do for a page on its own server: let the server through the allow-list of the panel, a web server with a certificate in front of the page (it must pass on `X-Forwarded-For` and `X-Forwarded-Proto`, Caddy does), and DNS.

## Images behind a login

Some vendors give their images only after a login. The app then has the line `login = <registry> <user> <file> <name of the token in it>`, for example `login = registry.example.com me /opt/myapp/.env INSTALL_TOKEN`. The script writes it by itself for Remnawave Admin Pro. A restore logs in with the token from the backup before it downloads the images. The token is not shown and not written into the error file.

If the registry refuses the token, the script says so and asks for the current one. Paste it: it stays invisible, and it replaces the old one in this file, so the app and later backups have it too. Press Enter instead, and the restore stops and cleans up.

- For Remnawave Admin Pro the vendor must approve the IP of a new server first. Ask him before the restore.
- After a login that has worked, Docker keeps it in `/root/.docker/config.json`, also if the restore stops later. The next try and updates of the app need it.
- The command `rwa-admin` and the update button of Remnawave Admin Pro are not in the backup. The vendor's installer puts them back.

## Versions

A restore takes exactly the images of the backup, whatever a tag such as `latest` means today. If one of them cannot be downloaded, the script stops, removes what it has created, and you can try again later. It never takes another version by itself.

Sometimes Docker cannot tell the exact version at the backup, for example when a newer image was downloaded but the app was not restarted. Then the backup says so in a line: write the version down. The restore asks for it and takes exactly the number you type. Type the full number: `3.4.11`, `17.6` for Postgres, `8.1.10-alpine` and not `8.1-alpine`, which means different versions over time.

Images that are built on the server, and images whose Compose file names a digest (`@sha256:...`), are left to Docker Compose. If two apps on one server use the same moving tag, the last restore decides what it means there.

## Restore on a new server

1. For a planned move, stop the app on the old server first (its database must keep running), make one more backup, then switch the old server off.
2. Install Docker on the new server, copy the script there, start it and choose `2 Restore`. If Docker Hub is slow there, first put `{ "registry-mirrors": ["https://mirror.gcr.io"] }` into `/etc/docker/daemon.json` (a new file) and run `systemctl reload docker`.
3. Enter the S3 values and type the number of a backup. When the script asks for the private key, paste it. It asks at every restore, also in the same menu. The heading then names the backup you have chosen, with its time. Never paste the key anywhere else. It is not written to disk. Use a freshly installed server: whoever already controls it could catch the key.
4. At the end type `start`, or press Enter to leave the app stopped. Never run two copies of a bot at the same time.
5. If one app uses the Docker network of another one, see "Apps that belong together" for the order.

A long step shows its minutes, the build also its last line.

If any folder, container, volume or network of the app is already there, the script stops and changes nothing. If a restore fails or is interrupted before the question about starting, it removes what it has created, so you can try again. After that the app stays in place, also if its start fails: find the reason, then run `docker compose up -d` in its folder. If it says that not everything could be removed, or after a power cut, reinstall the server.

`/var/backups/app-backup/last-error.log` holds the full error texts. It can contain data from your database, so do not send it to anyone.

Use the newest version of this script for a restore. Backups of older versions can be restored, but an older version does not know everything a newer backup contains, and it does not list the files in the folders of the apps.

## Not covered

- No schedule yet, no messages, no deletion of old files in S3 (let a rule of your S3 storage do that).
- Images are not saved. They are downloaded or built again. If a registry deletes a version, a backup that needs it cannot be put back by the script; the data are still in it.
- Only Postgres. Other databases are not dumped.
- Database roles other than the one from the container's settings are not saved.
- It does not restore over an existing app, and it does not change DNS or firewalls.
- The Restore menu shows the newest 30 backups.

## Tests

`tests/run.sh` has run in GitHub Actions for this version, with three versions of Docker: it backs up made-up apps, wipes everything and restores them, and tries wrong keys, damaged files, failed loads, interruptions, silent Git servers and registries, a registry that refuses the login, versions that are unknown or gone, and wrong answers in the menu. It deletes Docker data, so do not run it on your own machine.

The next version and the workflow that tests it are on the branch `dev`. `tests/blocks` holds commands for trials on a second server, for example a rehearsal with a copy of the panel in a network without a way out; the tests run them too.

Do not commit real addresses, domains, `.env` files, keys or backups.
