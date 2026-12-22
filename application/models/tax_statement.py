import json
from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, ForeignKey, Integer, String, Date, Text
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache
from application.models.mobile_users import login_required, get_auth_dictionary
from application.schemas.request.tax_statement import (
    GetTaxDashboardReportRequest,
    CreateTaxStatementRequest,
    GetTaxStatementListRequest,
    TaxStatementFormRequest,
    MarkTaxStatementInReviewRequest,
    ValidateTaxStatementRequest,
    SubmitTaxStatementRequest,
    PayTaxStatementRequest,
    CreateTaxAdjustmentRequest,
    CancelTaxStatementRequest,
    ResetTaxStatementToDraftRequest,
    GetReportsLedgerEntriesRequest,
    GetReportSummaryRequest,
    GetReportEntriesRequest,
    CreateReportStatementRequest,
    GetReportFormRequest,
    GetStatementListRequest,
    UpdateReportSettingsRequest,
    GetClosingEntryFormRequest,
    GetTaxRefundListRequest,
    GetTaxRefundFormRequest
)

router = APIRouter()


async def _invalidate_tax_accounting_caches():
    """Clear account move and payment Redis caches after tax journal/payment mutations."""
    try:
        patterns = (
            "industry_account_move_*",
            "*account_move_*fs_*",
            "industry_account_payment_*",
            "*account_payment_*fs_*",
            "*account_*fs_*",
        )
        all_keys = set()
        for pat in patterns:
            keys = await cache.keys(pat)
            if keys:
                all_keys.update(keys)
        if all_keys:
            await cache.delete(*all_keys)
    except Exception:
        pass


class tax_statement(Base):
    __tablename__ = 'tax_statement'

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    report_type_id = Column(Integer, ForeignKey("tax_report_type.id"), nullable=True)
    from_date = Column(Date, nullable=False)
    to_date = Column(Date, nullable=False)
    file_date = Column(Date, nullable=True)
    name = Column(String, nullable=True)
    reference = Column(String, nullable=True)
    remarks = Column(Text, nullable=True)
    state_id = Column(Integer, ForeignKey("tax_statement_state_master.id"), nullable=True)
    closing_move_id = Column(Integer, ForeignKey("account_move.id"), nullable=True)


TaxStatement = tax_statement


class tax_statement_industry_rel(Base):
    __tablename__ = 'tax_statement_industry_rel'

    id = Column(Integer, primary_key=True)
    tax_statement_id = Column(Integer, ForeignKey("tax_statement.id", ondelete="CASCADE"), nullable=False, index=True)
    industry_id = Column(Integer, ForeignKey("industry.id", ondelete="CASCADE"), nullable=False, index=True)


TaxStatementIndustryRel = tax_statement_industry_rel


def _tax_access_denied() -> dict:
    return {'code': 1, 'status': False, 'message': 'Access Denied.'}


def _parse_optional_positive_int(value) -> int | None:
    try:
        parsed = int(value)
        return parsed if parsed > 0 else None
    except (TypeError, ValueError):
        return None


async def _resolve_tax_report_type(request_body: dict) -> str:
    raw_type = request_body.get('report_type') or request_body.get('type')
    if isinstance(raw_type, str) and raw_type.strip():
        return raw_type.strip().lower()

    report_type_id = _parse_optional_positive_int(request_body.get('report_type_id'))
    if report_type_id:
        rt_res = await DatabaseHandler.execute_query(
            "SELECT LOWER(TRIM(code)) FROM tax_report_type WHERE id = $1 LIMIT 1",
            params=[report_type_id],
        )
        if rt_res.get('status') and isinstance(rt_res.get('data'), str) and rt_res['data']:
            return rt_res['data'].strip().lower()

    statement_id = _parse_optional_positive_int(request_body.get('statement_id'))
    if statement_id:
        stmt_res = await DatabaseHandler.execute_query(
            """
            SELECT LOWER(TRIM(rt.code))
            FROM tax_statement ts
            JOIN tax_report_type rt ON rt.id = ts.report_type_id
            WHERE ts.id = $1
            LIMIT 1
            """,
            params=[statement_id],
        )
        if stmt_res.get('status') and isinstance(stmt_res.get('data'), str) and stmt_res['data']:
            return stmt_res['data'].strip().lower()

    move_id = (
        _parse_optional_positive_int(request_body.get('closing_move_id'))
        or _parse_optional_positive_int(request_body.get('move_id'))
        or _parse_optional_positive_int(request_body.get('id'))
        or _parse_optional_positive_int(request_body.get('rec_id'))
    )
    if move_id:
        move_res = await DatabaseHandler.execute_query(
            """
            SELECT LOWER(TRIM(rt.code))
            FROM account_move am
            JOIN tax_statement ts ON ts.id = am.tax_statement_id
            JOIN tax_report_type rt ON rt.id = ts.report_type_id
            WHERE am.id = $1
            LIMIT 1
            """,
            params=[move_id],
        )
        if move_res.get('status') and isinstance(move_res.get('data'), str) and move_res['data']:
            return move_res['data'].strip().lower()

    return ''


