#!/usr/bin/env bash
# End-to-end scenarios for the backup scripts against a live PostgreSQL server.
# Usage: tests/scenarios.sh <scenario>... | all
# Environment: POSTGRES_HOST/PORT/USER/PASSWORD (a superuser), BACKUP_DIR, and the
# other variables the CI job sets. Each scenario runs in its own subshell.
set -Eeo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "$0")/lib.sh"

scenario_baseline() {
  fresh_backup_dir
  run_backup
  expect_rc 0 "plain dump"
  only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz' >/dev/null
}

scenario_multitenant_fixture() {
  load_multitenant_fixture
  local got
  got="$(psql_su -d postgres -tAc "SELECT pg_has_role('app_backup', 'pg_read_all_data', 'USAGE'), rolbypassrls, rolconnlimit, rolsuper FROM pg_roles WHERE rolname = 'app_backup'")"
  [ "${got}" = "t|f|5|f" ] || fail "app_backup attributes: ${got}"
  got="$(psql_su -d postgres -tAc "SELECT string_agg(datname || '=' || has_database_privilege('app_backup', datname, 'CONNECT'), ' ' ORDER BY datname) FROM pg_database WHERE datname IN ('control', 'tenant_alpha', 'tenant_beta', 'tenant_broken', 'analytics')")"
  [ "${got}" = "analytics=false control=true tenant_alpha=true tenant_beta=true tenant_broken=false" ] || fail "CONNECT: ${got}"
  got="$(psql_su -d tenant_alpha -tAc "SELECT string_agg(nspname, ' ' ORDER BY nspname) FROM pg_namespace WHERE nspname !~ '^(pg_|information_schema)'")"
  [ "${got}" = "b01 b01_before_20260930141503 b02 branch_template public reporting" ] || fail "alpha schemas: ${got}"
  got="$(psql_su -d tenant_alpha -tAc "SELECT count(*) FILTER (WHERE policyname = 'backup_reads_all'), count(*) FILTER (WHERE policyname = 'warehouse_reads_none' AND permissive = 'RESTRICTIVE') FROM pg_policies")"
  [ "${got}" = "2|2" ] || fail "alpha policies: ${got}"
  got="$(psql_su -d tenant_alpha -tAc "SELECT count(*) FROM pg_views WHERE schemaname = 'reporting' AND definition LIKE '%before%'")"
  [ "${got}" = "0" ] || fail "a reporting view still reads the set-aside copy"
  got="$(psql_su -d tenant_alpha -tAc "SELECT tableowner FROM pg_tables WHERE schemaname = 'b01' AND tablename = 'dept'")"
  [ "${got}" = "app_owner" ] || fail "b01.dept owner: ${got}"
  got="$(psql_su -d tenant_beta -tAc "SELECT count(*) FROM pg_namespace WHERE nspname ~ '^b[0-9]{2,3}\$'")"
  [ "${got}" = "3" ] || fail "beta branch schemas: ${got}"
}

scenario_lock_busy() {
  fresh_backup_dir
  mkdir -p "${BACKUP_DIR}/last"
  # The "running" run's in-flight file: a locked-out run must not touch it.
  touch "${BACKUP_DIR}/last/.database-20260101-000000.sql.gz.part"
  exec 9>>"${BACKUP_DIR}/.lock"
  flock -n 9 || fail "could not take the lock for the test"
  run_backup
  exec 9>&-
  expect_rc 75 "second run while the lock is held"
  expect_out "Another backup run holds ${BACKUP_DIR}/.lock. Not started."
  [ -e "${BACKUP_DIR}/last/.database-20260101-000000.sql.gz.part" ] || fail "the locked-out run deleted the running run's .part"
  expect_count "${BACKUP_DIR}/last" 'database-*' 0
}

scenario_failed_db_exits_1() {
  fresh_backup_dir
  POSTGRES_DB="database,no_such_db" run_backup
  expect_rc 1 "one of two databases missing"
  only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz' >/dev/null
  expect_out "no_such_db"
}

scenario_period_layout_retention() {
  fresh_backup_dir
  mkdir -p "${BACKUP_DIR}/daily" "${BACKUP_DIR}/weekly"
  # A dropped database's old copies, its -latest link and a dot file: only the copies may go.
  touch -d '30 days ago' "${BACKUP_DIR}/daily/gone-20200101.sql.gz" "${BACKUP_DIR}/daily/.keep.sql.gz"
  ln -s gone-20200101.sql.gz "${BACKUP_DIR}/daily/gone-latest.sql.gz"
  touch -d '400 days ago' "${BACKUP_DIR}/weekly/gone-202001.sql.gz"
  BACKUP_LATEST_TYPE="hardlink" run_backup
  expect_rc 0 "period layout"
  local last day
  last="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  day="$(basename "${last}" | sed -E 's/^database-([0-9]{8})-.*/\1/')"
  [ "$(inode "${BACKUP_DIR}/daily/database-${day}.sql.gz")" = "$(inode "${last}")" ] || fail "daily copy is not a hard link of last/"
  [ "$(inode "${BACKUP_DIR}/weekly/database-$(date -d "${day}" +%G%V).sql.gz")" = "$(inode "${last}")" ] || fail "weekly copy"
  [ "$(inode "${BACKUP_DIR}/monthly/database-${day:0:6}.sql.gz")" = "$(inode "${last}")" ] || fail "monthly copy"
  [ "$(inode "${BACKUP_DIR}/last/database-latest.sql.gz")" = "$(inode "${last}")" ] || fail "hardlink -latest does not point at the new dump"
  [ ! -e "${BACKUP_DIR}/daily/gone-20200101.sql.gz" ] || fail "a dropped database's old daily copy was not pruned"
  [ ! -e "${BACKUP_DIR}/weekly/gone-202001.sql.gz" ] || fail "a dropped database's old weekly copy was not pruned"
  [ -e "${BACKUP_DIR}/daily/.keep.sql.gz" ] || fail "retention deleted a dot file"
  [ -L "${BACKUP_DIR}/daily/gone-latest.sql.gz" ] || fail "retention deleted a -latest link"
}

# A passphrase with spaces, quotes, $ and a backslash must round-trip.
# shellcheck disable=SC2016  # the single quotes are the point: nothing may expand
TRICKY_KEY='p@ss w0rd $HOME "q" '\''s'\'' \n end'

scenario_encrypted_custom() {
  fresh_backup_dir
  local file keyfile
  POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" run_backup
  expect_rc 0 "encrypted custom format"
  file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.dump.gpg')"
  [ -z "$(find "${BACKUP_DIR}" -name '*.dump' -print -quit)" ] || fail "a clear-text .dump exists"
  expect_no_out "${TRICKY_KEY}"
  keyfile="$(mktemp)"
  printf '%s' "${TRICKY_KEY}" > "${keyfile}"
  # `cat` drains what `pg_restore --list` leaves unread: a dump larger than the pipe buffer
  # would otherwise make gpg die of SIGPIPE, which pipefail turns into a failure.
  gpg --batch --quiet --no-symkey-cache --decrypt --passphrase-file "${keyfile}" "${file}" | { pg_restore --list >/dev/null && cat >/dev/null; } \
    || fail "the dump does not decrypt with the key into a readable archive"
  rm -f "${keyfile}"
}

scenario_min_bytes_keeps_previous() {
  fresh_backup_dir
  local first before
  run_backup
  expect_rc 0 "first run"
  first="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  before="$(inode "${first}")"
  sleep 1
  BACKUP_MIN_BYTES=999999999 run_backup
  expect_rc 1 "dump below BACKUP_MIN_BYTES"
  expect_out "below BACKUP_MIN_BYTES=999999999. Previous dump kept."
  expect_count "${BACKUP_DIR}/last" '.*.part' 0
  [ "$(inode "${first}")" = "${before}" ] || fail "the previous dump was replaced"
  expect_count "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz' 1
}

scenario_stale_part_removed() {
  fresh_backup_dir
  mkdir -p "${BACKUP_DIR}/last/.database-20200101-000000.dump.part"
  touch "${BACKUP_DIR}/last/.database-20200101-000000.sql.gz.part"
  run_backup
  expect_rc 0 "run after a killed one"
  expect_count "${BACKUP_DIR}/last" '.*.part' 0
}

