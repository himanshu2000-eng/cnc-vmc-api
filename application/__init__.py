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
    "account_account",
    "account_type",
    "account_move",
    "account_move_line",
    "account_move_type",
    "account_move_state",
    "account_payment",
    "account_payment_state_master",
    "account_payment_term",
    "account_tax",
    "account_tax_rel",
    "account_tax_type",
    "account_move_payment_rel",
    "account_move_split",
    "account_partial_reconcile",
    "account_full_reconcile",
    "product_tax_rel",
    "account_move_fuel_invoice_type_master",
    "extra_api",
    "fuel_company",
    "fuel_type",
    "fuel_units",
    "country_master",
    "state_master",
    "city_master",
    "industry_branch",
    "product_category",
    "industry_product_stock",
    "res_partner",
    "ledger_types",
    "vat_ledger",
    "vat_statement_state_master",
    "vat_statement",
    "tax_statement_state_master",
    "tax_report_type",
    "tax_statement",
    "cash_flow_statement",
    "sales_register_report",
    "reference_master_tables",
    "shift_templates",
    "rbac",
    "cnc_shopfloor",
    "manufacturing",
]

for _model_file in model_files:
    importlib.import_module(f"application.models.{_model_file}")

