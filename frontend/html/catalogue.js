// catalogue.js: the product list (index.html).
// Shows every product with its stock, and lets a logged-in user add some to the cart.

// product id -> quantity already in my cart (so we can ADD to it, see below)
const inCart = {};

async function loadCatalogue() {
    // 1. If logged in: what is already in my cart?   GET /api/cart
    if (getToken()) {
        const cart = await api("GET", "/api/cart");
        if (cart.status === 200) {
            for (const item of cart.data.items) {
                inCart[item.product_id] = item.quantity;
            }
        }
    }

    // 2. All products with price and stock.   GET /api/products
    const result = await api("GET", "/api/products");
    if (result.status !== 200) {
        return;      // api() already showed a banner
    }
    const tbody = document.getElementById("products");
    tbody.textContent = "";
    for (const product of result.data) {
        tbody.appendChild(productRow(product));
    }
}

// One table row: name, price, stock, in my cart, [quantity] [Add to cart]
function productRow(product) {
    const row = document.createElement("tr");
    addCell(row, product.name);
    addCell(row, product.price, "number");
    addCell(row, product.stock, "number");
    const inCartCell = addCell(row, inCart[product.id] || 0, "number");

    const quantity = document.createElement("input");
    quantity.type = "number";
    quantity.min = "1";
    quantity.value = "1";
    row.appendChild(document.createElement("td")).appendChild(quantity);

    const button = document.createElement("button");
    button.textContent = "Add to cart";
    button.addEventListener("click", function () {
        addToCart(product, quantity, inCartCell);
    });
    row.appendChild(document.createElement("td")).appendChild(button);
    return row;
}

async function addToCart(product, quantityInput, inCartCell) {
    if (!getToken()) {
        showBanner("Please log in first.", "error");
        return;
    }
    const quantity = parseInt(quantityInput.value, 10);
    if (!(quantity >= 1)) {
        showBanner("The quantity must be 1 or more.", "error");
        return;
    }
    // POST /api/cart SETS the quantity of a product in the cart, it does not
    // add to it. So we send: what is already in the cart + the new amount.
    const newQuantity = (inCart[product.id] || 0) + quantity;
    const result = await api("POST", "/api/cart", { product_id: product.id, quantity: newQuantity });
    if (result.status === 200) {
        inCart[product.id] = newQuantity;
        inCartCell.textContent = newQuantity;
        forgetOrderKey();          // the cart changed: a new order needs a new key
        showBanner(product.name + ": " + newQuantity + " in your cart.", "ok");
    }
}

loadCatalogue();
