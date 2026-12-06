# Phase 1 Database Tier Guide (`db1` + `db2`)

This directory contains the SQL schema, initial seed data, and documentation for Phase 1 of the distributed online shop. In Phase 1, we run **two MariaDB 10.11 containers** configured with **asynchronous GTID primary-replica replication**:

- **`db1` (`sna_db1`)** — the **primary** database server. All writes (`INSERT`, `UPDATE`, `DELETE`, `CREATE`) go here.
- **`db2` (`sna_db2`)** — the **replica** database server. It automatically copies changes from `db1` and stays **read-only** (`read_only=1`) so applications cannot accidentally write to it directly until it is promoted in a later phase.

---

## 1. `docker-compose.yml` Settings and Flags Explained

### Project, Network, and Volumes
- **`name: snashop`**: Names the Docker Compose project `snashop` so all resources are grouped cleanly and isolated from other projects on the same machine.
- **`networks: sna_net`**: Creates an isolated Docker bridge network named `sna_net`. Both `db1` and `db2` attach to this network so `db2` can connect to `db1` by service hostname (`db1:3306`).
- **`volumes: sna_db1_data`, `sna_db2_data`**: Named Docker volumes mounted at `/var/lib/mysql` inside each container. They persist database files and replication state across container restarts.

### Ports and Connection Settings
- **`ports: "127.0.0.1:3307:3306"` (`db1`) and `"127.0.0.1:3308:3306"` (`db2`)**: Maps MariaDB's internal port `3306` to distinct VM ports (`3307` for primary, `3308` for replica) so you can inspect either database from inside the VM. The `127.0.0.1` part means "only from this VM": the databases are never reachable from the network (and VirtualBox does not forward these ports to Windows either).
- **`--bind-address=0.0.0.0`**: Tells MariaDB to listen on all network interfaces *inside the container*, allowing connections from other Docker containers on `sna_net` and from the published `127.0.0.1` ports. It does not open anything on the VM itself; the `ports:` line decides that.
- **No `MARIADB_DATABASE` environment variable**: We intentionally omit `MARIADB_DATABASE` on both containers. If `db2` created its own `shop` database locally at startup, it would diverge from `db1`. Instead, `db/schema.sql` creates `shop` on `db1` only, and `db2` receives it through replication.

### Replication Flags
- **`--server-id=1` (`db1`) and `--server-id=2` (`db2`)**: Every server in a replication topology must have a unique positive integer ID. MariaDB uses `server-id` to label binary log events and prevent replication loops.
- **`--log-bin=mysql-bin`**: Enables the **binary log** (binlog), which records every data-modifying change in order. `db1` needs it so `db2` can read changes; `db2` also enables it so `db2` is ready to act as a primary if promoted later.
- **`--binlog-format=ROW`**: Records the exact changed row values rather than raw SQL statements. This avoids non-deterministic bugs (like `NOW()` or `RAND()` producing different results on `db2`).
- **`--relay-log=relay-bin`** (`db2` only): Enables the **relay log** on the replica. `db2`'s I/O thread downloads binlog events from `db1` into the relay log, and its SQL thread replays them from the relay log into `db2`'s tables.
- **`--read-only=1`** (`db2` only): Blocks write queries from normal database users (like `shop_app`) on `db2`. Only users with the `SUPER` privilege (like `root`) and the internal replication SQL thread can write to `db2`. This protects `db2` from accidental split-brain writes.

### Startup Ordering & Healthchecks
- **`healthcheck.sh --connect --innodb_initialized`**: Runs MariaDB's built-in healthcheck script to verify the server accepts connections and the InnoDB storage engine is fully initialized.
- **`depends_on: db1: condition: service_healthy`**: Ensures Docker Compose waits until `db1` is truly ready to accept queries before starting `db2`.

### Database Accounts (`repl` and `shop_app`)
- **`repl`** (`REPLICATION SLAVE` on `*.*`): Has only the minimum permission required for `db2` to stream binlog events from `db1`. It cannot read or modify application tables.
- **`shop_app`** (`ALL PRIVILEGES ON shop.*`, **no `SUPER`**): The account the application servers use. Because it has **no `SUPER` privilege**, `--read-only=1` on `db2` strictly blocks any accidental write sent to the replica. (If the app used `root`, `root` has `SUPER` and would bypass `read_only=1`!)
- **`haproxy_check`** (no password, **no privileges at all**): HAProxy logs in with it every 2 s to check that db1/db2 are alive (`option mysql-check`). A real login instead of a bare TCP connect, because MariaDB counts a bare connect as a connection error and blocks the host after `max_connect_errors` (100). See `lb/README.md`.

---

## 2. SQL Schema & Constraints Explained (`db/schema.sql`)

### Database & Storage Engine
- **`CREATE DATABASE IF NOT EXISTS shop` / `CREATE TABLE IF NOT EXISTS ...`**: Makes the script **idempotent**—you can run it multiple times without crashing on "already exists" errors.
- **`ENGINE=InnoDB`**: MariaDB's default transactional storage engine. Required for ACID transactions, row-level locking, and `FOREIGN KEY` constraints.
- **`CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci`**: Full UTF-8 support (4 bytes per character, including emojis and international scripts) with case-insensitive Unicode sorting.

### Table-by-Table Constraints

