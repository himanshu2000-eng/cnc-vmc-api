"""Trial Balance report endpoints (summary, drill-down, export, print).

    POST /reports/trial-balance                -> opening/period/closing splits
    POST /reports/trial-balance/transactions   -> one account, paginated lines
    POST /reports/trial-balance/export         -> xlsx | pdf binary
    POST /reports/trial-balance/print          -> printable HTML
    POST /reports/trial-balance/filter-options -> filter dropdown payload

All accounting arithmetic lives in :mod:`services.trial_balance_service`, which
in turn reuses the General Ledger service so every figure reconciles with the GL.
Nothing here writes to the accounting tables.
"""

from __future__ import annotations

from io import BytesIO
from typing import Any, Dict, Optional

from fastapi import APIRouter, Body, Depends, Request
from fastapi.responses import HTMLResponse, JSONResponse, Response

from application.models.mobile_users import get_auth_dictionary, login_required
from services import general_ledger_service as gl
from services import trial_balance_service as tb
from services.log_service import log_api_activity

router = APIRouter()

_COLUMNS = (
    ("Account Code", "account_code", 14),
    ("Account Name", "account_name", 34),
    ("Type", "account_type", 16),
    ("Group", "account_group", 22),
    ("Opening Debit", "opening_debit", 15),
    ("Opening Credit", "opening_credit", 15),
    ("Period Debit", "period_debit", 15),
    ("Period Credit", "period_credit", 15),
    ("Closing Debit", "closing_debit", 15),
    ("Closing Credit", "closing_credit", 15),
)


def _error(message: str, status_code: int = 422) -> JSONResponse:
    return JSONResponse(
        status_code=status_code,
        content={"code": 1, "status": False, "message": message},
    )


def _guard(dictionary: Any) -> Optional[JSONResponse]:
    """Admin OR client reporting permission, enforced server-side."""
    if not dictionary:
        return _error("Authentication required.", status_code=401)
    if gl.admin_reporting_access(dictionary) or gl.client_reporting_access(dictionary):
        return None
    return _error("Access Denied.", status_code=403)


def _safe_filename(filters: Dict[str, Any], extension: str) -> str:
    stem = "trial-balance_{}_{}".format(
        filters.get("date_from") or "start",
        filters.get("date_to") or "end",
    )
    safe = "".join(ch if ch.isalnum() or ch in "-_." else "-" for ch in stem)
    return f"{safe}.{extension}"


def _html_escape(value: Any) -> str:
    text = "" if value is None else str(value)
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def _rows_html(payload: Dict[str, Any]) -> str:
    rows = payload.get("rows") or []
    body = []
    for index, row in enumerate(rows, start=1):
        cells = []
        for _label, key, _width in _COLUMNS:
            value = row.get(key)
            cells.append(f"<td>{_html_escape(value)}</td>")
        body.append(f"<tr><td>{index}</td>{''.join(cells)}</tr>")
    header = "".join(f"<th>{_html_escape(label)}</th>" for label, _k, _w in _COLUMNS)
    return f"<tr><th>#</th>{header}</tr>" + "".join(body)


def _document_html(payload: Dict[str, Any]) -> str:
    summary = payload.get("summary") or {}
    meta = payload.get("meta") or {}
    currency = payload.get("currency") or {}
    symbol = _html_escape(currency.get("symbol") or "")
    totals = "".join(
        f"<td><strong>{symbol}{_html_escape(summary.get(key))}</strong></td>"
        for key in (
            "opening_debit",
            "opening_credit",
            "period_debit",
            "period_credit",
            "closing_debit",
            "closing_credit",
        )
    )
    status = _html_escape(meta.get("validation_status") or "")
    return f"""<!doctype html>
<html><head><meta charset="utf-8"><title>Trial Balance</title>
<style>
  body {{ font-family: Arial, Helvetica, sans-serif; font-size: 11px; color: #1f2937; }}
  h1 {{ font-size: 18px; margin: 0 0 4px; }}
  .meta {{ color: #4b5563; margin-bottom: 12px; }}
  table {{ border-collapse: collapse; width: 100%; }}
  th, td {{ border: 1px solid #d1d5db; padding: 4px 6px; }}
  th {{ background: #f3f4f6; text-align: left; }}
  td {{ text-align: right; }}
  td:nth-child(-n+6) {{ text-align: left; }}
  tfoot td {{ background: #f9fafb; }}
  .badge {{ display: inline-block; padding: 2px 8px; border-radius: 10px;
            background: #dcfce7; color: #166534; font-weight: bold; }}
</style></head>
<body>
  <h1>Trial Balance</h1>
  <div class="meta">
    {_html_escape(meta.get("from_date"))} to {_html_escape(meta.get("to_date"))}
    &nbsp;|&nbsp; Scope: {_html_escape(meta.get("scope"))}
    &nbsp;|&nbsp; Status: <span class="badge">{status}</span>
    &nbsp;|&nbsp; Generated: {_html_escape(payload.get("generated_at"))}
  </div>
  <table>
    <thead>{_rows_html({"rows": []})}</thead>
    <tbody>{_rows_html({"rows": payload.get("rows") or []})[len(_rows_html({"rows": []})):]}</tbody>
    <tfoot>
      <tr><td colspan="5"><strong>Totals</strong></td>{totals}</tr>
    </tfoot>
  </table>
</body></html>"""


