from datetime import datetime
from html import escape as html_escape
import json
import logging
import re
from typing import Any, Dict, List, Optional

from fastapi import APIRouter, Body, Depends, Request, Response
from fastapi.responses import JSONResponse

from application.models.account_move import (
    _find_chrome_executable,
    _render_pdf_with_chrome,
    _render_pdf_with_weasyprint,
)
from application.models.mobile_users import admin_login_required, get_auth_dictionary, login_required
from application.models.report_station_filter import (
    context_industry_id,
    resolve_client_industry_ids,
)
from application.schemas.request.balance_sheet import (
    GetAdminBalanceSheetAccountItemsRequest,
    GetAdminBalanceSheetRequest,
    PrintAdminBalanceSheetRequest,
)
from config import filestore_url
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity

error_logger = logging.getLogger(__name__)

router = APIRouter()

_DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def _has_admin_reporting_access(dictionary: dict) -> bool:
    auth_data = dictionary.get("data") or dictionary or {}
    return bool(
        auth_data.get("is_super_user")
        or auth_data.get("admin_manage_settings")
        or auth_data.get("admin_manage_subscription")
    )


def _has_client_reporting_access(dictionary: dict) -> bool:
    auth_data = dictionary.get("data") or dictionary or {}
    return bool(
        auth_data.get("is_super_user")
        or auth_data.get("client_view_reports")
        or auth_data.get("client_view_operation")
        or auth_data.get("client_manage_operation")
        or auth_data.get("client_manage_settings")
        or auth_data.get("client_view_all_invoices")
        or auth_data.get("client_manage_invoices")
        or auth_data.get("client_manage_bills")
    )


def _resolve_client_industry_id(dictionary: dict) -> Optional[int]:
    auth_data = dictionary.get("data") or dictionary or {}
    fs_id = auth_data.get("industry_id")
    try:
        parsed = int(fs_id) if fs_id is not None else None
    except (TypeError, ValueError):
        parsed = None
    return parsed if parsed and parsed > 0 else None


def _validate_iso_date(value: Optional[str], field_name: str) -> Optional[str]:
    if value is None:
        return None
    if not isinstance(value, str) or not _DATE_PATTERN.fullmatch(value.strip()):
        raise ValueError(f"{field_name} must use YYYY-MM-DD format.")
    cleaned = value.strip()
    try:
        parsed = datetime.strptime(cleaned, "%Y-%m-%d").date()
    except ValueError as exc:
        raise ValueError(f"{field_name} must be a valid calendar date.") from exc
    if parsed.isoformat() != cleaned:
        raise ValueError(f"{field_name} must use YYYY-MM-DD format.")
    return cleaned


def _format_ddmmyyyy(iso_date: str) -> str:
    cleaned = (iso_date or "").strip()
    if _DATE_PATTERN.fullmatch(cleaned):
        y, m, d = cleaned.split("-")
        return f"{d}/{m}/{y}"
    return cleaned


def _format_currency(amount: Any) -> str:
    try:
        val = float(amount or 0.0)
    except (TypeError, ValueError):
        val = 0.0
    if abs(val) < 0.005:
        val = 0.0
    sign = "-" if val < 0 else ""
    return f"{sign}₹{abs(val):,.2f}"


def _build_balance_sheet_payload(body: GetAdminBalanceSheetRequest) -> dict:
    as_of_date = _validate_iso_date(body.as_of_date, "as_of_date")
    comp_dates: Optional[List[str]] = None
    if body.comparison_dates is not None:
        if len(body.comparison_dates) > 5:
            raise ValueError("A maximum of 5 comparison dates is supported.")
        comp_dates = [
            _validate_iso_date(d, "comparison_dates") or ""
            for d in body.comparison_dates
        ]
    payload: Dict[str, Any] = {
        "include_unposted": bool(body.include_unposted),
        "hide_zero_lines": bool(body.hide_zero_lines),
        "fiscal_year_start_month": int(body.fiscal_year_start_month),
    }
    if as_of_date:
        payload["as_of_date"] = as_of_date
    if comp_dates is not None:
        payload["comparison_dates"] = comp_dates
    return payload


