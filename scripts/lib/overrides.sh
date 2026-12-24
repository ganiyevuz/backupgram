# shellcheck shell=bash
# The settings saved by the REST API (PATCH /config), sourced by env.sh and healthcheck.sh.

# Exports the saved settings, only while the REST API is on. The file lies in BACKUP_DIR, where others may be able to write,
# so it is never run: `backupgram-api overrides` reads it as data, and prints only the
# settings the API accepts, each as KEY NUL VALUE NUL. One it cannot read changes nothing.
load_api_overrides() {
  local key value
  [ -f "${BACKUP_DIR:-/backups}/.api-overrides.json" ] || return 0
  if [ "${REST_API_ENABLE}" != "TRUE" ]; then
    echo "ℹ️ The settings saved through the REST API are ignored (REST_API_ENABLE is not TRUE)." >&2
    return 0
  fi
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    if [ "${key}" = "!" ]; then
      echo "⚠️ The settings saved through the REST API are not used: the container's own apply." >&2
      break
    fi
    export "${key}=${value}"
  done < <(backupgram-api overrides || printf '!\0\0')
}
