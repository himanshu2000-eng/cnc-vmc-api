"""General Ledger calculation service (single source of truth).

Every General Ledger number produced by the API -- the account summary, the
paginated transactions view and both export formats -- is calculated here by
the exact same SQL.  The router in ``application/models/general_ledger.py``
only validates/auth-scopes the request and shapes the response.

Design notes
------------
* Raw, fully parameterised asyncpg SQL (``$1`` ... ``$n``).  No string
  interpolation of user values, no ORM, no N+1: the summary is a single
  aggregate query, the transactions view is a single window-function query.
* Running balances are computed in SQL with ``SUM() OVER (PARTITION BY
  account_id ORDER BY move_date, move_id, line_id ROWS UNBOUNDED PRECEDING)``
  across the *whole* filtered set, BEFORE ``LIMIT``/``OFFSET`` -- so page 2
  continues exactly where page 1 stopped.
* Exports read the same SQL through a keyset-paginated chunk loop inside one
  REPEATABLE READ snapshot, so a concurrent posting/reversal cannot make the
  exported opening / movement / closing columns disagree.
* Money never touches ``float``: asyncpg returns ``Decimal`` for ``numeric``
  columns, all arithmetic stays in ``Decimal`` and every monetary output is a
  ``str`` quantised to 2 decimals with ``ROUND_HALF_UP``.

Accounting rules (kept identical to balance_sheet.sql / profit_and_loss.sql)
---------------------------------------------------------------------------
* Moves are eligible only when the state resolves (code, falling back to name)
  to ``confirmed`` / ``posted``; ``draft`` is opt-in via ``include_draft``;
  ``cancel`` / ``cancelled`` / ``canceled`` are always excluded, as are moves
  whose ``account_payment`` is cancelled (the exact NOT EXISTS clause used by
  ``balance_sheet.sql``).
* ``m.move_date`` (accounting date) is used, boundaries inclusive:
  ``move_date >= date_from AND move_date <= date_to``.
* Opening balance = ``debit - credit`` of every eligible line with
  ``move_date < date_from`` using the SAME station/company/posting state/
  account/journal/partner filters, so that
  ``closing == opening + period_debit - period_credit`` always holds.
* Income/expense opening uses the FULL history (exactly like the Odoo general
  ledger) because this application never posts year-end closing entries --
  ``balance_sheet.sql`` derives ``equity_unaffected`` dynamically instead of
  transferring P&L balances into retained earnings.  No synthetic
  retained-earnings transfer is fabricated here.
* Signs are preserved; amounts are never ``ABS()``-ed.

Scope
-----
* Admin panel scope (``station_ids is None``) => ``m.industry_id IS NULL``.
* Client scope => ``m.industry_id = ANY(station_ids)`` where the ids were
  resolved server-side by :mod:`application.models.report_station_filter`.
"""

from __future__ import annotations

import asyncio
import datetime as _dt
import logging
from contextlib import asynccontextmanager
from decimal import ROUND_HALF_UP, Decimal, InvalidOperation
from typing import Any, AsyncIterator, Dict, Iterable, List, Optional, Sequence, Tuple

import config as _config

from services.db_service import DatabaseHandler

error_logger = logging.getLogger(__name__)

_CENT = Decimal("0.01")
_ZERO = Decimal("0")

#: Guards against runaway queries / accidental "all history" exports.
MAX_DATE_RANGE_DAYS = 3660  # 10 years

PERIOD_CHOICES: Tuple[str, ...] = (
    "custom",
    "today",
    "this_month",
    "last_month",
    "this_quarter",
    "last_quarter",
    "this_fiscal_year",
    "last_fiscal_year",
)

#: ``account_move`` columns that identify a source document, in priority order.
#: Only columns that actually exist on this schema are listed; the value is the
#: stable ``source_document_type`` label returned to clients.
SOURCE_DOCUMENT_COLUMNS: Tuple[Tuple[str, str], ...] = (
    ("reversed_entry_id", "account_move_reversal"),
    ("shift_id", "fuel_shift"),
    ("browser_id", "fuel_browser"),
    ("statement_id", "statement"),
    ("daily_operation_id", "daily_operation"),
    ("subscription_id", "subscription"),
    ("fuel_invoice_type_id", "fuel_invoice_type"),
)

_CANCELLED_STATES = ("cancel", "cancelled", "canceled")
_POSTED_STATES = ("confirmed", "posted")
_DRAFT_STATE = "draft"


# ---------------------------------------------------------------------------
# Decimal / currency helpers
# ---------------------------------------------------------------------------
_DEFAULT_CURRENCY_CODE = "INR"
_DEFAULT_CURRENCY_SYMBOL = "\u20b9"
_DEFAULT_CURRENCY_PRECISION = 2
_MAX_CURRENCY_PRECISION = 4


def _precision_from_config() -> int:
    """Clipped 0..4 precision; any malformed/absent config value falls back to 2."""
    raw = getattr(_config, "REPORTING_CURRENCY_PRECISION", _DEFAULT_CURRENCY_PRECISION)
    try:
        precision = int(raw)
    except (TypeError, ValueError):
        return _DEFAULT_CURRENCY_PRECISION
    return max(0, min(precision, _MAX_CURRENCY_PRECISION))


def currency_payload() -> Dict[str, Any]:
    """Currency descriptor derived from ``config`` (the schema has no currency table).

    ``config.py`` is git-ignored and may predate this feature on some
    deployments, so the values are read with ``getattr`` defaults instead of
    module-level imports: a missing constant can never break API start-up.
    They stay overridable at runtime through ``config.REPORTING_CURRENCY_*``.
    """
    code = getattr(_config, "REPORTING_CURRENCY_CODE", _DEFAULT_CURRENCY_CODE) or _DEFAULT_CURRENCY_CODE
    symbol = getattr(_config, "REPORTING_CURRENCY_SYMBOL", _DEFAULT_CURRENCY_SYMBOL) or _DEFAULT_CURRENCY_SYMBOL
    return {
        "code": str(code).strip() or _DEFAULT_CURRENCY_CODE,
        "symbol": str(symbol),
        "precision": _precision_from_config(),
    }


def to_decimal(value: Any) -> Decimal:
    """Coerce a DB value to ``Decimal`` without ever going through ``float``."""
    if value is None:
        return _ZERO
    if isinstance(value, Decimal):
        return value
    if isinstance(value, bool):
        return _ZERO
    if isinstance(value, int):
        return Decimal(value)
    if isinstance(value, float):
        # Defensive only: asyncpg returns Decimal for numeric columns.  Route
        # through repr() so we never inherit binary float noise.
        return Decimal(repr(value))
    try:
        return Decimal(str(value))
    except (InvalidOperation, TypeError, ValueError):
        return _ZERO


def fmt_amount(value: Any) -> str:
    """Quantise to 2 decimals (ROUND_HALF_UP) and format as a plain string."""
    amount = to_decimal(value).quantize(_CENT, rounding=ROUND_HALF_UP)
    if amount == 0:
        amount = Decimal("0.00")
    return f"{amount:.2f}"


def _iso(value: Any) -> Optional[str]:
    if value is None:
        return None
    if isinstance(value, _dt.datetime):
        return value.date().isoformat()
    if isinstance(value, _dt.date):
        return value.isoformat()
    return str(value)


def generated_at() -> str:
    return _dt.datetime.now(_dt.timezone.utc).isoformat()


# ---------------------------------------------------------------------------
# Validation / normalisation
# ---------------------------------------------------------------------------
def _parse_strict_date(value: Any, field: str) -> Optional[_dt.date]:
    """Parse a strict ``YYYY-MM-DD`` date, rejecting shifted/ambiguous input."""
    if value is None or value == "":
        return None
    if not isinstance(value, str) or len(value.strip()) != 10:
        raise ValueError(f"{field} must use YYYY-MM-DD format.")
    cleaned = value.strip()
    try:
        parsed = _dt.datetime.strptime(cleaned, "%Y-%m-%d").date()
    except ValueError as exc:
        raise ValueError(f"{field} must be a valid calendar date.") from exc
    if parsed.isoformat() != cleaned:
        raise ValueError(f"{field} must use YYYY-MM-DD format.")
    return parsed