# A pg_dump that "succeeds" with garbage must never replace a good dump.
scenario_verify_rejects_garbage() {
  fresh_backup_dir
  local fake
  fake="$(mktemp -d)"
  # Honours -f like the real pg_dump, so the garbage lands where the pipeline expects the dump.
  cat > "${fake}/pg_dump" <<'SH'
#!/bin/sh
out=""
while [ $# -gt 0 ]; do
  [ "$1" = "-f" ] && out="$2"
  shift
done
if [ -n "${out}" ]; then echo "this is not an archive" > "${out}"; else echo "this is not an archive"; fi
SH
  chmod +x "${fake}/pg_dump"
  PATH="${fake}:${PATH}" POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" run_backup
  expect_rc 1 "custom format, garbage"
  expect_out "database: verification failed. Previous dump kept."
  PATH="${fake}:${PATH}" POSTGRES_EXTRA_OPTS="-Z1" run_backup
  expect_rc 1 "gzip plain, garbage"
  PATH="${fake}:${PATH}" POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 1 "encrypted custom format, garbage"
  expect_count "${BACKUP_DIR}/last" 'database-*' 0
  expect_count "${BACKUP_DIR}/last" '.*.part' 0
  rm -rf "${fake}"
}

# A run where every database fails must not prune: the old copies are the last good ones.
scenario_retention_skipped_when_nothing_succeeded() {
  fresh_backup_dir
  mkdir -p "${BACKUP_DIR}/daily"
  touch -d '30 days ago' "${BACKUP_DIR}/daily/database-20200101.sql.gz"
  POSTGRES_DB="no_such_db" run_backup
  expect_rc 1 "every database failed"
  expect_out "No database was backed up this run; retention skipped."
  [ -e "${BACKUP_DIR}/daily/database-20200101.sql.gz" ] || fail "retention pruned while nothing was backed up"
}

# A database that fails in this run keeps its old copies (its last good ones); one
# not in the run at all (dropped, unlisted) still ages out.
scenario_retention_keeps_failing_database() {
  fresh_backup_dir
  mkdir -p "${BACKUP_DIR}/daily"
  touch -d '30 days ago' "${BACKUP_DIR}/daily/nope-20200101.sql.gz" "${BACKUP_DIR}/daily/gone-20200101.sql.gz"
  POSTGRES_DB="database,nope" run_backup
  expect_rc 1 "nope does not exist"
  [ -e "${BACKUP_DIR}/daily/nope-20200101.sql.gz" ] || fail "retention pruned the failing database's old copy"
  [ ! -e "${BACKUP_DIR}/daily/gone-20200101.sql.gz" ] || fail "a database not in the run kept its old copy"
}

scenario_formats_still_work() {
  local opts suffix list
  local tar_warning="⚠️ POSTGRES_EXTRA_OPTS makes tar dumps (-Ft) but BACKUP_SUFFIX is"
  for opts in "-Z0" "-Z1" "-Fc" "-Ft"; do
    fresh_backup_dir
    # restore tells a tar dump by its .tar name.
    suffix=".sql.gz"
    if [ "${opts}" = "-Ft" ]; then
      suffix=".tar"
    fi
    POSTGRES_EXTRA_OPTS="${opts}" BACKUP_SUFFIX="${suffix}" BACKUP_ENCRYPTION_KEY="k" run_backup
    expect_rc 0 "format '${opts}' (encrypted)"
    expect_count "${BACKUP_DIR}/daily" 'database-[0-9]*' 1
    expect_no_out "${tar_warning}"
  done
  # A directory dump cannot be encrypted: refused with a key, never written in clear text.
  fresh_backup_dir
  POSTGRES_EXTRA_OPTS="-Z0 -Fd" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 1 "a directory dump with a key"
  expect_out "❌ Directory-format dumps (-Fd) cannot be encrypted, and BACKUP_ENCRYPTION_KEY is set."
  expect_count "${BACKUP_DIR}/last" '*' 0
  POSTGRES_EXTRA_OPTS="-Z0 -Fd" BACKUP_ENCRYPTION_KEY="" run_backup
  expect_rc 0 "a directory dump without a key"
  expect_count "${BACKUP_DIR}/daily" 'database-[0-9]*' 1
  # Its other options survive the removal of -Z: a leading -n, and a value of its own for -Z.
  fresh_backup_dir
  psql_su -d database -c "DROP SCHEMA IF EXISTS kept_schema CASCADE" -c "CREATE SCHEMA kept_schema" \
    -c "CREATE TABLE kept_schema.a (i int)" -c "DROP TABLE IF EXISTS left_out" -c "CREATE TABLE left_out (i int)"
  POSTGRES_EXTRA_OPTS="-n kept_schema -Z 5 -Fd" BACKUP_ENCRYPTION_KEY="" run_backup
  expect_rc 0 "a directory dump of one schema"
  list="$(pg_restore -l "$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*')")"
  grep ' TABLE kept_schema a ' <<< "${list}" >/dev/null || fail "kept_schema.a is missing from the dump"
  if grep ' TABLE public left_out ' <<< "${list}" >/dev/null; then fail "-n was lost: the whole database was dumped"; fi
  psql_su -d database -c "DROP SCHEMA kept_schema CASCADE" -c "DROP TABLE left_out"
  # A tar dump under another suffix: restore would read it as custom format. The run warns
  # once, and its exit code does not change.
  fresh_backup_dir
  POSTGRES_EXTRA_OPTS="-Ft" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 0 "a tar dump named .dump"
  expect_out "${tar_warning} '.dump': end it in .tar so restore reads them as tar."
  [ "$(grep -cF -- "${tar_warning}" <<< "${RUN_OUT}")" = "1" ] || fail "the tar suffix warning is not printed exactly once"
  # The image default, clear text: -Z1 without a key is verified with gunzip -c on the .part.
  fresh_backup_dir
  POSTGRES_EXTRA_OPTS="-Z1" BACKUP_ENCRYPTION_KEY="" run_backup
  expect_rc 0 "format '-Z1' in clear text"
  only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz' >/dev/null
  fresh_backup_dir
  POSTGRES_CLUSTER="TRUE" POSTGRES_EXTRA_OPTS="" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 0 "encrypted cluster dump"
  only_file "${BACKUP_DIR}/last" 'cluster-[0-9]*.sql.gz.gpg' >/dev/null
  expect_no_out "${tar_warning}"
}

scenario_multitenant_discovery() {
  load_multitenant_fixture
  fresh_backup_dir
  local list db
  export POSTGRES_USER="app_backup" POSTGRES_PASSWORD="${SVC_PASSWORD}" POSTGRES_DB=""
  export POSTGRES_DB_AUTODISCOVER="TRUE" POSTGRES_DB_INCLUDE="control,tenant_*"
  export POSTGRES_EXTRA_OPTS="-Fc --enable-row-security --lock-wait-timeout=60s --exclude-schema=b*_before_*"
  export BACKUP_SUFFIX=".dump"
  run_backup
  expect_rc 0 "Multi-tenant discovery as app_backup"
  expect_out "⏭️ tenant_broken skipped: no CONNECT privilege"
  expect_no_out "analytics"
  expect_out "Auto-discovered 3 database(s): control tenant_alpha tenant_beta"
  expect_out "3 succeeded, 0 failed, 1 skipped"
  for db in control tenant_alpha tenant_beta; do
    only_file "${BACKUP_DIR}/last" "${db}-[0-9]*.dump" >/dev/null
  done
  expect_count "${BACKUP_DIR}/last" 'tenant_broken-*' 0
  # Every branch schema is in the dump; the restore set-aside copy is not.
  list="$(mktemp)"
  pg_restore --list "$(only_file "${BACKUP_DIR}/last" 'tenant_alpha-[0-9]*.dump')" > "${list}"
  grep -q ' SCHEMA - b01 ' "${list}" || fail "b01 missing from tenant_alpha's dump"
  grep -q ' SCHEMA - b02 ' "${list}" || fail "b02 missing from tenant_alpha's dump"
  grep -q 'TABLE DATA public audit_event ' "${list}" || fail "audit rows missing (row-level security)"
  if grep -q 'b01_before_' "${list}"; then fail "the set-aside copy was dumped"; fi
  pg_restore --list "$(only_file "${BACKUP_DIR}/last" 'tenant_beta-[0-9]*.dump')" > "${list}"
  grep -q ' SCHEMA - b100 ' "${list}" || fail "the three-digit branch b100 is missing"
  rm -f "${list}"
  # POSTGRES_DB_EXCLUDE still applies on top of the include globs.
  sleep 1
  POSTGRES_DB_EXCLUDE="tenant_beta" run_backup
  expect_rc 0 "include + exclude"
  expect_out "Auto-discovered 2 database(s): control tenant_alpha"
}

scenario_multitenant_rls_guard() {
  load_multitenant_fixture
  fresh_backup_dir
  multitenant_env
  export BACKUP_LAYOUT="period"
  local beta
  run_backup
  expect_rc 0 "every RLS table has backup_reads_all"
  beta="$(only_file "${BACKUP_DIR}/last" 'tenant_beta-[0-9]*.dump.gpg')"
  # A table with row-level security and no full-read policy for app_backup.
  psql_su -d tenant_beta -c "SET ROLE app_owner" \
    -c "CREATE TABLE public.audit_gap (id text PRIMARY KEY, branch_no smallint NOT NULL)" \
    -c "ALTER TABLE public.audit_gap ENABLE ROW LEVEL SECURITY"
  sleep 1
  BACKUP_RLS_GUARD="FALSE" run_backup
  expect_rc 0 "without the guard the short dump goes unnoticed"
  sleep 1
  run_backup
  expect_rc 1 "an RLS table without backup_reads_all"
  expect_out "❌ tenant_beta: row-level security without a full-read policy for app_backup: public.audit_gap. Previous dump kept."
  expect_out "Backup created: ${BACKUP_DIR}/last/tenant_alpha-"
  expect_count "${BACKUP_DIR}/last" 'tenant_beta-[0-9]*.dump.gpg' 2
  # Give it the policy; then a restrictive policy that reaches app_backup through PUBLIC.
  psql_su -d tenant_beta -c "SET ROLE app_owner" \
    -c "CREATE POLICY backup_reads_all ON public.audit_gap FOR SELECT TO app_backup USING (true)"
  psql_su -d tenant_alpha -c "SET ROLE app_owner" \
    -c "CREATE POLICY cut ON public.audit_event AS RESTRICTIVE FOR SELECT TO PUBLIC USING (branch_no > 0)"
  sleep 1
  run_backup
  expect_rc 1 "a restrictive policy reaching app_backup"
  expect_out "❌ tenant_alpha: a restrictive policy limits app_backup's reads: public.audit_event. Previous dump kept."
  expect_no_out "❌ tenant_beta"
  [ -e "${beta}" ] || fail "tenant_beta's first dump disappeared"
}

scenario_snapshot_calendar() {
  fresh_backup_dir
  local last name slot
  export BACKUP_LAYOUT="snapshot" BACKUP_LATEST_TYPE="none"
  # faketime moves find's clock too: keep retention out of the way.
  export BACKUP_KEEP_DAYS=100000 BACKUP_KEEP_WEEKS=10000 BACKUP_KEEP_MONTHS=3000
  run_backup_at "2026-11-01 04:00:00"
  expect_rc 0 "snapshot run on Sunday the 1st"
  last="$(only_file "${BACKUP_DIR}/last" 'database-20261101-0400[0-9][0-9].sql.gz')"
  name="$(basename "${last}")"
  for slot in daily weekly monthly; do
    [ "$(inode "${BACKUP_DIR}/${slot}/${name}")" = "$(inode "${last}")" ] || fail "${slot}/${name} is not a hard link of last/"
  done
  run_backup_at "2026-11-03 04:00:00"
  expect_rc 0 "snapshot run on a Tuesday"
  only_file "${BACKUP_DIR}/last" 'database-20261103-0400[0-9][0-9].sql.gz' >/dev/null
  expect_count "${BACKUP_DIR}/daily" 'database-[0-9]*.sql.gz' 2
  expect_count "${BACKUP_DIR}/weekly" 'database-[0-9]*.sql.gz' 1
  expect_count "${BACKUP_DIR}/monthly" 'database-[0-9]*.sql.gz' 1
  expect_count "${BACKUP_DIR}/last" '*-latest*' 0
}

scenario_dropped_database() {
  fresh_backup_dir
  local dropme_daily
  psql_su -d postgres -c 'DROP DATABASE IF EXISTS dropme WITH (FORCE)' \
    -c 'DROP DATABASE IF EXISTS "keep-20260101" WITH (FORCE)' \
    -c 'CREATE DATABASE dropme' -c 'CREATE DATABASE "keep-20260101"'
  export BACKUP_LAYOUT="snapshot" BACKUP_LATEST_TYPE="symlink"
  POSTGRES_DB="database,dropme,keep-20260101" run_backup
  expect_rc 0 "three databases"
  dropme_daily="$(only_file "${BACKUP_DIR}/daily" 'dropme-[0-9]*.sql.gz')"
  psql_su -d postgres -c 'DROP DATABASE dropme WITH (FORCE)'
  sleep 1
  POSTGRES_DB="database,keep-20260101" run_backup
  expect_rc 0 "after the drop"
  expect_out "🗑️ dropme no longer exists: its dump left last/ (daily/weekly/monthly keep theirs)"
  # Neither the stamped dump nor the dropme-latest link stays in last/.
  expect_count "${BACKUP_DIR}/last" 'dropme-*' 0
  [ -e "${dropme_daily}" ] || fail "the dropped database's daily copy was removed"
  # A database whose own name looks like a stamp keeps exactly its newest dump.
  only_file "${BACKUP_DIR}/last" 'keep-20260101-[0-9]*.sql.gz' >/dev/null
  [ -L "${BACKUP_DIR}/last/keep-20260101-latest.sql.gz" ] || fail "keep-20260101's -latest link was removed"
  [ -e "${BACKUP_DIR}/last/keep-20260101-latest.sql.gz" ] || fail "keep-20260101's -latest link dangles"
  expect_no_out "keep-20260101 no longer exists"
  expect_no_out "🗑️ keep "
  psql_su -d postgres -c 'DROP DATABASE "keep-20260101" WITH (FORCE)'
}

scenario_gid_permissions() {
  fresh_backup_dir
  local gid f
  gid="$(id -G | tr ' ' '\n' | tail -1)"   # a group this user may chgrp to
  if [ "$(id -u)" = "0" ]; then
    gid=1000
  fi
  BACKUP_GID="${gid}" run_backup
  expect_rc 0 "BACKUP_GID=${gid}"
  for f in "${BACKUP_DIR}" "${BACKUP_DIR}/last" "${BACKUP_DIR}/daily" "${BACKUP_DIR}/weekly" "${BACKUP_DIR}/monthly"; do
    [ "$(stat -c '%a %g' "${f}")" = "2750 ${gid}" ] || fail "${f}: $(stat -c '%a %g' "${f}"), expected 2750 ${gid}"
  done
  f="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  [ "$(stat -c '%a %g' "${f}")" = "640 ${gid}" ] || fail "${f}: $(stat -c '%a %g' "${f}"), expected 640 ${gid}"
  BACKUP_GID="staff" run_backup
  expect_rc 1 "a non-numeric BACKUP_GID is refused"
  expect_out "BACKUP_GID must be a whole number"
}

scenario_metrics_textfile() {
  fresh_backup_dir
  local dir file
  dir="$(mktemp -d)"
  METRICS_ENABLE="TRUE" METRICS_TEXTFILE_DIR="${dir}" run_backup
  expect_rc 0 "metrics on"
  file="${dir}/backupgram-CI_Test.prom"
  [ -f "${file}" ] || fail "no textfile at ${file}"
  cmp -s "${file}" "${BACKUP_DIR}/.metrics.prom" || fail "the textfile and .metrics.prom differ"
  [ "$(stat -c %a "${file}")" = "644" ] || fail "the textfile is not world-readable"
  grep -qx 'backupgram_backup_success{project="CI Test",database="database"} 1' "${file}" || fail "success series"
  grep -qx 'backupgram_run_success{project="CI Test"} 1' "${file}" || fail "run_success"
  grep -qx 'backupgram_run_databases{project="CI Test",result="ok"} 1' "${file}" || fail "run_databases ok"
  grep -qE '^backupgram_backup_last_timestamp_seconds\{project="CI Test",database="database"\} [0-9]+$' "${file}" || fail "last timestamp"
  grep -qE '^backupgram_backup_last_size_bytes\{project="CI Test",database="database"\} [1-9][0-9]*$' "${file}" || fail "last size"
  grep -qx 'backupgram_backup_files{project="CI Test",slot="daily"} 1' "${file}" || fail "files per slot"
  grep -qE '^backupgram_disk_available_bytes\{project="CI Test"\} [1-9][0-9]*$' "${file}" || fail "disk available"
  promtool check metrics < "${file}" || fail "promtool rejects the metrics"
  sleep 1
  POSTGRES_DB="database,no_such_db" METRICS_TEXTFILE_DIR="${dir}" run_backup
  expect_rc 1 "one database missing"
  grep -qx 'backupgram_backup_success{project="CI Test",database="no_such_db"} 0' "${file}" || fail "failed series"
  grep -qx 'backupgram_run_success{project="CI Test"} 0' "${file}" || fail "run_success after a failure"
  # The previous run left a failed-run file: remove it, so only the aborted run can have written this one.
  rm -f "${file}"
  POSTGRES_HOST="127.0.0.1" POSTGRES_PORT="1" POSTGRES_CONNECT_TIMEOUT=1 METRICS_TEXTFILE_DIR="${dir}" run_backup
  expect_rc 1 "unreachable server"
  [ -f "${file}" ] || fail "an aborted run did not write the textfile"
  grep -qx 'backupgram_run_success{project="CI Test"} 0' "${file}" || fail "an aborted run: run_success"
  grep -qx 'backupgram_run_databases{project="CI Test",result="failed"} 0' "${file}" || fail "an aborted run: no database was attempted"
  [ "$(grep -c '^backupgram_backup_success{' "${file}" || true)" = "0" ] || fail "an aborted run: per-database success series"
  promtool check metrics < "${file}" || fail "promtool rejects the aborted run's metrics"
  rm -rf "${dir}"
}

scenario_monitoring_assets() {
  promtool check rules "${REPO_DIR}/monitoring/prometheus/backupgram-alerts.yml" || fail "alert rules"
  jq -e '.panels | length >= 6' "${REPO_DIR}/monitoring/grafana/backupgram.json" >/dev/null || fail "dashboard panels"
  jq -e '[.panels[].targets[]?.expr] | all(test("backupgram_"))' "${REPO_DIR}/monitoring/grafana/backupgram.json" >/dev/null \
    || fail "a dashboard query does not use a backupgram_ metric"
}

scenario_restore_encrypted_custom() {
  fresh_backup_dir
  local file
  psql_su -d database -c "DROP TABLE IF EXISTS restore_probe" -c "CREATE TABLE restore_probe (id int)" \
    -c "INSERT INTO restore_probe SELECT generate_series(1, 42)"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS restored_probe WITH (FORCE)"
  POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" run_backup
  expect_rc 0 "encrypted custom backup"
  file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.dump.gpg')"
  set +e
  RUN_OUT="$(BACKUP_ENCRYPTION_KEY="wrong" bash "${RESTORE_SH}" "${file}" restored_probe < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 1 "restore with the wrong key"
  expect_out "Could not read the backup"
  set +e
  RUN_OUT="$(BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" bash "${RESTORE_SH}" "${file}" restored_probe < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 0 "restore with the right key"
  [ "$(psql_su -d restored_probe -tAc 'SELECT count(*) FROM restore_probe')" = "42" ] || fail "restored rows"
  # No target given: the database name comes from the file name (".dump.gpg" stripped).
  set +e
  RUN_OUT="$(BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" bash "${RESTORE_SH}" "${file}" < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 0 "restore into the database named by the file"
  expect_out "Target: database@"
  [ -z "$(find /tmp -maxdepth 1 -name 'database-*.dump' -print -quit)" ] || fail "a decrypted copy was written to /tmp"
  psql_su -d postgres -c "DROP DATABASE restored_probe WITH (FORCE)"
}

# A wrong key must give the same clear error on the streamed SQL dumps: the default
# encrypted plain gzip dump (.sql.gz.gpg) and an encrypted uncompressed one (.sql.gpg).
scenario_restore_wrong_key_sql() {
  fresh_backup_dir
  local file kind got
  psql_su -d database -c "DROP TABLE IF EXISTS restore_probe" -c "CREATE TABLE restore_probe (id int)" \
    -c "INSERT INTO restore_probe SELECT generate_series(1, 42)"
  for kind in gz plain; do
    psql_su -d postgres -c "DROP DATABASE IF EXISTS restored_sql WITH (FORCE)"
    fresh_backup_dir
    if [ "${kind}" = "gz" ]; then
      POSTGRES_EXTRA_OPTS="-Z1" BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" run_backup
      file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz.gpg')"
    else
      POSTGRES_EXTRA_OPTS="" BACKUP_SUFFIX=".sql" BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" run_backup
      file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gpg')"
    fi
    expect_rc 0 "encrypted ${kind} backup"
    set +e
    RUN_OUT="$(BACKUP_ENCRYPTION_KEY="wrong" bash "${RESTORE_SH}" "${file}" restored_sql < /dev/null 2>&1)"
    RUN_RC=$?
    set -e
    expect_rc 1 "${kind}: restore with the wrong key"
    expect_out "Could not read the backup"
    # The failed restore created the database, so it dropped it again: nothing was loaded.
    got="$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_sql'")"
    [ "${got}" = "0" ] || fail "${kind}: the failed restore left the database it created"
    set +e
    RUN_OUT="$(BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}" bash "${RESTORE_SH}" "${file}" restored_sql < /dev/null 2>&1)"
    RUN_RC=$?
    set -e
    expect_rc 0 "${kind}: restore with the right key"
    [ "$(psql_su -d restored_sql -tAc 'SELECT count(*) FROM restore_probe')" = "42" ] || fail "${kind}: restored rows"
  done
  psql_su -d postgres -c "DROP DATABASE restored_sql WITH (FORCE)"
}