#### `users`
- **`id INT AUTO_INCREMENT PRIMARY KEY`**: Uniquely identifies every user with an automatically increasing integer ID.
- **`username VARCHAR(100) NOT NULL UNIQUE`**:
  - `NOT NULL`: Every user must have a username.
  - `UNIQUE`: Prevents two accounts from registering with the same username.
- **`password_hash VARCHAR(255) NOT NULL`**: Ensures no user can be stored without a password hash.
- **`created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP`**: Automatically records when the user was created without requiring the app to supply it.

#### `products`
- **`id INT AUTO_INCREMENT PRIMARY KEY`**: Unique identifier for each product.
- **`name VARCHAR(255) NOT NULL UNIQUE`**: Prevents missing or duplicate product names (also allows `seed.sql` to update existing products safely by name).
- **`price DECIMAL(10,2) NOT NULL`**: Exact fixed-point decimal (up to 10 digits total, 2 after the decimal point) to avoid floating-point rounding errors in money calculations.
- **`CHECK (price > 0)`**: Database-level guard ensuring no product can have a zero or negative price.
- **`stock INT NOT NULL` and `CHECK (stock >= 0)`**: Prevents inventory from ever going negative, even under concurrent checkouts.

#### `cart_items`
- **`id INT AUTO_INCREMENT PRIMARY KEY`**: Unique row identifier for each cart line.
- **`user_id INT NOT NULL` + `FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE`**: Links each cart item to a real user; if the user is deleted, their cart items are automatically removed (`CASCADE`).
- **`product_id INT NOT NULL` + `FOREIGN KEY (product_id) REFERENCES products(id) ON DELETE RESTRICT`**: Ensures cart items only reference real products and prevents deleting a product that is currently in someone's cart (`RESTRICT`).
- **`quantity INT NOT NULL` + `CHECK (quantity > 0)`**: Prevents zero or negative quantities in a shopping cart.
- **`UNIQUE (user_id, product_id)`**: Guarantees a user can only have one row per product in their cart (adding more increments `quantity` instead of creating duplicate rows).

#### `orders`
- **`id INT AUTO_INCREMENT PRIMARY KEY`**: Unique identifier for each order.
- **`user_id INT NOT NULL` + `FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE RESTRICT`**: Every order must belong to a valid user, and users with order history cannot be deleted casually.
- **`order_key VARCHAR(64) NOT NULL UNIQUE`**: Idempotency key for order placement. If a client retries a checkout request due to a network timeout, the `UNIQUE` constraint guarantees the same order is never created twice.
- **`total DECIMAL(10,2) NOT NULL`**: Exact monetary total for the order.
- **`status VARCHAR(20) NOT NULL DEFAULT 'PENDING'`**: Tracks order lifecycle state and defaults to `'PENDING'` if omitted.
- **`created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP`**: Automatically records order creation time.

#### `order_items`
- **`id INT AUTO_INCREMENT PRIMARY KEY`**: Unique identifier for each line item in an order.
- **`order_id INT NOT NULL` + `FOREIGN KEY (order_id) REFERENCES orders(id) ON DELETE CASCADE`**: Ties each line item to an existing order; deleting an order removes its line items.
- **`product_id INT NOT NULL` + `FOREIGN KEY (product_id) REFERENCES products(id) ON DELETE RESTRICT`**: Prevents orphaned product references and preserves product integrity for past orders.
- **`quantity INT NOT NULL` + `CHECK (quantity > 0)`**: Prevents ordering zero or negative quantities.
- **`unit_price DECIMAL(10,2) NOT NULL`**: Captures the product's price at the time of purchase so later price changes do not alter historical orders.

### Re-runnable Seeding (`db/seed.sql`)
- **`INSERT INTO products (...) VALUES (...) ON DUPLICATE KEY UPDATE id = id`**: Because `products.name` is `UNIQUE`, a product that already exists hits a "duplicate key". `id = id` means "then change nothing". So re-running `seed.sql` never fails, never inserts duplicates, and **never resets stock** (resetting stock after orders were placed would break consistency).

---

### Database users and passwords
- The two `CREATE USER` lines in `schema.sql` contain placeholders `${REPL_PASSWORD}` and `${APP_DB_PASSWORD}`. `scripts/setup_db.sh` replaces them with the values from `.env` using `envsubst` before sending the file to `db1`. Passwords are never written into git.
- Each `CREATE USER IF NOT EXISTS` is followed by `ALTER USER ... IDENTIFIED BY`, so if you change a password in `.env` and re-run setup, the database follows.
- Passwords may only contain letters, digits, `_`, `.` and `-` (checked in `scripts/common.sh`). That way they can be put inside SQL quotes without any escaping.

---

## 3. Running Setup & Verification (bash, on the RHEL VM)

From the repository root (`~/sna-shop`):

```bash
cp .env.example .env          # first time only, then edit the passwords
./scripts/setup_db.sh         # start db1 + db2, replication, schema, products
./scripts/check_db.sh         # 7 tests a) to g), PASS/FAIL each
```

`setup_db.sh` is idempotent: running it again changes nothing that is already correct.
Both scripts load `scripts/common.sh`, which goes to the repo root, loads `.env`, and defines
the small helpers `root_sql`, `app_sql`, `replica_field` and `health`.

Look at the databases by hand (from inside the VM):

```bash
docker exec -it sna_db1 mariadb -u root -p            # primary
docker exec -it sna_db2 mariadb -u root -p            # replica
# then e.g.:  SHOW SLAVE STATUS\G   (on db2)   or   SELECT * FROM shop.products;
```
