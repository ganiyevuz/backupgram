# syntax=docker/dockerfile:1
ARG BASETAG=latest

# --- Build the MTProto large-file uploader (static, native cross-compile) ---
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS tgbuilder
WORKDIR /src
COPY tg-upload/go.mod tg-upload/go.sum ./
RUN go mod download
COPY tg-upload/ ./
ARG TARGETOS TARGETARCH TARGETVARIANT
RUN --mount=type=secret,id=tg_default_api,required=false \
    DEF_ID="$( [ -r /run/secrets/tg_default_api ] && sed -n '1p' /run/secrets/tg_default_api )"; \
    DEF_HASH="$( [ -r /run/secrets/tg_default_api ] && sed -n '2p' /run/secrets/tg_default_api )"; \
    GOARM="$(echo "${TARGETVARIANT}" | sed 's/^v//')" \
    GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" CGO_ENABLED=0 \
    go build -trimpath \
      -ldflags="-s -w -X main.defaultAPIID=${DEF_ID} -X main.defaultAPIHash=${DEF_HASH}" \
      -o /out/tg-upload .

# --- Build the REST API control server (static, native cross-compile) ---
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS apibuilder
WORKDIR /src
COPY rest-api/ ./
ARG TARGETOS TARGETARCH TARGETVARIANT
RUN GOARM="$(echo "${TARGETVARIANT}" | sed 's/^v//')" \
    GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" CGO_ENABLED=0 \
    go build -trimpath -ldflags="-s -w" -o /out/backupgram-api .

# --- Build the off-site uploader (static, native cross-compile) ---
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS s3builder
WORKDIR /src
COPY s3-sync/go.mod s3-sync/go.sum ./
RUN go mod download
COPY s3-sync/ ./
ARG TARGETOS TARGETARCH TARGETVARIANT
RUN GOARM="$(echo "${TARGETVARIANT}" | sed 's/^v//')" \
    GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" CGO_ENABLED=0 \
    go build -trimpath -ldflags="-s -w" -o /out/s3-sync .

FROM postgres:$BASETAG

ARG GOCRONVER=v0.0.11
# SHA-256 of the unpacked go-cron-linux-<arch>-static binaries of GOCRONVER: change them together.
ARG GOCRON_SHA256_AMD64=c515b040d2bd70328bca4c9c1b52a14317ac2474e40f4ac618a9870438cd9624
ARG GOCRON_SHA256_ARM64=769d8770db49ebd3c2557801123f83516a6f93e0db8f174aea2563d3e7df20ef
ARG TARGETOS
ARG TARGETARCH

# Fix Debian cross-build
ARG DEBIAN_FRONTEND=noninteractive
RUN set -x \
    && ln -sf /usr/bin/dpkg-split /usr/sbin/dpkg-split \
    && ln -sf /usr/bin/dpkg-deb /usr/sbin/dpkg-deb \
    && ln -sf /bin/tar /usr/sbin/tar \
    && ln -sf /bin/rm /usr/sbin/rm \
    && ln -sf /usr/bin/dpkg-split /usr/local/sbin/dpkg-split \
    && ln -sf /usr/bin/dpkg-deb /usr/local/sbin/dpkg-deb \
    && ln -sf /bin/tar /usr/local/sbin/tar \
    && ln -sf /bin/rm /usr/local/sbin/rm

