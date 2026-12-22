"""Read-only Day Book Report service (four core transaction categories only)."""
from __future__ import annotations

import datetime as _dt
from decimal import Decimal, ROUND_HALF_UP
from io import BytesIO
from typing import Any, Dict, List, Optional, Sequence, Tuple

from services import general_ledger_service as gl
from services.db_service import DatabaseHandler

STATE_SQL = "LOWER(TRIM(COALESCE(NULLIF(TRIM(ams.code), ''), ams.name, '')))"
_ZERO = Decimal("0")
CATEGORY_OPTIONS = [
    ("customer_invoice", "Customer Invoice"),
    ("customer_payment", "Customer Payment"),
    ("vendor_bill", "Vendor Bill"),
    ("vendor_payment", "Vendor Payment"),
]
CATEGORY_LABELS = dict(CATEGORY_OPTIONS)
CATEGORY_ORDER = [key for key, _label in CATEGORY_OPTIONS]


def _p(index: int) -> str:
    return "$" + str(index)


async def _fetch_all(query: str, params: Sequence[Any]) -> List[Dict[str, Any]]:
    result = await DatabaseHandler.execute_query(query, params=list(params), result="all")
    if not isinstance(result, dict) or not result.get("status"):
        raise RuntimeError((result or {}).get("message") or "Database query failed.")
    return list(result.get("data") or [])


def _positive_int(value: Any, field: str) -> Optional[int]:
    if value is None or value == "":
        return None
    if isinstance(value, bool):
        raise ValueError(f"{field} must be a positive integer.")
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        raise ValueError(f"{field} must be a positive integer.") from None
    if parsed <= 0:
        raise ValueError(f"{field} must be a positive integer.")
    return parsed


def _as_date(value: Any, field: str) -> _dt.date:
    if isinstance(value, _dt.datetime):
        return value.date()
    if isinstance(value, _dt.date):
        return value
    try:
        return _dt.date.fromisoformat(str(value)[:10])
    except (TypeError, ValueError):
        raise ValueError(f"{field} must be a valid date (YYYY-MM-DD).") from None


def _quantum(precision: int) -> Decimal:
    return Decimal(1).scaleb(-precision)


def _money(value: Any, precision: int) -> str:
    return format(gl.to_decimal(value).quantize(_quantum(precision), rounding=ROUND_HALF_UP), "f")


def build_filters(body: Dict[str, Any], base: Dict[str, Any]) -> Dict[str, Any]:
    date_from = _as_date(base.get("date_from", body.get("date_from")), "date_from")
    date_to = _as_date(base.get("date_to", body.get("date_to")), "date_to")
    if date_from > date_to:
        raise ValueError("date_from must be on or before date_to.")
    station_id = _positive_int(body.get("industry_id"), "industry_id")
    if station_id is None:
        selected = base.get("industry_ids")
        if isinstance(selected, (list, tuple)) and len(selected) == 1:
            try:
                station_id = int(selected[0])
            except (TypeError, ValueError):
                station_id = None
    return {
        "date_from": date_from,
        "date_to": date_to,
        "industry_id": station_id,
        "partner_id": _positive_int(body.get("partner_id"), "partner_id"),
        "company_id": base.get("company_id"),
        "industry_ids": base.get("industry_ids"),
    }


def _normalise_type(value: Any) -> str:
    return " ".join(str(value or "").strip().lower().split())


_INVOICE_TYPE_TOKENS = {"invoice", "out_invoice", "customer_invoice"}
_BILL_TYPE_TOKENS = {"bill", "in_bill", "in_invoice", "vendor_bill"}
def _type_token(type_code: Any, type_name: Any) -> str:
    # account_move_type.code is the authoritative type identifier. The name
    # fallback mirrors existing accounting SPs for legacy rows without a code.
    raw = _normalise_type(type_code) or _normalise_type(type_name)
    return raw.replace(" ", "_")


def _is_invoice_type(type_code: Any, type_name: Any) -> bool:
    return _type_token(type_code, type_name) in _INVOICE_TYPE_TOKENS


