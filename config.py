import os
import logging
import time
from datetime import datetime, timezone

# Database Configuration
db_url = os.getenv(
    "DATABASE_URL",
    "postgresql://industry_erp_1:industry_erp_1@127.0.0.1:5432/industry_erp_1",
)
min_db_connections = int(os.getenv("MIN_DB_CONNECTIONS", "0"))
max_db_connections = int(os.getenv("MAX_DB_CONNECTIONS", "10"))
max_db_connections_lifetime = int(os.getenv("MAX_DB_CONNECTIONS_LIFETIME", "300"))
sp_folder_path = "application/stored_procedures/"

# Unit Test DB Configuration
test_db_url = os.getenv(
    "TEST_DATABASE_URL",
    "postgresql://localhost:5432/industry_erp_test",
)
test_data_entry_file_path = "application/tests/data_entry.sql"

# Project Level Configuration
ProjectConfig = {
    "login_token_expiration_duration": int(os.getenv("LOGIN_TOKEN_EXPIRATION_DURATION", "30")),
    "api_url": os.getenv("API_URL", ""),
    "admin_web_url": os.getenv("ADMIN_WEB_URL", ""),
    "client_web_url": os.getenv("CLIENT_WEB_URL", ""),
    "cache_type": os.getenv("CACHE_TYPE", ""),
    "cloudflare_turnstile_timeout": int(os.getenv("CLOUDFLARE_TURNSTILE_TIMEOUT", "30")),
    "resend_otp_duration": int(os.getenv("RESEND_OTP_DURATION", "30")),
    "2fa_otp_expiration_duration": int(os.getenv("TWO_FA_OTP_EXPIRATION_DURATION", "15")),
}

# Attachment Storage
STORAGE_TYPE = os.getenv("STORAGE_TYPE", "local")
CHECK_FILE_INTIGRITY = False
allowed_extensions = []

# Local storage settings
filestore_path = os.getenv("FILESTORE_PATH", "Attachments")
filestore_url = os.getenv("FILESTORE_URL", "/api/attachments/")
R2_ACCOUNT_ID = os.getenv("R2_ACCOUNT_ID", "")
R2_BUCKET = os.getenv("R2_BUCKET", "")
R2_ACCESS_KEY_ID = os.getenv("R2_ACCESS_KEY_ID", "")
R2_SECRET_ACCESS_KEY = os.getenv("R2_SECRET_ACCESS_KEY", "")
R2_ENDPOINT_URL = os.getenv("R2_ENDPOINT_URL", "")

# S3 settings (used when STORAGE_TYPE='s3')
AWS_S3_BUCKET = os.getenv("AWS_S3_BUCKET", "")
AWS_REGION = os.getenv("AWS_REGION", "")
AWS_ACCESS_KEY = os.getenv("AWS_ACCESS_KEY", "")
AWS_SECRET_KEY = os.getenv("AWS_SECRET_KEY", "")

# Reporting currency
REPORTING_CURRENCY_CODE = os.getenv("REPORTING_CURRENCY_CODE", "INR")
REPORTING_CURRENCY_SYMBOL = os.getenv("REPORTING_CURRENCY_SYMBOL", "₹")
REPORTING_CURRENCY_PRECISION = int(os.getenv("REPORTING_CURRENCY_PRECISION", "2"))

GOOGLE_TOKEN_INFO_URL = "https://oauth2.googleapis.com/tokeninfo"
WEB_CLIENT_ID = os.getenv("WEB_CLIENT_ID", "")
MOBILE_CLIENT_ID = os.getenv("MOBILE_CLIENT_ID", "")

# Doc users for API documentation access
DOC_USERS = {
    os.getenv("DOC_ADMIN_USERNAME", "admin"): os.getenv("DOC_ADMIN_PASSWORD", "AdminDocs#2026")
}

# Hash rounds to secure passwords
default_hash_rounds = int(os.getenv("DEFAULT_HASH_ROUNDS", "300000"))

# Redis cache
cache_redis_url = os.getenv("CACHE_REDIS_URL", "redis://localhost:6379/1")
cache_default_timeout = int(os.getenv("CACHE_DEFAULT_TIMEOUT", "15552000"))
redis_cache_records_limit = int(os.getenv("REDIS_CACHE_RECORDS_LIMIT", "1000"))

partner_access_doc_users = []

# Cloudflare Turnstile
CLOUDFLARE_TURNSTILE_SECRET_KEY = os.getenv("CLOUDFLARE_TURNSTILE_SECRET_KEY", "")
CLOUDFLARE_TURNSTILE_URL = os.getenv(
    "CLOUDFLARE_TURNSTILE_URL",
    "https://challenges.cloudflare.com/turnstile/v0/siteverify",
)

skip_version_check = False

# Encryption Key
encryption_key = os.getenv("ENCRYPTION_KEY", "IndErpAesKeyChangeInProd32Chars!")

# Trusted IP addresses (empty allows all)
allowed_ips = []

# CORS
allow_origins = ["*"]
allow_credentials = True
allow_methods = ["*"]
allow_headers = ["*"]


# Mail Configuration
TEST_TO_EMAIL = ""

class MailConfig:
    MAIL_SERVER = os.getenv("MAIL_SERVER", "")
    MAIL_PORT = int(os.getenv("MAIL_PORT", "587"))
    MAIL_USE_TLS = os.getenv("MAIL_USE_TLS", "true").lower() == "true"
    MAIL_USE_SSL = os.getenv("MAIL_USE_SSL", "false").lower() == "true"
    MAIL_USERNAME = os.getenv("MAIL_USERNAME", "")
    MAIL_PASSWORD = os.getenv("MAIL_PASSWORD", "")
    MAIL_DEFAULT_SENDER = os.getenv("MAIL_DEFAULT_SENDER", "")


# Two Factor Authentication
TWO_FA_ISSUER_NAME = os.getenv("TWO_FA_ISSUER_NAME", "Nexora ERP")

# Log Configuration
logfolderpath = "logs"
os.makedirs(os.path.join(logfolderpath, "DBUpgrade"), exist_ok=True)

logging.Formatter.converter = time.gmtime
current_date = datetime.now(timezone.utc).strftime("%Y-%m-%d")
dbupgradelog = os.path.join(logfolderpath, "DBUpgrade", f"dbupgrade_{current_date}.log")