def _positive_int_list(value: Any, field: str) -> Optional[List[int]]:
    if value is None:
        return None
    if not isinstance(value, (list, tuple)):
        raise ValueError(f"{field} must be an array of positive integer IDs.")
    cleaned: List[int] = []
    for item in value:
        if isinstance(item, bool) or not isinstance(item, int) or item <= 0:
            raise ValueError(f"{field} must contain only positive integer IDs.")
        if item not in cleaned:
            cleaned.append(item)
    return cleaned or None


def _string_list(value: Any, field: str) -> Optional[List[str]]:
    if value is None:
        return None
    if not isinstance(value, (list, tuple)):
        raise ValueError(f"{field} must be an array of strings.")
    cleaned: List[str] = []
    for item in value:
        if not isinstance(item, str) or not item.strip():
            raise ValueError(f"{field} must contain non-empty strings.")
        token = item.strip()
        if token not in cleaned:
            cleaned.append(token)
    return cleaned or None



def _mixed_list(value: Any, field: str) -> Optional[List[Any]]:
    """List of positive int IDs and/or non-empty strings (account_types)."""
    if value is None:
        return None
    if not isinstance(value, (list, tuple)):
        raise ValueError(f"{field} must be an array of IDs or codes.")
    cleaned: List[Any] = []
    for item in value:
        if isinstance(item, bool):
            raise ValueError(f"{field} must contain only positive IDs or codes.")
        if isinstance(item, int):
            if item <= 0:
                raise ValueError(f"{field} must contain only positive IDs or codes.")
        elif isinstance(item, str):
            item = item.strip()
            if not item:
                raise ValueError(f"{field} must contain only non-empty codes.")
        else:
            raise ValueError(f"{field} must contain only positive IDs or codes.")
        if item not in cleaned:
            cleaned.append(item)
    return cleaned or None

def _positive_int(value: Any, field: str) -> Optional[int]:
    if value is None or value == "":
        return None
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise ValueError(f"{field} must be a positive integer.")
    return value


def _bool(value: Any) -> bool:
    if value is None:
        return False
    if isinstance(value, bool):
        return value
    raise ValueError("Boolean filters must be true or false.")


def _fiscal_year_start(reference: _dt.date, start_month: int) -> _dt.date:
    if reference.month >= start_month:
        return _dt.date(reference.year, start_month, 1)
    return _dt.date(reference.year - 1, start_month, 1)


def _like_pattern(search: str) -> str:
    """Escape LIKE metacharacters so user input is matched literally."""
    escaped = search.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    return f"%{escaped}%"


