# Stands in for a database: reports healthy once it has started.
FROM busybox:1.37
LABEL server-kit.test=compose-deploy
CMD ["sh", "-c", "touch /tmp/ready && exec sleep 2147483647"]
