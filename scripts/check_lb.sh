#!/usr/bin/env bash
# Phase 3 checks: does HAProxy balance, detect a dead app, and take it back?
# Prints PASS or FAIL for each test a) to f); exits 1 if any failed.
#
# WARNING: test d) STOPS sna_app1 for a few seconds (it is always started
# again at the end, even if the script fails halfway).
#
# Start everything first:   ./scripts/setup_db.sh && docker compose up -d
# Usage:                    ./scripts/check_lb.sh

source "$(dirname "$0")/common.sh"

LB="http://localhost:8080"              # HAProxy web listener
STATS="http://localhost:8404/;csv"      # stats page, as CSV (one line per server)
FAILURES=0

pass() { echo "PASS [$1] $2"; }
fail() { echo "FAIL [$1] $2"; FAILURES=$((FAILURES + 1)); }

[ -n "${STATS_USER:-}" ] && [ -n "${STATS_PASSWORD:-}" ] || die "STATS_USER / STATS_PASSWORD missing in .env"

# ---- Helpers -----------------------------------------------------------------
# stats <proxy> <server> <column>   one value from the HAProxy stats CSV.
# Columns used here: 8 = stot (total connections sent to that server),
# 18 = status (UP / DOWN / ...), 37 = check_status (result of the last check).
stats() {
    curl -s -u "$STATS_USER:$STATS_PASSWORD" "$STATS" \
        | awk -F, -v px="$1" -v sv="$2" -v col="$3" '$1 == px && $2 == sv { print $col }'
}

# wait_status <server> <UP|DOWN> <seconds>   wait until the stats page shows it.
wait_status() {
    for i in $(seq 1 "$3"); do
        [ "$(stats apps "$1" 18)" = "$2" ] && return 0
        sleep 1
    done
    return 1
}

# send10   10 requests to GET /api/products through HAProxy. Sets:
#   SERVERS  who answered each one, e.g. "app1 app2 app1 ..."
#   ERRORS   how many did NOT answer 200
send10() {
    SERVERS=""
    ERRORS=0
    for i in $(seq 1 10); do
        # -D - prints the response headers; we keep the status code (line 1)
        # and the X-Served-By header.
        result="$(curl -s -o /dev/null -D - --max-time 10 "$LB/api/products" \
            | tr -d '\r' \
            | awk 'NR == 1 { code = $2 } tolower($1) == "x-served-by:" { by = $2 } END { print code, by }')"
        code="${result% *}"         # part before the space: "200"
        by="${result#* }"           # part after the space:  "app1"
        [ "$code" = "200" ] || ERRORS=$((ERRORS + 1))
        SERVERS="$SERVERS $by"
    done
    SERVERS="${SERVERS# }"          # remove the leading space
}

# alternates "<list>"   true if the list is 5 x app1 + 5 x app2, never the
# same server twice in a row (= roundrobin).
alternates() {
    local prev="" n1=0 n2=0
    for s in $1; do
        [ "$s" = "$prev" ] && return 1
        [ "$s" = "app1" ] && n1=$((n1 + 1))
        [ "$s" = "app2" ] && n2=$((n2 + 1))
        prev="$s"
    done
    [ "$n1" = "5" ] && [ "$n2" = "5" ]
}

# MariaDB's count of failed/aborted connection attempts. A plain TCP health
# check would make it grow by one every 2 s; a real login (mysql-check) does not.
aborted() {
    root_sql "$1" "SHOW GLOBAL STATUS LIKE 'Aborted_connects'" | awk '{print $2}'
}

# Always: delete the test user, and make sure app1 runs again at the end.
cleanup() {
    root_sql sna_db1 "DELETE FROM shop.users WHERE username = 'checklb-user'" || true
    if [ "$(docker inspect -f '{{.State.Running}}' sna_app1 2>/dev/null)" != "true" ]; then
        docker start sna_app1 > /dev/null
    fi
}
trap cleanup EXIT
cleanup

aborted1_start="$(aborted sna_db1)"
aborted2_start="$(aborted sna_db2)"
start_s="$(date +%s)"

# ---- a) all four servers UP; DB checks are real logins (L7OK) ----------------
# L7OK = the check passed at "layer 7", the application level: HAProxy really
# logged in to MariaDB. A plain TCP check would only show L4OK.
wait_status app1 UP 30 || true
wait_status app2 UP 30 || true
a1="$(stats apps app1 18)"; a2="$(stats apps app2 18)"
d1="$(stats mysql db1 18)"; d2="$(stats mysql db2 18)"
# While a check is running at that very moment, HAProxy shows the last result
# with "* " in front ("* L7OK"): remove it, the result is the same.
c1="$(stats mysql db1 37 | sed 's/^\* //')"; c2="$(stats mysql db2 37 | sed 's/^\* //')"
if [ "$a1 $a2 $d1 $d2" = "UP UP UP UP" ] && [ "$c1 $c2" = "L7OK L7OK" ]; then
    pass a "stats page: app1=$a1 app2=$a2 db1=$d1 db2=$d2; DB checks are real logins (db1=$c1, db2=$c2)"
