"""General Ledger report endpoints (account summary, transactions, export).

API style note
--------------
This project exposes reports over ``POST`` (report filters are structured JSON
bodies instead of query strings), so the General Ledger report follows the same
convention rather than ``GET``.  The three endpoints share one guard and one
scope resolver:

    POST /reports/general-ledger              -> account summary
    POST /reports/general-ledger/transactions -> one account, paginated lines
    POST /reports/general-ledger/export       -> xlsx | pdf binary

All numbers come from :mod:`services.general_ledger_service`; this module only
validates the request, authorises the scope and renders the export artefacts.
Nothing here writes to the accounting tables.
"""

from __future__ import annotations

import os
import shutil
import tempfile
from datetime import datetime, timezone
from html import escape as html_escape
from typing import Any, Dict, List, Optional

from fastapi import APIRouter, Body, Depends, Request
from fastapi.responses import FileResponse, JSONResponse
from starlette.background import BackgroundTask
from starlette.concurrency import run_in_threadpool

from application.models.mobile_users import get_auth_dictionary, login_required
from application.schemas.request.general_ledger import (
    GeneralLedgerExportRequest,
    GeneralLedgerFilterRequest,
    GeneralLedgerTransactionsRequest,
)
from services import general_ledger_service as gl
from services.log_service import log_api_activity

router = APIRouter()

_AMOUNT_FORMAT = "#,##0.00"

_TXN_COLUMNS = (
    ("Date", 11),
    ("Journal", 18),
    ("Move", 16),
    ("Partner", 22),
    ("Label", 34),
    ("Debit", 14),
    ("Credit", 14),
    ("Balance", 15),
)


# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------
def _error(message: str, status_code: int = 200) -> JSONResponse:
    return JSONResponse(status_code=status_code, content={"code": 1, "status": False, "message": message})


def _guard(dictionary: Any) -> Optional[JSONResponse]:
    """Admin OR client reporting permission, enforced server-side."""
    if gl.admin_reporting_access(dictionary) or gl.client_reporting_access(dictionary):
        return None
    return _error("Access Denied.", status_code=403)


async def _resolve(body: Dict[str, Any], dictionary: Any):
    """Validate + authorise; returns (filters, scope, station_ids).

    ``account_types`` accepts account_type IDs (the UI) and/or codes (API
    clients); both are validated against ``account_type`` and the applied
    filter is echoed back as a list of codes.
    """
    filters = gl.normalize_filters(body)
    scope, station_ids = await gl.resolve_scope(dictionary, filters)
    filters["account_types"] = await gl.resolve_account_types(filters.get("account_types"))
    account_ids = list(filters.get("account_ids") or [])
    account_id = body.get("account_id")
    if account_id is not None:
        account_id = gl._positive_int(account_id, "account_id")
        if account_id not in account_ids:
            account_ids.append(account_id)
    await gl.validate_account_ids(account_ids or None)
    if account_ids:
        filters["account_ids"] = account_ids
    return filters, scope, station_ids


def _safe_filename(filters: Dict[str, Any], scope: str, extension: str) -> str:
    stem = "general-ledger_{}_{}_{}".format(
        filters["date_from"], filters["date_to"], scope
    )
    safe = "".join(ch if ch.isalnum() or ch in "-_." else "-" for ch in stem)
    return f"{safe}.{extension}"


def _amount(value: Any) -> float:
    """Float only at the spreadsheet / HTML boundary, never for arithmetic."""
    return float(gl.to_decimal(value))


def _format_money(value: Any) -> str:
    return f"{gl.currency_payload()['symbol']}{_amount(value):,.2f}"


# ---------------------------------------------------------------------------
# Streaming export writers (bounded memory)
# ---------------------------------------------------------------------------
# Both writers consume ``gl.iter_export_chunks()`` exactly once and write the
# artefact row by row into an open file handle.  The router never materialises
# the filtered ledger (nor even a list of account sections) in memory: only the
# account section currently being written is alive.
_XLSX_MEDIA_TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

