"""Independent database initialization script for Nexora ERP Admin API.

Creates SQLAlchemy tables, installs stored procedures, and seeds baseline
master data (user types, roles, subscription statuses, payment type masters,
geo defaults, settings, and an initial Super Admin account).
"""

import glob
import os
import sys

from sqlalchemy import Column, create_engine, inspect, text
from sqlalchemy.schema import CreateColumn

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
if BASE_DIR not in sys.path:
    sys.path.insert(0, BASE_DIR)

from application import Base
from config import db_url, sp_folder_path
from services.hash_service import get_crypt_context
from utils.db_utils import make_safe_url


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


def add_missing_model_columns(conn):
    """Extend existing tables for the copied admin models without changing saved rows."""
    inspector = inspect(conn)
    existing_tables = set(inspector.get_table_names(schema="public"))
    preparer = conn.dialect.identifier_preparer
    for table in Base.metadata.tables.values():
        if table.name not in existing_tables:
            continue
        present = {column["name"] for column in inspector.get_columns(table.name, schema="public")}
        for column in table.columns:
            if column.name in present:
                continue
            addition = Column(column.name, column.type, nullable=True, server_default=column.server_default)
            definition = str(CreateColumn(addition).compile(dialect=conn.dialect))
            table_name = preparer.format_table(table)
            conn.execute(text(f"ALTER TABLE {table_name} ADD COLUMN IF NOT EXISTS {definition}"))
            print(f"Added column: {table.name}.{column.name}")


