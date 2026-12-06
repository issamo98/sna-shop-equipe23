# Oral defence: likely questions and short answers

Team 23: ZITOUNI Issam, LABRECHE Oussama. Study sheet for the open questions after the demo.
Part 1 = three questions per development phase. Part 2 = one question per key design choice.

---

## Part 1: questions from the phases

### Phase 1: database tier

**1. Why can `shop_app` not write on db2, but replication can?**
db2 runs with `read_only=1`, which blocks every user *without* the SUPER privilege. `shop_app` has
rights on `shop.*` only and no SUPER, so it is blocked (error 1290). The replication thread is part
of the server itself, so read-only does not apply to it. That is also why the app must never use
root: root has SUPER and would ignore `read_only`.

**2. What does `MASTER_USE_GTID=slave_pos` do, and why GTID?**
Every transaction on db1 gets a global ID (GTID), e.g. `0-1-42`: domain 0, server 1, transaction
42. db2 stores the last GTID it applied and asks db1 for everything after it. With the old method
you copy a binlog file name and position by hand. GTID makes the setup simpler and the promotion
of db2 easier.

**3. Replication is asynchronous. What does that mean for the shop?**
db1 says "OK" as soon as *db1* has saved the order; it does not wait for db2. db2 gets it about
0.25 s later. If db1 crashes in that gap, the last orders are not on db2 and are lost when we
switch. Semi-synchronous replication would avoid it, at the cost of slower writes.

### Phase 2: application servers

**4. I log in on app1. My next request goes to app2. Why am I still logged in?**
At login, app1 signs `{"uid": 5}` with `SECRET_KEY` (valid 1 h) and gives this token to the
browser. app2 has the **same** `SECRET_KEY`, so it can check the signature itself, without asking
app1 or keeping a session. The cart is in the `cart_items` table, so app2 sees it too. Nothing
about the user lives in a server's memory: that is "stateless".

**5. Two people click "Buy" on the last unit at the same millisecond. What happens?**
Each order runs in one transaction and locks the product row with `SELECT … FOR UPDATE`. The first
gets the lock, sees stock 1, creates the order, sets stock to 0 and commits. The second was waiting
on the lock; it then reads stock 0 and gets 409. Tests show exactly one 201, one 409, stock 0.
`CHECK (stock >= 0)` would refuse a negative value anyway.

**6. db1 has crashed and db2 is not promoted yet. What does a customer see?**
HAProxy sends DB traffic to db2. Browsing, the cart and old orders work, because reads are allowed
on a read-only server. Adding to the cart or ordering fails with MariaDB error 1290; the app turns
it into **503 "try again in a moment"** (a yellow banner), not a crash. The transaction is rolled
back, so nothing half-written stays behind.

### Phase 3: HAProxy

**7. Why does HAProxy log in to MariaDB instead of checking that port 3306 is open?**
A port check connects and closes without logging in. MariaDB counts that as a connection error,
and after 100 errors from one host (`max_connect_errors`) it blocks that host. Here that host is
HAProxy, so the whole shop would stop after about 3.5 minutes. `option mysql-check` logs in as
`haproxy_check` (no password, no rights) and quits cleanly: 0 errors, and it proves MariaDB answers.

**8. app1 crashes during the demo. What exactly happens?**
HAProxy checks `/health` every 2 s. After 2 failed checks app1 is DOWN and every request goes to
app2. A request already on its way to app1 is retried on app2 after 1 s (`timeout connect 1s`,
`redispatch 1`). Nobody is logged out (token and cart are not in app1). When app1 is back, 2 good
checks put it back in the rotation.

**9. What does `backup` on db2 mean, and why don't the apps connect to db1 directly?**
`backup` means HAProxy uses db2 only when db1 is DOWN. The apps only know `haproxy:3306`, so when
db1 dies they need no change and no restart: their next connection goes to db2 (`CONN_MAX_AGE=0`
= a new connection per request).

### Phase 4: frontend

**10. Why is there an nginx in front of HAProxy?**
nginx gives the browser one address (`:8090`) for both pages and API: no cross-site (CORS) rules,
and HAProxy, the apps and the databases stay hidden inside the Docker network. nginx is good at
static files; HAProxy stays focused on balancing and health checks.

**11. A customer clicks "Place order", the Wi-Fi drops, they click again. Two orders?**
No. The first click creates an `order_key` and the page **keeps it**. If no clear answer comes
back, the next click sends the **same key**. The column is `UNIQUE`: if the first request was
saved, the second gets the same order back (200); if not, the second creates it. The key is thrown
away only after a clear answer (done, or 409).

**12. What does `resolver 127.0.0.11 valid=10s` in nginx.conf do?**
127.0.0.11 is Docker's built-in DNS. Normally nginx looks up `haproxy` once at start-up and keeps
that IP forever; if HAProxy restarts with a new IP, the shop answers 502. With the resolver and the
`$lb` variable, nginx asks again (at most every 10 s). We measured both behaviours.

### Phase 5: failover scripts

**13. Why is the switch to db2 done by hand, not automatically?**
An automatic switch must decide alone that db1 is dead. If db1 is only slow or cut off for a
moment, we could get two primaries taking different orders (split brain), which cannot be merged
cleanly. A person checks first. The cost is a short time without orders (reads keep working). The
script even refuses to run while db1 is healthy.

