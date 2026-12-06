# Frontend (Phase 4): nginx + plain HTML/JS

The shop's web pages. Open **http://localhost:8090** (from Windows or inside the VM).
No framework, no build step: nginx serves the files in `html/` exactly as they are.

```
browser ──> nginx (sna_frontend, :8090)
              ├── /index.html, /cart.html, ... , /style.css, /*.js   -> files from html/
              └── /api/...  and  /health                              -> HAProxy :8080 -> app1 / app2
```

## Files

| File | What it does |
|---|---|
| `nginx.conf` | Serves `html/`, forwards `/api/` and `/health` to HAProxy. |
| `html/index.html` + `catalogue.js` | Product list with stock, "Add to cart". |
| `html/login.html` + `login.js` | Log in, or create an account (then logged in straight away). |
| `html/cart.html` + `cart.js` | Change quantities, remove, **Place order**. |
| `html/orders.html` + `orders.js` | My orders with their items. |
| `html/admin.html` + `admin.js` | All orders + remaining stock + which server answered ("Refresh" shows app1/app2 taking turns). |
| `html/common.js` | Used by every page: `api()` (every backend call), banner, footer "Served by", login state. |
| `html/style.css` | The one stylesheet. |

## Things to be able to explain

- **One address for everything.** The pages and the API both come from `:8090`, so the browser
  never talks to HAProxy or the apps directly (and there are no cross-site/CORS problems).
- **nginx looks up `haproxy` again and again** (`resolver 127.0.0.11 valid=10s` + `set $lb ...`).
  A plain `proxy_pass http://haproxy:8080;` looks the name up only once. When HAProxy restarted
  with a new IP, that version answered **502**, while ours kept working (measured in Phase 4).
- **Login token in `localStorage`.** It is sent as `Authorization: Bearer ...` with every request.
  Any app server can check it, so it does not matter which one answers.
- **"Served by app1/app2" in the footer** comes from the `X-Served-By` header of the last answer.
  It shows the load balancing without opening developer tools.
- **Add to cart adds.** The API *sets* the quantity, so the page sends "already in cart + new amount".
- **Place order is safe to click twice.** The page creates one `order_key` when "Place order" is
  clicked and **reuses it** if it has to try again (503 or no answer). The server refuses a second
  order with the same key and returns the first one. The key is thrown away only after a clear
  answer: done (200/201) or refused (409). The key is kept in `sessionStorage`, so it survives a page
  reload (lost answer → reload → click again = same key) but not closing the tab.
  A key belongs to **one cart content**: it is also thrown away when the cart changes or is found
  empty (an empty cart means the earlier try did go through). Otherwise an old key would make the
  next, different checkout return the old order.
  The key is not made with `crypto.randomUUID()`, because browsers only allow that on `https://`
  or `localhost`, and the shop may be opened by IP address.
- **Failover is visible, not scary.** During a database switch the app answers 503, and the page
  shows a yellow banner: "The database is switching servers. Please try again in a moment."
- **No `innerHTML` with server data.** Everything is inserted with `textContent`, so a user name
  like `<script>` is shown as text and never runs.
