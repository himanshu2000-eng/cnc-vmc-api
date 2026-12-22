"""Day Book Report API (read-only)."""

from __future__ import annotations

import datetime as _dt

from typing import Any

from fastapi import APIRouter, Body, Depends, Request

from fastapi.responses import JSONResponse, Response

from application.models.mobile_users import get_auth_dictionary, login_required

from application.schemas.request.day_book_report import DayBookFilterRequest

from services import day_book_service as db

from services import general_ledger_service as gl

from services.log_service import log_api_activity

router = APIRouter()

def _error(message: str, status_code: int = 200) -> JSONResponse:
    return JSONResponse(status_code=status_code, content={"code": 1, "status": False, "message": message})

def _apply_default_period(body: dict) -> None:
    has_from = bool(body.get("date_from"))
    has_to = bool(body.get("date_to"))
    if has_from and has_to:
        return
    today = _dt.date.today()
    if not has_from and not has_to:
        first = today.replace(day=1)
        next_month = (first + _dt.timedelta(days=32)).replace(day=1)
        body["date_from"] = first.isoformat()
        body["date_to"] = (next_month - _dt.timedelta(days=1)).isoformat()
    elif has_from:
        try:
            parsed = _dt.date.fromisoformat(str(body["date_from"])[:10])
        except ValueError:
            return
        first = parsed.replace(day=1)
        next_month = (first + _dt.timedelta(days=32)).replace(day=1)
        body["date_to"] = (next_month - _dt.timedelta(days=1)).isoformat()
    else:
        try:
            parsed = _dt.date.fromisoformat(str(body["date_to"])[:10])
        except ValueError:
            return
        body["date_from"] = parsed.replace(day=1).isoformat()

async def _prepare(body: DayBookFilterRequest, dictionary: Any):
    payload = body.model_dump(exclude_none=True)
    if not (gl.admin_reporting_access(dictionary) or gl.client_reporting_access(dictionary)):
        raise PermissionError("Access Denied.")
    _apply_default_period(payload)
    base = gl.normalize_filters(payload)
    station_id = payload.get("industry_id")
    if station_id is not None:
        base["industry_ids"] = [station_id]
    scope, station_ids = await gl.resolve_scope(dictionary, base)
    return db.build_filters(payload, base), scope, station_ids

@router.post("/reports/day-book", tags=["Day Book"], summary="Day Book Report")
@log_api_activity("DayBook", "DayBookReport")
@login_required
async def get_day_book(request: Request, body: DayBookFilterRequest = Body(default=DayBookFilterRequest()), dictionary: dict = Depends(get_auth_dictionary)):
    try:
        filters, scope, station_ids = await _prepare(body, dictionary)
        return await db.get_report(filters, scope, station_ids)
    except PermissionError as exc:
        return _error(str(exc) or "Access Denied.", status_code=403)
    except ValueError as exc:
        return _error(str(exc))
    except Exception:
        gl.error_logger.exception("Day Book report failed")
        return _error("The Day Book report could not be generated.", status_code=500)

@router.post("/reports/day-book/export", tags=["Day Book"], summary="Export the Day Book Report")
@log_api_activity("DayBook", "DayBookExport")
@login_required
async def export_day_book(request: Request, body: DayBookFilterRequest = Body(default=DayBookFilterRequest()), dictionary: dict = Depends(get_auth_dictionary)):
    try:
        filters, scope, station_ids = await _prepare(body, dictionary)
        export_format = str(body.export_format or body.format or "xlsx").strip().lower()
        if export_format not in ("xlsx", "pdf"):
            raise ValueError("export_format must be xlsx or pdf.")
        dataset = await db.load_export_dataset(filters, scope, station_ids)
        if export_format == "xlsx":
            content = db.export_xlsx(dataset)
            media_type = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        else:
            content = db.export_pdf(dataset)
            media_type = "application/pdf"
        filename = f"day-book-{filters['date_from'].isoformat()}-{filters['date_to'].isoformat()}.{export_format}"
        return Response(content=content, media_type=media_type, headers={"Content-Disposition": f'attachment; filename="{filename}"'})
    except PermissionError as exc:
        return _error(str(exc) or "Access Denied.", status_code=403)
    except ValueError as exc:
        return _error(str(exc))
    except Exception:
        gl.error_logger.exception("Day Book export failed")
        return _error("The Day Book export could not be generated.", status_code=500)
