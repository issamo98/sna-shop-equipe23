from decimal import Decimal

from django.conf import settings
from django.contrib.auth.hashers import check_password, make_password
from django.db import IntegrityError, OperationalError, connection, transaction
from rest_framework import status
from rest_framework.decorators import api_view, permission_classes
from rest_framework.response import Response

from shop.auth import IsShopUser, create_auth_token
from shop.models import CartItem, Order, OrderItem, Product, User


def _db_unavailable():
    """Answer 503 when a write cannot reach a writable database.

    Main case (Test B): db1 is down, HAProxy sends us to db2, and db2 is still
    read-only because nobody has promoted it yet. MariaDB then refuses the
    write with error 1290, which Django raises as OperationalError. Without
    this, the user would get a 500 "server error". 503 says "temporary, retry".
    """
    return Response(
        {"detail": "database is read-only or unavailable during failover, try again in a moment"},
        status=status.HTTP_503_SERVICE_UNAVAILABLE,
    )


def _parse_positive_int(value):
    if isinstance(value, bool):
        return None
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return None
    return parsed if parsed > 0 else None


def _serialize_product(product: Product) -> dict:
    return {
        "id": product.id,
        "name": product.name,
        "price": str(product.price),
        "stock": product.stock,
    }


def _serialize_order(order: Order) -> dict:
    return {
        "id": order.id,
        "user_id": order.user_id,
        "order_key": order.order_key,
        "total": str(order.total),
        "status": order.status,
        "created_at": order.created_at.isoformat() if order.created_at else None,
        "items": [
            {
                "product_id": item.product_id,
                "product_name": item.product.name,
                "quantity": item.quantity,
                "unit_price": str(item.unit_price),
            }
            for item in order.items.all()
        ],
    }


@api_view(["GET"])
def health(request):
    try:
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            cursor.fetchone()
    except Exception as exc:
        return Response(
            {"status": "error", "server": settings.SERVER_NAME, "detail": str(exc)},
            status=status.HTTP_503_SERVICE_UNAVAILABLE,
        )
    return Response({"status": "ok", "server": settings.SERVER_NAME}, status=status.HTTP_200_OK)


@api_view(["POST"])
def register(request):
    username = (request.data.get("username") or "").strip()
    password = request.data.get("password") or ""

    if not username or len(username) > 100 or not isinstance(password, str) or not password:
        return Response(
            {"detail": "username (1-100 chars) and password are required"},
            status=status.HTTP_400_BAD_REQUEST,
        )

    password_hash = make_password(password)
    try:
        user = User.objects.create(username=username, password_hash=password_hash)
    except IntegrityError:
        return Response({"detail": "Username already exists"}, status=status.HTTP_409_CONFLICT)
    except OperationalError:
        return _db_unavailable()

    return Response(
        {"id": user.id, "username": user.username},
        status=status.HTTP_201_CREATED,
    )


@api_view(["POST"])
def login(request):
    username = (request.data.get("username") or "").strip()
    password = request.data.get("password") or ""

    if not username or not isinstance(password, str) or not password:
        return Response(
            {"detail": "username and password are required"},
            status=status.HTTP_400_BAD_REQUEST,
        )

    user = User.objects.filter(username=username).first()
    if user is None or not check_password(password, user.password_hash):
        return Response({"detail": "Invalid credentials"}, status=status.HTTP_401_UNAUTHORIZED)

    return Response({"token": create_auth_token(user.id)}, status=status.HTTP_200_OK)


@api_view(["GET"])
def products(request):
    rows = Product.objects.all().order_by("id")
    return Response([_serialize_product(p) for p in rows], status=status.HTTP_200_OK)


@api_view(["GET", "POST"])
@permission_classes([IsShopUser])
def cart(request):
    user = request.user

    if request.method == "GET":
        items = (
            CartItem.objects.select_related("product")
            .filter(user_id=user.id)
            .order_by("product_id")
        )
        serialized = []
        total = Decimal("0.00")
        for ci in items:
            line_total = ci.product.price * ci.quantity
            total += line_total
            serialized.append(
                {
                    "product_id": ci.product_id,
                    "name": ci.product.name,
                    "price": str(ci.product.price),
                    "quantity": ci.quantity,
                    "stock": ci.product.stock,
                    "line_total": str(line_total),
                }
            )
        return Response({"items": serialized, "total": str(total)}, status=status.HTTP_200_OK)

    product_id = _parse_positive_int(request.data.get("product_id"))
    quantity = _parse_positive_int(request.data.get("quantity"))
    if product_id is None or quantity is None:
        return Response(
            {"detail": "product_id and quantity must be positive integers"},
            status=status.HTTP_400_BAD_REQUEST,
        )

    product = Product.objects.filter(id=product_id).first()
    if product is None:
        return Response({"detail": "Product not found"}, status=status.HTTP_404_NOT_FOUND)

    try:
        item, _ = CartItem.objects.update_or_create(
            user=user,
            product=product,
            defaults={"quantity": quantity},
        )
    except OperationalError:
        return _db_unavailable()
    return Response(
        {
            "product_id": item.product_id,
            "name": product.name,
            "price": str(product.price),
            "quantity": item.quantity,
        },
        status=status.HTTP_200_OK,
    )


