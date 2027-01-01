# app-backup

One Bash script that backs up Docker apps to S3, by hand or by a schedule, and puts them back on a new server. On a Remnawave node it also uploads the logs of Xray every hour.

An app is its folders (Compose file, `.env`, own files) plus a dump of its Postgres database. Code that comes from GitHub is not stored, only its address and version. A restore puts the folders back, downloads the same versions of the images, creates the containers, loads the dump and starts the app. Every app goes through the same steps.

The menu is Russian. English: `6`, then `2`. An installer can set the language before the first start with the line `MENU_LANG=en` in `/etc/app-backup/settings.conf`.

Work in progress. The tests use made-up data only.

## What you need

- Ubuntu 24.04, x86_64, root. For the logs of a node also Ubuntu 22.04. The script installs `age` and `unzip` from Ubuntu and `rclone` 1.76.0 (with a checksum) if they are missing. A backup and a restore also need Docker with the compose plugin, which you install, and `git`, which the script installs. The menu opens without them.
- An S3 bucket, or a folder in one, and a key that may list, read and write there. It needs no right to delete.
- An `age` key pair (`age-keygen -o key.txt` on your own computer). The server gets only the public key. Keep the private key somewhere else: without it no backup can be opened.

## Install

Put the file on the server as `/usr/local/sbin/app-backup`, owner `root`, mode 755:

```text
install -m 755 app-backup.sh /usr/local/sbin/app-backup
```

From then on, the command is `app-backup`, as `root` or with `sudo`. The schedule, the update and the removal work only with the file at this place.

## The main page

The main page has the same rows and the same menu on every server, also on an empty one or on a Remnawave node; an item that has nothing to do there says why. The rows: the newest backup of every app of this server, what else runs here in Docker Compose and is not saved, the logs of the node, the schedule, how many backups stay on the server, the end of your public key, the place in S3, how much all backups there take, the disk of the server, and whether there is a newer version of the script. Times are on the clock of the server. S3 is asked at the start and after everything that can change its list. If it is silent, the menu opens anyway and says so.

| Item | What it opens |
|---|---|
| `1` Back up now | see "Back up" |
| `2` Restore | see "Restore on a new server" |
| `3` Node logs | see "Logs of a node" |
| `4` S3 settings | the address and the keys, and a test of the connection |
| `5` Schedule and copies | see "The schedule" and "Copies on the server" |
| `6` Settings | the encryption key and the language |
| `7` Logs of the script | see "Logs" |
| `8` Update, `9` Remove | see "Update and removal" |

The arrows or a number move the cursor, Enter starts what is under it. In a terminal without colours, or with fewer than 40 columns or 16 rows, the same words come as plain lines, and you type the number. `NO_COLOR=1` takes only the colours away.

A menu that nobody touches for 30 minutes ends by itself, also in the logs. While it is open, a second start is refused. A question inside a backup or a restore waits as long as you need.

## Back up

1. `app-backup`, then `4 S3 settings`, `1 Change`. Type `/` at the question for the folder if the backups shall lie directly in the bucket. The script writes a small file `app-backup-test.txt` there and reads it back. Then `6 Settings`, `1 Encryption key`: the public key. If one of the two is missing, `1 Back up now` asks for it.
2. Look at the list of apps on the page. At every start the script asks Docker which of the apps it knows are on this server (Bedolaga bot, Remnawave panel, its subscription page, Remnawave Admin, a Caddy web server) and adds new ones by itself, wherever their folder is. On a Remnawave node Caddy belongs to the node: there it is added only next to another app of the list. The list is `/etc/app-backup/apps.conf`. An app that you take out of this file stays out. If you delete the file, the script makes a new one. An app it does not know is never saved by itself: it is one more entry of yours:

   ```text
   [myapp]
   copy = /opt/myapp
   start = /opt/myapp
   db = myapp_db
   volumes = myapp_redis_data
   skip = /opt/myapp/logs
   ```

   `copy`: folders to save. `start`: folders where `docker compose` runs. `db`: the Postgres container. `volumes`: other Docker volumes to save. `skip`: folders whose contents are not saved. `ask`: see "Apps that belong together". `login`: see "Images behind a login". Only `copy` is required.