def _render_balance_sheet_pdf_html(
    report: dict,
    company: dict,
    *,
    unfold_all: bool = True,
    expanded_keys: Optional[List[str]] = None,
    panel_label: str = "Admin Accounting",
) -> str:
    company_name = str(company.get("reporting_company_name") or "Nexora ERP").strip()
    theme_color = str(company.get("reporting_theme_color") or "#063bea").strip()
    if not re.match(r"^#[0-9A-Fa-f]{6}$", theme_color):
        theme_color = "#063bea"

    columns = report.get("columns") or []
    rows = report.get("rows") or []
    expanded_set = set(expanded_keys or [])
    as_of_date = str(report.get("as_of_date") or "")
    include_unposted = bool(report.get("include_unposted"))
    fy_month = int(report.get("fiscal_year_start_month") or 1)
    fy_label = "Apr - Mar (Indian FY)" if fy_month == 4 else "Jan - Dec (Calendar FY)"

    logo_url = company.get("reporting_logo_url") or None
    logo_html = (
        f'<img class="brand-logo" src="{html_escape(str(logo_url), quote=True)}" alt="Logo" />'
        if logo_url
        else ""
    )

    col_headers_html = "".join(
        f'<th class="num-col">{html_escape(str(col.get("label") or col.get("date") or "Balance"))}</th>'
        for col in columns
    )
    num_cols = max(len(columns), 1)

    body_rows_html: List[str] = []
    for row in rows:
        row_type = row.get("row_type") or ""
        row_key = str(row.get("key") or "")
        label = html_escape(str(row.get("label") or ""))
        level = int(row.get("level") or 0)
        values = row.get("values")
        accounts = row.get("accounts") or []

        if values is None:
            cells_html = f'<td colspan="{num_cols}"></td>'
        else:
            cells = []
            for v in values:
                num = float(v or 0.0)
                cls = "num-col"
                if abs(num) < 0.005:
                    cls += " is-zero"
                elif num < 0:
                    cls += " is-negative"
                cells.append(f'<td class="{cls}">{html_escape(_format_currency(num))}</td>')
            cells_html = "".join(cells)

        body_rows_html.append(
            f'<tr class="row-{html_escape(row_type)} level-{level}">'
            f'<td class="label-col indent-{level}">{label}</td>'
            f"{cells_html}"
            f"</tr>"
        )

        show_accounts = bool(accounts) and (unfold_all or row_key in expanded_set)
        if show_accounts:
            for acct in accounts:
                code = str(acct.get("code") or "").strip()
                name = str(acct.get("name") or "").strip()
                acct_label = f"{code} {name}".strip() if code else name
                acct_vals = acct.get("values") or []
                acct_cells = []
                for v in acct_vals:
                    num = float(v or 0.0)
                    cls = "num-col"
                    if abs(num) < 0.005:
                        cls += " is-zero"
                    elif num < 0:
                        cls += " is-negative"
                    acct_cells.append(f'<td class="{cls}">{html_escape(_format_currency(num))}</td>')
                body_rows_html.append(
                    f'<tr class="row-account level-{level + 1}">'
                    f'<td class="label-col indent-{level + 1}">{html_escape(acct_label)}</td>'
                    f'{"".join(acct_cells)}'
                    f"</tr>"
                )

    unposted_note = ""
    if report.get("has_unposted_entries") and not include_unposted:
        cnt = int(report.get("unposted_entries_count") or 0)
        unposted_note = (
            f'<div class="notice-banner">'
            f"Note: There {'is' if cnt == 1 else 'are'} {cnt} unposted (draft) journal "
            f"{'entry' if cnt == 1 else 'entries'} on or before {html_escape(as_of_date)}."
            f"</div>"
        )

    # KPI strip — identical values to the web KPI cards, taken from the same
    # backend payload (`totals`), never recomputed here.
    totals = report.get("totals") or {}
    kpi_note = ""
    if totals:
        diff = float(totals.get("balance_difference") or 0.0)
        is_balanced = bool(totals.get("is_balanced", abs(diff) <= 0.01))
        kpi_note = (
            '<table class="kpi-strip"><tr>'
            f'<td><div class="kpi-label">Total Assets</div><div class="kpi-value">{html_escape(_format_currency(totals.get("total_assets") or 0))}</div></td>'
            f'<td><div class="kpi-label">Total Liabilities</div><div class="kpi-value">{html_escape(_format_currency(totals.get("total_liabilities") or 0))}</div></td>'
            f'<td><div class="kpi-label">Total Equity</div><div class="kpi-value">{html_escape(_format_currency(totals.get("total_equity") or 0))}</div></td>'
            f'<td><div class="kpi-label">Balance Check</div><div class="kpi-value">'
            f'{"Balanced" if is_balanced else "Out by " + html_escape(_format_currency(diff))}'
            f"</div></td>"
            "</tr></table>"
        )

    unmapped_note = ""
    unmapped = report.get("unmapped_accounts") or []
    if unmapped:
        items = ", ".join(
            f'{html_escape(str(u.get("code") or ""))} {html_escape(str(u.get("name") or ""))}'.strip()
            for u in unmapped[:10]
        )
        extra = f" (+{len(unmapped) - 10} more)" if len(unmapped) > 10 else ""
        unmapped_note = (
            '<div class="notice-banner notice-warning">'
            f"Warning: {len(unmapped)} account(s) could not be classified and are excluded from "
            f"the totals: {items}{extra}."
            "</div>"
        )

    address_parts = [
        str(company.get("reporting_street") or "").strip(),
        ", ".join(
            p
            for p in [
                str(company.get("reporting_city_name") or "").strip(),
                str(company.get("reporting_state_name") or "").strip(),
                str(company.get("reporting_pincode") or "").strip(),
            ]
            if p
        ),
        str(company.get("reporting_country_name") or "").strip(),
    ]
    address_str = " · ".join(p for p in address_parts if p)

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>Balance Sheet - {html_escape(as_of_date)}</title>
  <style>
    @page {{
      size: A4 {"landscape" if len(columns) > 2 else "portrait"};
      margin: 14mm 12mm;
    }}
    * {{ box-sizing: border-box; }}
    body {{
      font-family: "DejaVu Sans", "Segoe UI", Arial, sans-serif;
      color: #0f172a;
      margin: 0;
      padding: 0;
      font-size: 10.5px;
      line-height: 1.4;
    }}
    .report-header {{
      display: flex;
      justify-content: space-between;
      align-items: flex-start;
      border-bottom: 2.5px solid {theme_color};
      padding-bottom: 10px;
      margin-bottom: 12px;
    }}
    .brand-block {{
      display: flex;
      align-items: center;
      gap: 10px;
    }}
    .brand-logo {{
      max-height: 42px;
      max-width: 120px;
      object-fit: contain;
    }}
    .company-name {{
      font-size: 16px;
      font-weight: 700;
      color: {theme_color};
    }}
    .company-address {{
      font-size: 9px;
      color: #475569;
      margin-top: 2px;
    }}
    .title-block {{
      text-align: right;
    }}
    .report-title {{
      font-size: 18px;
      font-weight: 700;
      color: #0f172a;
    }}
    .report-meta {{
      font-size: 9.5px;
      color: #475569;
      margin-top: 3px;
    }}
    .notice-banner {{
      background: #eff6ff;
      border: 1px solid #bfdbfe;
      color: #1e40af;
      padding: 6px 10px;
      border-radius: 4px;
      font-size: 9.5px;
      margin-bottom: 10px;
    }}
    table.bs-table {{
      width: 100%;
      border-collapse: collapse;
    }}
    table.kpi-strip {{
      width: 100%;
      border-collapse: collapse;
      margin-bottom: 10px;
    }}
    table.kpi-strip td {{
      border: 1px solid #d7dee7;
      border-radius: 4px;
      padding: 6px 10px;
      width: 25%;
      vertical-align: top;
    }}
    .kpi-label {{
      font-size: 8.5px;
      text-transform: uppercase;
      letter-spacing: 0.4px;
      color: #5b6b7c;
    }}
    .kpi-value {{
      font-size: 12px;
      font-weight: 700;
      color: {theme_color};
    }}
    .notice-warning {{
      border-left-color: #d9822b;
      color: #8a4b0f;
    }}
    table.bs-table thead th {{
      background: {theme_color};
      color: #ffffff;
      padding: 7px 8px;
      font-size: 10px;
      font-weight: 700;
      text-align: left;
    }}
    table.bs-table thead th.num-col {{
      text-align: right;
      white-space: nowrap;
    }}
    table.bs-table td {{
      padding: 5px 8px;
      border-bottom: 1px solid #e2e8f0;
    }}
    table.bs-table td.num-col {{
      text-align: right;
      font-variant-numeric: tabular-nums;
      white-space: nowrap;
    }}
    td.is-zero {{ color: #94a3b8; }}
    td.is-negative {{ color: #dc2626; font-weight: 600; }}
    tr.row-section td {{
      background: #f1f5f9;
      font-weight: 700;
      font-size: 11px;
      color: {theme_color};
      border-top: 1.5px solid #cbd5e1;
      border-bottom: 1.5px solid #cbd5e1;
      padding-top: 7px;
      padding-bottom: 7px;
    }}
    tr.row-group td {{
      font-weight: 700;
      color: #1e293b;
      background: #f8fafc;
    }}
    tr.row-subsection td {{
      font-weight: 700;
      color: #334155;
    }}
    tr.row-account_group td {{
      font-weight: 600;
      color: #1e293b;
    }}
    tr.row-account td {{
      color: #475569;
      font-size: 9.5px;
      border-bottom: 1px dashed #e2e8f0;
    }}
    tr.row-subtotal td {{
      font-weight: 700;
      border-top: 1px solid #94a3b8;
      border-bottom: 1px solid #cbd5e1;
      background: #f8fafc;
    }}
    tr.row-section_total td {{
      font-weight: 700;
      border-top: 1.5px solid #64748b;
      border-bottom: 1.5px solid #64748b;
      background: #f1f5f9;
    }}
    tr.row-grand_total td {{
      font-weight: 700;
      font-size: 11px;
      border-top: 2px solid {theme_color};
      border-bottom: 2px solid {theme_color};
      background: #eff6ff;
      color: #0f172a;
      padding-top: 7px;
      padding-bottom: 7px;
    }}
    .indent-0 {{ padding-left: 8px !important; }}
    .indent-1 {{ padding-left: 20px !important; }}
    .indent-2 {{ padding-left: 34px !important; }}
    .indent-3 {{ padding-left: 48px !important; }}
    .indent-4 {{ padding-left: 62px !important; }}
    .report-footer {{
      margin-top: 14px;
      font-size: 8.5px;
      color: #64748b;
      display: flex;
      justify-content: space-between;
    }}
  </style>
</head>
<body>
  <header class="report-header">
    <div class="brand-block">
      {logo_html}
      <div>
        <div class="company-name">{html_escape(company_name)}</div>
        {f'<div class="company-address">{html_escape(address_str)}</div>' if address_str else ''}
      </div>
    </div>
    <div class="title-block">
      <div class="report-title">Balance Sheet</div>
      <div class="report-meta">
        {"All Entries (incl. Drafts)" if include_unposted else "Posted Entries Only"} · Accrual Basis · {html_escape(fy_label)}
      </div>
    </div>
  </header>
  {unposted_note}
  {kpi_note}
  {unmapped_note}
  <table class="bs-table">
    <thead>
      <tr>
        <th>Account / Category</th>
        {col_headers_html}
      </tr>
    </thead>
    <tbody>
      {"".join(body_rows_html)}
    </tbody>
  </table>
  <footer class="report-footer">
    <span>Generated from Industry ERP ({html_escape(panel_label)})</span>
    <span>As of {html_escape(_format_ddmmyyyy(as_of_date))}</span>
  </footer>
</body>
</html>"""


@router.post(
    "/get-admin-balance-sheet",
    tags=["Admin Reporting"],
    summary="Get Admin Balance Sheet Report",
    description="Returns the Odoo 20-structured Balance Sheet for Admin accounting (industry_id IS NULL).",
)
@log_api_activity("BalanceSheet", "GetAdminBalanceSheet")
@admin_login_required
async def get_admin_balance_sheet(
    request: Request,
    body: GetAdminBalanceSheetRequest = Body(default=GetAdminBalanceSheetRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_admin_reporting_access(dictionary):
        return {"code": 1, "status": False, "message": "Access Denied."}

    try:
        payload = _build_balance_sheet_payload(body)
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_balance_sheet($1)",
        params=[json.dumps(payload)],
    )
    if res.get("status") and isinstance(res.get("data"), dict):
        return res["data"]
    return {
        "code": 1,
        "status": False,
        "message": res.get("message", "Unable to retrieve Balance Sheet."),
    }


@router.post(
    "/get-admin-balance-sheet-account-items",
    tags=["Admin Reporting"],
    summary="Get Admin Balance Sheet Account Drilldown Items",
    description="Returns journal items contributing to an account or earnings line in the Admin Balance Sheet.",
)
@log_api_activity("BalanceSheet", "GetAdminBalanceSheetAccountItems")
@admin_login_required
async def get_admin_balance_sheet_account_items(
    request: Request,
    body: GetAdminBalanceSheetAccountItemsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_admin_reporting_access(dictionary):
        return {"code": 1, "status": False, "message": "Access Denied."}

    try:
        as_of_date = _validate_iso_date(body.as_of_date, "as_of_date")
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}

    payload: Dict[str, Any] = {
        "account_id": body.account_id,
        "drilldown_type": body.drilldown_type,
        "include_unposted": bool(body.include_unposted),
        "fiscal_year_start_month": int(body.fiscal_year_start_month),
        "limit": int(body.limit),
        "offset": int(body.offset),
    }
    if as_of_date:
        payload["as_of_date"] = as_of_date

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_balance_sheet_account_items($1)",
        params=[json.dumps(payload)],
    )
    if res.get("status") and isinstance(res.get("data"), dict):
        return res["data"]
    return {
        "code": 1,
        "status": False,
        "message": res.get("message", "Unable to retrieve account items."),
    }


async def _render_balance_sheet_pdf_bytes(
    report_data: dict,
    company_data: dict,
    *,
    unfold_all: bool,
    expanded_keys: Optional[List[str]],
    panel_label: str,
) -> bytes:
    html_doc = _render_balance_sheet_pdf_html(
        report_data,
        company_data,
        unfold_all=unfold_all,
        expanded_keys=expanded_keys,
        panel_label=panel_label,
    )
    chrome_bin = _find_chrome_executable()
    if chrome_bin:
        try:
            return await _render_pdf_with_chrome(html_doc)
        except Exception as chrome_exc:
            error_logger.warning("Chrome PDF generation failed (%s), switching to WeasyPrint", str(chrome_exc))
    return _render_pdf_with_weasyprint(html_doc)


@router.post(
    "/print-admin-balance-sheet-report",
    tags=["Admin Reporting"],
    summary="Print Admin Balance Sheet PDF",
    description="Generates a PDF version of the Admin Balance Sheet report.",
)
@log_api_activity("BalanceSheet", "PrintAdminBalanceSheetReport")
@admin_login_required
async def print_admin_balance_sheet_report(
    request: Request,
    body: PrintAdminBalanceSheetRequest = Body(default=PrintAdminBalanceSheetRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_admin_reporting_access(dictionary):
        return JSONResponse(status_code=403, content={"code": 1, "status": False, "message": "Access Denied."})

    try:
        payload = _build_balance_sheet_payload(body)
    except ValueError as exc:
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": str(exc)})

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_balance_sheet($1)",
        params=[json.dumps(payload)],
    )
    sp_data = res.get("data") if res.get("status") else None
    if not isinstance(sp_data, dict) or sp_data.get("status") is False or sp_data.get("code") == 1:
        msg = (sp_data or {}).get("message") if isinstance(sp_data, dict) else res.get("message")
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": msg or "Unable to retrieve Balance Sheet."})

    report_data = sp_data.get("data") or {}

    company_data: dict = {}
    try:
        company_res = await DatabaseHandler.execute_query(
            "CALL public.get_admin_reporting($1)",
            params=[json.dumps({"image_url": filestore_url})],
        )
        raw = company_res.get("data") if company_res.get("status") else None
        if isinstance(raw, list) and raw and isinstance(raw[0], dict):
            raw = raw[0]
        while isinstance(raw, dict) and isinstance(raw.get("data"), dict):
            raw = raw["data"]
        if isinstance(raw, dict):
            company_data = raw
    except Exception:
        error_logger.exception("Failed to load admin reporting metadata for Balance Sheet PDF")

    as_of = str(report_data.get("as_of_date") or "report").replace("-", "")
    filename = f"Balance_Sheet_{as_of}.pdf"

    try:
        pdf_bytes = await _render_balance_sheet_pdf_bytes(
            report_data,
            company_data,
            unfold_all=bool(body.unfold_all),
            expanded_keys=body.expanded_keys,
            panel_label="Admin Accounting",
        )
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'},
        )
    except Exception as exc:
        error_logger.exception("Failed to generate Admin Balance Sheet PDF")
        return JSONResponse(status_code=500, content={"code": 1, "status": False, "message": str(exc)})


@router.post(
    "/get-client-balance-sheet",
    tags=["Client Reporting"],
    summary="Get Client Balance Sheet Report",
    description="Returns the Odoo 20-structured Balance Sheet for the authenticated Industry (including Inventory Valuation).",
)
@log_api_activity("BalanceSheet", "GetClientBalanceSheet")
@login_required
async def get_client_balance_sheet(
    request: Request,
    body: GetAdminBalanceSheetRequest = Body(default=GetAdminBalanceSheetRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_client_reporting_access(dictionary):
        return {"code": 1, "status": False, "message": "Access Denied."}

    try:
        fs_ids, error = await resolve_client_industry_ids(dictionary, body.industry_ids)
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}
    if error:
        return {"code": 1, "status": False, "message": error}

    try:
        payload = _build_balance_sheet_payload(body)
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}

    payload["industry_id"] = context_industry_id(dictionary, fs_ids)
    payload["industry_ids"] = fs_ids
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_balance_sheet($1)",
        params=[json.dumps(payload)],
    )
    if res.get("status") and isinstance(res.get("data"), dict):
        return res["data"]
    return {
        "code": 1,
        "status": False,
        "message": res.get("message", "Unable to retrieve Balance Sheet."),
    }


@router.post(
    "/get-client-balance-sheet-account-items",
    tags=["Client Reporting"],
    summary="Get Client Balance Sheet Account Drilldown Items",
    description="Returns journal items (including Inventory Valuation & COGS) contributing to a Client Balance Sheet line.",
)
@log_api_activity("BalanceSheet", "GetClientBalanceSheetAccountItems")
@login_required
async def get_client_balance_sheet_account_items(
    request: Request,
    body: GetAdminBalanceSheetAccountItemsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_client_reporting_access(dictionary):
        return {"code": 1, "status": False, "message": "Access Denied."}

    try:
        fs_ids, error = await resolve_client_industry_ids(dictionary, body.industry_ids)
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}
    if error:
        return {"code": 1, "status": False, "message": error}

    try:
        as_of_date = _validate_iso_date(body.as_of_date, "as_of_date")
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}

    payload: Dict[str, Any] = {
        "industry_id": context_industry_id(dictionary, fs_ids),
        "industry_ids": fs_ids,
        "account_id": body.account_id,
        "drilldown_type": body.drilldown_type,
        "include_unposted": bool(body.include_unposted),
        "fiscal_year_start_month": int(body.fiscal_year_start_month),
        "limit": int(body.limit),
        "offset": int(body.offset),
    }
    if as_of_date:
        payload["as_of_date"] = as_of_date

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_balance_sheet_account_items($1)",
        params=[json.dumps(payload)],
    )
    if res.get("status") and isinstance(res.get("data"), dict):
        return res["data"]
    return {
        "code": 1,
        "status": False,
        "message": res.get("message", "Unable to retrieve account items."),
    }


@router.post(
    "/print-client-balance-sheet-report",
    tags=["Client Reporting"],
    summary="Print Client Balance Sheet PDF",
    description="Generates a PDF version of the Client Balance Sheet report.",
)
@log_api_activity("BalanceSheet", "PrintClientBalanceSheetReport")
@login_required
async def print_client_balance_sheet_report(
    request: Request,
    body: PrintAdminBalanceSheetRequest = Body(default=PrintAdminBalanceSheetRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_client_reporting_access(dictionary):
        return JSONResponse(status_code=403, content={"code": 1, "status": False, "message": "Access Denied."})

    try:
        fs_ids, error = await resolve_client_industry_ids(dictionary, body.industry_ids)
    except ValueError as exc:
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": str(exc)})
    if error:
        status_code = 403 if "access" in error.lower() else 400
        return JSONResponse(status_code=status_code, content={"code": 1, "status": False, "message": error})

    try:
        payload = _build_balance_sheet_payload(body)
    except ValueError as exc:
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": str(exc)})

    header_fs_id = context_industry_id(dictionary, fs_ids)
    payload["industry_id"] = header_fs_id
    payload["industry_ids"] = fs_ids
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_balance_sheet($1)",
        params=[json.dumps(payload)],
    )
    sp_data = res.get("data") if res.get("status") else None
    if not isinstance(sp_data, dict) or sp_data.get("status") is False or sp_data.get("code") == 1:
        msg = (sp_data or {}).get("message") if isinstance(sp_data, dict) else res.get("message")
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": msg or "Unable to retrieve Balance Sheet."})

    report_data = sp_data.get("data") or {}

    company_data: dict = {"reporting_company_name": "Industry", "reporting_theme_color": "#063bea"}
    try:
        fs_res = await DatabaseHandler.execute_query(
            "SELECT id, name, street FROM industry WHERE id = $1 LIMIT 1;",
            params=[header_fs_id],
            result="one",
        )
        fs_row = fs_res.get("data") if fs_res.get("status") and isinstance(fs_res.get("data"), dict) else {}
        if fs_row.get("name"):
            company_data["reporting_company_name"] = fs_row["name"]
        if fs_row.get("street"):
            company_data["reporting_street"] = fs_row["street"]
    except Exception:
        error_logger.exception("Failed to load fuel station metadata for Client Balance Sheet PDF")

    as_of = str(report_data.get("as_of_date") or "report").replace("-", "")
    filename = f"Client_Balance_Sheet_{as_of}.pdf"

    try:
        pdf_bytes = await _render_balance_sheet_pdf_bytes(
            report_data,
            company_data,
            unfold_all=bool(body.unfold_all),
            expanded_keys=body.expanded_keys,
            panel_label="Client Accounting",
        )
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'},
        )
    except Exception as exc:
        error_logger.exception("Failed to generate Client Balance Sheet PDF")
        return JSONResponse(status_code=500, content={"code": 1, "status": False, "message": str(exc)})
