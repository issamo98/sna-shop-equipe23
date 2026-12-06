// cart.js: my cart and "Place order" (cart.html).

// The order_key of the order we are trying to place.
// It is created ONCE when "Place order" is clicked and REUSED if we have to
// try again (503 during failover, or no answer). The server keeps order_key
// UNIQUE, so the same key can never create two orders: if the first try did
// reach the database, the retry just gets that same order back.
// It is kept in sessionStorage: that survives a page reload (so "no answer ->
// reload -> click again" still sends the same key) but not closing the tab.
// That is enough for a retry.
// The key is thrown away (forgetOrderKey in common.js) when:
//   - the answer is clear: done (200/201) or refused (409);
//   - the cart changes (add, update, remove): new cart = new order = new key;
//   - the cart is found EMPTY: the earlier try did go through (the server
//     empties the cart when it saves an order), so there is nothing to retry.

// Why not crypto.randomUUID()? Browsers only allow it on https:// or on
// "localhost". If the shop is opened by IP address (http://10.0.2.15:8090),
// it would fail and nobody could order. Time in ms + random letters is unique
// enough for one shopper.
function newOrderKey() {
    return "ord-" + Date.now() + "-" + Math.random().toString(36).slice(2, 10);
}

// GET /api/cart -> { items: [...], total }
async function loadCart() {
    if (!getToken()) {
        showBanner("Please log in to see your cart.", "error");
        return;
    }
    const result = await api("GET", "/api/cart");
    if (result.status !== 200) {
        return;
    }
    const items = result.data.items;
    if (items.length === 0) {
        forgetOrderKey();
    }
    const tbody = document.getElementById("cart-items");
    tbody.textContent = "";
    for (const item of items) {
        tbody.appendChild(cartRow(item));
    }
    document.getElementById("cart-total").textContent = result.data.total;
    document.getElementById("cart-empty").hidden = items.length > 0;
    document.getElementById("cart-table").hidden = items.length === 0;
    document.getElementById("place-order").disabled = items.length === 0;
}

// One row: name, price, [quantity] [Update], line total, [Remove]
function cartRow(item) {
    const row = document.createElement("tr");
    addCell(row, item.name);
    addCell(row, item.price, "number");

    const quantityCell = document.createElement("td");
    const quantity = document.createElement("input");
    quantity.type = "number";
    quantity.min = "1";
    quantity.value = item.quantity;
    const update = document.createElement("button");
    update.className = "secondary";
    update.textContent = "Update";
    update.addEventListener("click", function () {
        updateQuantity(item.product_id, quantity.value);
    });
    quantityCell.append(quantity, " ", update);
    row.appendChild(quantityCell);

    addCell(row, item.line_total, "number");

    const remove = document.createElement("button");
    remove.className = "secondary";
    remove.textContent = "Remove";
    remove.addEventListener("click", function () {
        removeItem(item.product_id);
    });
    row.appendChild(document.createElement("td")).appendChild(remove);
    return row;
}

// POST /api/cart with the NEW total quantity (the API sets, it does not add).
async function updateQuantity(productId, value) {
    const quantity = parseInt(value, 10);
    if (!(quantity >= 1)) {
        showBanner("The quantity must be 1 or more (use Remove to delete).", "error");
        return;
    }
    const result = await api("POST", "/api/cart", { product_id: productId, quantity: quantity });
    if (result.status === 200) {
        forgetOrderKey();
        showBanner("Quantity updated.", "ok");
        loadCart();
    }
}

// DELETE /api/cart/<product_id>
async function removeItem(productId) {
    const result = await api("DELETE", "/api/cart/" + productId);
    if (result.status === 200) {
        forgetOrderKey();
        showBanner("Removed from your cart.", "ok");
        loadCart();
    }
}

// POST /api/orders { order_key }. The server takes the items from my cart,
// checks the stock and computes the total itself.
async function placeOrder() {
    const button = document.getElementById("place-order");
    button.disabled = true;          // no second click while we wait
    let orderKey = sessionStorage.getItem("orderKey");   // left over from a failed try?
    if (orderKey === null) {
        orderKey = newOrderKey();
        sessionStorage.setItem("orderKey", orderKey);
    }
    const result = await api("POST", "/api/orders", { order_key: orderKey });
    button.disabled = false;

    if (result.status === 200 || result.status === 201) {
        // Done (201 = new order, 200 = this key was already ordered: same order).
        forgetOrderKey();
        showBanner("Order #" + result.data.id + " placed. Total: " + result.data.total + ".", "ok");
        loadCart();
    } else if (result.status === 409) {
        // A clear "no" (not enough stock, or empty cart): nothing was ordered,
        // so the next click is a NEW attempt with a new key.
        forgetOrderKey();
        loadCart();
    } else {
        // Anything else (503 during failover, no answer): keep the key, so
        // clicking "Place order" again (even after a reload) retries with the
        // SAME key. Reload the cart: if it is now empty, the order did go
        // through after all (loadCart then forgets the key).
        loadCart();
    }
}

document.getElementById("place-order").addEventListener("click", placeOrder);
loadCart();