def migrate_geographic_masters(conn):
    """Keep existing geographic IDs valid for the reference admin forms."""
    inspector = inspect(conn)
    pairs = (
        ("industry_country_master", "country_master", "id, name"),
        ("industry_state_master", "state_master", "id, name, country_id"),
        ("industry_city_master", "city_master", "id, name, state_id"),
    )
    # The earlier migration used two sets of writable tables. Both API generations
    # now read and write the reference tables, including the shared dropdowns.
    for old, new, _ in pairs:
        conn.execute(text(f"DROP TRIGGER IF EXISTS sync_geo_to_reference ON public.{old}"))
        conn.execute(text(f"DROP TRIGGER IF EXISTS advance_legacy_geo_sequence ON public.{new}"))
    conn.execute(text("DROP FUNCTION IF EXISTS public.sync_legacy_geo_master()"))
    conn.execute(text("DROP FUNCTION IF EXISTS public.advance_legacy_geo_sequence()"))

    tables = ("industry", "mobile_users", "settings")
    legacy_fks = {table: [fk for fk in inspector.get_foreign_keys(table, schema="public")
                          if fk["referred_table"] in {old for old, _, _ in pairs}]
                  for table in tables}
    if not any(legacy_fks.values()):
        return

    for old, new, columns in pairs:
        conn.execute(text(
            f"INSERT INTO public.{new} ({columns}) SELECT {columns} FROM public.{old} "
            "ON CONFLICT (id) DO NOTHING"
        ))
        conn.execute(text(
            f"SELECT setval(pg_get_serial_sequence('public.{new}', 'id'), "
            f"COALESCE((SELECT MAX(id) FROM public.{new}), 1), "
            f"EXISTS (SELECT 1 FROM public.{new}))"
        ))

    replacements = {
        "industry_country_master": "country_master",
        "industry_state_master": "state_master",
        "industry_city_master": "city_master",
    }
    quote = conn.dialect.identifier_preparer.quote
    for table_name, constraints in legacy_fks.items():
        for constraint in constraints:
            replacement = replacements.get(constraint["referred_table"])
            if not replacement or not constraint.get("name"):
                continue
            columns = ", ".join(quote(name) for name in constraint["constrained_columns"])
            referred = ", ".join(quote(name) for name in constraint["referred_columns"])
            conn.execute(text(f"ALTER TABLE public.{quote(table_name)} DROP CONSTRAINT {quote(constraint['name'])}"))
            conn.execute(text(
                f"ALTER TABLE public.{quote(table_name)} ADD CONSTRAINT {quote(constraint['name'])} "
                f"FOREIGN KEY ({columns}) REFERENCES public.{quote(replacement)} ({referred})"
            ))
            print(f"Updated geographic reference: {table_name}.{columns}")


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
        SELECT v FROM (VALUES ('Draft'), ('Active'), ('Expired'), ('Cancelled')) AS t(v)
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
        WHERE NOT EXISTS (SELECT 1 FROM payment_type_master WHERE LOWER(TRIM(name)) = LOWER(t.v) OR LOWER(TRIM(code)) = LOWER(t.c));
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
        INSERT INTO user_role (
            name, type_id, industry_id, is_template,
            client_view_roles, client_manage_roles,
            client_view_users, client_manage_users,
            client_view_branches, client_manage_branches,
            client_view_configuration, client_manage_configuration
        )
        SELECT 'Owner', :tid, NULL, FALSE, TRUE, TRUE, TRUE, TRUE, TRUE, TRUE, TRUE, TRUE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'owner' AND industry_id IS NULL);
    """), {"tid": client_type_id})

    conn.execute(text("""
        UPDATE user_role
        SET client_view_roles = TRUE,
            client_manage_roles = TRUE,
            client_view_users = TRUE,
            client_manage_users = TRUE,
            client_view_branches = TRUE,
            client_manage_branches = TRUE,
            client_view_configuration = TRUE,
            client_manage_configuration = TRUE
        WHERE LOWER(TRIM(name)) = 'owner' AND industry_id IS NULL
          AND NOT COALESCE(client_manage_users, FALSE)
          AND NOT COALESCE(client_manage_roles, FALSE);
    """))

    conn.execute(text("""
        INSERT INTO user_role (
            name, type_id, industry_id, is_template,
            client_view_users, client_view_branches, client_view_configuration
        )
        SELECT 'Manager', :tid, NULL, FALSE, TRUE, TRUE, TRUE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'manager' AND industry_id IS NULL);
    """), {"tid": client_type_id})

    conn.execute(text("""
        INSERT INTO user_role (name, type_id, industry_id, is_template)
        SELECT 'User', :tid, NULL, FALSE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'user' AND industry_id IS NULL);
    """), {"tid": client_type_id})

    conn.execute(text("""
        INSERT INTO user_role (name, type_id, industry_id, is_template)
        SELECT 'Supervisor', :tid, NULL, FALSE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'supervisor' AND industry_id IS NULL);
    """), {"tid": client_type_id})

    conn.execute(text("""
        INSERT INTO user_role (name, type_id, industry_id, is_template)
        SELECT 'Quality Inspector', :tid, NULL, FALSE
        WHERE NOT EXISTS (SELECT 1 FROM user_role WHERE LOWER(TRIM(name)) = 'quality inspector' AND industry_id IS NULL);
    """), {"tid": client_type_id})

    # Seed RBAC permission registry & default role permissions (idempotent).
    from services.rbac_service import DEFAULT_ROLE_PERMISSIONS, PERMISSION_REGISTRY

    for key, module, resource, action, description, is_reserved in PERMISSION_REGISTRY:
        conn.execute(text("""
            INSERT INTO permissions (permission_key, module, resource, action, description, is_reserved, is_active, created_at)
            VALUES (:k, :m, :r, :a, :d, :res, :act, now())
            ON CONFLICT (permission_key) DO NOTHING
        """), {
            "k": key, "m": module, "r": resource, "a": action,
            "d": description, "res": is_reserved, "act": not is_reserved,
        })

    # Ensure models registry contains RBAC audit targets.
    for audit_model in ("permissions", "role_permissions", "user_permission_overrides"):
        conn.execute(text("""
            INSERT INTO models (model_name, num_columns, num_rows, table_size_kb)
            SELECT :m, 0, 0, 0.0
            WHERE NOT EXISTS (SELECT 1 FROM models WHERE model_name = :m)
        """), {"m": audit_model})

    # Seed default configurable Manufacturing Job Types (idempotent, system templates).
    from services.manufacturing_service import DEFAULT_JOB_TYPES

    for jt in DEFAULT_JOB_TYPES:
        conn.execute(text("""
            INSERT INTO mfg_job_type (
                industry_id, code, name, description, is_active, is_system,
                material_ownership_policy, requires_customer_inward, requires_bom,
                requires_routing, requires_quality_inspection, assembly_enabled,
                partial_transfer_enabled, finished_goods_enabled,
                delivery_mode, billing_mode, version, created_at, updated_at
            )
            SELECT NULL, :code, :name, :desc, TRUE, TRUE,
                :own, :inward, :bom, :routing, :qi, :asm, :partial, :fg,
                :delivery, :billing, 1, now(), now()
            WHERE NOT EXISTS (
                SELECT 1 FROM mfg_job_type WHERE industry_id IS NULL AND code = :code
            )
        """), {
            "code": jt["code"], "name": jt["name"], "desc": jt["description"],
            "own": jt["material_ownership_policy"], "inward": jt["requires_customer_inward"],
            "bom": jt["requires_bom"], "routing": jt["requires_routing"],
            "qi": jt["requires_quality_inspection"], "asm": jt["assembly_enabled"],
            "partial": jt["partial_transfer_enabled"], "fg": jt["finished_goods_enabled"],
            "delivery": jt["delivery_mode"], "billing": jt["billing_mode"],
        })

    perm_ids = {
        r[0]: r[1]
        for r in conn.execute(text("SELECT permission_key, id FROM permissions")).all()
    }
    for role_name_lower, perm_keys in DEFAULT_ROLE_PERMISSIONS.items():
        role_id = conn.execute(text("""
            SELECT id FROM user_role
            WHERE LOWER(TRIM(name)) = :rn AND industry_id IS NULL
            ORDER BY id ASC LIMIT 1
        """), {"rn": role_name_lower}).scalar()
        if role_id is None:
            continue
        # Only seed newly added permission keys without overwriting explicit denials.
        for pkey in perm_keys:
            pid = perm_ids.get(pkey)
            if pid is None:
                continue
            conn.execute(text("""
                INSERT INTO role_permissions (role_id, permission_id, is_allowed, created_at, updated_at)
                VALUES (:rid, :pid, TRUE, now(), now())
                ON CONFLICT (role_id, permission_id) DO NOTHING
            """), {"rid": role_id, "pid": pid})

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


def init_database(target_url: str | None = None) -> None:
    url = make_safe_url(target_url or db_url)
    engine = create_engine(url)
    with engine.begin() as conn:
        Base.metadata.create_all(bind=conn)
        add_missing_model_columns(conn)
        migrate_geographic_masters(conn)
        seed_master_data(conn)
        with open(os.path.join(BASE_DIR, "data", "seed_accounting_defaults.sql"), encoding="utf-8") as seed:
            conn.exec_driver_sql(seed.read())
        load_stored_procedures(conn)
    print(f"Database initialized successfully: {url}")


if __name__ == "__main__":
    init_database()
