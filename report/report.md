# Distributed Online Shopping Platform on Red Hat Enterprise Linux

| | |
|---|---|
| **Module** | Systems & Network Administration (SNA) |
| **Programme** | M1 Networks & Embedded Systems, University of Algiers 1 |
| **Team** | Team 23 (Drive folder `equipe_23`) |
| **Members** | ZITOUNI Issam, LABRECHE Oussama |
| **Date** | December 2026 |
| **Source code** | https://github.com/issamo98/sna-shop-equipe23 |

---

## 1. Introduction

The goal of this project is to deploy a small online shop that **keeps working when one of its
servers fails**. Customers can register, log in, browse products, fill a cart and place orders.
Behind the shop there are two identical application servers, a load balancer, and two databases
that copy each other. We stop servers on purpose and measure what the customer sees. Everything
runs on Red Hat Enterprise Linux.

Requirements of the assignment, and where each one is met:

| Requirement | Where |
|---|---|
| Deploy on Red Hat | RHEL 10.3 virtual machine (section 3) |
| Web front end for customers | nginx serving plain HTML + JavaScript (section 6.1) |
| At least two application servers behind a load balancer | app1 + app2 behind HAProxy (sections 6.2, 6.4) |
| Replicated database | MariaDB db1 (primary) → db2 (replica) (sections 6.5, 6.6) |
| Consistent data: no negative stock, no duplicate orders | transaction + row locks + constraints (section 6.4) |
| Failover of an app server and of the database | sections 7 and 8 (Tests A and B) |
| Tests with results: app failure, DB failure, distribution, consistency | section 8 (Tests A–D) |
| Architecture, network topology, role and configuration of each component | sections 4, 5, 6 |

---

## 2. Summary of results

| Test | What we did | Result |
|---|---|---|
| A: app server failure | stopped app1 during 35 s of traffic | **0 failed of 116 requests**; an order placed while app1 was down succeeded |
| B: primary DB failure | stopped db1, then promoted db2 | reads came back alone after **2–11 s**; writes refused (503) until promotion, then accepted |
| C: request distribution | 100 requests | **50 / 50**, confirmed by two independent counters |
| D: consistency after failover | 10 orders, failover, compare | db2 **identical** to db1 (10 orders, 11 lines, 8 stock values); all consistency checks pass |

All tests are scripts in `tests/`. They print PASS/FAIL and save their output in `evidence/`.

---

## 3. Platform

| Item | Value |
|---|---|
| Hypervisor | Oracle VirtualBox on a Windows host |
| Guest OS | Red Hat Enterprise Linux release 10.3 (Coughlan), kernel 6.12.0-264.22.1.el10_3.x86_64 |
| VM resources | 4 vCPU, 5.5 GiB RAM |
| VM network | VirtualBox **NAT** + port forwarding (table in section 5.2) |
| Containers | Docker Engine 29.10.1, Docker Compose v5.8.1, project name `snashop` |
| SELinux | **Enforcing** (never disabled) |
| Firewall | **firewalld running** (never disabled) |

Output of `scripts/platform_info.sh` (`evidence/platform.txt`):

```text
$ cat /etc/redhat-release
Red Hat Enterprise Linux release 10.3 (Coughlan)
$ getenforce
Enforcing
$ docker --version
Docker version 29.10.1, build c48360f
$ docker compose version
Docker Compose version v5.8.1
$ docker ps --format {{.Names}} {{.Image}} {{.Ports}}
sna_frontend nginx:1.30 0.0.0.0:8090->80/tcp, [::]:8090->80/tcp
sna_app1 snashop-app 0.0.0.0:8001->8000/tcp, [::]:8001->8000/tcp
sna_app2 snashop-app 0.0.0.0:8002->8000/tcp, [::]:8002->8000/tcp
sna_haproxy haproxy:3.2 127.0.0.1:8080->8080/tcp, 0.0.0.0:8404->8404/tcp, [::]:8404->8404/tcp
sna_db2 mariadb:10.11 127.0.0.1:3308->3306/tcp
sna_db1 mariadb:10.11 127.0.0.1:3307->3306/tcp
```

**Why containers on one VM.** The assignment asks for as few machines as possible, and the teacher
approved Docker Compose inside one Red Hat VM. Each server (nginx, HAProxy, app1, app2, db1, db2)
is a separate container: its own process, file system, IP address and name on the network.
Stopping a container is a realistic "server crash". One file (`docker-compose.yml`) describes the
whole platform, so it can be rebuilt from zero in about 2 minutes (`scripts/reset_all.sh`).

**SELinux.** We keep SELinux Enforcing. A container may only read host files that carry a
container label. Our configuration files are mounted from the repository with the `:z` option,
which tells Docker to give them that label:

```yaml
- ./lb/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro,z
- ./frontend/nginx.conf:/etc/nginx/conf.d/default.conf:ro,z
- ./frontend/html:/usr/share/nginx/html:ro,z
```

`ro` = read-only inside the container. Without `:z`, SELinux blocks the read and nginx or HAProxy
cannot start. The database files live in Docker named volumes (`sna_db1_data`, `sna_db2_data`),
which Docker labels correctly by itself.

**firewalld.** It stays running. Docker's firewall backend on this host is `iptables+firewalld`:
Docker registers its own rules for the ports it publishes, so we did not open ports by hand. The
real protection for the databases is that their ports are **bound to 127.0.0.1** (section 5).

