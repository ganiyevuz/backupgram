#!/usr/bin/env bash
set -Eeo pipefail

# The real directory of this script: /backup.sh and /usr/local/bin/backup are symlinks.
SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"

# Define the error handling function (HOOKS_DIR is overridden by the tests only)
HOOKS_DIR="${HOOKS_DIR:-/hooks}"
if [ -d "${HOOKS_DIR}" ]; then
  on_error(){
    run-parts -a "error" "${HOOKS_DIR}"
  }
  trap 'on_error' ERR
fi

source "${SCRIPT_DIR}/env.sh"
# shellcheck source=scripts/lib/db.sh
source "${SCRIPT_DIR}/lib/db.sh"
# shellcheck source=scripts/lib/layout.sh
source "${SCRIPT_DIR}/lib/layout.sh"
# shellcheck source=scripts/lib/dump.sh
source "${SCRIPT_DIR}/lib/dump.sh"
# shellcheck source=scripts/lib/discover.sh
source "${SCRIPT_DIR}/lib/discover.sh"
# shellcheck source=scripts/lib/rls_guard.sh
source "${SCRIPT_DIR}/lib/rls_guard.sh"
# shellcheck source=scripts/lib/metrics.sh
source "${SCRIPT_DIR}/lib/metrics.sh"
# shellcheck source=scripts/lib/s3.sh
source "${SCRIPT_DIR}/lib/s3.sh"

# One run at a time, across every container that shares BACKUP_DIR. A second run
# exits 75 (EX_TEMPFAIL) before touching anything: it would otherwise delete the
# running one's .part file.
exec 200>>"${BACKUP_DIR}/.lock"
if ! flock -n 200; then
  echo "⏳ Another backup run holds ${BACKUP_DIR}/.lock. Not started." >&2
  exit 75
fi

# One timestamp per run: every file this run writes carries the run's start time,
# and the weekly/monthly decisions use the same instant.
read -r STAMP RUN_DATE RUN_WEEK RUN_MONTH RUN_WEEKDAY RUN_DAY <<< "$(date '+%Y%m%d-%H%M%S %Y%m%d %G%V %Y%m %u %d')"
BACKUP_START_TIME=$(date +%s)

prepare_backup_dir
prepare_keyfile
detect_dump_format
# restore picks its method from the file name, so a tar dump needs a name ending in .tar.
if [ "${DUMP_FORMAT}" = "tar" ] && [[ "${BACKUP_SUFFIX}" != *.tar ]]; then
  echo "⚠️ POSTGRES_EXTRA_OPTS makes tar dumps (-Ft) but BACKUP_SUFFIX is '${BACKUP_SUFFIX}': end it in .tar so restore reads them as tar." >&2
fi

# Results per database, for the metrics
BACKUP_SUCCESS=0
BACKUP_FAILED=0
DBS=()
FAILED_DBS=()
DISCOVER_SKIPPED=()
declare -A DB_OK=() DB_SECONDS=()

# A run that stops before the databases: record it as failed, exit 1.
abort_run() {
  write_metrics 1 || echo "⚠️ Could not write the metrics." >&2
  exit 1
}

# A key promises encrypted backups: never write (or send) a dump in clear text instead.
if [ "${DUMP_FORMAT}" = "directory" ] && dump_encrypted; then
  echo "❌ Directory-format dumps (-Fd) cannot be encrypted, and BACKUP_ENCRYPTION_KEY is set. Use -Fc, or clear the key. Aborting backup." >&2
  abort_run
fi

# Pre-backup hook
if [ -d "${HOOKS_DIR}" ]; then
  run-parts -a "pre-backup" --exit-on-error "${HOOKS_DIR}"
fi

# Check database connectivity before starting
POSTGRES_CONNECT_TIMEOUT="${POSTGRES_CONNECT_TIMEOUT:-30}"
echo "Checking database connectivity (timeout: ${POSTGRES_CONNECT_TIMEOUT}s)..."
if ! pg_isready -h "${PGHOST}" -p "${PGPORT}" -U "${PGUSER}" -t "${POSTGRES_CONNECT_TIMEOUT}" -q 2>/dev/null; then
  echo "❌ Database is not reachable at ${PGHOST}:${PGPORT}. Aborting backup." >&2
  abort_run