_PDF_STYLE = """
@page {
  size: A4 landscape;
  margin: 12mm 10mm 14mm 10mm;
  @bottom-center { content: "Page " counter(page) " of " counter(pages);
                   font-size: 8pt; color: #64748b; }
}
body { font-family: "DejaVu Sans", Arial, sans-serif; font-size: 8.5pt; color: #0f172a; }
h1 { font-size: 15pt; color: #063bea; margin: 0 0 4px 0; }
p.meta { font-size: 8pt; color: #334155; margin: 0 0 2px 0; }
table.ledger { width: 100%; border-collapse: collapse; margin-top: 8px; }
table.ledger thead { display: table-header-group; }
table.ledger th { background: #063bea; color: #ffffff; text-align: left;
                  padding: 3px 4px; font-size: 8pt; }
table.ledger td { padding: 2px 4px; border-bottom: 0.5px solid #cbd5e1; vertical-align: top; }
table.ledger td.num, table.ledger th.num { text-align: right; white-space: nowrap; }
tr.acc td { background: #e2e8f0; font-weight: bold; }
tr.total td { background: #f1f5f9; font-weight: bold; }
tr { page-break-inside: avoid; }
table.totals { width: 100%; border-collapse: collapse; margin-top: 10px; }
table.totals td { padding: 3px 4px; border-top: 1px solid #94a3b8; }
table.totals td.num { text-align: right; font-weight: bold; }
footer.report-footer { margin-top: 10px; font-size: 7.5pt; color: #475569; }
"""


def _excel_date(value: Any) -> Any:
    """Real ``datetime.date`` cell value when possible (Excel date formatting)."""
    try:
        return datetime.strptime(str(value), "%Y-%m-%d").date()
    except (TypeError, ValueError):
        return value


def _xlsx_amount(value: Any) -> Optional[float]:
    """Float only at the spreadsheet boundary; ``None`` keeps empty cells empty."""
    if value is None:
        return None
    return _amount(value)


