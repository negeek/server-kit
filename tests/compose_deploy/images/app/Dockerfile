# A tiny web server for the compose_deploy tests. HEALTHY=no leaves out /health, so its health check fails.
FROM busybox:1.37
ARG VERSION=v0
ARG HEALTHY=yes
LABEL server-kit.test=compose-deploy
RUN mkdir -p /www \
    && echo "$VERSION" > /www/version \
    && if [ "$HEALTHY" = yes ]; then echo ok > /www/health; fi
CMD ["sh", "-c", "echo \"serving $(cat /www/version)\" && exec httpd -f -p 8080 -h /www"]