def _check_report_settings_update_access(dictionary: dict, request_body: dict) -> dict | None:
    user_data = (dictionary or {}).get('data') or {}
    if user_data.get('is_super_user'):
        return None

    has_vat = bool(user_data.get('client_manage_vat_report'))
    has_gst = bool(user_data.get('client_manage_gst_report'))
    vat_keys = ('vat_start_date', 'vat_payment_partner_id', 'vat_period_type', 'vat_filing_deadline_days')
    gst_keys = ('gst_start_date', 'gst_payment_partner_id', 'gst_period_type', 'gst_filing_deadline_days')
    touches_vat = any(request_body.get(k) is not None for k in vat_keys)
    touches_gst = any(request_body.get(k) is not None for k in gst_keys)

    if touches_vat and not has_vat:
        return _tax_access_denied()
    if touches_gst and not has_gst:
        return _tax_access_denied()
    if not touches_vat and not touches_gst and not (has_vat or has_gst):
        return _tax_access_denied()
    return None


async def _check_tax_report_access(
    dictionary: dict,
    request_body: dict,
    *,
    default_report_type: str = '',
    allow_either_when_unspecified: bool = False,
) -> dict | None:
    user_data = (dictionary or {}).get('data') or {}
    if user_data.get('is_super_user'):
        return None

    has_vat = bool(user_data.get('client_manage_vat_report'))
    has_gst = bool(user_data.get('client_manage_gst_report'))
    resolved_type = await _resolve_tax_report_type(request_body) or default_report_type

    if resolved_type == 'vat':
        return None if has_vat else _tax_access_denied()
    if resolved_type == 'gst':
        return None if has_gst else _tax_access_denied()
    if allow_either_when_unspecified:
        return None if (has_vat or has_gst) else _tax_access_denied()
    return _tax_access_denied()


