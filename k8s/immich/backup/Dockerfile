FROM registry.k8s.io/kubectl:v1.36.2 AS kubectl

FROM alpine:3.23

RUN apk add --no-cache \
    bash \
    restic \
    ca-certificates \
    findutils \
    coreutils \
    gzip \
    jq

COPY --from=kubectl /bin/kubectl /usr/local/bin/kubectl

USER 1000:1000

ENTRYPOINT ["/bin/bash", "/scripts/backup.sh"]
