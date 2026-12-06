#!/usr/bin/env bash
# Test C: how are requests shared between app1 and app2?
#
# 100 requests through the shop (nginx). We count who answered, two ways:
#   1. from the X-Served-By header of each answer (what the customer sees);
#   2. from HAProxy's own counters on the stats page (column "stot" = total
#      connections sent to each server), read before and after.
# Expected with roundrobin: 50 / 50 (allowed: +-2), and both ways agree.
#
# Usage:  ./tests/test_c_distribution.sh     (output also in evidence/test_c_distribution.txt)

source "$(dirname "$0")/helpers.sh"
start_evidence test_c_distribution.txt
echo "=== Test C: request distribution ==="

step "Check the platform is in the normal state"
require_normal_state

step "Read HAProxy's counters before"
stot1_before="$(haproxy_field apps app1 8)"
stot2_before="$(haproxy_field apps app2 8)"
echo "   HAProxy stot: app1=$stot1_before app2=$stot2_before"

step "Send 100 requests: GET /api/products through nginx :8090"
app1=0; app2=0; other=0
for i in $(seq 1 100); do
    by="$(curl -s -o /dev/null -D - --max-time 5 "$SHOP/api/products" \
        | tr -d '\r' | awk 'tolower($1) == "x-served-by:" { print $2 }' || true)"
    case "$by" in
        app1) app1=$((app1 + 1)) ;;
        app2) app2=$((app2 + 1)) ;;
        *)    other=$((other + 1)) ;;
    esac
done
echo "   X-Served-By: app1=$app1 app2=$app2 no-answer/other=$other"

step "Read HAProxy's counters after"
stot1_after="$(haproxy_field apps app1 8)"
stot2_after="$(haproxy_field apps app2 8)"
d1=$((stot1_after - stot1_before))
d2=$((stot2_after - stot2_before))
echo "   HAProxy stot: app1=$stot1_after app2=$stot2_after -> sent during the test: app1=$d1 app2=$d2"

step "Results"
echo "   +-----------+---------------+-----------------+"
echo "   | server    | X-Served-By   | HAProxy (stot)  |"
echo "   +-----------+---------------+-----------------+"
printf "   | app1      | %13s | %15s |\n" "$app1" "$d1"
printf "   | app2      | %13s | %15s |\n" "$app2" "$d2"
echo "   +-----------+---------------+-----------------+"

[ "$other" = "0" ] && pass "all 100 requests answered" || fail "$other requests without an answer"
if [ "$app1" -ge 48 ] && [ "$app1" -le 52 ] && [ "$app2" -ge 48 ] && [ "$app2" -le 52 ]; then
    pass "roundrobin split $app1 / $app2 (expected 50 / 50, +-2)"
else
    fail "split $app1 / $app2 is not 50 / 50 (+-2)"
fi
if [ "$d1" = "$app1" ] && [ "$d2" = "$app2" ]; then
    pass "HAProxy's own counters agree with the X-Served-By headers"
else
    fail "HAProxy counted $d1 / $d2, headers say $app1 / $app2"
fi

finish "split app1=$app1 / app2=$app2 (HAProxy: $d1 / $d2)"