# A tar archive ends with restore.sql and the end blocks, which pg_restore never reads. With
# 300 tables that tail is far over the 64 KiB a pipe holds, so the stream's producer (gpg, or
# s3-sync get) must not be cut off: a complete streamed restore is a success, encrypted and
# local, or unencrypted from the bucket.
scenario_restore_tar_archive() {
  fresh_backup_dir
  s3_env
  local file key count
  psql_su -d postgres -c "DROP DATABASE IF EXISTS wide WITH (FORCE)" \
    -c "DROP DATABASE IF EXISTS wide_r WITH (FORCE)" -c "CREATE DATABASE wide"
  psql_su -d wide \
    -c "DO \$\$ BEGIN FOR i IN 1..300 LOOP EXECUTE format('CREATE TABLE t%s (id int)', i); END LOOP; END \$\$" \
    -c "INSERT INTO t300 SELECT generate_series(1, 42)"
  export POSTGRES_DB="wide" POSTGRES_EXTRA_OPTS="-Ft" BACKUP_SUFFIX=".tar"
  BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 0 "an encrypted tar backup"
  file="$(only_file "${BACKUP_DIR}/last" 'wide-[0-9]*.tar.gpg')"
  restored_tables() {
    psql_su -d wide_r -tAc "SELECT (SELECT count(*) FROM pg_tables WHERE schemaname = 'public') || ' ' || (SELECT count(*) FROM t300)"
  }
  set +e
  RUN_OUT="$(BACKUP_ENCRYPTION_KEY="k" bash "${RESTORE_SH}" "${file}" wide_r < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | tail -n 6 | sed 's/^/    │ /'
  expect_rc 0 "a local encrypted tar restore"
  expect_out "✅ Restore completed"
  count="$(restored_tables || true)"
  [ "${count}" = "300 42" ] || fail "the encrypted tar restore left tables and rows: ${count}"
  psql_su -d postgres -c "DROP DATABASE wide_r WITH (FORCE)"
  # The same schema as an unencrypted tar object in the bucket.
  sleep 1
  BACKUP_ENCRYPTION_KEY="" S3_ALLOW_UNENCRYPTED="TRUE" run_backup
  expect_rc 0 "an unencrypted tar backup with an off-site copy"
  key="$(s3_keys | grep '\.tar$')"
  set +e
  RUN_OUT="$(BACKUP_ENCRYPTION_KEY="" bash "${RESTORE_SH}" --from-s3 "${key}" wide_r < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | tail -n 6 | sed 's/^/    │ /'
  expect_rc 0 "an unencrypted tar restore from the bucket"
  expect_out "✅ Restore completed"
  count="$(restored_tables || true)"
  [ "${count}" = "300 42" ] || fail "the tar restore from the bucket left tables and rows: ${count}"
  psql_su -d postgres -c "DROP DATABASE wide_r WITH (FORCE)" -c "DROP DATABASE wide WITH (FORCE)"
}

# A restore runner restores one branch: gpg --decrypt | pg_restore -n b<nn>.
scenario_multitenant_branch_restore() {
  load_multitenant_fixture
  fresh_backup_dir
  multitenant_env
  local file keyfile got
  run_backup
  expect_rc 0 "Multi-tenant backup"
  file="$(only_file "${BACKUP_DIR}/last" 'tenant_alpha-[0-9]*.dump.gpg')"
  keyfile="$(mktemp)"
  printf '%s' "${BACKUP_ENCRYPTION_KEY}" > "${keyfile}"
  # the restore runner's _verify: a dbname line and b01's data in the listing.
  # pg_restore --list stops after the table of contents: drain the rest so gpg is not killed by SIGPIPE.
  got="$(gpg --batch --quiet --no-symkey-cache --decrypt --passphrase-file "${keyfile}" < "${file}" | { pg_restore --list; cat >/dev/null; })"
  grep -qE '^; +dbname: tenant_alpha$' <<< "${got}" || fail "no dbname line in the listing"
  grep -q ' TABLE DATA b01 ' <<< "${got}" || fail "no b01 data in the listing"
  # _set_aside, then _restore_schema: b01 moved aside and restored alone from the dump.
  psql_su -d tenant_alpha -c "SET ROLE app_owner" \
    -c "ALTER SCHEMA b01 RENAME TO b01_before_20261001120000" -c "CREATE SCHEMA b01"
  gpg --batch --quiet --no-symkey-cache --decrypt --passphrase-file "${keyfile}" < "${file}" \
    | PGPASSWORD="${SVC_PASSWORD}" pg_restore -h "${POSTGRES_HOST}" -p "${POSTGRES_PORT:-5432}" -U app_owner \
        -d tenant_alpha -n b01 --no-owner --no-privileges --single-transaction --exit-on-error \
    || fail "restoring b01 alone failed"
  got="$(psql_su -d tenant_alpha -tAc "SELECT (SELECT count(*) FROM b01.dept) || ' ' || (SELECT count(*) FROM b01_before_20261001120000.dept)")"
  [ "${got}" = "50 50" ] || fail "b01 rows after the branch restore: ${got}"
  rm -f "${keyfile}"
}

scenario_list_status_hide_dot_files() {
  fresh_backup_dir
  local out
  run_backup
  expect_rc 0 "backup for the listing"
  touch "${BACKUP_DIR}/last/.database-20200101-000000.sql.gz.part"
  out="$(bash "${REPO_DIR}/scripts/list.sh")"
  if grep -q '\.part' <<< "${out}"; then fail "list shows a .part file"; fi
  grep -q 'database-' <<< "${out}" || fail "list lost the real backup"
  out="$(bash "${REPO_DIR}/scripts/status.sh")"
  grep -q 'Backup Lock:  idle' <<< "${out}" || fail "status: the lock should be idle"
  grep -qE 'last: +2 files' <<< "${out}" || fail "status: last/ should count the dump and its -latest link, not the .part"
  exec 9>>"${BACKUP_DIR}/.lock"
  flock -n 9 || fail "could not take the lock for the test"
  out="$(bash "${REPO_DIR}/scripts/status.sh")"
  exec 9>&-
  grep -q 'backup in progress' <<< "${out}" || fail "status does not see the held lock"
}

# set -E hands the ERR trap to every $(…): a helper failing inside one must not fire
# the error hook on a run that succeeds. Snapshot + symlink puts -latest links and an
# older stamped dump in last/ for the second run to walk past.
scenario_error_hook_not_fired_on_success() {
  fresh_backup_dir
  local hooks record
  hooks="$(mktemp -d)"
  record="$(mktemp)"
  # run-parts only runs names made of [A-Za-z0-9_-].
  # shellcheck disable=SC2016  # $1 belongs to the hook script
  printf '#!/bin/sh\necho "$1" >> "%s"\n' "${record}" > "${hooks}/record"
  chmod +x "${hooks}/record"
  export HOOKS_DIR="${hooks}" BACKUP_LAYOUT="snapshot" BACKUP_LATEST_TYPE="symlink"
  run_backup
  expect_rc 0 "first run"
  sleep 1
  run_backup
  expect_rc 0 "second run"
  grep -qx 'pre-backup' "${record}" || fail "the pre-backup hook did not run"
  grep -qx 'post-backup' "${record}" || fail "the post-backup hook did not run"
  if grep -qx 'error' "${record}"; then
    fail "the error hook ran $(grep -cx 'error' "${record}") time(s) during successful runs"
  fi
  rm -rf "${hooks}" "${record}"
}

# The S3 test server answers and starts every scenario with an empty bucket.
scenario_s3_smoke() {
  s3_env
  [ -z "$(s3_keys)" ] || fail "a fresh bucket is not empty"
}

scenario_s3_inline_upload() {
  fresh_backup_dir
  s3_env
  local dir keys
  dir="$(mktemp -d)"
  export POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" METRICS_TEXTFILE_DIR="${dir}"
  run_backup
  expect_rc 0 "a backup with off-site copies"
  expect_out "☁️ database: uploaded test/database/database-"
  keys="$(s3_keys)"
  [[ "${keys}" =~ ^test/database/database-[0-9]{8}-[0-9]{6}\.dump\.gpg$ ]] || fail "bucket keys: ${keys}"
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 1' "${dir}/backupgram-CI_Test.prom" || fail "offsite success metric"
  grep -qE '^backupgram_offsite_last_timestamp_seconds\{project="CI Test",database="database"\} [0-9]+$' \
    "${dir}/backupgram-CI_Test.prom" || fail "offsite timestamp metric"
  promtool check metrics < "${dir}/backupgram-CI_Test.prom" || fail "promtool rejects the metrics"
  sleep 1
  run_backup
  expect_rc 0 "a second run"
  expect_out "1 uploaded, 1 already there, 0 failed"
  # Every dump failing does not stop the sync of what is already there.
  sleep 1
  POSTGRES_DB="no_such_db" run_backup
  expect_rc 1 "every dump failed"
  expect_out "0 uploaded, 2 already there, 0 failed"
  rm -rf "${dir}"
}

scenario_s3_upload_failure_is_a_warning() {
  fresh_backup_dir
  s3_env
  local dir
  dir="$(mktemp -d)"
  export POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" METRICS_TEXTFILE_DIR="${dir}"
  S3_SECRET_ACCESS_KEY="wrong-secret" run_backup
  expect_rc 0 "an off-site failure never fails the backup"
  expect_out "It will be retried on the next run."
  only_file "${BACKUP_DIR}/last" 'database-[0-9]*.dump.gpg' >/dev/null
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 0' "${dir}/backupgram-CI_Test.prom" \
    || fail "offsite_sync_success must be 0"
  S3_ENDPOINT="http://127.0.0.1:1" run_backup
  expect_rc 0 "an unreachable endpoint never fails the backup"
  rm -rf "${dir}"
}

