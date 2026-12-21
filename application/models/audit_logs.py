import json
from typing import Optional
from fastapi import APIRouter, Depends, Query, Request
from sqlalchemy import BigInteger, Column, DateTime, ForeignKey, Index, Integer, String, text
from sqlalchemy.dialects.postgresql import JSONB

from application import Base
from application.models.mobile_users import get_auth_dictionary, login_required
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.redis_cache_managment import (
    CACHE_RECORDS_LIMIT,
    build_audit_logs_cache_key,
    get_cached_audit_logs,
    set_cached_audit_logs,
)

router = APIRouter()


class AuditLog(Base):
    """Immutable audit log entry capturing create/update/delete changes per screen and Industry."""

    __tablename__ = "audit_logs"
    __table_args__ = (
        Index("idx_audit_logs_model_record", "model_id", "record_id", "created_at"),
        Index("idx_audit_logs_parent_model_record", "parent_model_id", "parent_record_id", "created_at"),
        Index("idx_audit_logs_panel_ind", "panel_type", "industry_id", "created_at"),
        Index("idx_audit_logs_panel_ind_model", "panel_type", "industry_id", "model_id", "created_at"),
        Index("idx_audit_logs_created_at", "created_at"),
    )

    id = Column(BigInteger, primary_key=True, autoincrement=True)
    model_id = Column(Integer, ForeignKey("models.id"), nullable=True)
    record_id = Column(BigInteger, nullable=False, server_default=text("0"))
    record_label = Column(String(255), nullable=True)
    parent_model_id = Column(Integer, ForeignKey("models.id"), nullable=True)
    parent_record_id = Column(BigInteger, nullable=True)
    action = Column(String(20), nullable=False)
    panel_type = Column(String(20), nullable=False)
    industry_id = Column(Integer, nullable=True)
    actor_user_id = Column(Integer, nullable=True)
    actor_name = Column(String(255), nullable=True)
    actor_email = Column(String(255), nullable=True)
    changed_fields = Column(JSONB, nullable=False, server_default=text("'{}'::jsonb"))
    ip_address = Column(String(64), nullable=True)
    created_at = Column(DateTime(timezone=True), nullable=False, server_default=text("now()"))


_ENTITY_FRIENDLY_NAMES: dict[str, str] = {
    "subscriptions": "Subscription",
    "subscriptions_line": "Subscription Line",
    "industry": "Industry",
    "mobile_users": "User",
    "mobile_users_industry_rel": "User Station Access",
    "user_role": "Role",
    "account_move": "Invoice / Entry",
    "account_move_line": "Line Item",
    "account_move_split": "Split Invoice",
    "account_payment": "Payment",
    "account_account": "Account",
    "account_tax": "Tax",
    "account_payment_term": "Payment Term",
    "fuel_company": "Fuel Company",
    "fuel_company_machine": "Machine Model",
    "fuel_machine_type": "Machine Type",
    "fuel_tank": "Tank",
    "industry_tank": "Station Tank",
    "industry_machine_point": "Machine Point",
    "machine_nozzle": "Nozzle",
    "daily_operation": "Daily Operation",
    "fuel_shift": "Shift",
    "filler_shift_rel": "Shift Filler",
    "fuel_shift_type": "Shift Type",
    "fuel_shift_nozzle_reading": "Nozzle Reading",
    "fuel_shift_transaction": "Shift Transaction",
    "fuel_shift_handover": "Cash Handover",
    "fuel_shift_product_sale": "Product Sale",
    "fuelstation_daily_price": "Daily Price",
    "fuelstation_dip_measurement": "Dip Reading",
    "industry_tank_density": "Tank Density",
    "incoming_truck": "Incoming Truck",
    "product_product": "Product",
    "fuelstation_product": "Station Product",
    "fuel_type": "Fuel Type",
    "industry_product_stock": "Stock Move",
    "fuel_browser": "Browser",
    "fuel_browser_loading": "Load Browser",
    "fuel_browser_sale": "Browser Sale",
    "fuel_browser_sales": "Browser Sale",
    "fuel_browser_vehicle": "Browser Vehicle",
    "customer_vehicle": "Vehicle",
    "fuelstation_layout": "Station Layout",
    "fuelstation_layout_boxes": "Layout Item",
    "payment_type": "Payment Method",
    "settings": "Settings",
    "email_template": "Email Template",
    "vat_statement": "VAT Statement",
    "tax_statement": "GST Statement",
}