---

## 4. Architecture

Three tiers plus a load balancer:

1. **Presentation tier:** `sna_frontend` (nginx). Serves the web pages and passes API calls on.
2. **Application tier:** `sna_app1` and `sna_app2` (Django REST, gunicorn). Same image, same code.
   They keep **nothing in memory** between requests (stateless).
3. **Data tier:** `sna_db1` (MariaDB primary, read-write) and `sna_db2` (MariaDB replica,
   read-only), with asynchronous GTID replication db1 → db2.
4. **Load balancer:** `sna_haproxy` (HAProxy). One container with three listeners: the **web**
   listener shares requests between app1 and app2; the **mysql** listener sends DB connections to
   db1, or to db2 if db1 is down; the **stats** page shows the state of every server.

```
Browser ──> sna_frontend (nginx, :8090)  static HTML+JS, passes /api/ on ──┐
                                                                            v
            sna_haproxy  web listener :8080 (roundrobin, health check GET /health)
                 ├──> sna_app1 (Django REST)   stateless
                 └──> sna_app2 (Django REST)   stateless
                              │  DB_HOST = haproxy:3306
                              v
            sna_haproxy  mysql listener :3306 (mode tcp): db1 primary, db2 backup
                 ├──> sna_db1 MariaDB 10.11 primary (read-write)
                 └──> sna_db2 MariaDB 10.11 replica (read_only=1 until promoted)
                      async GTID replication db1 ──> db2
```

**Request flow: a customer places an order.**

1. The browser sends `POST /api/orders {"order_key": "ord-…"}` with the header
   `Authorization: Bearer <token>` to `http://localhost:8090` (Windows).
2. VirtualBox forwards port 8090 to the VM; Docker forwards it to `sna_frontend:80`.
3. nginx sees a path starting with `/api/` and forwards the request to `haproxy:8080`.
4. HAProxy picks the next healthy app server in turn (say app2).
5. app2 checks the token's signature (no session lookup needed) and opens a database
   connection to `haproxy:3306`.
6. HAProxy's mysql listener forwards that connection to db1 (the primary).
7. app2 runs the order in one transaction (lock rows, check stock, write order, decrease stock,
   empty cart) and commits on db1.
8. db1 sends the change to db2 through replication (about 0.25 s later in our measurements).
9. The answer `201 Created` goes back through HAProxy and nginx to the browser, with the header
   `X-Served-By: app2`. The page shows "Served by app2" in its footer.

---

## 5. Network topology

### 5.1 Diagram

Source: `report/topology.mmd` (Mermaid). Rendered: `report/topology.png` (headless Chromium + mermaid 11).

![Network topology](topology.png)

All containers are on **one user-defined Docker bridge network, `sna_net` (172.18.0.0/16)**.
Containers find each other by name (`haproxy`, `app1`, `db1`, …) through Docker's internal DNS
server at 127.0.0.11. IP addresses are given by Docker and can change when a container restarts;
nothing in our configuration uses a fixed IP.

### 5.2 Port table

| Windows host | VM port (bound to) | Container : port | Purpose |
|---|---|---|---|
| 2222 | 22 (VM) | – (sshd of the VM) | Administration over SSH |
| 8090 | 8090 (0.0.0.0) | `sna_frontend:80` | **The shop**, the only customer entry |
| 8404 | 8404 (0.0.0.0) | `sna_haproxy:8404` | HAProxy stats page (password protected) |
| 8001 | 8001 (0.0.0.0) | `sna_app1:8000` | Direct test of app1 (bypasses the load balancer) |
| 8002 | 8002 (0.0.0.0) | `sna_app2:8000` | Direct test of app2 |
| not forwarded | 8080 (**127.0.0.1**) | `sna_haproxy:8080` | HAProxy web listener, for the check scripts |
| not forwarded | 3307 (**127.0.0.1**) | `sna_db1:3306` | db1, for the scripts and debugging |
| not forwarded | 3308 (**127.0.0.1**) | `sna_db2:3306` | db2, for the scripts and debugging |
| not published | – | `sna_haproxy:3306` | HAProxy mysql listener, only reachable inside `sna_net` |

**Why 127.0.0.1 for the databases.** A port published as `127.0.0.1:3307:3306` is only reachable
from inside the VM. Even if someone added a VirtualBox forward or the VM got a bridged network
card, the databases would not be reachable from outside. The apps never use these ports: they
reach the databases inside `sna_net`, through HAProxy.

---

## 6. Role and configuration of each component

### 6.1 nginx: `sna_frontend` (presentation)

**Role.** The only address customers use (`:8090`). It serves the static pages (`frontend/html/`:
catalogue, login/register, cart, my orders, admin report) and forwards `/api/…` and `/health` to
HAProxy.

**Image.** `nginx:1.30` (stable branch). **Config.** `frontend/nginx.conf`.

```nginx
resolver 127.0.0.11 valid=10s;
set $lb http://haproxy:8080;

location /api/ {
    proxy_pass $lb;
}
location / {
    try_files $uri $uri/ =404;
    add_header Cache-Control "no-cache";
}
```

**Why.**
- **One address for pages and API:** the browser never talks to HAProxy or the apps directly, so
  there are no cross-site (CORS) rules to manage, and the internal servers stay hidden.
