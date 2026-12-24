#!/usr/bin/env bash
set -Eeo pipefail

# Usage: restore.sh <backup_file> [target_database]
# Examples:
#   restore.sh /backups/last/mydb-20260416-143000.sql.gz
#   restore.sh /backups/last/mydb-20260416-143000.sql.gz.gpg
#   restore.sh /backups/last/mydb-20260416-143000.sql.gz mydb_restored
#   restore.sh /backups/daily/mydb-latest.sql.gz
#   restore.sh --from-s3 <database|key> [target_database]

# The real directory of this script: /restore.sh and /usr/local/bin/restore are symlinks.
SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
source "${SCRIPT_DIR}/env.sh"
# shellcheck source=scripts/lib/db.sh
source "${SCRIPT_DIR}/lib/db.sh"
# shellcheck source=scripts/lib/s3.sh
source "${SCRIPT_DIR}/lib/s3.sh"

BACKUP_DIR="${BACKUP_DIR:-/backups}"

# Downloaded and decrypted copies are for this user only.
umask 077

# Temp folders and the passphrase file, removed on exit.
TEMP_DIRS=()
KEYFILE=""
TG_TMPDIR=""
cleanup() {
  if [ "${#TEMP_DIRS[@]}" -gt 0 ]; then
    rm -rf -- "${TEMP_DIRS[@]}"
  fi
  if [ -n "${KEYFILE}" ]; then
    rm -f "${KEYFILE}"
  fi
  if [ -n "${TG_TMPDIR}" ]; then
    rm -rf "${TG_TMPDIR}"
  fi
  return 0
}
trap cleanup EXIT

# With a key set every backup is encrypted, so a clear-text dump from the chat or the bucket
# is not one of ours: anyone who can write there could have put it, and a restore runs the
# SQL inside. Exits 1 when NAME, found at SOURCE, is not a .gpg.
require_encrypted() {
  local name="$1" source="$2"
  if [ -z "${BACKUP_ENCRYPTION_KEY}" ] || [[ "${name}" == *.gpg ]]; then
    return 0
  fi
  echo "❌ ${name} (${source}) is not encrypted, but BACKUP_ENCRYPTION_KEY is set: refused, it may not be your backup." >&2
  echo "   To restore a dump from before encryption was on, clear the key for that one command: docker exec -it -e BACKUP_ENCRYPTION_KEY= <container> restore …" >&2
  exit 1
}

