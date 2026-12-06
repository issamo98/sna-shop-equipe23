#!/usr/bin/env bash
# Phase 1 setup: start db1 + db2, turn on replication db1 -> db2,
# load the schema and the products.
#
# Idempotent: safe to run again. Each step first checks or uses
# "IF NOT EXISTS", so a second run changes nothing that is already right.
#
# Usage:  ./scripts/setup_db.sh

source "$(dirname "$0")/common.sh"

# ---- 1. Start the two database containers ----------------------------------
# We name db1 and db2 so the app containers (Phase 2) are not started here.
# --wait returns only when both healthchecks say "healthy".
echo "==> 1. Starting sna_db1 and sna_db2 ..."
docker compose up -d --wait db1 db2
echo "    sna_db1=$(health sna_db1)  sna_db2=$(health sna_db2)"

# ---- 2. Replication user on db1 --------------------------------------------
# db2 logs in to db1 as "repl" to download changes, so this user must exist
# BEFORE replication starts. (schema.sql creates it too; doing it twice is
# harmless because of IF NOT EXISTS.)
echo "==> 2. Creating replication user 'repl' on sna_db1 ..."
root_sql sna_db1 "
    CREATE USER IF NOT EXISTS 'repl'@'%' IDENTIFIED BY '$REPL_PASSWORD';
    ALTER USER 'repl'@'%' IDENTIFIED BY '$REPL_PASSWORD';
    GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%';"

# ---- 3. Point db2 at db1 and start replication -----------------------------
# If both replication threads already run, there is nothing to do.
io="$(replica_field Slave_IO_Running)"
sqlt="$(replica_field Slave_SQL_Running)"
if [ "$io" = "Yes" ] && [ "$sqlt" = "Yes" ]; then
    echo "==> 3. Replication already running on sna_db2, nothing to change."
else
    # MASTER_USE_GTID=slave_pos: db2 remembers the last transaction ID (GTID)
    # it applied and asks db1 for everything after it. No binlog file names
    # or positions to copy by hand.
    # MASTER_CONNECT_RETRY=5: if db1 restarts, db2 tries to reconnect every
    # 5 s instead of the default 60 s, so replication resumes quickly.
    echo "==> 3. Configuring GTID replication on sna_db2 (master = db1) ..."
    root_sql sna_db2 "
        STOP SLAVE;
        CHANGE MASTER TO
            MASTER_HOST='db1',
            MASTER_PORT=3306,
            MASTER_USER='repl',
            MASTER_PASSWORD='$REPL_PASSWORD',
            MASTER_CONNECT_RETRY=5,
            MASTER_USE_GTID=slave_pos;
        START SLAVE;"

    # Give the two threads up to 20 s to report "Yes".
    for i in $(seq 1 20); do
        io="$(replica_field Slave_IO_Running)"
        sqlt="$(replica_field Slave_SQL_Running)"
        if [ "$io" = "Yes" ] && [ "$sqlt" = "Yes" ]; then
            break
        fi
        sleep 1
    done
    if [ "$io" != "Yes" ] || [ "$sqlt" != "Yes" ]; then
        MYSQL_PWD="$MARIADB_ROOT_PASSWORD" docker exec -e MYSQL_PWD sna_db2 mariadb -u root -e "SHOW SLAVE STATUS\G" >&2
        die "replication did not start (IO=$io, SQL=$sqlt)"
    fi
    echo "    Replication started (IO=$io, SQL=$sqlt)."
fi

# ---- 4 + 5. Schema and products, on db1 only -----------------------------------
# We write ONLY to db1. db2 receives the same changes through replication.
# envsubst replaces ${REPL_PASSWORD} and ${APP_DB_PASSWORD} in schema.sql with
# the values from .env. We list the two names so nothing else is touched.
echo "==> 4. Applying db/schema.sql on sna_db1 ..."
envsubst '${REPL_PASSWORD} ${APP_DB_PASSWORD}' < db/schema.sql | root_sql_stdin sna_db1

echo "==> 5. Applying db/seed.sql on sna_db1 ..."
root_sql_stdin sna_db1 < db/seed.sql

# ---- 6. Wait until db2 has caught up ---------------------------------------
echo "==> 6. Waiting for sna_db2 to catch up ..."
caught_up=no
for i in $(seq 1 15); do
    n1="$(root_sql sna_db1 "SELECT COUNT(*) FROM shop.products")"
    n2="$(root_sql sna_db2 "SELECT COUNT(*) FROM shop.products" 2>/dev/null || echo none)"
    lag="$(replica_field Seconds_Behind_Master)"
    if [ "$n1" = "$n2" ] && [ "$lag" = "0" ]; then
        caught_up=yes
        break
    fi
    sleep 1
done
[ "$caught_up" = "yes" ] || die "db2 did not catch up (db1=$n1 products, db2=$n2, lag=$lag)"
echo "    db1 and db2 both have $n1 products, lag $lag s."

echo "==> Phase 1 setup complete. Now run: ./scripts/check_db.sh"
