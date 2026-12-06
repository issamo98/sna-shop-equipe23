from django.core import signing
from rest_framework.authentication import BaseAuthentication
from rest_framework.exceptions import AuthenticationFailed
from rest_framework.permissions import BasePermission

from shop.models import User

TOKEN_SALT = "snashop-auth-token"
TOKEN_MAX_AGE_SECONDS = 3600


def create_auth_token(user_id: int) -> str:
    """Create a stateless, HMAC-signed token valid for 1 hour."""
    return signing.dumps({"uid": user_id}, salt=TOKEN_SALT)


def decode_auth_token(token: str) -> int:
    """Verify and decode a stateless token, returning the user id."""
    try:
        payload = signing.loads(token, salt=TOKEN_SALT, max_age=TOKEN_MAX_AGE_SECONDS)
    except signing.SignatureExpired as exc:
        raise AuthenticationFailed("Token has expired") from exc
    except signing.BadSignature as exc:
        raise AuthenticationFailed("Invalid authentication token") from exc

    uid = payload.get("uid") if isinstance(payload, dict) else None
    if not isinstance(uid, int):
        raise AuthenticationFailed("Malformed authentication token")
    return uid


class StatelessTokenAuthentication(BaseAuthentication):
    """DRF authentication backend reading 'Authorization: Bearer <token>'."""

    def authenticate(self, request):
        auth_header = request.META.get("HTTP_AUTHORIZATION", "")
        if not auth_header:
            return None

        parts = auth_header.split(" ", 1)
        if len(parts) != 2 or parts[0].lower() != "bearer" or not parts[1].strip():
            raise AuthenticationFailed("Invalid Authorization header format")

        token = parts[1].strip()
        uid = decode_auth_token(token)
        user = User.objects.filter(id=uid).first()
        if user is None:
            raise AuthenticationFailed("User not found")
        return (user, token)

    def authenticate_header(self, request):
        return "Bearer"


class IsShopUser(BasePermission):
    """Allow access only to requests authenticated with a valid Shop user."""

    def has_permission(self, request, view):
        return bool(request.user and getattr(request.user, "id", None))
