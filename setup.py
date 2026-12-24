import os
import subprocess
import sys
import random
import string
import shutil

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
VENV_DIR = os.path.join(BASE_DIR, 'venv')


def get_venv_python_path():
    if os.name == 'nt':
        candidates = [
            os.path.join(VENV_DIR, 'Scripts', 'python.exe'),
            os.path.join(VENV_DIR, 'Scripts', 'python'),
        ]
    else:
        candidates = [
            os.path.join(VENV_DIR, 'bin', 'python3'),
            os.path.join(VENV_DIR, 'bin', 'python'),
        ]

    for candidate in candidates:
        if os.path.exists(candidate):
            return candidate

    return candidates[0]


def is_valid_virtual_env():
    venv_python = get_venv_python_path()
    return os.path.exists(venv_python)


# Step 1: Create a virtual environment if it does not exist
# Do not recreate the folder if it already exists.
def create_virtual_env():
    if not os.path.exists(VENV_DIR):
        print("Creating virtual environment...")
        try:
            subprocess.run([sys.executable, "-m", "venv", VENV_DIR], cwd=BASE_DIR, check=True)
            print("Virtual environment created in the 'venv' folder.")
        except subprocess.CalledProcessError as exc:
            raise RuntimeError(f"Failed to create virtual environment: {exc}") from exc
    else:
        print("Virtual environment already exists.")
        if not is_valid_virtual_env():
            raise FileNotFoundError(
                f"Virtual environment directory exists but the Python interpreter was not found at the expected path: {get_venv_python_path()}"
            )


# Step 2: Install libraries from requirements.txt
def install_requirements():
    print("Installing libraries from requirements.txt...")
    venv_python = get_venv_python_path()
    requirements_path = os.path.join(BASE_DIR, 'requirements.txt')

    if not os.path.exists(venv_python):
        raise FileNotFoundError(f"Virtual environment Python was not found at: {venv_python}")

    try:
        subprocess.run([venv_python, "-m", "pip", "install", "-r", requirements_path], cwd=BASE_DIR, check=True)
        print("Libraries installed.")
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"Failed to install requirements from {requirements_path}: {exc}") from exc

# Step 3: Create config.py with specified code
def generate_encryption_key():
    """Generate a random 32-character string to be used as the encryption key."""
    return ''.join(random.choices(string.ascii_letters + string.digits, k=32))

