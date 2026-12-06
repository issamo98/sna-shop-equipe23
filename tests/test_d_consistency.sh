#!/usr/bin/env bash
# Test D: are the data consistent and durable after a database failover?
#
#  1. Place 10 orders (4 users, all 8 products), including a same-order_key
#     retry and 2 buyers racing for the last unit of a product.
#  2. Take a snapshot of orders, order lines and stock on db1.
#  3. Stop db1 and promote db2. Compare db2 with the snapshot: identical?
#  4. check_consistency.sh on db2. Then 2 more orders on db2, and again.
#
# WARNING: leaves the platform with db2 as primary. Back to normal:
#          ./scripts/reset_all.sh
#
# Usage:  ./tests/test_d_consistency.sh      (output also in evidence/test_d_consistency.txt)

source "$(dirname "$0")/helpers.sh"
start_evidence test_d_consistency.txt
echo "=== Test D: consistency and durability after failover ==="

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# expect <what> <expected code> <result "code id">   check one order's answer
expect() {
    if [ "${3% *}" = "$2" ]; then
        echo "   $1 -> HTTP ${3% *}, order #${3#* } (expected $2)"
    else
        fail "$1 -> HTTP ${3% *} (expected $2)"
    fi
}

step "Check the platform is in the normal state"
require_normal_state

step "Create 4 customers"
U1="$(new_user "testd-u1-$RUN")"; U2="$(new_user "testd-u2-$RUN")"
U3="$(new_user "testd-u3-$RUN")"; U4="$(new_user "testd-u4-$RUN")"
echo "   testd-u1..u4-$RUN registered and logged in"

step "Place the orders (through nginx, so app1 and app2 take turns)"
expect "u1: 2 x product 1"            201 "$(buy "$U1" 1 2 "testd-1-$RUN")"
set_cart "$U2" 2 1 > /dev/null                         # an order with 2 lines
expect "u2: 1 x product 2 + 2 x product 3" 201 "$(buy "$U2" 3 2 "testd-2-$RUN")"
expect "u3: 1 x product 5"            201 "$(buy "$U3" 5 1 "testd-3-$RUN")"
expect "u4: 3 x product 6"            201 "$(buy "$U4" 6 3 "testd-4-$RUN")"
FIRST="$(buy "$U1" 7 1 "testd-5-$RUN")"
RETRY="$(place_order "$U1" "testd-5-$RUN")"               # same key again = a retry
expect "u1: 1 x product 7"            201 "$FIRST"
expect "u1: the SAME order_key again (retry)" 200 "$RETRY"
[ "${FIRST#* }" = "${RETRY#* }" ] && echo "   -> the retry returned the same order #${RETRY#* }, no second order" \
    || fail "the retry returned order #${RETRY#* }, not #${FIRST#* }"
stock4="$(root_sql sna_db1 "SELECT stock FROM shop.products WHERE id = 4")"
expect "u2: $((stock4 - 1)) x product 4 (leaves exactly 1 unit)" 201 "$(buy "$U2" 4 $((stock4 - 1)) "testd-6-$RUN")"

# Two customers want the last unit of product 4 at the same moment.
set_cart "$U3" 4 1 > /dev/null
set_cart "$U4" 4 1 > /dev/null
place_order "$U3" "testd-race-u3-$RUN" > "$TMP/race3" &      # "&" = both at once
PID3=$!
place_order "$U4" "testd-race-u4-$RUN" > "$TMP/race4" &
PID4=$!
# Wait for exactly these two. (A bare "wait" would also wait for the "tee"
# that writes the evidence file, which only ends with the script: deadlock.)
wait "$PID3" "$PID4"
R3="$(cat "$TMP/race3")"; R4="$(cat "$TMP/race4")"
echo "   race for the last unit of product 4: u3 -> HTTP ${R3% *}, u4 -> HTTP ${R4% *}"
RACE_CODES="$(printf '%s\n%s\n' "${R3% *}" "${R4% *}" | sort | tr '\n' ' ')"
[ "$RACE_CODES" = "201 409 " ] && echo "   -> exactly one got it (201), the other was refused (409)" \
    || fail "race codes: $RACE_CODES (expected one 201 and one 409)"
remove_from_cart "$U3" 4; remove_from_cart "$U4" 4        # the loser's cart still has it

expect "u1: 2 x product 8"            201 "$(buy "$U1" 8 2 "testd-8-$RUN")"
expect "u3: 1 x product 2"            201 "$(buy "$U3" 2 1 "testd-9-$RUN")"
expect "u4: 1 x product 3"            201 "$(buy "$U4" 3 1 "testd-10-$RUN")"