fi
echo "✅ Database is reachable."

# The databases to back up (DBS): the whole cluster, auto-discovered (opt-in), or POSTGRES_DB.
# Runs only after connectivity is confirmed.
if [ "${POSTGRES_CLUSTER}" = "TRUE" ]; then
  if [ "${POSTGRES_DB_AUTODISCOVER}" = "TRUE" ]; then
    echo "ℹ️ Auto-discover ignored: cluster mode dumps the whole cluster via pg_dumpall."
  fi
  DBS=("cluster")
elif [ "${POSTGRES_DB_AUTODISCOVER}" = "TRUE" ]; then
  if ! discover_databases; then
    abort_run
  fi
else
  configured_databases
fi

# Check available disk space (default minimum: 100MB)
BACKUP_MIN_DISK_SPACE="${BACKUP_MIN_DISK_SPACE:-100}"
AVAILABLE_MB=$(df -m "${BACKUP_DIR}" 2>/dev/null | awk 'NR==2 {print $4}')
if [ -n "${AVAILABLE_MB}" ] && [ "${AVAILABLE_MB}" -lt "${BACKUP_MIN_DISK_SPACE}" ]; then
  echo "❌ Low disk space: ${AVAILABLE_MB}MB available, ${BACKUP_MIN_DISK_SPACE}MB required. Aborting." >&2
  abort_run
fi
echo "✅ Disk space OK (${AVAILABLE_MB}MB available)."

