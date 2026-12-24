# shellcheck shell=bash
# Database names as data, sourced by backup.sh and restore.sh.

# Prints the connection string that selects exactly the database NAME. libpq reads a plain
# `-d` value that contains `=`, or starts with a postgres:// scheme, as a whole connection
# string (its own host included), so a name never goes to `-d` as it is. createdb and
# dropdb take their argument as a name only, and need no quoting.
db_conninfo() {
  local name="$1"
  name="${name//\\/\\\\}"
  name="${name//\'/\\\'}"
  printf "dbname='%s'" "${name}"
}

# Prints the names separated by spaces, for messages; one with a space in it goes in quotes.
join_names() {
  local name out=""
  for name in "$@"; do
    if [[ "${name}" == *[[:space:]]* ]]; then
      name="\"${name}\""
    fi
    out+="${out:+ }${name}"
  done
  printf '%s' "${out}"
}