**14. db1 is repaired and started again after the promotion. What happens?**
Nothing: the script's first step put db1 in **MAINT** on HAProxy, and MAINT stays when db1 starts.
We proved it: db1 healthy, HAProxy connections to db1 unchanged, new orders only on db2. db1 has
old data, so to use it again we rebuild with `reset_all.sh`.

**15. How do you know no order was lost or counted twice after the failover?**
`check_consistency.sh` runs on the current primary: for every product, seed stock − units sold
must equal stock now; no duplicate `order_key`; no negative stock; every total = Σ quantity × unit
price; no order without lines; and the app's admin report must match the database. Test D also
compares db2 with a snapshot of db1 taken before the failure: identical.

### Phase 6: the 4 tests

**16. In Test A, why did no request fail even though app1 died in the middle?**
During the ~4 s before HAProxy marks app1 DOWN, a request sent to app1 cannot connect. After 1 s
HAProxy retries it, and `redispatch 1` sends the retry to app2. The customer sees one slower
answer (about 1.2 s), not an error. And app2 can answer any request because the apps are stateless.

**17. In Test B, why are reads unavailable for 2 to 11 seconds?**
HAProxy needs 2 failed checks of db1 (2 s apart) before switching to db2. Meanwhile the apps'
`/health` (which runs `SELECT 1`) may fail too, so HAProxy can briefly pull the apps out, and needs
2 good checks to put them back. Worst case about 11 s, lucky timing about 2 s. Faster checks would
shorten it but cause more false alarms.

**18. Test D shows nothing was lost. Is that always true?**
No. db1 confirms an order before db2 has it (about 0.25 s later). In Test D db1 was stopped cleanly
after db2 had caught up. If db1 crashed inside that window, the last order could be missing on db2.
That is our known limit; semi-synchronous replication would fix it.

---

## Part 2: one question per key design choice

**19. Why containers on one VM, and not several virtual machines?**
The assignment asks for as few machines as possible and the teacher approved Docker Compose in one
Red Hat VM. Each server is still a separate container with its own process, IP and name, so
stopping one is a realistic crash. One `docker-compose.yml` describes everything, and
`reset_all.sh` rebuilds the whole platform from zero in about 2 minutes.

**20. Why keep SELinux Enforcing, and what does `:z` do?**
SELinux is an important security layer of Red Hat; disabling it to "make things work" is bad
practice. A container may only read host files that carry a container label. `:z` on a bind mount
tells Docker to relabel the file so containers may read it. Without it, nginx and HAProxy could not
read their configuration.

**21. Why are the database ports bound to 127.0.0.1?**
`127.0.0.1:3307:3306` means the port only exists on the VM's loopback. It is reachable by our check
scripts on the VM, but never from the network, even if someone added a VirtualBox forward. The apps
do not need these ports at all: they reach the databases inside the Docker network through HAProxy.

**22. Why `roundrobin` and not another balancing algorithm?**
Our two app servers are identical and every request is small and short, so taking turns is fair
and the simplest to explain. `leastconn` is better for long connections of very different lengths;
`source` (same client → same server) is only needed when servers keep sessions, and ours do not.
Test C measured exactly 50 / 50.

**23. Why MariaDB primary + replica, and not a multi-master cluster such as Galera?**
With one primary there is only one place where orders are written, so there are no write conflicts
to resolve, and the setup is simple to explain and check. Galera writes everywhere at once but
needs at least 3 nodes for a safe quorum and is much harder to debug. For our size, primary +
replica with manual promotion is the safer and simpler choice.

**24. Why a `CHECK (stock >= 0)` constraint if you already lock the rows?**
Defence in depth. The row lock and the stock check in the code prevent negative stock in normal
operation. The constraint is a last line of defence in the database itself: if a bug, a manual SQL
command or another program ever tried to set a negative stock, MariaDB refuses it (error 4025,
tested in `check_db.sh` test e).

**25. Why do the apps not get the root password?**
Least privilege. The apps connect as `shop_app`, which can only work on the `shop` database and has
no SUPER. We list the apps' environment variables one by one in `docker-compose.yml` instead of
`env_file: .env`, so the root password never even reaches the app containers. If an app were
hacked, the attacker would not get root on the database.

**26. Why does `/health` run `SELECT 1` instead of just answering "OK"?**
An app that runs but cannot reach the database is useless to customers. With `SELECT 1`, HAProxy
takes such an app out. The side effect is visible in Test B: while HAProxy is still switching from
db1 to db2, the apps' health checks can fail for a few seconds too. We accept that, because it
reflects what the customer really experiences.

**27. Why gunicorn with 2 workers, and not Django's `runserver`?**
`runserver` is a development server: one process, not made for production or for being stopped
under load. gunicorn is a production WSGI server; 2 worker processes let each app handle 2 requests
at the same time and keep answering if one worker is busy. The number is small because the VM is
small and we have two app servers anyway.

**28. How would you remove the single point of failure in HAProxy?**
Run two HAProxy instances (on two machines) with **keepalived**, which uses the **VRRP** protocol
to share one virtual IP address. The active one holds the IP; the standby watches it, and if the
active one dies, the standby takes the IP within a few seconds. Clients always use the virtual IP,
so they do not notice the change.