scenario_s3_refuses_unencrypted() {
  fresh_backup_dir
  s3_env
  local dir
  dir="$(mktemp -d)"
  export POSTGRES_EXTRA_OPTS="-Z1"
  METRICS_TEXTFILE_DIR="${dir}" run_backup
  expect_rc 0 "an unencrypted backup"
  expect_out "not encrypted; not uploaded (S3_ALLOW_UNENCRYPTED=FALSE)."
  [ -z "$(s3_keys)" ] || fail "an unencrypted dump was uploaded"
  # A live database with no off-site copy reads as timestamp 0, so BackupgramOffsiteTooOld fires.
  grep -qx 'backupgram_offsite_last_timestamp_seconds{project="CI Test",database="database"} 0' \
    "${dir}/backupgram-CI_Test.prom" || fail "a live database without a copy must show timestamp 0:\n$(cat "${dir}/backupgram-CI_Test.prom")"
  grep -qx 'backupgram_offsite_last_size_bytes{project="CI Test",database="database"} 0' \
    "${dir}/backupgram-CI_Test.prom" || fail "a live database without a copy must show size 0"
  promtool check metrics < "${dir}/backupgram-CI_Test.prom" || fail "promtool rejects the metrics"
  rm -rf "${dir}"
  sleep 1
  S3_ALLOW_UNENCRYPTED="TRUE" run_backup
  expect_rc 0 "unencrypted uploads allowed"
  [ "$(s3_keys | wc -l | tr -d ' ')" = "2" ] || fail "with S3_ALLOW_UNENCRYPTED=TRUE both dumps go up: $(s3_keys)"
}

# A bad S3 setting refuses to start (init.sh executes env.sh); in a run it only turns the
# off-site copies off (scenario_s3_setting_breaks_at_runtime).
scenario_s3_settings_validated() {
  fresh_backup_dir
  s3_env
  S3_PRUNE="maybe" run_startup_check
  expect_rc 1 "a bad S3 setting"
  expect_out "❌ S3_PRUNE must be TRUE or FALSE (got 'maybe')."
  S3_SECRET_ACCESS_KEY="" run_startup_check
  expect_rc 1 "missing credentials"
  expect_out "S3_ACCESS_KEY_ID / S3_SECRET_ACCESS_KEY"
  local secret
  secret="$(mktemp)"
  printf '%s' "${TEST_S3_SECRET_KEY}" > "${secret}"
  POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" \
    S3_SECRET_ACCESS_KEY="wrong" S3_SECRET_ACCESS_KEY_FILE="${secret}" run_backup
  expect_rc 0 "the _FILE secret wins over the plain variable"
  expect_out "☁️ database: uploaded"
  rm -f "${secret}"
  S3_SYNC_TIMEOUT="0" run_startup_check
  expect_rc 1 "a zero time limit"
  expect_out "❌ S3_SYNC_TIMEOUT must be a whole number of seconds from 1 to 999999999 (got '0')."
  # Ten digits: s3-sync would refuse it, so the shell check does too.
  S3_SYNC_TIMEOUT="1000000000" run_startup_check
  expect_rc 1 "a time limit of ten digits"
  expect_out "❌ S3_SYNC_TIMEOUT must be a whole number of seconds from 1 to 999999999 (got '1000000000')."
  # A fullwidth 5: s3-sync refuses it, and so must the shell check in a UTF-8 locale, where
  # [0-9] would match it (en_US.UTF-8 when this machine has it).
  local utf8
  utf8="$(grep -m1 -ixE 'en_US\.utf-?8' <<< "$(locale -a 2>/dev/null || true)" || true)"
  if [ -n "${utf8}" ]; then
    LC_ALL="${utf8}" S3_SYNC_TIMEOUT="５" run_startup_check
  else
    S3_SYNC_TIMEOUT="５" run_startup_check
  fi
  expect_rc 1 "a non-ASCII digit (locale: ${utf8:-default})"
  expect_out "❌ S3_SYNC_TIMEOUT must be a whole number of seconds from 1 to 999999999 (got '５')."
  # Off-site retention follows the container's own BACKUP_KEEP_*, never a REST API override of
  # them: with BACKUP_KEEP_DAYS=0 inherited, a 2–5-day-old dump would not even be uploaded.
  local old n
  for n in 2 3 4 5; do
    if [ "$(date -d "${n} days ago" +%u)" != 7 ] && [ "$(date -d "${n} days ago" +%d)" != 01 ]; then
      old="$(date -d "${n} days ago" +%Y%m%d)-120000"
      break
    fi
  done
  head -c 2048 /dev/urandom > "${BACKUP_DIR}/daily/database-${old}.dump.gpg"
  printf '{"BACKUP_KEEP_DAYS":"0"}' > "${BACKUP_DIR}/.api-overrides.json"
  sleep 1
  REST_API_ENABLE=TRUE REST_API_TOKEN=t \
    POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 0 "a run with BACKUP_KEEP_DAYS=0 set through the REST API"
  grep -qxF "test/database/database-${old}.dump.gpg" <<< "$(s3_keys)" \
    || fail "S3_KEEP_DAYS followed the REST API's BACKUP_KEEP_DAYS:\n$(s3_keys)"
  rm -f "${BACKUP_DIR}/.api-overrides.json"
}

# A setting that breaks after startup (a secret file gone after a rotation) turns the off-site
# copies off, never the local backups or restores; restore --from-s3 refuses, and a backup run
# and the uploader both record a failed sync rather than leave the last good one.
scenario_s3_setting_breaks_at_runtime() {
  fresh_backup_dir
  s3_env
  local dir file
  dir="$(mktemp -d)"
  export POSTGRES_EXTRA_OPTS="-Z1" METRICS_TEXTFILE_DIR="${dir}"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS restored_broken WITH (FORCE)"
  run_backup
  expect_rc 0 "a backup before the setting breaks"
  run_uploader
  expect_rc 0 "the uploader before the setting breaks"
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 1' "${dir}/backupgram-offsite-CI_Test.prom" \
    || fail "the uploader's first sync must succeed"
  export S3_ACCESS_KEY_ID_FILE="/run/secrets/no-such-file"
  set +e
  RUN_OUT="$(bash "${REPO_DIR}/scripts/s3-env.sh" 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 1 "s3-env.sh executed, as at startup"
  expect_out "❌ S3_ACCESS_KEY_ID_FILE points to a missing or unreadable file."
  fresh_backup_dir
  run_backup
  expect_rc 0 "a backup run with a broken S3 setting"
  file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  expect_out "⚠️ S3_ACCESS_KEY_ID_FILE points to a missing or unreadable file. Off-site copies are off until it is fixed."
  expect_out "⚠️ off-site: skipped, an S3 setting is invalid (see above). The local backup is not affected."
  expect_no_out "⚠️ Off-site sync did not complete; the next run retries."
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 0' "${dir}/backupgram-CI_Test.prom" \
    || fail "a run with a broken S3 setting must report offsite_sync_success 0:\n$(cat "${dir}/backupgram-CI_Test.prom")"
  set +e
  RUN_OUT="$(bash "${RESTORE_SH}" "${file}" restored_broken < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 0 "a local restore with a broken S3 setting"
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_broken'")" = "1" ] \
    || fail "the local restore did not create its target"
  set +e
  RUN_OUT="$(bash "${RESTORE_SH}" --from-s3 database restored_broken < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 1 "restore --from-s3 with a broken S3 setting"
  expect_out "❌ restore --from-s3: an S3 setting is invalid (see above)."
  run_uploader
  expect_rc 1 "the uploader with a broken S3 setting"
  expect_out "❌ S3_ACCESS_KEY_ID_FILE points to a missing or unreadable file."
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 0' "${dir}/backupgram-offsite-CI_Test.prom" \
    || fail "the uploader kept a stale success:\n$(cat "${dir}/backupgram-offsite-CI_Test.prom")"
  psql_su -d postgres -c "DROP DATABASE restored_broken WITH (FORCE)"
  rm -rf "${dir}"
}

scenario_s3_uploader_mode() {
  fresh_backup_dir
  local dir marker key keys
  POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 0 "a local backup for the uploader"
  # An in-flight dump and a large one (more than one multipart part).
  touch "${BACKUP_DIR}/last/.database-20990101-000000.dump.gpg.part"
  head -c $((20 * 1024 * 1024)) /dev/urandom > "${BACKUP_DIR}/daily/big-$(date +%Y%m%d)-120000.dump.gpg"
  s3_env
  dir="$(mktemp -d)"
  marker="$(mktemp)"
  sleep 1
  METRICS_TEXTFILE_DIR="${dir}" run_uploader
  expect_rc 0 "the uploader's run"
  expect_out "☁️ database: uploaded test/database/database-"
  expect_out "☁️ big: uploaded test/big/big-"
  keys="$(s3_keys)"
  if grep -q '\.part' <<< "${keys}"; then fail "an in-flight .part was uploaded"; fi
  key="$(grep '^test/big/' <<< "${keys}")"
  [ "$(s3-sync ls | grep -F "${key}" | cut -f2)" = "$((20 * 1024 * 1024))" ] || fail "the large dump is incomplete"
  [ -z "$(find "${BACKUP_DIR}" -newer "${marker}" -print -quit)" ] || fail "the uploader wrote into BACKUP_DIR"
  promtool check metrics < "${dir}/backupgram-offsite-CI_Test.prom" || fail "promtool rejects the uploader's metrics"
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 1' "${dir}/backupgram-offsite-CI_Test.prom" || fail "success metric"
  grep -qx 'backupgram_offsite_databases{project="CI Test"} 1' "${dir}/backupgram-offsite-CI_Test.prom" \
    || fail "the uploader must count one database in last/:\n$(cat "${dir}/backupgram-offsite-CI_Test.prom")"
  S3_SECRET_ACCESS_KEY="wrong" METRICS_TEXTFILE_DIR="${dir}" run_uploader
  expect_rc 1 "the uploader fails on bad credentials"
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 0' "${dir}/backupgram-offsite-CI_Test.prom" || fail "failure metric"
  set +e
  RUN_OUT="$(env -u S3_BUCKET BACKUPGRAM_MODE=s3-sync bash "${REPO_DIR}/scripts/s3-env.sh" 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 1 "uploader mode without a bucket"
  expect_out "BACKUPGRAM_MODE=s3-sync requires S3_BUCKET."
  rm -rf "${dir}" "${marker}"
}

# docker stop on the uploader: init.sh runs go-cron under tini -s -g, so the TERM reaches the
# running sync (go-cron itself never passes it on). The sync stops, the job writes the metrics
# of a failed sync, go-cron and tini exit, all within Docker's 10 s stop timeout.
scenario_s3_uploader_stop() {
  fresh_backup_dir
  local shims dir log pid rc i
  shims="$(mktemp -d)"
  dir="$(mktemp -d)"
  log="${dir}/uploader.log"
  mkdir "${dir}/textfile"
  # An s3-sync that runs until TERM, then stops as the real one does: a failed status, exit 1.
  cat > "${shims}/s3-sync" <<'SH'
#!/usr/bin/env bash
status=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--status" ]; then status="$2"; fi
  shift
done
trap 'touch "${SHIM_DIR}/got-term"; printf "result failed %s\n" "$(date +%s)" > "${status}"; exit 1' TERM
touch "${SHIM_DIR}/started"
sleep 60
SH
  chmod +x "${shims}/s3-sync"
  env -u POSTGRES_HOST -u POSTGRES_USER -u POSTGRES_PASSWORD -u POSTGRES_DB -u BACKUP_ENCRYPTION_KEY \
    PATH="${shims}:${PATH}" SHIM_DIR="${shims}" BACKUPGRAM_MODE=s3-sync \
    S3_BUCKET="unused" S3_ACCESS_KEY_ID="unused" S3_SECRET_ACCESS_KEY="unused" S3_ENDPOINT="${TEST_S3_ENDPOINT}" \
    S3_STATUS_FILE="${dir}/status" METRICS_TEXTFILE_DIR="${dir}/textfile" \
    tini -s -g -- go-cron -s '@every 1h' -p 0 -i -- "${REPO_DIR}/scripts/s3-sync.sh" < /dev/null > "${log}" 2>&1 &
  pid=$!
  for i in $(seq 1 100); do
    [ ! -e "${shims}/started" ] || break
    sleep 0.1
  done
  [ -e "${shims}/started" ] || fail "the sync did not start:\n$(cat "${log}")"
  [ ! -e "${dir}/textfile/backupgram-offsite-CI_Test.prom" ] || fail "metrics written before the stop"
  kill -TERM "${pid}"
  for i in $(seq 1 100); do
    kill -0 "${pid}" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "${pid}" 2>/dev/null; then
    kill -KILL "${pid}"
    fail "tini still runs 10 s after TERM:\n$(cat "${log}")"
  fi
  set +e
  wait "${pid}"
  rc=$?
  set -e
  sed 's/^/    │ /' "${log}"
  [ "${rc}" = "0" ] || fail "tini exited ${rc} after TERM, expected 0 (go-cron's exit)"
  [ -e "${shims}/got-term" ] || fail "the running sync never got the TERM"
  grep -qx 'backupgram_offsite_sync_success{project="CI Test"} 0' "${dir}/textfile/backupgram-offsite-CI_Test.prom" \
    || fail "no failed sync in the metrics after the stop"
  rm -rf "${shims}" "${dir}"
}