# --- Restore from the off-site bucket ---
# Usage: restore --from-s3 <database|key> [target_db]
# A database name restores its newest off-site dump; a key (it contains a /) that dump.
S3_KEY=""
if [ "$1" = "--from-s3" ]; then
  if [ -z "$2" ]; then
    echo "❌ Usage: restore --from-s3 <database|key> [target_db]" >&2
    exit 1
  fi
  if [ "${S3_SETTINGS_INVALID}" = "TRUE" ]; then
    echo "❌ restore --from-s3: an S3 setting is invalid (see above)." >&2
    exit 1
  fi
  if ! s3_enabled; then
    echo "❌ restore --from-s3 needs S3_BUCKET and its credentials." >&2
    exit 1
  fi
  if [[ "$2" == */* ]]; then
    S3_KEY="$2"
    if ! S3_LISTING="$(s3-sync ls)"; then
      echo "❌ Could not list $(s3_location)." >&2
      exit 1
    fi
    if ! S3_KEY="${S3_KEY}" awk -F'\t' '$1 == ENVIRON["S3_KEY"] { found = 1 } END { exit !found }' <<< "${S3_LISTING}"; then
      echo "❌ ${S3_KEY}: not found in $(s3_location)." >&2
      exit 1
    fi
  elif ! S3_KEY="$(s3-sync latest "$2")"; then
    echo "❌ $2: not found in $(s3_location)." >&2
    exit 1
  fi
  require_encrypted "$(basename "${S3_KEY}")" "$(s3_location)"
  echo "☁️ Restoring from s3://${S3_BUCKET}/${S3_KEY}"
  set -- "s3://${S3_BUCKET}/${S3_KEY}" "$3"
fi

# --- Restore directly from Telegram by message id ---
# Usage: restore --from-telegram <message_id>[,<message_id>...] [--chat <chat_id>] [--any-sender] [target_db]
# Only a file this bot sent is accepted; --any-sender takes any (a dump sent by an older bot).
# A backup over one MTProto upload was sent in parts (<name>.partNN-of-MM): pass every part's
# id, comma-separated in any order (the message after the parts lists them); the parts are
# joined back into the backup before the restore.
if [ "$1" = "--from-telegram" ]; then
  TG_MESSAGE_ID="$2"

  if ! [[ "${TG_MESSAGE_ID}" =~ ^[0123456789]+(,[0123456789]+)*$ ]]; then
    echo "❌ Usage: restore --from-telegram <message_id>[,<message_id>...] [--chat <chat_id>] [--any-sender] [target_db]" >&2
    exit 1
  fi

  shift 2
  TG_CHAT=""
  TG_ARGS=()
  while :; do
    case "$1" in
      --chat) TG_CHAT="$2"; shift 2 ;;
      --any-sender) TG_ARGS+=(--any-sender); shift ;;
      *) break ;;
    esac
  done
  TARGET_DB="$1"
  if [ -z "${TELEGRAM_API_ID}" ] || [ -z "${TELEGRAM_API_HASH}" ] || [ -z "${TELEGRAM_BOT_TOKEN}" ]; then
    echo "❌ Restore from Telegram requires TELEGRAM_API_ID, TELEGRAM_API_HASH, and TELEGRAM_BOT_TOKEN." >&2
    exit 1
  fi
  if ! command -v tg-upload >/dev/null 2>&1; then
    echo "❌ tg-upload binary not found; cannot download from Telegram." >&2
    exit 1
  fi

  # Default to the first configured chat (message ids are per-chat).
  if [ -z "${TG_CHAT}" ]; then
    read -ra _rft_chats <<< "${TELEGRAM_CHAT_IDS:-${TELEGRAM_CHAT_ID}}"
    TG_CHAT="${_rft_chats[0]}"
  fi
  if [ -z "${TG_CHAT}" ]; then
    echo "❌ No chat id available; set TELEGRAM_CHAT_ID or pass --chat." >&2
    exit 1
  fi

  TG_TMPDIR=$(mktemp -d)
  IFS=',' read -ra TG_IDS <<< "${TG_MESSAGE_ID}"
  # One download per id; a part (<name>.partNN-of-MM) goes to parts/, keyed by its number.
  declare -A TG_PARTS=()
  TG_PART_BASE="" TG_PART_COUNT=""
  mkdir -p "${TG_TMPDIR}/parts"
  for TG_ID in "${TG_IDS[@]}"; do
    echo "⬇️ Downloading backup from Telegram (message ${TG_ID}, chat ${TG_CHAT})..."
    # Capture inside the `if` condition: under `set -e` a bare `VAR=$(failing-cmd)`
    # assignment would abort before our friendly check runs; `if` conditions are exempt.
    if ! DOWNLOADED=$(tg-upload download --chat "${TG_CHAT}" --message "${TG_ID}" --out "${TG_TMPDIR}/parts" "${TG_ARGS[@]}"); then
      echo "❌ Failed to download backup from Telegram." >&2
      exit 1
    fi
    if [ -z "${DOWNLOADED}" ] || [ ! -f "${DOWNLOADED}" ]; then
      echo "❌ Downloaded file not found." >&2
      exit 1
    fi
    echo "✅ Downloaded: $(basename "${DOWNLOADED}")"
    if [[ "$(basename "${DOWNLOADED}")" =~ ^(.+)\.part([0123456789]+)-of-([0123456789]+)$ ]]; then
      if [ -n "${TG_PART_BASE}" ] && { [ "${BASH_REMATCH[1]}" != "${TG_PART_BASE}" ] || [ "$((10#${BASH_REMATCH[3]}))" -ne "${TG_PART_COUNT}" ]; }; then
        echo "❌ Message ${TG_ID} holds a part of another backup ($(basename "${DOWNLOADED}"))." >&2
        exit 1
      fi
      TG_PART_BASE="${BASH_REMATCH[1]}"
      TG_PART_COUNT="$((10#${BASH_REMATCH[3]}))"
      TG_PARTS[$((10#${BASH_REMATCH[2]}))]="${DOWNLOADED}"
    elif [ "${#TG_IDS[@]}" -gt 1 ]; then
      echo "❌ Message ${TG_ID} is a whole backup, not a part: pass several ids only for a backup sent in parts." >&2
      exit 1
    fi
  done
  if [ -n "${TG_PART_BASE}" ]; then
    if [ "${#TG_PARTS[@]}" -ne "${TG_PART_COUNT}" ] || [ "${#TG_IDS[@]}" -ne "${TG_PART_COUNT}" ]; then
      echo "❌ ${TG_PART_BASE} was sent in ${TG_PART_COUNT} parts; got ${#TG_PARTS[@]}. Pass every part's id (the message after the parts lists them)." >&2
      exit 1
    fi
    # Join in order, removing each part once appended (the disk holds the backup plus one part).
    DOWNLOADED="${TG_TMPDIR}/${TG_PART_BASE}"
    : > "${DOWNLOADED}"
    for ((TG_N = 1; TG_N <= TG_PART_COUNT; TG_N++)); do
      cat "${TG_PARTS[${TG_N}]}" >> "${DOWNLOADED}"
      rm -f "${TG_PARTS[${TG_N}]}"
    done
    echo "🧩 Joined ${TG_PART_COUNT} parts into ${TG_PART_BASE}"
  fi

  require_encrypted "$(basename "${DOWNLOADED}")" "Telegram"

  # Hand off to the normal restore flow by setting the positional args and
  # letting the existing logic below run against the downloaded file.
  set -- "${DOWNLOADED}" "${TARGET_DB}"
fi

BACKUP_FILE="$1"
TARGET_DB="$2"

# Interactive backup picker when no file specified
if [ -z "${BACKUP_FILE}" ]; then
  echo "────────────────────────────────────────"
  echo "  Available Backups"
  echo "────────────────────────────────────────"

  # Collect all backup files into a numbered list
  BACKUPS=()
  INDEX=0
  for SLOT in last daily weekly monthly; do
    SLOT_DIR="${BACKUP_DIR}/${SLOT}"
    [ ! -d "${SLOT_DIR}" ] && continue
    while IFS= read -r FILEPATH; do
      [ -z "${FILEPATH}" ] && continue
      INDEX=$((INDEX + 1))
      BACKUPS+=("${FILEPATH}")
      FILENAME=$(basename "${FILEPATH}")
      if [ -d "${FILEPATH}" ]; then
        SIZE=$(du -sh "${FILEPATH}" 2>/dev/null | cut -f1)
      else
        SIZE=$(du -h "${FILEPATH}" 2>/dev/null | cut -f1)
      fi
      MOD_DATE=$(date -r "${FILEPATH}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "unknown")
      printf "  [%2d] %-6s  %s  %s/%s\n" "${INDEX}" "${SIZE}" "${MOD_DATE}" "${SLOT}" "${FILENAME}"
    done < <(find "${SLOT_DIR}" -maxdepth 1 -mindepth 1 ! -name '.*' \( -type f -o -type d \) 2>/dev/null | sort -r)
  done

  if [ "${INDEX}" -eq 0 ]; then
    echo "  No backups found in ${BACKUP_DIR}"
    exit 1
  fi

  echo "────────────────────────────────────────"
  echo ""
  read -r -p "Select backup number [1-${INDEX}]: " SELECTION

  # Validate selection
  if ! [[ "${SELECTION}" =~ ^[0-9]+$ ]] || [ "${SELECTION}" -lt 1 ] || [ "${SELECTION}" -gt "${INDEX}" ]; then
    echo "❌ Invalid selection." >&2
    exit 1
  fi

  BACKUP_FILE="${BACKUPS[$((SELECTION - 1))]}"
  echo ""
  echo "Selected: ${BACKUP_FILE}"
  echo ""

  # Ask for optional target DB override
  read -r -p "Target database (leave empty to auto-detect): " TARGET_DB_INPUT
  if [ -n "${TARGET_DB_INPUT}" ]; then
    TARGET_DB="${TARGET_DB_INPUT}"
  fi
fi

if [ -z "${S3_KEY}" ] && [ ! -e "${BACKUP_FILE}" ]; then
  echo "❌ Backup file not found: ${BACKUP_FILE}" >&2
  exit 1
fi

# Extract database name from filename if target not specified
if [ -z "${TARGET_DB}" ]; then
  BASENAME=$(basename "${BACKUP_FILE}")
  # Strip the trailing suffixes (.gpg, .gz, .tar, .sql, .dump) and the date pattern
  TARGET_DB=$(echo "${BASENAME}" | sed -E 's/(\.(gpg|gz|tar|sql|dump))+$//; s/-(latest|[0-9]{8}(-[0-9]{6})?|[0-9]{6}|[0-9]{4}[0-9]{2})$//')
  if [ -z "${TARGET_DB}" ] || [ "${TARGET_DB}" = "cluster" ]; then
    echo "❌ Cannot determine target database from filename. Please specify it as the second argument." >&2
    exit 1
  fi
fi

echo "────────────────────────────────────────"
echo "Restore Details:"
echo "  Source: ${BACKUP_FILE}"
echo "  Target: ${TARGET_DB}@${PGHOST}:${PGPORT}"
echo "────────────────────────────────────────"

# Ask for confirmation — interactive (TTY) only. Non-interactive callers (the
# REST API, CI) have already confirmed and have no TTY to prompt on, so a blocking
# read would abort the restore under `set -e`.
if [ -t 0 ]; then
  echo ""
  echo "⚠️  This will restore data into database '${TARGET_DB}'."
  echo "    Existing data may be overwritten."
  echo ""
  read -r -p "Continue? [y/N] " CONFIRM
  if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
    echo "Restore cancelled."
    exit 0
  fi
fi

RESTORE_FILE="${BACKUP_FILE}"

# A pg_dumpall dump, told by the file name alone (never the folder, bucket or prefix):
# cluster-<date or latest><suffix>. A database may have "cluster" in its own name.
IS_CLUSTER="FALSE"
if [[ "$(basename "${BACKUP_FILE}")" =~ ^cluster-([0-9]{8}-[0-9]{6}|[0-9]{8}|[0-9]{6}|latest)([^0-9-].*)?$ ]]; then
  IS_CLUSTER="TRUE"
fi

# Whether this run created the target database, and whether the restore into it has begun.
CREATED_DB="FALSE"
RESTORING="FALSE"

# A restore that failed part-way may have restored part of the dump: a database this run
# created is dropped again; one that existed is left, with a warning. Exits 1.
abandon_restore() {
  if [ "${RESTORING}" = "TRUE" ]; then
    if [ "${IS_CLUSTER}" = "TRUE" ]; then
      echo "⚠️ The cluster may be partially restored: check its databases before retrying." >&2
    elif [ "${CREATED_DB}" = "TRUE" ]; then
      if dropdb -- "${TARGET_DB}"; then
        echo "🗑️ Dropped '${TARGET_DB}', which this restore had created."
      else
        echo "⚠️ Could not drop '${TARGET_DB}': it may be partially restored, drop it before retrying." >&2
      fi
    else
      echo "⚠️ '${TARGET_DB}' may be partially restored: drop it before retrying." >&2
    fi
  fi
  exit 1
}

# The backup could not be read: the wrong key, a damaged file, or (off-site) a download cut
# off.
unreadable_backup() {
  if [ -n "${S3_KEY}" ]; then
    echo "❌ Could not read the backup (download interrupted, wrong BACKUP_ENCRYPTION_KEY, or a damaged object)." >&2
  else
    echo "❌ Could not read the backup (wrong BACKUP_ENCRYPTION_KEY or a damaged file)." >&2
  fi
  abandon_restore
}

# Passes gpg's output on, but none of it when gpg did not decrypt anything: gpg also reads
# a .gpg file that was never encrypted, and exits 0. It writes its status (file $1) before
# the output that the status announces, so the first byte is the moment to look.
require_decrypted() {
  local status="$1" first="$1.first"
  dd bs=1 count=1 of="${first}" 2>/dev/null || return 1
  [ -s "${first}" ] || return 0    # no output: gpg's own exit code tells why
  if ! awk '$2 == "PLAINTEXT" { exit } $2 == "BEGIN_DECRYPTION" { ok = 1; exit } END { exit !ok }' "${status}"; then
    echo "❌ The backup is named .gpg but is not encrypted: refused, it may not be your backup." >&2
    return 1
  fi
  cat "${first}" -
}

# Decrypts FILE, or stdin without one, to stdout.
decrypt_backup() {
  local status="${GPG_DIR}/status"
  gpg --batch --quiet --no-symkey-cache --decrypt --status-file "${status}" --passphrase-file "${KEYFILE}" "$@" \
    | require_decrypted "${status}"
}

# Step 1: GPG-encrypted backups are decrypted with a passphrase file, never a
# command-line key. Custom-format and SQL dumps stream straight into the restore
# (no clear copy on disk); only a tar-archived directory dump needs a temp file.
STREAM_DECRYPT="FALSE"
if [[ "${RESTORE_FILE}" == *.gpg ]]; then
  if [ -z "${BACKUP_ENCRYPTION_KEY}" ]; then
    echo "❌ File is GPG-encrypted but BACKUP_ENCRYPTION_KEY is not set." >&2
    exit 1
  fi
  KEYFILE="$(mktemp)"
  printf '%s' "${BACKUP_ENCRYPTION_KEY}" > "${KEYFILE}"
  # Registered before gpg runs, so a failed or partial decrypt leaves no clear text behind.
  GPG_DIR="$(mktemp -d)"
  TEMP_DIRS+=("${GPG_DIR}")
  if [[ "${RESTORE_FILE%.gpg}" == *.tar.gz ]]; then
    echo "🔓 Decrypting backup..."
    # A fixed name: the backup's own name can come from a chat, and never makes a path here.
    DECRYPTED_FILE="${GPG_DIR}/backup.tar.gz"
    if ! decrypt_backup "${RESTORE_FILE}" > "${DECRYPTED_FILE}"; then
      unreadable_backup
    fi
    RESTORE_FILE="${DECRYPTED_FILE}"
  else
    echo "🔓 Decrypting backup into the restore stream..."
    STREAM_DECRYPT="TRUE"
  fi
fi
# An off-site dump always arrives as a stream.
if [ -n "${S3_KEY}" ]; then
  STREAM_DECRYPT="TRUE"
fi

# The backup's bytes on stdout: from the bucket and/or decrypted on the fly.
backup_stream() {
  if [ -n "${S3_KEY}" ]; then
    if [[ "${S3_KEY}" == *.gpg ]]; then
      s3-sync get "${S3_KEY}" | decrypt_backup
    else
      s3-sync get "${S3_KEY}"
    fi
  elif [ "${STREAM_DECRYPT}" = "TRUE" ]; then
    decrypt_backup "${RESTORE_FILE}"
  else
    cat "${RESTORE_FILE}"
  fi
}
# After a failed `backup_stream | … | <restore>` pipeline, called as
#   stream_failure "$?" "${PIPESTATUS[@]}"
# (both expanded in the same command, before either is reset). Every stage before the
# restore reads the backup: the stream (cat, gpg or s3-sync get) and gunzip.
# - One of them failing means the backup could not be read: exit 1 with a clear message.
#   That catches a damaged encrypted dump (gpg's integrity check) and a damaged .sql.gz
#   (gzip's checksum); damage in an unencrypted custom-format, tar or plain .sql stream
#   shows as pg_restore / psql errors, or as the stop below.
# - Else, one killed by SIGPIPE (141) means the restore stopped before it read the whole
#   backup: exit 1 too, with the same cleanup. The last stage
#   of decrypt_backup dies of it too, so an encrypted stream is told the same way.
#   pg_restore never reads a tar archive's tail (restore.sql and the end blocks), so the
#   tar branch below reads the rest of the stream after pg_restore: a complete restore is
#   never taken for a stop, and gpg still reaches its integrity check.
# - Else the restore's own failure is returned, for the caller to treat as fatal or as a
#   warning.
stream_failure() {
  local rc="$1" stopped="FALSE"
  shift
  while [ "$#" -gt 1 ]; do
    if [ "$1" -eq 141 ]; then
      stopped="TRUE"
    elif [ "$1" -ne 0 ]; then
      unreadable_backup
    fi
    shift
  done
  if [ "${stopped}" = "TRUE" ]; then
    echo "❌ The restore stopped before it read the whole backup (see the errors above)." >&2
    abandon_restore
  fi
  return "${rc}"
}
# Without .gpg, the name tells the format.
RESTORE_NAME="${RESTORE_FILE%.gpg}"

# Step 2: Handle directory format (possibly tar.gz archived)
if [[ "${RESTORE_FILE}" == *.tar.gz ]] && [ -f "${RESTORE_FILE}" ]; then
  echo "📦 Extracting tar.gz archive..."
  EXTRACT_DIR="$(mktemp -d)"
  TEMP_DIRS+=("${EXTRACT_DIR}")
  tar -xzf "${RESTORE_FILE}" -C "${EXTRACT_DIR}"
  RESTORE_FILE="${EXTRACT_DIR}/$(ls "${EXTRACT_DIR}" | head -1)"
fi

# Ensure the target database exists for per-database restores — plain pg_dump
# output contains no CREATE DATABASE. Cluster dumps (pg_dumpall) restore into
# 'postgres' and create their own databases, so they are skipped here.
if [ "${IS_CLUSTER}" != "TRUE" ]; then
  # Escape single quotes so the name is an inert SQL string literal (no injection),
  # and pass it to createdb after `--` so a name starting with '-' can't be a flag.
  TARGET_DB_SQL=${TARGET_DB//\'/\'\'}
  if ! psql -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '${TARGET_DB_SQL}'" | grep -q 1; then
    echo "📦 Target database '${TARGET_DB}' does not exist — creating it..."
    createdb -- "${TARGET_DB}"
    CREATED_DB="TRUE"
  fi
fi

# Step 3: Restore based on format
echo "🔄 Restoring ${TARGET_DB}..."
RESTORE_START=$(date +%s)
TARGET_CONN="$(db_conninfo "${TARGET_DB}")"
RESTORING="TRUE"

if [ -d "${RESTORE_FILE}" ]; then
  # Directory format backup
  echo "📂 Detected directory format backup."
  if ! pg_restore -d "${TARGET_CONN}" --clean --if-exists "${RESTORE_FILE}" 2>&1; then
    echo "⚠️ pg_restore completed with warnings (this is often normal for --clean on first restore)."
  fi
elif [[ "${RESTORE_NAME}" == *.sql.gz ]]; then
  # Compressed SQL dump — could be pg_dumpall (cluster) or pg_dump
  echo "📄 Detected compressed SQL dump."
  if [ "${IS_CLUSTER}" = "TRUE" ]; then
    echo "🌐 Cluster dump detected. Restoring all databases..."
    backup_stream | gunzip -c | psql -d postgres \
      || stream_failure "$?" "${PIPESTATUS[@]}" || exit $?
  else
    backup_stream | gunzip -c | psql -d "${TARGET_CONN}" \
      || stream_failure "$?" "${PIPESTATUS[@]}" || exit $?
  fi
elif [[ "${RESTORE_NAME}" == *.sql ]]; then
  # Plain SQL dump
  echo "📄 Detected plain SQL dump."
  backup_stream | psql -d "${TARGET_CONN}" \
    || stream_failure "$?" "${PIPESTATUS[@]}" || exit $?
elif [ "${STREAM_DECRYPT}" = "TRUE" ] && [[ "${RESTORE_NAME}" == *.tar ]]; then
  # Tar archive from gpg or the bucket: pg_restore leaves its tail unread (see
  # stream_failure), so the rest is read after it and pg_restore's status is kept.
  echo "📦 Attempting pg_restore (archive format)..."
  backup_stream | (
    if pg_restore -d "${TARGET_CONN}" --clean --if-exists 2>&1; then rc=0; else rc=$?; fi
    cat >/dev/null
    exit "${rc}"
  ) \
    || stream_failure "$?" "${PIPESTATUS[@]}" \
    || echo "⚠️ pg_restore completed with warnings."
elif [ "${STREAM_DECRYPT}" = "TRUE" ]; then
  # Custom-format archive from gpg or the bucket, straight into pg_restore
  echo "📦 Attempting pg_restore (archive format)..."
  backup_stream | pg_restore -d "${TARGET_CONN}" --clean --if-exists 2>&1 \
    || stream_failure "$?" "${PIPESTATUS[@]}" \
    || echo "⚠️ pg_restore completed with warnings."
else
  # Try pg_restore (custom/archive format)
  echo "📦 Attempting pg_restore (archive format)..."
  if ! pg_restore -d "${TARGET_CONN}" --clean --if-exists "${RESTORE_FILE}" 2>&1; then
    echo "⚠️ pg_restore completed with warnings."
  fi
fi

RESTORE_DURATION=$(( $(date +%s) - RESTORE_START ))

echo "────────────────────────────────────────"
echo "✅ Restore completed in ${RESTORE_DURATION}s: ${TARGET_DB}@${PGHOST}"
echo "────────────────────────────────────────"
