#!/usr/bin/env bash
# Test B: the primary database (db1) fails.
#
# Expected: reads come back by themselves after a short gap (HAProxy switches
# DB traffic to db2), writes get 503 because db2 is read-only, and after the
# manual promotion (scripts/promote_db2.sh) orders work again.
#
# WARNING: leaves the platform with db2 as primary. Back to normal:
#          ./scripts/reset_all.sh
#
# Usage:  ./tests/test_b_db_failover.sh      (output also in evidence/test_b_db_failover.txt)

source "$(dirname "$0")/helpers.sh"
start_evidence test_b_db_failover.txt
echo "=== Test B: primary database failure ==="

step "Check the platform is in the normal state"
require_normal_state

step "A customer orders 2 x product 1 BEFORE the failure (goes to db1)"
TOKEN="$(new_user "testb-buyer-$RUN")"
BEFORE="$(buy "$TOKEN" 1 2 "testb-before-$RUN")"
echo "   POST /api/orders -> HTTP ${BEFORE% *}, order #${BEFORE#* }"
for i in $(seq 1 25); do         # wait (max 5 s) until db2 has a copy of it
    [ "$(root_sql sna_db2 "SELECT COUNT(*) FROM shop.orders WHERE order_key = 'testb-before-$RUN'")" = "1" ] && break
    sleep 0.2
done
echo "   copy on db2: $(root_sql sna_db2 "SELECT COUNT(*) FROM shop.orders WHERE order_key = 'testb-before-$RUN'") order"

step "docker stop sna_db1, then read the catalogue every 0.5 s for 25 s"
# Why watch for a fixed 25 s (and not stop at the first good answer)? While
# HAProxy is still sending DB traffic to the dead db1, the apps' /health
# (which runs SELECT 1) also fails, so HAProxy can take app1/app2 out for a
# few seconds too: the shop "flickers" before it is stable on db2. The real
# gap ends at the LAST failed read.
docker stop sna_db1 > /dev/null
t0="$(date +%s%3N)"
READS="$(mktemp)"
while [ $(( $(date +%s%3N) - t0 )) -lt 25000 ]; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$SHOP/api/products" || true)"
    echo "$(( $(date +%s%3N) - t0 )) $code" >> "$READS"
    sleep 0.5
done
failed_reads="$(awk '$2 != "200"' "$READS" | wc -l)"
total_reads="$(wc -l < "$READS")"
first_fail_ms="$(awk '$2 != "200" { print $1; exit }' "$READS")"
last_fail_ms="$(awk '$2 != "200" { t = $1 } END { print t + 0 }' "$READS")"
last5s_ok="$(awk '$1 >= 20000 && $2 != "200"' "$READS" | wc -l)"
gap_s="$(awk -v ms="$last_fail_ms" 'BEGIN { printf "%.1f", ms / 1000 }')"
echo "   $failed_reads of $total_reads reads failed; first failure at $(awk -v ms="${first_fail_ms:-0}" 'BEGIN { printf "%.1f", ms / 1000 }') s, last failure at ${gap_s} s after db1 stopped"
echo "   Reads per 5 s (ok / failed):"
awk '{ s = int($1 / 5000) * 5; if ($2 == "200") ok[s]++; else bad[s]++ }
     END { for (s = 0; s < 25; s += 5) printf "     %2d-%2d s: ok=%-3d failed=%d\n", s, s + 5, ok[s], bad[s] }' "$READS"
rm -f "$READS"
echo "   HAProxy now: db1=$(haproxy_field mysql db1 18), db2=$(haproxy_field mysql db2 18), app1=$(haproxy_field apps app1 18), app2=$(haproxy_field apps app2 18)"

step "Try to write (add to cart) before promotion: db2 is read-only"
DURING="$(set_cart "$TOKEN" 2 1)"
echo "   POST /api/cart -> HTTP $DURING"

step "./scripts/promote_db2.sh"
if ./scripts/promote_db2.sh | sed 's/^/   | /'; then PROMOTED=yes; else PROMOTED=no; fi

step "A customer orders 1 x product 2 AFTER the promotion (goes to db2)"
# buy_with_retry (tests/helpers.sh) clicks again, with the same order_key,
# if the shop says "try again" (it can still flicker right after the switch).
AFTER="$(buy_with_retry "$TOKEN" 2 1 "testb-after-$RUN")"
try="${AFTER##* }"            # last word = number of tries
AFTER="${AFTER% *}"           # the rest = "<code> <order id>"
echo "   POST /api/orders -> HTTP ${AFTER% *}, order #${AFTER#* } (try $try)"

step "Reads: catalogue and 'my orders' (both orders must be there)"
READ="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$SHOP/api/products" || true)"
MINE="$(curl -s --max-time 5 "$SHOP/api/orders" -H "Authorization: Bearer $TOKEN" | jq -r '[.[].order_key] | join(" ")' 2>/dev/null || true)"
echo "   GET /api/products -> HTTP $READ; my orders: $MINE"

step "Results"
[ "${BEFORE% *}" = "201" ] && pass "order before the failure: 201" || fail "order before: HTTP ${BEFORE% *}"
[ "$last5s_ok" = "0" ] \
    && pass "reads came back by themselves and stayed up: last failed read ${gap_s} s after db1 stopped ($failed_reads of $total_reads reads failed)" \
    || fail "reads were still failing 20-25 s after db1 stopped"
[ "$DURING" = "503" ] && pass "write before promotion refused with 503 (shown as 'try again' banner)" \
    || fail "write before promotion: HTTP $DURING (expected 503)"
[ "$PROMOTED" = "yes" ] && pass "promote_db2.sh finished" || fail "promote_db2.sh failed"
[ "${AFTER% *}" = "201" ] && pass "order after the promotion: 201 (try $try)" || fail "order after: HTTP ${AFTER% *}"
[ "$READ" = "200" ] && [[ "$MINE" == *"testb-before-$RUN"* ]] && [[ "$MINE" == *"testb-after-$RUN"* ]] \
    && pass "reads OK, both orders (before and after the failure) are visible" \
    || fail "reads: HTTP $READ, orders: $MINE"

echo
echo "NOTE: db2 is now the primary. Back to normal: ./scripts/reset_all.sh"
finish "read gap ${gap_s} s ($failed_reads of $total_reads reads failed); write before promotion HTTP $DURING; order after promotion HTTP ${AFTER% *} (try $try)"