3. `1 Back up now`, then the numbers of the apps with spaces between them, or Enter for all that are not switched off (see "The schedule"). The apps keep running. Every app must say `OK`. `FAILED` means that there is no new backup of this app in S3, for example because Docker did not answer or cannot read the Compose file; the earlier ones stay. The last line names every app that was not saved. With less than 1 GB of free space on the server there is no backup, so that the databases can go on. Ctrl-C also ends the backups of the apps that would come next. Press Enter, and the page shows the time of the new backup.

Without the menu: `app-backup backup` for all apps, `app-backup backup myapp` for one, with its name from `apps.conf`. Nothing is asked. The exit code is 0 only if every app was saved and uploaded.

## Copies on the server

The newest encrypted files also stay in `/var/backups/app-backup`, 3 of every app. Another number, from 1 to 7: `5 Schedule and copies`, `4`. Older ones are removed from this folder at the next backup, never from S3. If the settings hold any other number, all stay, and the main page says so.

## The schedule

`5 Schedule and copies`, `1 How often` switches it on: every day, every week on a day you choose, or every month on a day from 1 to 28 (not every month has 29, 30 and 31), at 03:00 or at another time on the clock of the server. It is off until then, also after a restore. Do not take a time between 02:00 and 03:00: it does not exist in the night when the clocks change. A change of the day or the time never starts a backup by itself.

- All apps are saved that are not switched off, also one that was installed the day before. If one fails, the others are still saved. `3 Which apps to save` switches an app off and on again, for example one that has left the server. An app that is off can still be saved by its number at `1 Back up now`.
- If the server was off at that time, the backup is made up for after the start, as soon as the server has been up for 5 minutes.
- If the menu is open, the backup waits for up to an hour. It takes the settings of the moment when it begins.
- After a good run there is nothing to see. After a bad one, or if the backup was cut off, every login on the server shows a red line with the names of the apps, until a backup by hand or by the schedule has saved everything. The script does not try again by itself, and with a weekly or monthly schedule the next run can be far away: so make a backup by hand then. The main page shows it too, and calls an app `old` whose newest backup is older than the longest time between two runs and two hours more (26 hours, 170 hours, 746 hours).
- Nobody sends you a message. If you never log in, you never learn of it.

It is a timer of `systemd`: `systemctl list-timers app-backup.timer`, `journalctl -u app-backup`.

## Logs of a node

`3 Node logs` on a server with a container `remnanode`, or with `/var/log/remnanode/access.log`. Every hour, at minute 20, every finished log goes to S3, packed and encrypted with your public key, as `access.log-<date>-<time>.gz.age`. The time is that of its last line, in UTC.

- `4` switches this on: it asks for the S3 settings and the public key if they are missing, makes one run at once, and switches the timer on only if that was good. `4` again switches it off. `1` makes one run now. Without the menu: `app-backup logs`.
- The S3 settings and the key of the logs are their own, in `/etc/log-upload`. `4 S3 settings` and `6 Settings` of the main page belong to the backups and do not change them. Give every node a folder of its own.
- If no rule of `logrotate` on the server cuts this log, the script does it: once a day, or as soon as it has 50 MB, without a restart of Xray. A part leaves the node after 7 days, and only if S3 has it. If there is a rule, it stays as it is, and the page names its file. A rule without `copytruncate` is refused, because Xray would go on writing into the renamed file.
- Nothing is switched on while a line of cron still uploads the same folder with `rclone`: the script names its file and changes nothing. With both, every log would be stored twice.
- If a run fails, the page shows it in red, and the next hour uploads what is missing. An unpacked log that an interrupted rotation has left is never uploaded or deleted by itself, because it can be half a log or the only copy.
- If the earlier program `log-upload` does this work, the page says so. `1` then makes one run with this script, and only if that was good, it takes over the timer, with the same settings, names and times. The earlier program stays on the disk. If this change breaks off halfway, the page says so in red until it is finished; one of the two programs goes on uploading.

Open a log on your own computer: `age -d -i key.txt -o access.log.gz access.log-<date>-<time>.gz.age`.

## Logs

