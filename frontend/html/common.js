// common.js: loaded by EVERY page, before the page's own script.
// It contains:
//   - api(): the one function every page uses to talk to the backend
//   - the message banner (success / failover warning / error)
//   - the footer "Served by app1/app2"
//   - the login state in the header (user name, log out)
//
// The login token is kept in the browser's localStorage, so it survives a
// page reload. The servers keep no session: the token itself proves who we are.

function getToken() {
    return localStorage.getItem("token");
}

// ---- Banner ------------------------------------------------------------------
// kind = "ok" (green), "warn" (yellow) or "error" (red)
function showBanner(text, kind) {
    const banner = document.getElementById("banner");
    banner.textContent = text;
    banner.className = "banner " + kind;
    banner.hidden = false;
}

// ---- Footer: which app server answered the last request ----------------------
function showServedBy(serverName) {
    if (serverName) {
        document.getElementById("served-by").textContent = serverName;
    }
}

// ---- api(): every call to the backend goes through here ----------------------
// method: "GET", "POST" or "DELETE"; path: e.g. "/api/products";
// body: a JavaScript object to send as JSON (or nothing).
// Returns { status, data }: the HTTP status code (0 = no answer at all) and
// the JSON answer. On any error it shows a banner, so the pages only need to
// handle the success case.
async function api(method, path, body) {
    const headers = {};
    const token = getToken();
    if (token) {
        headers["Authorization"] = "Bearer " + token;   // proves who we are
    }
    const options = { method: method, headers: headers };
    if (body !== undefined) {
        headers["Content-Type"] = "application/json";
        options.body = JSON.stringify(body);
    }

    let response;
    try {
        response = await fetch(path, options);
    } catch (error) {
        // No answer at all (network down, nginx stopped, ...).
        showBanner("Cannot reach the shop right now. Please try again in a moment.", "warn");
        return { status: 0, data: null };
    }

    // app1 or app2 puts its name in this header; nginx and HAProxy pass it on.
    showServedBy(response.headers.get("X-Served-By"));

    // Error pages from nginx or HAProxy are HTML, not JSON: then data stays null.
    let data = null;
    try {
        data = await response.json();
    } catch (error) {
        data = null;
    }

    if (response.status === 502 || response.status === 503 || response.status === 504) {
        // 503 from the app = database is read-only/unreachable during failover.
        // 502/503/504 from nginx/HAProxy = no app server available right now.
        showBanner("The database is switching servers. Please try again in a moment.", "warn");
    } else if (response.status === 401) {
        // Token missing, wrong or older than 1 hour.
        localStorage.removeItem("token");
        localStorage.removeItem("username");
        showUserArea();
        showBanner("Please log in (again).", "error");
    } else if (response.status >= 400) {
        // Normal "no" from the shop, e.g. "Insufficient stock" or "Cart is empty".
        const text = data && data.detail ? data.detail : "Something went wrong (HTTP " + response.status + ").";
        showBanner(text, "error");
    }

    return { status: response.status, data: data };
}

// ---- Header: "Logged in as ... / Log out" or "Log in" -------------------------
function showUserArea() {
    const area = document.getElementById("user-area");
    area.textContent = "";
    const username = localStorage.getItem("username");
    if (getToken() && username) {
        area.append("Logged in as " + username + " · ");
        const logout = document.createElement("a");
        logout.href = "#";
        logout.textContent = "Log out";
        logout.addEventListener("click", function (event) {
            event.preventDefault();
            localStorage.removeItem("token");
            localStorage.removeItem("username");
            window.location.href = "index.html";
        });
        area.append(logout);
    } else {
        const login = document.createElement("a");
        login.href = "login.html";
        login.textContent = "Log in";
        area.append(login);
    }
}

// ---- Order key (see cart.js) --------------------------------------------------
// A key belongs to ONE cart content. When the cart changes, the next
// "Place order" is a different order and must get a new key.
function forgetOrderKey() {
    sessionStorage.removeItem("orderKey");
}

// ---- Small helpers to build tables -------------------------------------------
// We always use textContent (never innerHTML) for data from the server, so a
// user name like "<script>..." is shown as text and never runs as code.
function addCell(row, text, className) {
    const cell = document.createElement("td");
    cell.textContent = text;
    if (className) {
        cell.className = className;
    }
    row.appendChild(cell);
    return cell;
}

// "2 × Wireless Mouse" lines, one per order item, in one table cell.
function addItemsCell(row, items) {
    const cell = document.createElement("td");
    for (const item of items) {
        const line = document.createElement("div");
        line.textContent = item.quantity + " × " + item.product_name;
        cell.appendChild(line);
    }
    row.appendChild(cell);
}

function formatDate(isoText) {
    return isoText ? new Date(isoText).toLocaleString() : "";
}

showUserArea();
