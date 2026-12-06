# Phase 2 Application Servers (`app1` & `app2`)

This directory contains the stateless **Django 5 + Django REST Framework** API service running in two identical containers (`sna_app1` on port `8001` and `sna_app2` on port `8002`), both built from a single `Dockerfile`.

---

## 1. How a Request Flows

1. A client sends an HTTP request (for example `POST /api/orders`) to `app1` (`:8001`) or `app2` (`:8002`).
2. **Gunicorn** (running 2 worker processes inside the container) passes the request to Django's WSGI entrypoint (`config/wsgi.py`).
3. **Middleware** runs (`CommonMiddleware`, `ServedByMiddleware`). After the view returns a response, `ServedByMiddleware` adds the `X-Served-By: app1` (or `app2`) header so you can see which server handled the request.
4. **URL Routing** (`config/urls.py`) matches the path to a DRF view in `shop/views.py`.
5. **Authentication** (`shop/auth.py`): for protected endpoints, `StatelessTokenAuthentication` reads `Authorization: Bearer <token>`, verifies its HMAC signature and 1-hour expiry using `SECRET_KEY`, and loads the `User` from MariaDB (`db1`).
6. **Database Access** (`shop/models.py`): Django ORM queries the existing `shop` tables (`users`, `products`, `cart_items`, `orders`, `order_items`) via `shop_app` on `DB_HOST` (`haproxy`, which forwards to db1, or to db2 if db1 is DOWN). Every model has `managed = False` so Django never alters the schema created in Phase 1.

---

## 2. What Each File Does

- `Dockerfile` — Builds a single `python:3.12-slim` image with `libmariadb-dev`, `pkg-config`, and `gcc` (needed to compile `mysqlclient`), installs Python dependencies, and launches Gunicorn with 2 workers.
- `requirements.txt` — Pins Django 5, Django REST Framework, Gunicorn, and `mysqlclient`.
- `manage.py` — Standard Django CLI entrypoint.
- `config/settings.py` — Configures the MariaDB connection from environment variables (`DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`), disables Django migrations for `shop`, omits `admin`/`sessions`/`auth` tables, and configures DRF with stateless authentication. `SECRET_KEY` has no default on purpose: if it is missing, the app refuses to start.
- `config/urls.py` — Maps `/health`, `/api/register`, `/api/login`, `/api/products`, `/api/cart`, `/api/cart/<product_id>`, `/api/orders`, and `/api/admin/report`.
- `config/wsgi.py` — WSGI application loaded by Gunicorn.
- `shop/models.py` — Unmanaged (`managed = False`) ORM models mapped directly to the tables in `db/schema.sql`.
- `shop/auth.py` — `StatelessTokenAuthentication`, `IsShopUser` permission, and token helpers using `django.core.signing`.
- `shop/middleware.py` — `ServedByMiddleware` that attaches `X-Served-By: <SERVER_NAME>` to every response.
- `shop/views.py` — API endpoints for health checks, user registration/login, product listing, DB-backed cart management, transactional order checkout, and the admin report. Also the small helper `_db_unavailable()` (see "During a database failover" below).

---

## 3. Why Key Design Choices Were Made

### Why Stateless Signed Tokens?
If `app1` stored login sessions in its local RAM, a client whose next request lands on `app2` (via a load balancer in later phases) would appear logged out. Instead, on `/api/login`, the server signs `{ "uid": user_id }` with `django.core.signing.dumps` using a shared `SECRET_KEY` and sends it to the client. Both `app1` and `app2` share the same `SECRET_KEY`, so either server can verify any token independently with **zero shared session memory** (and tokens expire automatically after 1 hour).

### Why `SELECT ... FOR UPDATE` Ordered by `product_id`?
Suppose two users try to buy the last remaining unit of a product at the exact same millisecond:
- Without row locking, both transactions could read `stock = 1`, both think stock is available, and one would drive stock negative (or crash on the `CHECK (stock >= 0)` constraint).
- Wrapping checkout in `transaction.atomic()` and running `Product.objects.select_for_update()...order_by("id")` tells InnoDB to lock the product rows until the transaction commits. The second user waits for the first to finish, then sees `stock = 0` and receives a clean `409 Conflict`.
- Locking rows in a consistent **ascending `product_id` order** prevents **deadlocks** when two shoppers check out carts containing the same products in different orders.

### Why an Idempotent `order_key`?
On unreliable networks, a client might click "Place Order", lose Wi-Fi before receiving the response, and retry the request (possibly hitting `app2` instead of `app1`). The client sends a unique `order_key` per checkout attempt:
- Before creating anything, `POST /api/orders` checks whether an order with that `order_key` already exists for the user and returns it (`200 OK`) without charging or decrementing stock again.
- Even if two identical requests race in parallel, the `UNIQUE` constraint on `orders.order_key` causes the second insert to raise `IntegrityError`, which the view catches outside the rolled-back transaction and turns into `200 OK` with the existing order instead of a `500` error.

### Why `CONN_MAX_AGE = 0`?
Django opens a **new** database connection for every request and closes it at the end. It is a tiny bit slower, but when the database behind `DB_HOST` changes (failover from db1 to db2 in Phase 3/5), the very next request already goes to the new server. A kept-open connection could still point at the dead db1.

### During a database failover: 503, not 500
If db1 dies, HAProxy (Phase 3) sends database traffic to db2. db2 is **read-only** until someone runs `scripts/promote_db2.sh`. During that time:
- **Reads still work** (products, cart, my orders, admin report).
- **Writes are refused** by MariaDB with error 1290 ("running with the --read-only option"). Django raises this as `OperationalError`.
- The four write endpoints (`POST /api/register`, `POST /api/cart`, `DELETE /api/cart/<id>`, `POST /api/orders`) catch `OperationalError` and answer **503** `{"detail": "database is read-only or unavailable during failover, try again in a moment"}` instead of a crash (500). 503 means "temporary, try again". For `POST /api/orders` the whole transaction was rolled back, so a retry with the **same** `order_key` is safe.

---

## 4. Environment variables

Set in `docker-compose.yml` from `.env` (only these; the app never gets the MariaDB root password):

| Variable | app1 / app2 | Why |
|---|---|---|
| `DB_HOST`, `DB_PORT` | `haproxy`, `3306` (HAProxy's DB listener) | HAProxy forwards to db1, or to db2 if db1 is DOWN |
| `DB_NAME`, `DB_USER` | `shop`, `shop_app` | never `root`: root ignores `read_only` |
| `DB_PASSWORD` | `APP_DB_PASSWORD` from `.env` | password of `shop_app` |
| `SECRET_KEY` | same value for both | so a token from app1 is valid on app2 |
| `SERVER_NAME` | `app1` / `app2` | shown in the `X-Served-By` header |

---

## 5. Run and check it (on the RHEL VM)

```bash
./scripts/setup_db.sh                      # Phase 1: databases first
docker compose up -d --build app1 app2     # build the image once, start both apps
curl -i http://localhost:8001/health       # 200 + "X-Served-By: app1"
./scripts/check_app.sh                     # 7 tests a) to g), PASS/FAIL each
```

`check_app.sh` uses its own test product and users (named `checkapp-...`) and deletes them at the end, so the real shop data is not touched.