- **`resolver` + variable:** with a plain `proxy_pass http://haproxy:8080;` nginx looks up the
  name `haproxy` only once, at start-up. If HAProxy restarts with a new IP, the shop answers 502.
  With the resolver, nginx asks Docker's DNS again (answer valid 10 s). We measured both: plain
  nginx gave 502 after HAProxy changed IP; ours answered 200 again after a few seconds
  (`check_frontend.sh` test d).
- **Plain HTML + JavaScript, no framework, no build step:** every line can be read and explained.
  The pages use `textContent` only (never `innerHTML`), so product names cannot inject HTML.
- **Order key on the page:** "Place order" creates a unique `order_key` once and reuses it if it
  has to retry (503 or no answer). Section 6.4 explains why this prevents duplicate orders.
- **Failover message:** on 502/503/504 or no answer, the page shows a yellow banner "The database
  is switching servers. Please try again in a moment." instead of an error.

### 6.2 HAProxy web listener: `sna_haproxy` (load balancer for the apps)

**Role.** Shares HTTP requests between app1 and app2, and takes a server out when it is unhealthy.

**Image.** `haproxy:3.2` (long-term-support). **Config.** `lb/haproxy.cfg`.

```haproxy
defaults
    timeout connect 1s
    retries 2
    option  redispatch 1
    default-server inter 2s fall 2 rise 2 resolvers docker init-addr libc,none

resolvers docker
    nameserver dns1 127.0.0.11:53
    hold valid 10s

frontend web
    bind :8080
    default_backend apps

backend apps
    balance roundrobin
    option httpchk GET /health
    http-check expect status 200
    server app1 app1:8000 check
    server app2 app2:8000 check
```

**Why.**
- **`balance roundrobin`:** app1 and app2 are identical and every request is small, so taking turns
  is the simplest fair rule. Test C measured exactly 50 / 50.
- **Health check `GET /health`, `inter 2s fall 2 rise 2`:** every 2 s HAProxy asks each app
  `/health`. Two failures in a row = DOWN (taken out); two successes = UP (put back). Two checks
  avoid reacting to a single slow answer. `/health` also runs `SELECT 1` on the database, so an app
  that cannot reach the DB is taken out too.
- **`timeout connect 1s` + `retries 2` + `option redispatch 1`:** a stopped container's address
  does not answer at all, so a request sent there would hang until the connect timeout. With 1 s
  (a connection inside one Docker network takes far less than 1 ms) and "every retry goes to the
  other server", a request that hits app1 just as it dies is answered by app2 about 1 s later. In
  our first Test A run, with the default-style `timeout connect 5s` and plain `redispatch`, 2 of 150
  requests failed; with these settings, 0 of 116.
- **`resolvers docker` + `init-addr libc,none`:** like nginx, HAProxy asks Docker's DNS again
  (a restarted container may get a new IP), and starts even if a server does not exist yet
  (it is then simply DOWN).

**Stats page** (`:8404`, login from `.env`):

```haproxy
frontend stats
    bind :8404
    stats enable
    stats uri /
    stats refresh 5s
    stats auth "${STATS_USER}:${STATS_PASSWORD}"
    stats admin if TRUE
```

It shows each server as UP (green), DOWN (red) or MAINT (maintenance). `stats admin` lets a logged-in
administrator put a server in maintenance. The promotion script uses this (section 7).

### 6.3 HAProxy mysql listener: `sna_haproxy` (database switch)

**Role.** The apps never connect to db1 or db2 directly. They connect to `haproxy:3306`, and
HAProxy forwards the connection to db1, or to db2 when db1 is DOWN.

```haproxy
listen mysql
    bind :3306
    mode tcp
    option tcplog
    option mysql-check user haproxy_check post-41
    server db1 db1:3306 check
    server db2 db2:3306 check backup
```

**Why.**
- **`mode tcp`:** HAProxy only passes bytes through; it does not need to understand SQL.
- **`backup` on db2:** db2 gets traffic **only** when db1 is DOWN. The apps need no change and no
  restart when db1 fails: their next connection simply lands on db2.
- **`option mysql-check user haproxy_check`, not a plain TCP check:** a TCP check opens the port
  and closes it without logging in. MariaDB counts each one as a connection error, and after 100
  (`max_connect_errors`) it **blocks the host**, here HAProxy, so the whole shop would stop after
  about 3.5 minutes. `mysql-check` really logs in as `haproxy_check` (a user with no password and
  **no rights at all**) and quits cleanly: 0 errors (`check_lb.sh` test f: `Aborted_connects`
  unchanged). It also proves that MariaDB answers, not just that the port is open (status `L7OK`).
- **No `CONN_MAX_AGE` in the apps (= 0):** every request opens a new DB connection, so after a
  switch the very next request already goes to the new server.

### 6.4 Application servers: `sna_app1`, `sna_app2`

**Role.** The shop's REST API. Both run **the same image** (`snashop-app`, built from `app/`); only
`SERVER_NAME` (app1 / app2) and the published port differ.

**Image.** `python:3.12-slim` + Django 5.1, Django REST Framework 3.16, gunicorn 23 (2 worker
processes), mysqlclient. **Config.** `app/config/settings.py`, environment from `docker-compose.yml`:

```yaml
environment:
  DB_HOST: ${DB_HOST:-haproxy}
  DB_PORT: ${DB_PORT:-3306}
  DB_NAME: shop
  DB_USER: shop_app
  DB_PASSWORD: ${APP_DB_PASSWORD}
  SECRET_KEY: ${SECRET_KEY}
  SERVER_NAME: app1
```