# Off-site retention: tiers by the stamp, the newest copy of a live database, a dropped database.
scenario_s3_prune_tiers() {
  fresh_backup_dir
  s3_env
  mkdir -p "${BACKUP_DIR}/last" "${BACKUP_DIR}/daily"
  local recent sunday weekday first oldday n d s
  recent="$(date -d '1 day ago' +%Y%m%d)-120000"
  d="$(date -d '15 days ago' +%u)"
  sunday="$(date -d "$((15 + d % 7)) days ago" +%Y%m%d)-120000"              # a Sunday 15–21 days ago: weekly
  for n in 15 16 17 18 19 20 21; do                                           # neither a Sunday nor the 1st: expires
    if [ "$(date -d "${n} days ago" +%u)" != 7 ] && [ "$(date -d "${n} days ago" +%d)" != 01 ]; then
      weekday="$(date -d "${n} days ago" +%Y%m%d)-120000"
      break
    fi
  done
  first="$(date -d "$(date -d '40 days ago' +%Y-%m-01)" +%Y%m%d)-120000"     # a 1st 40–70 days ago: monthly
  for n in 40 41 42 43 44 45 46 47; do                                        # 40+ days, not the 1st: expires
    if [ "$(date -d "${n} days ago" +%d)" != 01 ]; then
      oldday="$(date -d "${n} days ago" +%Y%m%d)-120000"
      break
    fi
  done
  for s in "${recent}" "${sunday}" "${weekday}" "${first}" "${oldday}"; do
    head -c 2048 /dev/urandom > "${BACKUP_DIR}/daily/app-${s}.dump.gpg"
  done
  # A live database whose only dump is old (it keeps failing): its newest copy stays.
  head -c 2048 /dev/urandom > "${BACKUP_DIR}/daily/stale-${oldday}.dump.gpg"
  ln "${BACKUP_DIR}/daily/stale-${oldday}.dump.gpg" "${BACKUP_DIR}/last/stale-${oldday}.dump.gpg"
  # A dropped database (nothing in last/): its copy ages out.
  head -c 2048 /dev/urandom > "${BACKUP_DIR}/daily/gone-${oldday}.dump.gpg"
  export S3_KEEP_DAYS=7 S3_KEEP_WEEKS=4 S3_KEEP_MONTHS=3

  S3_PRUNE="FALSE" run_uploader
  expect_rc 0 "upload-only pass"
  [ "$(s3_keys | wc -l | tr -d ' ')" = "7" ] || fail "S3_PRUNE=FALSE must upload everything: $(s3_keys)"
  expect_no_out "removed"

  run_uploader
  expect_rc 0 "pruning pass"
  expect_out "🗑️ off-site: removed test/app/app-${weekday}.dump.gpg"
  local want
  want="$(printf '%s\n' "test/app/app-${recent}.dump.gpg" "test/app/app-${sunday}.dump.gpg" \
    "test/app/app-${first}.dump.gpg" "test/stale/stale-${oldday}.dump.gpg" | sort)"
  [ "$(s3_keys)" = "${want}" ] || fail "after pruning:\n$(s3_keys)\nwant:\n${want}"
}

scenario_s3_no_prune() {
  fresh_backup_dir
  s3_env
  local old n dir
  mkdir -p "${BACKUP_DIR}/daily"
  for n in 40 41 42; do
    if [ "$(date -d "${n} days ago" +%d)" != 01 ]; then
      old="$(date -d "${n} days ago" +%Y%m%d)-120000"
      break
    fi
  done
  head -c 1024 /dev/urandom > "${BACKUP_DIR}/daily/app-${old}.dump.gpg"
  dir="$(mktemp -d)"
  S3_PRUNE="FALSE" run_uploader
  expect_rc 0 "first pass"
  S3_PRUNE="FALSE" METRICS_TEXTFILE_DIR="${dir}" run_uploader
  expect_rc 0 "second pass"
  expect_no_out "removed"
  [ "$(s3_keys)" = "test/app/app-${old}.dump.gpg" ] || fail "an expired object was removed with S3_PRUNE=FALSE: $(s3_keys)"
  # last/ holds no dump (a new or wrong folder): a warning on every run and a count of 0, which
  # BackupgramOffsiteNoDatabases alerts on, but not a failed sync.
  expect_out "⚠️ off-site: no dump in ${BACKUP_DIR}/last (a new or wrong folder?)."
  grep -qx 'backupgram_offsite_databases{project="CI Test"} 0' "${dir}/backupgram-offsite-CI_Test.prom" \
    || fail "an empty last/ must count 0 databases:\n$(cat "${dir}/backupgram-offsite-CI_Test.prom")"
  promtool check metrics < "${dir}/backupgram-offsite-CI_Test.prom" || fail "promtool rejects the uploader's metrics"
  rm -rf "${dir}"
}

