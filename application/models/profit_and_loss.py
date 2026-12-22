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
from application.models.balance_sheet import (
    _format_currency,
    _format_ddmmyyyy,
    _has_admin_reporting_access,
    _has_client_reporting_access,
    _validate_iso_date,
)
from application.models.mobile_users import admin_login_required, get_auth_dictionary, login_required
from application.models.report_station_filter import (
    context_industry_id,
    resolve_client_industry_ids,
)
from application.schemas.request.profit_and_loss import (
    GetAdminProfitAndLossAccountItemsRequest,
    GetAdminProfitAndLossRequest,
    GetClientProfitAndLossAccountItemsRequest,
    GetClientProfitAndLossRequest,
    PrintAdminProfitAndLossRequest,
    PrintClientProfitAndLossRequest,
)
from config import filestore_url
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity

error_logger = logging.getLogger(__name__)
router = APIRouter()


def _build_pnl_payload(body: GetClientProfitAndLossRequest, fs_id: Optional[int] = None) -> dict:
    from_date = _validate_iso_date(body.from_date, "from_date")
    to_date = _validate_iso_date(body.to_date, "to_date")
    if from_date and to_date and from_date > to_date:
        raise ValueError("from_date cannot be after to_date.")

    comp_periods: Optional[List[Dict[str, str]]] = None
    if body.comparison_periods is not None:
        if len(body.comparison_periods) > 5:
            raise ValueError("A maximum of 5 comparison periods is supported.")
        comp_periods = []
        for p in body.comparison_periods:
            cf = _validate_iso_date(p.from_date, "comparison_periods.from_date") or ""
            ct = _validate_iso_date(p.to_date, "comparison_periods.to_date") or ""
            if cf > ct:
                raise ValueError("Comparison period from_date cannot be after to_date.")
            item: Dict[str, str] = {"from_date": cf, "to_date": ct}
            if p.label and p.label.strip():
                item["label"] = p.label.strip()
            comp_periods.append(item)

    payload: Dict[str, Any] = {
        "include_unposted": bool(body.include_unposted),
        "hide_zero_lines": bool(body.hide_zero_lines),
    }
    if fs_id is not None:
        payload["industry_id"] = fs_id
    if from_date:
        payload["from_date"] = from_date
    if to_date:
        payload["to_date"] = to_date
    if comp_periods is not None:
        payload["comparison_periods"] = comp_periods
    return payload


def _build_pnl_drilldown_payload(
    body: GetClientProfitAndLossAccountItemsRequest,
    fs_id: Optional[int] = None,
) -> dict:
    from_date = _validate_iso_date(body.from_date, "from_date")
    to_date = _validate_iso_date(body.to_date, "to_date")
    if from_date and to_date and from_date > to_date:
        raise ValueError("from_date cannot be after to_date.")

    payload: Dict[str, Any] = {
        "account_id": body.account_id,
        "include_unposted": bool(body.include_unposted),
        "limit": int(body.limit),
        "offset": int(body.offset),
    }
    if fs_id is not None:
        payload["industry_id"] = fs_id
    if from_date:
        payload["from_date"] = from_date
    if to_date:
        payload["to_date"] = to_date
    return payload


