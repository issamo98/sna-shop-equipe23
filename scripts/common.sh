#!/usr/bin/env bash
# Shared helpers for all scripts in scripts/.
# Use it with:   source "$(dirname "$0")/common.sh"
# It does three things: go to the repo root, load .env, define small helpers.

set -euo pipefail

# Always work from the repo root, wherever the script was started from,
# so paths like db/schema.sql and docker-compose.yml just work.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Print an error and stop the script.
die() {
    echo "ERROR: $*" >&2
    exit 1
}

# ---- Load .env -------------------------------------------------------------
# "set -a" exports every variable defined while it is on, so docker compose
# and envsubst (child programs) can see them too.
[ -f .env ] || die ".env not found. Run: cp .env.example .env"
set -a
# shellcheck disable=SC1091
source .env
set +a

# These passwords go inside SQL quotes ('...'). To keep the SQL safe without
# any escaping tricks, we only allow letters, digits, _ . and -
for var in MARIADB_ROOT_PASSWORD REPL_PASSWORD APP_DB_PASSWORD; do
    value="${!var:-}"           # ${!var} = value of the variable named in $var
    [ -n "$value" ] || die "$var is missing or empty in .env"
    [[ "$value" =~ ^[A-Za-z0-9_.-]+$ ]] || die "$var may only contain letters, digits, _ . -"
done

# ---- SQL helpers -----------------------------------------------------------
# root_sql <container> "<SQL>"   run SQL as root, print rows without headers.
# app_sql  <container> "<SQL>"   same, but as the application user shop_app.
#
# The password is handed over in the MYSQL_PWD environment variable
# ("-e MYSQL_PWD" with no value copies it from our environment), so it never
# appears on a command line where "ps" could show it.
root_sql() {
    MYSQL_PWD="$MARIADB_ROOT_PASSWORD" docker exec -e MYSQL_PWD "$1" \
        mariadb -u root -N -s -e "$2"
}

app_sql() {
    MYSQL_PWD="$APP_DB_PASSWORD" docker exec -e MYSQL_PWD "$1" \
        mariadb -u shop_app -N -s -e "$2"
}

# root_sql_stdin <container>   run the SQL that arrives on stdin, as root.
# Used for whole files:   root_sql_stdin sna_db1 < db/seed.sql
root_sql_stdin() {
    MYSQL_PWD="$MARIADB_ROOT_PASSWORD" docker exec -i -e MYSQL_PWD "$1" \
        mariadb -u root
}

# replica_field <name>   one value from "SHOW SLAVE STATUS" on db2,
# for example:  replica_field Slave_IO_Running   ->   Yes
# We cannot use root_sql here: its -N option would remove the field names
# from the "\G" (one field per line) output, and we search by name.
# Prints nothing if replication was never configured ("|| true" stops
# "set -e" from treating that as an error).
replica_field() {
    MYSQL_PWD="$MARIADB_ROOT_PASSWORD" docker exec -e MYSQL_PWD sna_db2 \
        mariadb -u root -e "SHOW SLAVE STATUS\G" | grep " $1:" | awk '{print $2}' || true
}

# health <container>   prints healthy / starting / unhealthy (or "missing").
health() {
    docker inspect --format '{{.State.Health.Status}}' "$1" 2>/dev/null || echo missing
}