def _is_bill_type(type_code: Any, type_name: Any) -> bool:
    return _type_token(type_code, type_name) in _BILL_TYPE_TOKENS


def _classify(
    move_type_name: Any = None,
    is_reversal: bool = False,
    is_tax_statement_move: bool = False,
    has_customer_payment: bool = False,
    has_vendor_payment: bool = False,
    has_receivable: bool = False,
    has_payable: bool = False,
    has_liquidity: bool = False,
    move_type_code: Any = None,
) -> Optional[str]:
    if is_reversal or is_tax_statement_move:
        return None
    if has_customer_payment and has_vendor_payment:
        return None
    if has_customer_payment:
        return "customer_payment"
    if has_vendor_payment:
        return "vendor_payment"
    if has_payable and _is_bill_type(move_type_code, move_type_name):
        return "vendor_bill"
    if has_receivable and _is_invoice_type(move_type_code, move_type_name):
        return "customer_invoice"
    return None


def _transactions_sql(filters: Dict[str, Any], station_ids: Optional[Sequence[int]]) -> Tuple[str, List[Any]]:
    params: List[Any] = [filters["date_from"], filters["date_to"]]
    where = [
        "m.move_date >= $1",
        "m.move_date <= $2",
        STATE_SQL + " IN ('confirmed', 'posted')",
        "EXISTS (SELECT 1 FROM account_move_line el WHERE el.move_id = m.id AND el.account_id IS NOT NULL)",
    ]
    if station_ids is None:
        where.append("m.industry_id IS NULL")
    else:
        params.append([int(v) for v in station_ids])
        where.append("m.industry_id = ANY(" + _p(len(params)) + "::int[])")
    if filters.get("company_id"):
        params.append(filters["company_id"])
        where.append("fs.fuel_company_id = " + _p(len(params)))
    sql = (
        "WITH base AS ("
        " SELECT m.id, m.move_date, m.name AS entry_number,"
        " COALESCE(m.mobile_user_id, lp.mobile_user_id) AS partner_id,"
        " mu.name AS partner_name,"
        " LOWER(BTRIM(COALESCE(amt.name, ''))) AS move_type_name,"
        " LOWER(BTRIM(COALESCE(amt.code, ''))) AS move_type_code,"
        " (SELECT ap.id FROM account_payment ap WHERE ap.move_id = m.id ORDER BY ap.id LIMIT 1) AS payment_id,"
        " (m.reversed_entry_id IS NOT NULL) AS is_reversal,"
        " ((m.tax_statement_id IS NOT NULL OR EXISTS (SELECT 1 FROM account_move_line tsl"
        " WHERE tsl.move_id = m.id AND tsl.tax_statement_id IS NOT NULL))"
        " AND NOT EXISTS (SELECT 1 FROM account_move_line rpl JOIN account_account rpa ON rpa.id = rpl.account_id"
        " WHERE rpl.move_id = m.id AND (rpl.line_type IN ('receivable', 'payable') OR rpa.account_type_id IN (4, 10)))) AS is_tax_statement_move,"
        " EXISTS (SELECT 1 FROM account_payment ap WHERE ap.move_id = m.id AND ap.is_out = FALSE) AS has_customer_payment,"
        " EXISTS (SELECT 1 FROM account_payment ap WHERE ap.move_id = m.id AND ap.is_out = TRUE) AS has_vendor_payment,"
        " EXISTS (SELECT 1 FROM account_move_line rl JOIN account_account ra ON ra.id = rl.account_id"
        " WHERE rl.move_id = m.id AND (rl.line_type = 'receivable' OR ra.account_type_id = 4)) AS has_receivable,"
        " EXISTS (SELECT 1 FROM account_move_line pl JOIN account_account pa ON pa.id = pl.account_id"
        " WHERE pl.move_id = m.id AND (pl.line_type = 'payable' OR pa.account_type_id = 10)) AS has_payable,"
        " EXISTS (SELECT 1 FROM account_move_line ll WHERE ll.move_id = m.id AND ll.line_type = 'liquidity') AS has_liquidity"
        " FROM account_move m"
        " JOIN account_move_state ams ON ams.id = m.state_id"
        " LEFT JOIN account_move_type amt ON amt.id = m.type_id"
        " LEFT JOIN industry fs ON fs.id = m.industry_id"
        " LEFT JOIN LATERAL (SELECT l2.mobile_user_id FROM account_move_line l2"
        " WHERE l2.move_id = m.id AND l2.mobile_user_id IS NOT NULL ORDER BY l2.id LIMIT 1) lp ON TRUE"
        " LEFT JOIN mobile_users mu ON mu.id = COALESCE(m.mobile_user_id, lp.mobile_user_id)"
        " WHERE " + " AND ".join("(" + part + ")" for part in where) +
        "), totals AS ("
        " SELECT b.*, COALESCE(SUM(l.debit), 0) AS debit, COALESCE(SUM(l.credit), 0) AS credit"
        " FROM base b LEFT JOIN account_move_line l ON l.move_id = b.id AND l.account_id IS NOT NULL"
        " GROUP BY b.id, b.move_date, b.entry_number, b.partner_id, b.partner_name,"
        " b.move_type_name, b.move_type_code, b.payment_id, b.is_reversal, b.is_tax_statement_move, b.has_customer_payment, b.has_vendor_payment,"
        " b.has_receivable, b.has_payable, b.has_liquidity"
        ")"
        " SELECT * FROM totals ORDER BY move_date, id"
    )
    return sql, params


