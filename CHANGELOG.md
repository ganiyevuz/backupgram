# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Image tags track the bundled PostgreSQL major version (15–18); project releases
are tagged separately using CalVer (`YYYY.M.PATCH`).

## [Unreleased]

### Changed
- `restore --from-telegram` downloads about four times faster (200 MB in 14 seconds instead
  of 56 on a test server): it uses Telegram's file servers, which do not have the download
  limit of the regular connection. It also shows its progress.
- One upload or download may take longer than an hour: the limit now grows with the size of
  the file, to about two hours for 2000 MB.

### Fixed
- A download from Telegram that loses its connection carries on with the missing parts
  instead of failing, as uploads already did, and a file that arrives incomplete is an error.

### Security
- The image build checks the downloaded `go-cron` against a fixed SHA-256, and stops when it
  differs. The Debian images now carry the static build, as the Alpine ones do: the same
  program, and one that can be rebuilt byte for byte from its source.
- The workflow step that holds the Docker Hub token runs its third-party image by digest, and
  every GitHub Action is pinned to a commit; Dependabot proposes the updates.

## [2026.12.3] - 2026-12-24

### Fixed
- One dump too large to upload within `S3_SYNC_TIMEOUT` no longer keeps the other databases'
  newest dumps from reaching the bucket: every sync tried it before the databases that sort
  after it, and ran out of time. The newest dump of each database now goes up first, the
  smallest of them first.
- Uploads that run out of time no longer keep the bucket from being pruned, nor the
  per-database `backupgram_offsite_*` metrics from being written: the last 5% of
  `S3_SYNC_TIMEOUT` (from 10 seconds to 5 minutes) is kept for them.

## [2026.12.2] - 2026-12-24

### Security
- Backups, restores and health checks no longer run a file from the backup folder. The
  settings saved through the REST API (`.api-overrides.env`) were executed as a shell script,
  even with the REST API off, so write access to the folder meant running commands in the
  container. They are now read as data from `.api-overrides.json`.

### Changed
- Settings saved through the REST API apply only while `REST_API_ENABLE=TRUE`. If you saved
  some and then turned the API off, move them to the container's environment before you
  update; until then each run logs that they are ignored.
- A saved REST API setting that the API would refuse now is ignored, with a warning in every
  run, instead of staying in force: the container's own setting is used. This can concern a
  `POSTGRES_EXTRA_OPTS` saved before 2026.12.0; `GET /config` shows the value in use.

## [2026.12.1] - 2026-12-24

### Fixed
- Databases with a space in their name: auto-discovery split `my shop` into `my` and
  `shop`, so it was not backed up. `POSTGRES_DB`, `POSTGRES_DB_INCLUDE` and
  `POSTGRES_DB_EXCLUDE` now take such a name too, and the metrics report it. A
  space-separated list still works; when `my shop` and `my` both exist, the entry
  `my shop` stands for both, with a warning.
- Auto-discovery no longer skips a database with `|` in its name.
- The `❌ Failed:` line was cut short when a failed database had a quote in its name.

## [2026.12.0] - 2026-12-24

### Added
- Backups over one MTProto upload (2000 MB) are sent to Telegram in parts of
  `TELEGRAM_SPLIT_SIZE_MB` (default `1900`; `0` keeps such a backup local, as before)
  instead of being kept only on disk. Parts are cut one at a time (the extra disk is one
  part), each carries its own restore id, and each chat then gets one message listing
  them. `restore --from-telegram` takes several ids (`4521,4522`), checks they are all
  the parts of one backup and joins them before restoring. `tg-upload --print-ids`
  prints `<chat> <message id>` for every chat that received the file.
- `TELEGRAM_TIMEOUT` (default `600`): the seconds one Telegram Bot API request may
  take. A `sendDocument` that runs out of time logs `timed out after <n> s` and the
  backup stays saved locally.

### Changed
- The Go binaries are built with Go 1.27 and the latest libraries: `gotd/td` 0.180.0
  (from 0.134.0) in `tg-upload` and `minio-go` 7.4.1 in `s3-sync`, with their indirect
  dependencies. This clears every advisory OSV listed for the previous versions.

