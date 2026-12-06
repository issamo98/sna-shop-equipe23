#!/usr/bin/env bash
# Test A: an app server fails while customers are using the shop.
#
# For 35 s a "customer" sends one request every 0.2 s through the shop (nginx).
# At 5 s we stop app1, at 18 s we start it again. Expected: (almost) no failed
# request, app2 answers alone while app1 is down, both answer again after.
# We also place an order while app1 is down.
#
# Usage:  ./tests/test_a_app_failure.sh      (output also in evidence/test_a_app_failure.txt)

source "$(dirname "$0")/helpers.sh"
start_evidence test_a_app_failure.txt
echo "=== Test A: app server failure ==="

# If the test stops halfway, app1 must not stay stopped.
trap 'docker start sna_app1 > /dev/null 2>&1 || true' EXIT

step "Check the platform is in the normal state"
require_normal_state

step "Prepare a customer with 1 item in the cart (for the order during the failure)"
TOKEN="$(new_user "testa-buyer-$RUN")"
echo "   cart: HTTP $(set_cart "$TOKEN" 1 1)"

# ---- The traffic loop ----------------------------------------------------------
# Runs in the background ("&"): one request every 0.2 s until 35 s have passed
# (by the clock, so a slow request cannot shift the timeline).
# Each line of the log: <ms since start> <HTTP code> <server that answered>
LOG="$(mktemp)"
traffic() {
    local start_ms now_ms result
    start_ms="$(date +%s%3N)"
    while true; do
        now_ms=$(( $(date +%s%3N) - start_ms ))
        [ "$now_ms" -lt 35000 ] || break
        result="$(curl -s -o /dev/null -D - --max-time 5 "$SHOP/api/products" \
            | tr -d '\r' \
            | awk 'NR == 1 { code = $2 } tolower($1) == "x-served-by:" { by = $2 } END { print code, by }' || true)"
        echo "$now_ms $result" >> "$LOG"
        sleep 0.2
    done
}

step "Start the traffic: 1 request every 0.2 s for 35 s, through nginx :8090"
traffic &
TRAFFIC_PID=$!
T0="$(date +%s)"

sleep 5
step "At $(( $(date +%s) - T0 )) s: docker stop sna_app1"
docker stop sna_app1 > /dev/null
echo "   app1 stopped."

sleep 5
step "At $(( $(date +%s) - T0 )) s: place an order while app1 is down"
ORDER="$(place_order "$TOKEN" "testa-order-$RUN")"
echo "   POST /api/orders -> HTTP ${ORDER% *}, order #${ORDER#* }; HAProxy says app1 is $(haproxy_field apps app1 18)"

sleep 8
step "At $(( $(date +%s) - T0 )) s: docker start sna_app1"
docker start sna_app1 > /dev/null
echo "   app1 started."

step "Wait for the traffic to finish (35 s in total)"
wait "$TRAFFIC_PID"

# ---- Results ---------------------------------------------------------------------
step "Results"
total="$(wc -l < "$LOG")"
failed="$(awk '$2 != "200"' "$LOG" | wc -l)"
# Slowest answer: the biggest time between two requests, minus the 0.2 s pause.
slowest_ms="$(awk 'NR > 1 { gap = $1 - prev; if (gap > max) max = gap } { prev = $1 } END { print max - 200 }' "$LOG")"
echo "   Requests: $total, failed (not 200): $failed, slowest answer: ${slowest_ms} ms"
echo "   Timeline, per 5 seconds (app1 / app2 / failed):"
# Group the log lines by 5-second slot and count who answered in each slot.
awk '{ slot = int($1 / 5000) * 5
       if ($2 != "200") bad[slot]++; else if ($3 == "app1") a1[slot]++; else if ($3 == "app2") a2[slot]++
       seen[slot] = 1 }
     END { for (s = 0; s < 35; s += 5) if (seen[s])
               printf "     %2d-%2d s: app1=%-3d app2=%-3d failed=%d\n", s, s + 5, a1[s], a2[s], bad[s] }' "$LOG"

# Phases: before = 0-5 s; during = 7-18 s (app1 surely gone, not yet started);
# after = 28-35 s (app1 surely back: it needs ~5 s to become UP again).
before="$(awk '$1 < 5000 { print $3 }' "$LOG" | sort -u | tr '\n' ' ')"
during="$(awk '$1 >= 7000 && $1 < 18000 && $2 == "200" { print $3 }' "$LOG" | sort -u | tr '\n' ' ')"
after="$(awk '$1 >= 28000 { print $3 }' "$LOG" | sort -u | tr '\n' ' ')"
echo "   Who answered: before = $before| app1 down = $during| after = $after"

[ "$failed" = "0" ] && pass "no request failed ($total requests)" || fail "$failed of $total requests failed"
[ "$before" = "app1 app2 " ] && pass "before the failure both servers answered" || fail "before: $before"
[ "$during" = "app2 " ] && pass "while app1 was down only app2 answered" || fail "during: $during"
[ "$after" = "app1 app2 " ] && pass "after the restart both servers answer again" || fail "after: $after"
[ "${ORDER% *}" = "201" ] && pass "order placed while app1 was down (201, order #${ORDER#* })" || fail "order during failure: HTTP ${ORDER% *}"
rm -f "$LOG"

finish "$failed failed of $total requests (slowest ${slowest_ms} ms); order during failure HTTP ${ORDER% *}"