def normalize_filters(body: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Validate the request body and return the normalised filter echo.

    Raises ``ValueError`` with a user-safe message for any invalid input; the
    router turns that into ``{"code": 1, "status": false, "message": ...}``.
    """
    body = body or {}
    if not isinstance(body, dict):
        raise ValueError("Request body must be a JSON object.")

    start_month = body.get("fiscal_year_start_month")
    if start_month is None:
        start_month = 1
    if isinstance(start_month, bool) or not isinstance(start_month, int) or not 1 <= start_month <= 12:
        raise ValueError("fiscal_year_start_month must be an integer between 1 and 12.")

    date_from = _parse_strict_date(body.get("date_from"), "date_from")
    date_to = _parse_strict_date(body.get("date_to"), "date_to")
    today = _dt.datetime.now(_dt.timezone.utc).date()
    if date_to is None:
        date_to = today
    if date_from is None:
        date_from = _fiscal_year_start(date_to, start_month)
    if date_from > date_to:
        raise ValueError("date_from must be on or before date_to.")
    if (date_to - date_from).days > MAX_DATE_RANGE_DAYS:
        raise ValueError(
            f"The requested date range is too large (maximum {MAX_DATE_RANGE_DAYS} days)."
        )

    period = body.get("period")
    if period is not None:
        if not isinstance(period, str) or period.strip() not in PERIOD_CHOICES:
            raise ValueError(
                "period must be one of: " + ", ".join(PERIOD_CHOICES) + "."
            )
        period = period.strip()
    else:
        period = "custom"

    station_ids = body.get("industry_ids")
    if isinstance(station_ids, (list, tuple)) and len(station_ids) == 0:
        # An empty selection means "not supplied": fall back to the active
        # station (client) or the admin panel scope, matching the other reports.
        station_ids = None
    if station_ids is not None:
        # Reuse the shared sanitiser so station ids can never be trusted raw.
        from application.models.report_station_filter import sanitise_industry_ids

        station_ids = sanitise_industry_ids(station_ids)

    search = body.get("search")
    if search is not None:
        if not isinstance(search, str):
            raise ValueError("search must be a string.")
        search = search.strip() or None
        if search is not None and len(search) > 120:
            raise ValueError("search must be 120 characters or fewer.")

    branch_ids = _positive_int_list(body.get("branch_ids"), "branch_ids")
    single_branch_id = _positive_int(body.get("branch_id"), "branch_id")
    if not branch_ids and single_branch_id is not None:
        branch_ids = [single_branch_id]

    filters: Dict[str, Any] = {
        "date_from": date_from.isoformat(),
        "date_to": date_to.isoformat(),
        "period": period,
        "fiscal_year_start_month": start_month,
        "industry_ids": station_ids,
        "branch_ids": branch_ids or None,
        "company_id": _positive_int(body.get("company_id"), "company_id"),
        "account_ids": _positive_int_list(body.get("account_ids"), "account_ids"),
        "account_types": _mixed_list(body.get("account_types"), "account_types"),
        "account_group_ids": _positive_int_list(
            body.get("account_group_ids"), "account_group_ids"
        ),
        "journal_ids": _positive_int_list(body.get("journal_ids"), "journal_ids"),
        "partner_ids": _positive_int_list(body.get("partner_ids"), "partner_ids"),
        "include_draft": _bool(body.get("include_draft")),
        "only_with_transactions": _bool(body.get("only_with_transactions")),
        "only_nonzero": _bool(body.get("only_nonzero")),
        "search": search,
    }
    return filters


def normalize_pagination(body: Optional[Dict[str, Any]]) -> Tuple[int, int]:
    """Validate ``page`` / ``page_size`` for the transactions endpoint."""
    body = body or {}
    page = body.get("page")
    page_size = body.get("page_size")
    if page is None:
        page = 1
    if isinstance(page, bool) or not isinstance(page, int) or page < 1:
        raise ValueError("page must be an integer greater than or equal to 1.")
    if page_size is None:
        page_size = 50
    if isinstance(page_size, bool) or not isinstance(page_size, int) or not 1 <= page_size <= 500:
        raise ValueError("page_size must be an integer between 1 and 500.")
    return page, page_size


# ---------------------------------------------------------------------------
# Scope resolution (server-side only -- never trusted from the body)
# ---------------------------------------------------------------------------
def admin_reporting_access(auth_dictionary: Any) -> bool:
    """Admin reporting permission check (mirrors balance_sheet.py)."""
    auth = auth_dictionary.get("data") if isinstance(auth_dictionary, dict) else {}
    if not isinstance(auth, dict) or not auth:
        auth = auth_dictionary if isinstance(auth_dictionary, dict) else {}
    return bool(
        auth.get("is_super_user")
        or auth.get("admin_manage_settings")
        or auth.get("admin_manage_subscription")
    )


def client_reporting_access(auth_dictionary: Any) -> bool:
    """Client reporting permission check (mirrors balance_sheet.py)."""
    auth = auth_dictionary.get("data") if isinstance(auth_dictionary, dict) else {}
    if not isinstance(auth, dict) or not auth:
        auth = auth_dictionary if isinstance(auth_dictionary, dict) else {}
    return bool(
        auth.get("is_super_user")
        or auth.get("client_view_reports")
        or auth.get("client_view_operation")
        or auth.get("client_manage_operation")
        or auth.get("client_manage_settings")
        or auth.get("client_view_all_invoices")
        or auth.get("client_manage_invoices")
        or auth.get("client_manage_bills")
    )


def _auth_data(auth_dictionary: Any) -> Dict[str, Any]:
    if not isinstance(auth_dictionary, dict):
        return {}
    data = auth_dictionary.get("data")
    if isinstance(data, dict) and data:
        return data
    return {k: v for k, v in auth_dictionary.items() if k != "data"}


def is_super_user(auth_dictionary: Any) -> bool:
    """True for super users (used only to widen the company dropdown)."""
    return bool(_auth_data(auth_dictionary).get("is_super_user"))


async def resolve_account_types(values: Any) -> Optional[List[str]]:
    """Normalise ``account_types`` that may contain *ids* and/or *codes*.

    The UI sends ``account_type.id`` integers while API clients naturally send
    codes such as ``asset_receivable``.  Both are validated against
    ``account_type`` and the applied filter is always a list of codes (which is
    what the SQL predicate compares against).
    """
    if values is None:
        return None
    if not isinstance(values, (list, tuple)):
        raise ValueError("account_types must be an array of IDs or codes.")
    requested_ids: List[int] = []
    requested_codes: List[str] = []
    for item in values:
        if isinstance(item, bool):
            raise ValueError("account_types must contain only account_type IDs or codes.")
        if isinstance(item, int):
            if item <= 0:
                raise ValueError("account_types must contain only positive IDs or codes.")
            if item not in requested_ids:
                requested_ids.append(item)
        elif isinstance(item, str):
            code = item.strip()
            if not code:
                raise ValueError("account_types must contain only non-empty codes.")
            if code not in requested_codes:
                requested_codes.append(code)
        else:
            raise ValueError("account_types must contain only account_type IDs or codes.")
    if not requested_ids and not requested_codes:
        return None
    res = await DatabaseHandler.execute_query(
        """
        SELECT id, code
        FROM account_type
        WHERE id = ANY($1::int[]) OR code = ANY($2::text[]);
        """,
        params=[requested_ids or [], requested_codes or []],
        result="all",
    )
    rows = (res.get("data") or []) if res.get("status") else []
    found = {int(row["id"]): row["code"] for row in rows}
    found_codes = set(found.values())
    missing_ids = [str(account_id) for account_id in requested_ids if account_id not in found]
    missing_codes = [code for code in requested_codes if code not in found_codes]
    if missing_ids or missing_codes:
        unknown = ", ".join(missing_ids + missing_codes)
        raise ValueError("Unknown account_type(s): " + unknown + ".")
    applied: List[str] = []
    for account_id in requested_ids:
        if found[account_id] not in applied:
            applied.append(found[account_id])
    for code in requested_codes:
        if code not in applied:
            applied.append(code)
    return applied


async def get_filter_options(
    station_ids: Optional[Sequence[int]],
    include_all_companies: bool = False,
) -> Dict[str, Any]:
    """Dropdown data for the report UI, computed in four cheap DISTINCT queries.

    * ``journals`` -- ``account_move_type`` rows that actually appear on moves
      inside the accessible scope (all types when the scope has no moves).
    * ``account_groups`` -- parent ``account_account`` rows of scoped accounts.
    * ``account_types`` -- the chart-wide ``account_type`` rows (with
      ``classification`` exposed as ``category`` and its ``normal_balance``).
    * ``companies`` -- every ``fuel_company`` for super users, otherwise the
      companies of the accessible stations only (empty for admin-panel scope,
      which is not attached to a company).
    """
    scope = list(station_ids) if station_ids else None
    empty: Dict[str, Any] = {
        "journals": [],
        "account_groups": [],
        "account_types": [],
        "companies": [],
    }
    if not scope and station_ids is not None:
        return empty

    journals_query = """
        SELECT DISTINCT amt.id, amt.name, amt.code
        FROM account_move_type amt
        WHERE EXISTS (
            SELECT 1 FROM account_move m
            WHERE m.type_id = amt.id
              AND (($1::int[] IS NULL AND m.industry_id IS NULL)
                   OR ($1::int[] IS NOT NULL AND m.industry_id = ANY($1::int[])))
        )
        ORDER BY amt.id;
    """
    groups_query = """
        SELECT DISTINCT p.id, p.name, p.code
        FROM account_account p
        WHERE p.id IN (
            SELECT DISTINCT aa.parent_id
            FROM account_account aa
            WHERE aa.parent_id IS NOT NULL
              AND (($1::int[] IS NULL AND aa.industry_id IS NULL)
                   OR ($1::int[] IS NOT NULL AND aa.industry_id = ANY($1::int[])))
        )
        ORDER BY p.code ASC, p.id ASC;
    """
    types_query = """
        SELECT id, code, name, classification AS category, normal_balance
        FROM account_type
        ORDER BY id;
    """
    if include_all_companies:
        companies_query = "SELECT id, name FROM fuel_company ORDER BY name ASC, id ASC;"
        companies_params: List[Any] = []
    elif scope:
        companies_query = """
            SELECT DISTINCT fc.id, fc.name
            FROM fuel_company fc
            JOIN industry fs ON fs.fuel_company_id = fc.id
            WHERE fs.id = ANY($1::int[])
            ORDER BY fc.name ASC, fc.id ASC;
        """
        companies_params = [scope]
    else:
        companies_query = ""
        companies_params = []

    journals_res, groups_res, types_res = await asyncio.gather(
        DatabaseHandler.execute_query(journals_query, params=[scope], result="all"),
        DatabaseHandler.execute_query(groups_query, params=[scope], result="all"),
        DatabaseHandler.execute_query(types_query, params=[], result="all"),
    )
    companies_rows: List[Dict[str, Any]] = []
    if companies_query:
        companies_res = await DatabaseHandler.execute_query(
            companies_query, params=companies_params, result="all"
        )
        companies_rows = (companies_res.get("data") or []) if companies_res.get("status") else []

    journals = (journals_res.get("data") or []) if journals_res.get("status") else []
    if not journals:
        fallback = await DatabaseHandler.execute_query(
            "SELECT id, name, code FROM account_move_type ORDER BY id;",
            params=[],
            result="all",
        )
        journals = (fallback.get("data") or []) if fallback.get("status") else []

    def _rows(res: Dict[str, Any]) -> List[Dict[str, Any]]:
        return (res.get("data") or []) if res.get("status") else []

    return {
        "journals": [
            {"id": int(row["id"]), "name": row.get("name"), "code": row.get("code")}
            for row in journals
        ],
        "account_groups": [
            {"id": int(row["id"]), "name": row.get("name"), "code": row.get("code")}
            for row in _rows(groups_res)
        ],
        "account_types": [
            {
                "id": int(row["id"]),
                "code": row.get("code"),
                "name": row.get("name"),
                "category": row.get("category"),
                "normal_balance": row.get("normal_balance"),
            }
            for row in _rows(types_res)
        ],
        "companies": [
            {"id": int(row["id"]), "name": row.get("name")} for row in companies_rows
        ],
    }


async def _existing_station_ids(station_ids: Sequence[int]) -> List[int]:
    res = await DatabaseHandler.execute_query(
        "SELECT id FROM industry WHERE id = ANY($1::int[]) ORDER BY id;",
        params=[list(station_ids)],
        result="all",
    )
    if not res.get("status"):
        error_logger.error("General Ledger station validation failed: %s", res.get("message"))
        raise ValueError("Unable to verify the selected fuel station(s).")
    return [int(row["id"]) for row in (res.get("data") or [])]


async def _stations_for_company(company_id: int, allowed: Optional[Sequence[int]]) -> List[int]:
    res = await DatabaseHandler.execute_query(
        """
        SELECT fs.id
        FROM industry fs
        WHERE fs.fuel_company_id = $1
          AND ($2::int[] IS NULL OR fs.id = ANY($2::int[]))
        ORDER BY fs.id;
        """,
        params=[company_id, list(allowed) if allowed else None],
        result="all",
    )
    if not res.get("status"):
        error_logger.error("General Ledger company validation failed: %s", res.get("message"))
        raise ValueError("Unable to verify the requested company.")
    return [int(row["id"]) for row in (res.get("data") or [])]


async def _accessible_station_ids(user_id: int) -> List[int]:
    res = await DatabaseHandler.execute_query(
        "SELECT DISTINCT industry_id FROM mobile_users_industry_rel WHERE mobile_user_id = $1;",
        params=[user_id],
        result="all",
    )
    if not res.get("status"):
        error_logger.error("General Ledger station access lookup failed: %s", res.get("message"))
        raise ValueError("Unable to verify fuel station access.")
    ids = [int(row["industry_id"]) for row in (res.get("data") or []) if row.get("industry_id")]
    return ids


async def resolve_scope(
    auth_dictionary: Any,
    filters: Dict[str, Any],
) -> Tuple[str, Optional[List[int]]]:
    """Resolve and authorise the report scope.

    Returns ``(scope, station_ids)`` where ``station_ids is None`` means the
    admin panel scope (``m.industry_id IS NULL``).

    Raises ``ValueError`` for missing permissions, inaccessible stations,
    stations outside the requested company, or an empty resulting station set.
    """
    auth = _auth_data(auth_dictionary)
    is_admin = admin_reporting_access(auth_dictionary)
    is_client = client_reporting_access(auth_dictionary)
    if not (is_admin or is_client):
        raise ValueError("Access Denied.")

    requested = filters.get("industry_ids") or None
    company_id = filters.get("company_id")
    user_id = auth.get("user_id")
    try:
        user_id = int(user_id) if user_id is not None else None
    except (TypeError, ValueError):
        user_id = None

    # Pure admin scope: admin permissions, no station filter, no company filter.
    if is_admin and not requested and not company_id:
        filters["industry_ids"] = None
        return "admin", None

    stations: Optional[List[int]] = None

    if requested:
        if is_admin:
            # Admins may report on any station, but the ids must still exist.
            existing = await _existing_station_ids(requested)
            if len(existing) != len(requested):
                raise ValueError("One or more selected fuel stations do not exist.")
            stations = existing
        else:
            # Clients must go through the shared rel-table access resolution.
            from application.models.report_station_filter import (
                resolve_client_industry_ids,
            )

            resolved, error = await resolve_client_industry_ids(auth_dictionary, requested)
            if error or not resolved:
                raise ValueError(error or "You do not have access to the selected fuel station(s).")
            stations = list(resolved)
    elif company_id:
        allowed: Optional[List[int]] = None
        if not is_admin:
            allowed = await _accessible_station_ids(user_id) if user_id else []
            active = auth.get("industry_id")
            try:
                active_id = int(active) if active is not None else None
            except (TypeError, ValueError):
                active_id = None
            if active_id and active_id not in allowed:
                allowed.append(active_id)
            if not allowed:
                raise ValueError("You do not have access to the requested company.")
        stations = await _stations_for_company(company_id, allowed)
        if not stations:
            raise ValueError("The selected company has no accessible fuel station.")
    else:
        # Client with no explicit selection: fall back to the active station.
        from application.models.report_station_filter import (
            resolve_client_industry_ids,
        )

        resolved, error = await resolve_client_industry_ids(auth_dictionary, None)
        if error or not resolved:
            raise ValueError(error or "Fuel station not selected.")
        stations = list(resolved)

    if company_id:
        company_stations = await _stations_for_company(company_id, stations)
        if not company_stations:
            raise ValueError("The selected fuel station(s) do not belong to the requested company.")
        if len(company_stations) != len(stations):
            raise ValueError("The selected fuel station(s) do not belong to the requested company.")
        stations = company_stations

    if not stations:
        raise ValueError("Fuel station not selected.")

    # Echo exactly the applied scope so the UI never has to guess.
    filters["industry_ids"] = list(stations)
    return "client", stations


# ---------------------------------------------------------------------------
# Account validation
# ---------------------------------------------------------------------------
async def validate_account_ids(account_ids: Optional[Sequence[int]]) -> None:
    """Reject non-existent account ids instead of silently returning zeros."""
    if not account_ids:
        return
    res = await DatabaseHandler.execute_query(
        "SELECT id FROM account_account WHERE id = ANY($1::int[]);",
        params=[list(account_ids)],
        result="all",
    )
    if not res.get("status"):
        error_logger.error("General Ledger account validation failed: %s", res.get("message"))
        raise ValueError("Unable to verify the selected account(s).")
    found = {int(row["id"]) for row in (res.get("data") or [])}
    missing = [account_id for account_id in account_ids if account_id not in found]
    if missing:
        raise ValueError(
            "Unknown account_id(s): " + ", ".join(str(a) for a in missing) + "."
        )


async def fetch_account_meta(account_id: int) -> Dict[str, Any]:
    """Return account metadata, raising when the account does not exist."""
    res = await DatabaseHandler.execute_query(
        """
        SELECT
            aa.id AS account_id,
            COALESCE(aa.code, '') AS account_code,
            aa.name AS account_name,
            at.code AS account_type,
            at.id AS account_type_id,
            aa.parent_id AS account_group_id,
            parent.name AS parent_name
        FROM account_account aa
        JOIN account_type at ON at.id = aa.account_type_id
        LEFT JOIN account_account parent ON parent.id = aa.parent_id
        WHERE aa.id = $1;
        """,
        params=[account_id],
        result="one",
    )
    if not res.get("status"):
        error_logger.error("General Ledger account lookup failed: %s", res.get("message"))
        raise ValueError("Unable to load the selected account.")
    row = res.get("data")
    if not isinstance(row, dict):
        raise ValueError("Unknown account_id: %s." % account_id)
    return {
        "account_id": int(row["account_id"]),
        "account_code": row.get("account_code") or "",
        "account_name": row.get("account_name") or "",
        "account_type": row.get("account_type"),
        "account_type_id": int(row["account_type_id"]) if row.get("account_type_id") is not None else None,
        "account_group_id": int(row["account_group_id"]) if row.get("account_group_id") is not None else None,
        "parent_name": row.get("parent_name"),
    }


# ---------------------------------------------------------------------------
# SQL
# ---------------------------------------------------------------------------
_SCOPED_MOVES_CTE = """
scoped_moves AS (
    SELECT
        m.id                AS move_id,
        m.move_date,
        m.name              AS move_name,
        m.ref,
        m.type_id,
        m.state_id,
        m.mobile_user_id,
        m.reversed_entry_id,
        m.industry_id,
        m.fuel_invoice_type_id,
        m.browser_id,
        m.shift_id,
        m.statement_id,
        m.daily_operation_id,
        m.subscription_id,
        ams.name AS state_name,
        COALESCE(NULLIF(TRIM(ams.code), ''), LOWER(TRIM(ams.name))) AS state_code,
        amt.name AS journal_name,
        amt.code AS journal_code,
        CASE
            WHEN m.reversed_entry_id IS NOT NULL THEN 'account_move_reversal'
            WHEN m.shift_id IS NOT NULL THEN 'fuel_shift'
            WHEN m.browser_id IS NOT NULL THEN 'fuel_browser'
            WHEN m.statement_id IS NOT NULL THEN 'statement'
            WHEN m.daily_operation_id IS NOT NULL THEN 'daily_operation'
            WHEN m.subscription_id IS NOT NULL THEN 'subscription'
            WHEN m.fuel_invoice_type_id IS NOT NULL THEN 'fuel_invoice_type'
            ELSE 'account_move_type'
        END AS source_document_type,
        CASE
            WHEN m.reversed_entry_id IS NOT NULL THEN m.reversed_entry_id
            WHEN m.shift_id IS NOT NULL THEN m.shift_id
            WHEN m.browser_id IS NOT NULL THEN m.browser_id
            WHEN m.statement_id IS NOT NULL THEN m.statement_id
            WHEN m.daily_operation_id IS NOT NULL THEN m.daily_operation_id
            WHEN m.subscription_id IS NOT NULL THEN m.subscription_id
            WHEN m.fuel_invoice_type_id IS NOT NULL THEN m.fuel_invoice_type_id
            ELSE m.type_id
        END AS source_document_id,
        (m.reversed_entry_id IS NOT NULL) AS is_reversal
    FROM account_move m
    JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.move_date IS NOT NULL
      AND m.move_date <= $3::date
      AND (
            ($1::int[] IS NULL AND m.industry_id IS NULL)
            OR ($1::int[] IS NOT NULL AND m.industry_id = ANY($1::int[]))
          )
      AND ($8::int[] IS NULL OR m.type_id = ANY($8::int[]))
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
      AND (
            LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted')
            OR ($4::boolean AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) = 'draft')
          )
      AND NOT EXISTS (
            SELECT 1
            FROM account_payment ap
            LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
            WHERE ap.move_id = m.id
              AND (
                    LOWER(TRIM(COALESCE(ap.state, ''))) IN ('cancel', 'cancelled', 'canceled')
                    OR LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) IN ('cancel', 'cancelled', 'canceled')
                  )
          )
)
"""

_SCOPED_LINES_CTE = """
scoped_lines AS (
    SELECT
        aml.id AS line_id,
        aml.move_id,
        aml.account_id,
        COALESCE(aml.debit, 0)::numeric  AS debit,
        COALESCE(aml.credit, 0)::numeric AS credit,
        COALESCE(NULLIF(TRIM(aml.name), ''), NULLIF(TRIM(sm.ref), ''), sm.move_name) AS label,
        COALESCE(aml.mobile_user_id, sm.mobile_user_id) AS partner_user_id,
        mu.name AS partner_name,
        sm.move_date,
        sm.move_name,
        sm.ref,
        sm.state_name,
        sm.state_code,
        sm.type_id,
        sm.journal_name,
        sm.journal_code,
        sm.source_document_type,
        sm.source_document_id,
        sm.is_reversal
    FROM account_move_line aml
    JOIN scoped_moves sm ON sm.move_id = aml.move_id
    LEFT JOIN mobile_users mu ON mu.id = COALESCE(aml.mobile_user_id, sm.mobile_user_id)
    WHERE (COALESCE(aml.debit, 0) <> 0 OR COALESCE(aml.credit, 0) <> 0)
      AND ($9::int[] IS NULL OR COALESCE(aml.mobile_user_id, sm.mobile_user_id) = ANY($9::int[]))
      AND ($11::int IS NULL OR aml.account_id = $11::int)
      -- The account dimension filters below are applied to the opening balance
      -- AND the period movement so that closing == opening + period debit -
      -- period credit always holds for whatever account set was requested.
      AND ($5::int[] IS NULL OR aml.account_id = ANY($5::int[]))
      AND ($6::text[] IS NULL OR EXISTS (
            SELECT 1
            FROM account_account fa
            JOIN account_type ft ON ft.id = fa.account_type_id
            WHERE fa.id = aml.account_id AND ft.code = ANY($6::text[])
          ))
      AND ($7::int[] IS NULL OR EXISTS (
            SELECT 1 FROM account_account ga
            WHERE ga.id = aml.account_id AND ga.parent_id = ANY($7::int[])
          ))
      AND ($10::text IS NULL OR EXISTS (
            SELECT 1 FROM account_account sa
            WHERE sa.id = aml.account_id
              AND (sa.code ILIKE $10::text ESCAPE '\\' OR sa.name ILIKE $10::text ESCAPE '\\')
          ))
)
"""

#: Account summary.  ``$11`` is always NULL here (kept so every query shares
#: the same 1..11 parameter layout), ``$12``/``$13`` are the only_* switches.
SUMMARY_SQL = f"""
WITH {_SCOPED_MOVES_CTE},
{_SCOPED_LINES_CTE},
grouped AS (
    SELECT
        sl.account_id,
        COALESCE(SUM(sl.debit)  FILTER (WHERE sl.move_date <  $2::date), 0) AS opening_debit,
        COALESCE(SUM(sl.credit) FILTER (WHERE sl.move_date <  $2::date), 0) AS opening_credit,
        COALESCE(SUM(sl.debit)  FILTER (WHERE sl.move_date >= $2::date), 0) AS period_debit,
        COALESCE(SUM(sl.credit) FILTER (WHERE sl.move_date >= $2::date), 0) AS period_credit,
        COUNT(*) FILTER (WHERE sl.move_date >= $2::date) AS transaction_count
    FROM scoped_lines sl
    GROUP BY sl.account_id
),
candidate_accounts AS (
    SELECT
        aa.id AS account_id,
        COALESCE(aa.code, '') AS account_code,
        aa.name AS account_name,
        at.code AS account_type,
        at.id  AS account_type_id,
        aa.parent_id AS account_group_id,
        parent.name  AS parent_name
    FROM account_account aa
    JOIN account_type at ON at.id = aa.account_type_id
    LEFT JOIN account_account parent ON parent.id = aa.parent_id
    WHERE (COALESCE(aa.is_active, TRUE) IS NOT FALSE
           OR ($5::int[] IS NOT NULL AND aa.id = ANY($5::int[])))
      AND (
            -- Panel scoping (mirrors balance_sheet.sql).  The admin panel sees only
            -- the shared master chart, while a station-scoped view sees the chart of
            -- the customer that owns the selected station.  Without this every
            -- customer's copy of the same code/name (industry_id IS NULL) leaked
            -- into the ledger and looked like duplicated accounts.
            ($1::int[] IS NULL
             AND aa.industry_id IS NULL
             AND aa.customer_id IS NULL)
            OR ($1::int[] IS NOT NULL
                AND (
                    aa.industry_id = ANY($1::int[])
                    OR aa.customer_id = (
                        SELECT sub.mobile_user_id
                          FROM subscriptions sub
                          JOIN subscriptions_status_master st ON st.id = sub.status_id
                         WHERE sub.industry_id = ANY($1::int[])
                           AND LOWER(TRIM(st.name)) IN ('active', 'live')
                           AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
                           AND sub.mobile_user_id IS NOT NULL
                         ORDER BY sub.id DESC
                         LIMIT 1
                    )
                ))
            -- Any account carrying in-scope postings must be listed even when its
            -- chart row lives in the other scope bucket (shared master chart vs.
            -- the station/customer copy). Without this a station-scoped report hides
            -- every account whose master row is shared, returning 0 rows.
            OR EXISTS (SELECT 1 FROM scoped_lines sl WHERE sl.account_id = aa.id)
          )
      AND ($5::int[] IS NULL OR aa.id = ANY($5::int[]))
      AND ($6::text[] IS NULL OR at.code = ANY($6::text[]))
      AND ($7::int[] IS NULL OR aa.parent_id = ANY($7::int[]))
      AND ($10::text IS NULL
           OR aa.code ILIKE $10::text ESCAPE '\\'
           OR aa.name ILIKE $10::text ESCAPE '\\')
)
SELECT
    x.account_id,
    x.account_code,
    x.account_name,
    x.account_type,
    x.account_type_id,
    x.account_group_id,
    x.parent_name,
    x.opening_debit,
    x.opening_credit,
    (x.opening_debit - x.opening_credit) AS opening_balance,
    x.period_debit,
    x.period_credit,
    (x.period_debit - x.period_credit) AS net_movement,
    (x.opening_debit - x.opening_credit) + (x.period_debit - x.period_credit) AS closing_balance,
    x.transaction_count,
    SUM(x.opening_debit - x.opening_credit) OVER () AS total_opening_balance,
    SUM(x.period_debit)  OVER () AS total_period_debit,
    SUM(x.period_credit) OVER () AS total_period_credit,
    SUM(x.period_debit - x.period_credit) OVER () AS total_net_movement,
    SUM((x.opening_debit - x.opening_credit) + (x.period_debit - x.period_credit)) OVER () AS total_closing_balance,
    SUM(x.transaction_count) OVER () AS total_transaction_count,
    COUNT(*) OVER () AS total_account_count