`7 Logs of the script` lists the newest 20 runs: backups by hand and by the schedule, restores, changes of the S3 settings, of the key and of page 5, updates. A backup by the schedule that could not even begin stands there too, with the reason. Every run has two parts, both in `/var/log/app-backup`, readable only for `root`, and never sent anywhere:

- The short part comes first. It holds only what the script itself has written: the time, the step, the name of every command with its exit code, and names of apps, containers, images, networks and folders. No output of another program, no address or name of the S3 storage, no name of the server. So it may go into a chat if you ask somebody for help.
- Enter opens the full part: every command with all that it has said. S3 keys, the private key and the values of the `.env` files are replaced by `***`, but it can hold data of your clients. It stays on the server. Leave it with `q`.

A command that says very much leaves its last 1000 lines. Of `docker compose config` there is no output at all, because it can print a line of `.env`: the log has the line with which you can look at it yourself. The log keeps the newest 100 runs and not more than 20 MB. The hourly runs of a node share one file for each day, with every run and its steps; the list shows how the last one of the day has ended. 14 days of them stay. If it cannot be written, the script says so and goes on.

## Update and removal

`8 Update this script` loads the newest version from the branch `main` of this repository. Once a day, when the menu opens, the script looks whether there is one; it never replaces itself on its own. The new file must be whole, without errors for Bash, and newer. The version before stays as `/usr/local/sbin/app-backup.old`, and the screen shows the line that brings it back.

`9 Remove this script` takes the script, its schedule, its settings with the S3 key, the list of apps and its logs off the server, after you have typed `yes`. The apps, all backups in S3 and on the server, and the programs `age`, `git` and `rclone` stay. On a node it also takes the timer of the logs, their settings and the earlier program `log-upload`; the question says so first. The logs themselves stay on the node and in S3, but nothing cuts or uploads them any more. If another program does the upload, nothing of it is touched.

## Folders and names of the backups

Every app has its own folder in the place of the settings, a folder of the bucket or the bucket itself: `<app>/<app>_<date>_<time>_<server>.tar.gz.age`, time in UTC, for example `myapp/myapp_2027-01-31_08-15-30_server-1.tar.gz.age`. The server is the host name. It only keeps two servers with the same app apart, so servers that share this place need different host names.

Five apps have a readable name on the screen and in the file: `[bot]` Bedolaga bot, `bot-bedolaga`; `[panel]` Remnawave panel, `remnawave-panel`; `[sub]` Subscription Page, `subscription-page`; `[admin]` Remnawave Admin, `remnawave-admin`; `[web]` Caddy web server, `web-caddy`. Your own apps are called as you write them in the square brackets.

Older backups lie there without a folder of their app, some with older names (`<server>-<app>-<date>-<time>.tar.gz.age`), and those of the panel and of Remnawave Admin were called `panel-remnawave` and `admin-remnawave`. They stand in the same list, are counted together and can be restored; the script does not move them. Do not rename or move files in S3: what has another kind of name, or lies in the folder of another app, is not shown. So other programs can use the same bucket. The script looks in one place only: after a change of the folder in the settings it shows the backups of the new place, and those of the old one again when you type the old folder.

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

Some vendors give their images only after a login. The app then has the line `login = <registry> <user> <file> <name of the token in it>`, for example `login = registry.example.com me /opt/myapp/.env INSTALL_TOKEN`. The script writes it by itself for Remnawave Admin. A restore logs in with the token from the backup before it downloads the images. The token is not shown and not written into the log.

If the registry refuses the token, the script says so and asks for the current one. Paste it: it stays invisible, and it replaces the old one in this file, so the app and later backups have it too. Press Enter instead, and the restore stops and cleans up.

- For Remnawave Admin the vendor must approve the IP of a new server first. Ask him before the restore.
- After a login that has worked, Docker keeps it in `/root/.docker/config.json`, also if the restore stops later. The next try and updates of the app need it.
- The command `rwa-admin` and the update button of Remnawave Admin are not in the backup. The vendor's installer puts them back.

## Versions

A restore takes exactly the images of the backup, whatever a tag such as `latest` means today. If one of them cannot be downloaded, the script stops, removes what it has created, and you can try again later. It never takes another version by itself.