**API.** `GET /health`, `POST /api/register`, `POST /api/login`, `GET /api/products`,
`GET/POST /api/cart`, `DELETE /api/cart/<product_id>`, `GET/POST /api/orders`,
`GET /api/admin/report`. Every answer carries the header `X-Served-By: app1|app2`.

Design choices:

- **Stateless servers: signed token + cart in the database.** Login returns a token made with
  `django.core.signing`: the user id, signed with `SECRET_KEY`, valid 1 hour. app1 and app2 have
  the same `SECRET_KEY`, so each can verify a token the other created, without any shared session
  memory. The cart is stored in the `cart_items` table. So **any request can go to either server**,
  and losing one server logs nobody out (`check_app.sh` test b: token from app1 works on app2).

  ```python
  def create_auth_token(user_id: int) -> str:
      return signing.dumps({"uid": user_id}, salt=TOKEN_SALT)
  ```

- **No negative stock: one transaction, `SELECT … FOR UPDATE` ordered by product id.** Placing an
  order locks the cart rows and the product rows, checks the stock, creates the order and its
  lines, decreases the stock and empties the cart, all in one transaction. A second buyer of the
  same product waits for the lock, then sees the new stock and gets **409** if there is not enough.
  Locking **always in the same order** (by id) means two orders can never each hold a lock the
  other one waits for: no deadlock. The server computes the total itself; the price from the
  client is never trusted.

  ```python
  locked_products = {
      p.id: p
      for p in Product.objects.select_for_update()
      .filter(id__in=product_ids)
      .order_by("id")
  }
  ```

  Last line of defence in the schema: `CONSTRAINT chk_products_stock_non_negative CHECK (stock >= 0)`.

- **No duplicate orders: `order_key` UNIQUE + idempotent retry.** The client sends an
  `order_key`; the column is `UNIQUE`. If the same key arrives again (double click, network retry,
  or a retry on the other server), the server returns the **first** order with 200 instead of
  creating a second one. If two identical requests race, the database refuses the second INSERT
  (`IntegrityError`) and the app returns the existing order.

- **Failover-friendly errors.** If a write fails because the database is read-only (db2 not yet
  promoted, MariaDB error 1290) or unreachable, Django raises `OperationalError`; the app rolls the
  transaction back and answers **503** "database is read-only or unavailable during failover, try
  again in a moment". Nothing half-written stays behind, so a retry is safe.

- **The apps never use root.** They connect as `shop_app`, which has all rights on `shop.*` only and
  **no SUPER** privilege. This matters for failover: `read_only=1` on db2 blocks every user
  *without* SUPER. root has SUPER and would ignore `read_only`, so an app using root could write to
  the replica. The apps also **do not even receive** the root password: `docker-compose.yml` lists
  their variables one by one instead of using `env_file: .env`.

- **Tables owned by SQL, not by Django.** The models are `managed = False` and match
  `db/schema.sql` exactly. There are no Django migrations on the shop tables, and no Django
  admin/auth/session tables. Passwords are hashed with `make_password` / `check_password`.

- **`connect_timeout: 2`.** If the database does not answer, `/health` returns 503 within 2 s
  instead of hanging, so HAProxy notices quickly.

### 6.5 Primary database: `sna_db1`

**Role.** The only database that accepts writes in normal operation.

**Image.** `mariadb:10.11` (long-term-support). **Config.** `docker-compose.yml`:

```yaml
command:
  - --server-id=1
  - --log-bin=mysql-bin
  - --binlog-format=ROW
  - --bind-address=0.0.0.0
ports:
  - "127.0.0.1:3307:3306"
healthcheck:
  test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
```

**Why.**
- **`server-id=1`:** each server in a replication setup needs a unique id.
- **`log-bin` + `binlog-format=ROW`:** db1 writes every change into its binary log, which db2
  downloads. ROW format copies the exact changed rows (not the SQL text), so db2 ends up with
  exactly the same values.
- **Schema (`db/schema.sql`)**: tables `users`, `products`, `cart_items`, `orders`, `order_items`
  with `CHECK (stock >= 0)`, `CHECK (price > 0)`, `CHECK (quantity > 0)`, `UNIQUE (order_key)`,
  `UNIQUE (user_id, product_id)` in the cart, and foreign keys. `db/seed.sql` adds 8 products and
  can be run again safely (`ON DUPLICATE KEY UPDATE`).
- **Database users** (created on db1, so they replicate to db2):

  | User | Rights | Used by |
  |---|---|---|
  | `root` | everything | setup scripts only |
  | `repl` | `REPLICATION SLAVE` only | db2, to download changes |
  | `shop_app` | `ALL` on `shop.*` only, **no SUPER** | the apps |
  | `haproxy_check` | none, no password | HAProxy health check |

  Passwords come from `.env` (never committed); `scripts/setup_db.sh` inserts them into
  `schema.sql` with `envsubst`.

### 6.6 Replica database: `sna_db2`

**Role.** A live, read-only copy of db1. Used for reads when db1 fails, and becomes the new primary
after a manual promotion.

```yaml
command:
  - --server-id=2
  - --log-bin=mysql-bin
  - --binlog-format=ROW
  - --relay-log=relay-bin
  - --read-only=1
  - --bind-address=0.0.0.0
ports:
  - "127.0.0.1:3308:3306"
```