# 1. Tax Dashboard Report (Live calculation from account_move_line)
@router.post(
    '/get-tax-dashboard-report',
    tags=["Tax Reports"],
    summary="Get Tax Dashboard Report",
    description="Calculates live tax summary KPI cards (Output Tax, Input Tax, Previous Credit, Net Tax, Net Payable) and detailed transaction ledger from journal lines for a chosen period and report type (VAT or GST).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Dashboard Report Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "period": {
                                        "from_date": "2026-10-01",
                                        "to_date": "2026-10-31",
                                        "report_type_id": 1,
                                        "report_type_code": "vat"
                                    },
                                    "summary": {
                                        "output_tax": 15000.00,
                                        "input_tax": 6000.00,
                                        "net_tax": 9000.00,
                                        "tax_credit": 2000.00,
                                        "net_payable_tax": 7000.00,
                                        "adjustment_credit": 0.00,
                                        "adjustment_debit": 0.00,
                                        "net_adjustment": 0.00,
                                        "total_fuel_litres_sold": 45000.0,
                                        "total_fuel_litres_purchased": 50000.0
                                    },
                                    "statement_info": {
                                        "is_statement_created": False,
                                        "statement_id": None,
                                        "statement_name": None,
                                        "status": "unfiled",
                                        "status_name": "Unfiled",
                                        "is_locked": False
                                    },
                                    "transactions": {
                                        "total_records": 120,
                                        "total_pages": 3,
                                        "page": 1,
                                        "page_size": 50,
                                        "data": []
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetTaxDashboardReport")
@login_required
async def get_tax_dashboard_report(
    request: Request,
    body: GetTaxDashboardReportRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetTaxDashboardReportRequest`.
            Extracts report_type ('vat' or 'gst'), from_date, to_date, industry_id, page, limit, and search_word.
            Defaults industry_id from session context if omitted.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_tax_dashboard_report($1)` passing JSON-encoded parameters.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { 'period': ..., 'summary': ..., 'statement_info': ..., 'transactions': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_tax_dashboard_report($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 2. Create Tax Statement (Draft)
@router.post(
    '/create-tax-statement',
    tags=["Tax Statement"],
    summary="Create Tax Statement (Draft)",
    description="Creates a new Tax statement in Draft state for a fuel station and locks unfiled period journal moves.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Statement Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax Statement created in Draft state successfully.",
                                "data": {
                                    "id": 1,
                                    "statement_id": 1,
                                    "name": "VAT/2026/10/10",
                                    "from_date": "2026-10-01",
                                    "to_date": "2026-10-31",
                                    "status": "draft"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "CreateTaxStatement")
@login_required
async def create_tax_statement(
    request: Request,
    body: CreateTaxStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `CreateTaxStatementRequest`.
            Extracts report_type, from_date, to_date, industry_id, name, reference, and remarks.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.create_tax_statement($1)` which validates date overlap,
            inserts header in tax_statement table with draft state, and associates unfiled account_move records.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': ..., 'data': { 'id': ..., 'statement_id': ..., 'status': 'draft' } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_tax_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 3. Get Tax Statement List
@router.post(
    '/get-tax-statement-list',
    tags=["Tax Statement"],
    summary="Get Tax Statement List",
    description="Retrieves a paginated list of tax statements filtered by report type, station, and date.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Statements List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 10,
                                "total_pages": 1,
                                "page": 1,
                                "page_size": 50,
                                "data": [
                                    {
                                        "id": 1,
                                        "statement_id": 1,
                                        "name": "VAT/2026/10/10",
                                        "reference": "CHALLAN-OCT",
                                        "from_date": "2026-10-01",
                                        "to_date": "2026-10-31",
                                        "status": "draft",
                                        "status_name": "Draft",
                                        "industry_id": 1,
                                        "station_name": "Station Alpha"
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "GetTaxStatementList")
@login_required
async def get_tax_statement_list(
    request: Request,
    body: GetTaxStatementListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetTaxStatementListRequest`.
            Extracts report_type, status, from_date, to_date, industry_ids, page, limit, and search_word.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_statement_list($1)` with multi-station aggregation and pagination.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page': ..., 'data': [...] }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_statement_list($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 4. Get Tax Statement Form View
@router.post(
    '/get-tax-statement-form',
    tags=["Tax Statement"],
    summary="Get Tax Statement Form View",
    description="Fetches full details of a specific tax statement including its calculated summary.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Statement Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "VAT/2026/10/10",
                                    "reference": "REF-001",
                                    "industry_id": 1,
                                    "from_date": "2026-10-01",
                                    "to_date": "2026-10-31",
                                    "status": "draft",
                                    "status_name": "Draft",
                                    "summary": {
                                        "output_tax": 15000.00,
                                        "input_tax": 6000.00,
                                        "net_tax": 9000.00,
                                        "net_payable": 9000.00
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "GetTaxStatementForm")
@login_required
async def get_tax_statement_form(
    request: Request,
    body: TaxStatementFormRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `TaxStatementFormRequest`.
            Extracts statement_id (or id) and optional industry_id.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_tax_statement_form($1)` to fetch header details and computed summary.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { 'id': ..., 'name': ..., 'summary': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_tax_statement_form($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 5. Mark Tax Statement In Review
@router.post(
    '/mark-in-review-tax-statement',
    tags=["Tax Statement"],
    summary="Mark Tax Statement In Review",
    description="Transitions a Tax statement from Draft to In Review state.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Statement Marked In Review",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Statement marked In Review."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "MarkTaxStatementInReview")
@login_required
async def mark_in_review_tax_statement(
    request: Request,
    body: MarkTaxStatementInReviewRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `MarkTaxStatementInReviewRequest`.
            Extracts statement_id.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.mark_tax_statement_in_review($1)` to transition state to 'in_review'.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Statement marked In Review.' }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.mark_tax_statement_in_review($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 6. Validate Tax Statement (In Review -> Reviewed)
@router.post(
    '/validate-tax-statement',
    tags=["Tax Statement"],
    summary="Validate Tax Statement (Reviewed)",
    description="Validates a statement in In Review state and marks it as Reviewed. When a payment method (payment_type_id) is supplied and the statement has a net payable amount, the closing journal entry credits that payment method's Cash/Bank account instead of the Tax Payable account.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Statement Validated and Closing Entry Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Statement validated and closing journal entry created successfully.",
                                "data": {
                                    "id": 1,
                                    "statement_id": 1,
                                    "status": "reviewed",
                                    "closing_move_id": 501,
                                    "closing_move_name": "TAX/2026/10",
                                    "sales_vat": 15000.00,
                                    "purchase_vat": 6000.00,
                                    "credit_utilized": 2000.00,
                                    "net_payable_vat": 7000.00,
                                    "paid_amount": 7000.00,
                                    "payment_type_id": 1,
                                    "payment_account_id": 3,
                                    "payment_method_name": "Cash"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "ValidateTaxStatement")
@login_required
async def validate_tax_statement(
    request: Request,
    body: ValidateTaxStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `ValidateTaxStatementRequest`.
            Extracts statement_id, optional remarks, and the optional payment method
            (payment_type_id / payment_account_id / payment_date).

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.validate_tax_statement($1)` which:
            - Netts output tax against input tax and rolling prior tax credits.
            - Posts a balanced closing journal entry in account_move/account_move_line.
            - When a payment method is supplied and the statement has a net payable amount,
              the closing entry credits the selected payment method's Cash/Bank account
              instead of the Tax Payable account (payment is recorded at validation time)
              and is dated with the payment date.
            - Updates statement state to 'reviewed'.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { 'statement_id': ..., 'status': 'reviewed', 'closing_move_id': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.validate_tax_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 7. Submit Tax Statement (Reviewed -> Submitted)
@router.post(
    '/submit-tax-statement',
    tags=["Tax Statement"],
    summary="Submit Tax Statement",
    description="Marks a Tax statement as Submitted and permanently locks the period.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Statement Submitted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Statement submitted and period locked."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "SubmitTaxStatement")
@login_required
async def submit_tax_statement(
    request: Request,
    body: SubmitTaxStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `SubmitTaxStatementRequest`.
            Extracts statement_id.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.submit_tax_statement($1)` to transition state to 'submitted'
            and stamp the filing date (`file_date = CURRENT_DATE`), permanently locking the period.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Statement submitted and period locked.' }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.submit_tax_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 8. Pay Tax Statement
@router.post(
    '/pay-tax-statement',
    tags=["Tax Statement"],
    summary="Pay Tax Statement",
    description="Registers tax payment voucher against a submitted tax statement and marks it as Paid.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Payment Recorded",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax Statement paid successfully. Liability cleared and bank entry recorded.",
                                "data": {
                                    "statement_id": 1,
                                    "payment_move_id": 503,
                                    "amount": 50000.00,
                                    "payment_date": "2026-11-10",
                                    "status": "paid"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "PayTaxStatement")
@login_required
async def pay_tax_statement(
    request: Request,
    body: PayTaxStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `PayTaxStatementRequest`.
            Extracts statement_id, payment amount, payment_date, payment_account_id, reference, and remarks.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.pay_tax_statement($1)` to record payment voucher and mark statement as 'paid'.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Tax Statement marked as Paid successfully.' }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.pay_tax_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 9. Create Tax Adjustment (1 account_move + 2 account_move_line entries)
@router.post(
    '/create-tax-adjustment',
    tags=["Tax Statement"],
    summary="Create Tax Adjustment",
    description="Creates a balanced 2-line journal entry for tax adjustments linked to a tax statement.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Adjustment Entry Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax Adjustment journal entry created successfully.",
                                "data": {
                                    "move_id": 502,
                                    "amount": 500.00
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "CreateTaxAdjustment")
@login_required
async def create_tax_adjustment(
    request: Request,
    body: CreateTaxAdjustmentRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `CreateTaxAdjustmentRequest`.
            Extracts statement_id, amount, adjustment_type ('credit' or 'debit', also supports 'increase_tax'/'decrease_tax'), account_id, reference, remarks.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.create_tax_adjustment($1)` generating a 2-line balanced journal entry in account_move/line.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': ..., 'data': { 'move_id': ..., 'amount': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_tax_adjustment($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
        if response.get('status'):
            await _invalidate_tax_accounting_caches()
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 10. Reset Tax Statement To Draft
@router.post(
    '/reset-tax-statement-to-draft',
    tags=["Tax Statement"],
    summary="Reset Tax Statement To Draft",
    description="Resets a reviewed or in-review statement back to Draft state.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Statement Reset to Draft Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Statement reset to Draft and closing entry deleted successfully.",
                                "data": {
                                    "id": 1,
                                    "statement_id": 1,
                                    "status": "draft"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "ResetTaxStatementToDraft")
@login_required
async def reset_tax_statement_to_draft(
    request: Request,
    body: ResetTaxStatementToDraftRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `ResetTaxStatementToDraftRequest`.
            Extracts statement_id.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.reset_tax_statement_to_draft($1)` which:
            - Deletes active closing journal entries from account_move and account_move_line.
            - Updates statement state back to 'draft'.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': ..., 'data': { 'statement_id': ..., 'status': 'draft' } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.reset_tax_statement_to_draft($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 11. Cancel Tax Statement
@router.post(
    '/cancel-tax-statement',
    tags=["Tax Statement"],
    summary="Cancel Tax Statement",
    description="Cancels an active tax statement and unlinks its associated journal moves.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Statement Cancelled Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Statement cancelled, closing entry deleted, and moves unlocked."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxStatement", "CancelTaxStatement")
@login_required
async def cancel_tax_statement(
    request: Request,
    body: CancelTaxStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `CancelTaxStatementRequest`.
            Extracts statement_id.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.cancel_tax_statement($1)` which:
            - Validates that statement is not submitted or paid.
            - Deletes active closing journal entry if present.
            - Unlinks connected period account moves (resets tax_statement_id to NULL).
            - Updates statement state to 'cancelled'.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Statement cancelled, closing entry deleted, and moves unlocked.' }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.cancel_tax_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 12. Get Reports Ledger Entries (Sales, Purchases, Adjustments for VAT/GST)
@router.post(
    '/get-reports-ledger-entries',
    tags=["Tax Reports"],
    summary="Get Reports Ledger Entries",
    description="Returns list of tax ledger journal entries forming the summary for VAT or GST. Includes account id, account name, reference, and tax amounts.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Reports Ledger Entries Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "filter_status": "all",
                                "report_type": "vat",
                                "total_records": 45,
                                "total_pages": 1,
                                "page": 1,
                                "page_size": 80,
                                "total_debit": 6000.00,
                                "total_credit": 15000.00,
                                "net_balance": 9000.00,
                                "data": [
                                    {
                                        "id": 101,
                                        "move_id": 50,
                                        "statement_id": 1,
                                        "statement_name": "VAT/2026/10",
                                        "reference": "INV/001",
                                        "reference_name": "INV/001",
                                        "reference_type": "sale",
                                        "date": "2026-10-15",
                                        "account_id": 22,
                                        "account_code": "220000",
                                        "account_name": "Output VAT",
                                        "tax_id": 1,
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "base_amount": 1000.00,
                                        "debit": 0.00,
                                        "credit": 150.00,
                                        "is_statement_locked": False,
                                        "remarks": "Fuel sale"
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetReportsLedgerEntries")
@login_required
async def get_reports_ledger_entries(
    request: Request,
    body: GetReportsLedgerEntriesRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetReportsLedgerEntriesRequest`.
            Extracts report_type, from_date, to_date, industry_id, statement_id, status ('pending', 'filed', 'all'), search_word, page, limit.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_reports_ledger_entries($1)` to fetch detailed tax ledger records with account details.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'filter_status': ..., 'total_debit': ..., 'total_credit': ..., 'net_balance': ..., 'data': [...] }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_reports_ledger_entries($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 13. Get Report Summary (Unified VAT & GST, Multi-station)
@router.post(
    '/get-report-summary',
    tags=["Tax Reports"],
    summary="Get Report Summary",
    description="Unified report summary for VAT and GST. Supports multi-station aggregation or combined totals across accessible stations. Calculates live sales tax, purchase tax, net tax, rolling prior tax credit, and net payable.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Report Summary Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Report summary retrieved successfully.",
                                "data": {
                                    "report_type": "vat",
                                    "period_type": "monthly",
                                    "from_date": "2026-10-01",
                                    "to_date": "2026-10-31",
                                    "statement_id": 15,
                                    "statement_name": "VAT/2026/10/10",
                                    "status": "draft",
                                    "sales_taxable_amount": 100000.00,
                                    "purchase_taxable_amount": 40000.00,
                                    "sales_vat": 15000.00,
                                    "purchase_vat": 6000.00,
                                    "net_adjustment": 500.00,
                                    "net_vat": 9500.00,
                                    "previous_tax_credit": 2000.00,
                                    "net_payable_vat": 7500.00,
                                    "deadline_message": "Filing deadline is 20 Nov, 2026 (16 days remaining).",
                                    "message_color": "orange",
                                    "fuel_summary": [
                                        {
                                            "product_id": 1,
                                            "product_name": "Petrol (MS)",
                                            "is_fuel": True,
                                            "unit_name": "Litres",
                                            "sales_qty": 23500.00,
                                            "sales_taxable": 2350000.00,
                                            "sales_tax": 352500.00,
                                            "purchase_qty": 25000.00,
                                            "purchase_taxable": 2400000.00,
                                            "purchase_tax": 360000.00,
                                            "net_tax": -7500.00
                                        }
                                    ]
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetReportSummary")
@login_required
async def get_report_summary(
    request: Request,
    body: GetReportSummaryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetReportSummaryRequest`.
            Extracts report_type ('vat' or 'gst'), industry_ids array, from_date, and to_date.
            Auto-calculates period dates from last filed statement if omitted.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_report_summary($1)` with:
            - Multi-station consolidation.
            - Sweep of unfiled backdated moves into current open period.
            - Frozen snapshot if statement is already in 'submitted' or 'paid' status.
            - Strict monthly netting for rolling prior tax credits.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { 'sales_vat': ..., 'purchase_vat': ..., 'net_payable_vat': ..., 'deadline_message': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_report_summary($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 14. Get Report Entries (Unified VAT & GST, Direct account_move_line)
@router.post(
    '/get-report-entries',
    tags=["Tax Reports"],
    summary="Get Report Entries",
    description="Unified tax ledger entries list for VAT and GST sourced directly from account_move_line. Supports multi-station aggregation, pagination, and keyword search. Totals match summary calculations exactly.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Report Entries Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 125,
                                "total_pages": 2,
                                "page": 1,
                                "page_size": 80,
                                "total_sales_tax": 15000.00,
                                "total_purchase_tax": 6000.00,
                                "net_tax": 9000.00,
                                "data": [
                                    {
                                        "id": 1042,
                                        "move_id": 312,
                                        "move_name": "INV/2026/00125",
                                        "date": "2026-10-28",
                                        "partner_name": "Express Logistics Ltd",
                                        "name": "VAT 15% Output",
                                        "account_name": "Tax Received (VAT Output)",
                                        "account_code": "220000",
                                        "untaxed_amount": 5000.00,
                                        "quantity": 500.00,
                                        "unit_name": "Litres",
                                        "product_name": "Petrol (MS)",
                                        "debit": 0.00,
                                        "credit": 750.00,
                                        "station_name": "Station Alpha - Highway",
                                        "move_type": "invoice",
                                        "tax_statement_id": None,
                                        "is_payment": False,
                                        "is_closing": False,
                                        "is_entry": False,
                                        "is_refund": False
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetReportEntries")
@login_required
async def get_report_entries(
    request: Request,
    body: GetReportEntriesRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetReportEntriesRequest`.
            Extracts report_type, industry_ids array, from_date, to_date, search_word, page, and limit.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_report_entries($1)` which:
            - Synchronizes 100% with get_report_summary totals.
            - Supports multi-station aggregation and sweeping of prior unfiled moves.
            - Freezes data when period statement is in submitted/paid status.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_sales_tax': ..., 'total_purchase_tax': ..., 'net_tax': ..., 'data': [...] }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_report_entries($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 15. Create Report Statement (Unified VAT & GST, Draft State)
@router.post(
    '/create-report-statement',
    tags=["Tax Reports"],
    summary="Create Report Statement",
    description="Creates a new Tax/VAT statement in Draft state. Checks for active overlapping periods, generates statutory naming, and locks period account moves without posting closing moves yet.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Report Statement Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Report Statement created in Draft state successfully.",
                                "data": {
                                    "id": 1,
                                    "statement_id": 1,
                                    "name": "VAT/2026/10/10",
                                    "report_type": "vat",
                                    "from_date": "2026-10-01",
                                    "to_date": "2026-10-31",
                                    "status": "draft",
                                    "industry_ids": [1, 2],
                                    "linked_invoices_count": 85
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "CreateReportStatement")
@login_required
async def create_report_statement(
    request: Request,
    body: CreateReportStatementRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `CreateReportStatementRequest`.
            Extracts report_type, industry_ids array, from_date, to_date, name, reference, and remarks.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Station Scoping:
            A report statement always belongs to the session's active fuel station
            (the one selected in the industry switcher). The multi-station report
            filter is used for report display only and never widens the statement, so
            `industry_ids` is always narrowed to the active station.

        Database Integration:
            Invokes stored procedure `public.create_report_statement($1)` which:
            - Validates absence of active overlapping statements for the active station.
            - Inserts draft statement header and stamps `tax_statement_industry_rel` junction table.
            - Links all unfiled confirmed account moves up to to_date for the active station.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': ..., 'data': { 'statement_id': ..., 'status': 'draft', 'linked_invoices_count': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    try:
        fs_id = int(dictionary['data'].get('industry_id') or request_body.get('industry_id') or 0)
    except (TypeError, ValueError):
        fs_id = 0
    if fs_id <= 0:
        return {'code': 1, 'status': False, 'message': 'Fuel station not selected.'}

    # A statement is always created for the currently selected (active) fuel
    # station. The report's multi-station filter only affects report display and
    # must not widen the statement, so force the station list to the active one.
    request_body['industry_id'] = fs_id
    request_body['industry_ids'] = [fs_id]

    if denied := await _check_tax_report_access(dictionary, request_body, default_report_type='vat'):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_report_statement($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 16. Get Report Statement Form (Summary + Lines Connected to Statement)
@router.post(
    '/get-report-form',
    tags=["Tax Reports"],
    summary="Get Report Statement Form",
    description="Returns full statement details, calculated summary cards (including total_paid and remaining_balance), and all tax move lines connected to this statement matching the get-report-entries structure.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Report Statement Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Report statement form retrieved successfully.",
                                "data": {
                                    "statement_id": 1,
                                    "name": "VAT/2026/10/10",
                                    "report_type": "vat",
                                    "from_date": "2026-10-01",
                                    "to_date": "2026-10-31",
                                    "file_date": None,
                                    "status": "draft",
                                    "remarks": "October monthly VAT return",
                                    "stations": [
                                        {"id": 1, "name": "Station 1"},
                                        {"id": 2, "name": "Station 2"}
                                    ],
                                    "summary": {
                                        "sales_taxable_amount": 100000.00,
                                        "purchase_taxable_amount": 40000.00,
                                        "sales_vat": 15000.00,
                                        "purchase_vat": 6000.00,
                                        "net_adjustment": 500.00,
                                        "net_vat": 9500.00,
                                        "previous_tax_credit": 2000.00,
                                        "net_payable_vat": 7500.00,
                                        "deadline_message": "Filing deadline is 20 Nov, 2026 (14 days remaining).",
                                        "message_color": "orange",
                                        "fuel_summary": [
                                            {
                                                "product_id": 1,
                                                "product_name": "Petrol (MS)",
                                                "is_fuel": True,
                                                "unit_name": "Litres",
                                                "sales_qty": 23500.00,
                                                "sales_taxable": 2350000.00,
                                                "sales_tax": 352500.00,
                                                "purchase_qty": 25000.00,
                                                "purchase_taxable": 2400000.00,
                                                "purchase_tax": 360000.00,
                                                "net_tax": -7500.00
                                            }
                                        ]
                                    },
                                    "total_lines": 85,
                                    "lines": [
                                        {
                                            "id": 1042,
                                            "move_id": 312,
                                            "move_name": "INV/2026/00125",
                                            "date": "2026-10-28",
                                            "partner_name": "Express Logistics Ltd",
                                            "name": "VAT 15% Output",
                                            "account_name": "Tax Received (VAT Output)",
                                            "account_code": "220000",
                                            "untaxed_amount": 5000.00,
                                            "quantity": 500.00,
                                            "unit_name": "Litres",
                                            "product_name": "Petrol (MS)",
                                            "debit": 0.00,
                                            "credit": 750.00,
                                            "station_name": "North Highway Station"
                                        }
                                    ]
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetReportForm")
@login_required
async def get_report_form(
    request: Request,
    body: GetReportFormRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetReportFormRequest`.
            Extracts statement_id and optional industry_id.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_report_form($1)` which:
            - Auto-links unfiled moves if statement is in 'draft' status.
            - Computes multi-station summary totals, total_paid, remaining_balance, and prior tax credit.
            - Fetches all connected invoice and bill tax lines matching get-report-entries format.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { 'summary': ..., 'total_lines': ..., 'lines': [...] } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    fs_id = request_body.get('industry_id') or dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_report_form($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 17. Get Statement List (Unified VAT & GST, Multi-station, Pagination, Status Filters)
@router.post(
    '/get-statement-list',
    tags=["Tax Reports"],
    summary="Get Statement List",
    description="Returns a paginated list of tax/report statements. Supports industry_ids array (returns for all accessible stations if empty), report_type ('vat' or 'gst'), status filters, and search keyword.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Statement List Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 12,
                                "total_pages": 1,
                                "page": 1,
                                "page_size": 50,
                                "data": [
                                    {
                                        "id": 1,
                                        "statement_id": 1,
                                        "statement_name": "VAT/2026/10/10",
                                        "report_type": "vat",
                                        "report_type_name": "VAT",
                                        "from_date": "2026-10-01",
                                        "to_date": "2026-10-31",
                                        "file_date": None,
                                        "status": "draft",
                                        "status_name": "Draft",
                                        "closing_move_id": None,
                                        "closing_move_name": None,
                                        "is_multi_station": True,
                                        "station_count": 2,
                                        "stations": [{"id": 1, "name": "Station 1"}, {"id": 2, "name": "Station 2"}]
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetStatementList")
@login_required
async def get_statement_list(
    request: Request,
    body: GetStatementListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `GetStatementListRequest`.
            Extracts report_type, industry_ids array, status filter, date range, page, limit, and search_word.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_statement_list($1)` which aggregates statements across multi-station junction tables or fallback station.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page': ..., 'data': [...] }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_statement_list($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 18. Get Report Settings (User-level VAT & GST Configuration on mobile_users)
@router.get(
    '/get-report-settings',
    tags=["Tax Reports"],
    summary="Get Report Settings",
    description="Retrieves user-level VAT and GST period, start date, filing deadline, and Tax Authority partner configuration from mobile_users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Report Settings Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Report settings retrieved successfully.",
                                "data": {
                                    "vat_start_date": "2026-01-01",
                                    "vat_payment_partner_id": 10,
                                    "vat_payment_partner_name": "FTA / Tax Authority",
                                    "vat_period_type": "monthly",
                                    "vat_filing_deadline_days": 20,
                                    "gst_start_date": "2026-01-01",
                                    "gst_payment_partner_id": 11,
                                    "gst_payment_partner_name": "GST Authority",
                                    "gst_period_type": "monthly",
                                    "gst_filing_deadline_days": 20
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetReportSettings")
@login_required
async def get_report_settings(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Uses authenticated session user_id from auth dictionary (no request body required).

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_report_settings($1)` to read user-level
            VAT and GST configuration fields strictly from `mobile_users`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { 'vat_start_date': ..., 'gst_start_date': ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = {}
    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_report_settings($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 19. Update Report Settings (User-level VAT & GST Configuration on mobile_users)
@router.post(
    '/update-report-settings',
    tags=["Tax Reports"],
    summary="Update Report Settings",
    description="Updates user-level VAT and GST start dates, payment partners, period types, and filing deadline days strictly on mobile_users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Report Settings Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Report settings updated successfully.",
                                "data": {
                                    "vat_start_date": "2026-01-01",
                                    "vat_payment_partner_id": 10,
                                    "vat_payment_partner_name": "FTA / Tax Authority",
                                    "vat_period_type": "monthly",
                                    "vat_filing_deadline_days": 20,
                                    "gst_start_date": "2026-01-01",
                                    "gst_payment_partner_id": 11,
                                    "gst_payment_partner_name": "GST Authority",
                                    "gst_period_type": "monthly",
                                    "gst_filing_deadline_days": 20
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "UpdateReportSettings")
@login_required
async def update_report_settings(
    request: Request,
    body: UpdateReportSettingsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via request.state.payload and body schema `UpdateReportSettingsRequest`.
            Supports updating both VAT and GST configuration fields (partial or full) in one call.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.update_report_settings($1)` to validate partner IDs
            and update `vat_*` and `gst_*` configuration columns strictly on `mobile_users`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': ..., 'data': { ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := _check_report_settings_update_access(dictionary, request_body):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_report_settings($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 20. Get Closing Entry Form
@router.post(
    '/get-closing-entry-form',
    tags=["Tax Reports"],
    summary="Get Tax Closing Entry Form",
    description="Fetches full details of a tax closing entry including balanced journal items, partner, and statement info.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Closing Entry Form Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Closing entry form retrieved successfully.",
                                "data": {
                                    "id": 105,
                                    "rec_id": 105,
                                    "name": "TAX/2026/10",
                                    "move_date": "2026-10-31",
                                    "state_id": 1,
                                    "state": "draft",
                                    "state_name": "draft",
                                    "type_id": 3,
                                    "type_name": "entry",
                                    "ref": "Tax Closing Entry",
                                    "amount_total": 15000.00,
                                    "tax_statement_id": 1,
                                    "tax_statement_name": "VAT/2026/10",
                                    "journal_items": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetClosingEntryForm")
@login_required
async def get_closing_entry_form(
    request: Request,
    body: GetClosingEntryFormRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives closing move lookup parameters via body schema `GetClosingEntryFormRequest`.
            Accepts `id`, `closing_move_id`, or `statement_id`.

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_closing_entry_form($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': ..., 'data': { ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_closing_entry_form($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 21. Get Tax Refund List
@router.post(
    '/get-tax-refund-list',
    tags=["Tax Reports"],
    summary="Get Tax Refund Moves List",
    description="Retrieves a paginated list of tax refund moves linked to a tax statement.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Refund List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax refund list retrieved successfully.",
                                "total_records": 1,
                                "total_pages": 1,
                                "page": 1,
                                "limit": 50,
                                "data": [
                                    {
                                        "id": 101,
                                        "rec_id": 101,
                                        "name": "TAX-REFUND/20261114/9",
                                        "date": "2026-11-14",
                                        "state": "confirmed",
                                        "state_name": "Confirmed",
                                        "refund_amount": 1800.0,
                                        "credit_amount": 2000.0,
                                        "deduction_amount": 200.0,
                                        "payment_account_name": "Bank Current Account",
                                        "payment_type_name": "Cash",
                                        "tax_statement_id": 9,
                                        "tax_statement_name": "VAT/2026/09/09"
                                    }
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetTaxRefundList")
@login_required
async def get_tax_refund_list(
    request: Request,
    body: GetTaxRefundListRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives filter parameters via body schema `GetTaxRefundListRequest` (statement_id, page, limit, dates).

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_tax_refund_list($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [ ... ], 'total_records': ... }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not request_body.get('industry_id'):
        request_body['industry_id'] = fs_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_tax_refund_list($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# 22. Get Tax Refund Form
@router.post(
    '/get-tax-refund-form',
    tags=["Tax Reports"],
    summary="Get Tax Refund Move Form",
    description="Fetches full details of a tax refund move including balanced journal items, partner, statement, and payment voucher info.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Refund Form Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax refund form retrieved successfully.",
                                "data": {
                                    "id": 101,
                                    "rec_id": 101,
                                    "name": "TAX-REFUND/20261114/9",
                                    "move_date": "2026-11-14",
                                    "state": "confirmed",
                                    "state_name": "Confirmed",
                                    "ref": "Tax Authority Refund",
                                    "amount_total": 2000.0,
                                    "tax_statement_id": 9,
                                    "tax_statement_name": "VAT/2026/09/09",
                                    "payment": {
                                        "id": 50,
                                        "amount": 1800.0
                                    },
                                    "journal_items": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("TaxReports", "GetTaxRefundForm")
@login_required
async def get_tax_refund_form(
    request: Request,
    body: GetTaxRefundFormRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives refund move lookup parameters via body schema `GetTaxRefundFormRequest` (`id`, `move_id`, or `statement_id`).

        Authentication & Authorization:
            Requires active user login session (@login_required).

        Database Integration:
            Invokes stored procedure `public.get_tax_refund_form($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': { ... } }`.
    """
    response = {'code': 0, 'status': True}

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if k not in request_body:
                request_body[k] = v

    user_id = dictionary['data'].get('user_id')
    if user_id:
        request_body['user_id'] = user_id

    if denied := await _check_tax_report_access(dictionary, request_body, allow_either_when_unspecified=True):
        return denied

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_tax_refund_form($1)",
        params=[json.dumps(request_body or {})]
    )
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response