FROM (
    SELECT
        ca.account_id,
        ca.account_code,
        ca.account_name,
        ca.account_type,
        ca.account_type_id,
        ca.account_group_id,
        ca.parent_name,
        COALESCE(g.opening_debit, 0)  AS opening_debit,
        COALESCE(g.opening_credit, 0) AS opening_credit,
        COALESCE(g.period_debit, 0)   AS period_debit,
        COALESCE(g.period_credit, 0)  AS period_credit,
        COALESCE(g.transaction_count, 0) AS transaction_count
    FROM candidate_accounts ca
    LEFT JOIN grouped g ON g.account_id = ca.account_id
) x
WHERE (NOT $12::boolean OR x.transaction_count > 0)
  AND (NOT $13::boolean
       OR (x.opening_debit - x.opening_credit) <> 0
       OR (x.period_debit - x.period_credit) <> 0)
ORDER BY x.account_code ASC, x.account_id ASC
"""

_TRANSACTION_CTES = f"""
WITH {_SCOPED_MOVES_CTE},
{_SCOPED_LINES_CTE},
period_lines{{materialized}}(
    SELECT * FROM scoped_lines WHERE move_date >= $2::date
),
-- Per-account opening balances, needed because ``totals`` aggregates the
-- whole filtered set and cannot be used as a per-account opening in exports.
openings{{materialized}}(
    SELECT
        sl.account_id,
        COALESCE(SUM(sl.debit)  FILTER (WHERE sl.move_date < $2::date), 0) AS opening_debit,
        COALESCE(SUM(sl.credit) FILTER (WHERE sl.move_date < $2::date), 0) AS opening_credit
    FROM scoped_lines sl
    GROUP BY sl.account_id
),
running{{materialized}}(
    SELECT
        pl.line_id,
        pl.move_id,
        pl.account_id,
        COALESCE(aa.code, '') AS account_code,
        aa.name               AS account_name,
        at.code               AS account_type,
        at.id                 AS account_type_id,
        aa.parent_id          AS account_group_id,
        parent.name           AS parent_name,
        pl.move_date          AS date,
        pl.type_id            AS journal_id,
        pl.journal_name,
        pl.journal_code,
        pl.move_name,
        pl.state_name,
        pl.state_code,
        pl.ref,
        pl.partner_user_id    AS partner_id,
        pl.partner_name,
        pl.label,
        pl.debit,
        pl.credit,
        pl.source_document_type,
        pl.source_document_id,
        pl.is_reversal,
        SUM(pl.debit - pl.credit) OVER (
            PARTITION BY pl.account_id
            ORDER BY pl.move_date, pl.move_id, pl.line_id
            ROWS UNBOUNDED PRECEDING
        ) AS cumulative_movement,
        (COALESCE(op.opening_debit, 0) - COALESCE(op.opening_credit, 0)) AS account_opening
    FROM period_lines pl
    LEFT JOIN openings op ON op.account_id = pl.account_id
    JOIN account_account aa ON aa.id = pl.account_id
    JOIN account_type at ON at.id = aa.account_type_id
    LEFT JOIN account_account parent ON parent.id = aa.parent_id
),
totals AS (
    SELECT
        COALESCE(SUM(debit)  FILTER (WHERE move_date <  $2::date), 0) AS opening_debit,
        COALESCE(SUM(credit) FILTER (WHERE move_date <  $2::date), 0) AS opening_credit,
        COALESCE(SUM(debit)  FILTER (WHERE move_date >= $2::date), 0) AS period_debit,
        COALESCE(SUM(credit) FILTER (WHERE move_date >= $2::date), 0) AS period_credit,
        COUNT(*) FILTER (WHERE move_date >= $2::date) AS transaction_count
    FROM scoped_lines
)
"""

_TRANSACTION_SELECT = """
SELECT
    r.line_id,
    r.move_id,
    r.date,
    r.journal_id,
    r.journal_name,
    r.journal_code,
    r.move_name,
    COALESCE(NULLIF(TRIM(r.journal_code), ''), r.journal_name, '') AS move_type,
    r.state_name AS state,
    r.state_code,
    r.ref,
    r.partner_id,
    r.partner_name,
    r.label,
    r.debit,
    r.credit,
    (r.account_opening + r.cumulative_movement) AS running_balance,
    r.source_document_type,
    r.source_document_id,
    r.move_name AS source_document_reference,
    r.is_reversal,
    t.opening_debit,
    t.opening_credit,
    t.period_debit,
    t.period_credit,
    t.transaction_count,
    r.account_id,
    r.account_code,
    r.account_name,
    r.account_type,
    r.account_type_id,
    r.account_group_id,
    r.parent_name