async def _load_transaction_rows(filters: Dict[str, Any], station_ids: Optional[Sequence[int]]) -> List[Dict[str, Any]]:
    sql, params = _transactions_sql(filters, station_ids)
    return await _fetch_all(sql, params)


async def _report_clock() -> Tuple[str, str]:
    rows = await _fetch_all(
        " SELECT COALESCE(NULLIF(BTRIM(current_setting('app.station_timezone', true)), ''),"
        " current_setting('TimeZone')) AS tz", [],
    )
    tz = str((rows[0] if rows else {}).get("tz") or "UTC").strip() or "UTC"
    try:
        from zoneinfo import ZoneInfo
        now = _dt.datetime.now(_dt.timezone.utc).astimezone(ZoneInfo(tz))
    except Exception:
        tz = "UTC"
        now = _dt.datetime.now(_dt.timezone.utc)
    return now.strftime("%d %b %Y, %I:%M %p"), tz


async def _station_rows(station_ids: Optional[Sequence[int]]) -> List[Dict[str, Any]]:
    if station_ids is None:
        return await _fetch_all(
            " SELECT fs.id, fs.name, fc.id AS company_id, fc.name AS company_name"
            " FROM industry fs LEFT JOIN fuel_company fc ON fc.id = fs.fuel_company_id"
            " ORDER BY fs.name", [],
        )
    return await _fetch_all(
        " SELECT fs.id, fs.name, fc.id AS company_id, fc.name AS company_name"
        " FROM industry fs LEFT JOIN fuel_company fc ON fc.id = fs.fuel_company_id"
        " WHERE fs.id = ANY($1::int[]) ORDER BY fs.name", [list(station_ids)],
    )


async def _report_metadata(filters: Dict[str, Any], scope: str, station_ids: Optional[Sequence[int]], currency: Dict[str, Any]) -> Dict[str, Any]:
    station_name: Optional[str] = None
    company_name: Optional[str] = None
    if station_ids is None:
        station_name = "All accessible fuel stations"
    else:
        rows = await _station_rows(station_ids)
        names = [str(r.get("name")) for r in rows if r.get("name")]
        companies = list(dict.fromkeys(str(r.get("company_name")) for r in rows if r.get("company_name")))
        if len(names) == 1:
            station_name = names[0]
        elif names:
            station_name = ", ".join(names)
        else:
            station_name = "Selected fuel station(s)"
        company_name = ", ".join(companies) if companies else None
    if not company_name:
        company_name = "All accessible companies" if scope == "admin" and station_ids is None else "Company-level entries"
    generated_at, tz = await _report_clock()
    return {
        "title": "Day Book Report",
        "subtitle": "Chronological overview of customer invoices, customer payments, vendor bills and vendor payments.",
        "company_name": company_name,
        "industry_name": station_name or "",
        "scope": scope,
        "currency": currency,
        "reporting_period": {"date_from": filters["date_from"].isoformat(), "date_to": filters["date_to"].isoformat()},
        "generated_at": generated_at,
        "timezone": tz,
    }