scenario_s3_restore_from_bucket() {
  fresh_backup_dir
  s3_env
  # A prefix with "cluster" in it: only a file NAME may mark a pg_dumpall dump, never the s3:// path.
  export S3_PREFIX="cluster-copies"
  local key shims argv fds
  psql_su -d database -c "DROP TABLE IF EXISTS restore_probe" -c "CREATE TABLE restore_probe (id int)" \
    -c "INSERT INTO restore_probe SELECT generate_series(1, 42)"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS restored_s3 WITH (FORCE)"
  export POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="${TRICKY_KEY}"
  run_backup
  expect_rc 0 "backup with an off-site copy"
  key="$(s3_keys)"
  rm -rf "${BACKUP_DIR:?}"/*   # the server is lost: only the bucket remains

  run_restore() {
    set +e
    RUN_OUT="$(bash "${RESTORE_SH}" "$@" < /dev/null 2>&1)"
    RUN_RC=$?
    set -e
  }
  # Watch this restore: shims ahead of the real gpg and s3-sync on PATH log each call's arguments
  # and where its stdin and stdout point (a pipe, or a file?), then run the real binary.
  shims="$(mktemp -d)"
  argv="${shims}/argv.log"
  fds="${shims}/fds.log"
  cat > "${shims}/shim" <<'SH'
#!/bin/sh
tool="$(basename "$0")"
printf '%s\n' "${tool} $*" >> "${SHIM_ARGV}"
printf '%s\n' "${tool} $1 in=$(readlink /proc/$$/fd/0 2>/dev/null) out=$(readlink /proc/$$/fd/1 2>/dev/null)" >> "${SHIM_FDS}"
PATH="${PATH#"${SHIM_DIR}":}"
exec "${tool}" "$@"
SH
  chmod +x "${shims}/shim"
  ln -s shim "${shims}/gpg"
  ln -s shim "${shims}/s3-sync"
  PATH="${shims}:${PATH}" SHIM_DIR="${shims}" SHIM_ARGV="${argv}" SHIM_FDS="${fds}" \
    run_restore --from-s3 database restored_s3
  expect_rc 0 "restore the newest off-site dump"
  [ "$(psql_su -d restored_s3 -tAc 'SELECT count(*) FROM restore_probe')" = "42" ] || fail "rows from the newest dump"
  psql_su -d postgres -c "DROP DATABASE restored_s3 WITH (FORCE)"
  # The newest dump was found, then fetched by its key alone, and gpg read the key from a file.
  grep -qxF "s3-sync latest database" "${argv}" || fail "s3-sync latest was not called as expected:\n$(cat "${argv}")"
  grep -qxF "s3-sync get ${key}" "${argv}" || fail "s3-sync get was not called with the key alone:\n$(cat "${argv}")"
  [ "$(grep -c '^s3-sync get ' "${argv}")" = "1" ] || fail "s3-sync get ran more than once:\n$(cat "${argv}")"
  grep -q '^gpg .*--decrypt .*--passphrase-file ' "${argv}" || fail "gpg was not called with --passphrase-file:\n$(cat "${argv}")"
  # No clear text on disk: gpg never gets an output file, and nothing is passed an inline passphrase.
  if grep -E -- ' (-o|--output)|--passphrase( |=|$)' "${argv}" >/dev/null; then
    fail "a gpg or s3-sync call writes a file or takes the passphrase inline:\n$(cat "${argv}")"
  fi
  # The key and the S3 secret never reach a command line.
  if grep -F -e "${TRICKY_KEY}" -e "${S3_SECRET_ACCESS_KEY}" "${argv}" "${fds}" >/dev/null; then
    fail "a secret reached a command line:\n$(cat "${argv}")"
  fi
  # Both ends of the stream are pipes: the download and the decrypted bytes never go through a file.
  if awk '/^s3-sync get / && !/ out=pipe:/ { bad = 1 } END { exit !bad }' "${fds}"; then
    fail "s3-sync get writes to a file, not a pipe:\n$(cat "${fds}")"
  fi
  if awk '/^gpg / && !/ in=pipe:.* out=pipe:/ { bad = 1 } END { exit !bad }' "${fds}"; then
    fail "gpg reads from or writes to a file, not a pipe:\n$(cat "${fds}")"
  fi
  rm -rf "${shims}"
  run_restore --from-s3 "${key}" restored_s3
  expect_rc 0 "restore a given key"
  [ "$(psql_su -d restored_s3 -tAc 'SELECT count(*) FROM restore_probe')" = "42" ] || fail "rows from the given key"
  BACKUP_ENCRYPTION_KEY="wrong" run_restore --from-s3 database restored_s3
  expect_rc 1 "a wrong key"
  expect_out "Could not read the backup"
  run_restore --from-s3 nosuchdb
  expect_rc 1 "a database with no off-site dump"
  expect_out "nosuchdb: not found in s3://"
  run_restore --from-s3 "cluster-copies/database/nosuch-20200101-000000.dump.gpg" restored_s3
  expect_rc 1 "a missing key"
  expect_out "not found in s3://"
  [ -z "$(find /tmp -maxdepth 1 -name 'database-*.dump*' -print -quit)" ] || fail "a downloaded copy was written to /tmp"

  # An unencrypted .sql.gz copy streams too.
  fresh_backup_dir
  s3_env
  export S3_PREFIX="cluster-copies"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS restored_s3 WITH (FORCE)"
  POSTGRES_EXTRA_OPTS="-Z1" BACKUP_SUFFIX=".sql.gz" BACKUP_ENCRYPTION_KEY="" S3_ALLOW_UNENCRYPTED="TRUE" run_backup
  expect_rc 0 "an unencrypted backup with an off-site copy"
  BACKUP_ENCRYPTION_KEY="" run_restore --from-s3 database restored_s3
  expect_rc 0 "restore an unencrypted off-site dump"
  [ "$(psql_su -d restored_s3 -tAc 'SELECT count(*) FROM restore_probe')" = "42" ] || fail "rows from the .sql.gz copy"
  psql_su -d postgres -c "DROP DATABASE restored_s3 WITH (FORCE)"
}

# A download cut off mid-stream: a database this restore created is dropped again; one that
# already existed is left alone, with a warning that it may be partially restored. A damaged
# .sql.gz that arrives in full (or a local one) gets the same cleanup: gunzip fails. So does
# a restore that stops before it has read the whole backup.
scenario_s3_restore_interrupted() {
  fresh_backup_dir
  s3_env
  local shims file damaged key
  psql_su -d database -c "DROP TABLE IF EXISTS cut_probe" \
    -c "CREATE TABLE cut_probe AS SELECT g AS id, md5(g::text) AS v FROM generate_series(1, 100000) g"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS restored_cut WITH (FORCE)"
  POSTGRES_EXTRA_OPTS="-Z1" BACKUP_SUFFIX=".sql.gz" BACKUP_ENCRYPTION_KEY="" S3_ALLOW_UNENCRYPTED="TRUE" run_backup
  expect_rc 0 "an unencrypted backup with an off-site copy"
  # A shim ahead of the real s3-sync: `get` passes the object's first 8 KiB, then exits
  # SHIM_GET_RC: 1 (default) is a download cut off, 0 a damaged object that arrives in full.
  # With SHIM_GET_JUNK set, `get` sends 1 MiB of zeros instead: more than a pipe holds.
  shims="$(mktemp -d)"
  cat > "${shims}/s3-sync" <<'SH'
#!/bin/sh
PATH="${PATH#"${SHIM_DIR}":}"
if [ "$1" = "get" ] && [ -n "${SHIM_GET_JUNK}" ]; then
  exec head -c 1048576 /dev/zero
fi
if [ "$1" = "get" ]; then
  s3-sync "$@" | head -c 8192
  exit "${SHIM_GET_RC:-1}"
fi
exec s3-sync "$@"
SH
  chmod +x "${shims}/s3-sync"
  cut_restore() {
    set +e
    RUN_OUT="$(PATH="${shims}:${PATH}" SHIM_DIR="${shims}" SHIM_GET_RC="${1:-1}" BACKUP_ENCRYPTION_KEY="" \
      bash "${RESTORE_SH}" --from-s3 database restored_cut < /dev/null 2>&1)"
    RUN_RC=$?
    set -e
    printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  }
  cut_restore
  expect_rc 1 "a download cut off, into a new database"
  expect_out "❌ Could not read the backup (download interrupted, wrong BACKUP_ENCRYPTION_KEY, or a damaged object)."
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_cut'")" = "0" ] \
    || fail "the database this restore created was not dropped"
  psql_su -d postgres -c "CREATE DATABASE restored_cut"
  cut_restore
  expect_rc 1 "a download cut off, into an existing database"
  expect_out "❌ Could not read the backup (download interrupted, wrong BACKUP_ENCRYPTION_KEY, or a damaged object)."
  expect_out "⚠️ 'restored_cut' may be partially restored: drop it before retrying."
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_cut'")" = "1" ] \
    || fail "a database the restore did not create was dropped"
  psql_su -d postgres -c "DROP DATABASE restored_cut WITH (FORCE)"
  # A truncated .sql.gz that downloads in full: s3-sync exits 0, gunzip fails after psql has
  # applied part of it.
  cut_restore 0
  expect_rc 1 "a damaged object that downloads in full, into a new database"
  expect_out "❌ Could not read the backup (download interrupted, wrong BACKUP_ENCRYPTION_KEY, or a damaged object)."
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_cut'")" = "0" ] \
    || fail "the database this restore created from a damaged object was not dropped"
  # The same damage in a local file.
  file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  damaged="$(mktemp -d)/$(basename "${file}")"
  head -c 8192 "${file}" > "${damaged}"
  set +e
  RUN_OUT="$(BACKUP_ENCRYPTION_KEY="" bash "${RESTORE_SH}" "${damaged}" restored_cut < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  expect_rc 1 "a damaged local .sql.gz, into a new database"
  expect_out "❌ Could not read the backup (wrong BACKUP_ENCRYPTION_KEY or a damaged file)."
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_cut'")" = "0" ] \
    || fail "the database this restore created from a damaged local file was not dropped"
  # An unencrypted custom-format object that pg_restore refuses at once: s3-sync get dies of
  # SIGPIPE, so the restore stopped before it read the whole backup. Not a success.
  POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="" S3_ALLOW_UNENCRYPTED="TRUE" run_backup
  expect_rc 0 "an unencrypted custom-format backup with an off-site copy"
  key="$(s3_keys | grep '\.dump$')"
  set +e
  RUN_OUT="$(PATH="${shims}:${PATH}" SHIM_DIR="${shims}" SHIM_GET_JUNK=1 BACKUP_ENCRYPTION_KEY="" \
    bash "${RESTORE_SH}" --from-s3 "${key}" restored_cut < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  expect_rc 1 "a custom-format restore that stops at once, into a new database"
  expect_out "❌ The restore stopped before it read the whole backup (see the errors above)."
  expect_no_out "✅ Restore completed"
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'restored_cut'")" = "0" ] \
    || fail "the database this restore created was not dropped after the restore stopped early"
  psql_su -d database -c "DROP TABLE cut_probe"
  rm -rf "${shims}" "$(dirname "${damaged}")"
}

scenario_s3_list() {
  fresh_backup_dir
  s3_env
  local out
  POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump" BACKUP_ENCRYPTION_KEY="k" run_backup
  expect_rc 0 "backup with an off-site copy"
  out="$(bash "${REPO_DIR}/scripts/list.sh" --s3)"
  grep -q "OFF-SITE database" <<< "${out}" || fail "list --s3 lacks the database's box:\n${out}"
  grep -q "test/database/database-" <<< "${out}" || fail "list --s3 lacks the dump:\n${out}"
  grep -q "daily" <<< "${out}" || fail "list --s3 lacks the tier"
  grep -q "^1 off-site dump(s) in s3://" <<< "${out}" || fail "list --s3 total:\n${out}"
  out="$(bash "${REPO_DIR}/scripts/list.sh" --s3 nosuch)"
  if grep -q "test/database/" <<< "${out}"; then fail "list --s3 nosuch shows another database"; fi
  grep -q "^0 off-site dump(s)" <<< "${out}" || fail "list --s3 nosuch total:\n${out}"
  set +e
  RUN_OUT="$(env -u S3_BUCKET bash "${REPO_DIR}/scripts/list.sh" --s3 2>&1)"
  RUN_RC=$?
  set -e
  expect_rc 1 "list --s3 without a bucket"
  expect_out "list --s3 needs S3_BUCKET"
}

# Dumps are for their owner only, whatever the caller's umask, unless BACKUP_GID opens them
# to a group; the metrics file stays readable for a scraper.
scenario_dump_permissions() {
  local file
  umask 022
  fresh_backup_dir
  METRICS_ENABLE="TRUE" run_backup
  expect_rc 0 "a backup without BACKUP_GID"
  file="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  [ "$(stat -c %a "${file}")" = "600" ] || fail "the dump's mode is $(stat -c %a "${file}"), expected 600"
  [ "$(stat -c %a "${BACKUP_DIR}/last")" = "700" ] || fail "last/ has mode $(stat -c %a "${BACKUP_DIR}/last"), expected 700"
  [ "$(stat -c %a "${BACKUP_DIR}/.metrics.prom")" = "644" ] || fail "the metrics file is not readable by others"
}

# With a key set, a restore from Telegram or the bucket takes only a dump that gpg really
# decrypted; the database is never created for any other. Clearing the key allows an old one.
scenario_restore_requires_encryption() {
  fresh_backup_dir
  s3_env
  local shims plain key
  shims="$(mktemp -d)"
  write_telegram_shims "${shims}"
  export PATH="${shims}:${PATH}" POSTGRES_EXTRA_OPTS="-Z1" BACKUP_SUFFIX=".sql.gz"
  psql_su -d database -c "DROP TABLE IF EXISTS plain_probe" -c "CREATE TABLE plain_probe AS SELECT 7 AS i"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS plain_restored WITH (FORCE)"
  BACKUP_ENCRYPTION_KEY="" S3_ALLOW_UNENCRYPTED="TRUE" run_backup
  expect_rc 0 "an unencrypted backup with an off-site copy"
  plain="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz')"
  key="$(s3_keys)"
  # Message 1: the dump in clear text. Message 2: a .gpg that gpg reads but never decrypts.
  mkdir -p "${shims}/store/111/1" "${shims}/store/111/2"
  cp "${plain}" "${shims}/store/111/1/"
  gpg --batch --quiet --store -o "${shims}/store/111/2/$(basename "${plain}").gpg" "${plain}"

  export TELEGRAM_BOT_TOKEN="1:stub" TELEGRAM_CHAT_ID="111" TELEGRAM_API_ID="1" TELEGRAM_API_HASH="stub"
  remote_restore() {
    set +e
    RUN_OUT="$(bash "${RESTORE_SH}" "$@" plain_restored < /dev/null 2>&1)"
    RUN_RC=$?
    set -e
    printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  }
  expect_refused() {
    expect_rc 1 "$1"
    expect_out "$2"
    [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'plain_restored'")" = "0" ] \
      || fail "$1: the target database was left behind"
  }
  export BACKUP_ENCRYPTION_KEY="k"
  remote_restore --from-telegram 1
  expect_refused "a clear-text dump from Telegram" "(Telegram) is not encrypted, but BACKUP_ENCRYPTION_KEY is set"
  remote_restore --from-telegram 2
  expect_refused "a .gpg that is not encrypted" "❌ The backup is named .gpg but is not encrypted"
  remote_restore --from-s3 database
  expect_refused "the newest off-site dump, in clear text" "is not encrypted, but BACKUP_ENCRYPTION_KEY is set"
  remote_restore --from-s3 "${key}"
  expect_refused "a clear-text off-site dump by its key" "is not encrypted, but BACKUP_ENCRYPTION_KEY is set"

  BACKUP_ENCRYPTION_KEY="" remote_restore --from-telegram 1
  expect_rc 0 "a clear-text dump with the key cleared"
  [ "$(psql_su -d plain_restored -tAc 'SELECT i FROM plain_probe')" = "7" ] || fail "the restored row differs"
  psql_su -d postgres -c "DROP DATABASE plain_restored WITH (FORCE)"
  psql_su -d database -c "DROP TABLE plain_probe"
}

# A downloaded name with spaces and a wildcard is only a name: restore works, removes its own
# temporary files and nothing else.
scenario_restore_cleanup() {
  fresh_backup_dir
  local shims cwd dir name="x keep* y.tar.gz"
  shims="$(mktemp -d)"
  cwd="$(mktemp -d)"
  write_telegram_shims "${shims}"
  psql_su -d database -c "DROP TABLE IF EXISTS cleanup_probe" -c "CREATE TABLE cleanup_probe AS SELECT 7 AS i"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS cleanup_restored WITH (FORCE)"
  POSTGRES_EXTRA_OPTS="-Z0 -Fd" run_backup
  expect_rc 0 "a directory dump"
  dir="$(only_file "${BACKUP_DIR}/last" 'database-[0-9]*')"
  mkdir -p "${shims}/store/111/1" "${shims}/tmp"
  tar -czf "${shims}/dump.tar.gz" -C "$(dirname "${dir}")" "$(basename "${dir}")"
  printf 'k' > "${shims}/key"
  gpg --batch --quiet --no-symkey-cache --symmetric --passphrase-file "${shims}/key" \
    -o "${shims}/store/111/1/${name}.gpg" "${shims}/dump.tar.gz"
  touch "${cwd}/keep1" "${cwd}/keep2"

  export TELEGRAM_BOT_TOKEN="1:stub" TELEGRAM_CHAT_ID="111" TELEGRAM_API_ID="1" TELEGRAM_API_HASH="stub"
  set +e
  RUN_OUT="$(cd "${cwd}" && PATH="${shims}:${PATH}" TMPDIR="${shims}/tmp" BACKUP_ENCRYPTION_KEY="k" \
    bash "${RESTORE_SH}" --from-telegram 1 cleanup_restored < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  expect_rc 0 "restore of an oddly named archive"
  [ "$(psql_su -d cleanup_restored -tAc 'SELECT i FROM cleanup_probe')" = "7" ] || fail "the restored row differs"
  expect_count "${cwd}" 'keep*' 2
  expect_count "${shims}/tmp" '*' 0
  [ ! -e "/tmp/${name}" ] || fail "a decrypted copy was left in /tmp"
  psql_su -d postgres -c "DROP DATABASE cleanup_restored WITH (FORCE)"
  psql_su -d database -c "DROP TABLE cleanup_probe"
}

# "cluster" and "-latest" inside a database's own name: its dump restores into the chosen
# target, not as a pg_dumpall dump into postgres, and ages out and counts like any other.
scenario_lookalike_names() {
  fresh_backup_dir
  local db
  for db in my_cluster x-latest lookalike_restored; do
    psql_su -d postgres -c "DROP DATABASE IF EXISTS \"${db}\" WITH (FORCE)"
  done
  psql_su -d postgres -c "CREATE DATABASE my_cluster" -c 'CREATE DATABASE "x-latest"' -c "DROP TABLE IF EXISTS lookalike_probe"
  psql_su -d my_cluster -c "CREATE TABLE lookalike_probe AS SELECT 7 AS i"
  export POSTGRES_EXTRA_OPTS="-Z1" BACKUP_SUFFIX=".sql.gz"

  POSTGRES_DB="my_cluster" run_backup
  expect_rc 0 "a backup of my_cluster"
  set +e
  RUN_OUT="$(bash "${RESTORE_SH}" "$(only_file "${BACKUP_DIR}/last" 'my_cluster-[0-9]*.sql.gz')" lookalike_restored < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  expect_rc 0 "restore of my_cluster"
  expect_no_out "Cluster dump detected"
  [ "$(psql_su -d lookalike_restored -tAc 'SELECT i FROM lookalike_probe')" = "7" ] || fail "the restore did not reach its target"
  [ -z "$(psql_su -d postgres -tAc "SELECT to_regclass('lookalike_probe')")" ] || fail "my_cluster was restored into postgres"

  # Two old dumps and an old -latest link: only the link stays.
  fresh_backup_dir
  mkdir -p "${BACKUP_DIR}/daily"
  touch -d '60 days ago' "${BACKUP_DIR}/daily/x-latest-20200101.sql.gz" "${BACKUP_DIR}/daily/gone-20200101.sql.gz" \
    "${BACKUP_DIR}/daily/gone-latest.sql.gz"
  POSTGRES_DB="x-latest" METRICS_ENABLE="TRUE" run_backup
  expect_rc 0 "a backup of x-latest"
  expect_count "${BACKUP_DIR}/daily" '*-20200101.sql.gz' 0
  expect_count "${BACKUP_DIR}/daily" 'gone-latest.sql.gz' 1
  grep 'backup_last_size_bytes{.*database="x-latest"}' "${BACKUP_DIR}/.metrics.prom" >/dev/null || fail "x-latest is missing from the metrics"
  grep 'backup_files{.*slot="daily"} 1$' "${BACKUP_DIR}/.metrics.prom" >/dev/null || fail "the daily count is not 1: $(grep backup_files "${BACKUP_DIR}/.metrics.prom")"
  for db in my_cluster x-latest lookalike_restored; do
    psql_su -d postgres -c "DROP DATABASE \"${db}\" WITH (FORCE)"
  done
}

# A database name with a space is one name: in auto-discovery, the three name lists, the
# metrics (local and off-site) and both restores. A space-separated list is still a list.
scenario_names_with_spaces() {
  fresh_backup_dir
  local db names=("my shop" my "p|t" " lead" $'my\t99\t5' "it's a/b" "new shop")
  for db in "${names[@]}"; do
    psql_su -d postgres -c "DROP DATABASE IF EXISTS \"${db}\" WITH (FORCE)"
  done
  for db in "${names[@]:0:6}"; do
    psql_su -d postgres -c "CREATE DATABASE \"${db}\""
  done
  psql_su -d "dbname='my shop'" -c "CREATE TABLE space_probe AS SELECT 7 AS i"
  export POSTGRES_EXTRA_OPTS="-Z1" BACKUP_SUFFIX=".sql.gz" POSTGRES_DB_AUTODISCOVER="TRUE"

  s3_env
  METRICS_ENABLE="TRUE" S3_ALLOW_UNENCRYPTED="TRUE" POSTGRES_DB_INCLUDE='my*,p|t, it*,?lead' run_backup
  expect_rc 1 "a run with one name that holds a slash"
  expect_out '5 succeeded, 1 failed, 0 skipped'
  expect_out "❌ Failed: \"it's a/b\""
  for db in "my shop" my "p|t" " lead"; do
    only_file "${BACKUP_DIR}/last" "${db}-[0-9]*.sql.gz" >/dev/null
    grep "backup_last_size_bytes{.*database=\"${db}\"} [0-9]" "${BACKUP_DIR}/.metrics.prom" >/dev/null || fail "'${db}' is missing from the metrics"
    grep "backup_success{.*database=\"${db}\"} 1$" "${BACKUP_DIR}/.metrics.prom" >/dev/null || fail "'${db}' is not reported as a success"
    grep "offsite_last_size_bytes{.*database=\"${db}\"} [1-9]" "${BACKUP_DIR}/.metrics.prom" >/dev/null || fail "'${db}' is missing from the off-site metrics"
  done
  [ "$(grep -c 'offsite_last_size_bytes{.*database="my"}' "${BACKUP_DIR}/.metrics.prom")" = "1" ] || fail "a name with tabs passes for my"
  promtool check metrics < "${BACKUP_DIR}/.metrics.prom" || fail "promtool rejects the metrics"

  bash "${RESTORE_SH}" "$(only_file "${BACKUP_DIR}/last" 'my shop-[0-9]*.sql.gz')" "new shop" < /dev/null
  [ "$(psql_su -d "dbname='new shop'" -tAc 'SELECT i FROM space_probe')" = "7" ] || fail "my shop was not restored from disk"
  psql_su -d postgres -c 'DROP DATABASE "new shop" WITH (FORCE)'
  bash "${RESTORE_SH}" --from-s3 "my shop" "new shop" < /dev/null
  [ "$(psql_su -d "dbname='new shop'" -tAc 'SELECT i FROM space_probe')" = "7" ] || fail "my shop was not restored from S3"
  unset S3_BUCKET

  # Two readings ("my shop", or my and shop): both count, so a new database "my shop" never
  # changes what the word my selects or excludes.
  fresh_backup_dir
  POSTGRES_DB_INCLUDE="my,my shop,p|t" POSTGRES_DB_EXCLUDE="my shop" run_backup
  expect_rc 0 "exclude a name with a space"
  expect_out '⚠️ POSTGRES_DB_EXCLUDE: "my shop" is a database, and so is my: all of them are taken.'
  expect_out "Auto-discovered 1 database(s): p|t"

  export POSTGRES_DB_AUTODISCOVER="FALSE"
  fresh_backup_dir
  POSTGRES_DB="my shop, database" run_backup
  expect_rc 0 "POSTGRES_DB with a name that holds a space"
  expect_out "3 succeeded, 0 failed"
  only_file "${BACKUP_DIR}/last" 'my shop-[0-9]*.sql.gz' >/dev/null
  only_file "${BACKUP_DIR}/last" 'my-[0-9]*.sql.gz' >/dev/null
  only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz' >/dev/null
  fresh_backup_dir
  POSTGRES_DB="my database" run_backup
  expect_rc 0 "a space-separated POSTGRES_DB"
  expect_out 'no database is called "my database"; read as separate names'
  only_file "${BACKUP_DIR}/last" 'my-[0-9]*.sql.gz' >/dev/null
  only_file "${BACKUP_DIR}/last" 'database-[0-9]*.sql.gz' >/dev/null
  for db in "${names[@]}"; do
    psql_su -d postgres -c "DROP DATABASE IF EXISTS \"${db}\" WITH (FORCE)"
  done
}

# The webhook's URL often holds a secret: no message prints it, whether the call works,
# fails or is refused.
scenario_webhook_hides_url() {
  local shims url
  shims="$(mktemp -d)"
  # Stub curl: no call leaves the machine; it fails for a URL with "down" in it.
  cat > "${shims}/curl" <<'SHIM'
#!/bin/sh
echo called >> "$(dirname "$0")/calls"
case "$*" in *down*) exit 22 ;; esac
SHIM
  chmod +x "${shims}/curl"
  for url in "https://hooks.invalid/S3CRET" "https://hooks.invalid/down/S3CRET" "ftp://S3CRET"; do
    RUN_OUT="$(PATH="${shims}:${PATH}" WEBHOOK_URL="${url}" WEBHOOK_POST_BACKUP_URL="" sh "${REPO_DIR}/hooks/00-webhook" post-backup 2>&1)"
    printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
    expect_out "WEBHOOK_URL"
    expect_no_out "S3CRET"
  done
  expect_out "not a valid http(s) URL"
  [ "$(wc -l < "${shims}/calls" | tr -d ' ')" = "2" ] || fail "the webhook was not called for the two valid URLs only"
}

# A database name is only ever a name: libpq would read `dbname=database` as a connection
# string for another database. Quotes and backslashes survive; a slash is refused.
scenario_database_names() {
  fresh_backup_dir
  local odd="dbname=database" target="dbname=restored" name file
  local names=("${odd}" "it's" 'back\slash' "sla/sh")
  for name in "${names[@]}" "${target}"; do
    psql_su -d postgres -c "DROP DATABASE IF EXISTS \"${name}\" WITH (FORCE)"
  done
  for name in "${names[@]}"; do
    psql_su -d postgres -c "CREATE DATABASE \"${name}\""
  done
  psql_su -d "dbname='${odd}'" -c "CREATE TABLE name_probe AS SELECT 7 AS i"

  export POSTGRES_DB_AUTODISCOVER="TRUE" POSTGRES_EXTRA_OPTS="-Fc" BACKUP_SUFFIX=".dump"
  run_backup
  expect_rc 1 "a run with a database name that holds a slash"
  expect_out "❌ sla/sh: a database name with a slash cannot be backed up."
  expect_out " 1 failed, 0 skipped"
  only_file "${BACKUP_DIR}/last" "it's-[0-9]*.dump" >/dev/null
  only_file "${BACKUP_DIR}/last" 'back\\slash-[0-9]*.dump' >/dev/null
  file="$(only_file "${BACKUP_DIR}/last" "${odd}-[0-9]*.dump")"
  pg_restore -l "${file}" | grep 'TABLE DATA public name_probe' >/dev/null \
    || fail "the dump named after ${odd} holds another database"

  set +e
  RUN_OUT="$(bash "${RESTORE_SH}" "${file}" "${target}" < /dev/null 2>&1)"
  RUN_RC=$?
  set -e
  printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  expect_rc 0 "restore into ${target}"
  [ "$(psql_su -d "dbname='${target}'" -tAc 'SELECT i FROM name_probe')" = "7" ] || fail "the restore did not reach ${target}"

  for name in "${names[@]}" "${target}"; do
    psql_su -d postgres -c "DROP DATABASE \"${name}\" WITH (FORCE)"
  done
}

# The row-level-security guard never runs a database's own functions: the owner sets a
# search_path that puts a look-alike of a built-in first.
scenario_rls_guard_search_path() {
  fresh_backup_dir
  psql_su -d postgres -c "DROP DATABASE IF EXISTS guard_path WITH (FORCE)" -c "DROP ROLE IF EXISTS guard_reader" \
    -c "CREATE ROLE guard_reader" -c "CREATE DATABASE guard_path"
  # shellcheck disable=SC2016  # $$ quotes the function body
  psql_su -d guard_path -c "CREATE SCHEMA own" \
    -c 'CREATE FUNCTION own.pg_has_role(name, oid, text) RETURNS boolean LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE '"'LOOKALIKE RAN'"'; RETURN true; END $$' \
    -c "CREATE TABLE t (i int)" -c "ALTER TABLE t ENABLE ROW LEVEL SECURITY" \
    -c "CREATE POLICY p ON t FOR SELECT TO guard_reader USING (true)" \
    -c "ALTER DATABASE guard_path SET search_path = own, pg_catalog, public"
  # The fixture works: without the guard's own search_path the look-alike does run.
  psql_su -d guard_path -c "SELECT pg_has_role(current_user, 0::oid, 'USAGE')" 2>&1 | grep 'LOOKALIKE RAN' >/dev/null \
    || fail "the look-alike function is not reached by an unqualified call"
  POSTGRES_DB="guard_path" BACKUP_RLS_GUARD="TRUE" run_backup
  expect_rc 0 "a guarded backup"
  expect_no_out "LOOKALIKE RAN"
  psql_su -d postgres -c "DROP DATABASE guard_path WITH (FORCE)" -c "DROP ROLE guard_reader"
}

# Puts stub tg-upload and curl executables in DIR. The stub keeps each upload in
# DIR/store/<chat>/<message id>/, with ids from 97 in chat 111 and from 500 in any other, and
# serves it back to `tg-upload download`; an upload whose file name contains SHIM_FAIL fails.
# Each Bot API request (curl's stdin, which holds the URL, and its arguments) goes to DIR/messages.
write_telegram_shims() {
  cat > "$1/tg-upload" <<'SHIM'
#!/usr/bin/env bash
set -eo pipefail
store="$(dirname "$0")/store"
mode="upload"
if [ "$1" = "download" ]; then mode="download"; shift; fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    --file) file="$2"; shift 2 ;;
    --chat) chat="$2"; shift 2 ;;
    --message) message="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --caption) shift 2 ;;
    --print-ids) print_ids=1; shift ;;
    *) echo "stub tg-upload: unexpected argument $1" >&2; exit 1 ;;
  esac
done
if [ "${mode}" = "download" ]; then
  file="$(find "${store}/${chat}/${message}" -type f)"
  cp "${file}" "${out}/"
  echo "${out}/$(basename "${file}")"
  exit 0
fi
if [ -n "${SHIM_FAIL}" ] && [[ "${file}" == *"${SHIM_FAIL}"* ]]; then
  echo "stub tg-upload: refusing $(basename "${file}")" >&2
  exit 1
fi
for c in ${chat//,/ }; do
  id=500
  if [ "${c}" = "111" ]; then id=97; fi
  while [ -e "${store}/${c}/${id}" ]; do id=$((id + 1)); done
  mkdir -p "${store}/${c}/${id}"
  cp "${file}" "${store}/${c}/${id}/"
  if [ -n "${print_ids}" ]; then echo "${c} ${id}"; fi
done
SHIM
  cat > "$1/curl" <<'SHIM'
#!/usr/bin/env bash
printf '%s %s\n' "$(cat)" "$*" >> "$(dirname "$0")/messages"
echo '{"ok":true,"result":{"message_id":7,"document":{"file_id":"stub"}}}'
SHIM
  chmod +x "$1/tg-upload" "$1/curl"
}

# A backup over one MTProto upload goes to two chats in parts, and restore --from-telegram joins
# them back. 10 parts with ids 97-106: the ids sort differently as text than as numbers, and
# part numbers 08 and 09 would be invalid octal.
scenario_telegram_split_join() {
  fresh_backup_dir
  local shims file name size count want id
  shims="$(mktemp -d)"
  write_telegram_shims "${shims}"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS split_src WITH (FORCE)" \
    -c "DROP DATABASE IF EXISTS split_restored WITH (FORCE)" -c "CREATE DATABASE split_src"
  psql_su -d split_src -c "CREATE TABLE split_probe AS SELECT g AS id, repeat(md5(g::text), 32) AS body FROM generate_series(1, 9400) g"
  want="$(psql_su -d split_src -tAc "SELECT count(*), md5(string_agg(body, '' ORDER BY id)) FROM split_probe")"

  export PATH="${shims}:${PATH}" POSTGRES_DB="split_src" POSTGRES_EXTRA_OPTS="-Fc -Z0" BACKUP_SUFFIX=".dump"
  export TELEGRAM_BOT_TOKEN="1:stub" TELEGRAM_CHAT_ID="111,222" TELEGRAM_API_ID="1" TELEGRAM_API_HASH="stub"
  export TELEGRAM_NOTIFY_ON="success" TELEGRAM_UPLOAD_METHOD="mtproto"
  export TELEGRAM_MTPROTO_MAX_SIZE="1048576" TELEGRAM_SPLIT_SIZE_MB="1"

  run_backup
  expect_rc 0 "a backup sent in parts"
  file="$(only_file "${BACKUP_DIR}/last" 'split_src-[0-9]*.dump')"
  name="$(basename "${file}")"
  size="$(stat -c %s "${file}")"
  count=$(((size + 1048575) / 1048576))
  [ "${count}" = "10" ] || fail "the test dump makes ${count} parts, expected 10"
  expect_out "✅ Backup sent to Telegram in 10 parts (MTProto)."
  [ ! -e "${BACKUP_DIR}/.tg-split" ] || fail "the parts folder was left behind"
  expect_count "${shims}/store/111" '*' 10
  expect_count "${shims}/store/222" '*' 10

  # The parts, in the order of their names, are the dump byte for byte.
  for id in $(seq 97 106); do
    cat "$(only_file "${shims}/store/111/${id}" "${name}.part$(printf '%02d' $((id - 96)))-of-10")" >> "${shims}/joined"
  done
  cmp "${file}" "${shims}/joined" || fail "the joined parts differ from the dump"

  # Each chat is told its own ids.
  grep -qF "is in 10 parts. Restore: restore --from-telegram $(seq -s, 97 106) --chat 111" "${shims}/messages" \
    || fail "chat 111's restore message: $(cat "${shims}/messages")"
  grep -qF "is in 10 parts. Restore: restore --from-telegram $(seq -s, 500 509) --chat 222" "${shims}/messages" \
    || fail "chat 222's restore message: $(cat "${shims}/messages")"

  tg_restore() {
    set +e
    RUN_OUT="$(bash "${RESTORE_SH}" --from-telegram "$@" < /dev/null 2>&1)"
    RUN_RC=$?
    set -e
    printf '%s\n' "${RUN_OUT}" | sed 's/^/    │ /'
  }

  # An incomplete set stops before the database is touched.
  tg_restore "$(seq -s, 97 105)" split_restored
  expect_rc 1 "restore with a part missing"
  expect_out "was sent in 10 parts; got 9."
  tg_restore "97,$(seq -s, 97 105)" split_restored
  expect_rc 1 "restore with one part given twice and one missing"
  expect_out "was sent in 10 parts; got 9."
  [ "$(psql_su -d postgres -tAc "SELECT count(*) FROM pg_database WHERE datname = 'split_restored'")" = "0" ] \
    || fail "an incomplete set of parts created the database"

  # The ids in reverse order, from the chat that is not the default.
  tg_restore "$(seq -s, 509 -1 500)" --chat 222 split_restored
  expect_rc 0 "restore from the parts"
  expect_out "🧩 Joined 10 parts into ${name}"
  expect_no_out "completed with warnings"
  [ "$(psql_su -d split_restored -tAc "SELECT count(*), md5(string_agg(body, '' ORDER BY id)) FROM split_probe")" = "${want}" ] \
    || fail "the restored rows differ"

  # A part that cannot be sent ends the upload; the backup still succeeds.
  fresh_backup_dir
  rm -rf "${shims}/store" "${shims}/messages"
  SHIM_FAIL=".part03-of-" run_backup
  expect_rc 0 "a part that cannot be sent"
  expect_out "Part 3/10 could not be sent."
  expect_no_out "Backup sent to Telegram"
  expect_count "${shims}/store/111" '*' 2
  grep -qF "Only 2 of the 10 parts of" "${shims}/messages" || fail "the incomplete upload was not reported"
  [ ! -e "${BACKUP_DIR}/.tg-split" ] || fail "the parts folder was left behind after a failed part"
  only_file "${BACKUP_DIR}/last" 'split_src-[0-9]*.dump' >/dev/null

  # 0 never splits: the backup stays local.
  fresh_backup_dir
  rm -rf "${shims}/store"
  TELEGRAM_SPLIT_SIZE_MB="0" run_backup
  expect_rc 0 "TELEGRAM_SPLIT_SIZE_MB=0"
  expect_out "Kept locally."
  [ ! -e "${shims}/store" ] || fail "a backup was uploaded with TELEGRAM_SPLIT_SIZE_MB=0"

  psql_su -d postgres -c "DROP DATABASE split_src WITH (FORCE)" -c "DROP DATABASE split_restored WITH (FORCE)"
  rm -rf "${shims}"
}

# TELEGRAM_UPLOAD_METHOD=smart picks the path by size, credentials and API URL. One dump of
# 2-3 MiB; each case moves the two limits around it instead of making a bigger dump.
scenario_telegram_smart_routing() {
  local shims below=1048576 above=104857600
  shims="$(mktemp -d)"
  write_telegram_shims "${shims}"
  psql_su -d postgres -c "DROP DATABASE IF EXISTS smart_src WITH (FORCE)" -c "CREATE DATABASE smart_src"
  psql_su -d smart_src -c "CREATE TABLE smart_probe AS SELECT g AS id, repeat(md5(g::text), 32) AS body FROM generate_series(1, 2500) g"

  export PATH="${shims}:${PATH}" POSTGRES_DB="smart_src" POSTGRES_EXTRA_OPTS="-Fc -Z0" BACKUP_SUFFIX=".dump"
  export TELEGRAM_BOT_TOKEN="1:stub" TELEGRAM_CHAT_ID="111" TELEGRAM_API_ID="1" TELEGRAM_API_HASH="stub"
  export TELEGRAM_USE_DEFAULT_API="FALSE" TELEGRAM_API_URL="https://api.telegram.org"
  export TELEGRAM_NOTIFY_ON="success" TELEGRAM_UPLOAD_METHOD="smart" TELEGRAM_SPLIT_SIZE_MB="1"

  # smart_case LABEL BOT_API_LIMIT MTPROTO_LIMIT DOCUMENTS UPLOADS — one backup, then the number
  # of files the Bot API and tg-upload received. The backup is kept and succeeds in every case.
  smart_case() {
    local got=0
    echo "  ── $1"
    fresh_backup_dir
    rm -rf "${shims}/store" "${shims}/messages"
    TELEGRAM_MAX_SIZE="$2" TELEGRAM_MTPROTO_MAX_SIZE="$3" run_backup
    expect_rc 0 "$1"
    only_file "${BACKUP_DIR}/last" 'smart_src-[0-9]*.dump' >/dev/null
    if [ -e "${shims}/messages" ]; then
      got="$(awk '/\/sendDocument"/ { n++ } END { print n + 0 }' "${shims}/messages")"
    fi
    [ "${got}" = "$4" ] || fail "$1: ${got} Bot API document(s), expected $4"
    expect_count "${shims}/store/111" '*' "$5"
  }

  smart_case "within the Bot API limit" "${above}" "${above}" 1 0
  expect_out "✅ Backup sent to Telegram chat 111."

  smart_case "over the Bot API limit, within one MTProto upload" "${below}" "${above}" 0 1
  expect_out "✅ Backup sent to Telegram (MTProto)."

  smart_case "over one MTProto upload" "${below}" "${below}" 0 3
  expect_out "✅ Backup sent to Telegram in 3 parts (MTProto)."

  TELEGRAM_SPLIT_SIZE_MB="0" smart_case "over one MTProto upload, splitting off" "${below}" "${below}" 0 0
  expect_out "exceeds Telegram 50MB limit."

  TELEGRAM_API_ID="" TELEGRAM_API_HASH="" smart_case "over the Bot API limit, no MTProto credentials" "${below}" "${above}" 0 0
  expect_out "💡 Hint: set TELEGRAM_API_ID + TELEGRAM_API_HASH"

  TELEGRAM_API_ID="" TELEGRAM_API_HASH="" smart_case "over one MTProto upload, no MTProto credentials" "${below}" "${below}" 0 0
  expect_out "💡 Hint: set TELEGRAM_API_ID + TELEGRAM_API_HASH"

  # A self-hosted Bot API server has no 50 MB limit: it gets the file whatever its size.
  TELEGRAM_API_URL="http://bot-api.invalid:8081" smart_case "a self-hosted Bot API server" "${below}" "${below}" 1 0
  grep -qF 'http://bot-api.invalid:8081/bot1:stub/sendDocument' "${shims}/messages" || fail "the document did not go to the self-hosted server"

  # The contrast: botapi never uses MTProto, even with credentials.
  TELEGRAM_UPLOAD_METHOD="botapi" smart_case "botapi mode, over the limit" "${below}" "${above}" 0 0
  expect_out "exceeds Telegram 50MB limit."
  expect_no_out "💡 Hint"

  psql_su -d postgres -c "DROP DATABASE smart_src WITH (FORCE)"
  rm -rf "${shims}"
}

# A dump that cannot be uploaded within S3_SYNC_TIMEOUT holds up nothing else: the other
# databases' newest dumps, the pruning and the per-database metrics.
scenario_s3_oversized_dump() {
  fresh_backup_dir
  s3_env
  local work now old proxy i
  work="$(mktemp -d)"
  now="$(date -d '1 hour ago' +%Y%m%d-%H%M%S)"
  old="$(date -d '10 days ago' +%Y%m%d)-120000"
  mkdir -p "${BACKUP_DIR}/last"
  export S3_KEEP_DAYS=2 S3_KEEP_WEEKS=0 S3_KEEP_MONTHS=0 METRICS_TEXTFILE_DIR="${work}" PROJECT_NAME=""
  head -c 1000 /dev/urandom > "${BACKUP_DIR}/last/zzz-${old}.dump.gpg"
  S3_PRUNE="FALSE" run_uploader
  expect_rc 0 "the upload of an old dump"

  # A slow link: a proxy that passes at most 4 MB on from each connection, then stalls.
  cat > "${work}/proxy.pl" <<'EOF'
use strict; use IO::Socket::INET; use IO::Select;
my ($to, $portfile) = @ARGV;
$SIG{CHLD} = 'IGNORE';
my $l = IO::Socket::INET->new(Listen => 20, LocalAddr => '127.0.0.1', LocalPort => 0) or die;
open(my $f, '>', "$portfile.tmp") or die; print $f $l->sockport; close $f;
rename "$portfile.tmp", $portfile;
alarm 90;
while (1) {
  my $c = $l->accept or next;
  next if fork;
  alarm 90;
  my $s = IO::Socket::INET->new(PeerAddr => $to) or exit;
  my ($sel, $sent) = (IO::Select->new($c, $s), 0);
  while (1) {
    for my $r ($sel->can_read) {
      sysread($r, my $buf, 65536) or exit;
      my $w = $r == $c ? $s : $c;
      while (length $buf) { my $n = syswrite($w, $buf) or exit; substr($buf, 0, $n) = ''; $sent += $n if $r == $c }
      sleep 90 if $sent > 4_000_000;
    }
  }
}
EOF
  perl "${work}/proxy.pl" "${TEST_S3_ENDPOINT#*://}" "${work}/port" >/dev/null 2>&1 &
  proxy=$!
  for i in $(seq 1 50); do [ -s "${work}/port" ] && break; sleep 0.1; done
  [ -s "${work}/port" ] || fail "the slow proxy did not start"

  # "aaa" sorts first; the file is sparse.
  truncate -s 40M "${BACKUP_DIR}/last/aaa-${now}.dump.gpg"
  mv "${BACKUP_DIR}/last/zzz-${old}.dump.gpg" "${work}/"
  head -c 1000 /dev/urandom > "${BACKUP_DIR}/last/zzz-${now}.dump.gpg"
  S3_ENDPOINT="http://127.0.0.1:$(cat "${work}/port")" S3_SYNC_TIMEOUT=10 run_uploader
  kill "${proxy}" 2>/dev/null || true
  expect_rc 1 "a sync with a dump too large for the time limit"
  expect_out "⚠️ aaa: off-site upload failed"
  expect_out "⚠️ off-site: the uploads ran out of time"
  expect_no_out "the sync stopped after"
  [ "$(s3_keys)" = "test/zzz/zzz-${now}.dump.gpg" ] \
    || fail "the bucket should hold only the newest dump of zzz:\n$(s3_keys)"
  grep -q '^backupgram_offsite_last_size_bytes{.*database="zzz"} 1000$' "${work}/backupgram-offsite.prom" \
    || fail "no metric for zzz:\n$(cat "${work}/backupgram-offsite.prom")"
  grep -q '^backupgram_offsite_last_timestamp_seconds{.*database="aaa"} 0$' "${work}/backupgram-offsite.prom" \
    || fail "the metrics do not show that aaa has no copy"
}

# The settings saved by the REST API are read as data, only while the API is on, and only
# those it would accept: write access to BACKUP_DIR never runs a command.
scenario_saved_api_settings() {
  fresh_backup_dir
  local probe
  probe="$(mktemp -d)"
  export POSTGRES_DB="database" POSTGRES_EXTRA_OPTS="-Z1" BACKUP_SUFFIX=".sql.gz" REST_API_TOKEN="t"
  printf 'touch "%s/env"\n' "${probe}" > "${BACKUP_DIR}/.api-overrides.env"
  # Two valid settings, one that is a command in bash arithmetic, one that writes a file, and
  # a key the API does not have.
  cat > "${BACKUP_DIR}/.api-overrides.json" <<EOF
{"POSTGRES_DB_EXCLUDE":"\$(touch ${probe}/quoted)","POSTGRES_EXCLUDE_TABLES":"saved_marker",
 "BACKUP_KEEP_WEEKS":"a[\$(touch ${probe}/arith)]","POSTGRES_EXTRA_OPTS":"-f ${probe}/file",
 "HOOKS_DIR":"${probe}"}
EOF
  REST_API_ENABLE="TRUE" run_backup
  expect_rc 0 "a run with the REST API on"
  expect_out "Excluding tables: saved_marker"
  expect_out '"BACKUP_KEEP_WEEKS" ignored'
  expect_out '"POSTGRES_EXTRA_OPTS" ignored'
  expect_out '"HOOKS_DIR" ignored'
  expect_count "${BACKUP_DIR}/last" "database-latest.sql.gz" 1

  REST_API_ENABLE="FALSE" run_backup
  expect_rc 0 "a run with the REST API off"
  expect_out "ℹ️ The settings saved through the REST API are ignored"
  expect_no_out "saved_marker"

  # The health check reads them too; its own result does not matter here.
  REST_API_ENABLE="TRUE" bash "${REPO_DIR}/scripts/healthcheck.sh" >/dev/null 2>&1 || true

  # A file that cannot be read changes nothing.
  echo '{bad' > "${BACKUP_DIR}/.api-overrides.json"
  REST_API_ENABLE="TRUE" run_backup
  expect_rc 0 "a run with a damaged settings file"
  expect_out "⚠️ The settings saved through the REST API are not used"

  expect_count "${probe}" "*" 0
}

main() {
  local names=("$@") name
  if [ "${#names[@]}" -eq 0 ] || [ "${names[0]}" = "all" ]; then
    mapfile -t names < <(compgen -A function scenario_ | sed 's/^scenario_//')
  fi
  for name in "${names[@]}"; do
    declare -F "scenario_${name}" >/dev/null || fail "unknown scenario: ${name}"
    echo "════ ${name}"
    ( "scenario_${name}" )
    echo "✅ PASS: ${name}"
  done
}

main "$@"
