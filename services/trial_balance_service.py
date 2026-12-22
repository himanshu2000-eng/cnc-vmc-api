"""Trial Balance report service.

Builds a trial balance (opening / period / closing debit-credit splits with
differences) on top of the same canonical accounting snapshot used by the
General Ledger report.  Reusing `general_ledger_service` guarantees that the
trial balance reconciles with the GL, P&L and Balance Sheet for the same
filters and scope.

Nothing in this module writes to the accounting tables.
"""

from __future__ import annotations

from decimal import Decimal, ROUND_HALF_UP
from typing import Any, Dict, List, Optional, Sequence, Tuple

from services import general_ledger_service as gl

ZERO = Decimal("0")
GROUP_BY_VALUES = ("account", "account_type", "account_group")


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
def _precision() -> int:
    try:
        return int(gl.currency_payload().get("precision", 2))
    except Exception:
        return 2


def _quantize(value: Decimal) -> Decimal:
    return value.quantize(Decimal(1).scaleb(-_precision()), rounding=ROUND_HALF_UP)


def _dec(value: Any) -> Decimal:
    try:
        return gl.to_decimal(value)
    except Exception:
        return ZERO


def _split(net: Decimal) -> Tuple[Decimal, Decimal]:
    """Split a signed net balance into (debit, credit) columns."""
    if net >= 0:
        return net, ZERO
    return ZERO, -net


def _money(value: Decimal) -> str:
    return gl.fmt_amount(_quantize(value))