Replication is configured by `scripts/setup_db.sh`:

```sql
CHANGE MASTER TO
    MASTER_HOST='db1',
    MASTER_PORT=3306,
    MASTER_USER='repl',
    MASTER_PASSWORD='…',
    MASTER_CONNECT_RETRY=5,
    MASTER_USE_GTID=slave_pos;
START SLAVE;
```

**Why.**
- **`read-only=1`:** the apps (`shop_app`, no SUPER) cannot write to the copy by mistake. The
  replication thread is part of the server, so it is not blocked. `check_db.sh` test d:
  `ERROR 1290 … running with the --read-only option`.
- **`relay-log`:** db2 first stores downloaded changes in its relay log, then applies them.
- **`MASTER_USE_GTID=slave_pos`:** every transaction has a global id (GTID, e.g. `0-1-42`). db2
  remembers the last one it applied and asks db1 for everything after it. No binlog file names or
  positions to copy by hand.
- **`MASTER_CONNECT_RETRY=5`:** if db1 restarts, db2 reconnects every 5 s (default 60 s).
- **Asynchronous:** db1 confirms a commit without waiting for db2. Measured delay db1 → db2:
  **about 0.25 s** (`check_db.sh` test g: 242–245 ms; `check_app.sh` test g: 244–262 ms).

---

## 7. Failover procedure

### 7.1 App server failure: fully automatic

1. An app server stops answering.
2. HAProxy's health checks fail twice (2 s apart): the server is marked DOWN (red on the stats page).
3. Every request goes to the other app server. Requests that were on their way are retried there
   (`redispatch 1`). Customers stay logged in (stateless servers).
4. When the server is back, 2 good checks put it back in the rotation.

Nothing needs to be done by hand.

### 7.2 Primary database failure: automatic for reads, manual for writes

**What happens automatically (HAProxy):**

1. db1 stops. HAProxy's `mysql-check` fails twice: db1 is DOWN.
2. HAProxy sends new DB connections to **db2** (`backup`).
3. Browsing, cart display and order history work (reads). Writes (add to cart, place order) are
   refused by db2 (`read_only`), and the app answers 503: the page shows "try again in a moment".
   Measured: reads are back **2 to 11 s** after db1 stops (Test B).

**What a person does: `./scripts/promote_db2.sh`** (each step is skipped if already done, so it is
safe to run twice):

| Step | Action | Why |
|---|---|---|
| 0 | Refuse if db1 is still healthy | promotion is only for a failed db1; otherwise there would be two primaries |
| 1 | Put db1 in **MAINT** on HAProxy (stats admin action, with `curl`) | done **first**: from now on no connection can go to db1, even if it comes back with old data |
| 2 | Wait until db2 has **applied** everything it **downloaded** (`Read_Master_Log_Pos` = `Exec_Master_Log_Pos`) | step 3 deletes the relay log; without waiting, orders db2 already received would be lost |
| 3 | `STOP SLAVE; RESET SLAVE ALL;` on db2 | db2 stops copying and forgets db1 for good |
| 4 | `SET GLOBAL read_only = 0;` on db2 | db2 accepts orders: the shop works fully again |

Output (`evidence/phase5_failover_promotion.txt`):

```text
1. HAProxy: putting db1 in maintenance (MAINT), so it never gets traffic again ...
   Done: db1 is now MAINT on HAProxy.
2. db2: finishing the changes it already received from db1 ...
...
4. db2: switching off read-only, so it accepts orders ...
   Done: db2 read_only = 0.
=== db2 is now the PRIMARY. HAProxy: db1=MAINT, db2=UP. ===
```

And when db1 is still healthy (`evidence/phase5_promote_refused.txt`):

```text
ERROR: db1 is still running and healthy. Promotion is only for when db1 has failed.
```

**Why manual.** An automatic switch must decide alone that db1 is dead. If db1 were only slow or
cut off for a moment, both databases could accept orders at the same time ("split brain"): two
different truths that cannot be merged cleanly. A person checks first. The price is a short period
where orders are refused (reads keep working), which is acceptable for a shop of this size.

**Why db1 can never silently come back as primary.** After a promotion db1 has old data: it misses
every order taken by db2. Step 1 puts it in MAINT on HAProxy, and MAINT is kept even when db1 is
started again. We checked it: db1 restarted and healthy, HAProxy connections to db1 unchanged
(`407 -> 407`), new orders only on db2. To use db1 again, the platform is rebuilt from zero with
`scripts/reset_all.sh` (there is no automatic failback).

---

## 8. Tests and results

All tests run through the real customer entry (nginx `:8090`), like a browser. Each test first
checks that the platform is in its normal state (db1 primary, db2 replicating and read-only, all
servers UP), writes its full output to `evidence/`, and exits with an error on FAIL.
`tests/run_all.sh` runs `reset_all → A → C → B → reset_all → D → reset_all` (6 minutes in total).

Final run (`evidence/run_all.txt`, 5 December 2026):

```text
Test  Result Measured
A     PASS   0 failed of 116 requests (slowest 1236 ms); order during failure HTTP 201
B     PASS   read gap 2.1 s (1 of 40 reads failed); write before promotion HTTP 503; order after promotion HTTP 201 (try 1)
C     PASS   split app1=50 / app2=50 (HAProxy: 50 / 50)
D     PASS   10 orders + 11 lines compared db1 -> db2: identical=yes; consistency PASS / PASS; 12 test orders on db2 at the end

All 4 tests PASSED.
```

