from django.urls import path
from shop import views

urlpatterns = [
    path("health", views.health),
    path("api/register", views.register),
    path("api/login", views.login),
    path("api/products", views.products),
    path("api/cart", views.cart),
    path("api/cart/<int:product_id>", views.cart_item_delete),
    path("api/orders", views.orders),
    path("api/admin/report", views.admin_report),
]
