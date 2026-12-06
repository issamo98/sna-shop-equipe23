#!/usr/bin/env bash
# Shared helpers for the 4 tests in tests/. Each test starts with:
#     source "$(dirname "$0")/helpers.sh"
#     start_evidence test_x_name.txt
# It reuses scripts/common.sh (repo root, .env, root_sql, replica_field, health).

source "$(dirname "${BASH_SOURCE[0]}")/../scripts/common.sh"

SHOP="http://localhost:8090"          # every test talks to the shop like a browser: via nginx
JSON="Content-Type: application/json"
FAILURES=0
STEP=0
RUN="$(date +%s)"                     # makes user names and order keys unique per run

# ---- Output -----------------------------------------------------------------
# From here on, everything the test prints ALSO goes into evidence/<file>.
start_evidence() {
    exec > >(tee "evidence/$1") 2>&1
    echo "Run on $(date '+%Y-%m-%d %H:%M:%S') on $(cat /etc/redhat-release)"
}

# step "text"   prints "Step 3: text"
step() {
    STEP=$((STEP + 1))
    echo
    echo "Step $STEP: $1"
}

pass() { echo "   PASS: $1"; }
fail() { echo "   FAIL: $1"; FAILURES=$((FAILURES + 1)); }

# finish "<numbers for the summary>"   last line, read by tests/run_all.sh
finish() {
    echo
    if [ "$FAILURES" -gt 0 ]; then
        echo "SUMMARY: FAIL ($FAILURES failed check(s)) - $1"
        exit 1
    fi
    echo "SUMMARY: PASS - $1"
}

# ---- HAProxy stats page -------------------------------------------------------
# haproxy_field <proxy> <server> <column>   (8 = total connections, 18 = status)
haproxy_field() {
    curl -s -u "$STATS_USER:$STATS_PASSWORD" "http://localhost:8404/;csv" \
        | awk -F, -v px="$1" -v sv="$2" -v col="$3" '$1 == px && $2 == sv { print $col }'
}

# ---- Is everything in the normal state? ---------------------------------------
# db1 = writable primary, db2 = read-only replica that is copying db1,
# HAProxy sees app1, app2, db1, db2 all UP. Waits up to 30 s (for example right
# after reset_all.sh, whose last checks restart app1 and HAProxy).
require_normal_state() {
    local state=""
    for i in $(seq 1 30); do
        state="db2 read_only=$(root_sql sna_db2 'SELECT @@GLOBAL.read_only' 2>/dev/null || echo '?')"
        state="$state, replication IO=$(replica_field Slave_IO_Running) SQL=$(replica_field Slave_SQL_Running)"
        state="$state, app1=$(haproxy_field apps app1 18) app2=$(haproxy_field apps app2 18)"
        state="$state, db1=$(haproxy_field mysql db1 18) db2=$(haproxy_field mysql db2 18)"
        if [ "$state" = "db2 read_only=1, replication IO=Yes SQL=Yes, app1=UP app2=UP, db1=UP db2=UP" ]; then
            echo "Normal state OK: $state"
            return 0
        fi
        sleep 1
    done
    echo "NOT in the normal state: $state"
    echo "Run ./scripts/reset_all.sh first."
    exit 2
}

# ---- Shop actions (the same calls the web pages make) -------------------------
# new_user <name>   register + log in, prints the login token
new_user() {
    curl -s -o /dev/null -X POST "$SHOP/api/register" -H "$JSON" \
        -d "{\"username\":\"$1\",\"password\":\"test-pass-123\"}"
    curl -s -X POST "$SHOP/api/login" -H "$JSON" \
        -d "{\"username\":\"$1\",\"password\":\"test-pass-123\"}" | jq -r '.token'
}

# set_cart <token> <product_id> <quantity>   prints the HTTP code
set_cart() {
    curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST "$SHOP/api/cart" \
        -H "Authorization: Bearer $1" -H "$JSON" \
        -d "{\"product_id\":$2,\"quantity\":$3}" || true
}

# place_order <token> <order_key>   prints "<HTTP code> <order id>", e.g. "201 7"
# (the order id is "-" when there is no order, e.g. after a 409 or a 503)
place_order() {
    local answer code id
    # -w adds the HTTP code on its own last line, after the JSON answer
    answer="$(curl -s -w '\n%{http_code}' --max-time 15 -X POST "$SHOP/api/orders" \
        -H "Authorization: Bearer $1" -H "$JSON" -d "{\"order_key\":\"$2\"}" || true)"
    code="$(echo "$answer" | tail -1)"
    id="$(echo "$answer" | head -1 | jq -r '.id // "-"' 2>/dev/null || true)"
    echo "$code ${id:--}"
}

# buy <token> <product_id> <quantity> <order_key>   cart + order in one go
buy() {
    set_cart "$1" "$2" "$3" > /dev/null
    place_order "$1" "$4"
}

# remove_from_cart <token> <product_id>
remove_from_cart() {
    curl -s -o /dev/null --max-time 10 -X DELETE "$SHOP/api/cart/$2" -H "Authorization: Bearer $1" || true
}

# buy_with_retry <token> <product_id> <quantity> <order_key>
# Like a customer who clicks "Place order" again after a "try again" message
# (e.g. right after a failover): up to 15 tries, 1 s apart, always with the
# SAME order_key. Safe: the key is UNIQUE, so several tries can only ever
# create one order. Prints "<HTTP code> <order id> <tries>", e.g. "201 12 3".
buy_with_retry() {
    local result try
    for try in $(seq 1 15); do
        set_cart "$1" "$2" "$3" > /dev/null
        result="$(place_order "$1" "$4")"
        case "${result% *}" in 200|201) break ;; esac
        sleep 1
    done
    echo "$result $try"
}