### 8.1 Test A: app server failure

**Goal.** The shop keeps working when an app server dies during traffic.

**Method.** A customer sends `GET /api/products` every 0.2 s for 35 s. At 5 s: `docker stop
sna_app1`. At 10 s: place an order. At 18 s: `docker start sna_app1`. We record the HTTP code and
`X-Served-By` of every answer.

**Command.** `./tests/test_a_app_failure.sh`

**Result.**

| Measure | Value |
|---|---|
| Requests | 116 |
| Failed (not 200) | **0** |
| Slowest answer | 1236 ms (the request that was retried on app2) |
| Order while app1 was down | **201** (created) |
| Who answered | before: app1 + app2; app1 down: app2 only; after restart: app1 + app2 |

```text
   Timeline, per 5 seconds (app1 / app2 / failed):
      0- 5 s: app1=9   app2=9   failed=0
      5-10 s: app1=0   app2=7   failed=0
     10-15 s: app1=0   app2=12  failed=0
     15-20 s: app1=0   app2=20  failed=0
     20-25 s: app1=0   app2=19  failed=0
     25-30 s: app1=9   app2=11  failed=0
     30-35 s: app1=10  app2=10  failed=0
```

**Analysis.** No customer request was lost. The one slow answer (about 1.2 s) is the request
HAProxy first sent to the dead app1: after `timeout connect 1s` it was redispatched to app2.
app1 came back about 7 s after `docker start` (gunicorn start + 2 good checks), then the turns
alternated again. The order during the failure worked because the token and cart are not tied to
app1. Our first version of this test, with `timeout connect 5s`, had 2 failed requests of 150;
that is why we lowered it (section 6.2).

### 8.2 Test B: primary database failure

**Goal.** When db1 dies, reading continues by itself; writing continues after the manual promotion.

**Method.** Order before the failure; `docker stop sna_db1`; read the catalogue every 0.5 s for
25 s and note the last failed read; try a write; run `promote_db2.sh`; order again; read both
orders back.

**Command.** `./tests/test_b_db_failover.sh`

**Result.**

| Measure | Value |
|---|---|
| Order before failure | 201 |
| Reads unavailable after db1 stopped | **2.1 s** in the final run (1 of 40 reads failed); **2–11 s** across all runs (9.9 s, 6.1 s, 2.1 s, 11.0 s; 10.3 s in Phase 5) |
| Reads in the last 5 s of the window | all OK (stable on db2) |
| Write before promotion | **503** (yellow "try again" banner) |
| Order after promotion | **201**, first try |
| Both orders visible afterwards | yes |

```text
   1 of 40 reads failed; first failure at 2.1 s, last failure at 2.1 s after db1 stopped
   HAProxy now: db1=DOWN, db2=UP, app1=UP, app2=UP
   POST /api/cart -> HTTP 503
   ...
   PASS: reads came back by themselves and stayed up: last failed read 2.1 s after db1 stopped (1 of 40 reads failed)
   PASS: write before promotion refused with 503 (shown as 'try again' banner)
   PASS: order after the promotion: 201 (try 1)
```

**Analysis.** HAProxy needs two failed checks of db1 before switching to db2. During that time the
apps' `/health` (which runs `SELECT 1`) can also fail, so HAProxy may briefly take the apps out
too, and needs two good checks to put them back. This is why the gap varies from 2 to 11 s
depending on where in the check cycle db1 stops. Writes are refused cleanly (503, nothing
half-written) until a person promotes db2; then they work at the first try.

### 8.3 Test C: request distribution

**Goal.** Requests are shared evenly between app1 and app2.

**Method.** 100 `GET /api/products` through nginx. Count who answered in two independent ways:
the `X-Served-By` header (what the customer sees), and HAProxy's own counter of connections per
server (`stot` column of the stats CSV), read before and after.

**Command.** `./tests/test_c_distribution.sh`

**Result.**

| Server | X-Served-By | HAProxy `stot` |
|---|---|---|
| app1 | **50** | 50 |
| app2 | **50** | 50 |

**Analysis.** Round robin gives an exact 50 / 50 split, and HAProxy's counters agree with the
headers, so no request went elsewhere or was counted twice.

### 8.4 Test D: consistency and durability after failover

**Goal.** After a database failover, no order is lost, duplicated or changed, and the stock is
right.

**Method.** 4 customers place 10 orders across all 8 products, including a retry with the same
`order_key` (must return the same order) and two customers racing for the last unit of a product
(exactly one may get it). We take a snapshot of all orders, order lines and stock on db1, stop db1,
promote db2, and compare db2 with the snapshot. Then `check_consistency.sh` runs, 2 more orders are
placed on db2, and `check_consistency.sh` runs again.

**Command.** `./tests/test_d_consistency.sh`

**Result.**

| Check | Result |
|---|---|
| Same `order_key` sent twice | same order #10 returned (200), no second order |
| Race for the last unit | one 201, one 409; stock 0, never negative |
| db2 vs db1 snapshot: orders | **identical** (10 rows) |
| db2 vs db1 snapshot: order lines | **identical** (11 rows) |
| db2 vs db1 snapshot: product stock | **identical** (8 rows) |
| `check_consistency.sh` after failover | 6 / 6 PASS |
| 2 more orders on db2 | 201, 201 (first try) |
| `check_consistency.sh` again | 6 / 6 PASS (12 orders, 29 units sold) |

