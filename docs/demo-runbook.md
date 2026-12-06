# Live demo runbook (8–10 minutes)

What Issam does **live** in front of the teacher, step by step. Each step has: the **one
command** (terminal), what to **show** (browser), and one sentence to **say**.

## Setup (15 minutes before, not in front of the teacher)

1. Terminal on the VM: `ssh -p 2222 issam@localhost`, then `cd ~/sna-shop`.
2. Rebuild everything clean:
   ```bash
   ./scripts/reset_all.sh
   ```
   Takes **about 2 minutes**. It must end with `Reset done: everything rebuilt from zero and all checks PASSED.`
3. Browser on Windows, three tabs:
   - **Tab 1, shop:** http://localhost:8090
   - **Tab 2, admin page:** http://localhost:8090/admin.html
   - **Tab 3, HAProxy stats:** http://localhost:8404 (login `admin` / `sna_stats_dev_pass`,
     or `STATS_USER` / `STATS_PASSWORD` from `.env`). It refreshes itself every 5 s.
4. Put the terminal and the browser **side by side**, terminal font large.

## The demo

### 1. What runs where (≈ 1 min)

```bash
cat /etc/redhat-release; getenforce; docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
```
- **Show:** Red Hat Enterprise Linux 10, SELinux `Enforcing`, the 6 containers `sna_frontend`,
  `sna_haproxy`, `sna_app1`, `sna_app2`, `sna_db1`, `sna_db2`.
- **Say:** "Everything runs on Red Hat with SELinux on: nginx serves the pages, HAProxy shares the
  load between two identical app servers and picks the database, and db2 is a live copy of db1."

### 2. Normal shopping (≈ 2 min)

- **Do (Tab 1):** "Log in" → *Create an account* (`demo` / `demo1234`). Add 2 products to the cart.
  Cart → **Place order** → green banner "Order #… placed".
- **Show:** the footer **"Served by app1 / app2"** changes from click to click. On **Tab 2** press
  *Refresh* a few times: "This report was answered by app1 … app2 … app1".
  On **Tab 3**: app1 and app2 green, db1 green and active, db2 green and marked "backup".
- **Say:** "Every request can go to either server: the login is a signed token and the cart is in
  the database, so no server keeps anything in memory. That is why we can lose one."

### 3. An app server dies (≈ 1.5 min)

```bash
docker stop sna_app1
```
- **Show (Tab 3):** within about 5 seconds app1 turns **red (DOWN)**. **Tab 1:** keep clicking and
  add something to the cart: everything still works, the footer always says **app2**, and you are
  still logged in.
- **Say:** "HAProxy checks /health every 2 seconds. After 2 failures it takes app1 out, and a request
  that was on its way is retried on app2. Our Test A: 0 failed requests out of about 120."

```bash
docker start sna_app1
```
- **Show:** app1 green again after about 5 s; the footer alternates again.

### 4. The primary database dies (≈ 2 min)

First make sure **something is in the cart** (Tab 1), so you can try to order.

```bash
docker stop sna_db1
```
- **Show (Tab 3):** db1 turns red. For **a few seconds (2 to 11 s in our runs)** the shop may show
  the yellow banner ("The database is switching servers…"), then the catalogue loads again: reads now come from
  **db2**. The cart is still there, because it was copied to db2 too.
- **Do (Tab 1):** Cart → **Place order** → **yellow banner**: the order is refused.
- **Say:** "HAProxy switched to db2 by itself, but db2 is read-only on purpose. The switch to a
  writable db2 is done by a person, so we can never end up with two databases taking different
  orders (split brain). Measured: reads work again after 2 to 11 seconds."

### 5. Promote db2 (≈ 1.5 min)

```bash
./scripts/promote_db2.sh
```
- **Show:** the 4 steps in plain words: (1) db1 → MAINT on HAProxy, (2) db2 finishes applying what
  it received, (3) replication stopped, (4) read-only off. **Tab 3:** db1 shows **MAINT**.
- **Do (Tab 1):** click **Place order** again → **green** "Order #… placed".
- **Say:** "The page re-sent the *same* order key it used for the refused try. The key is unique in
  the database, so even if the first try had been saved we would get the same order back, never a
  second one."

### 6. Nothing was lost (≈ 1.5 min)

- **Show (Tab 2):** *Refresh*: both orders are there, with the stock reduced by exactly what was
  ordered.
```bash
./scripts/check_consistency.sh
```
- **Show:** `Checking the primary: sna_db2` and 6 × PASS: app and DB agree, seed stock − units sold
  = stock now, no negative stock, no duplicate order key, totals correct.
- **Optional (30 s):** `docker start sna_db1` → **Tab 3:** db1 stays **MAINT**.
  **Say:** "The old primary has old data, so it can never quietly come back."

### 7. Close (≈ 30 s)

- **Say:** "Known limits: HAProxy itself is a single point of failure; replication is asynchronous,
  so a crash in the ~0.3 s before db2 copies an order could lose it; and failover needs a person,
  with up to about 11 seconds of 'try again' plus the time to run the script. Our 4 tests and their
  output are in `tests/` and `evidence/`."

---

## If something goes wrong

| Problem | What to do |
|---|---|
| Anything is broken or in a strange state | `./scripts/reset_all.sh`: **about 2 minutes**, rebuilds everything from zero and runs all checks. The demo account is gone afterwards: create it again. |
| `promote_db2.sh` says "db1 is still running and healthy" | You did not stop db1 yet: `docker stop sna_db1`, then run it again. |
| After the promotion, someone restarted **db2** or **HAProxy** | Run `./scripts/promote_db2.sh` again (it only redoes what is missing). |
| The shop shows the yellow banner for more than ~15 s | Look at Tab 3: if both apps are red, wait 5 s; if it is still the same, `docker ps` to see what stopped. Otherwise use `reset_all.sh`. |
| The page looks old after a fix | Ctrl+F5 in the browser. |
| No time for the live failover | Show the saved results: `evidence/run_all.txt` (all 4 tests), `evidence/test_b_db_failover.txt`, and the screenshots in `evidence/screenshots/`. |

**Do not** during the demo: `docker compose down -v` by hand (use `reset_all.sh`), or restart db2
or HAProxy after the promotion (both are known limits).
