# shellcheck shell=bash
# Which databases this run backs up, sourced by backup.sh: auto-discovery and the name lists.

# True when one of the names KNOWN (one per line) is ITEM, or matches it when KIND is glob.
known_name() {
  local item="$1" kind="$2" known="$3" name
  while IFS= read -r name; do
    [ -n "${name}" ] || continue
    if [ "${kind}" = "glob" ]; then
      # shellcheck disable=SC2254
      case "${name}" in
        ${item}) return 0 ;;
      esac
    elif [ "${name}" = "${item}" ]; then
      return 0
    fi
  done <<< "${known}"
  return 1
}

# True when NAME is one of the ITEMS, or matches one of them when KIND is glob.
name_selected() {
  local name="$1" kind="$2" item
  shift 2
  for item in "$@"; do
    if known_name "${item}" "${kind}" "${name}"; then
      return 0
    fi
  done
  return 1
}

# Sets NAME_LIST (an array) from LIST, one entry per line. An entry with spaces is one name
# when a database is called that (KNOWN, KIND: see known_name); otherwise it is several names,
# as these settings also take a space-separated list. SETTING is named in the message.
split_name_list() {
  local setting="$1" kind="$2" list="$3" known="$4" entry words
  NAME_LIST=()
  while IFS= read -r entry; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [ -n "${entry}" ] || continue
    if [[ "${entry}" != *[[:space:]]* ]] || known_name "${entry}" "${kind}" "${known}"; then
      NAME_LIST+=("${entry}")
      continue
    fi
    echo "ℹ️ ${setting}: no database is called \"${entry}\"; read as separate names."
    set -f
    # shellcheck disable=SC2206
    words=(${entry})
    set +f
    NAME_LIST+=("${words[@]}")
  done <<< "${list}"
}

# Sets DBS from POSTGRES_DB / POSTGRES_DB_FILE. The server is asked for its names only when
# an entry has a space in it; if it does not answer, such an entry is several names.
configured_databases() {
  local known="" entry
  while IFS= read -r entry; do
    if [[ "${entry}" =~ [^[:space:]][[:space:]]+[^[:space:]] ]]; then
      known="$(psql -X -d postgres -tAc "SELECT datname FROM pg_database" 2>/dev/null || true)"
      break
    fi
  done <<< "${POSTGRES_DBS}"
  split_name_list POSTGRES_DB name "${POSTGRES_DBS}" "${known}"
  DBS=("${NAME_LIST[@]}")
}

# Sets DBS and DISCOVER_SKIPPED (databases this login may not CONNECT to — logged and
# skipped, not failed). Non-zero when the listing fails or nothing is left to back up:
# never "backed up nothing, exit 0".
discover_databases() {
  local listing line name known="" include exclude
  DBS=()
  DISCOVER_SKIPPED=()
  echo "🔍 Auto-discovering databases..."
  # Constant SQL: include/exclude are applied in Bash, so user text never reaches SQL. The
  # name comes last, so nothing in it can be taken for the privilege.
  # `|| exit 1` keeps a psql failure away from the ERR trap the $(…) inherits (set -E).
  if ! listing=$(psql -X -d postgres -tA -F '|' -c \
    "SELECT has_database_privilege(datname, 'CONNECT'), datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'postgres' ORDER BY datname" || exit 1); then
    echo "❌ Error: database auto-discovery query failed. Aborting." >&2
    return 1
  fi
  while IFS= read -r line; do
    known+="${line#*|}"$'\n'
  done <<< "${listing}"
  split_name_list POSTGRES_DB_INCLUDE glob "${POSTGRES_DB_INCLUDE//,/$'\n'}" "${known}"
  include=("${NAME_LIST[@]}")
  split_name_list POSTGRES_DB_EXCLUDE name "${POSTGRES_DB_EXCLUDE//,/$'\n'}" "${known}"
  exclude=("${NAME_LIST[@]}")

  while IFS= read -r line; do
    name="${line#*|}"
    [ -n "${name}" ] || continue
    if [ -n "${POSTGRES_DB_INCLUDE}" ] && ! name_selected "${name}" glob "${include[@]}"; then
      continue
    fi
    if name_selected "${name}" name "${exclude[@]}"; then
      continue
    fi
    if [ "${line%%|*}" != "t" ]; then
      echo "⏭️ ${name} skipped: no CONNECT privilege"
      DISCOVER_SKIPPED+=("${name}")
      continue
    fi
    DBS+=("${name}")
  done <<< "${listing}"
  if [ "${#DBS[@]}" -eq 0 ]; then
    echo "❌ Auto-discover found no databases to back up (after exclusions). Aborting." >&2
    return 1
  fi
  echo "✅ Auto-discovered ${#DBS[@]} database(s): $(join_names "${DBS[@]}")"
}