ORDERS_DB1="$(root_sql sna_db1 "SELECT COUNT(*) FROM shop.orders o JOIN shop.users u ON u.id = o.user_id
                                WHERE u.username LIKE 'testd-%-$RUN'")"
echo "   orders of this test on db1: $ORDERS_DB1 (expected 10), stock of product 4: $(root_sql sna_db1 "SELECT stock FROM shop.products WHERE id = 4")"
[ "$ORDERS_DB1" = "10" ] || fail "expected 10 orders, db1 has $ORDERS_DB1"

# snapshot <container> <file prefix>   orders, order lines and stock, sorted
snapshot() {
    root_sql "$1" "SELECT id, user_id, order_key, total, status FROM shop.orders ORDER BY id" > "$TMP/$2_orders"
    root_sql "$1" "SELECT id, order_id, product_id, quantity, unit_price FROM shop.order_items ORDER BY id" > "$TMP/$2_items"
    root_sql "$1" "SELECT id, name, price, stock FROM shop.products ORDER BY id" > "$TMP/$2_stock"
}

step "Snapshot on db1 (the primary): all orders, order lines and stock"
snapshot sna_db1 db1
echo "   db1: $(wc -l < "$TMP/db1_orders") orders, $(wc -l < "$TMP/db1_items") order lines, $(wc -l < "$TMP/db1_stock") products"

step "docker stop sna_db1, then ./scripts/promote_db2.sh"
docker stop sna_db1 > /dev/null
if ./scripts/promote_db2.sh | sed 's/^/   | /'; then
    echo "   promotion done"
else
    fail "promote_db2.sh failed"
fi

step "Compare db2 (the new primary) with the db1 snapshot"
snapshot sna_db2 db2
same=yes
for part in orders items stock; do
    if diff "$TMP/db1_$part" "$TMP/db2_$part" > "$TMP/diff_$part"; then
        echo "   $part: identical ($(wc -l < "$TMP/db2_$part") rows)"
    else
        echo "   $part: DIFFERENT:"; sed 's/^/     /' "$TMP/diff_$part"
        same=no
    fi
done
[ "$same" = "yes" ] && pass "db2 has exactly the same orders, order lines and stock as db1 had: nothing lost" \
    || fail "db2 differs from the db1 snapshot"
echo "   Note: nothing was lost here because db1 was stopped cleanly and db2 is only ~0.3 s"
echo "   behind. If db1 CRASHED within those ~0.3 s after an order, that order could be"
echo "   missing on db2: asynchronous replication, our known limit."

step "./scripts/check_consistency.sh (on db2)"
if ./scripts/check_consistency.sh | sed 's/^/   | /'; then
    pass "consistency check on db2 after the failover"; CONS1=PASS
else
    fail "consistency check on db2 after the failover"; CONS1=FAIL
fi

step "2 more orders on db2 (clicking again with the same key if the shop says 'try again')"
E1="$(buy_with_retry "$U1" 1 1 "testd-11-$RUN")"
E2="$(buy_with_retry "$U2" 5 2 "testd-12-$RUN")"
expect "u1: 1 x product 1 (try ${E1##* })" 201 "${E1% *}"
expect "u2: 2 x product 5 (try ${E2##* })" 201 "${E2% *}"
ORDERS_DB2="$(root_sql sna_db2 "SELECT COUNT(*) FROM shop.orders o JOIN shop.users u ON u.id = o.user_id
                                WHERE u.username LIKE 'testd-%-$RUN'")"
echo "   orders of this test on db2: $ORDERS_DB2 (expected 12)"
[ "$ORDERS_DB2" = "12" ] || fail "expected 12 orders on db2, found $ORDERS_DB2"

step "./scripts/check_consistency.sh again (on db2, with the new orders)"
if ./scripts/check_consistency.sh | sed 's/^/   | /'; then
    pass "consistency check on db2 after 2 more orders"; CONS2=PASS
else
    fail "consistency check on db2 after 2 more orders"; CONS2=FAIL
fi

echo
echo "NOTE: db2 is now the primary. Back to normal: ./scripts/reset_all.sh"
finish "$(wc -l < "$TMP/db1_orders") orders + $(wc -l < "$TMP/db1_items") lines compared db1 -> db2: identical=$same; consistency $CONS1 / $CONS2; $ORDERS_DB2 test orders on db2 at the end"
