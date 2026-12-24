# Scenario runner for tests/run-local.sh: the client tools CI installs, on Debian.
ARG PG_MAJOR=18
FROM golang:1.27-alpine AS s3sync
WORKDIR /src
COPY s3-sync/go.mod s3-sync/go.sum ./
RUN go mod download
COPY s3-sync/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/s3-sync .

FROM golang:1.27-alpine AS api
WORKDIR /src
COPY rest-api/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/backupgram-api .

FROM postgres:${PG_MAJOR}
ARG TARGETARCH
ARG PROMETHEUS_VERSION=3.5.0
# From the release's sha256sums.txt: change them with the version.
ARG PROMETHEUS_SHA256_AMD64=e811827af26d822afb09a4f28314f61b618b12cff5369835a67f674d8b46f39a
ARG PROMETHEUS_SHA256_ARM64=173389cc42bf09c4e6e54cb53fa07a5a835d7c261e14775d2183181d6e385d1c
ARG GOCRONVER=v0.0.11
# SHA-256 of the unpacked go-cron-linux-<arch>-static binaries of GOCRONVER: change them together.
ARG GOCRON_SHA256_AMD64=c515b040d2bd70328bca4c9c1b52a14317ac2474e40f4ac618a9870438cd9624
ARG GOCRON_SHA256_ARM64=769d8770db49ebd3c2557801123f83516a6f93e0db8f174aea2563d3e7df20ef
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl gnupg faketime jq util-linux tini \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL -o /tmp/prometheus.tar.gz "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/prometheus-${PROMETHEUS_VERSION}.linux-${TARGETARCH}.tar.gz" \
    && case "${TARGETARCH}" in amd64) sum="${PROMETHEUS_SHA256_AMD64}" ;; *) sum="${PROMETHEUS_SHA256_ARM64}" ;; esac \
    && echo "${sum}  /tmp/prometheus.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/prometheus.tar.gz -C /usr/local/bin --strip-components=1 "prometheus-${PROMETHEUS_VERSION}.linux-${TARGETARCH}/promtool" \
    && rm /tmp/prometheus.tar.gz \
    && curl -fsSL "https://github.com/prodrigestivill/go-cron/releases/download/${GOCRONVER}/go-cron-linux-${TARGETARCH}-static.gz" \
       | gunzip > /usr/local/bin/go-cron \
    && case "${TARGETARCH}" in amd64) sum="${GOCRON_SHA256_AMD64}" ;; *) sum="${GOCRON_SHA256_ARM64}" ;; esac \
    && echo "${sum}  /usr/local/bin/go-cron" | sha256sum -c - \
    && chmod a+x /usr/local/bin/go-cron
COPY --from=s3sync /out/s3-sync /usr/local/bin/s3-sync
COPY --from=api /out/backupgram-api /usr/local/bin/backupgram-api
WORKDIR /work
ENTRYPOINT []
CMD ["sleep", "infinity"]