FROM running r
CROSS JOIN totals t
{extra_where}
{order_by}
{limit_clause}
"""

#: One account, one page.  The window function runs before LIMIT/OFFSET.
TRANSACTIONS_SQL = (
    _TRANSACTION_CTES.format(materialized=" AS ")
    + _TRANSACTION_SELECT.format(
        extra_where="",
        order_by="ORDER BY r.date ASC, r.move_id ASC, r.line_id ASC",
        limit_clause="LIMIT $12::int OFFSET $13::int",
    )
)

#: Totals for one account only.  Used when the requested page is beyond the
#: last page so the response still carries the real opening/closing figures.
TRANSACTION_TOTALS_SQL = f"""
WITH {_SCOPED_MOVES_CTE},
{_SCOPED_LINES_CTE}
SELECT
    COALESCE(SUM(debit)  FILTER (WHERE move_date <  $2::date), 0) AS opening_debit,
    COALESCE(SUM(credit) FILTER (WHERE move_date <  $2::date), 0) AS opening_credit,
    COALESCE(SUM(debit)  FILTER (WHERE move_date >= $2::date), 0) AS period_debit,
    COALESCE(SUM(credit) FILTER (WHERE move_date >= $2::date), 0) AS period_credit,
    COUNT(*) FILTER (WHERE move_date >= $2::date) AS transaction_count