### Security
- Database names are always passed to `pg_dump`, `psql` and `pg_restore` as names, never
  as connection strings: with `POSTGRES_DB_AUTODISCOVER=TRUE`, or in a restore whose target
  comes from the file name, a specially named database could redirect the connection, and
  the backup login's password with it. A database whose name contains `/` now fails (the
  others still run) instead of being written outside its folder.
- `BACKUP_RLS_GUARD` runs its checks with `search_path = pg_catalog`, so functions defined
  in the backed-up database can never stand in for the built-in ones.
- **Behaviour change:** dumps are readable by their owner only (`0600`, new folders
  `0700`) unless `BACKUP_GID` is set; they were world-readable. Set `BACKUP_GID` if another
  user on the host reads them. Files already on disk keep their mode.
- **Behaviour change:** a run with `BACKUP_ENCRYPTION_KEY` and directory format (`-Fd`)
  exits `1` instead of writing, and sending, the dump in clear text.
- **Behaviour change:** with `BACKUP_ENCRYPTION_KEY` set, `restore --from-telegram` and
  `restore --from-s3` refuse a dump that is not encrypted, and any restore refuses a
  `.gpg` file that gpg reads without decrypting it. Clear the key for the one command to
  restore an older, unencrypted dump.
- `restore` keeps its temporary files in private folders with fixed names. A downloaded
  file name with spaces or wildcards could make its cleanup delete unrelated files.
- **Behaviour change:** `restore --from-telegram` accepts only a file that the configured
  bot sent, not one that another member of the chat posted. `--any-sender` accepts any:
  use it for backups sent by an earlier bot. Channel posts, which name no author, are
  accepted with a warning.
- `examples/docker-compose.large-files-server.yml` published the Bot API server on every
  network interface; it now binds to `127.0.0.1`. Change your copy if you used it.
- **Behaviour change:** `PATCH /config` no longer accepts `TELEGRAM_API_URL` and
  `WEBHOOK_EXTRA_ARGS` (`403`): with the first, an API caller could have the write-only bot
  token sent to another server; with the second, pass any `curl` option. Set them in the
  container's environment. Overrides already saved for them are removed at startup.
- **Behaviour change:** `PATCH /config` checks `TELEGRAM_CHAT_ID`, `TELEGRAM_THREAD_ID`,
  `POSTGRES_DB` and `POSTGRES_EXTRA_OPTS` (`400`), which took any text: only known, safe
  `pg_dump` options are accepted, and no connection or file options. Values in the
  container's environment are not restricted. Saved overrides that would be refused now
  stay in force, with a warning at startup. See [docs/REST_API.md](docs/REST_API.md).
- The webhook hook logs the setting's name (`WEBHOOK_URL`, …) instead of the URL, which
  often holds a secret and also reached the REST API's job output.
- The REST API / metrics server gives a client 10 s to send the request headers, 30 s for
  the whole request, and closes an idle connection after 2 minutes. Downloads have no limit.

### Fixed
- `restore` took every file with `cluster` in its name for a `pg_dumpall` dump and restored
  it into `postgres`; only `cluster-<date|latest>…` names are now.
- Dumps of a database with `-latest` in its name were never removed by retention, and were
  missing from the metrics and from `list --cleanup-preview`.
- Directory dumps (`-Fd`) lost some options: a leading `-n`, the word after a separate
  `-Z`, quotes, and any `-Z<digits>` inside a name.
- The MTProto size limit is 2000 MiB (4000 parts of 512 KiB), not 2 GiB: a backup
  between the two was sent and refused by Telegram; it now goes in parts.
- Large backups sent through `tg-upload` (MTProto, files over 50 MB) could be reported
  as sent while nothing reached the chat: when the connection to Telegram ended
  mid-upload, `tg-upload` exited `0` without sending (gotd's `client.Run` returns no
  error for a connection that closes on its own), so the run logged `✅ Backup sent to
  Telegram (MTProto)` and only the summary message arrived. Seen with 1.2–1.3 GB dumps
  that stopped at 70–80 %. `tg-upload` now treats a connection that ends before the
  file is sent as a failure, reconnects (up to 6 connections) and resumes a large file
  from the parts Telegram already confirmed instead of starting over, and retries a
  single part that fails on a network error or a Telegram server error (up to 8 tries,
  1–30 s apart) instead of abandoning the whole file.