async def _filter_options(station_ids: Optional[Sequence[int]], classified_rows: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    station_rows = await _station_rows(station_ids)
    stations = [
        {
            "id": int(r["id"]),
            "name": r.get("name"),
            "company_id": int(r["company_id"]) if r.get("company_id") is not None else None,
            "company_name": r.get("company_name"),
        }
        for r in station_rows if r.get("id") is not None
    ]
    partners: Dict[int, str] = {}
    for row in classified_rows:
        partner_id = row.get("partner_id")
        if partner_id is None:
            continue
        try:
            pid = int(partner_id)
        except (TypeError, ValueError):
            continue
        if pid not in partners:
            partners[pid] = str(row.get("partner_name") or f"Partner #{pid}")
    return {
        "stations": stations,
        "partners": [{"id": pid, "name": name} for pid, name in sorted(partners.items(), key=lambda item: item[1].lower())],
    }


def _build_days(classified_rows: Sequence[Dict[str, Any]], precision: int) -> Tuple[List[Dict[str, Any]], Decimal, Decimal]:
    buckets: Dict[str, Dict[str, Dict[str, Any]]] = {}
    for row in classified_rows:
        raw_date = row.get("move_date")
        if isinstance(raw_date, _dt.datetime):
            raw_date = raw_date.date()
        day_key = raw_date.isoformat() if isinstance(raw_date, _dt.date) else str(raw_date)[:10]
        category = row["category"]
        day = buckets.setdefault(day_key, {
            key: {"transactions": [], "debit": _ZERO, "credit": _ZERO} for key in CATEGORY_ORDER
        })
        debit = gl.to_decimal(row.get("debit"))
        credit = gl.to_decimal(row.get("credit"))
        day[category]["transactions"].append({
            "id": int(row["id"]),
            "detail_id": int(row.get("detail_id") or row["id"]),
            "entry_number": row.get("entry_number"),
            "category": category,
            "category_label": CATEGORY_LABELS[category],
            "partner_id": int(row["partner_id"]) if row.get("partner_id") is not None else None,
            "partner_name": row.get("partner_name"),
            "debit": _money(debit, precision),
            "credit": _money(credit, precision),
        })
        day[category]["debit"] += debit
        day[category]["credit"] += credit
    days: List[Dict[str, Any]] = []
    grand_debit = _ZERO
    grand_credit = _ZERO
    for day_key in sorted(buckets):
        day_bucket = buckets[day_key]
        day_debit = _ZERO
        day_credit = _ZERO
        day_count = 0
        categories: List[Dict[str, Any]] = []
        for key in CATEGORY_ORDER:
            bucket = day_bucket[key]
            transactions = sorted(bucket["transactions"], key=lambda item: item["id"])
            categories.append({
                "key": key,
                "label": CATEGORY_LABELS[key],
                "total_debit": _money(bucket["debit"], precision),
                "total_credit": _money(bucket["credit"], precision),
                "transaction_count": len(transactions),
                "transactions": transactions,
            })
            day_debit += bucket["debit"]
            day_credit += bucket["credit"]
            day_count += len(transactions)
        days.append({
            "date": day_key,
            "total_debit": _money(day_debit, precision),
            "total_credit": _money(day_credit, precision),
            "transaction_count": day_count,
            "categories": categories,
        })
        grand_debit += day_debit
        grand_credit += day_credit
    return days, grand_debit, grand_credit


async def get_report(filters: Dict[str, Any], scope: str, station_ids: Optional[Sequence[int]]) -> Dict[str, Any]:
    currency = gl.currency_payload()
    precision = int(currency["precision"])
    rows = await _load_transaction_rows(filters, station_ids)
    classified_rows: List[Dict[str, Any]] = []
    for row in rows:
        category = _classify(
            move_type_name=row.get("move_type_name"),
            move_type_code=row.get("move_type_code"),
            is_reversal=bool(row.get("is_reversal")),
            is_tax_statement_move=bool(row.get("is_tax_statement_move")),
            has_customer_payment=bool(row.get("has_customer_payment")),
            has_vendor_payment=bool(row.get("has_vendor_payment")),
            has_receivable=bool(row.get("has_receivable")),
            has_payable=bool(row.get("has_payable")),
            has_liquidity=bool(row.get("has_liquidity")),
        )
        if not category:
            continue
        item = dict(row)
        item["category"] = category
        if category in ("customer_payment", "vendor_payment") and row.get("payment_id") is not None:
            item["detail_id"] = int(row["payment_id"])
        else:
            item["detail_id"] = int(row["id"])
        classified_rows.append(item)
    filter_options = await _filter_options(station_ids, classified_rows)
    metadata = await _report_metadata(filters, scope, station_ids, currency)
    partner_id = filters.get("partner_id")
    if partner_id is not None:
        report_rows = [r for r in classified_rows if r.get("partner_id") is not None and int(r["partner_id"]) == int(partner_id)]
    else:
        report_rows = classified_rows
    days, total_debit, total_credit = _build_days(report_rows, precision)
    total_transactions = sum(day["transaction_count"] for day in days)
    applied_station_id = filters.get("industry_id")
    if applied_station_id is None and station_ids is not None and len(station_ids) == 1:
        applied_station_id = int(station_ids[0])
    applied_filters = {
        "date_from": filters["date_from"].isoformat(),
        "date_to": filters["date_to"].isoformat(),
        "industry_id": int(applied_station_id) if applied_station_id is not None else None,
        "partner_id": int(partner_id) if partner_id is not None else None,
        "industry_name": metadata.get("industry_name"),
        "scope": scope,
    }
    if partner_id is not None:
        partner_name = next((p["name"] for p in filter_options["partners"] if p["id"] == int(partner_id)), None)
        if partner_name:
            applied_filters["partner_name"] = partner_name
    return {
        "report_metadata": metadata,
        "applied_filters": applied_filters,
        "summary": {
            "total_debit": _money(total_debit, precision),
            "total_credit": _money(total_credit, precision),
            "total_transactions": total_transactions,
        },
        "days": days,
        "filter_options": filter_options,
        "currency": currency,
    }


async def load_export_dataset(filters: Dict[str, Any], scope: str, station_ids: Optional[Sequence[int]]) -> Dict[str, Any]:
    return await get_report(filters, scope, station_ids)


def _display_period(dataset: Dict[str, Any]) -> str:
    applied = dataset.get("applied_filters") or {}
    return f"{applied.get('date_from', '')} to {applied.get('date_to', '')}"


def _export_table_rows(dataset: Dict[str, Any]) -> List[List[str]]:
    rows: List[List[str]] = []
    for day in dataset.get("days", []):
        for category in day.get("categories", []):
            rows.append([
                str(day.get("date") or ""), "", str(category.get("label") or ""), "",
                str(category.get("total_debit") or "0.00"), str(category.get("total_credit") or "0.00"),
            ])
            for tx in category.get("transactions", []):
                rows.append([
                    str(day.get("date") or ""), str(tx.get("entry_number") or ""),
                    str(tx.get("category_label") or category.get("label") or ""),
                    str(tx.get("partner_name") or ""),
                    str(tx.get("debit") or "0.00"), str(tx.get("credit") or "0.00"),
                ])
        rows.append([
            str(day.get("date") or ""), "Daily Total", "", "",
            str(day.get("total_debit") or "0.00"), str(day.get("total_credit") or "0.00"),
        ])
    summary = dataset.get("summary") or {}
    rows.append([
        "Grand Total", "", "", "",
        str(summary.get("total_debit") or "0.00"), str(summary.get("total_credit") or "0.00"),
    ])
    return rows


def _xlsx_safe(value: Any) -> Any:
    if isinstance(value, str) and value[:1] in ("=", "+", "-", "@"):
        return "'" + value
    return value


def export_xlsx(dataset: Dict[str, Any]) -> bytes:
    from openpyxl import Workbook
    from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
    from openpyxl.utils import get_column_letter

    workbook = Workbook()
    sheet = workbook.active
    sheet.title = "Day Book Report"
    metadata = dataset.get("report_metadata") or {}
    thin = Side(style="thin", color="D0D0D0")
    border = Border(left=thin, right=thin, top=thin, bottom=thin)
    header_fill = PatternFill("solid", fgColor="1F4E78")
    header_font = Font(bold=True, color="FFFFFF")
    total_fill = PatternFill("solid", fgColor="DDEBF7")
    headers = ["Accounting Date", "Entry Number", "Transaction Type / Category", "Partner", "Debit", "Credit"]
    sheet.merge_cells("A1:F1")
    sheet["A1"] = metadata.get("title") or "Day Book Report"
    sheet["A1"].font = Font(bold=True, size=14)
    sheet.merge_cells("A2:F2")
    sheet["A2"] = metadata.get("subtitle") or ""
    sheet.merge_cells("A3:F3")
    sheet["A3"] = (
        f"Company: {metadata.get('company_name') or ''} | "
        f"Station: {metadata.get('industry_name') or ''} | Period: {_display_period(dataset)}"
    )
    sheet.append([])
    sheet.append(headers)
    header_row = sheet.max_row
    for cell in sheet[header_row]:
        cell.font = header_font
        cell.fill = header_fill
        cell.alignment = Alignment(horizontal="center", vertical="center")
        cell.border = border
    for row in _export_table_rows(dataset):
        sheet.append([_xlsx_safe(value) for value in row])
        current = sheet.max_row
        is_total = row[1] == "Daily Total" or row[0] == "Grand Total"
        for cell in sheet[current]:
            cell.border = border
            if is_total:
                cell.font = Font(bold=True)
                cell.fill = total_fill
    for index, width in enumerate([16, 18, 28, 28, 16, 16], start=1):
        sheet.column_dimensions[get_column_letter(index)].width = width
    buffer = BytesIO()
    workbook.save(buffer)
    return buffer.getvalue()


def export_pdf(dataset: Dict[str, Any]) -> bytes:
    from reportlab.lib import colors
    from reportlab.lib.pagesizes import A4, landscape
    from reportlab.lib.styles import getSampleStyleSheet
    from reportlab.lib.units import mm
    from reportlab.platypus import Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle

    metadata = dataset.get("report_metadata") or {}
    buffer = BytesIO()
    document = SimpleDocTemplate(
        buffer, pagesize=landscape(A4), leftMargin=12 * mm, rightMargin=12 * mm,
        topMargin=12 * mm, bottomMargin=12 * mm,
    )
    styles = getSampleStyleSheet()
    story: List[Any] = [
        Paragraph(str(metadata.get("title") or "Day Book Report"), styles["Title"]),
        Paragraph(str(metadata.get("subtitle") or ""), styles["Normal"]),
        Paragraph(
            f"Company: {metadata.get('company_name') or ''} | "
            f"Station: {metadata.get('industry_name') or ''} | Period: {_display_period(dataset)}",
            styles["Normal"],
        ),
        Spacer(1, 6 * mm),
    ]
    headers = ["Accounting Date", "Entry Number", "Transaction Type / Category", "Partner", "Debit", "Credit"]
    data: List[List[str]] = [headers]
    for row in _export_table_rows(dataset):
        data.append(["" if value is None else str(value) for value in row])
    table = Table(data, repeatRows=1)
    table.setStyle(TableStyle([
        ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#1F4E78")),
        ("TEXTCOLOR", (0, 0), (-1, 0), colors.white),
        ("FONTNAME", (0, 0), (-1, 0), "Helvetica-Bold"),
        ("FONTSIZE", (0, 0), (-1, -1), 8),
        ("GRID", (0, 0), (-1, -1), 0.25, colors.HexColor("#D0D0D0")),
        ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
        ("ALIGN", (4, 1), (5, -1), "RIGHT"),
        ("BACKGROUND", (0, -1), (-1, -1), colors.HexColor("#DDEBF7")),
    ]))
    story.append(table)
    document.build(story)
    return buffer.getvalue()
