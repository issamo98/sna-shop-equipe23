#!/usr/bin/env bash
# Phase 2 checks: do the two app servers behave correctly?
# Talks to app1 (:8001) and app2 (:8002) directly, and looks at the DB to
# confirm. Prints PASS or FAIL for each test a) to g); exits 1 if any failed.
#
# The tests use their own product, users and orders (all named "checkapp-..."),
# so the real shop data is never touched. Everything is deleted at the end.
#
# Start the apps first:   docker compose up -d --build app1 app2
# Usage:                  ./scripts/check_app.sh

source "$(dirname "$0")/common.sh"

APP1="http://localhost:8001"
APP2="http://localhost:8002"
PASSWORD="checkapp-pass-123"
FAILURES=0

pass() { echo "PASS [$1] $2"; }
fail() { echo "FAIL [$1] $2"; FAILURES=$((FAILURES + 1)); }

# Temporary folder for curl's output files; removed at the end.
TMP="$(mktemp -d)"

# ---- HTTP helper -------------------------------------------------------------
# api <METHOD> <URL> [TOKEN] [JSON_BODY]
# After the call, three variables hold the answer:
#   CODE       HTTP status (200, 409, ...; 000 if the server did not answer)
#   BODY       the JSON text of the response
#   SERVED_BY  the X-Served-By header (app1 or app2)
api() {
    local method="$1" url="$2" token="${3:-}" data="${4:-}"
    local args=(-s -X "$method" -o "$TMP/body" -D "$TMP/headers" -w '%{http_code}' --max-time 15)
    if [ -n "$token" ]; then
        args+=(-H "Authorization: Bearer $token")
    fi
    if [ -n "$data" ]; then
        args+=(-H "Content-Type: application/json" -d "$data")
    fi
    CODE="$(curl "${args[@]}" "$url" || true)"
    BODY="$(cat "$TMP/body" 2>/dev/null || true)"
    SERVED_BY="$(grep -i '^x-served-by:' "$TMP/headers" 2>/dev/null | awk '{print $2}' | tr -d '\r' || true)"
}

# Register a user and print a login token for it (register on one app,
# login on the other: already a small test of "both apps share the same DB").
new_user_token() {
    local name="$1"
    api POST "$APP1/api/register" "" "{\"username\":\"$name\",\"password\":\"$PASSWORD\"}"
    api POST "$APP2/api/login"    "" "{\"username\":\"$name\",\"password\":\"$PASSWORD\"}"
    echo "$BODY" | jq -r '.token'
}

# Current stock of our test product, read straight from db1 (the truth).
stock() {
    root_sql sna_db1 "SELECT stock FROM shop.products WHERE id = $PID"
}

# ---- Cleanup -----------------------------------------------------------------
# Order matters because of the foreign keys: orders first (their order_items
# go with them, ON DELETE CASCADE), then users (their cart_items go with them),
# then the test product.
cleanup() {
    root_sql sna_db1 "
        DELETE FROM shop.orders WHERE user_id IN
            (SELECT id FROM shop.users WHERE username LIKE 'checkapp-%');
        DELETE FROM shop.users    WHERE username LIKE 'checkapp-%';
        DELETE FROM shop.products WHERE name = 'checkapp-product';" || true
}
trap 'cleanup; rm -rf "$TMP"' EXIT
cleanup   # start clean, in case an earlier run was interrupted

# Wait (max 30 s) until both apps answer /health, e.g. right after a start.
for i in $(seq 1 30); do
    api GET "$APP1/health"; c1="$CODE"
    api GET "$APP2/health"; c2="$CODE"
    [ "$c1" = "200" ] && [ "$c2" = "200" ] && break
    sleep 1
done

# Our own test product: 10 units at 10.00
root_sql sna_db1 "INSERT INTO shop.products (name, price, stock) VALUES ('checkapp-product', 10.00, 10)"
PID="$(root_sql sna_db1 "SELECT id FROM shop.products WHERE name = 'checkapp-product'")"

# ---- a) /health answers 200 on both servers ----------------------------------
api GET "$APP1/health"; c1="$CODE"; s1="$SERVED_BY"
api GET "$APP2/health"; c2="$CODE"; s2="$SERVED_BY"
if [ "$c1" = "200" ] && [ "$c2" = "200" ] && [ "$s1" = "app1" ] && [ "$s2" = "app2" ]; then
    pass a "/health is 200 on app1 (X-Served-By=$s1) and app2 (X-Served-By=$s2)"
else
    fail a "/health app1=$c1 ($s1), app2=$c2 ($s2)"
fi

# ---- b) a token made by app1 works on app2 (stateless login) -----------------
api POST "$APP1/api/register" "" "{\"username\":\"checkapp-buyer\",\"password\":\"$PASSWORD\"}"
reg="$CODE"
api POST "$APP1/api/login" "" "{\"username\":\"checkapp-buyer\",\"password\":\"$PASSWORD\"}"
login="$CODE"
TOKEN="$(echo "$BODY" | jq -r '.token')"
api GET "$APP2/api/cart" "$TOKEN"
if [ "$reg" = "201" ] && [ "$login" = "200" ] && [ "$CODE" = "200" ] && [ "$SERVED_BY" = "app2" ]; then
    pass b "registered + logged in on app1, the token works on app2 (GET /api/cart = 200)"