FROM scoped_lines
"""

#: Export: same SQL, keyset paginated inside one snapshot so the running
#: balance still spans the full filtered set.  ``running`` is MATERIALIZED so
#: the outer keyset predicate can never be pushed below the window function.
EXPORT_LINES_SQL = (
    _TRANSACTION_CTES.format(materialized=" AS MATERIALIZED ")
    + _TRANSACTION_SELECT.format(
        extra_where=(
            "WHERE ($12::text IS NULL OR (r.account_code, r.account_id, r.date, r.move_id, r.line_id)"
            " > ($12::text, $13::int, $14::date, $15::int, $16::int))"
        ),
        order_by="ORDER BY r.account_code ASC, r.account_id ASC, r.date ASC, r.move_id ASC, r.line_id ASC",
        limit_clause="LIMIT $17::int",
    )
)


# ---------------------------------------------------------------------------
# Parameter binding
# ---------------------------------------------------------------------------
def _base_params(filters: Dict[str, Any], station_ids: Optional[Sequence[int]]) -> List[Any]:
    """Build parameters ``$1`` .. ``$11`` shared by every ledger query."""
    search = filters.get("search")
    return [
        list(station_ids) if station_ids else None,       # $1  scope
        _dt.date.fromisoformat(filters["date_from"]),     # $2
        _dt.date.fromisoformat(filters["date_to"]),       # $3
        bool(filters.get("include_draft")),               # $4
        filters.get("account_ids") or None,               # $5
        filters.get("account_types") or None,             # $6
        filters.get("account_group_ids") or None,         # $7
        filters.get("journal_ids") or None,               # $8
        filters.get("partner_ids") or None,               # $9
        _like_pattern(search) if search else None,        # $10
        None,                                             # $11 account (NULL = all)
    ]


def _summary_params(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    account_id: Optional[int] = None,
) -> List[Any]:
    params = _base_params(filters, station_ids)
    params[10] = account_id
    params.append(bool(filters.get("only_with_transactions")))  # $12
    params.append(bool(filters.get("only_nonzero")))            # $13
    return params


def _transactions_params(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    account_id: int,
    page: int,
    page_size: int,
) -> List[Any]:
    params = _base_params(filters, station_ids)
    params[10] = account_id
    offset = (page - 1) * page_size
    params.extend([page_size, offset])
    return params


def _transactions_totals_params(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    account_id: int,
) -> List[Any]:
    params = _base_params(filters, station_ids)
    params[10] = account_id
    return params


def _export_lines_params(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    cursor: Optional[Tuple[str, int, _dt.date, int, int]],
    chunk_size: int,
) -> List[Any]:
    params = _base_params(filters, station_ids)  # $11 = NULL -> every account
    if cursor is None:
        params.extend([None, 0, _dt.date(1900, 1, 1), 0, 0])
    else:
        params.extend(list(cursor))
    params.append(chunk_size)
    return params


# ---------------------------------------------------------------------------
# Row -> dict mapping
# ---------------------------------------------------------------------------
def _account_from_summary_row(row: Dict[str, Any]) -> Dict[str, Any]:
    return {
        "account_id": int(row["account_id"]),
        "account_code": row.get("account_code") or "",
        "account_name": row.get("account_name") or "",
        "account_type": row.get("account_type"),
        "account_type_id": int(row["account_type_id"]) if row.get("account_type_id") is not None else None,
        "account_group_id": int(row["account_group_id"]) if row.get("account_group_id") is not None else None,
        "parent_name": row.get("parent_name"),
        "opening_balance": fmt_amount(row.get("opening_balance")),
        "opening_debit": fmt_amount(row.get("opening_debit")),
        "opening_credit": fmt_amount(row.get("opening_credit")),
        "period_debit": fmt_amount(row.get("period_debit")),
        "period_credit": fmt_amount(row.get("period_credit")),
        "net_movement": fmt_amount(row.get("net_movement")),
        "closing_balance": fmt_amount(row.get("closing_balance")),
        "transaction_count": int(row.get("transaction_count") or 0),
    }


def _account_from_values(
    meta: Dict[str, Any],
    opening_debit: Decimal,
    opening_credit: Decimal,
    period_debit: Decimal,
    period_credit: Decimal,
    transaction_count: int,
) -> Dict[str, Any]:
    """Build a summary-shaped account object from raw Decimal components."""
    opening_balance = opening_debit - opening_credit
    net_movement = period_debit - period_credit
    return {
        "account_id": meta["account_id"],
        "account_code": meta.get("account_code") or "",
        "account_name": meta.get("account_name") or "",
        "account_type": meta.get("account_type"),
        "account_type_id": meta.get("account_type_id"),
        "account_group_id": meta.get("account_group_id"),
        "parent_name": meta.get("parent_name"),
        "opening_balance": fmt_amount(opening_balance),
        "opening_debit": fmt_amount(opening_debit),
        "opening_credit": fmt_amount(opening_credit),
        "period_debit": fmt_amount(period_debit),
        "period_credit": fmt_amount(period_credit),
        "net_movement": fmt_amount(net_movement),
        "closing_balance": fmt_amount(opening_balance + net_movement),
        "transaction_count": int(transaction_count or 0),
    }


def _transaction_from_row(row: Dict[str, Any]) -> Dict[str, Any]:
    return {
        "line_id": int(row["line_id"]),
        "move_id": int(row["move_id"]),
        "date": _iso(row.get("date")),
        "journal_id": int(row["journal_id"]) if row.get("journal_id") is not None else None,
        "journal_name": row.get("journal_name"),
        "journal_code": row.get("journal_code"),
        "move_name": row.get("move_name"),
        "move_type": row.get("move_type"),
        "state": row.get("state"),
        "state_code": row.get("state_code"),
        "ref": row.get("ref"),
        "partner_id": int(row["partner_id"]) if row.get("partner_id") is not None else None,
        "partner_name": row.get("partner_name"),
        "label": row.get("label"),
        "debit": fmt_amount(row.get("debit")),
        "credit": fmt_amount(row.get("credit")),
        "running_balance": fmt_amount(row.get("running_balance")),
        # Single-currency system: account_move / account_move_line expose no
        # currency or amount_currency column, so no foreign-currency amount can
        # be reported and no conversion is invented.
        "amount_currency": None,
        "currency_code": None,
        "source_document_type": row.get("source_document_type"),
        "source_document_id": int(row["source_document_id"]) if row.get("source_document_id") is not None else None,
        "source_document_reference": row.get("source_document_reference"),
        "is_reversal": bool(row.get("is_reversal")),
    }


def _totals_from_rows(rows: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    if not rows:
        return {
            "opening_balance": "0.00",
            "period_debit": "0.00",
            "period_credit": "0.00",
            "net_movement": "0.00",
            "closing_balance": "0.00",
            "transaction_count": 0,
            "account_count": 0,
        }
    first = rows[0]
    return {
        "opening_balance": fmt_amount(first.get("total_opening_balance")),
        "period_debit": fmt_amount(first.get("total_period_debit")),
        "period_credit": fmt_amount(first.get("total_period_credit")),
        "net_movement": fmt_amount(first.get("total_net_movement")),
        "closing_balance": fmt_amount(first.get("total_closing_balance")),
        "transaction_count": int(first.get("total_transaction_count") or 0),
        "account_count": int(first.get("total_account_count") or 0),
    }


# ---------------------------------------------------------------------------
# Snapshot helper (export consistency)
# ---------------------------------------------------------------------------
@asynccontextmanager
async def _read_snapshot():
    """Yield a connection inside a REPEATABLE READ read-only transaction."""
    pool = DatabaseHandler._pool  # noqa: SLF001 - project-wide singleton pool
    if pool is None:
        await DatabaseHandler.init_pool()
        pool = DatabaseHandler._pool
    if pool is None:
        raise RuntimeError("Database pool is not initialised.")
    async with pool.acquire() as conn:
        async with conn.transaction(isolation="repeatable_read", readonly=True):
            # Export keyset chunks execute the same statement repeatedly.  Let
            # PostgreSQL keep using the custom plan (parameter-aware) instead of
            # switching to a generic plan after a few executions -- the generic
            # plan for the window query is an order of magnitude slower.
            await conn.execute("SET LOCAL plan_cache_mode = 'force_custom_plan'")
            yield conn


# ---------------------------------------------------------------------------
# Public calculation API
# ---------------------------------------------------------------------------
async def _apply_account_types(filters: Dict[str, Any]) -> Dict[str, Any]:
    """Resolve mixed ID/code ``account_types`` to the applied list of codes."""
    values = filters.get("account_types")
    if not values or all(isinstance(value, str) for value in values):
        return filters
    resolved = await resolve_account_types(values)
    updated = dict(filters)
    updated["account_types"] = resolved
    return updated


async def get_account_summary(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
) -> Dict[str, Any]:
    """Return the account summary (one SQL aggregate pass)."""
    filters = await _apply_account_types(filters)
    params = _summary_params(filters, station_ids)
    res = await DatabaseHandler.execute_query(SUMMARY_SQL, params=params, result="all")
    if not res.get("status"):
        error_logger.error("General Ledger summary query failed: %s", res.get("message"))
        raise RuntimeError(res.get("message") or "Unable to build the General Ledger summary.")
    rows = res.get("data") or []
    accounts = [_account_from_summary_row(row) for row in rows]
    return {
        "filters": filters,
        "scope": "admin" if station_ids is None else "client",
        "currency": currency_payload(),
        "accounts": accounts,
        "totals": _totals_from_rows(rows),
        "generated_at": generated_at(),
    }


async def get_account_transactions(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    account_id: int,
    page: int,
    page_size: int,
) -> Dict[str, Any]:
    """Return one account's paginated journal items with running balances."""
    filters = await _apply_account_types(filters)
    meta = await fetch_account_meta(account_id)
    params = _transactions_params(filters, station_ids, account_id, page, page_size)
    res = await DatabaseHandler.execute_query(TRANSACTIONS_SQL, params=params, result="all")
    if not res.get("status"):
        error_logger.error("General Ledger transactions query failed: %s", res.get("message"))
        raise RuntimeError(res.get("message") or "Unable to load the General Ledger transactions.")
    rows = res.get("data") or []

    opening_debit = opening_credit = period_debit = period_credit = _ZERO
    total = 0
    if rows:
        first = rows[0]
        opening_debit = to_decimal(first["opening_debit"])
        opening_credit = to_decimal(first["opening_credit"])
        period_debit = to_decimal(first["period_debit"])
        period_credit = to_decimal(first["period_credit"])
        total = int(first["transaction_count"] or 0)
        meta = {
            "account_id": int(first["account_id"]),
            "account_code": first["account_code"],
            "account_name": first["account_name"],
            "account_type": first["account_type"],
            "account_type_id": first["account_type_id"],
            "account_group_id": first["account_group_id"],
            "parent_name": first["parent_name"],
        }
    else:
        # Page beyond the last page (or a genuinely empty account): the totals
        # must still describe the whole filtered account, never zeros.
        totals_res = await DatabaseHandler.execute_query(
            TRANSACTION_TOTALS_SQL,
            params=_transactions_totals_params(filters, station_ids, account_id),
            result="one",
        )
        if not totals_res.get("status"):
            error_logger.error(
                "General Ledger transaction totals query failed: %s", totals_res.get("message")
            )
            raise RuntimeError(
                totals_res.get("message") or "Unable to load the General Ledger transactions."
            )
        totals_row = totals_res.get("data")
        if isinstance(totals_row, dict):
            opening_debit = to_decimal(totals_row.get("opening_debit"))
            opening_credit = to_decimal(totals_row.get("opening_credit"))
            period_debit = to_decimal(totals_row.get("period_debit"))
            period_credit = to_decimal(totals_row.get("period_credit"))
            total = int(totals_row.get("transaction_count") or 0)

    account = _account_from_values(
        meta, opening_debit, opening_credit, period_debit, period_credit, total
    )

    transactions = [_transaction_from_row(row) for row in rows]
    return {
        "account": account,
        "opening_balance": account["opening_balance"],
        "period_debit": account["period_debit"],
        "period_credit": account["period_credit"],
        "closing_balance": account["closing_balance"],
        "transaction_count": total,
        "transactions": transactions,
        "pagination": {
            "page": page,
            "page_size": page_size,
            "total": total,
            "total_pages": (total + page_size - 1) // page_size if total else 0,
        },
    }


