// admin.js: the admin report (admin.html).
// All orders of all users + remaining stock + which app server answered.
// Click "Refresh" several times to watch app1 and app2 take turns.

// GET /api/admin/report -> { server, products: [...], orders: [...] }
async function loadReport() {
    const result = await api("GET", "/api/admin/report");
    if (result.status !== 200) {
        return;
    }
    const report = result.data;
    document.getElementById("report-server").textContent = report.server;

    const stock = document.getElementById("stock");
    stock.textContent = "";
    for (const product of report.products) {
        const row = document.createElement("tr");
        addCell(row, product.id);
        addCell(row, product.name);
        addCell(row, product.price, "number");
        addCell(row, product.stock, "number");
        stock.appendChild(row);
    }

    const orders = document.getElementById("all-orders");
    orders.textContent = "";
    for (const order of report.orders) {
        const row = document.createElement("tr");
        addCell(row, "#" + order.id);
        addCell(row, order.username);
        addCell(row, formatDate(order.created_at));
        addItemsCell(row, order.items);
        addCell(row, order.total, "number");
        addCell(row, order.order_key, "muted");
        orders.appendChild(row);
    }
    document.getElementById("order-count").textContent = report.orders.length;
}

document.getElementById("refresh").addEventListener("click", loadReport);
loadReport();