def _render_pnl_pdf_html(
    report: dict,
    entity: dict,
    *,
    unfold_all: bool = True,
    expanded_keys: Optional[List[str]] = None,
    panel_label: str = "Client Accounting",
) -> str:
    company_name = str(
        entity.get("reporting_name") or entity.get("name") or ("Admin" if "Admin" in panel_label else "Industry")
    ).strip()
    street_parts = [
        str(entity.get("reporting_street") or entity.get("street") or "").strip(),
        ", ".join(
            p
            for p in [
                str(entity.get("reporting_city_name") or "").strip(),
                str(entity.get("reporting_state_name") or "").strip(),
                str(entity.get("reporting_pincode") or "").strip(),
            ]
            if p
        ),
        str(entity.get("reporting_country_name") or "").strip(),
    ]
    street = " · ".join(p for p in street_parts if p)
    theme_color = "#063bea"

    columns = report.get("columns") or []
    rows = report.get("rows") or []
    expanded_set = set(expanded_keys or [])
    from_date = str(report.get("from_date") or "")
    to_date = str(report.get("to_date") or "")
    include_unposted = bool(report.get("include_unposted"))

    col_headers_html = "".join(
        f'<th class="num-col">{html_escape(str(col.get("label") or "Balance"))}</th>'
        for col in columns
    )

    body_rows_html: List[str] = []
    for row in rows:
        row_type = row.get("row_type") or ""
        row_key = str(row.get("key") or "")
        label = html_escape(str(row.get("label") or ""))
        level = int(row.get("level") or 0)
        values = row.get("values") or []
        accounts = row.get("accounts") or []

        cells = []
        for v in values:
            num = float(v or 0.0)
            cls = "num-col"
            if abs(num) < 0.005:
                cls += " is-zero"
            elif num < 0:
                cls += " is-negative"
            cells.append(f'<td class="{cls}">{html_escape(_format_currency(num))}</td>')

        body_rows_html.append(
            f'<tr class="row-{html_escape(row_type)} level-{level}">'
            f'<td class="label-col indent-{level}">{label}</td>'
            f'{"".join(cells)}'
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
            f"{'entry' if cnt == 1 else 'entries'} within this period."
            f"</div>"
        )

    period_display = f"{_format_ddmmyyyy(from_date)} to {_format_ddmmyyyy(to_date)}"
    return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>Profit &amp; Loss Statement</title>
  <style>
    @page {{ size: A4; margin: 14mm 12mm; }}
    * {{ box-sizing: border-box; }}
    body {{ font-family: 'Segoe UI', Arial, sans-serif; color: #0f172a; margin: 0; font-size: 10px; }}
    .report-header {{
      display: flex; justify-content: space-between; align-items: flex-start;
      padding-bottom: 10px; border-bottom: 2px solid {theme_color}; margin-bottom: 10px;
    }}
    .company-name {{ font-size: 15px; font-weight: 700; color: {theme_color}; }}
    .company-address {{ font-size: 9px; color: #475569; margin-top: 2px; }}
    .title-block {{ text-align: right; }}
    .report-title {{ font-size: 16px; font-weight: 800; color: #0a2744; }}
    .report-meta {{ font-size: 9px; color: #475569; margin-top: 2px; }}
    .notice-banner {{
      padding: 6px 10px; margin-bottom: 8px; border-radius: 5px;
      background: #eff6ff; border: 1px solid #bfdbfe; color: #1e3a8a; font-size: 9px;
    }}
    table.pnl-table {{ width: 100%; border-collapse: collapse; margin-top: 4px; }}
    table.pnl-table thead th {{
      background: #f1f5f9; color: #0f172a; font-weight: 700; font-size: 9px;
      padding: 7px 8px; border-bottom: 2px solid #cbd5e1; text-align: left;
    }}
    table.pnl-table thead th.num-col {{ text-align: right; }}
    table.pnl-table td {{ padding: 5px 8px; border-bottom: 1px solid #e2e8f0; }}
    .num-col {{ text-align: right; font-variant-numeric: tabular-nums; white-space: nowrap; }}
    .is-zero {{ color: #94a3b8; }}
    .is-negative {{ color: #dc2626; }}
    .row-account_group td {{ font-weight: 700; background: #f8fafc; }}
    .row-subtotal td {{ font-weight: 700; background: #ffffff; border-top: 1px solid #94a3b8; }}
    .row-grand_total td {{
      font-weight: 800; font-size: 10.5px; color: {theme_color};
      background: #eff6ff; border-top: 2px solid {theme_color}; border-bottom: 2px solid {theme_color};
      padding: 7px 8px;
    }}
    .row-account td {{ font-size: 9px; color: #334155; }}
    .indent-0 {{ padding-left: 8px !important; }}
    .indent-1 {{ padding-left: 22px !important; }}
    .indent-2 {{ padding-left: 36px !important; }}
    .report-footer {{
      margin-top: 14px; font-size: 8.5px; color: #64748b;
      display: flex; justify-content: space-between;
    }}
  </style>
</head>
<body>
  <header class="report-header">
    <div>
      <div class="company-name">{html_escape(company_name)}</div>
      {f'<div class="company-address">{html_escape(street)}</div>' if street else ''}
    </div>
    <div class="title-block">
      <div class="report-title">Profit &amp; Loss Statement</div>
      <div class="report-meta">
        {"All Entries (incl. Drafts)" if include_unposted else "Posted Entries Only"} · Accrual Basis · {html_escape(period_display)}
      </div>
    </div>
  </header>
  {unposted_note}
  <table class="pnl-table">
    <thead>
      <tr>
        <th>Category / Account</th>
        {col_headers_html}
      </tr>
    </thead>
    <tbody>
      {"".join(body_rows_html)}
    </tbody>
  </table>
  <footer class="report-footer">
    <span>Generated from Industry ERP ({html_escape(panel_label)})</span>
    <span>Period: {html_escape(period_display)}</span>
  </footer>
</body>
</html>"""


async def _render_pnl_pdf_bytes(
    report: dict,
    entity: dict,
    *,
    unfold_all: bool,
    expanded_keys: Optional[List[str]],
    panel_label: str,
) -> bytes:
    html_doc = _render_pnl_pdf_html(
        report,
        entity,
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
    "/get-admin-profit-and-loss",
    tags=["Admin Reporting"],
    summary="Get Admin Profit and Loss Report",
    description="Returns the Odoo 20-structured Profit and Loss (Income Statement) for Admin Accounting.",
)
@log_api_activity("ProfitAndLoss", "GetAdminProfitAndLoss")
@admin_login_required
async def get_admin_profit_and_loss(
    request: Request,
    body: GetAdminProfitAndLossRequest = Body(default=GetAdminProfitAndLossRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_admin_reporting_access(dictionary):
        return {"code": 1, "status": False, "message": "Access Denied."}

    try:
        payload = _build_pnl_payload(body)
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_profit_and_loss($1)",
        params=[json.dumps(payload)],
    )
    if res.get("status") and isinstance(res.get("data"), dict):
        return res["data"]
    return {
        "code": 1,
        "status": False,
        "message": res.get("message", "Unable to retrieve Profit and Loss report."),
    }


@router.post(
    "/get-admin-profit-and-loss-account-items",
    tags=["Admin Reporting"],
    summary="Get Admin Profit and Loss Account Drilldown Items",
    description="Returns journal items contributing to an Income/Expense/COGS account in the Admin Profit & Loss report.",
)
@log_api_activity("ProfitAndLoss", "GetAdminProfitAndLossAccountItems")
@admin_login_required
async def get_admin_profit_and_loss_account_items(
    request: Request,
    body: GetAdminProfitAndLossAccountItemsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_admin_reporting_access(dictionary):
        return {"code": 1, "status": False, "message": "Access Denied."}

    try:
        payload = _build_pnl_drilldown_payload(body)
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_profit_and_loss_account_items($1)",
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
    "/print-admin-profit-and-loss-report",
    tags=["Admin Reporting"],
    summary="Print Admin Profit and Loss PDF",
    description="Generates a PDF version of the Admin Profit and Loss report.",
)
@log_api_activity("ProfitAndLoss", "PrintAdminProfitAndLossReport")
@admin_login_required
async def print_admin_profit_and_loss_report(
    request: Request,
    body: PrintAdminProfitAndLossRequest = Body(default=PrintAdminProfitAndLossRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not _has_admin_reporting_access(dictionary):
        return JSONResponse(status_code=403, content={"code": 1, "status": False, "message": "Access Denied."})

    try:
        payload = _build_pnl_payload(body)
    except ValueError as exc:
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": str(exc)})

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_profit_and_loss($1)",
        params=[json.dumps(payload)],
    )
    sp_data = res.get("data") if res.get("status") else None
    if not isinstance(sp_data, dict) or sp_data.get("status") is False or sp_data.get("code") == 1:
        msg = (sp_data or {}).get("message") if isinstance(sp_data, dict) else res.get("message")
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": msg or "Unable to retrieve Profit and Loss."})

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
        error_logger.exception("Failed to load admin reporting metadata for Profit and Loss PDF")

    from_s = str(report_data.get("from_date") or "").replace("-", "")
    to_s = str(report_data.get("to_date") or "").replace("-", "")
    filename = f"Admin_Profit_And_Loss_{from_s}_{to_s}.pdf"

    try:
        pdf_bytes = await _render_pnl_pdf_bytes(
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
        error_logger.exception("Failed to generate Admin Profit and Loss PDF")
        return JSONResponse(status_code=500, content={"code": 1, "status": False, "message": str(exc)})


@router.post(
    "/get-client-profit-and-loss",
    tags=["Client Reporting"],
    summary="Get Client Profit and Loss Report",
    description="Returns the Odoo 20-structured Profit and Loss (Income Statement) for the authenticated Industry.",
)
@log_api_activity("ProfitAndLoss", "GetClientProfitAndLoss")
@login_required
async def get_client_profit_and_loss(
    request: Request,
    body: GetClientProfitAndLossRequest = Body(default=GetClientProfitAndLossRequest()),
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
        payload = _build_pnl_payload(body, context_industry_id(dictionary, fs_ids))
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}
    payload["industry_ids"] = fs_ids

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_profit_and_loss($1)",
        params=[json.dumps(payload)],
    )
    if res.get("status") and isinstance(res.get("data"), dict):
        return res["data"]
    return {
        "code": 1,
        "status": False,
        "message": res.get("message", "Unable to retrieve Profit and Loss report."),
    }


@router.post(
    "/get-client-profit-and-loss-account-items",
    tags=["Client Reporting"],
    summary="Get Client Profit and Loss Account Drilldown Items",
    description="Returns journal items contributing to an Income/Expense/COGS account in the Client Profit & Loss report.",
)
@log_api_activity("ProfitAndLoss", "GetClientProfitAndLossAccountItems")
@login_required
async def get_client_profit_and_loss_account_items(
    request: Request,
    body: GetClientProfitAndLossAccountItemsRequest = Body(...),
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
        payload = _build_pnl_drilldown_payload(body, context_industry_id(dictionary, fs_ids))
    except ValueError as exc:
        return {"code": 1, "status": False, "message": str(exc)}
    payload["industry_ids"] = fs_ids

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_profit_and_loss_account_items($1)",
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
    "/print-client-profit-and-loss-report",
    tags=["Client Reporting"],
    summary="Print Client Profit and Loss PDF",
    description="Generates a PDF version of the Client Profit and Loss report.",
)
@log_api_activity("ProfitAndLoss", "PrintClientProfitAndLossReport")
@login_required
async def print_client_profit_and_loss_report(
    request: Request,
    body: PrintClientProfitAndLossRequest = Body(default=PrintClientProfitAndLossRequest()),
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

    header_fs_id = context_industry_id(dictionary, fs_ids)
    try:
        payload = _build_pnl_payload(body, header_fs_id)
    except ValueError as exc:
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": str(exc)})
    payload["industry_ids"] = fs_ids

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_profit_and_loss($1)",
        params=[json.dumps(payload)],
    )
    sp_data = res.get("data") if res.get("status") else None
    if not isinstance(sp_data, dict) or sp_data.get("status") is False or sp_data.get("code") == 1:
        msg = (sp_data or {}).get("message") if isinstance(sp_data, dict) else res.get("message")
        return JSONResponse(status_code=400, content={"code": 1, "status": False, "message": msg or "Unable to retrieve Profit and Loss."})

    report_data = sp_data.get("data") or {}
    station_data: dict = {"name": "Industry"}
    try:
        fs_res = await DatabaseHandler.execute_query(
            "SELECT id, name, street FROM industry WHERE id = $1 LIMIT 1;",
            params=[header_fs_id],
            result="one",
        )
        if fs_res.get("status") and isinstance(fs_res.get("data"), dict):
            station_data = fs_res["data"]
    except Exception:
        error_logger.exception("Failed to load station metadata for Profit and Loss PDF")

    from_s = str(report_data.get("from_date") or "").replace("-", "")
    to_s = str(report_data.get("to_date") or "").replace("-", "")
    filename = f"Client_Profit_And_Loss_{from_s}_{to_s}.pdf"

    try:
        pdf_bytes = await _render_pnl_pdf_bytes(
            report_data,
            station_data,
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
        error_logger.exception("Failed to generate Client Profit and Loss PDF")
        return JSONResponse(status_code=500, content={"code": 1, "status": False, "message": str(exc)})