_STATUS_TABLE_BY_ENTITY: dict[str, str] = {
    "subscriptions": "subscriptions_status_master",
    "account_move": "account_move_state",
    "account_payment": "account_payment_state_master",
    "daily_operation": "daily_operation_state_master",
    "fuel_shift": "fuel_shift_state_master",
    "fuel_shift_nozzle": "fuel_shift_nozzle_state_master",
    "fuel_browser": "fuel_browser_state_master",
    "legal_document": "legal_document_state_master",
    "vat_statement": "vat_statement_state_master",
    "tax_statement": "tax_statement_state_master",
    "mobile_users": "fuelstation_state_master",
    "industry": "fuelstation_state_master",
}

# Field name -> (table_name, label_column) for resolving FK integer values in diffs
_FK_FIELD_TARGETS: dict[str, tuple[str, str]] = {
    "product_id": ("product_product", "name"),
    "industry_id": ("industry", "name"),
    "mobile_user_id": ("mobile_users", "name"),
    "mobile_users_id": ("mobile_users", "name"),
    "user_id": ("mobile_users", "name"),
    "filler_id": ("mobile_users", "name"),
    "driver_id": ("mobile_users", "name"),
    "owner_id": ("mobile_users", "name"),
    "customer_id": ("mobile_users", "name"),
    "vendor_id": ("mobile_users", "name"),
    "partner_id": ("mobile_users", "name"),
    "vat_payment_partner_id": ("mobile_users", "name"),
    "user_role_id": ("user_role", "name"),
    "role_id": ("user_role", "name"),
    "tax_id": ("account_tax", "name"),
    "account_tax_id": ("account_tax", "name"),
    "tax_line_id": ("account_tax", "name"),
    "account_id": ("account_account", "name"),
    "debit_account_id": ("account_account", "name"),
    "credit_account_id": ("account_account", "name"),
    "payment_account_id": ("account_account", "name"),
    "account_payable_id": ("account_account", "name"),
    "account_receivable_id": ("account_account", "name"),
    "default_account_payable_id": ("account_account", "name"),
    "default_account_receivable_id": ("account_account", "name"),
    "default_account_tax_paid_id": ("account_account", "name"),
    "default_account_tax_received_id": ("account_account", "name"),
    "default_cogs_account_id": ("account_account", "name"),
    "default_inventory_account_id": ("account_account", "name"),
    "default_payment_account_id": ("account_account", "name"),
    "default_purchase_account_id": ("account_account", "name"),
    "default_sales_account_id": ("account_account", "name"),
    "income_account_id": ("account_account", "name"),
    "expense_account_id": ("account_account", "name"),
    "inventory_account_id": ("account_account", "name"),
    "parent_id": ("account_account", "name"),
    "account_type_id": ("account_type", "name"),
    "payment_type_id": ("payment_type", "name"),
    "payment_method_id": ("payment_type", "name"),
    "payment_term_id": ("account_payment_term", "name"),
    "payment_id": ("account_payment", "name"),
    "account_payment_id": ("account_payment", "name"),
    "fuel_company_id": ("fuel_company", "name"),
    "company_id": ("fuel_company", "name"),
    "company_machine_id": ("fuel_company_machine", "name"),
    "machine_type_id": ("fuel_machine_type", "name"),
    "fuel_type_id": ("fuel_type", "name"),
    "fuel_shift_id": ("fuel_shift", "name"),
    "shift_id": ("fuel_shift", "name"),
    "shift_type_id": ("fuel_shift_type", "name"),
    "fuel_shift_type_id": ("fuel_shift_type", "name"),
    "fuel_tank_id": ("fuel_tank", "name"),
    "fuel_company_tank_id": ("fuel_tank", "name"),
    "industry_tank_id": ("industry_tank", "name"),
    "tank_id": ("industry_tank", "name"),
    "nozzle_id": ("machine_nozzle", "name"),
    "machine_nozzle_id": ("machine_nozzle", "name"),
    "machine_id": ("industry_machine_point", "name"),
    "machine_point_id": ("industry_machine_point", "name"),
    "industry_machine_point_id": ("industry_machine_point", "name"),
    "fs_machine_point_id": ("industry_machine_point", "name"),
    "country_id": ("fuelstation_country_master", "name"),
    "city_id": ("fuelstation_city_master", "name"),
    "subscription_id": ("subscriptions", "name"),
    "subscriptions_id": ("subscriptions", "name"),
    "move_id": ("account_move", "name"),
    "account_move_id": ("account_move", "name"),
    "bill_id": ("account_move", "name"),
    "invoice_id": ("account_move", "name"),
    "reversed_entry_id": ("account_move", "name"),
    "original_move_id": ("account_move", "name"),
    "account_move_line_id": ("account_move_line", "name"),
    "move_line_id": ("account_move_line", "name"),
    "credit_move_line_id": ("account_move_line", "name"),
    "debit_move_line_id": ("account_move_line", "name"),
    "fuel_invoice_type_id": ("account_move_fuel_invoice_type_master", "name"),
    "daily_operation_id": ("daily_operation", "name"),
    "operation_id": ("daily_operation", "name"),
    "next_operation_id": ("daily_operation", "name"),
    "browser_id": ("fuel_browser", "name"),
    "fuel_browser_id": ("fuel_browser", "name"),
    "browser_day_id": ("fuel_browser_day", "date"),
    "vehicle_id": ("customer_vehicle", "number"),
    "customer_vehicle_id": ("customer_vehicle", "number"),
    "browser_vehicle_id": ("fuel_browser_vehicle", "name"),
    "fuel_browser_vehicle_id": ("fuel_browser_vehicle", "name"),
    "profile_id": ("attachments", "filename"),
    "attachment_id": ("attachments", "filename"),
    "image_id": ("attachments", "filename"),
    "logo_id": ("attachments", "filename"),
    "denomination_id": ("denomination_master", "name"),
    "ledger_type_id": ("ledger_types", "name"),
    "statement_id": ("vat_statement", "name"),
    "transaction_type_id": ("industry_product_stock_transaction_type_master", "name"),
    "full_reconcile_id": ("account_full_reconcile", "name"),
    "model_id": ("models", "model_name"),
    "parent_model_id": ("models", "model_name"),
    "res_model_id": ("models", "model_name"),
}

