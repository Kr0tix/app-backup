#!/bin/sh
# Fails if user 1000 cannot write its log, like a real app would
set -e
date >> /app/logs/app.log
exec httpd -f -p 8080 -h /app/www
