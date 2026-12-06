#!/usr/bin/env bash
# Phase 4 checks: does nginx serve the shop and pass the API on to HAProxy?
# Prints PASS or FAIL for each test a) to d); exits 1 if any failed.
#
# WARNING: test d) STOPS sna_haproxy for a few seconds (the shop is down
# meanwhile). It is always started again, even if the script fails halfway.
#
# Start everything first:   ./scripts/setup_db.sh && docker compose up -d
# Usage:                    ./scripts/check_frontend.sh

source "$(dirname "$0")/common.sh"

SHOP="http://localhost:8090"     # nginx, the customers' entry
FAILURES=0

pass() { echo "PASS [$1] $2"; }
fail() { echo "FAIL [$1] $2"; FAILURES=$((FAILURES + 1)); }

# IP address of a container on our network sna_net
ip_of() {
    docker inspect -f '{{(index .NetworkSettings.Networks "sna_net").IPAddress}}' "$1" 2>/dev/null || true
}

# Remove the placeholder containers of test d (sna_ipgrab1, sna_ipgrab2, ...).
remove_placeholders() {
    for name in $(docker ps -a --format '{{.Names}}' | grep '^sna_ipgrab'); do
        docker rm -f "$name" > /dev/null
    done
}

# Temporary folder for curl's output files; removed at the end.
TMP="$(mktemp -d)"

# Always: remove the placeholder container and make sure HAProxy runs.
cleanup() {
    rm -rf "$TMP"
    remove_placeholders
    if [ "$(docker inspect -f '{{.State.Running}}' sna_haproxy 2>/dev/null)" != "true" ]; then
        docker start sna_haproxy > /dev/null
    fi
}
trap cleanup EXIT

# ---- a) every page and file loads -----------------------------------------
codes=""
all_ok=yes
for file in / login.html cart.html orders.html admin.html style.css common.js \
            catalogue.js login.js cart.js orders.js admin.js; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$SHOP/${file#/}" || true)"
    codes="$codes $file=$code"
    [ "$code" = "200" ] || all_ok=no
done
title="$(curl -s --max-time 10 "$SHOP/" | grep -o '<title>[^<]*</title>' || true)"
if [ "$all_ok" = "yes" ] && [ -n "$title" ]; then
    pass a "all pages and files answer 200 on :8090, home page $title"
else
    fail a "some files did not answer 200:$codes"
fi

# ---- b) /api/products through nginx: JSON + X-Served-By, both apps seen -----
# 10 requests. Each must be 200 with a JSON list of products and an
# X-Served-By header (nginx must not drop it). Both app1 and app2 must appear.
servers=""
bad=0
for i in $(seq 1 10); do
    curl -s -D "$TMP/headers" -o "$TMP/body" --max-time 10 "$SHOP/api/products" || true
    code="$(head -1 "$TMP/headers" | awk '{print $2}')"
    by="$(grep -i '^x-served-by:' "$TMP/headers" | awk '{print $2}' | tr -d '\r')"
    # jq -e: exit code 0 only if the answer is a non-empty JSON list
    if [ "$code" = "200" ] && jq -e 'type == "array" and length > 0' "$TMP/body" > /dev/null; then
        servers="$servers $by"
    else
        bad=$((bad + 1))
    fi
done
count="$(jq 'length' "$TMP/body")"
if [ "$bad" = "0" ] && [[ "$servers" == *app1* ]] && [[ "$servers" == *app2* ]]; then
    pass b "10 x GET /api/products via nginx: 200 + JSON list of $count products; X-Served-By:$servers"
else
    fail b "$bad bad answers; X-Served-By:$servers"
fi

# ---- c) /health through nginx ----------------------------------------------
body="$(curl -s --max-time 10 "$SHOP/health" || true)"
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$SHOP/health" || true)"
if [ "$code" = "200" ] && [ "$(echo "$body" | jq -r '.status')" = "ok" ]; then
    pass c "GET /health via nginx = $code $body"
else
    fail c "GET /health via nginx = $code $body"
fi

# ---- d) HAProxy restarts with a NEW IP address: the shop still works --------
# nginx must look up "haproxy" again (resolver 127.0.0.11 in nginx.conf).
# A plain "docker restart" usually gives the container its OLD IP back, which
# would prove nothing. So while HAProxy is stopped, we start small placeholder
# containers (they only "sleep") until one of them holds HAProxy's old IP.
# (Docker always hands out the lowest free address, so it may take a few.)
# HAProxy then has to start with a different IP.
ip_before="$(ip_of sna_haproxy)"
docker stop sna_haproxy > /dev/null
for n in $(seq 1 10); do
    docker run -d --rm --name "sna_ipgrab$n" --network sna_net \
        --entrypoint sleep haproxy:3.2 120 > /dev/null
    [ "$(ip_of "sna_ipgrab$n")" = "$ip_before" ] && break
done
docker start sna_haproxy > /dev/null
ip_after="$(ip_of sna_haproxy)"
remove_placeholders

# Wait (max 30 s) until the shop answers again: HAProxy must first see the
# apps UP (2 good checks) and nginx must ask the DNS again (every 10 s).
t0="$(date +%s)"
code=000
for i in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$SHOP/api/products" || true)"
    [ "$code" = "200" ] && break
    sleep 1
done
took=$(( $(date +%s) - t0 ))
if [ "$ip_before" = "$ip_after" ]; then
    fail d "HAProxy kept its IP ($ip_before), so the test proves nothing"
elif [ "$code" = "200" ]; then
    pass d "HAProxy restarted with a new IP ($ip_before -> $ip_after); shop via nginx answers 200 again after ${took} s"
else
    fail d "HAProxy has a new IP ($ip_before -> $ip_after) but the shop answered $code for 30 s"
fi

echo
if [ "$FAILURES" -gt 0 ]; then
    echo "Phase 4 check: $FAILURES test(s) FAILED."
    exit 1
fi
echo "Phase 4 check: all tests PASSED."