# Build exclude-table args if POSTGRES_EXCLUDE_TABLES is set (no pathname expansion)
EXCLUDE_ARGS=""
if [ -n "${POSTGRES_EXCLUDE_TABLES}" ]; then
  set -f
  # shellcheck disable=SC2086
  for TABLE in ${POSTGRES_EXCLUDE_TABLES//,/ }; do
    EXCLUDE_ARGS="${EXCLUDE_ARGS} --exclude-table=${TABLE}"
  done
  set +f
  echo "Excluding tables: ${POSTGRES_EXCLUDE_TABLES}"
fi

# Telegram notification control (default: all)
TELEGRAM_NOTIFY_ON="${TELEGRAM_NOTIFY_ON:-all}"

# Telegram file size limit (50MB in bytes) and the MTProto ceiling of one upload: 4000 parts of
# 512 KiB = 2000 MiB (a bot's limit; 2 GiB, the old value here, let 2000-2048 MiB files through
# to a refusal). A bigger backup goes in parts of TELEGRAM_SPLIT_SIZE_MB (mtproto_send_split).
# (Both limits are overridden by the tests only.)
TELEGRAM_MAX_SIZE="${TELEGRAM_MAX_SIZE:-52428800}"
TELEGRAM_MTPROTO_MAX_SIZE="${TELEGRAM_MTPROTO_MAX_SIZE:-2097152000}"

# Send the prepared upload file to Telegram via the MTProto binary (tg-upload).
# Args: <upload_file> <caption> <original_file>. Delivery failure is non-fatal;
# cleans up a directory tar archive afterward.
mtproto_send() {
  local upload_file="$1" cap="$2" orig="$3"
  local tg_args=(--file "${upload_file}" --chat "${TELEGRAM_CHAT_ID}" --caption "${cap}")
  if [ -n "${TELEGRAM_THREAD_ID}" ]; then
    tg_args+=(--thread "${TELEGRAM_THREAD_ID}")
  fi
  if tg-upload "${tg_args[@]}"; then
    echo "✅ Backup sent to Telegram (MTProto)."
  else
    echo "⚠️ MTProto upload failed. Backup is still saved locally." >&2
  fi
  if [ -d "${orig}" ]; then rm -f "${upload_file}"; fi
}

# Send a file over one MTProto upload (2000 MiB) in parts of TELEGRAM_SPLIT_SIZE_MB, one at a
# time: each part is cut into ${BACKUP_DIR}/.tg-split/ (a dot folder, so never taken for a
# backup), uploaded and removed, so the extra disk is one part. Joined in order with `cat` the
# parts are the file byte for byte; `restore --from-telegram <id>,<id>,...` downloads and joins
# them. Each chat then gets one message with its restore ids. A part that fails ends the upload
# (the backup stays saved locally). Args as mtproto_send. Delivery failure is non-fatal.
mtproto_send_split() {
  local upload_file="$1" cap="$2" orig="$3"
  local size part_bytes count width name dir ids_file i part sent=0
  size=$(get_size_bytes "${upload_file}")
  part_bytes=$((TELEGRAM_SPLIT_SIZE_MB * 1048576))
  count=$(((size + part_bytes - 1) / part_bytes))
  width=${#count}
  if [ "${width}" -lt 2 ]; then width=2; fi
  name="$(basename "${upload_file}")"
  dir="${BACKUP_DIR}/.tg-split"

  local avail_mb
  avail_mb=$(df -Pm "${BACKUP_DIR}" | awk 'NR == 2 {print $4}')
  if [ "${avail_mb:-0}" -lt $((TELEGRAM_SPLIT_SIZE_MB + BACKUP_MIN_DISK_SPACE)) ]; then
    echo "⚠️ Not enough free disk space for a ${TELEGRAM_SPLIT_SIZE_MB} MB part (${avail_mb:-0} MB free). Backup kept locally." >&2
    if [ -d "${orig}" ]; then rm -f "${upload_file}"; fi
    return 0
  fi

  rm -rf "${dir}"
  mkdir -p "${dir}"
  ids_file="${dir}/.ids"
  : > "${ids_file}"
  local tg_args=(--chat "${TELEGRAM_CHAT_ID}" --print-ids)
  if [ -n "${TELEGRAM_THREAD_ID}" ]; then
    tg_args+=(--thread "${TELEGRAM_THREAD_ID}")
  fi

  echo "✂️ Backup $(get_size "${upload_file}") is over one Telegram upload (2000 MB): sending it in ${count} parts of up to ${TELEGRAM_SPLIT_SIZE_MB} MB..."
  for ((i = 1; i <= count; i++)); do
    part="${dir}/$(printf '%s.part%0*d-of-%0*d' "${name}" "${width}" "${i}" "${width}" "${count}")"
    if ! dd if="${upload_file}" of="${part}" bs=1M skip=$(((i - 1) * TELEGRAM_SPLIT_SIZE_MB)) \
         count="${TELEGRAM_SPLIT_SIZE_MB}" 2>/dev/null || [ ! -s "${part}" ]; then
      echo "⚠️ Could not cut part ${i}/${count}. Backup is still saved locally." >&2
      break
    fi
    if ! tg-upload --file "${part}" --caption "${cap}"$'\n'"🧩 Part ${i}/${count}" "${tg_args[@]}" >> "${ids_file}"; then
      echo "⚠️ Part ${i}/${count} could not be sent. Backup is still saved locally." >&2
      break
    fi
    rm -f "${part}"
    sent=${i}
  done
  if [ "${sent}" -eq "${count}" ]; then
    echo "✅ Backup sent to Telegram in ${count} parts (MTProto)."
  fi

  # One message per chat with the ids of the parts it received, ready to paste into restore.
  local chats chat n_chats ids got text
  chats=$(awk '!seen[$1]++ {print $1}' "${ids_file}")
  n_chats=$(echo "${chats}" | wc -w | tr -d ' ')
  for chat in ${chats}; do
    ids=$(awk -v c="${chat}" '$1 == c {print $2}' "${ids_file}" | paste -sd, -)
    got=$(awk -v c="${chat}" '$1 == c' "${ids_file}" | wc -l | tr -d ' ')
    if [ "${got}" -eq "${count}" ]; then
      text="🧩 ${name} ($(get_size "${upload_file}")) is in ${count} parts. Restore: restore --from-telegram ${ids}"
      if [ "${n_chats}" -gt 1 ]; then text="${text} --chat ${chat}"; fi
    else
      text="⚠️ Only ${got} of the ${count} parts of ${name} arrived here (restore ids ${ids}); the backup is saved on the server."
    fi
    local msg_args=(-d "chat_id=${chat}" --data-urlencode "text=${text}")
    if [ "${n_chats}" -eq 1 ] && [ -n "${TELEGRAM_THREAD_ID}" ]; then
      msg_args+=(-d "message_thread_id=${TELEGRAM_THREAD_ID}")
    fi
    telegram_api sendMessage -X POST "${msg_args[@]}" > /dev/null 2>&1 ||
      echo "⚠️ Could not send the restore ids to chat ${chat}: ${ids}" >&2
  done

  rm -rf "${dir}"
  if [ -d "${orig}" ]; then rm -f "${upload_file}"; fi
}

# Send a file to Telegram with size validation
send_to_telegram() {
  local file="$1"
  local db="$2"
  local send_file="${file}"

  # For directory backups, create a tar.gz archive for upload
  if [ -d "${file}" ]; then
    send_file="${file}.tar.gz"
    echo "📦 Archiving directory backup for Telegram upload..."
    tar -czf "${send_file}" -C "$(dirname "${file}")" "$(basename "${file}")"
  fi

  # Check file size
  local file_size
  file_size=$(get_size_bytes "${send_file}")

  # Build caption with optional project name (used by both the curl and MTProto paths)
  local caption="📂 PostgreSQL Backup"
  if [ -n "${PROJECT_NAME}" ]; then
    caption="${caption} [${PROJECT_NAME}]"
  fi
  caption="${caption}: ${db} ($(date +'%Y-%m-%d %H:%M:%S')) [$(get_size "${send_file}")]"

  local method="${TELEGRAM_UPLOAD_METHOD:-smart}"

  # mtproto mode: deliver every file via the MTProto binary, regardless of size.
  if [ "${method}" = "mtproto" ]; then
    if [ "${file_size}" -gt "${TELEGRAM_MTPROTO_MAX_SIZE}" ]; then
      if [ "${TELEGRAM_SPLIT_SIZE_MB}" -gt 0 ]; then
        mtproto_send_split "${send_file}" "${caption}" "${file}"
        return 0
      fi
      echo "⚠️ Backup $(get_size "${send_file}") exceeds the 2000 MB MTProto limit (TELEGRAM_SPLIT_SIZE_MB=0: no parts). Kept locally." >&2
      if [ -d "${file}" ]; then rm -f "${send_file}"; fi
      return 1
    fi
    echo "⬆️ Uploading via MTProto (TELEGRAM_UPLOAD_METHOD=mtproto)..."
    mtproto_send "${send_file}" "${caption}" "${file}"
    return 0
  fi

  # Official Bot API caps uploads at 50MB. In smart mode an oversize file may be
  # routed to MTProto; in botapi mode it never is.
  if [ "${TELEGRAM_API_URL}" = "https://api.telegram.org" ] && [ "${file_size}" -gt "${TELEGRAM_MAX_SIZE}" ]; then
    if [ "${method}" = "smart" ] \
       && [ "${file_size}" -le "${TELEGRAM_MTPROTO_MAX_SIZE}" ] \
       && [ -n "${TELEGRAM_API_ID}" ] && [ -n "${TELEGRAM_API_HASH}" ] \
       && command -v tg-upload >/dev/null 2>&1; then
      echo "⬆️ Backup exceeds 50MB — uploading via MTProto (up to 2000 MB)..."
      mtproto_send "${send_file}" "${caption}" "${file}"
      return 0
    fi
    # Over one MTProto upload: in parts (TELEGRAM_SPLIT_SIZE_MB, 0 = never).
    if [ "${method}" = "smart" ] \
       && [ "${TELEGRAM_SPLIT_SIZE_MB}" -gt 0 ] \
       && [ -n "${TELEGRAM_API_ID}" ] && [ -n "${TELEGRAM_API_HASH}" ] \
       && command -v tg-upload >/dev/null 2>&1; then
      mtproto_send_split "${send_file}" "${caption}" "${file}"
      return 0
    fi
    echo "⚠️ Backup $(get_size "${send_file}") exceeds Telegram 50MB limit." >&2
    if [ "${method}" = "smart" ]; then
      echo "💡 Hint: set TELEGRAM_API_ID + TELEGRAM_API_HASH to send via MTProto (up to 2000 MB, bigger in parts), or set TELEGRAM_API_URL to a self-hosted Bot API server." >&2
    fi
    if [ -d "${file}" ]; then rm -f "${send_file}"; fi
    return 1
  fi

  # Fan out to every configured chat. Upload to the first chat, then reuse the
  # returned file_id for the rest (no re-upload). Falls back to re-uploading if
  # the first send fails to yield a file_id.
  local chat_ids
  read -ra chat_ids <<< "${TELEGRAM_CHAT_IDS:-${TELEGRAM_CHAT_ID}}"
  local single_chat="false"
  if [ "${#chat_ids[@]}" -le 1 ]; then single_chat="true"; fi

  local file_id=""
  local sent=0
  local chat_id
  for chat_id in "${chat_ids[@]}"; do
    local curl_args=()
    curl_args+=(-F "chat_id=${chat_id}")
    if [ -n "${file_id}" ]; then
      curl_args+=(-F "document=${file_id}")
    else
      curl_args+=(-F "document=@${send_file}")
    fi
    curl_args+=(-F "caption=${caption}")
    if [ "${single_chat}" = "true" ] && [ -n "${TELEGRAM_THREAD_ID}" ]; then
      curl_args+=(-F "message_thread_id=${TELEGRAM_THREAD_ID}")
    fi

    local response curl_rc=0 started=${SECONDS}
    # exit inside $(...) so the ERR trap is not left to bash's version-specific handling
    response=$(telegram_api sendDocument -X POST "${curl_args[@]}" || exit $?) || curl_rc=$?

    if echo "${response}" | grep -q '"ok":true'; then
      sent=$((sent + 1))
      echo "✅ Backup sent to Telegram chat ${chat_id}."
      if [ -z "${file_id}" ]; then
        file_id=$(echo "${response}" | grep -o '"file_id":"[^"]*"' | head -1 | cut -d'"' -f4)
      fi
      # Embed the restore id in the message caption so it can be retrieved later
      # with `restore --from-telegram`. Non-fatal: the backup is already sent.
      local message_id
      message_id=$(echo "${response}" | grep -o '"message_id":[0-9]*' | head -1 | cut -d':' -f2)
      if [ -n "${message_id}" ]; then
        telegram_api editMessageCaption -X POST \
          -F "chat_id=${chat_id}" \
          -F "message_id=${message_id}" \
          -F "caption=${caption}"$'\n'"🔖 Restore ID: ${message_id}" \
          > /dev/null 2>&1 || echo "⚠️ Could not embed restore id for chat ${chat_id}." >&2
      fi
    else
      local error_desc
      error_desc=$(echo "${response}" | grep -o '"description":"[^"]*"' | cut -d'"' -f4)
      if [ "${curl_rc}" -eq 28 ]; then
        # 28 is also the 30 s connect limit (or DNS) running out
        if [ $((SECONDS - started)) -ge "${TELEGRAM_TIMEOUT}" ]; then
          error_desc="timed out after ${TELEGRAM_TIMEOUT} s"
        else
          error_desc="could not connect within 30 s"
        fi
      fi
      echo "⚠️ Failed to send backup to Telegram chat ${chat_id}: ${error_desc:-unknown error}." >&2
    fi
  done

  if [ "${sent}" -eq 0 ]; then
    echo "⚠️ Backup not delivered to any chat. It is still saved locally." >&2
  fi

  # Clean up temporary tar archive
  if [ -d "${file}" ]; then
    rm -f "${send_file}"
  fi
}

# One Bot API request: telegram_api <method> [curl args...]. The URL (it holds the
# bot token) goes to curl on stdin, so it never shows in the process list; a
# connect timeout and TELEGRAM_TIMEOUT bound a stalled Telegram. Prints the
# response body and returns curl's exit code (28 = timed out).
telegram_api() {
  local method="$1"
  shift
  printf 'url = "%s/bot%s/%s"\n' "${TELEGRAM_API_URL}" "${TELEGRAM_BOT_TOKEN}" "${method}" |
    curl -s --connect-timeout 30 --max-time "${TELEGRAM_TIMEOUT}" --config - "$@"
}

# Send a text message to Telegram
send_telegram_message() {
  local message="$1"
  if [ -z "${TELEGRAM_BOT_TOKEN}" ] || [ -z "${TELEGRAM_CHAT_ID}" ]; then
    return 0
  fi
  local chat_ids
  read -ra chat_ids <<< "${TELEGRAM_CHAT_IDS:-${TELEGRAM_CHAT_ID}}"
  local single_chat="false"
  if [ "${#chat_ids[@]}" -le 1 ]; then single_chat="true"; fi
  local chat_id
  for chat_id in "${chat_ids[@]}"; do
    local curl_args=()
    curl_args+=(-d "chat_id=${chat_id}")
    curl_args+=(-d "text=${message}")
    curl_args+=(-d "parse_mode=Markdown")
    if [ "${single_chat}" = "true" ] && [ -n "${TELEGRAM_THREAD_ID}" ]; then
      curl_args+=(-d "message_thread_id=${TELEGRAM_THREAD_ID}")
    fi
    telegram_api sendMessage --fail -X POST \
      "${curl_args[@]}" > /dev/null 2>&1 || true
  done
}

# One database (or the cluster): dump to last/.<name>.part, accept it only if the
# dump succeeded, is big enough and reads back in full, then rename it into place
# and link it into the other folders. Any failure keeps the previous dump.
backup_database() {
  local db="$1" name part file
  # The name becomes part of file names: with a slash it would point into another folder.
  if [[ "${db}" == */* ]]; then
    echo "❌ ${db}: a database name with a slash cannot be backed up." >&2
    return 1
  fi
  name="$(final_name "${db}")"
  part="${BACKUP_DIR}/last/.${name}.part"
  file="${BACKUP_DIR}/last/${name}"

  if [ "${BACKUP_RLS_GUARD}" = "TRUE" ] && [ "${DUMP_FORMAT}" != "cluster" ]; then
    rls_guard_check "${db}" || return 1
  fi

  echo "Creating dump of ${db} from ${POSTGRES_HOST}..."
  if ! dump_to_part "${db}" "${part}"; then
    echo "❌ ${db}: dump failed. Previous dump kept." >&2
    rm -rf "${part}"
    return 1
  fi
  if ! check_part_size "${db}" "${part}"; then
    rm -rf "${part}"
    return 1
  fi
  if ! verify_part "${part}"; then
    echo "❌ ${db}: verification failed. Previous dump kept." >&2
    rm -rf "${part}"
    return 1
  fi
  if ! mv "${part}" "${file}"; then
    echo "❌ ${db}: could not move the dump into last/. Previous dump kept." >&2
    rm -rf "${part}"
    return 1
  fi
  if ! link_into_slots "${db}" "${file}"; then
    echo "❌ ${db}: could not link the dump into daily/weekly/monthly." >&2
    return 1
  fi
  echo "✅ Backup created: ${file} ($(get_size "${file}"), $(get_size_bytes "${file}") bytes, $(( $(date +%s) - DB_START_TIME ))s)"

  # Send backup to Telegram (respects TELEGRAM_NOTIFY_ON); delivery never fails the backup
  if [ -n "${TELEGRAM_BOT_TOKEN}" ] && [ -n "${TELEGRAM_CHAT_ID}" ]; then
    if [ "${TELEGRAM_NOTIFY_ON}" = "all" ] || [ "${TELEGRAM_NOTIFY_ON}" = "success" ]; then
      send_to_telegram "${file}" "${db}" || true
    fi
  fi
}

for DB in "${DBS[@]}"; do
  DB_START_TIME=$(date +%s)
  if backup_database "${DB}"; then
    BACKUP_SUCCESS=$((BACKUP_SUCCESS + 1))
    DB_OK["${DB}"]=1
  else
    BACKUP_FAILED=$((BACKUP_FAILED + 1))
    FAILED_DBS+=("${DB}")
    DB_OK["${DB}"]=0
  fi
  DB_SECONDS["${DB}"]=$(( $(date +%s) - DB_START_TIME ))
done

# Dropped databases leave last/ (snapshot layout; needs a successful server listing).
# Like retention below, a failure here is logged and never fails a run whose dumps succeeded.
prune_dropped_databases "$(final_suffix)" \
  || echo "⚠️ Could not remove every dropped database's dump; see the errors above." >&2

# Retention, once, over every file (see apply_retention) — skipped when nothing was
# backed up, so a run failing for every database never erodes the last good copies.
# The databases that failed in this run keep their copies too.
if [ "${BACKUP_SUCCESS}" -gt 0 ]; then
  RETENTION_KEEP=()
  for DB in "${!DB_OK[@]}"; do
    if [ "${DB_OK["${DB}"]}" = "0" ]; then
      RETENTION_KEEP+=("${DB}")
    fi
  done
  apply_retention "$(final_suffix)" "${RETENTION_KEEP[@]}" \
    || echo "⚠️ Retention could not finish; see the errors above." >&2
else
  echo "⚠️ No database was backed up this run; retention skipped." >&2
fi

# Off-site copies (S3): upload what the bucket lacks, prune it. A problem here is
# reported (log, metrics, alert) and never changes the run's exit code.
if s3_enabled; then
  # An invalid S3 setting has said so already, and the next run skips as well.
  if ! s3_sync && [ "${S3_SETTINGS_INVALID}" != "TRUE" ]; then
    echo "⚠️ Off-site sync did not complete; the next run retries." >&2
  fi
fi

# Metrics (never fail the backup)
RUN_RC=0
if [ "${BACKUP_FAILED}" -gt 0 ]; then
  RUN_RC=1
fi
write_metrics "${RUN_RC}" || echo "⚠️ Could not write the metrics." >&2

# Backup summary
BACKUP_END_TIME=$(date +%s)
BACKUP_DURATION=$((BACKUP_END_TIME - BACKUP_START_TIME))
echo "────────────────────────────────────────"
echo "Backup completed in ${BACKUP_DURATION}s: ${BACKUP_SUCCESS} succeeded, ${BACKUP_FAILED} failed, ${#DISCOVER_SKIPPED[@]} skipped"
if [ "${BACKUP_FAILED}" -gt 0 ]; then
  echo "❌ Failed: $(join_names "${FAILED_DBS[@]}")" >&2
fi
echo "────────────────────────────────────────"

# Write health status file
STATUS_FILE="/tmp/backup_status"
if [ "${BACKUP_FAILED}" -eq 0 ]; then
  printf "OK\n%s\n" "$(date +%s)" > "${STATUS_FILE}"
else
  printf "FAILED\n%s\n" "$(date +%s)" > "${STATUS_FILE}"
fi

# Telegram summary notifications
if [ "${TELEGRAM_NOTIFY_ON}" != "none" ]; then
  PROJECT_LABEL=""
  if [ -n "${PROJECT_NAME}" ]; then
    PROJECT_LABEL=" [${PROJECT_NAME}]"
  fi

  if [ "${BACKUP_FAILED}" -gt 0 ] && [ "${TELEGRAM_NOTIFY_ON}" != "success" ]; then
    send_telegram_message "❌ *Backup Failed*${PROJECT_LABEL}
Host: \`${POSTGRES_HOST}\`
Failed: \`$(join_names "${FAILED_DBS[@]}")\`
Time: $(date +'%Y-%m-%d %H:%M:%S')
Duration: ${BACKUP_DURATION}s"
  elif [ "${BACKUP_FAILED}" -eq 0 ] && [ "${TELEGRAM_NOTIFY_ON}" = "all" ]; then
    send_telegram_message "✅ *Backup OK*${PROJECT_LABEL}
Host: \`${POSTGRES_HOST}\`
Databases: ${BACKUP_SUCCESS}
Time: $(date +'%Y-%m-%d %H:%M:%S')
Duration: ${BACKUP_DURATION}s"
  fi
fi

# Post-backup hook
if [ -d "${HOOKS_DIR}" ]; then
  run-parts -a "post-backup" --reverse --exit-on-error "${HOOKS_DIR}"
fi

# 0: every database dumped. 1: at least one failed (the others still ran).
if [ "${BACKUP_FAILED}" -gt 0 ]; then
  exit 1
fi