else
    fail b "register=$reg, login=$login, cart on app2=$CODE ($SERVED_BY)"
fi

# ---- c) an order decreases stock by exactly the quantity ordered -------------
before="$(stock)"
api POST "$APP1/api/cart" "$TOKEN" "{\"product_id\":$PID,\"quantity\":2}"
api POST "$APP2/api/orders" "$TOKEN" '{"order_key":"checkapp-c"}'
order_code="$CODE"
after="$(stock)"
if [ "$order_code" = "201" ] && [ "$after" -eq $((before - 2)) ]; then
    pass c "ordered 2 on app2 (201), stock $before -> $after"
else
    fail c "order=$order_code, stock $before -> $after (expected $((before - 2)))"
fi

# ---- d) same order_key twice, once per server = ONE order ---------------------
before="$(stock)"
api POST "$APP1/api/cart" "$TOKEN" "{\"product_id\":$PID,\"quantity\":1}"
api POST "$APP1/api/orders" "$TOKEN" '{"order_key":"checkapp-d"}'
code1="$CODE"; id1="$(echo "$BODY" | jq -r '.id')"
api POST "$APP2/api/orders" "$TOKEN" '{"order_key":"checkapp-d"}'
code2="$CODE"; id2="$(echo "$BODY" | jq -r '.id')"
count="$(root_sql sna_db1 "SELECT COUNT(*) FROM shop.orders WHERE order_key = 'checkapp-d'")"
after="$(stock)"
if [ "$code1" = "201" ] && [ "$code2" = "200" ] && [ "$id1" = "$id2" ] \
   && [ "$count" = "1" ] && [ "$after" -eq $((before - 1)) ]; then
    pass d "app1 created order $id1 (201), app2 returned the same order $id2 (200); 1 row in DB, stock $before -> $after"
else
    fail d "app1=$code1/id $id1, app2=$code2/id $id2, rows in DB=$count, stock $before -> $after"
fi

# ---- e) ordering more than the stock = 409, stock unchanged ------------------
before="$(stock)"
too_many=$((before + 5))
api POST "$APP1/api/cart" "$TOKEN" "{\"product_id\":$PID,\"quantity\":$too_many}"
api POST "$APP1/api/orders" "$TOKEN" '{"order_key":"checkapp-e"}'
order_code="$CODE"; detail="$(echo "$BODY" | jq -r '.detail')"
after="$(stock)"
api DELETE "$APP1/api/cart/$PID" "$TOKEN"     # empty the cart again
if [ "$order_code" = "409" ] && [ "$after" = "$before" ]; then
    pass e "order of $too_many with stock $before rejected (409: $detail), stock still $after"
else
    fail e "order=$order_code, stock $before -> $after"
fi

# ---- f) two buyers, one last unit, at the same moment = exactly one wins -----
root_sql sna_db1 "UPDATE shop.products SET stock = 1 WHERE id = $PID"
TOKEN1="$(new_user_token checkapp-race1)"
TOKEN2="$(new_user_token checkapp-race2)"
api POST "$APP1/api/cart" "$TOKEN1" "{\"product_id\":$PID,\"quantity\":1}"
api POST "$APP2/api/cart" "$TOKEN2" "{\"product_id\":$PID,\"quantity\":1}"

# "&" starts each curl in the background, so both requests leave at the same
# time (one to app1, one to app2). "wait" waits until both have finished.
curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "$APP1/api/orders" \
     -H "Authorization: Bearer $TOKEN1" -H "Content-Type: application/json" \
     -d '{"order_key":"checkapp-race1"}' > "$TMP/race1" &
curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST "$APP2/api/orders" \
     -H "Authorization: Bearer $TOKEN2" -H "Content-Type: application/json" \
     -d '{"order_key":"checkapp-race2"}' > "$TMP/race2" &
wait
r1="$(cat "$TMP/race1")"
r2="$(cat "$TMP/race2")"
after="$(stock)"
codes="$(printf '%s\n%s\n' "$r1" "$r2" | sort | tr '\n' ' ')"   # e.g. "201 409 "
if [ "$codes" = "201 409 " ] && [ "$after" = "0" ]; then
    pass f "2 parallel buyers of the last unit: app1=$r1, app2=$r2 (one 201, one 409), stock now $after"
else
    fail f "app1=$r1, app2=$r2, stock now $after (expected one 201, one 409, stock 0)"
fi

# ---- g) the new order reaches db2 within 5 seconds ---------------------------
# The winner of test f is the newest order. We time how long until db2 has it.
start_ms="$(date +%s%3N)"
seen=no
for i in $(seq 1 25); do            # 25 tries x 0.2 s = 5 s
    n="$(root_sql sna_db2 "SELECT COUNT(*) FROM shop.orders WHERE order_key LIKE 'checkapp-race%'")"
    if [ "$n" = "1" ]; then
        seen=yes
        break
    fi
    sleep 0.2
done
took_ms=$(( $(date +%s%3N) - start_ms ))
if [ "$seen" = "yes" ]; then
    pass g "the new order was on db2 after ${took_ms} ms (limit 5000 ms)"
else
    fail g "the new order was NOT on db2 after ${took_ms} ms"
fi

echo
if [ "$FAILURES" -gt 0 ]; then
    echo "Phase 2 check: $FAILURES test(s) FAILED."
    exit 1
fi
echo "Phase 2 check: all tests PASSED."
