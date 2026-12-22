"""Shared helpers for the multi-select Industry filter on client reports.

The client reports (Balance Sheet, Profit & Loss, Cash Flow Statement) accept an
optional ``industry_ids`` array. The array is validated against the stations
the authenticated user can access and then forwarded to the stored procedures,
which fall back to the active station when the array is empty.
"""

import logging
from typing import Any, Dict, List, Optional, Tuple

from services.db_service import DatabaseHandler

error_logger = logging.getLogger(__name__)

INVALID_LIST_MESSAGE = "industry_ids must be a non-empty list of positive integer IDs."
ACCESS_DENIED_MESSAGE = "You do not have access to the selected fuel station(s)."
STATION_REQUIRED_MESSAGE = "Fuel station not selected."


def _positive_int(value: Any) -> Optional[int]:
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        return None
    return parsed if parsed > 0 else None

def _auth_data(dictionary: Any) -> Dict[str, Any]:
    if not isinstance(dictionary, dict):
        return {}
    data = dictionary.get("data")
    if isinstance(data, dict) and data:
        return data
    return {k: v for k, v in dictionary.items() if k != "data"}


def sanitise_industry_ids(value: Any) -> Optional[List[int]]:
    """Return a validated, de-duplicated list of station IDs.

    ``None`` means "not supplied" (the caller should fall back to the active
    station). A non-list value or an empty list raises ``ValueError``.
    """
    if value is None:
        return None
    if not isinstance(value, list) or not value:
        raise ValueError(INVALID_LIST_MESSAGE)
    cleaned: List[int] = []
    for station_id in value:
        if type(station_id) is not int or station_id <= 0:
            raise ValueError(INVALID_LIST_MESSAGE)
        cleaned.append(station_id)
    return list(dict.fromkeys(cleaned))


async def _accessible_industry_ids(user_id: int, station_ids: List[int]) -> set:
    sql = (
        "SELECT DISTINCT rel.industry_id "
        "FROM mobile_users_industry_rel rel "
        "WHERE rel.mobile_user_id = $1 AND rel.industry_id = ANY($2::int[]);"
    )
    res = await DatabaseHandler.execute_query(sql, params=[user_id, station_ids], result="all")
    if not res.get("status"):
        error_logger.error(
            "Unable to verify fuel station access for user_id=%s: %s",
            user_id,
            res.get("message"),
        )
        raise ValueError("Unable to verify fuel station access.")
    rows = res.get("data") or []
    accessible = set()
    for row in rows:
        if isinstance(row, dict):
            station_id = row.get("industry_id")
            if type(station_id) is int:
                accessible.add(station_id)
        elif type(row) is int:
            accessible.add(row)
    return accessible


async def resolve_client_industry_ids(
    dictionary: Any,
    requested: Optional[List[int]],
) -> Tuple[Optional[List[int]], Optional[str]]:
    """Resolve the fuel stations used by a client report request.

    Returns ``(industry_ids, error_message)``. When ``industry_ids`` is
    returned the request is valid; an empty/None list means the caller should
    omit the key so the stored procedure falls back to the active station.
    """
    auth_data = _auth_data(dictionary)
    user_id = _positive_int(auth_data.get("user_id"))

    explicit_selection = requested is not None and len(requested) > 0
    if explicit_selection:
        requested = sanitise_industry_ids(requested)

    if not explicit_selection:
        # No explicit filter: fall back to the user's active station. Access is
        # already enforced by the authenticated session, so no extra lookup.
        active_station_id = _positive_int(auth_data.get("industry_id"))
        if active_station_id is None:
            return None, STATION_REQUIRED_MESSAGE
        return [active_station_id], None

    if user_id is None:
        return None, STATION_REQUIRED_MESSAGE

    try:
        accessible = await _accessible_industry_ids(user_id, requested)
    except ValueError as exc:
        return None, str(exc)

    # The user's active station is always allowed, even for legacy accounts that
    # predate the access-mapping table.
    active_station_id = _positive_int(auth_data.get("industry_id"))
    if active_station_id is not None:
        accessible.add(active_station_id)

    if any(station_id not in accessible for station_id in requested):
        return None, ACCESS_DENIED_MESSAGE

    return requested, None


def context_industry_id(dictionary: Any, station_ids: List[int]) -> int:
    """Pick the station used for company metadata (PDF headers)."""
    auth_data = _auth_data(dictionary)
    active_station_id = _positive_int(auth_data.get("industry_id"))
    if active_station_id is not None and active_station_id in station_ids:
        return active_station_id
    return station_ids[0]