# Step 3: Create config.py with specified code
def create_config_file():
    config_path = os.path.join(BASE_DIR, "config.py")
    if os.path.exists(config_path):
        print("config.py already exists. No changes made.")
        return
    # Generate an encryption key if it's not already set
    encryption_key = generate_encryption_key()

    config_code = f'''import os
import logging
import time
from datetime import datetime, timezone

#DB Configuration
db_url = "postgresql://dbuser:dbpassword@localhost:5432/dbname"
min_db_connections = 0
max_db_connections = 10
max_db_connections_lifetime = 300
sp_folder_path = 'application/stored_procedures/'

#Unit Test DB Configuration
test_db_url = "postgresql://dbuser:dbpassword@localhost:5432/testdbname"
test_data_entry_file_path = "application/tests/data_entry.sql"

# Project Level Credencials
ProjectConfig={{
    'login_token_expiration_duration' : 30, # in days
    'api_url' : '',
    'admin_web_url' : '',
    'client_web_url' : '',
    'cloudflare_turnstile_timeout' : 30, # in seconds
    'resend_otp_duration': 30, # in seconds
    '2fa_otp_expiration_duration': 15 # in minutes
    }}

#Attachment Storage
STORAGE_TYPE = 's3'  # Default: 'local' (options: 'local', 's3', etc.)
CHECK_FILE_INTIGRITY = False
# List of allowed file types
# Example: ["png", "jpg", "jpeg", "gif", "pdf", "txt", "docx", "xlsx"]
allowed_extensions = []

#local storage specific setting
filestore_path = "Attachments"
filestore_url = ""
#S3-specific settings (only needed if STORAGE_TYPE='s3')
AWS_S3_BUCKET = ""
AWS_REGION = ""
AWS_ACCESS_KEY = ""
AWS_SECRET_KEY = ""

#Doc users for API documentation access
DOC_USERS = {{}}

#Hash rounds to secure passwords
default_hash_rounds = 0

#Redis cache
cache_redis_url = ''
cache_default_timeout = 0
redis_cache_records_limit = 0

#Array of usernames from DOC_USERS that are authorized to access the specified endpoints.
partner_access_doc_users = []

# Cloudflare Turnstie
CLOUDFLARE_TURNSTILE_SECRET_KEY = ''
CLOUDFLARE_TURNSTILE_URL = ''

skip_version_check = False  # Alembic setting, Set to True to skip regular database version checks

# Encryption Key - Automatically generated
encryption_key = "{encryption_key}"

# Add trusted IP addresses if blank it will allow all
# "103.251.16.214","43.242.117.93","157.32.44.160"
allowed_ips = []

GOOGLE_TOKEN_INFO_URL = ""
WEB_CLIENT_ID = ""
MOBILE_CLIENT_ID = ""

# List of allowed origins; keep * to allow all origins
# Example: ["http://example.com", "http://localhost:3000"]
allow_origins = ['*']
allow_credentials = True # Header Access-Control-Allow-Credentials: true
allow_methods = ['*'] # Header Access-Control-Allow-Methods: *
allow_headers = ['*'] # Header Access-Control-Allow-Headers: *



#Mail Configiration
class MailConfig:
    MAIL_SERVER = 'MAIL_SERVER'
    MAIL_PORT = 587
    MAIL_USE_TLS = True
    MAIL_USE_SSL = False
    MAIL_USERNAME = 'your_email'
    MAIL_PASSWORD = 'password'
    MAIL_DEFAULT_SENDER = 'default_sender_email'

TEST_TO_EMAIL = ''

#Two Factor Authentication
TWO_FA_ISSUER_NAME = ""

# Cloakroom Integration (must match cloakroom-api-staging/config.py)
CLOAKROOM_API_URL = os.getenv("CLOAKROOM_API_URL", "https://cloakroom-api.keypress.in")
CLOAKROOM_INTEGRATION_API_KEY = os.getenv("CLOAKROOM_INTEGRATION_API_KEY", "fs-cr-integration-secret-key-change-in-prod")
INTEGRATION_ENCRYPTION_KEY = os.getenv("INTEGRATION_ENCRYPTION_KEY", "fs-cr-AES256-integration-key-32!")
CLOAKROOM_API_TIMEOUT = 10.0

# Log Configuration
# Define the main log folder
logfolderpath = "logs"

# Create the main log folder and subfolders if they don't exist
os.makedirs(os.path.join(logfolderpath, 'DBUpgrade'), exist_ok=True) # Folder will use for Alembic DB Upgrade logs

# Override the converter to use UTC
logging.Formatter.converter = time.gmtime

# Create dated log file names
current_date = datetime.now(timezone.utc).strftime('%Y-%m-%d')
dbupgradelog = os.path.join(logfolderpath, 'DBUpgrade', f'dbupgrade_{{current_date}}.log')

'''
    with open(config_path, "w", encoding="utf-8") as config_file:
        config_file.write(config_code)
    print("config.py created with specified settings.")

# Step 4: Create versions folder if it does not exist
def create_versions_folder():
    versions_path = os.path.join(BASE_DIR, 'versions')
    if not os.path.exists(versions_path):
        os.makedirs(versions_path) # Folder will use for Alembic DB Upgrade versions
        print("versions folder created.")
    else:
        print("versions folder already exists.")

    logs_path = os.path.join(BASE_DIR, "logs")

    if not os.path.exists(logs_path):
        os.makedirs(logs_path) # Folder will use for logs
        print("logs folder created.")
    else:
        print("logs folder already exists.")

    os.makedirs(os.path.join(logs_path, 'Access'), exist_ok=True) # Folder will use for Uvicorn access logs
    os.makedirs(os.path.join(logs_path, 'Error'), exist_ok=True) # Folder will use for Uvicorn error logs
    os.makedirs(os.path.join(logs_path, 'DBUpgrade'), exist_ok=True)

if __name__ == "__main__":
    try:
        create_virtual_env()
        install_requirements()
        create_config_file()
        create_versions_folder()
        print("Setup complete.")
    except Exception as exc:
        print(f"Setup failed: {exc}")
        sys.exit(1)