- `tg-upload`'s reconnects no longer log the bot in again: the session is kept in memory
  for the whole run and shared by every connection, so a resumed upload does not hit
  Telegram's limit on bot logins (`FLOOD_WAIT` on the login, seen after several uploads
  in a row). A `FLOOD_WAIT` on the first login of up to 20 minutes is now waited out
  instead of failing at once.
- With a self-hosted Bot API server, raise `TELEGRAM_TIMEOUT` (for example to `3600`)
  for large files: the server answers only after its own upload, and the default 600 s
  can cut off a 2 GB file. The large-files example sets it.
- The bot token no longer appears in `curl`'s command line (`ps`, `docker top`) while
  a backup is sent: the Bot API calls pass the URL on standard input.
- The Bot API calls had no time limit, so a stalled Telegram could hold a backup run
  (and its lock) for a long time. They now have a 30 s connect limit and
  `TELEGRAM_TIMEOUT`.

## [2026.10.0] - 2026-10-01

### Breaking
- `backup` exits **75** when another run holds the lock, and **1** when any database
  failed (the others still run). Both used to exit 0. REST API backup jobs now report
  these runs as failed.
- Failure lines (each failed database's `❌ …` line and the `❌ Failed: <dbs>` summary)
  go to stderr, so `backup > log` no longer captures them: use `2>&1`.
- Retention covers every file in each folder, not only the databases in the run: a
  dropped or renamed database's copies now age out (they used to stay forever). The
  databases that failed in the run keep all their copies, and retention is skipped
  when no database was backed up, so neither a total outage nor a database failing
  night after night erodes its last good copies.
- The container healthcheck reads the last scheduled run's exit status from
  `go-cron`: a run that exited `75` (locked out by a manual or REST API run) counts as
  healthy; any other non-zero exit reports `UNHEALTHY: last backup run exited <N>`
  (it used to read every failed run as `go-cron is not responding`).
- The lock moved from `/tmp/backup.lock` to `${BACKUP_DIR}/.lock`, so the scheduled run
  and a manual `docker exec … backup` (or two containers running the same
  configuration on one volume) run one at a time. Keep **one `BACKUP_DIR` per
  server/configuration**: with different servers or retention settings in one folder,
  every-file retention and dropped-database pruning would act on each other's files.
- Every file of a run carries the run's start time (it was each database's dump time).
- A `BACKUP_ENCRYPTION_KEY` containing a newline is refused at startup (`❌
  BACKUP_ENCRYPTION_KEY must be a single line …`): gpg reads only the first line of
  the passphrase file, so the rest of such a key was silently ignored.

### Added
- **Off-site copies to S3-compatible storage** (AWS S3, Hetzner, Backblaze B2, Wasabi,
  Cloudflare R2, or RustFS/Garage/SeaweedFS on another machine), in addition to the
  local folders. See `docs/OFFSITE.md`.
  - Two ways to run it: set `S3_BUCKET` and its credentials (also as `S3_*_FILE`
    secrets) to sync at the end of every backup run that reaches the dumps, or run a
    separate uploader container (`BACKUPGRAM_MODE=s3-sync`, `S3_SCHEDULE`) that needs
    no database access, no key and only a read-only backup folder.
  - Dumps go to `<S3_PREFIX>/<db>/<file>`, are checked against their local size and
    uploaded again when it differs. A backlog goes up newest first. Unencrypted dumps
    stay local unless `S3_ALLOW_UNENCRYPTED=TRUE`; directory dumps are not uploaded.
  - The bucket is pruned by tiers with the same day counts as the disk (`S3_KEEP_DAYS` /
    `_WEEKS` / `_MONTHS`, counted over every stamped dump). It never loses the newest
    copy of a database that still has a dump, and nothing is pruned while `last/` holds
    no dump (a new or wrong folder). `S3_PRUNE=FALSE` uploads only, for write-only
    credentials and object lock.
  - Each sync stops at `S3_SYNC_TIMEOUT` (1 to 999999999 seconds, default 3600) and
    counts as failed, so a stalled endpoint holds up the backups (their lock) for at
    most that long, plus up to 5 seconds to abort an unfinished upload.
  - Off-site problems never change a backup run's exit code. A bad S3 setting stops the
    container from starting; one that breaks later (an unreadable secret file) turns the
    off-site copies off with a warning and a failed sync, never the local backups.
  - The uploader runs `go-cron` under `tini -s -g`, so `docker stop` ends a running sync
    cleanly: it aborts its upload and records a failed sync. A backup container is
    unchanged: `docker stop` waits for a running backup up to the stop timeout with
    `go-cron` as PID 1, and ends it after about 5 s with `backupgram-api` as PID 1
    (REST API or metrics on); a sync still running then is killed outright.
  - `restore --from-s3 <db|key>` streams a dump from the bucket into the restore, and
    `list --s3 [db]` lists the bucket.
  - Metrics `backupgram_offsite_*` (per database with a dump in `last/`; timestamp `0`
    when the bucket holds none of its dumps; `backupgram_offsite_databases` counts those
    databases), the alerts `BackupgramOffsiteTooOld`, `BackupgramOffsiteSyncFailed` and
    `BackupgramOffsiteNoDatabases` (no dump in `last/` for 26 h, usually an uploader
    mounted on the wrong volume; the sync also warns on every such run), and an off-site
    age panel in the dashboard.