# ---------------------------------------------------------------------------
# request normalisation
# ---------------------------------------------------------------------------
def normalize_request(body: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Validate a trial-balance request and return the normalised filters.

    Accepts both the GL naming (`date_from`/`date_to`) and the trial-balance
    naming (`from_date`/`to_date`).  Raises `ValueError` with a user-safe
    message for invalid input; the router converts it to HTTP 422.
    """
    if body is None:
        body = {}
    if not isinstance(body, dict):
        raise ValueError("Request body must be a JSON object.")
    body = dict(body)

    if "date_from" not in body and body.get("from_date") is not None:
        body["date_from"] = body.get("from_date")
    if "date_to" not in body and body.get("to_date") is not None:
        body["date_to"] = body.get("to_date")

    filters = gl.normalize_filters(body)

    group_by = body.get("group_by") or "account"
    if group_by not in GROUP_BY_VALUES:
        raise ValueError(
            "group_by must be one of: " + ", ".join(GROUP_BY_VALUES) + "."
        )

    include_zero = body.get("include_zero_balances")
    if include_zero is None:
        include_zero = body.get("include_zero")
    if include_zero is None:
        include_zero = body.get("show_zero_balances")
    filters["include_zero_balances"] = gl._bool(include_zero)
    filters["group_by"] = group_by
    filters["account_types"] = filters.get("account_types") or None

    fiscal_year = body.get("fiscal_year")
    if fiscal_year not in (None, ""):
        _validate_fiscal_year(fiscal_year, filters)

    return filters


def _validate_fiscal_year(value: Any, filters: Dict[str, Any]) -> None:
    """Reject conflicting fiscal-year + explicit-date combinations."""
    text = str(value).strip()
    parts = text.replace("/", "-").split("-")
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        raise ValueError("fiscal_year must look like 2026-2027.")
    start_year, end_year = int(parts[0]), int(parts[1])
    if end_year != start_year + 1:
        raise ValueError("fiscal_year must span two consecutive years.")
    month = int(filters.get("fiscal_year_start_month") or 1)
    start = gl._dt.date(start_year, month, 1)
    if month == 1:
        end = gl._dt.date(start_year, 12, 31)
    else:
        end = gl._dt.date(start_year + 1, month, 1) - gl._dt.timedelta(days=1)
    date_from = (
        gl._parse_strict_date(filters.get("date_from"), "date_from")
        if filters.get("date_from")
        else None
    )
    date_to = (
        gl._parse_strict_date(filters.get("date_to"), "date_to")
        if filters.get("date_to")
        else None
    )
    if date_from and (date_from < start or date_from > end):
        raise ValueError("date_from is outside the selected fiscal year.")
    if date_to and (date_to < start or date_to > end):
        raise ValueError("date_to is outside the selected fiscal year.")


# ---------------------------------------------------------------------------
# row shaping
# ---------------------------------------------------------------------------
def _account_row(account: Dict[str, Any]) -> Dict[str, Any]:
    opening_debit = _dec(account.get("opening_debit"))
    opening_credit = _dec(account.get("opening_credit"))
    period_debit = _dec(account.get("period_debit"))
    period_credit = _dec(account.get("period_credit"))

    opening_balance = opening_debit - opening_credit
    period_balance = period_debit - period_credit
    closing_balance = opening_balance + period_balance
    closing_debit, closing_credit = _split(closing_balance)
    opening_debit, opening_credit = _split(opening_balance)

    return {
        "account_id": account.get("account_id"),
        "account_code": account.get("account_code") or "",
        "account_name": account.get("account_name") or "",
        "account_type": account.get("account_type") or account.get("account_type_name") or "",
        "account_type_id": account.get("account_type_id"),
        "account_group": account.get("account_group") or account.get("account_group_name") or account.get("parent_name") or "",
        "account_group_id": account.get("account_group_id"),
        "normal_balance": account.get("normal_balance"),
        "opening_debit": opening_debit,
        "opening_credit": opening_credit,
        "period_debit": period_debit,
        "period_credit": period_credit,
        "closing_debit": closing_debit,
        "closing_credit": closing_credit,
        "opening_balance": opening_balance,
        "period_balance": period_balance,
        "closing_balance": closing_balance,
        "line_count": int(account.get("line_count") or account.get("transaction_count") or 0),
        "member_count": 1,
    }


def _group_key(row: Dict[str, Any], group_by: str) -> Tuple[Any, str, str]:
    if group_by == "account_type":
        return (
            row.get("account_type_id"),
            row.get("account_type") or "Unclassified",
            "account_type",
        )
    if group_by == "account_group":
        return (
            row.get("account_group_id"),
            row.get("account_group") or "Unclassified",
            "account_group",
        )
    return (row.get("account_id"), row.get("account_name") or "", "account")


def _aggregate(rows: Sequence[Dict[str, Any]], group_by: str) -> List[Dict[str, Any]]:
    """Sum the six already-split columns; never net before splitting."""
    if group_by == "account":
        return list(rows)

    buckets: Dict[Any, Dict[str, Any]] = {}
    for row in rows:
        key, label, _kind = _group_key(row, group_by)
        bucket = buckets.get(key)
        if bucket is None:
            bucket = {
                "account_id": None,
                "account_code": label,
                "account_name": label,
                "account_type": row.get("account_type") or "",
                "account_type_id": row.get("account_type_id"),
                "account_group": row.get("account_group") or "",
                "account_group_id": row.get("account_group_id"),
                "normal_balance": None,
                "opening_debit": ZERO,
                "opening_credit": ZERO,
                "period_debit": ZERO,
                "period_credit": ZERO,
                "closing_debit": ZERO,
                "closing_credit": ZERO,
                "opening_balance": ZERO,
                "period_balance": ZERO,
                "closing_balance": ZERO,
                "line_count": 0,
                "member_count": 0,
            }
            buckets[key] = bucket
        for column in (
            "opening_debit",
            "opening_credit",
            "period_debit",
            "period_credit",
            "closing_debit",
            "closing_credit",
            "opening_balance",
            "period_balance",
            "closing_balance",
        ):
            bucket[column] += row[column]
        bucket["line_count"] += row.get("line_count") or 0
        bucket["member_count"] += 1
    return list(buckets.values())


def _has_activity(row: Dict[str, Any]) -> bool:
    return any(
        row.get(column) != ZERO
        for column in (
            "opening_debit",
            "opening_credit",
            "period_debit",
            "period_credit",
            "closing_debit",
            "closing_credit",
        )
    )


# ---------------------------------------------------------------------------
# payload
# ---------------------------------------------------------------------------
def _totals(rows: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    total = {
        "opening_debit": ZERO,
        "opening_credit": ZERO,
        "period_debit": ZERO,
        "period_credit": ZERO,
        "closing_debit": ZERO,
        "closing_credit": ZERO,
    }
    for row in rows:
        for column in total:
            total[column] += row[column]
    opening_difference = total["opening_debit"] - total["opening_credit"]
    period_difference = total["period_debit"] - total["period_credit"]
    closing_difference = total["closing_debit"] - total["closing_credit"]
    balanced = (
        _quantize(opening_difference) == ZERO
        and _quantize(period_difference) == ZERO
        and _quantize(closing_difference) == ZERO
    )
    return {
        **{column: _money(value) for column, value in total.items()},
        "opening_difference": _money(opening_difference),
        "period_difference": _money(period_difference),
        "closing_difference": _money(closing_difference),
        "difference": _money(closing_difference),
        "is_balanced": balanced,
        "validation_status": "balanced" if balanced else "unbalanced",
    }


def _serialise(row: Dict[str, Any]) -> Dict[str, Any]:
    payload = dict(row)
    for key, value in row.items():
        if isinstance(value, Decimal):
            payload[key] = _money(value)
    return payload


def _sort(rows: List[Dict[str, Any]], sort_by: str, sort_dir: str) -> List[Dict[str, Any]]:
    reverse = str(sort_dir or "asc").lower() == "desc"
    fields = {
        "account_code": lambda r: (r.get("account_code") or ""),
        "account_name": lambda r: (r.get("account_name") or ""),
        "closing_balance": lambda r: r.get("closing_balance") or ZERO,
        "closing_debit": lambda r: r.get("closing_debit") or ZERO,
        "closing_credit": lambda r: r.get("closing_credit") or ZERO,
    }
    key = fields.get(str(sort_by or "account_code"), fields["account_code"])
    return sorted(rows, key=key, reverse=reverse)


async def get_trial_balance(
    dictionary: Any,
    body: Optional[Dict[str, Any]],
    fetch_all: bool = False,
) -> Dict[str, Any]:
    filters = normalize_request(body)
    scope, station_ids = await gl.resolve_scope(dictionary, filters)
    summary = await gl.get_account_summary(filters, station_ids)
    accounts = summary.get("accounts") or []

    rows = [_account_row(account) for account in accounts]
    if not filters.get("include_zero_balances"):
        rows = [row for row in rows if _has_activity(row)]

    rows = _aggregate(rows, filters.get("group_by") or "account")
    rows = _sort(rows, filters.get("sort_by"), filters.get("sort_dir"))

    totals = _totals(rows)
    rendered = [_serialise(row) for row in rows]

    if fetch_all or bool((body or {}).get("fetch_all")):
        page, page_size = 1, max(len(rendered), 1)
    else:
        page, page_size = gl.normalize_pagination(
            {"page": (body or {}).get("page"), "page_size": (body or {}).get("page_size")}
        )
    total_rows = len(rendered)
    start = (page - 1) * page_size
    page_rows = rendered[start:start + page_size]

    partial = bool(
        scope == "client"
        or filters.get("station_ids")
        or filters.get("company_ids")
    )
    totals["partial_scope"] = partial

    return {
        "filters": filters,
        "scope": scope,
        "currency": summary.get("currency") or gl.currency_payload(),
        "generated_at": summary.get("generated_at") or gl.generated_at(),
        "meta": {
            "from_date": str(filters.get("date_from") or ""),
            "to_date": str(filters.get("date_to") or ""),
            "fiscal_year_start_month": filters.get("fiscal_year_start_month"),
            "group_by": filters.get("group_by") or "account",
            "scope": scope,
            "partial_scope": partial,
            "is_balanced": totals["is_balanced"],
            "validation_status": totals["validation_status"],
        },
        "summary": totals,
        "rows": page_rows,
        "totals": {
            key: totals[key]
            for key in (
                "opening_debit",
                "opening_credit",
                "period_debit",
                "period_credit",
                "closing_debit",
                "closing_credit",
            )
        },
        "pagination": {
            "page": page,
            "page_size": page_size,
            "total": total_rows,
            "total_pages": (total_rows + page_size - 1) // page_size if page_size else 0,
        },
    }


async def get_account_transactions(dictionary: Any, body: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Drill-down for one account, delegating to the GL transactions engine."""
    body = body or {}
    account_id = gl._positive_int(body.get("account_id"), "account_id")
    if not account_id:
        raise ValueError("account_id is required.")

    filters = normalize_request(body)
    _scope, station_ids = await gl.resolve_scope(dictionary, filters)
    page, page_size = gl.normalize_pagination(body)
    data = await gl.get_account_transactions(
        filters, station_ids, account_id, page, page_size
    )
    return data
