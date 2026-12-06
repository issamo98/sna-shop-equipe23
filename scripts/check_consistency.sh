#!/usr/bin/env bash
# Phase 5: is the shop's data consistent?
# Runs on the CURRENT primary (db1 normally, db2 after promote_db2.sh) and
# compares it with what the app reports. Prints PASS/FAIL for a) to f);
# exits 1 if any failed. It only reads, it changes nothing.
#
# Usage:  ./scripts/check_consistency.sh

source "$(dirname "$0")/common.sh"

SHOP="http://localhost:8090"
FAILURES=0

pass() { echo "PASS [$1] $2"; }
fail() { echo "FAIL [$1] $2"; FAILURES=$((FAILURES + 1)); }

# ---- Which database is the primary? -----------------------------------------
# The primary is the one that accepts writes (read_only = 0).
if [ "$(root_sql sna_db2 "SELECT @@GLOBAL.read_only" 2>/dev/null)" = "0" ]; then
    PRIMARY=sna_db2
else
    PRIMARY=sna_db1
fi
echo "Checking the primary: $PRIMARY"

# db <SQL>   run a query on the primary
db() {
    root_sql "$PRIMARY" "$1"
}

# ---- a) the app reports the same as the database ------------------------------
# GET /api/admin/report through nginx -> HAProxy -> app -> HAProxy -> primary.
# Compare: number of orders, number of order lines, stock of every product.
report="$(curl -s --max-time 10 "$SHOP/api/admin/report" || true)"
app_orders="$(echo "$report" | jq '.orders | length' 2>/dev/null || echo "?")"
app_lines="$(echo "$report" | jq '[.orders[].items | length] | add // 0' 2>/dev/null || echo "?")"
app_stock="$(echo "$report" | jq -r '.products[] | "\(.id)=\(.stock)"' 2>/dev/null | tr '\n' ' ')"
app_server="$(echo "$report" | jq -r '.server' 2>/dev/null || echo "?")"
db_orders="$(db "SELECT COUNT(*) FROM shop.orders")"
db_lines="$(db "SELECT COUNT(*) FROM shop.order_items")"
db_stock="$(db "SELECT CONCAT(id, '=', stock) FROM shop.products ORDER BY id" | tr '\n' ' ')"
if [ "$app_orders" = "$db_orders" ] && [ "$app_lines" = "$db_lines" ] && [ "$app_stock" = "$db_stock" ]; then
    pass a "app ($app_server) and $PRIMARY agree: $db_orders orders, $db_lines order lines, stock (id=stock) $db_stock"
else
    fail a "app says $app_orders orders / $app_lines lines / stock $app_stock; $PRIMARY says $db_orders / $db_lines / $db_stock"
fi

# ---- b) every missing unit is in an order: seed stock - sold = stock now -------
# Starting stock comes from db/seed.sql. Each line there looks like
#     ('Wireless Ergonomic Mouse', 39.99, 35),
# sed keeps "name|stock":  Wireless Ergonomic Mouse|35
mismatches=""
checked=0
while IFS='|' read -r name seed_stock; do
    now_and_sold="$(db "SELECT p.stock, COALESCE(SUM(oi.quantity), 0)
                        FROM shop.products p
                        LEFT JOIN shop.order_items oi ON oi.product_id = p.id
                        WHERE p.name = '$name'
                        GROUP BY p.id")"
    now="$(echo "$now_and_sold" | awk '{print $1}')"
    sold="$(echo "$now_and_sold" | awk '{print $2}')"
    checked=$((checked + 1))
    if [ "$now" != "$((seed_stock - sold))" ]; then
        mismatches="$mismatches [$name: seed $seed_stock - sold $sold should be $((seed_stock - sold)), stock is $now]"
    fi
done < <(grep -E "^\s*\('" db/seed.sql | sed -E "s/^\s*\('([^']*)', [0-9.]+, ([0-9]+)\).*/\1|\2/")
sold_total="$(db "SELECT COALESCE(SUM(quantity), 0) FROM shop.order_items")"
if [ -z "$mismatches" ] && [ "$checked" -gt 0 ]; then
    pass b "for all $checked seed products: seed stock - units sold = stock now ($sold_total units sold in total)"
else
    fail b "stock does not match the orders:$mismatches"
fi

# ---- c) no negative stock -------------------------------------------------------
negative="$(db "SELECT COUNT(*) FROM shop.products WHERE stock < 0")"
if [ "$negative" = "0" ]; then
    pass c "no product has negative stock (lowest stock: $(db "SELECT MIN(stock) FROM shop.products"))"
else
    fail c "$negative product(s) with negative stock"
fi

# ---- d) no order_key used twice --------------------------------------------------
dupes="$(db "SELECT COUNT(*) FROM (SELECT order_key FROM shop.orders
             GROUP BY order_key HAVING COUNT(*) > 1) AS d")"
if [ "$dupes" = "0" ]; then
    pass d "no duplicate order_key ($db_orders orders, $(db "SELECT COUNT(DISTINCT order_key) FROM shop.orders") different keys)"
else
    fail d "$dupes order_key(s) used more than once"
fi

# ---- e) every order total = sum of its lines (quantity x unit price) ------------
wrong_totals="$(db "SELECT COUNT(*) FROM shop.orders o
                    WHERE o.total <> (SELECT SUM(oi.quantity * oi.unit_price)
                                      FROM shop.order_items oi WHERE oi.order_id = o.id)")"
if [ "$wrong_totals" = "0" ]; then
    pass e "every order total = SUM(quantity x unit_price) of its lines"
else
    fail e "$wrong_totals order(s) with a wrong total"
fi

# ---- f) no order without lines ----------------------------------------------------
empty="$(db "SELECT COUNT(*) FROM shop.orders o
             WHERE NOT EXISTS (SELECT 1 FROM shop.order_items oi WHERE oi.order_id = o.id)")"
if [ "$empty" = "0" ]; then
    pass f "no order without items"
else
    fail f "$empty order(s) without any items"
fi

echo
if [ "$FAILURES" -gt 0 ]; then
    echo "Consistency check: $FAILURES test(s) FAILED."
    exit 1
fi
echo "Consistency check: all tests PASSED."