else
    fail a "stats page: app1=$a1 app2=$a2 db1=$d1 ($c1) db2=$d2 ($c2)"
fi

# ---- b) 10 requests take turns: app1, app2, app1, ... ------------------------
send10
if [ "$ERRORS" = "0" ] && alternates "$SERVERS"; then
    pass b "10 requests, all 200, roundrobin: $SERVERS"
else
    fail b "errors=$ERRORS, served by: $SERVERS"
fi

# ---- c) full path: HAProxy -> app -> HAProxy DB listener -> db1 --------------
# A write (register) through the web listener. It can only succeed if the app
# reached the database through HAProxy's DB listener, and it must land on db1.
db1_before="$(stats mysql db1 8)"
db2_before="$(stats mysql db2 8)"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST "$LB/api/register" \
    -H "Content-Type: application/json" -d '{"username":"checklb-user","password":"checklb-pass-1"}')"
db1_after="$(stats mysql db1 8)"
db2_after="$(stats mysql db2 8)"
on_db1="$(root_sql sna_db1 "SELECT COUNT(*) FROM shop.users WHERE username = 'checklb-user'")"
app_db_host="$(docker exec sna_app1 printenv DB_HOST)"
if [ "$code" = "201" ] && [ "$on_db1" = "1" ] && [ "$app_db_host" = "haproxy" ] \
   && [ "$db1_after" -gt "$db1_before" ] && [ "$db2_after" = "$db2_before" ]; then
    pass c "POST /api/register via HAProxy = $code, user is on db1; apps use DB_HOST=$app_db_host; DB connections db1 $db1_before -> $db1_after, db2 $db2_before -> $db2_after (backup unused)"
else
    fail c "register=$code, user on db1=$on_db1, DB_HOST=$app_db_host, db1 $db1_before -> $db1_after, db2 $db2_before -> $db2_after"
fi

# ---- d) app1 stopped: HAProxy sees it DOWN, app2 answers everything ----------
docker stop sna_app1 > /dev/null
t0="$(date +%s)"
if wait_status app1 DOWN 30; then
    took=$(( $(date +%s) - t0 ))
    send10
    if [ "$ERRORS" = "0" ] && [ "$SERVERS" = "app2 app2 app2 app2 app2 app2 app2 app2 app2 app2" ]; then
        pass d "app1 stopped -> stats shows app1 DOWN after ${took} s; 10 requests all 200, all served by app2"
    else
        fail d "app1 DOWN, but errors=$ERRORS, served by: $SERVERS"
    fi
else
    fail d "app1 stopped, but stats still shows app1 = $(stats apps app1 18) after 30 s"
fi

# ---- e) app1 started again: back UP and back in the rotation -----------------
docker start sna_app1 > /dev/null
t0="$(date +%s)"
if wait_status app1 UP 60; then
    took=$(( $(date +%s) - t0 ))
    send10
    if [ "$ERRORS" = "0" ] && alternates "$SERVERS"; then
        pass e "app1 started -> stats shows app1 UP after ${took} s; roundrobin again: $SERVERS"
    else
        fail e "app1 UP, but errors=$ERRORS, served by: $SERVERS"
    fi
else
    fail e "app1 started, but stats still shows app1 = $(stats apps app1 18) after 60 s"
fi

# ---- f) DB health checks never count as connection errors in MariaDB ---------
aborted1_end="$(aborted sna_db1)"
aborted2_end="$(aborted sna_db2)"
secs=$(( $(date +%s) - start_s ))
if [ "$aborted1_end" = "$aborted1_start" ] && [ "$aborted2_end" = "$aborted2_start" ]; then
    pass f "Aborted_connects unchanged during ${secs} s of checks every 2 s (db1: $aborted1_start -> $aborted1_end, db2: $aborted2_start -> $aborted2_end)"
else
    fail f "Aborted_connects grew (db1: $aborted1_start -> $aborted1_end, db2: $aborted2_start -> $aborted2_end): HAProxy checks are not clean logins"
fi

echo
if [ "$FAILURES" -gt 0 ]; then
    echo "Phase 3 check: $FAILURES test(s) FAILED."
    exit 1
fi
echo "Phase 3 check: all tests PASSED."
