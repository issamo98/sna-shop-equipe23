# HAProxy in 30 minutes (Phase 3 study sheet)

No programming knowledge needed. Read it once, then open the stats page and watch it while
someone stops and starts app1.

## 1. What is a load balancer?

A **receptionist** in front of several identical workers. Customers never pick a worker
themselves: they talk to the receptionist, who sends each one to a worker that is **available**.

In our shop the receptionist is **HAProxy** (container `sna_haproxy`). The workers are the two
app servers `app1` and `app2`. They run the same program, so it does not matter which one
answers. Every answer carries a label, the `X-Served-By` header, saying who answered.

```
browser ──> HAProxy :8080 ──┬──> app1 ──┐
                            └──> app2 ──┤
                                        v
                 HAProxy :3306 ──> db1 (primary)   [db2 = backup, only if db1 is DOWN]
```

HAProxy does **two jobs**: it shares the web requests between app1 and app2, *and* it decides
which database the apps use.

## 2. Roundrobin = taking turns

`balance roundrobin` means: request 1 to app1, request 2 to app2, request 3 to app1, and so on.
Simple and fair when the workers are identical. Our test sends 10 requests and sees
`app1 app2 app1 app2 ...`.

## 3. Health checks: how HAProxy knows a server is alive

Every **2 seconds** HAProxy asks each app `GET /health`. The app answers `200` only if it is
running **and** can reach the database.

- **2 failed answers in a row → DOWN.** HAProxy stops sending customers there.
- **2 good answers in a row → UP.** HAProxy sends customers there again. Nobody has to do anything.

"2 in a row" avoids reacting to a single hiccup. So a dead app is detected in about 4–7 seconds.

## 4. The stats page: http://localhost:8404/

Login: `STATS_USER` / `STATS_PASSWORD` from `.env`. One table per part:

- **apps**: `app1`, `app2`. Green = UP, red = DOWN. "LastChk" shows the last check result
  (for example `L7OK/200`).
- **mysql**: `db1` (active), `db2` (marked "backup"). Normally db1 gets all the DB connections.
- **Admin mode** is on: a logged-in user can tick a server and set it to **MAINT**
  (maintenance = take it out on purpose). Phase 5 uses this to keep the old db1 out after a
  failover.

## 5. What happens when app1 dies (our test d)

1. Someone stops app1.
2. HAProxy's next 2 checks of app1 fail, so app1 becomes **DOWN** (red) after a few seconds.
3. From then on every request goes to app2. Customers notice nothing.
   If a request was already on its way to app1, HAProxy **retries it on app2** (`retries 2` +
   `option redispatch 1` = every retry goes to the other server). `timeout connect 1s` makes
   that fast: a stopped container does not answer at all, so HAProxy gives up on it after 1 s
   instead of 5 s. (Measured in Test A: 0 failed requests out of ~120 while app1 was stopped.)
4. app1 is started again. After 2 good checks it is **UP** (green) and back in the turn-taking.

## 6. The database part: db1 first, db2 as backup

The apps do not connect to db1 directly. They connect to **HAProxy port 3306**, which forwards to
db1. If db1 is DOWN, it forwards to db2 (`backup`). db2 is a read-only copy: customers can still
browse, but cannot order (they get "try again in a moment") until someone runs the promotion
script (Phase 5).

**HAProxy really logs in. It does not just knock.** For the databases, the health check is a real
MariaDB login as user `haproxy_check` (no password, no rights at all), followed by a clean goodbye.
Why: if HAProxy only "knocked" (open a connection, close it without logging in), MariaDB would count
every knock as a connection error. After 100 errors MariaDB **blocks** the HAProxy machine
completely, and the whole shop stops. With a check every 2 seconds, that would happen within a few
minutes. We measured it: 3 knocks = 3 errors; HAProxy's real logins = 0 errors.

## 7. The 5 lines of `haproxy.cfg` that matter

| Line | In plain words |
|---|---|
| `balance roundrobin` | app1 and app2 take turns. |
| `option httpchk GET /health` + `http-check expect status 200` | To check an app, ask `/health`; only answer 200 counts as healthy. |
| `default-server inter 2s fall 2 rise 2` | Check every 2 s; DOWN after 2 failures, UP after 2 successes. |
| `server db2 db2:3306 check backup` | db2 is used only when db1 is DOWN. |
| `option mysql-check user haproxy_check post-41` | DB check = a real login as `haproxy_check`, not just a knock. |

One more line worth knowing: `resolvers docker` makes HAProxy ask Docker again and again where
`app1`, `db1`, ... are, because a restarted container can get a new address.

## 8. Known limits (say them honestly)

- **HAProxy itself is a single point of failure.** If `sna_haproxy` stops, the whole shop stops.
  The real-world fix is two HAProxies sharing one address (keepalived), which is out of scope.
- If db1 comes back UP, HAProxy would automatically send traffic to db1 again, even if db2 was
  promoted in the meantime and has newer orders. Phase 5 prevents this (db1 set to MAINT).

## Try it yourself

```bash
docker stop sna_app1      # watch app1 turn red on the stats page
docker start sna_app1     # watch it turn green again
./scripts/check_lb.sh     # the same, automatically, with PASS/FAIL
```