async def get_company_context(
    station_ids: Optional[Sequence[int]],
    company_id: Optional[int],
) -> Dict[str, Any]:
    """Resolve display names for the export header (single query)."""
    if not station_ids:
        return {
            "station_label": "All Industries",
            "company_label": "Nexora ERP",
        }
    res = await DatabaseHandler.execute_query(
        """
        SELECT fs.id, fs.name AS station_name, fc.name AS company_name
        FROM industry fs
        LEFT JOIN fuel_company fc ON fc.id = fs.fuel_company_id
        WHERE fs.id = ANY($1::int[])
        ORDER BY fs.id;
        """,
        params=[list(station_ids)],
        result="all",
    )
    rows = res.get("data") or [] if res.get("status") else []
    station_names = [row.get("station_name") or f"Station {row.get('id')}" for row in rows]
    company_names: List[str] = []
    for row in rows:
        name = row.get("company_name")
        if name and name not in company_names:
            company_names.append(name)
    if company_id and not company_names:
        res2 = await DatabaseHandler.execute_query(
            "SELECT name FROM fuel_company WHERE id = $1;",
            params=[company_id],
            result="one",
        )
        if res2.get("status") and res2.get("data"):
            company_names.append(str(res2["data"]))
    return {
        "station_label": ", ".join(station_names) if station_names else "All Industries",
        "company_label": ", ".join(company_names) if company_names else "Nexora ERP",
        "company_name": ", ".join(company_names) if company_names else None,
        "industry_names": station_names,
    }


