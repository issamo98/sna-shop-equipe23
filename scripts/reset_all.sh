#!/usr/bin/env bash
# Rebuild the WHOLE platform from zero, e.g. before a demo or after a failover
# test (db1 back as primary, db2 back as its read-only replica).
#
# WARNING: this DELETES all shop data (users, orders, stock changes): the
# database volumes sna_db1_data and sna_db2_data are removed and re-created.
# Only containers, volumes and the network of THIS project (snashop) are touched.
#
# Steps: 1. remove everything of the project (containers, network, DB volumes)
#        2. databases + replication + schema + products   (setup_db.sh)
#        3. build and start the apps, HAProxy and nginx
#        4. run every check script
#
# Usage:  ./scripts/reset_all.sh

source "$(dirname "$0")/common.sh"

echo "=== 1. Removing all snashop containers, the network and the DB volumes ==="
# -v also removes the named volumes (= the data). A fresh HAProxy also means
# db1 is no longer in MAINT.
docker compose down -v

echo
echo "=== 2. Databases (setup_db.sh) ==="
./scripts/setup_db.sh

echo
echo "=== 3. Building and starting app1, app2, HAProxy and nginx ==="
docker compose up -d --build
# Wait (max 60 s) until the shop answers through nginx -> HAProxy -> app -> DB.
# Right after start-up the answers can flip between OK and 503 for a few
# seconds (HAProxy's first health checks), so we wait for 3 OKs in a row.
# curl -f prints nothing when the answer is an error (4xx/5xx).
ok_in_a_row=0
for i in $(seq 1 60); do
    health="$(curl -s -f --max-time 5 http://localhost:8090/health || true)"
    if [ -n "$health" ]; then
        ok_in_a_row=$((ok_in_a_row + 1))
    else
        ok_in_a_row=0
    fi
    [ "$ok_in_a_row" -ge 3 ] && break
    sleep 1
done
[ "$ok_in_a_row" -ge 3 ] || die "the shop did not answer OK within 60 s"
echo "Shop health through nginx: $health"

echo
echo "=== 4. Running every check ==="
# "|| failed=..." lets all checks run even if one fails; we report at the end.
failed=""
for check in check_db check_app check_lb check_frontend check_consistency; do
    echo
    echo "--- ./scripts/$check.sh"
    ./scripts/$check.sh || failed="$failed $check"
done

echo
if [ -n "$failed" ]; then
    echo "=== Reset done, but these checks FAILED:$failed ==="
    exit 1
fi
echo "=== Reset done: everything rebuilt from zero and all checks PASSED. ==="