async def _write_xlsx_stream(handle: Any, meta: Dict[str, Any], sections: Any) -> int:
    """Stream one xlsx workbook into ``handle`` (openpyxl write-only workbook).

    ``sections`` is the running ``gl.iter_export_sections`` async iterator, not a
    list: each account section is written and released before the next one is
    pulled from the database.  Returns the number of account sections written.
    """
    from openpyxl import Workbook
    from openpyxl.cell import WriteOnlyCell
    from openpyxl.styles import Alignment, Border, Font, PatternFill, Side

    currency = meta["currency"]
    filters = meta["filters"]
    company = meta.get("company") or {}
    totals = meta["totals"]

    title_font = Font(bold=True, size=14, color="094E90")
    sub_font = Font(bold=True, size=11)
    header_font = Font(bold=True, color="FFFFFF")
    header_fill = PatternFill("solid", fgColor="094E90")
    group_fill = PatternFill("solid", fgColor="E2E8F0")
    total_fill = PatternFill("solid", fgColor="F1F5F9")
    thin = Side(style="thin", color="CBD5E1")
    border = Border(bottom=thin)
    right = Alignment(horizontal="right")

    workbook = Workbook(write_only=True)
    sheet = workbook.create_sheet("General Ledger")
    for width, letter in zip((18, 18, 34, 28, 40, 14, 14, 16), "ABCDEFGH"):
        sheet.column_dimensions[letter].width = width

    def append_row(
        values: Any,
        *,
        font: Any = None,
        fill: Any = None,
        money: Any = (),
        date_column: Optional[int] = None,
    ) -> None:
        row = []
        for index, value in enumerate(values, start=1):
            cell = WriteOnlyCell(sheet, value=value)
            if font is not None:
                cell.font = font
            if fill is not None:
                cell.fill = fill
            if index in money:
                cell.number_format = _AMOUNT_FORMAT
                cell.alignment = right
            elif date_column is not None and index == date_column:
                cell.number_format = "yyyy-mm-dd"
            elif index <= 5:
                cell.border = border
            row.append(cell)
        sheet.append(row)

    append_row(["General Ledger"], font=title_font)
    append_row([f"Company: {company.get('company_label', 'Nexora ERP')}"])
    append_row([f"Industry: {company.get('station_label', 'All Industries')}"])
    append_row([f"Period: {filters['date_from']} to {filters['date_to']} (inclusive)"])
    append_row([f"Scope: {meta['scope']} | Currency: {currency['code']} ({currency['precision']} dp)"])
    append_row([
        "Filters: "
        f"company_id={filters.get('company_id')} | station_ids={filters.get('industry_ids')} | "
        f"account_ids={filters.get('account_ids')} | account_types={filters.get('account_types')} | "
        f"journal_ids={filters.get('journal_ids')} | partner_ids={filters.get('partner_ids')} | "
        f"include_draft={filters.get('include_draft')} | search={filters.get('search')}"
    ])
    append_row([f"Generated at: {meta['generated_at']}"])
    append_row([])
    append_row(
        ["Account", "Date", "Journal", "Move", "Partner / Label", "Debit", "Credit", "Balance"],
        font=header_font,
        fill=header_fill,
    )
    sheet.freeze_panes = "A10"

    accounts = 0
    async for event in sections:
        kind = event["kind"]
        if kind == "account_start":
            account = event["account"]
            accounts += 1
            append_row(
                [
                    f"{account['account_code']} - {account['account_name']}",
                    f"Type: {account['account_type'] or '-'}",
                ],
                font=sub_font,
                fill=group_fill,
            )
            append_row(
                ["Opening Balance", None, None, None, "Balance brought forward", None, None,
                 _xlsx_amount(account["opening_balance"])],
                money=(6, 7, 8),
            )
        elif kind == "lines":
            account = event["account"]
            for line in event["lines"]:
                partner = line["partner_name"] or ""
                label = line["label"] or ""
                append_row(
                    [
                        account["account_code"],
                        _excel_date(line["date"]),
                        line["journal_name"] or line["journal_code"] or "",
                        line["move_name"] or "",
                        f"{partner} - {label}".strip(" -") if partner or label else "",
                        _xlsx_amount(line["debit"]),
                        _xlsx_amount(line["credit"]),
                        _xlsx_amount(line["running_balance"]),
                    ],
                    money=(6, 7, 8),
                    date_column=2,
                )
        elif kind == "account_end":
            account = event["account"]
            append_row(
                ["Period Total", None, None, None, None,
                 _xlsx_amount(account["period_debit"]), _xlsx_amount(account["period_credit"]),
                 _xlsx_amount(account["net_movement"])],
                font=sub_font,
                fill=total_fill,
                money=(6, 7, 8),
            )
            append_row(
                ["Closing Balance", None, None, None, "Balance carried forward", None, None,
                 _xlsx_amount(account["closing_balance"])],
                font=sub_font,
                money=(6, 7, 8),
            )
            append_row([])

    append_row(
        ["Grand Total", None, None, None, None,
         _xlsx_amount(totals["period_debit"]), _xlsx_amount(totals["period_credit"]),
         _xlsx_amount(totals["closing_balance"])],
        font=sub_font,
        fill=total_fill,
        money=(6, 7, 8),
    )
    append_row(
        ["Opening Total", None, None, None, None, None, None,
         _xlsx_amount(totals["opening_balance"])],
        money=(6, 7, 8),
    )
    workbook.save(handle)
    return accounts


