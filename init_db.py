"""Independent database initialization script for Nexora ERP Admin API.

Creates SQLAlchemy tables, installs stored procedures, and seeds baseline
master data (user types, roles, subscription statuses, payment type masters,
geo defaults, settings, and an initial Super Admin account).
"""

import glob
import os
import sys

from sqlalchemy import create_engine, text

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
if BASE_DIR not in sys.path:
    sys.path.insert(0, BASE_DIR)

from application import Base  # noqa: E402
from config import db_url, sp_folder_path  # noqa: E402
from services.hash_service import get_crypt_context  # noqa: E402
from utils.db_utils import make_safe_url  # noqa: E402


def load_stored_procedures(conn):
    sp_dir = os.path.join(BASE_DIR, sp_folder_path)
    sql_files = sorted(glob.glob(os.path.join(sp_dir, "*.sql")))
    raw_conn = conn.connection
    with raw_conn.cursor() as cur:
        cur.execute("SET LOCAL check_function_bodies = off")
        for sql_file in sql_files:
            with open(sql_file, "r", encoding="utf-8") as fh:
                sql_content = fh.read().strip()
            if sql_content:
                cur.execute(sql_content)
                print(f"Loaded stored procedure file: {os.path.basename(sql_file)}")


def seed_master_data(conn):
    # 1. User types
    conn.execute(text("""
        INSERT INTO user_type (name)
        SELECT v FROM (VALUES ('Admin'), ('Client')) AS t(v)
        WHERE NOT EXISTS (SELECT 1 FROM user_type WHERE LOWER(TRIM(name)) = LOWER(t.v));
    """))

    # 2. Subscription statuses
    conn.execute(text("""
        INSERT INTO subscriptions_status_master (name)
        SELECT v FROM (VALUES ('Draft'), ('Active'), ('Live'), ('Expired'), ('Cancelled')) AS t(v)
        WHERE NOT EXISTS (SELECT 1 FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = LOWER(t.v));
    """))

    # 3. Payment type masters
    conn.execute(text("""
        INSERT INTO payment_type_master (name, code)
        SELECT v, c FROM (VALUES
            ('Bank Transfer', 'BANK'),
            ('UPI', 'UPI'),
            ('Card', 'CARD'),
            ('Cash', 'CASH'),
            ('Online Gateway', 'ONLINE')
        ) AS t(v, c)
        WHERE NOT EXISTS (SELECT 1 FROM payment_type_master WHERE LOWER(TRIM(name)) = LOWER(t.v));
    """))

    # 4. Models registry
    for m in [
        "industry", "mobile_users", "user_role", "subscriptions",
        "subscriptions_line", "subscription_payment", "product_product",
        "payment_type", "settings", "email_template", "audit_logs",
    ]:
        conn.execute(
            text("""
                INSERT INTO models (model_name, num_columns, num_rows, table_size_kb)
                SELECT :m, 0, 0, 0.0
                WHERE NOT EXISTS (SELECT 1 FROM models WHERE model_name = :m)
            """),
            {"m": m},
        )

    # 5. Super Admin Role
    admin_type_id = conn.execute(text("SELECT id FROM user_type WHERE LOWER(TRIM(name)) = 'admin' LIMIT 1")).scalar()
    client_type_id = conn.execute(text("SELECT id FROM user_type WHERE LOWER(TRIM(name)) = 'client' LIMIT 1")).scalar()

    conn.execute(text("""
        INSERT INTO user_role (
            name, type_id, industry_id, is_template,
            admin_manage_users, admin_manage_roles, admin_manage_master_data,
            admin_manage_subscription, admin_manage_settings
        )
        SELECT 'Super Admin', :tid, NULL, FALSE, TRUE, TRUE, TRUE, TRUE, TRUE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'super admin' AND industry_id IS NULL);
    """), {"tid": admin_type_id})

    conn.execute(text("""
        INSERT INTO user_role (name, type_id, industry_id, is_template)
        SELECT 'Owner', :tid, NULL, FALSE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'owner' AND industry_id IS NULL);
    """), {"tid": client_type_id})

    # 6. Default Settings row
    conn.execute(text("""
        INSERT INTO settings (name, tagline, reporting_company_name)
        SELECT 'Nexora ERP', 'Enterprise Resource Planning SaaS', 'Nexora ERP Platform'
        WHERE NOT EXISTS (SELECT 1 FROM settings);
    """))

    # 7. Default Super Admin user (admin@industryerp.local / Admin@123)
    admin_role_id = conn.execute(
        text("SELECT id FROM user_role WHERE LOWER(TRIM(name)) = 'super admin' AND industry_id IS NULL LIMIT 1")
    ).scalar()
    hashed_pw = get_crypt_context().hash("Admin@123")
    conn.execute(text("""
        INSERT INTO mobile_users (name, email, password, type_id, user_role_id, is_active, two_factor_authentication)
        SELECT 'Super Admin', 'admin@industryerp.local', :pw, :tid, :rid, TRUE, FALSE
        WHERE NOT EXISTS (SELECT 1 FROM mobile_users WHERE LOWER(TRIM(email)) = 'admin@industryerp.local');
    """), {"pw": hashed_pw, "tid": admin_type_id, "rid": admin_role_id})


def init_database(target_url: str = None):
    url = make_safe_url(target_url or db_url)
    engine = create_engine(url)
    Base.metadata.create_all(bind=engine)
    with engine.begin() as conn:
        load_stored_procedures(conn)
        seed_master_data(conn)
    print(f"Database initialized successfully: {url}")


if __name__ == "__main__":
    init_database()
