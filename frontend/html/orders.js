// orders.js: the list of my orders (orders.html).

// GET /api/orders -> my orders, newest first, each with its items.
async function loadOrders() {
    if (!getToken()) {
        showBanner("Please log in to see your orders.", "error");
        return;
    }
    const result = await api("GET", "/api/orders");
    if (result.status !== 200) {
        return;
    }
    const tbody = document.getElementById("orders");
    tbody.textContent = "";
    for (const order of result.data) {
        const row = document.createElement("tr");
        addCell(row, "#" + order.id);
        addCell(row, formatDate(order.created_at));
        addItemsCell(row, order.items);
        addCell(row, order.total, "number");
        addCell(row, order.status);
        tbody.appendChild(row);
    }
    document.getElementById("no-orders").hidden = result.data.length > 0;
    document.getElementById("orders-table").hidden = result.data.length === 0;
}

loadOrders();