Sometimes Docker cannot tell the exact version at the backup, for example when a newer image was downloaded but the app was not restarted. Then the backup says so in a line: write the version down. The restore asks for it and takes exactly the number you type. Type the full number: `3.4.11`, `17.6` for Postgres, `8.1.10-alpine` and not `8.1-alpine`, which means different versions over time.

Images that are built on the server, and images whose Compose file names a digest (`@sha256:...`), are left to Docker Compose. If two apps on one server use the same moving tag, the last restore decides what it means there.

## Restore on a new server

1. For a planned move, stop the app on the old server first (its database must keep running), make one more backup, then switch the old server off.
2. Install Docker on the new server, put the script there (see "Install"), start it and choose `2 Restore`. If Docker Hub is slow there, first put `{ "registry-mirrors": ["https://mirror.gcr.io"] }` into `/etc/docker/daemon.json` (a new file) and run `systemctl reload docker`.
3. Enter the S3 values, then type the number of the app and the number of one of its backups. The list shows the newest 20, `21` opens the older ones, up to 99. Their times have seconds, so two backups of one minute can be told apart. The apps come from S3, so an empty server shows them too. When the script asks for the private key, paste it. It asks at every restore, also in the same menu. The heading then names the backup you have chosen, with its time. Never paste the key anywhere else. It is not written to disk. Use a freshly installed server: whoever already controls it could catch the key.
4. At the end type `start`, or press Enter to leave the app stopped. Never run two copies of a bot at the same time.
5. If one app uses the Docker network of another one, see "Apps that belong together" for the order.

Every step shows its time while it runs. What a build says stands in the full part of the log.

If any folder, container, volume or network of the app is already there, the script stops and changes nothing. If a restore fails or is interrupted before the question about starting, it removes what it has created, so you can try again. After that the app stays in place, also if its start fails: find the reason, then run `docker compose up -d` in its folder. If it says that not everything could be removed, or after a power cut, reinstall the server.

If something fails: `7 Logs of the script`, the first line. See "Logs" for what may go into a chat.

Use the newest version of this script for a restore. Backups of older versions can be restored, but an older version does not know everything a newer backup contains, and it does not list the files in the folders of the apps.

## Not covered

- No messages. The script never deletes anything in S3.
- Images are not saved. They are downloaded or built again. If a registry deletes a version, a backup that needs it cannot be put back by the script; the data are still in it.
- Only Postgres. Other databases are not dumped.
- Database roles other than the one from the container's settings are not saved.
- It does not restore over an existing app, and it does not change DNS or firewalls.
- The restore shows the newest 99 backups of an app. Older ones are in S3 all the same.

## Tests

`tests/run.sh` runs in GitHub Actions on every push to the branch `dev`, with three versions of Docker, in five groups side by side: it backs up made-up apps, wipes everything and restores them, and tries wrong keys, damaged files, failed loads, interruptions, silent Git servers and registries, a registry that refuses the login, versions that are unknown or gone, wrong answers in the menu, a schedule by day, week and month whose runs go wrong, updates with damaged files, and the removal. After every test it searches the logs for the made-up secrets. `tests/interrupt.sh` presses Ctrl-C at 500 random moments of a restore with made-up programs, three times with a Bash that is stuck. `tmux` plays the terminal of the operator. `tests/node-logs.sh` runs next to it on Ubuntu 22.04 and 24.04, in three groups: a made-up node with logs of up to 300 MB, both kinds of rules, full disks, a silent S3, interruptions, and the change from the earlier program and back, cut off after every single step. `main` only moves to a commit that has passed there. Both delete data, so do not run them on your own machine.

The result, with its commit, is in the summary of the run and in its notes, and for 14 days in the artifact `result`, with the pages that the tests have seen. It names every machine and every test that has not reported (`NO RESULT`, `NOT RUN`), and then the run has failed. While repairing, a line such as `try=own B0 T1` in the commit message runs only these tests on one version of Docker, `try=all B0 T1` on all three, and `one=own` all tests on this one. `logs=all X1 X2` does the same with the tests of the node. `tests/blocks` holds the commands for putting this version on a server and for going back, and commands for trials on a second server, for example a rehearsal with a copy of the panel in a network without a way out; the tests run them too. `tests/older` holds earlier versions, whose backups this one must still restore.

Do not commit real addresses, domains, `.env` files, keys or backups.