async def iter_export_chunks(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    chunk_size: int = 1000,
) -> AsyncIterator[Dict[str, Any]]:
    """Stream the export dataset in **bounded** pieces, inside one read snapshot.

    Events, in order::

        {"kind": "meta", ...}                            exactly once
        {"kind": "account_start", "account": {...}}      once per account
        {"kind": "lines", "account": {...}, "lines": []} once per fetched chunk
        {"kind": "account_end", "account": {...}}        once per account

    Only one keyset chunk (``chunk_size`` journal items, max 5000) is alive at a
    time, so the export writers never hold a whole account (let alone the whole
    ledger) in memory.  Every query runs inside the same REPEATABLE READ
    snapshot: a concurrent posting/reversal cannot change the emitted rows.
    """
    chunk_size = max(1, min(int(chunk_size), 5000))
    filters = await _apply_account_types(filters)
    async with _read_snapshot() as conn:
        summary_rows = await conn.fetch(SUMMARY_SQL, *_summary_params(filters, station_ids))
        summary_rows = [dict(row) for row in summary_rows]
        accounts = [_account_from_summary_row(row) for row in summary_rows]

        context = await get_company_context(station_ids, filters.get("company_id"))
        yield {
            "kind": "meta",
            "filters": filters,
            "scope": "admin" if station_ids is None else "client",
            "currency": currency_payload(),
            "accounts": accounts,
            "totals": _totals_from_rows(summary_rows),
            "generated_at": generated_at(),
            "company": context,
            "company_name": context.get("company_name"),
            "industry_names": context.get("industry_names") or [],
        }

        index = 0
        current_key: Optional[Tuple[str, int]] = None
        cursor = None
        total_accounts = len(accounts)
        open_account = False

        def _acc_key(position: int) -> Tuple[str, int]:
            return (accounts[position]["account_code"], accounts[position]["account_id"])

        def _start_event(position: int) -> Dict[str, Any]:
            return {"kind": "account_start", "account": accounts[position]}

        def _end_event(position: int) -> Dict[str, Any]:
            return {"kind": "account_end", "account": accounts[position]}

        while True:
            params = _export_lines_params(filters, station_ids, cursor, chunk_size)
            rows = await conn.fetch(EXPORT_LINES_SQL, *params)
            if not rows:
                break
            position = 0
            while position < len(rows):
                key = (rows[position]["account_code"], int(rows[position]["account_id"]))
                if current_key != key:
                    if open_account:
                        yield _end_event(index)
                        index += 1
                        open_account = False
                    current_key = key
                    # Accounts that sort before this key have no journal items.
                    while index < total_accounts and _acc_key(index) < key:
                        yield _start_event(index)
                        yield _end_event(index)
                        index += 1
                    yield _start_event(index)
                    open_account = True
                stop = position
                while stop < len(rows):
                    row_key = (rows[stop]["account_code"], int(rows[stop]["account_id"]))
                    if row_key != key:
                        break
                    stop += 1
                yield {
                    "kind": "lines",
                    "account": accounts[index],
                    "lines": [_transaction_from_row(dict(raw)) for raw in rows[position:stop]],
                }
                position = stop

            last = dict(rows[-1])
            cursor = (
                last["account_code"],
                int(last["account_id"]),
                last["date"],
                int(last["move_id"]),
                int(last["line_id"]),
            )
            if len(rows) < chunk_size:
                break

        if open_account:
            yield _end_event(index)
            index += 1
        while index < total_accounts:
            yield _start_event(index)
            yield _end_event(index)
            index += 1


async def iter_export_sections(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    chunk_size: int = 1000,
) -> AsyncIterator[Dict[str, Any]]:
    """Account-section view over :func:`iter_export_chunks` (compatibility API).

    ``get_export_dataset`` and the tests use this; the xlsx/pdf writers consume
    :func:`iter_export_chunks` directly so they never buffer a whole account.
    """
    lines: List[Dict[str, Any]] = []
    async for event in iter_export_chunks(filters, station_ids, chunk_size=chunk_size):
        kind = event["kind"]
        if kind == "meta":
            yield event
        elif kind == "account_start":
            lines = []
        elif kind == "lines":
            lines.extend(event["lines"])
        elif kind == "account_end":
            yield {"kind": "account", "account": event["account"], "lines": lines}
            lines = []


async def get_export_dataset(
    filters: Dict[str, Any],
    station_ids: Optional[Sequence[int]],
    chunk_size: int = 1000,
) -> Dict[str, Any]:
    """Materialise the streamed export sections (used by the writers/tests)."""
    meta: Dict[str, Any] = {}
    sections: List[Dict[str, Any]] = []
    async for event in iter_export_sections(filters, station_ids, chunk_size=chunk_size):
        if event["kind"] == "meta":
            meta = event
        else:
            sections.append(event)
    meta["sections"] = sections
    return meta


def empty_summary_row(account: Dict[str, Any]) -> Dict[str, Any]:
    """Backwards-compatible alias kept for the export writers."""
    return account


__all__ = [
    "MAX_DATE_RANGE_DAYS",
    "PERIOD_CHOICES",
    "SOURCE_DOCUMENT_COLUMNS",
    "client_reporting_access",
    "admin_reporting_access",
    "currency_payload",
    "fetch_account_meta",
    "fmt_amount",
    "generated_at",
    "get_account_summary",
    "get_account_transactions",
    "get_company_context",
    "iter_export_chunks",
    "iter_export_sections",
    "get_export_dataset",
    "iter_export_sections",
    "normalize_filters",
    "normalize_pagination",
    "resolve_scope",
    "to_decimal",
    "validate_account_ids",
]
