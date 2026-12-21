import os
import sys
import importlib
from sqlalchemy.ext.declarative import declarative_base

sys.path.append(os.path.abspath(os.path.dirname(__file__)))

Base = declarative_base()

# Ordered list of Admin Panel model modules for Industry ERP
model_files = [
    "user_type",
    "models",
    "admin_attachments",
    "admin_outgoing_mail_server",
    "industry_country_master",
    "industry_state_master",
    "industry_city_master",
    "industry",
    "user_role",
    "login_token",
    "otp_verification",
    "mobile_users",
    "mobile_users_industry_rel",
    "product_product",
    "payment_type",
    "subscriptions_status_master",
    "subscriptions",
    "subscriptions_line",
    "subscription_payment",
    "settings",
    "email_template",
    "audit_logs",
    "extra_api",
]

for _model_file in model_files:
    importlib.import_module(f"application.models.{_model_file}")