@api_view(["DELETE"])
@permission_classes([IsShopUser])
def cart_item_delete(request, product_id: int):
    try:
        deleted, _ = CartItem.objects.filter(
            user_id=request.user.id, product_id=product_id
        ).delete()
    except OperationalError:
        return _db_unavailable()
    if deleted == 0:
        return Response({"detail": "Item not in cart"}, status=status.HTTP_404_NOT_FOUND)
    return Response({"deleted": True, "product_id": product_id}, status=status.HTTP_200_OK)


@api_view(["GET", "POST"])
@permission_classes([IsShopUser])
def orders(request):
    user = request.user

    if request.method == "GET":
        user_orders = (
            Order.objects.prefetch_related("items__product")
            .filter(user_id=user.id)
            .order_by("-id")
        )
        return Response([_serialize_order(o) for o in user_orders], status=status.HTTP_200_OK)

    order_key = (request.data.get("order_key") or "").strip()
    if not order_key or len(order_key) > 64:
        return Response(
            {"detail": "order_key is required (1-64 chars)"},
            status=status.HTTP_400_BAD_REQUEST,
        )

    try:
        with transaction.atomic():
            existing = (
                Order.objects.prefetch_related("items__product")
                .filter(order_key=order_key)
                .first()
            )
            if existing is not None:
                if existing.user_id != user.id:
                    return Response(
                        {"detail": "order_key already exists"},
                        status=status.HTTP_409_CONFLICT,
                    )
                return Response(_serialize_order(existing), status=status.HTTP_200_OK)

            cart_items = list(
                CartItem.objects.select_for_update()
                .filter(user_id=user.id)
                .order_by("product_id")
            )
            if not cart_items:
                # Why an empty cart can still mean "success": two identical
                # requests (same order_key) arrive at the same time. The second
                # one waits on the cart lock just above. When it gets the lock,
                # the cart is already empty because the first one ordered it.
                # So we look for the order the first one created and return it.
                concurrent_order = (
                    Order.objects.select_for_update()
                    .prefetch_related("items__product")
                    .filter(order_key=order_key)
                    .first()
                )
                if concurrent_order is not None:
                    if concurrent_order.user_id != user.id:
                        return Response(
                            {"detail": "order_key already exists"},
                            status=status.HTTP_409_CONFLICT,
                        )
                    return Response(_serialize_order(concurrent_order), status=status.HTTP_200_OK)
                return Response({"detail": "Cart is empty"}, status=status.HTTP_409_CONFLICT)

            # Lock the product rows (FOR UPDATE) so nobody else can change
            # their stock until we commit. Always lock in the same order (by
            # id): if every request locks in the same order, two requests can
            # never each hold a lock the other is waiting for = no deadlock.
            product_ids = [ci.product_id for ci in cart_items]
            locked_products = {
                p.id: p
                for p in Product.objects.select_for_update()
                .filter(id__in=product_ids)
                .order_by("id")
            }

            total = Decimal("0.00")
            for ci in cart_items:
                product = locked_products[ci.product_id]
                if ci.quantity > product.stock:
                    return Response(
                        {
                            "detail": (
                                f"Insufficient stock for '{product.name}': "
                                f"requested {ci.quantity}, available {product.stock}"
                            )
                        },
                        status=status.HTTP_409_CONFLICT,
                    )
                total += product.price * ci.quantity

            order = Order.objects.create(
                user=user,
                order_key=order_key,
                total=total,
                status="CONFIRMED",
            )

            for ci in cart_items:
                product = locked_products[ci.product_id]
                OrderItem.objects.create(
                    order=order,
                    product=product,
                    quantity=ci.quantity,
                    unit_price=product.price,
                )
                product.stock -= ci.quantity
                product.save(update_fields=["stock"])

            CartItem.objects.filter(user_id=user.id).delete()

            created_order = (
                Order.objects.prefetch_related("items__product")
                .get(id=order.id)
            )
            return Response(_serialize_order(created_order), status=status.HTTP_201_CREATED)

    except OperationalError:
        # Whole transaction was rolled back: nothing was written, retry is safe.
        return _db_unavailable()
    except IntegrityError:
        # Two identical requests both tried to INSERT the same order_key; the
        # UNIQUE constraint stopped the second one. Return the first order.
        existing = (
            Order.objects.prefetch_related("items__product")
            .filter(order_key=order_key)
            .first()
        )
        if existing is not None and existing.user_id == user.id:
            return Response(_serialize_order(existing), status=status.HTTP_200_OK)
        return Response(
            {"detail": "order_key already exists"},
            status=status.HTTP_409_CONFLICT,
        )


@api_view(["GET"])
def admin_report(request):
    all_products = [_serialize_product(p) for p in Product.objects.all().order_by("id")]
    all_orders = (
        Order.objects.select_related("user")
        .prefetch_related("items__product")
        .all()
        .order_by("-id")
    )
    serialized_orders = []
    for o in all_orders:
        data = _serialize_order(o)
        data["username"] = o.user.username
        serialized_orders.append(data)

    return Response(
        {
            "server": settings.SERVER_NAME,
            "products": all_products,
            "orders": serialized_orders,
        },
        status=status.HTTP_200_OK,
    )