# Install required dependencies and download go-cron
RUN set -x \
    && apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gnupg tini \
    && apt-get clean && rm -rf /var/lib/apt/lists/* \
    && case "${TARGETARCH}" in \
         amd64) GOCRON_SHA256="${GOCRON_SHA256_AMD64}" ;; \
         arm64) GOCRON_SHA256="${GOCRON_SHA256_ARM64}" ;; \
         *) echo "No go-cron checksum for ${TARGETARCH}" >&2; exit 1 ;; \
       esac \
    && curl --fail --retry 4 --retry-all-errors -L "https://github.com/prodrigestivill/go-cron/releases/download/${GOCRONVER}/go-cron-${TARGETOS}-${TARGETARCH}-static.gz" -o /usr/local/bin/go-cron.gz \
    && gunzip /usr/local/bin/go-cron.gz \
    && echo "${GOCRON_SHA256}  /usr/local/bin/go-cron" | sha256sum -c - \
    && chmod a+x /usr/local/bin/go-cron

# Environment Variables
ENV POSTGRES_DB="" \
    POSTGRES_DB_FILE="" \
    POSTGRES_HOST="" \
    POSTGRES_PORT=5432 \
    POSTGRES_USER="" \
    POSTGRES_USER_FILE="" \
    POSTGRES_PASSWORD="" \
    POSTGRES_PASSWORD_FILE="" \
    POSTGRES_PASSFILE_STORE="" \
    POSTGRES_EXTRA_OPTS="-Z1" \
    POSTGRES_CLUSTER="FALSE" \
    POSTGRES_DB_AUTODISCOVER="FALSE" \
    POSTGRES_DB_EXCLUDE="" \
    POSTGRES_DB_INCLUDE="" \
    REST_API_ENABLE="FALSE" \
    REST_API_PORT=8081 \
    REST_API_TOKEN="" \
    REST_API_TOKEN_FILE="" \
    METRICS_ENABLE="FALSE" \
    METRICS_TEXTFILE_DIR="" \
    BACKUPGRAM_MODE="backup" \
    S3_BUCKET="" \
    S3_ENDPOINT="https://s3.amazonaws.com" \
    S3_REGION="us-east-1" \
    S3_ACCESS_KEY_ID="" \
    S3_ACCESS_KEY_ID_FILE="" \
    S3_SECRET_ACCESS_KEY="" \
    S3_SECRET_ACCESS_KEY_FILE="" \
    S3_PREFIX="" \
    S3_FORCE_PATH_STYLE="FALSE" \
    S3_KEEP_DAYS="" \
    S3_KEEP_WEEKS="" \
    S3_KEEP_MONTHS="" \
    S3_PRUNE="TRUE" \
    S3_ALLOW_UNENCRYPTED="FALSE" \
    S3_SYNC_TIMEOUT="3600" \
    S3_SCHEDULE="*/15 * * * *" \
    SCHEDULE="@daily" \
    VALIDATE_ON_START="TRUE" \
    BACKUP_ON_START="FALSE" \
    BACKUP_DIR="/backups" \
    BACKUP_SUFFIX=".sql.gz" \
    BACKUP_LATEST_TYPE="symlink" \
    BACKUP_KEEP_DAYS=7 \
    BACKUP_KEEP_WEEKS=4 \
    BACKUP_KEEP_MONTHS=6 \
    BACKUP_KEEP_MINS=1440 \
    BACKUP_LAYOUT="period" \
    BACKUP_GID="" \
    BACKUP_MIN_BYTES=0 \
    BACKUP_RLS_GUARD="FALSE" \
    HEALTHCHECK_PORT=8080 \
    WEBHOOK_URL="" \
    WEBHOOK_ERROR_URL="" \
    WEBHOOK_PRE_BACKUP_URL="" \
    WEBHOOK_POST_BACKUP_URL="" \
    WEBHOOK_EXTRA_ARGS="" \
    TELEGRAM_BOT_TOKEN_FILE="" \
    TELEGRAM_CHAT_ID_FILE="" \
    TELEGRAM_API_ID="" \
    TELEGRAM_API_HASH="" \
    TELEGRAM_API_ID_FILE="" \
    TELEGRAM_API_HASH_FILE="" \
    TELEGRAM_BOT_TOKEN="" \
    TELEGRAM_CHAT_ID="" \
    TELEGRAM_THREAD_ID="" \
    TELEGRAM_API_URL="https://api.telegram.org" \
    TELEGRAM_UPLOAD_METHOD="smart" \
    TELEGRAM_TIMEOUT="600" \
    TELEGRAM_SPLIT_SIZE_MB="1900" \
    TELEGRAM_USE_DEFAULT_API="TRUE" \
    PROJECT_NAME="" \
    BACKUP_ENCRYPTION_KEY="" \
    BACKUP_MIN_DISK_SPACE=100 \
    TELEGRAM_NOTIFY_ON="all" \
    POSTGRES_EXCLUDE_TABLES="" \
    POSTGRES_CONNECT_TIMEOUT=30 \
    BACKUP_MAX_AGE_HOURS=48

# Vendored MTProto uploader for files >50MB (built in the tgbuilder stage)
COPY --from=tgbuilder /out/tg-upload /usr/local/bin/tg-upload
# REST API control server (built in the apibuilder stage)
COPY --from=apibuilder /out/backupgram-api /usr/local/bin/backupgram-api

# Off-site uploader (built in the s3builder stage)
COPY --from=s3builder /out/s3-sync /usr/local/bin/s3-sync

# Bake the shared default Telegram app credentials as a ROOT-ONLY file (0600),
# deliberately NOT an ENV var — so it stays out of `docker inspect` and
# `docker exec <c> env`. Still extractable from the layer (see docs/LARGE_FILES.md);
# operators are steered toward their own credentials.
RUN --mount=type=secret,id=tg_default_api,required=false \
    if [ -r /run/secrets/tg_default_api ]; then \
      install -d -m 0755 /etc/backupgram \
      && install -m 0600 /run/secrets/tg_default_api /etc/backupgram/default-telegram-api; \
    fi

# Copy scripts and hooks
COPY hooks/ /hooks/
COPY scripts/ /scripts/
RUN ln -s /scripts/backup.sh /backup.sh \
    && ln -s /scripts/restore.sh /restore.sh \
    && ln -s /scripts/list.sh /list.sh \
    && ln -s /scripts/env.sh /env.sh \
    && ln -s /scripts/init.sh /init.sh

# Register CLI commands
RUN ln -s /scripts/backup.sh /usr/local/bin/backup \
    && ln -s /scripts/restore.sh /usr/local/bin/restore \
    && ln -s /scripts/list.sh /usr/local/bin/list \
    && ln -s /scripts/status.sh /usr/local/bin/status \
    && ln -s /scripts/help.sh /usr/local/bin/help

# Declare persistent volume for backups
VOLUME /backups

# Set up entrypoint
ENTRYPOINT ["/init.sh"]

EXPOSE 8081

# Healthcheck to monitor container
HEALTHCHECK --interval=5m --timeout=3s \
  CMD /scripts/healthcheck.sh || exit 1
