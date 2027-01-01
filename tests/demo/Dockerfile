FROM busybox:1.37
COPY run.sh /app/run.sh
COPY www /app/www
# no name in the Compose file: Docker makes an anonymous volume, a failed restore must remove it too
VOLUME /app/cache
USER 1000:1000
CMD ["sh", "/app/run.sh"]