async def _write_pdf_html_stream(handle: Any, meta: Dict[str, Any], sections: Any) -> int:
    """Stream the HTML document into ``handle`` account by account.

    WeasyPrint later reads this temp file (no giant HTML string is kept in
    Python memory).  Repeated table headers (``thead`` + ``display:
    table-header-group``) and CSS ``@page`` page counters are preserved.
    """
    currency = meta["currency"]
    filters = meta["filters"]
    company = meta.get("company") or {}
    totals = meta["totals"]
    write = handle.write

    title = f"General Ledger {filters['date_from']} to {filters['date_to']}"
    write('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">')
    write(f"<title>{html_escape(title)}</title><style>{_PDF_STYLE}</style></head><body>")
    write(f"<h1>{html_escape(title)}</h1>")
    write(
        '<p class="meta">Company: '
        f"{html_escape(str(company.get('company_label', 'Nexora ERP')))}"
        " &nbsp;|&nbsp; Fuel station: "
        f"{html_escape(str(company.get('station_label', 'All Industries')))}"
        " &nbsp;|&nbsp; Scope: "
        f"{html_escape(str(meta['scope']))}"
        "</p>"
    )
    write(
        '<p class="meta">Currency: '
        f"{html_escape(str(currency['code']))} ({html_escape(str(currency['precision']))} dp)"
        " &nbsp;|&nbsp; Filters: "
        f"company_id={html_escape(str(filters.get('company_id')))}"
        f", stations={html_escape(str(filters.get('industry_ids')))}"
        f", accounts={html_escape(str(filters.get('account_ids')))}"
        f", types={html_escape(str(filters.get('account_types')))}"
        f", journals={html_escape(str(filters.get('journal_ids')))}"
        f", partners={html_escape(str(filters.get('partner_ids')))}"
        f", include_draft={html_escape(str(filters.get('include_draft')))}"
        f", search={html_escape(str(filters.get('search')))}"
        "</p>"
    )
    write(f'<p class="meta">Generated at: {html_escape(str(meta["generated_at"]))}</p>')
    write(
        '<table class="ledger"><thead><tr><th>Account</th><th>Date</th><th>Journal</th>'
        '<th>Move</th><th>Partner / Label</th><th class="num">Debit</th>'
        '<th class="num">Credit</th><th class="num">Balance</th></tr></thead><tbody>'
    )

    accounts = 0
    async for event in sections:
        kind = event["kind"]
        if kind == "account_start":
            account = event["account"]
            accounts += 1
            label = (
                f"{html_escape(str(account['account_code']))} - "
                f"{html_escape(str(account['account_name']))}"
                f" [{html_escape(str(account['account_type'] or '-'))}]"
            )
            write(f'<tr class="acc"><td colspan="8">{label}</td></tr>')
            write(
                '<tr><td>Opening Balance</td><td></td><td></td><td></td>'
                '<td>Balance brought forward</td><td class="num"></td><td class="num"></td>'
                f'<td class="num">{html_escape(str(account["opening_balance"]))}</td></tr>'
            )
        elif kind == "lines":
            account = event["account"]
            for line in event["lines"]:
                partner = line["partner_name"] or ""
                line_label = line["label"] or ""
                combined = (
                    f"{partner} - {line_label}".strip(" -") if partner or line_label else ""
                )
                write(
                    "<tr>"
                    f"<td>{html_escape(str(account['account_code']))}</td>"
                    f"<td>{html_escape(str(line['date']))}</td>"
                    f"<td>{html_escape(str(line['journal_name'] or line['journal_code'] or ''))}</td>"
                    f"<td>{html_escape(str(line['move_name'] or ''))}</td>"
                    f"<td>{html_escape(combined)}</td>"
                    f'<td class="num">{html_escape(str(line["debit"]))}</td>'
                    f'<td class="num">{html_escape(str(line["credit"]))}</td>'
                    f'<td class="num">{html_escape(str(line["running_balance"]))}</td>'
                    "</tr>"
                )
        elif kind == "account_end":
            account = event["account"]
            write(
                '<tr class="total"><td>Period Total</td><td></td><td></td><td></td>'
                "<td>Period movement</td>"
                f'<td class="num">{html_escape(str(account["period_debit"]))}</td>'
                f'<td class="num">{html_escape(str(account["period_credit"]))}</td>'
                f'<td class="num">{html_escape(str(account["net_movement"]))}</td></tr>'
            )
            write(
                '<tr class="total"><td>Closing Balance</td><td></td><td></td><td></td>'
                '<td>Balance carried forward</td><td class="num"></td><td class="num"></td>'
                f'<td class="num">{html_escape(str(account["closing_balance"]))}</td></tr>'
            )

    write("</tbody></table>")
    write(
        '<table class="totals"><tbody>'
        "<tr><td>Grand total - debit</td>"
        f'<td class="num">{html_escape(str(totals["period_debit"]))}</td></tr>'
        "<tr><td>Grand total - credit</td>"
        f'<td class="num">{html_escape(str(totals["period_credit"]))}</td></tr>'
        "<tr><td>Grand total - net movement</td>"
        f'<td class="num">{html_escape(str(totals["net_movement"]))}</td></tr>'
        "<tr><td>Grand total - closing balance</td>"
        f'<td class="num">{html_escape(str(totals["closing_balance"]))}</td></tr>'
        "<tr><td>Accounts / journal items</td>"
        f'<td class="num">{html_escape(str(totals["account_count"]))} / '
        f'{html_escape(str(totals["transaction_count"]))}</td></tr>'
        "</tbody></table>"
    )
    write(
        '<footer class="report-footer">'
        f"Amounts in {html_escape(str(currency['code']))} with "
        f"{html_escape(str(currency['precision']))} decimals. "
        "Single-currency system: no foreign-currency columns exist, no conversion is applied."
        "</footer></body></html>"
    )
    return accounts


