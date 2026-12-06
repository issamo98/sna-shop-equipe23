#!/usr/bin/env bash
# Phase 1 checks: is the database tier correct?
# Prints PASS or FAIL for each test a) to g), and exits 1 if any test failed.
# Test rows are always removed at the end (see cleanup below).
#
# Usage:  ./scripts/check_db.sh

source "$(dirname "$0")/common.sh"

FAILURES=0

pass() { echo "PASS [$1] $2"; }
fail() { echo "FAIL [$1] $2"; FAILURES=$((FAILURES + 1)); }

# The mariadb client prints the whole failed query before the error.
# We only want the line that starts with "ERROR".
error_line() { echo "$1" | grep "^ERROR" || echo "$1"; }

# Names used for test rows. Easy to recognise and to delete.
TEST_USER="__check_db_user__"
TEST_ORDER_KEY="__check_db_dup_key__"
TEST_PRODUCT="__check_db_probe__"

# Remove every test row from db1 (db2 gets the DELETEs through replication).
# "trap ... EXIT" runs it even if the script stops early.
cleanup() {
    root_sql sna_db1 "
        DELETE FROM shop.orders   WHERE order_key = '$TEST_ORDER_KEY';
        DELETE FROM shop.users    WHERE username  = '$TEST_USER';
        DELETE FROM shop.products WHERE name      = '$TEST_PRODUCT';" || true
}
trap cleanup EXIT
cleanup   # also start clean, in case an earlier run was interrupted

# ---- a) both containers healthy --------------------------------------------
h1="$(health sna_db1)"
h2="$(health sna_db2)"
if [ "$h1" = "healthy" ] && [ "$h2" = "healthy" ]; then
    pass a "both containers healthy (sna_db1=$h1, sna_db2=$h2)"
else
    fail a "containers not healthy (sna_db1=$h1, sna_db2=$h2)"
fi

# ---- b) replication threads running and no lag -----------------------------
io="$(replica_field Slave_IO_Running)"
sqlt="$(replica_field Slave_SQL_Running)"
lag="$(replica_field Seconds_Behind_Master)"
if [ "$io" = "Yes" ] && [ "$sqlt" = "Yes" ] && [ "$lag" = "0" ]; then
    pass b "replication OK on sna_db2 (IO=$io, SQL=$sqlt, Seconds_Behind_Master=$lag)"
else
    fail b "replication problem on sna_db2 (IO=$io, SQL=$sqlt, Seconds_Behind_Master=$lag)"
fi

# ---- c) same number of products on db1 and db2 -----------------------------
n1="$(root_sql sna_db1 "SELECT COUNT(*) FROM shop.products" 2>&1 || true)"
n2="$(root_sql sna_db2 "SELECT COUNT(*) FROM shop.products" 2>&1 || true)"
if [ "$n1" = "$n2" ] && [ "$n1" -gt 0 ] 2>/dev/null; then
    pass c "same product count on db1 ($n1) and db2 ($n2)"
else
    fail c "product count differs or is empty (db1=$n1, db2=$n2)"
fi

# ---- d) shop_app cannot write on db2 (read-only) ---------------------------
# We EXPECT an error here. "if out=$(...)" lets us look at the error without
# "set -e" stopping the script. Error 1290 = server is running --read-only.
if out="$(app_sql sna_db2 "INSERT INTO shop.products (name, price, stock)
                          VALUES ('$TEST_PRODUCT', 9.99, 10)" 2>&1)"; then
    fail d "write as shop_app on db2 SUCCEEDED, but db2 should be read-only"
elif echo "$out" | grep -q "1290"; then
    pass d "write as shop_app on db2 rejected: $(error_line "$out")"
else
    fail d "write on db2 failed, but not because of read-only: $(error_line "$out")"
fi

# ---- e) stock can never go below 0 (CHECK constraint) ----------------------
# Error 4025 = CONSTRAINT ... failed.
if out="$(app_sql sna_db1 "UPDATE shop.products SET stock = -1" 2>&1)"; then
    fail e "UPDATE stock = -1 SUCCEEDED on db1, CHECK constraint is missing"
elif echo "$out" | grep -q "4025"; then
    pass e "UPDATE stock = -1 rejected by CHECK: $(error_line "$out")"
else
    fail e "UPDATE stock = -1 failed for another reason: $(error_line "$out")"
fi

# ---- f) the same order_key cannot be used twice (UNIQUE) -------------------
# An order needs a user (foreign key), so we create a test user first.
app_sql sna_db1 "INSERT INTO shop.users (username, password_hash)
                 VALUES ('$TEST_USER', 'not_a_real_hash')"
uid="$(app_sql sna_db1 "SELECT id FROM shop.users WHERE username = '$TEST_USER'")"
order_sql="INSERT INTO shop.orders (user_id, order_key, total)
           VALUES ($uid, '$TEST_ORDER_KEY', 19.99)"

if ! out1="$(app_sql sna_db1 "$order_sql" 2>&1)"; then
    fail f "first order INSERT should work but failed: $(error_line "$out1")"
elif out2="$(app_sql sna_db1 "$order_sql" 2>&1)"; then
    fail f "second order with the same order_key SUCCEEDED, UNIQUE is missing"
elif echo "$out2" | grep -q "1062"; then      # 1062 = Duplicate entry
    pass f "first order accepted, second with same order_key rejected: $(error_line "$out2")"
else
    fail f "second order failed for another reason: $(error_line "$out2")"
fi

# ---- g) a write on db1 shows up on db2 within 5 seconds --------------------
app_sql sna_db1 "INSERT INTO shop.products (name, price, stock)
                 VALUES ('$TEST_PRODUCT', 12.34, 15)"
start_ms="$(date +%s%3N)"           # current time in milliseconds
seen=no
for i in $(seq 1 25); do            # 25 tries x 0.2 s = 5 s
    found="$(app_sql sna_db2 "SELECT COUNT(*) FROM shop.products WHERE name = '$TEST_PRODUCT'")"
    if [ "$found" = "1" ]; then
        seen=yes
        break
    fi
    sleep 0.2
done
took_ms=$(( $(date +%s%3N) - start_ms ))
if [ "$seen" = "yes" ]; then
    pass g "row written on db1 visible on db2 after ${took_ms} ms (limit 5000 ms)"
else
    fail g "row written on db1 NOT visible on db2 after ${took_ms} ms"
fi

# ---- cleanup, then make sure db2 is clean too ------------------------------
cleanup
for i in $(seq 1 25); do
    left="$(root_sql sna_db2 "
        SELECT (SELECT COUNT(*) FROM shop.users    WHERE username  = '$TEST_USER')
             + (SELECT COUNT(*) FROM shop.orders   WHERE order_key = '$TEST_ORDER_KEY')
             + (SELECT COUNT(*) FROM shop.products WHERE name      = '$TEST_PRODUCT')")"
    [ "$left" = "0" ] && break
    sleep 0.2
done
echo "Cleanup: $left test rows left on db2."

echo
if [ "$FAILURES" -gt 0 ]; then
    echo "Phase 1 check: $FAILURES test(s) FAILED."
    exit 1
fi
echo "Phase 1 check: all tests PASSED."