_FK_LABEL_EXPRS: dict[tuple[str, str], str] = {
    ("account_account", "name"): (
        "CASE WHEN NULLIF(TRIM(COALESCE(code, '')), '') IS NOT NULL "
        "THEN TRIM(code) || ' - ' || COALESCE(NULLIF(TRIM(name), ''), TRIM(code)) "
        "ELSE name END"
    ),
    ("customer_vehicle", "number"): "COALESCE(NULLIF(TRIM(number), ''), name)",
    ("fuel_browser_vehicle", "name"): (
        "CASE WHEN NULLIF(TRIM(COALESCE(vehicle_number, '')), '') IS NOT NULL "
        "THEN name || ' (' || TRIM(vehicle_number) || ')' ELSE name END"
    ),
    ("fuel_browser_day", "date"): "TO_CHAR(date, 'DD-MM-YYYY')",
    ("attachments", "filename"): "COALESCE(NULLIF(TRIM(filename), ''), 'Image')",
}


def _resolve_fk_target(entity: str, field: str) -> Optional[tuple[str, str]]:
    """Resolve the lookup (table, label_column) for a foreign-key or status column."""
    if field in ("status_id", "state_id"):
        st_tbl = _STATUS_TABLE_BY_ENTITY.get(entity)
        return (st_tbl, "name") if st_tbl else None
    if field == "type_id":
        type_map = {
            "account_move": "account_move_type",
            "mobile_users": "user_type",
            "fuel_shift": "fuel_shift_type",
            "account_tax": "account_tax_type",
            "fuelstation_layout_boxes": "fuelstation_layout_boxes_type_master",
            "fuelstation_nonrevenue": "fuel_shift_transaction_type_master",
            "fuel_shift_transaction": "fuel_shift_transaction_type_master",
            "fuel_shift_product_sale": "fuel_shift_transaction_type_master",
        }
        tbl = type_map.get(entity)
        return (tbl, "name") if tbl else None
    if field == "fuel_tank_id" and entity not in ("dip_measurement", "fuel_tank"):
        return ("industry_tank", "name")
    if field == "partner_id" and entity == "res_partner":
        return ("res_partner", "name")
    return _FK_FIELD_TARGETS.get(field)


def _format_entity_name(entity_type: str) -> str:
    key = (entity_type or "").strip().lower()
    if key in _ENTITY_FRIENDLY_NAMES:
        return _ENTITY_FRIENDLY_NAMES[key]
    return " ".join(part.capitalize() for part in key.split("_") if part)


def _format_field_label(field_name: str) -> str:
    if field_name in ("status_id", "status"):
        return "Status"
    if field_name == "state_id":
        return "State"
    cleaned = field_name[:-3] if field_name.endswith("_id") else field_name
    return " ".join(part.capitalize() for part in cleaned.split("_") if part)


def _to_int(val) -> Optional[int]:
    if val is None or isinstance(val, bool):
        return None
    try:
        return int(val)
    except Exception:
        return None