```text
   race for the last unit of product 4: u3 -> HTTP 201, u4 -> HTTP 409
   -> exactly one got it (201), the other was refused (409)
   orders: identical (10 rows)
   items: identical (11 rows)
   stock: identical (8 rows)
   PASS: db2 has exactly the same orders, order lines and stock as db1 had: nothing lost
```

`check_consistency.sh` checks on the current primary: (a) the app's admin report and the database
agree on orders, order lines and stock; (b) for every product, seed stock − units sold = stock
now; (c) no negative stock; (d) no duplicate `order_key`; (e) every order total = Σ quantity ×
unit price; (f) no order without lines.

**Analysis.** Nothing was lost because db1 was stopped cleanly and db2 is only about 0.25 s
behind. If db1 **crashed** inside that window right after confirming an order, that order could be
missing on db2. This is the known limit of asynchronous replication (section 9).

### 8.5 Component tests (Phases 1–5)

These check scripts run automatically at the end of every `scripts/reset_all.sh`, so they ran
three times inside the final `run_all.sh`, always PASS.

| Script | Test | Result (from `evidence/run_all.txt`) |
|---|---|---|
| `check_db.sh` | a) db1 and db2 healthy | PASS |
| | b) replication threads running, lag 0 | PASS (IO=Yes, SQL=Yes, 0 s) |
| | c) same product count | PASS (8 / 8) |
| | d) `shop_app` cannot write on db2 | PASS (ERROR 1290 read-only) |
| | e) stock = −1 refused | PASS (ERROR 4025 CHECK constraint) |
| | f) duplicate `order_key` refused | PASS (ERROR 1062 duplicate entry) |
| | g) write on db1 visible on db2 | PASS (245 ms, limit 5 s) |
| `check_app.sh` | a) `/health` 200 on both apps | PASS |
| | b) token from app1 accepted by app2 | PASS |
| | c) order decreases stock exactly | PASS (10 → 8) |
| | d) same `order_key` on app1 then app2 = one order | PASS (201 then 200, 1 row) |
| | e) order larger than stock = 409, stock unchanged | PASS |
| | f) two parallel buyers of the last unit | PASS (one 201, one 409, stock 0) |
| | g) new order on db2 within 5 s | PASS (244 ms) |
| `check_lb.sh` | a) stats page: all UP, DB checks are real logins | PASS (L7OK) |
| | b) 10 requests alternate app1/app2 | PASS |
| | c) apps reach the DB through HAProxy, db2 unused | PASS |
| | d) app1 stopped → DOWN, all requests via app2 | PASS (DOWN after 7 s) |
| | e) app1 started → UP, rotation again | PASS (UP after 5 s) |
| | f) health checks cause no MariaDB connection errors | PASS (`Aborted_connects` unchanged) |
| `check_frontend.sh` | a) all pages answer 200 on :8090 | PASS |
| | b) API through nginx, alternating servers | PASS |
| | c) `/health` through nginx | PASS |
| | d) HAProxy restarted with a new IP, shop still works | PASS |
| `check_consistency.sh` | a–f) see section 8.4 | PASS |

### 8.6 Evidence files

| File | Content |
|---|---|
| `evidence/run_all.txt` | the complete final run: 3 rebuilds, all component checks, Tests A–D, summary |
| `evidence/test_a_app_failure.txt` | Test A |
| `evidence/test_b_db_failover.txt` | Test B |
| `evidence/test_c_distribution.txt` | Test C |
| `evidence/test_d_consistency.txt` | Test D |
| `evidence/phase1_check_db.txt`, `phase2_check_app.txt`, `phase3_check_lb.txt`, `phase4_check_frontend.txt` | component checks when each phase was delivered |
| `evidence/phase1_rebuild_from_zero.txt`, `phase5_reset_all.txt` | full rebuilds from zero |
| `evidence/phase5_failover_promotion.txt`, `phase5_promote_refused.txt` | promotion, MAINT kept after db1 restart, refusal while db1 is healthy |
| `evidence/platform.txt` | OS, SELinux, Docker versions, running containers |
| `evidence/screenshots/1-login.png` … `6-admin.png` | the shop in a browser, including the failover banner |

---

## 9. Known limits and possible improvements

| Limit | Effect | Possible improvement |
|---|---|---|
| **HAProxy is a single point of failure** | if `sna_haproxy` stops, the shop and the apps' DB access stop | two HAProxy instances sharing a virtual IP with **keepalived (VRRP)**: if the active one fails, the standby takes the IP within seconds |
| **Asynchronous replication** | a crash of db1 within ~0.25 s after an order can lose that order | **semi-synchronous replication**: db1 confirms a commit only after db2 has received it (slower writes) |
| **Manual DB failover** | orders are refused (503) from db1's failure until someone runs `promote_db2.sh`; reads come back after 2–11 s | a tool such as MaxScale or Orchestrator with a quorum, to promote automatically without split brain |
| **MAINT is forgotten when HAProxy restarts** | after a restart, db1 could receive traffic again if it is running | run `promote_db2.sh` again (it re-applies MAINT); better: remove db1 from `haproxy.cfg` after a promotion, or use HAProxy's server-state file |
| **db2 becomes read-only again after a restart** | its start command contains `--read-only=1` | run `promote_db2.sh` again; better: change the configuration as part of the promotion |
| **No failback** | db1 cannot rejoin as a replica of db2 automatically | rebuild db1 from a dump of db2 and make it a replica (needs `log_slave_updates` on db2); today: `reset_all.sh` |
| **Admin report without authentication** | anyone who can reach the shop can see all orders | an admin role in the token and a permission check on `/api/admin/report` |
| **Development passwords in `.env.example`** | the example values are public on GitHub | real deployments must change every value in `.env` (never committed) or use Docker secrets |
| **Plain HTTP** | passwords and tokens are not encrypted on the network | TLS on nginx (certificate), HTTPS only |
| **No database reachable at all** | reads answer 500 instead of a clear message | catch the error on reads too and answer 503 |