def _render_pdf_file(html_path: str, pdf_path: str) -> None:
    """Render the streamed HTML temp file to a PDF temp file (WeasyPrint)."""
    try:
        import weasyprint
    except ModuleNotFoundError as exc:
        raise RuntimeError(
            "WeasyPrint is not installed in the Python environment. "
            "Please ensure 'weasyprint' in requirements.txt is installed via pip."
        ) from exc
    try:
        weasyprint.HTML(filename=html_path).write_pdf(target=pdf_path)
    except Exception as exc:
        raise RuntimeError(f"WeasyPrint PDF rendering failed: {exc}") from exc


def _cleanup_export_dir(path: str) -> None:
    """Background task: remove the temporary export directory after the response."""
    shutil.rmtree(path, ignore_errors=True)


# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------
@router.post(
    "/reports/general-ledger",
    tags=["General Ledger"],
    summary="General Ledger account summary",
    description=(
        "Returns opening / period movement / closing per account together with totals. "
        "Admin scope (no station filter) reports moves with industry_id IS NULL; a client "
        "is always restricted to the server-resolved authorised stations."
    ),
)
@log_api_activity("GeneralLedger", "GeneralLedgerSummary")
@login_required
async def get_general_ledger_summary(
    request: Request,
    body: GeneralLedgerFilterRequest = Body(default=GeneralLedgerFilterRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        filters, scope, station_ids = await _resolve(body.model_dump(exclude_none=True), dictionary)
        data = await gl.get_account_summary(filters, station_ids)
        data["filter_options"] = await gl.get_filter_options(
            station_ids, include_all_companies=gl.is_super_user(dictionary)
        )
        context = await gl.get_company_context(station_ids, filters.get("company_id"))
        data["company_name"] = context.get("company_name")
        data["industry_names"] = context.get("industry_names") or []
        data["scope"] = scope
    except ValueError as exc:
        return _error(str(exc))
    except RuntimeError as exc:
        return _error(str(exc))
    except Exception:
        gl.error_logger.exception("General Ledger summary failed")
        return _error("Unable to build the General Ledger summary.")
    return {"code": 0, "status": True, "data": data}


@router.post(
    "/reports/general-ledger/transactions",
    tags=["General Ledger"],
    summary="General Ledger account transactions",
    description=(
        "Returns one account's paginated journal items. The running balance is calculated in "
        "SQL across the full filtered set before LIMIT/OFFSET, so consecutive pages continue "
        "seamlessly."
    ),
)
@log_api_activity("GeneralLedger", "GeneralLedgerTransactions")
@login_required
async def get_general_ledger_transactions(
    request: Request,
    body: GeneralLedgerTransactionsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    try:
        payload = body.model_dump(exclude_none=True)
        account_id = gl._positive_int(payload.get("account_id"), "account_id")
        if not account_id:
            raise ValueError("account_id is required and must be a positive integer.")
        page, page_size = gl.normalize_pagination(payload)
        filters, _scope, station_ids = await _resolve(payload, dictionary)
        await gl.fetch_account_meta(account_id)
        data = await gl.get_account_transactions(
            filters, station_ids, account_id, page, page_size
        )
    except ValueError as exc:
        return _error(str(exc))
    except RuntimeError as exc:
        return _error(str(exc))
    except Exception:
        gl.error_logger.exception("General Ledger transactions failed")
        return _error("Unable to load the General Ledger transactions.")
    return {"code": 0, "status": True, "data": data}


@router.post(
    "/reports/general-ledger/export",
    tags=["General Ledger"],
    summary="Export the General Ledger (xlsx or pdf)",
    description=(
        "Streams the COMPLETE filtered ledger (every account, every journal item, not just one "
        "page) into an xlsx workbook or a PDF rendered with WeasyPrint."
    ),
)
@log_api_activity("GeneralLedger", "GeneralLedgerExport")
@login_required
async def export_general_ledger(
    request: Request,
    body: GeneralLedgerExportRequest = Body(default=GeneralLedgerExportRequest()),
    dictionary: dict = Depends(get_auth_dictionary),
):
    denied = _guard(dictionary)
    if denied is not None:
        return denied
    tmp_dir: Optional[str] = None
    sections = None
    try:
        payload = body.model_dump(exclude_none=True)
        export_format = str(payload.pop("format", None) or "xlsx").strip().lower()
        if export_format not in ("xlsx", "pdf"):
            raise ValueError('format must be either "xlsx" or "pdf".')
        filters, scope, station_ids = await _resolve(payload, dictionary)
        filename = _safe_filename(filters, scope, export_format)

        # Bounded-memory export: iterate the sections exactly once, writing the
        # artefact into a temporary directory as sections arrive.  Nothing but
        # the current account section is ever held in memory.
        tmp_dir = tempfile.mkdtemp(prefix="gl-export-")
        sections = gl.iter_export_chunks(filters, station_ids, chunk_size=1000)
        meta: Dict[str, Any] = {}
        try:
            first = await anext(sections)
        except StopAsyncIteration:
            first = {}
        if first.get("kind") == "meta":
            meta = first
        else:
            raise RuntimeError("General Ledger export stream did not start with metadata.")

        artefact = os.path.join(tmp_dir, filename)
        if export_format == "xlsx":
            with open(artefact, "wb") as handle:
                account_count = await _write_xlsx_stream(handle, meta, sections)
            media_type = _XLSX_MEDIA_TYPE
        else:
            html_path = os.path.join(tmp_dir, "general-ledger.html")
            with open(html_path, "w", encoding="utf-8") as handle:
                account_count = await _write_pdf_html_stream(handle, meta, sections)
            await run_in_threadpool(_render_pdf_file, html_path, artefact)
            media_type = "application/pdf"

        background = BackgroundTask(_cleanup_export_dir, tmp_dir)
        cleanup_target, tmp_dir = tmp_dir, None  # ownership moves to the response
        return FileResponse(
            path=artefact,
            media_type=media_type,
            filename=filename,
            background=background,
            headers={"X-Report-Row-Count": str(account_count)},
        )
    except ValueError as exc:
        return _error(str(exc))
    except Exception:
        gl.error_logger.exception("General Ledger export failed")
        return _error("Unable to generate the General Ledger export.", status_code=500)
    finally:
        if sections is not None:
            try:
                await sections.aclose()
            except Exception:  # pragma: no cover - defensive close
                pass
        if tmp_dir:
            shutil.rmtree(tmp_dir, ignore_errors=True)