@router.post(
    "/reports/trial-balance",
    tags=["Trial Balance"],
    summary="Trial Balance report",
    description=(
        "Returns opening, period movement and closing debit/credit per account "
        "together with totals and opening/period/closing differences. Admin scope "
        "covers all companies allowed to the user; a client is always restricted "
        "to the server-resolved authorised companies and stations."
    ),
)
@log_api_activity("TrialBalance", "TrialBalanceSummary")
@login_required
async def get_trial_balance(
    request: Request,
    body: Dict[str, Any] = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        return await tb.get_trial_balance(dictionary, body)
    except ValueError as exc:
        return _error(str(exc), status_code=422)
    except Exception:
        tb.gl.error_logger.exception("Trial Balance summary failed")
        return _error("Unable to build the trial balance.", status_code=500)


@router.post(
    "/reports/trial-balance/transactions",
    tags=["Trial Balance"],
    summary="Trial Balance drill-down for one account",
)
@log_api_activity("TrialBalance", "TrialBalanceTransactions")
@login_required
async def get_trial_balance_transactions(
    request: Request,
    body: Dict[str, Any] = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        return await tb.get_account_transactions(dictionary, body)
    except ValueError as exc:
        return _error(str(exc), status_code=422)
    except Exception:
        tb.gl.error_logger.exception("Trial Balance transactions failed")
        return _error("Unable to load account transactions.", status_code=500)


@router.post(
    "/reports/trial-balance/filter-options",
    tags=["Trial Balance"],
    summary="Trial Balance filter options",
)
@log_api_activity("TrialBalance", "TrialBalanceFilterOptions")
@login_required
async def get_trial_balance_filter_options(
    request: Request,
    body: Dict[str, Any] = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        filters = tb.normalize_request(body)
        _scope, station_ids = await gl.resolve_scope(dictionary, filters)
        options = await gl.get_filter_options(
            station_ids,
            include_all_companies=gl.is_super_user(dictionary),
        )
        return {
            "filters": filters,
            "currency": gl.currency_payload(),
            "filter_options": options,
            "generated_at": gl.generated_at(),
        }
    except ValueError as exc:
        return _error(str(exc), status_code=422)
    except Exception:
        tb.gl.error_logger.exception("Trial Balance filter options failed")
        return _error("Unable to load filter options.", status_code=500)


async def _export_payload(dictionary: Any, body: Dict[str, Any]) -> Dict[str, Any]:
    return await tb.get_trial_balance(dictionary, body, fetch_all=True)


@router.post(
    "/reports/trial-balance/export",
    tags=["Trial Balance"],
    summary="Export Trial Balance as xlsx or pdf",
)
@log_api_activity("TrialBalance", "TrialBalanceExport")
@login_required
async def export_trial_balance(
    request: Request,
    body: Dict[str, Any] = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        fmt = str(body.get("format") or "xlsx").lower()
        if fmt not in ("xlsx", "pdf"):
            raise ValueError("format must be xlsx or pdf.")
        payload = await _export_payload(dictionary, body)
        filename = _safe_filename(payload.get("filters") or {}, fmt)
        if fmt == "xlsx":
            return Response(
                content=_xlsx_bytes(payload),
                media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                headers={"Content-Disposition": f'attachment; filename="{filename}"'},
            )
        return Response(
            content=_pdf_bytes(payload),
            media_type="application/pdf",
            headers={"Content-Disposition": f'attachment; filename="{filename}"'},
        )
    except ValueError as exc:
        return _error(str(exc), status_code=422)
    except Exception:
        tb.gl.error_logger.exception("Trial Balance export failed")
        return _error("Unable to export the trial balance.", status_code=500)


@router.post(
    "/reports/trial-balance/print",
    tags=["Trial Balance"],
    summary="Printable Trial Balance HTML",
    response_class=HTMLResponse,
)
@log_api_activity("TrialBalance", "TrialBalancePrint")
@login_required
async def print_trial_balance(
    request: Request,
    body: Dict[str, Any] = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        payload = await _export_payload(dictionary, body)
        return HTMLResponse(content=_document_html(payload))
    except ValueError as exc:
        return _error(str(exc), status_code=422)
    except Exception:
        tb.gl.error_logger.exception("Trial Balance print failed")
        return _error("Unable to print the trial balance.", status_code=500)


def _xlsx_bytes(payload: Dict[str, Any]) -> bytes:
    from openpyxl import Workbook
    from openpyxl.styles import Font

    workbook = Workbook()
    sheet = workbook.active
    sheet.title = "Trial Balance"
    meta = payload.get("meta") or {}
    currency = payload.get("currency") or {}
    symbol = currency.get("symbol") or ""

    sheet.append(["Trial Balance"])
    sheet["A1"].font = Font(bold=True, size=14)
    sheet.append([
        f"{meta.get('from_date')} to {meta.get('to_date')}",
        f"Scope: {meta.get('scope')}",
        f"Status: {meta.get('validation_status')}",
    ])
    sheet.append([])
    sheet.append(["#"] + [label for label, _key, _width in _COLUMNS])
    for index, row in enumerate(payload.get("rows") or [], start=1):
        sheet.append([index] + [row.get(key) for _label, key, _width in _COLUMNS])

    summary = payload.get("summary") or {}
    sheet.append([])
    sheet.append(
        ["", "Totals", "", "", ""]
        + [f"{symbol}{summary.get(key)}" for key in (
            "opening_debit",
            "opening_credit",
            "period_debit",
            "period_credit",
            "closing_debit",
            "closing_credit",
        )]
    )
    for column, width in zip("ABCDEFGHIJKL", (6, 14, 36, 16, 22, 16, 16, 14, 14, 14, 14, 14)):
        sheet.column_dimensions[column].width = width

    stream = BytesIO()
    workbook.save(stream)
    return stream.getvalue()


def _pdf_bytes(payload: Dict[str, Any]) -> bytes:
    from weasyprint import HTML

    return HTML(string=_document_html(payload)).write_pdf()
