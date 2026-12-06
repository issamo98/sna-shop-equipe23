import os

# SECRET_KEY signs the login tokens. app1 and app2 MUST have the same one, so a
# token made by app1 is accepted by app2. No default on purpose: if it is
# missing, the app refuses to start instead of silently using a weak key.
SECRET_KEY = os.environ["SECRET_KEY"]
DEBUG = os.environ.get("DEBUG", "false").lower() == "true"
ALLOWED_HOSTS = ["*"]

# "app1" or "app2". Sent back in the X-Served-By header on every response.
SERVER_NAME = os.environ.get("SERVER_NAME", "app")

INSTALLED_APPS = [
    "rest_framework",
    "shop",
]

MIDDLEWARE = [
    "django.middleware.common.CommonMiddleware",
    "shop.middleware.ServedByMiddleware",
]

ROOT_URLCONF = "config.urls"
WSGI_APPLICATION = "config.wsgi.application"

# The tables are created by db/schema.sql, not by Django. So: no migrations
# for "shop", and no admin / auth / sessions apps (they would need their own tables).
MIGRATION_MODULES = {
    "shop": None,
}

DATABASES = {
    "default": {
        "ENGINE": "django.db.backends.mysql",
        "NAME": os.environ.get("DB_NAME", "shop"),
        "USER": os.environ.get("DB_USER", "shop_app"),
        "PASSWORD": os.environ.get("DB_PASSWORD", ""),
        "HOST": os.environ.get("DB_HOST", "db1"),
        "PORT": os.environ.get("DB_PORT", "3306"),
        # 0 = open a NEW database connection for every request and close it
        # after. So when HAProxy switches DB traffic from db1 to db2 (failover),
        # the very next request already uses the new server. No stale pooled
        # connection pointing at a dead db1.
        "CONN_MAX_AGE": 0,
        "OPTIONS": {
            # Give up after 2 s if the DB does not answer, so /health
            # returns 503 quickly instead of hanging.
            "connect_timeout": 2,
            "charset": "utf8mb4",
            "init_command": "SET sql_mode='STRICT_TRANS_TABLES'",
        },
    }
}

REST_FRAMEWORK = {
    "DEFAULT_AUTHENTICATION_CLASSES": [
        "shop.auth.StatelessTokenAuthentication",
    ],
    "DEFAULT_PERMISSION_CLASSES": [],
    "UNAUTHENTICATED_USER": None,
    "DEFAULT_RENDERER_CLASSES": [
        "rest_framework.renderers.JSONRenderer",
    ],
}

LANGUAGE_CODE = "en-us"
TIME_ZONE = "UTC"
USE_I18N = False
USE_TZ = True
APPEND_SLASH = False