---

## 10. How to deploy and run

Requirements on the RHEL VM (installed once by an administrator with root rights): Docker Engine
with the Compose plugin, `git`, `curl`, `jq`, `envsubst` (package `gettext`). The user must be
allowed to run `docker`. VirtualBox port forwarding as in section 5.2.

```bash
git clone https://github.com/issamo98/sna-shop-equipe23.git ~/sna-shop
cd ~/sna-shop
cp .env.example .env          # then change every password in .env
./scripts/reset_all.sh        # build and start everything from zero, then run all checks (~2 min)
```

Then open **http://localhost:8090** (shop) and **http://localhost:8404** (HAProxy stats) from
Windows.

| Command | What it does |
|---|---|
| `./scripts/reset_all.sh` | rebuild from zero (deletes all data), run every check |
| `./tests/run_all.sh` | run Tests A–D with rebuilds in between (~6 min), summary table |
| `./tests/test_a_app_failure.sh` … `test_d_consistency.sh` | one test (B and D leave db2 as primary) |
| `./scripts/promote_db2.sh` | promote db2 after db1 has failed |
| `./scripts/check_consistency.sh` | data consistency checks on the current primary |

The live demonstration is described step by step in `docs/demo-runbook.md`.

---

## 11. Conclusion

We deployed a distributed online shop on Red Hat Enterprise Linux 10 with SELinux enforcing, using
Docker Compose: nginx, HAProxy, two stateless Django application servers and two replicated MariaDB
databases. The tests show that losing an application server is invisible to customers (0 failed
requests), that the load is shared exactly evenly, and that after a database failover and a manual
promotion no order or stock value is lost or duplicated. The main remaining weaknesses, a single
HAProxy and asynchronous replication, are known and have standard solutions (keepalived and
semi-synchronous replication).

---

## 12. Annex: repository tree

```text
sna-shop/
├── README.md                     project summary, how to run, links
├── .env.example                  every configuration variable, with dev values (copy to .env)
├── .gitignore                    keeps .env and Python caches out of git
├── docker-compose.yml            the 6 containers, network sna_net, volumes, ports
├── app/                          application servers (Django REST)
│   ├── Dockerfile                python:3.12-slim + gunicorn with 2 workers
│   ├── requirements.txt          Django, DRF, gunicorn, mysqlclient
│   ├── README.md                 the API in plain words
│   ├── manage.py                 Django command-line entry
│   ├── config/settings.py        database via HAProxy, CONN_MAX_AGE=0, timeouts
│   ├── config/urls.py            URL → view mapping
│   ├── config/wsgi.py            entry point for gunicorn
│   ├── shop/models.py            managed=False models matching db/schema.sql
│   ├── shop/views.py             all endpoints, order transaction, 503 on failover
│   ├── shop/auth.py              signed stateless token (1 h)
│   └── shop/middleware.py        adds X-Served-By to every response
├── db/
│   ├── schema.sql                tables, CHECK/UNIQUE/FK, DB users
│   ├── seed.sql                  8 products, re-runnable
│   └── README.md                 replication settings explained
├── lb/
│   ├── haproxy.cfg               web listener, mysql listener, stats page
│   └── README.md                 one-page HAProxy explainer
├── frontend/
│   ├── nginx.conf                static files + /api/ proxy to HAProxy
│   ├── README.md                 how the pages work
│   └── html/                     index (catalogue), login, cart, orders, admin pages,
│                                 their .js files, common.js, style.css
├── scripts/
│   ├── common.sh                 shared helpers (loads .env, SQL helpers)
│   ├── setup_db.sh               start DBs, replication, schema, seed (idempotent)
│   ├── check_db.sh               Phase 1 checks a–g
│   ├── check_app.sh              Phase 2 checks a–g
│   ├── check_lb.sh               Phase 3 checks a–f
│   ├── check_frontend.sh         Phase 4 checks a–d
│   ├── promote_db2.sh            manual failover: db2 becomes primary
│   ├── check_consistency.sh      data consistency checks a–f
│   ├── reset_all.sh              rebuild from zero + all checks
│   └── platform_info.sh          writes evidence/platform.txt
├── tests/
│   ├── helpers.sh                shared test helpers
│   ├── test_a_app_failure.sh     Test A
│   ├── test_b_db_failover.sh     Test B
│   ├── test_c_distribution.sh    Test C
│   ├── test_d_consistency.sh     Test D
│   └── run_all.sh                all tests in a row + summary
├── evidence/                     saved outputs of every check and test, screenshots
├── report/
│   ├── report.md                 this report
│   ├── topology.mmd              network topology (Mermaid source)
│   └── defence-qa.md             likely questions for the oral defence, with answers
└── docs/
    └── demo-runbook.md           step-by-step live demonstration
```
