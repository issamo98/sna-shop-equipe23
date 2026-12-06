// login.js: the log in / create account page (login.html).

// Log in: POST /api/login -> { token }. We keep the token in localStorage;
// common.js sends it with every later request ("Authorization: Bearer ...").
async function logIn(username, password) {
    const result = await api("POST", "/api/login", { username: username, password: password });
    if (result.status === 200) {
        localStorage.setItem("token", result.data.token);
        localStorage.setItem("username", username);
        window.location.href = "index.html";
    }
}

document.getElementById("login-form").addEventListener("submit", function (event) {
    event.preventDefault();          // stay on the page, we send it ourselves
    const form = event.target;
    logIn(form.username.value.trim(), form.password.value);
});

// Create account: POST /api/register, then log in straight away.
document.getElementById("register-form").addEventListener("submit", async function (event) {
    event.preventDefault();
    const form = event.target;
    const username = form.username.value.trim();
    const password = form.password.value;
    const result = await api("POST", "/api/register", { username: username, password: password });
    if (result.status === 201) {
        await logIn(username, password);
    }
});

// This page loads no data, so ask /health once: the footer then shows which
// app server answered, and a banner appears if the database is unreachable.
api("GET", "/health");
