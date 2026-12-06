#!/usr/bin/env bash
# Phase 5: make db2 the new PRIMARY after db1 has failed.
#
# This is done BY HAND on purpose (a person decides). An automatic switch could
# wrongly decide "db1 is dead" while db1 is still alive: then both databases
# would accept orders = "split brain", two different truths.
#
# Steps (each one is skipped if it is already done, so running the script
# twice is safe):
#   0. safety check: db1 must really be down
#   1. HAProxy: put db1 in MAINT, so it never gets traffic again, even if
#      someone starts it (it would have old data). Note: a RESTARTED HAProxy
#      forgets MAINT -> then run this script again at once.
#   2. db2: finish applying everything it already received from db1
#   3. db2: stop replication and forget db1
#   4. db2: switch off read-only -> it accepts writes, the shop works again
#
# Usage:  ./scripts/promote_db2.sh

source "$(dirname "$0")/common.sh"

STATS_URL="http://localhost:8404/"

# Status of a DB server on the HAProxy stats page: UP, DOWN, MAINT, ...
haproxy_status() {
    curl -s -u "$STATS_USER:$STATS_PASSWORD" "${STATS_URL};csv" \
        | awk -F, -v sv="$1" '$1 == "mysql" && $2 == sv { print $18 }'
}

# Press the "MAINT" button of the stats page for db1, with curl.
# HAProxy answers with a redirect to ".../;st=DONE" when it worked.
# Pressing it again when db1 is already in MAINT changes nothing, so we
# simply always press it (no need to check first).
db1_to_maint() {
    local answer
    answer="$(curl -s -o /dev/null -w '%{redirect_url}' -u "$STATS_USER:$STATS_PASSWORD" \
        -d "b=mysql&s=db1&action=maint" "$STATS_URL")"
    [[ "$answer" == *"st=DONE"* ]] || die "HAProxy did not accept MAINT for db1 (answer: $answer)"
}

# db2's read_only setting: 1 = read-only (replica), 0 = writable (primary)
db2_read_only() {
    root_sql sna_db2 "SELECT @@GLOBAL.read_only"
}

# Is replication still configured on db2? (empty = no)
db2_replicating() {
    root_sql sna_db2 "SHOW SLAVE STATUS"
}

echo "=== Promote db2 to primary ==="
[ -n "${STATS_USER:-}" ] && [ -n "${STATS_PASSWORD:-}" ] || die "STATS_USER / STATS_PASSWORD missing in .env"

# ---- Already done? -------------------------------------------------------------
if [ "$(db2_read_only)" = "0" ] && [ -z "$(db2_replicating)" ]; then
    echo "db2 is already the primary (writable, no replication). Nothing to change."
    # Still make sure db1 is in MAINT: a restarted HAProxy forgets it.
    db1_to_maint
    echo "Made sure db1 stays in MAINT. HAProxy: db1=$(haproxy_status db1), db2=$(haproxy_status db2)."
    exit 0
fi

# ---- 0. Safety check: db1 must really be down -----------------------------------
# Promotion is for when db1 has FAILED. If db1 is still running and healthy,
# promoting db2 would leave two primaries. Refuse.
echo "0. Checking that db1 is really down ..."
if [ "$(health sna_db1)" = "healthy" ]; then
    die "db1 is still running and healthy. Promotion is only for when db1 has failed.
       (To try it on purpose, first run: docker stop sna_db1)"
fi
echo "   OK: sna_db1 is $(docker inspect -f '{{.State.Status}}' sna_db1 2>/dev/null || echo missing)."

# ---- 1. HAProxy: db1 -> MAINT -----------------------------------------------------
# Done FIRST, before db2 becomes writable: from now on no app connection can
# go to db1, so there is never a moment with two writable databases in use.
echo "1. HAProxy: putting db1 in maintenance (MAINT), so it never gets traffic again ..."
db1_to_maint
echo "   Done: db1 is now $(haproxy_status db1) on HAProxy."

# ---- 2. db2: apply everything already received from db1 --------------------------
# db2 first DOWNLOADS changes (into its relay log), then APPLIES them. Step 3
# deletes the relay log, so we first wait until "applied" has caught up with
# "downloaded". Otherwise the last orders db2 already has would be thrown away.
echo "2. db2: finishing the changes it already received from db1 ..."
if [ -z "$(db2_replicating)" ]; then
    echo "   Replication is already removed, nothing to finish."
else
    caught_up=no
    for i in $(seq 1 30); do
        downloaded="$(replica_field Master_Log_File):$(replica_field Read_Master_Log_Pos)"
        applied="$(replica_field Relay_Master_Log_File):$(replica_field Exec_Master_Log_Pos)"
        if [ "$downloaded" = "$applied" ]; then
            caught_up=yes
            break
        fi
        sleep 1
    done
    [ "$caught_up" = "yes" ] || die "db2 did not finish applying in 30 s (downloaded $downloaded, applied $applied)"
    echo "   Done: everything downloaded is applied (binlog position $applied)."
fi

# ---- 3. db2: stop replication and forget db1 ---------------------------------------
# STOP SLAVE: stop the two replication threads.
# RESET SLAVE ALL: delete the connection settings to db1, so db2 never tries
# to copy from db1 again (not even after a restart).
echo "3. db2: stopping replication and forgetting db1 ..."
if [ -z "$(db2_replicating)" ]; then
    echo "   Already done."
else
    root_sql sna_db2 "STOP SLAVE; RESET SLAVE ALL;"
    echo "   Done: db2 no longer replicates from db1."
fi

# ---- 4. db2: allow writes ----------------------------------------------------------
echo "4. db2: switching off read-only, so it accepts orders ..."
if [ "$(db2_read_only)" = "0" ]; then
    echo "   Already writable."
else
    root_sql sna_db2 "SET GLOBAL read_only = 0;"
    echo "   Done: db2 read_only = $(db2_read_only)."
fi

echo
echo "=== db2 is now the PRIMARY. HAProxy: db1=$(haproxy_status db1), db2=$(haproxy_status db2). ==="
echo "WARNING: do NOT restart sna_db2. Its start command in docker-compose.yml says"
echo "         --read-only=1, so after a restart it would be read-only again"
echo "         (then simply run this script again)."
echo "WARNING: do NOT use db1 again. It has old data. To go back to db1 as primary,"
echo "         rebuild everything: ./scripts/reset_all.sh"