- **Prometheus metrics** (`METRICS_TEXTFILE_DIR`, `METRICS_ENABLE` → `GET /metrics`), a
  Grafana dashboard and alert rules under `monitoring/` (backup too old, missed twice,
  database failed, run failed, dump shrank, low disk, scrape down).
  `METRICS_ENABLE=TRUE` without `REST_API_ENABLE` runs a metrics-only server (`/healthz`
  and `/metrics`, no token). `/metrics` is unauthenticated and lists database names:
  keep `REST_API_PORT` on an internal network. See `docs/MONITORING.md`.
- `POSTGRES_DB_INCLUDE` — glob patterns for auto-discovered databases (also changeable
  through the REST API); databases the login may not `CONNECT` to are skipped and logged.
- `BACKUP_RLS_GUARD` — refuses a dump that row-level security would silently cut short.
- `BACKUP_LAYOUT=snapshot` — timestamped names in every folder, weekly on Sundays,
  monthly on the 1st, `last/` holds exactly the newest dump of each existing database.
  A dropped database's dump and its `-latest` entry leave `last/`; its `daily/`,
  `weekly/` and `monthly/` copies stay until retention removes them.
- `BACKUP_MIN_BYTES` — a dump smaller than this is rejected and the previous one kept
  (an empty dump always is).
- `BACKUP_GID` — group for the backup folders (setgid, `2750`) and files (`0640`).
- A backup run warns when `-Ft` dumps get a `BACKUP_SUFFIX` that does not end in
  `.tar`: `restore` picks its method from the file name.

### Fixed
- Encryption no longer writes an unencrypted dump to disk first: `pg_dump` is piped into
  GPG. The key is passed through a temporary passphrase file, never the command line
  (it was visible in `ps`). `restore` does the same and streams the decryption.
- A failed or truncated dump never replaces a good one: dumps go to `last/.<name>.part`,
  are verified in full (custom/tar/directory with `pg_restore`, gzip with `gunzip`,
  through the decryption pipe), and only then renamed into place. Leftover `.part`
  files are removed by the next run.