def _format_audit_value(val, id_lookup: Optional[dict[int, str]] = None, field_name: str = "") -> str:
    if val is None:
        return "empty"
    if isinstance(val, bool):
        return "Enabled" if val else "Disabled"
    int_val = _to_int(val)
    if id_lookup is not None and int_val is not None:
        if int_val in id_lookup:
            return id_lookup[int_val]
        return "Removed"
    if field_name.endswith("_id") and int_val is not None:
        return "Removed" if id_lookup is not None else "Updated"
    if isinstance(val, (dict, list)):
        return json.dumps(val, ensure_ascii=False)
    return str(val)


async def _load_reference_lookups(rows: list[dict]) -> tuple[dict[tuple[str, str], dict[int, str]], dict[str, dict[int, dict]]]:
    """
    Batch-load human-readable names for:
    1) all status_id/state_id and FK *_id fields in changed_fields
    2) missing record labels (e.g. subscriptions_line -> product name) & navigation metadata
    """
    ids_by_target: dict[tuple[str, str], set[int]] = {}
    nav_ids: dict[str, set[int]] = {
        "mobile_users": set(),
        "account_move": set(),
        "account_payment": set(),
        "fuel_shift": set(),
        "subscriptions_line": set(),
        "account_move_line": set(),
        "industry_product_stock": set(),
        "fuel_browser": set(),
        "fuel_browser_vehicle": set(),
        "mobile_users_industry_rel": set(),
        "customer_vehicle": set(),
        "fuel_company_machine": set(),
        "dip_measurement": set(),
        "fuelstation_daily_price": set(),
        "fuelstation_dip_measurement": set(),
        "industry_tank_density": set(),
        "fuelstation_nozzle_reading": set(),
        "incoming_truck": set(),
        "fuelstation_nonrevenue": set(),
    }

    for r in rows:
        entity = str(r.get("entity_type") or "").strip().lower()
        rec_id = _to_int(r.get("record_id"))
        if entity in nav_ids and rec_id and rec_id > 0:
            nav_ids[entity].add(rec_id)
        parent_entity = str(r.get("parent_entity_type") or "").strip().lower()
        parent_rec_id = _to_int(r.get("parent_record_id"))
        if parent_entity in nav_ids and parent_rec_id and parent_rec_id > 0:
            nav_ids[parent_entity].add(parent_rec_id)

        raw_changes = r.get("changed_fields") or {}
        if isinstance(raw_changes, str):
            try:
                raw_changes = json.loads(raw_changes)
            except Exception:
                raw_changes = {}
        if not isinstance(raw_changes, dict):
            continue

        for field, diff in raw_changes.items():
            if not isinstance(diff, dict):
                continue
            target = _resolve_fk_target(entity, field)

            if not target:
                continue

            for bound_key in ("old", "new"):
                int_val = _to_int(diff.get(bound_key))
                if int_val is not None and int_val > 0:
                    ids_by_target.setdefault(target, set()).add(int_val)

    fk_lookups: dict[tuple[str, str], dict[int, str]] = {}
    for (tbl, col), id_set in ids_by_target.items():
        if not id_set:
            continue
        fk_lookups[(tbl, col)] = {}
        try:
            label_expr = _FK_LABEL_EXPRS.get((tbl, col), col)
            res = await DatabaseHandler.execute_query(
                f"SELECT id, {label_expr} AS label FROM public.{tbl} WHERE id = ANY($1::INT[])",
                params=[list(id_set)],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                fk_lookups[(tbl, col)] = {
                    int(item["id"]): str(item["label"])
                    for item in res["data"]
                    if item.get("id") is not None and item.get("label")
                }
        except Exception:
            pass

    meta_lookups: dict[str, dict[int, dict]] = {}

    if nav_ids["mobile_users"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT id, name,
                       COALESCE(is_fuel_customer, FALSE) AS is_customer,
                       COALESCE(is_fuel_vendor, FALSE) AS is_vendor
                FROM public.mobile_users
                WHERE id = ANY($1::INT[])
                """,
                params=[list(nav_ids["mobile_users"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["mobile_users"] = {
                    int(x["id"]): {
                        "label": x.get("name"),
                        "subtype": "customer" if x.get("is_customer") else ("vendor" if x.get("is_vendor") else "user"),
                    }
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["account_move"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT m.id, m.name,
                       LOWER(TRIM(COALESCE(amt.code, ''))) AS type_code,
                       LOWER(TRIM(COALESCE(amt.name, ''))) AS type_name
                FROM public.account_move m
                LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
                WHERE m.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["account_move"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["account_move"] = {}
                for x in res["data"]:
                    token = f"{x.get('type_code') or ''} {x.get('type_name') or ''}".strip()
                    if any(k in token for k in ("bill", "vendor", "in_invoice", "in_bill", "in_refund")):
                        sub = "bill"
                    elif any(k in token for k in ("entry", "journal")):
                        sub = "entry"
                    else:
                        sub = "invoice"
                    meta_lookups["account_move"][int(x["id"])] = {"label": x.get("name"), "subtype": sub}
        except Exception:
            pass

    if nav_ids["account_payment"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT p.id, p.name, COALESCE(p.is_out, FALSE) AS is_out,
                       p.mobile_user_id, COALESCE(mu.is_fuel_vendor, FALSE) AS is_vendor
                FROM public.account_payment p
                LEFT JOIN public.mobile_users mu ON mu.id = p.mobile_user_id
                WHERE p.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["account_payment"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["account_payment"] = {}
                for x in res["data"]:
                    sub = "transfer" if x.get("mobile_user_id") is None else ("vendor" if (x.get("is_out") or x.get("is_vendor")) else "customer")
                    meta_lookups["account_payment"][int(x["id"])] = {"label": x.get("name"), "subtype": sub}
        except Exception:
            pass

    if nav_ids["fuel_shift"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT fs.id, fst.name AS name, fs.daily_operation_id
                FROM public.fuel_shift fs
                LEFT JOIN public.fuel_shift_type fst ON fst.id = fs.shift_type_id
                WHERE fs.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["fuel_shift"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["fuel_shift"] = {
                    int(x["id"]): {"label": x.get("name"), "daily_operation_id": x.get("daily_operation_id")}
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["subscriptions_line"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT sl.id, pp.name AS product_name
                FROM public.subscriptions_line sl
                LEFT JOIN public.product_product pp ON pp.id = sl.product_id
                WHERE sl.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["subscriptions_line"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["subscriptions_line"] = {
                    int(x["id"]): {"label": x.get("product_name")}
                    for x in res["data"]
                    if x.get("product_name")
                }
        except Exception:
            pass

    if nav_ids["account_move_line"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT ml.id, COALESCE(pp.name, aa.name) AS line_label
                FROM public.account_move_line ml
                LEFT JOIN public.product_product pp ON pp.id = ml.product_id
                LEFT JOIN public.account_account aa ON aa.id = ml.account_id
                WHERE ml.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["account_move_line"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["account_move_line"] = {
                    int(x["id"]): {"label": x.get("line_label")}
                    for x in res["data"]
                    if x.get("line_label")
                }
        except Exception:
            pass

    if nav_ids["industry_product_stock"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT st.id, st.product_id, pp.name AS product_name
                FROM public.industry_product_stock st
                LEFT JOIN public.product_product pp ON pp.id = st.product_id
                WHERE st.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["industry_product_stock"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["industry_product_stock"] = {
                    int(x["id"]): {"label": x.get("product_name"), "product_id": x.get("product_id")}
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["fuel_browser"]:
        try:
            res = await DatabaseHandler.execute_query(
                "SELECT id, name FROM public.fuel_browser WHERE id = ANY($1::INT[])",
                params=[list(nav_ids["fuel_browser"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["fuel_browser"] = {
                    int(x["id"]): {
                        "label": x.get("name"),
                        "browser_id": int(x["id"]),
                        "browser_title": x.get("name"),
                    }
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["fuel_browser_vehicle"]:
        try:
            res = await DatabaseHandler.execute_query(
                "SELECT id, name, vehicle_number, capacity FROM public.fuel_browser_vehicle WHERE id = ANY($1::INT[])",
                params=[list(nav_ids["fuel_browser_vehicle"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["fuel_browser_vehicle"] = {
                    int(x["id"]): {
                        "label": x.get("name"),
                        "vehicle_id": int(x["id"]),
                        "vehicle_name": x.get("name"),
                        "vehicle_number": x.get("vehicle_number"),
                        "vehicle_capacity": x.get("capacity"),
                    }
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["mobile_users_industry_rel"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT rel.id, rel.mobile_user_id,
                       COALESCE(mu.is_fuel_customer, FALSE) AS is_customer,
                       COALESCE(mu.is_fuel_vendor, FALSE) AS is_vendor
                FROM public.mobile_users_industry_rel rel
                JOIN public.mobile_users mu ON mu.id = rel.mobile_user_id
                WHERE rel.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["mobile_users_industry_rel"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["mobile_users_industry_rel"] = {
                    int(x["id"]): {
                        "mobile_user_id": x.get("mobile_user_id"),
                        "subtype": "customer" if x.get("is_customer") else ("vendor" if x.get("is_vendor") else "user"),
                    }
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["customer_vehicle"]:
        try:
            res = await DatabaseHandler.execute_query(
                "SELECT id, customer_id, number FROM public.customer_vehicle WHERE id = ANY($1::INT[])",
                params=[list(nav_ids["customer_vehicle"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["customer_vehicle"] = {
                    int(x["id"]): {
                        "label": x.get("number"),
                        "customer_id": x.get("customer_id"),
                        "subtype": "customer",
                    }
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["fuel_company_machine"]:
        try:
            res = await DatabaseHandler.execute_query(
                "SELECT id, fuel_company_id FROM public.fuel_company_machine WHERE id = ANY($1::INT[])",
                params=[list(nav_ids["fuel_company_machine"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["fuel_company_machine"] = {
                    int(x["id"]): {"fuel_company_id": x.get("fuel_company_id")}
                    for x in res["data"]
                }
        except Exception:
            pass

    if nav_ids["dip_measurement"]:
        try:
            res = await DatabaseHandler.execute_query(
                "SELECT id, fuel_tank_id FROM public.dip_measurement WHERE id = ANY($1::INT[])",
                params=[list(nav_ids["dip_measurement"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["dip_measurement"] = {
                    int(x["id"]): {"fuel_tank_id": x.get("fuel_tank_id")}
                    for x in res["data"]
                }
        except Exception:
            pass

    for op_tbl in (
        "fuelstation_daily_price",
        "fuelstation_dip_measurement",
        "industry_tank_density",
        "fuelstation_nozzle_reading",
        "incoming_truck",
    ):
        if nav_ids[op_tbl]:
            try:
                res = await DatabaseHandler.execute_query(
                    f"SELECT id, operation_id FROM public.{op_tbl} WHERE id = ANY($1::INT[])",
                    params=[list(nav_ids[op_tbl])],
                    result="all",
                )
                if res.get("status") and isinstance(res.get("data"), list):
                    meta_lookups[op_tbl] = {
                        int(x["id"]): {"daily_operation_id": x.get("operation_id")}
                        for x in res["data"]
                    }
            except Exception:
                pass

    if nav_ids["fuelstation_nonrevenue"]:
        try:
            res = await DatabaseHandler.execute_query(
                """
                SELECT fn.id, fn.shift_id, fs.daily_operation_id
                FROM public.fuelstation_nonrevenue fn
                LEFT JOIN public.fuel_shift fs ON fs.id = fn.shift_id
                WHERE fn.id = ANY($1::INT[])
                """,
                params=[list(nav_ids["fuelstation_nonrevenue"])],
                result="all",
            )
            if res.get("status") and isinstance(res.get("data"), list):
                meta_lookups["fuelstation_nonrevenue"] = {
                    int(x["id"]): {
                        "shift_id": x.get("shift_id"),
                        "daily_operation_id": x.get("daily_operation_id"),
                    }
                    for x in res["data"]
                }
        except Exception:
            pass

    return fk_lookups, meta_lookups


def _build_full_summary(
    actor_display: str,
    action: str,
    entity_type: str,
    target_name: str,
    changes_list: list[dict],
) -> str:
    """Build a concise one-line summary sentence (field-level diffs render in the tags below)."""
    entity_label = _format_entity_name(entity_type)
    subject = f"{entity_label} {target_name}".strip() if target_name else entity_label

    if action == "CREATE":
        return f"{actor_display} created {subject}."
    if action == "DELETE":
        return f"{actor_display} deleted {subject}."

    if not changes_list:
        return f"{actor_display} updated {subject}."

    if len(changes_list) == 1:
        c = changes_list[0]
        fld = c["field"]
        if fld in ("status_id", "state_id", "status", "state"):
            return f"{actor_display} changed {subject} state."
        if fld == "enable_chat":
            verb = "enabled" if c["new"] is True else "disabled"
            return f"{actor_display} {verb} chat on {subject}."
        if fld == "is_chat_active":
            verb = "activated" if c["new"] is True else "deactivated"
            return f"{actor_display} {verb} chat access for {subject}."
        if fld == "is_active":
            verb = "activated" if c["new"] is True else "deactivated"
            return f"{actor_display} {verb} {subject}."
        return f"{actor_display} updated {subject} {c['label']}."

    return f"{actor_display} updated {subject} ({len(changes_list)} fields)."


def _enrich_audit_records(
    rows: list[dict],
    fk_lookups: Optional[dict[tuple[str, str], dict[int, str]]] = None,
    meta_lookups: Optional[dict[str, dict[int, dict]]] = None,
    viewer_panel: str = "admin",
) -> list[dict]:
    enriched = []
    fk_map = fk_lookups or {}
    meta_map = meta_lookups or {}

    for row in rows or []:
        if not isinstance(row, dict):
            continue
        entity_type = str(row.get("entity_type") or "").strip().lower()
        rec_id = _to_int(row.get("record_id")) or 0
        own_meta = dict((meta_map.get(entity_type) or {}).get(rec_id, {}) or {})
        parent_entity = str(row.get("parent_entity_type") or "").strip().lower()
        parent_rec_id = _to_int(row.get("parent_record_id")) or 0
        parent_meta = (
            (meta_map.get(parent_entity) or {}).get(parent_rec_id, {}) or {}
            if (parent_entity and parent_rec_id > 0)
            else {}
        )
        rec_meta = {**{k: v for k, v in parent_meta.items() if k != "label"}, **own_meta}

        raw_changes = row.get("changed_fields") or {}
        if isinstance(raw_changes, str):
            try:
                raw_changes = json.loads(raw_changes)
            except Exception:
                raw_changes = {}

        action = str(row.get("action") or "UPDATE").upper()
        changes_list = []
        if action == "UPDATE" and isinstance(raw_changes, dict):
            for field, diff in raw_changes.items():
                old_val = diff.get("old") if isinstance(diff, dict) else None
                new_val = diff.get("new") if isinstance(diff, dict) else None

                target = _resolve_fk_target(entity_type, field)
                field_lookup: Optional[dict[int, str]] = (
                    fk_map.get(target, {}) if target is not None else None
                )

                changes_list.append(
                    {
                        "field": field,
                        "label": _format_field_label(field),
                        "old": old_val,
                        "new": new_val,
                        "old_display": _format_audit_value(old_val, field_lookup, field),
                        "new_display": _format_audit_value(new_val, field_lookup, field),
                    }
                )

        # Clean target name (never show raw #id)
        raw_label = str(row.get("record_label") or "").strip()
        if raw_label.startswith("#") and raw_label[1:].isdigit():
            raw_label = ""
        resolved_label = (
            raw_label
            or str(rec_meta.get("label") or "").strip()
        )
        # Fallback for historical subscription line / move line logs from changed_fields
        if not resolved_label and entity_type in ("subscriptions_line", "account_move_line"):
            prod_map = fk_map.get(("product_product", "name"), {})
            prod_diff = raw_changes.get("product_id") if isinstance(raw_changes, dict) else None
            if isinstance(prod_diff, dict):
                p_int = _to_int(prod_diff.get("new")) or _to_int(prod_diff.get("old"))
                if p_int and p_int in prod_map:
                    resolved_label = prod_map[p_int]

        actor_base = str(row.get("actor_name") or "System").strip() or "System"
        log_panel = str(row.get("panel_type") or "").strip().lower()
        if viewer_panel == "client" and log_panel == "admin":
            actor_display = f"{actor_base} (System admin)"
        else:
            actor_display = actor_base

        summary = _build_full_summary(actor_display, action, entity_type, resolved_label, changes_list)

        item = dict(row)
        item["record_label"] = resolved_label or None
        item["actor_display"] = actor_display
        item["entity_label"] = _format_entity_name(entity_type)
        item["summary"] = summary
        item["changes"] = changes_list
        if rec_meta:
            item["record_meta"] = rec_meta
        enriched.append(item)
    return enriched


@router.get(
    "/audit-logs/list",
    tags=["Audit Logs"],
    summary="Get Screen or Record Audit Trail Logs (Read-Only)",
    description="Returns immutable, full, transparent, fuel-station-scoped audit trail history.",
)
@log_api_activity("AuditLogs", "GetAuditLogsList")
@login_required
async def get_audit_logs_list(
    request: Request,
    entity_types: Optional[str] = Query(default=None, description="Comma-separated table/entity names"),
    record_id: Optional[int] = Query(default=None, description="Optional specific record ID"),
    parent_entity_type: Optional[str] = Query(default=None, description="Optional parent entity name"),
    parent_record_id: Optional[int] = Query(default=None, description="Optional parent record ID"),
    shift_id: Optional[int] = Query(default=None, description="Optional shift ID for shift-linked invoices/browsers"),
    include_children: bool = Query(default=True, description="Include child records when filtering by record_id"),
    subtype: Optional[str] = Query(default=None, description="Optional subtype filter (e.g. test_fuel, self_use)"),
    action: Optional[str] = Query(default=None, description="ALL | CREATE | UPDATE | DELETE"),
    panel_type: Optional[str] = Query(default=None, description="all | admin | client (default: all)"),
    viewer_panel: Optional[str] = Query(default=None, description="admin | client — controls System admin attribution"),
    industry_id: Optional[int] = Query(default=None, description="Filter by Industry ID (Client users locked to active FS)"),
    search: Optional[str] = Query(default=None),
    start_date: Optional[str] = Query(default=None),
    end_date: Optional[str] = Query(default=None),
    page: int = Query(default=1, ge=1),
    limit: int = Query(default=25, ge=1, le=100),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """Fetch read-only audit trail history with transparent Admin/Client visibility per Industry."""
    auth_data = dictionary.get("data") or {}
    is_admin = bool(auth_data.get("is_super_user"))

    eff_panel = (panel_type or "all").strip().lower()
    if eff_panel not in ("all", "admin", "client"):
        eff_panel = "all"

    # Strict FS isolation for non-admin Client users; Admin can inspect any or specific FS
    if is_admin:
        eff_ind_id = industry_id
        eff_viewer_panel = (viewer_panel or "admin").strip().lower()
        if eff_viewer_panel not in ("admin", "client"):
            eff_viewer_panel = "admin"
    else:
        eff_ind_id = auth_data.get("industry_id")
        eff_viewer_panel = "client"
        if not eff_ind_id:
            return {
                "code": 1,
                "status": False,
                "message": "Fuel station context is required.",
                "data": [],
                "total_records": 0,
                "total_pages": 0,
                "current_page": page,
                "page_size": limit,
            }

    entity_list = [e.strip().lower() for e in (entity_types or "").split(",") if e.strip()]
    clean_parent_entity = parent_entity_type.strip().lower() if parent_entity_type else None
    clean_subtype = subtype.strip().lower() if subtype else None
    clean_action = (action or "ALL").strip().upper() or "ALL"
    clean_search = search.strip() if search and search.strip() else None

    use_cache = (
        not clean_search
        and not start_date
        and not end_date
        and (CACHE_RECORDS_LIMIT <= 0 or page * limit <= CACHE_RECORDS_LIMIT)
    )
    cache_key = None
    if use_cache:
        cache_scope = {
            "panel_type": eff_panel,
            "viewer_panel": eff_viewer_panel,
            "industry_id": eff_ind_id,
            "entity_types": sorted(entity_list),
            "record_id": record_id,
            "parent_entity_type": clean_parent_entity,
            "parent_record_id": parent_record_id,
            "shift_id": shift_id,
            "include_children": include_children,
            "subtype": clean_subtype,
            "action": clean_action,
            "page": page,
            "limit": limit,
        }
        cache_key = build_audit_logs_cache_key(eff_ind_id, cache_scope)
        cached_response = await get_cached_audit_logs(cache_key)
        if cached_response is not None:
            return cached_response

    payload = {
        "panel_type": eff_panel,
        "industry_id": eff_ind_id,
        "entity_types": entity_list,
        "record_id": record_id,
        "parent_entity_type": clean_parent_entity,
        "parent_record_id": parent_record_id,
        "shift_id": shift_id,
        "include_children": include_children,
        "subtype": clean_subtype,
        "action": clean_action if clean_action != "ALL" else None,
        "search": clean_search,
        "start_date": start_date,
        "end_date": end_date,
        "page": page,
        "limit": limit,
    }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_audit_logs($1)",
        params=[json.dumps(payload)],
    )
    if not res.get("status") or not isinstance(res.get("data"), dict):
        return {
            "code": 1,
            "status": False,
            "message": res.get("message") or "Failed to load audit logs.",
            "data": [],
            "total_records": 0,
            "total_pages": 0,
            "current_page": page,
            "page_size": limit,
        }

    sp_data = dict(res["data"])
    raw_rows = sp_data.get("data") or []
    fk_lookups, meta_lookups = await _load_reference_lookups(raw_rows)
    sp_data["data"] = _enrich_audit_records(
        raw_rows,
        fk_lookups=fk_lookups,
        meta_lookups=meta_lookups,
        viewer_panel=eff_viewer_panel,
    )
    sp_data["panel_type"] = eff_panel
    sp_data["viewer_panel"] = eff_viewer_panel
    sp_data["industry_id"] = eff_ind_id
    if use_cache and cache_key and sp_data.get("status") is True:
        await set_cached_audit_logs(cache_key, sp_data)
    return sp_data