- `restore` no longer reports success for a backup it could not read in full:
  - An encrypted dump that does not decrypt, or a damaged `.sql.gz` (gzip's checksum),
    encrypted or not, exits 1 with `❌ Could not read the backup (wrong
    BACKUP_ENCRYPTION_KEY or a damaged file).`
  - A restore that stops before it has read the whole backup (`pg_restore` refusing the
    archive, a lost connection) exits 1 with `❌ The restore stopped before it read the
    whole backup (see the errors above).`
  - In both cases a target database the restore created is dropped again, and an
    existing one gets `⚠️ '<db>' may be partially restored: drop it before retrying.`
  - Both checks apply to streamed restores: everything except local unencrypted
    custom-format and tar files and directory dumps. Damage in a local unencrypted
    custom-format file, any unencrypted `.tar` dump, or an unencrypted plain `.sql`
    dump still shows only as `pg_restore` / `psql` errors; an unencrypted custom-format
    object from the bucket that `pg_restore` rejects before its end fails with the
    stopped-early line.
  - A streamed `.tar` dump is read to its end, since `pg_restore` never reads a tar
    archive's tail.
  - The target name derived from the file name also strips a trailing `.dump`.
- Whole-number settings accept ASCII digits only: under the image's UTF-8 locale a
  digit such as `５` passed the check and failed later.
- `BACKUP_LATEST_TYPE=hardlink` pointed the `-latest` link at a path relative to the
  working directory.
- Glob characters in `POSTGRES_EXTRA_OPTS` / `POSTGRES_EXCLUDE_TABLES` are no longer
  expanded against files.
- `list`, `status` and `GET /backups` ignore dot files (`.part`, `.lock`, metrics).
- `restore` and `list --cleanup-preview` run as the CLI commands (`docker exec … restore`)
  found no `env.sh` next to their `/usr/local/bin` symlink: `restore` failed at once.

## [2026.7.0] - 2026-07-10

### Added
- **Zero-setup large files** — a shared Telegram app is baked into the image at
  build time (from CI secrets, never stored in the repo), so MTProto upload of
  backups up to 2 GB works without registering your own app. It only identifies
  the app to Telegram; your bot token and backups stay private. Opt out with
  `TELEGRAM_USE_DEFAULT_API=FALSE`, or set your own `TELEGRAM_API_ID` /
  `TELEGRAM_API_HASH` to be fully independent.
- **`TELEGRAM_USE_DEFAULT_API`** (default `TRUE`) — new setting to toggle the shared
  default app; also changeable at runtime via the REST API (`PATCH /config`). Set
  `FALSE` to require your own `TELEGRAM_API_ID` / `TELEGRAM_API_HASH`.

## [2026.6.1](https://github.com/ganiyevuz/backupgram/compare/2026.6.0...2026.6.1) - 2026-06-06

### Added
- **REST API control surface** — opt-in (`REST_API_ENABLE=TRUE`) HTTP API behind a
  single admin bearer token (`REST_API_TOKEN`/`_FILE`): trigger backups, query
  status, list/download/delete backups, restore (from a stored file or a Telegram
  message id), and change a whitelisted set of runtime settings. Long operations
  run as async jobs (`202` + `GET /jobs/{id}`); when enabled the bundled
  `backupgram-api` becomes PID 1 and supervises `go-cron`. See `docs/REST_API.md`.
- **Auto-discover databases** — set `POSTGRES_DB_AUTODISCOVER=TRUE` to back up
  every non-template database on the server. The built-in `postgres` maintenance
  database and anything in `POSTGRES_DB_EXCLUDE` are skipped, `POSTGRES_DB`
  becomes optional, and the list is refreshed each run. Ignored when
  `POSTGRES_CLUSTER=TRUE`; an empty discovered set aborts the run.
- **`TELEGRAM_UPLOAD_METHOD` is runtime-configurable** via the REST API —
  `GET /config` reports it and `PATCH /config` accepts `smart` | `botapi` |
  `mtproto`, so the transport can be changed without recreating the container.
- **Restore works non-interactively** — `restore.sh` skips the `[y/N]` prompt when
  there is no TTY (the REST API and CI) instead of aborting under `set -e`, and
  **creates the target database if missing**, so restoring into a fresh database
  succeeds.
- **`/status`** **reports the effective schedule** — it reads the runtime override
  (falling back to the environment) instead of the boot-time `SCHEDULE`, so a
  schedule changed via `PATCH /config` is reflected immediately.
- **No spurious backup on schedule change** — restarting `go-cron` after a
  `SCHEDULE` update no longer re-triggers an immediate run via `BACKUP_ON_START`.

### Fixed
- **REST API auth is fail-closed** — bearer tokens are compared in constant time
  (`crypto/subtle`); the server refuses to start if `REST_API_ENABLE=TRUE` and no
  readable token is configured, rather than starting unauthenticated.
- **REST API path safety** — backup paths from API requests are resolved against
  the backup root (`filepath.Base` + prefix check), so download/delete cannot
  escape `BACKUP_DIR`; deletes additionally require `?confirm=true`.
- **Injection-safe restore** — the restore target database name is validated and
  created via `createdb --`, and SQL identifiers are single-quote escaped, so a
  crafted name cannot smuggle shell/SQL arguments.

### Security
- **MTProto large-file upload** — the bundled `tg-upload` Go binary sends backups
  up to 2 GB over MTProto when `TELEGRAM_API_ID` / `TELEGRAM_API_HASH` are set,
  bypassing the Bot API's 50 MB document limit. Both also support Docker secrets
  via `TELEGRAM_API_ID_FILE` / `TELEGRAM_API_HASH_FILE`.

- **Upload method selector** — `TELEGRAM_UPLOAD_METHOD` (`smart` | `botapi` |
  `mtproto`) controls the transport. `smart` (default) picks Bot API for files
  under 50 MB and MTProto above it.

- **Multi-chat fan-out** — `TELEGRAM_CHAT_ID` accepts a comma-separated list of
  destinations. The backup is uploaded once and the resulting `file_id` (Bot API)
  or uploaded `InputFile` (MTProto) is reused to fan out to every chat without
  re-uploading.

- **Restore from Telegram** — `restore --from-telegram <message-id>` downloads a
  backup straight from the configured chat and restores it. Each backup message
  now carries a `🔖 Restore ID` in its caption (after both Bot API and MTProto
  sends) to make the source message easy to find.

- **Upload progress** — TTY-aware progress output (a live bar in a terminal,
  periodic log lines in non-interactive runs) with transfer speed and ETA.

- **Custom Telegram Bot API** — `TELEGRAM_API_URL` targets a self-hosted Bot API
  server (the 50 MB cap is enforced only against the official API).

- **PostgreSQL 18 images** — `18` / `18-alpine`, also published as `latest` /
  `alpine`.

- **Documentation & examples** — focused guides under `docs/` (Getting Started,
  Configuration, CLI, Architecture, Large Files, Build); standardized example
  compose files with a picker `examples/README.md`, a consolidated
  `examples/.env.example`, and a `multi-destination` example.

## [2026.6.0](https://github.com/ganiyevuz/backupgram/compare/2026.4.0...2026.6.0) - 2026-06-02

### Added
- `TELEGRAM_CHAT_ID` is now parsed as a comma-separated chat list to support
  fan-out delivery; a single chat id remains fully backward compatible.

- **Supported PostgreSQL versions are now 15–18** (`latest` = 18), changed from
  13–17.

- **Published platforms reduced to** **`linux/amd64`** **and** **`linux/arm64`** (from five),
  dropping the rarely-used emulated architectures.

- **Images now build in parallel — one CI job per target** (version × base),
  replacing the single monolithic multi-arch build. CI also gained
  run-concurrency cancellation, least-privilege permissions, and per-job timeouts.

### Changed
- **PostgreSQL 13 and 14 images** — PG13 reached end-of-life (Nov 2025); neither
  is built any longer. Pin to `15`–`18` instead (a newer `pg_dump` can still back
  up an older server).

- **`linux/arm/v7`,** **`linux/s390x`, and** **`linux/ppc64le`** **image variants** — no
  longer published.

### Removed
- Telegram upload failures now surface the API error reason instead of failing
  silently.

- `set -E -e -o pipefail` no longer aborts the run on the `[ -d … ] && rm`
  short-circuit.

- `verify_backup` no longer fails on uncompressed (`-Z0`) dumps.

- `encrypt_file` log output no longer pollutes the function's return value.

### Security
- **Path-traversal hardening** — the Telegram-supplied filename used by
  `restore --from-telegram` is sanitized with `filepath.Base`, so a malicious
  message filename cannot write outside the download directory.

## [2026.4.0](https://github.com/ganiyevuz/backupgram/releases/tag/2026.4.0) - 2026-04-17

### Changed
- **Major refactor and project restructuring** — reorganized the backup scripts
  and documentation and expanded the tool's feature set (rotating retention,
  GPG encryption, webhooks, cluster dumps, and restore tooling).

### Fixed






