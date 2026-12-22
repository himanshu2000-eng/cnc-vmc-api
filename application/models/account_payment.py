from typing import Annotated

from fastapi import APIRouter, Body, Request, Depends, Query
from pydantic import Field
from sqlalchemy import Boolean, Column, Date, Float, ForeignKey, Integer, String, Numeric
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig, filestore_url
from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.account_payment import (
    CreateAccountPaymentRequest,
    UpdateAccountPaymentRequest,
    GetAccountPaymentListRequest,
    AccountPaymentFormRequest,
    AccountPaymentDeleteRequest,
    GetVendorAccountPaymentListRequest,
    RegisterPaymentRequest,
    ConfirmAccountPaymentRequest,
    CancelAccountPaymentRequest,
    ResetAccountPaymentToDraftRequest,
    AddAccountPaymentImageRequest,
    DeleteAccountPaymentImageRequest,
)
from application.models.report_station_filter import resolve_client_industry_ids
import json

router = APIRouter()


class account_payment(Base):
    __tablename__ = 'account_payment'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    payment_date = Column(Date, nullable=True)
    amount = Column(Numeric(14, 2), nullable=True, default=0.0)
    payment_type_id = Column(Integer, ForeignKey("payment_type.id"), nullable=True)
    payment_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    browser_id = Column(Integer, nullable=True)
    browser_day_id = Column(Integer, nullable=True)
    daily_operation_id = Column(Integer, nullable=True)
    shift_id = Column(Integer, nullable=True)
    state = Column(String, nullable=True, default='draft')
    state_id = Column(Integer, ForeignKey("account_payment_state_master.id"), nullable=True)
    move_id = Column(Integer, ForeignKey("account_move.id"), nullable=True, index=True)
    is_out = Column(Boolean, nullable=True, default=False)


AccountPayment = account_payment



@router.post(
    '/create-account-payment',
    tags=["Payments"],
    summary="Create Payment",
    description="Endpoint for creating a new payment record in draft state and linking to invoices.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "CreateAccountPayment")
@admin_login_required
async def create_account_payment(
    request: Request,
    body: CreateAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'
    # State always starts as draft; state_id is resolved dynamically from state master by code
    data['state'] = 'draft'
    data.pop('state_id', None)
    if data.get('is_out') is None:
        # Keep omitted direction absent so the SQL procedure can apply its
        # legacy vendor default; an explicit false must remain distinguishable.
        data.pop('is_out', None)
    else:
        data['is_out'] = bool(data['is_out'])

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.create_account_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/create-posted-account-payment',
    tags=["Payments"],
    summary="Create Posted Payment",
    description="Endpoint for creating a new payment record directly in posted state and linking to invoices.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "CreatePostedAccountPayment")
@admin_login_required
async def create_posted_account_payment(
    request: Request,
    body: CreateAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'
    # State is posted; state_id is resolved dynamically from state master by code
    data['state'] = 'posted'
    data.pop('state_id', None)
    if data.get('is_out') is None:
        data.pop('is_out', None)
    else:
        data['is_out'] = bool(data['is_out'])

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.create_account_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/get-account-payment-list',
    tags=["Payments"],
    summary="Get Payment List",
    description="Endpoint for retrieving a paginated list of payments.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "PMT/2026/00001",
                                        "payment_date": "2026-08-14",
                                        "amount": 100.0,
                                        "state": "posted",
                                        "invoices": []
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
@log_api_activity("Payments", "GetAccountPaymentList")
@admin_login_required
async def get_account_payment_list(
    request: Request,
    body: GetAccountPaymentListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    has_filter = bool(
        body.id or body.search_word or body.mobile_user_id or body.browser_id or body.browser_day_id or body.daily_operation_id or body.shift_id or getattr(body, 'date', None) or getattr(body, 'from_date', None) or getattr(body, 'to_date', None) or
        getattr(body, 'status_ids', None) or getattr(body, 'state_ids', None) or getattr(body, 'status_id', None) or getattr(body, 'state_id', None) or getattr(body, 'status', None) or
        request_body.get('status_ids') or request_body.get('state_ids') or request_body.get('status_id') or request_body.get('state_id') or request_body.get('status') or request_body.get('state')
    )
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not has_filter
    )

    cache_key = "industry_account_payment_list_default_all_records" if use_cache else None

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                result = apply_pagination_filter(json.loads(cached_data), page, limit)
                if isinstance(result, dict):
                    response.update(result)
                return response
        except Exception:
            pass

        request_body.update({
            'page': 1,
            'limit': redis_cache_records_limit
        })

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_payment_list($1)", params=[json.dumps(request_body or {})])
    if res_db['status']:
        res_data = res_db.get('data')
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if use_cache:
        cached_data = {
            'data': res_data.get('data', []) if isinstance(res_data, dict) else [],
            'total_records': res_data.get('total_records', 0) if isinstance(res_data, dict) else 0
        }
        if cache_key:
            try:
                await cache.set(cache_key, json.dumps(cached_data), ex=CACHE_DEFAULT_TIMEOUT)
            except Exception:
                pass
        result = apply_pagination_filter(cached_data, page, limit)
        if isinstance(result, dict):
            response.update(result)
    else:
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data

    return response


@router.get(
    '/get-account-payment-dropdown-list',
    tags=["Payments"],
    summary="Get Payment Dropdown List",
    description="Endpoint for retrieving payments for dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "PMT/2026/00001",
                                        "amount": 100.0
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
@router.get(
    '/get-account-payment-dropdown',
    tags=["Payments"],
    summary="Get Payment Dropdown",
    description="Endpoint for retrieving payments for dropdown selection.",
    include_in_schema=False
)
@log_api_activity("Payments", "GetAccountPaymentDropdownList")
@admin_login_required
async def get_account_payment_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    cache_key = "industry_account_payment_dropdown_list_default_all_records"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_payment_dropdown_list($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.get(
    '/get-payment-status-dropdown',
    tags=["Payments"],
    summary="Get Payment Status Dropdown",
    description="Endpoint for retrieving payment statuses (id and name) for dropdown selection."
)
@router.get(
    '/get-account-payment-status-dropdown',
    tags=["Payments"],
    summary="Get Payment Status Dropdown",
    description="Endpoint for retrieving payment statuses (id and name) for dropdown selection.",
    include_in_schema=False
)
@log_api_activity("Payments", "GetPaymentStatusDropdown")
@admin_login_required
async def get_payment_status_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    cache_key = "industry_account_payment_status_dropdown"
    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_payment_status_dropdown($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.get(
    '/get-account-payment-form/{rec_id}',
    tags=["Payments"],
    summary="Get Payment Form",
    description="Endpoint for retrieving single payment details by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "PMT/2026/00001",
                                    "payment_date": "2026-08-14",
                                    "amount": 100.0,
                                    "state": "posted",
                                    "invoices": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "GetAccountPaymentForm")
@admin_login_required
async def get_account_payment_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_payment_form($1)",
        params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})]
    )
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response['data'] = res['data']
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


def _can_view_client_reconciled_items(auth_data: dict) -> bool:
    return bool(
        auth_data.get('is_super_user')
        or auth_data.get('client_manage_invoices')
        or auth_data.get('client_create_invoice')
        or auth_data.get('client_view_all_invoices')
        or auth_data.get('client_view_own_invoices')
        or auth_data.get('client_manage_bills')
        or auth_data.get('client_create_bill')
        or auth_data.get('client_view_all_bills')
        or auth_data.get('client_view_own_bills')
        or auth_data.get('client_manage_payments')
        or auth_data.get('client_view_payments')
        or auth_data.get('client_manage_debit_invoice')
        or auth_data.get('client_create_debit_invoice')
        or auth_data.get('client_view_all_debit_invoice')
        or auth_data.get('client_view_own_debit_invoice')
    )


def _client_reconciled_items_filler_scope(auth_data: dict) -> tuple[int | None, bool]:
    can_view_all = bool(
        auth_data.get('is_super_user')
        or auth_data.get('client_manage_invoices')
        or auth_data.get('client_view_all_invoices')
        or auth_data.get('client_manage_bills')
        or auth_data.get('client_view_all_bills')
        or auth_data.get('client_manage_payments')
        or auth_data.get('client_view_payments')
        or auth_data.get('client_manage_debit_invoice')
        or auth_data.get('client_view_all_debit_invoice')
    )
    return None if can_view_all else (auth_data.get('user_id') or auth_data.get('id')), can_view_all


@router.get(
    '/get-client-account-journal-entry-details/{move_id}',
    tags=["Client Journal Entries"],
    summary="Get Journal Entry Details (Client)",
    description="Get Journal Entry header details and journal items for the authenticated fuel station.",
    responses={
        200: {
            "description": "Journal Entry details fetched.",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Journal Entry Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "journal_entry_id": 45,
                                    "journal_entry_name": "JE/2026/00001",
                                    "journal_entry_status": "posted",
                                    "journal_entry_date": "2026-11-02",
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
@log_api_activity("Journal Entries", "GetClientAccountJournalEntryDetails")
@login_required
async def get_client_account_journal_entry_details(
    request: Request,
    move_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    auth_data = dictionary['data']
    fs_id = auth_data.get('industry_id')
    if not fs_id:
        return {'code': 1, 'status': False, 'message': 'Industry context is required.'}

    filler_id, can_view_all = _client_reconciled_items_filler_scope(auth_data)
    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_journal_entry_details($1)",
        params=[json.dumps({
            'move_id': move_id,
            'industry_id': fs_id,
            'can_view_net_off_items': _can_view_client_reconciled_items(auth_data) and (can_view_all or filler_id is not None),
            'net_off_filler_id': filler_id,
            'can_view_linked_payment': bool(
                auth_data.get('is_super_user') or auth_data.get('client_manage_payments')
                or auth_data.get('client_view_payments')
            ),
        })]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Journal Entry not found.')
        })
    return response


@router.get(
    '/get-direct-journal-entry-reconciled-items/{move_id}',
    tags=["Client Journal Entries"],
    summary="Get Reconciled Items for a Direct Journal Entry",
    description="Returns reconciled items for an accessible Manual Direct Journal Entry or Netting-off entry.",
)
@log_api_activity("Journal Entries", "GetDirectJournalEntryReconciledItems")
@login_required
async def get_direct_journal_entry_reconciled_items(
    request: Request,
    move_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
    direct_only: bool = False,
):
    auth_data = dictionary.get('data') or {}
    if not _can_view_client_reconciled_items(auth_data):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry is required.'}

    filler_id, can_view_all = _client_reconciled_items_filler_scope(auth_data)
    if filler_id is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    can_view_all_documents = any(auth_data.get(permission) for permission in (
        'is_super_user', 'client_manage_invoices', 'client_view_all_invoices',
        'client_manage_bills', 'client_view_all_bills',
        'client_manage_debit_invoice', 'client_view_all_debit_invoice',
    ))
    document_filler_id = None
    if not can_view_all_documents and any(auth_data.get(permission) for permission in (
        'client_create_invoice', 'client_view_own_invoices', 'client_create_bill',
        'client_view_own_bills', 'client_create_debit_invoice', 'client_view_own_debit_invoice',
    )):
        document_filler_id = auth_data.get('user_id') or auth_data.get('id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_direct_journal_entry_reconciled_items($1)",
        params=[json.dumps({
            'move_id': move_id,
            'industry_id': industry_id,
            'filler_id': filler_id,
            'can_view_all_documents': can_view_all_documents,
            'document_filler_id': document_filler_id,
            'direct_only': direct_only,
        })],
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {
        'code': 1,
        'status': False,
        'message': res.get('message', 'Unable to retrieve reconciled Journal Items.'),
    }


@router.get(
    '/get-client-direct-je-reconciled-payments/{move_id}',
    tags=["Client Journal Entries"],
    summary="Get Available Payments for a Direct Journal Entry",
    description="Returns posted payments with a remaining balance that can be reconciled against the Journal Entry.",
)
@log_api_activity("Journal Entries", "GetDirectJournalEntryReconciledPayments")
@login_required
async def get_direct_journal_entry_reconciled_payments(
    request: Request,
    move_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not _can_view_client_reconciled_items(auth_data):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry is required.'}

    filler_id, can_view_all = _client_reconciled_items_filler_scope(auth_data)
    if filler_id is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_direct_journal_entry_reconciled_payments($1)",
        params=[json.dumps({
            'move_id': move_id,
            'industry_id': industry_id,
            'filler_id': filler_id,
        })],
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {
        'code': 1,
        'status': False,
        'message': res.get('message') or 'Unable to retrieve Journal Entry Payments.',
    }


@router.post(
    '/get-client-payment-reconcilable-direct-journal-entries',
    tags=['Client Payments'],
    summary='Get Available Direct Journal Entries for a Payment',
)
@log_api_activity('Payments', 'GetClientPaymentReconcilableDirectJournalEntries')
@login_required
async def get_client_payment_reconcilable_direct_journal_entries(
    request: Request,
    payment_id: int = Body(..., embed=True, gt=0, le=2147483647),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not any(auth_data.get(permission) for permission in (
        'is_super_user', 'client_manage_payments', 'client_view_payments',
    )):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry is required.'}

    res = await DatabaseHandler.execute_query(
        'CALL public.get_client_payment_reconcilable_direct_journal_entries($1)',
        params=[json.dumps({'payment_id': payment_id, 'industry_id': industry_id})],
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {'code': 1, 'status': False, 'message': 'Unable to retrieve available Journal Entries.'}


@router.post('/reconcile-client-direct-je-payment', tags=['Client Journal Entries'])
@log_api_activity('Journal Entries', 'ReconcileClientDirectJePayment')
@login_required
async def reconcile_client_direct_je_payment(
    request: Request,
    move_id: int = Body(..., gt=0, le=2147483647),
    payment_id: int = Body(..., gt=0, le=2147483647),
    dictionary: dict = Depends(get_auth_dictionary),
    source_line_ids: Annotated[list[Annotated[int, Field(gt=0, le=2147483647)]] | None, Body(min_length=1)] = None,
):
    auth_data = dictionary.get('data') or {}
    if not any(auth_data.get(permission) for permission in (
        'is_super_user', 'client_manage_invoices', 'client_manage_bills', 'client_manage_debit_invoice',
    )):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    if source_line_ids is not None and not any(auth_data.get(permission) for permission in (
        'is_super_user', 'client_manage_payments', 'client_view_payments',
    )):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry is required.'}

    filler_id, can_view_all = _client_reconciled_items_filler_scope(auth_data)
    if filler_id is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    payload = {
        'move_id': move_id, 'payment_id': payment_id,
        'industry_id': industry_id, 'filler_id': filler_id,
    }
    if source_line_ids is not None:
        payload['source_line_ids'] = source_line_ids

    res = await DatabaseHandler.execute_query(
        'CALL public.reconcile_client_direct_je_payment($1)',
        params=[json.dumps(payload)],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Payment could not be reconciled.'}

    if data.get('status'):
        try:
            keys = await cache.keys(f'*account_*fs_{industry_id}*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post('/unreconcile-client-direct-je-payment', tags=['Client Journal Entries'])
@log_api_activity('Journal Entries', 'UnreconcileClientDirectJePayment')
@login_required
async def unreconcile_client_direct_je_payment(
    request: Request,
    move_id: int = Body(..., gt=0, le=2147483647),
    payment_id: int = Body(..., gt=0, le=2147483647),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not any(auth_data.get(permission) for permission in (
        'is_super_user', 'client_manage_invoices', 'client_manage_bills', 'client_manage_debit_invoice',
    )):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry is required.'}

    filler_id, can_view_all = _client_reconciled_items_filler_scope(auth_data)
    if filler_id is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    res = await DatabaseHandler.execute_query(
        'CALL public.unreconcile_client_direct_je_payment($1)',
        params=[json.dumps({
            'move_id': move_id, 'payment_id': payment_id,
            'industry_id': industry_id, 'filler_id': filler_id,
        })],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Payment could not be unreconciled.'}

    if data.get('status'):
        try:
            keys = await cache.keys(f'*account_*fs_{industry_id}*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.get('/get-admin-direct-je-reconciled-payments/{move_id}', tags=['Admin Journal Entries'])
@log_api_activity('Journal Entries', 'GetAdminDirectJeReconciledPayments')
@admin_login_required
async def get_admin_direct_je_reconciled_payments(
    request: Request,
    move_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    res = await DatabaseHandler.execute_query(
        'CALL public.get_direct_journal_entry_reconciled_payments($1)',
        params=[json.dumps({'move_id': move_id, 'access_scope': 'admin'})],
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {
        'code': 1,
        'status': False,
        'message': res.get('message') or 'Unable to retrieve Journal Entry Payments.',
    }


@router.post('/reconcile-admin-direct-je-payment', tags=['Admin Journal Entries'])
@log_api_activity('Journal Entries', 'ReconcileAdminDirectJePayment')
@admin_login_required
async def reconcile_admin_direct_je_payment(
    request: Request,
    move_id: int = Body(..., gt=0, le=2147483647),
    payment_id: int = Body(..., gt=0, le=2147483647),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    res = await DatabaseHandler.execute_query(
        'CALL public.reconcile_client_direct_je_payment($1)',
        params=[json.dumps({'move_id': move_id, 'payment_id': payment_id, 'access_scope': 'admin'})],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Payment could not be reconciled.'}

    if data.get('status'):
        try:
            keys = (await cache.keys('industry_account_move_*') or []) + (
                await cache.keys('industry_account_payment_*') or []
            )
            if keys:
                await cache.delete(*set(keys))
        except Exception:
            pass
    return data


@router.post('/unreconcile-admin-direct-je-payment', tags=['Admin Journal Entries'])
@log_api_activity('Journal Entries', 'UnreconcileAdminDirectJePayment')
@admin_login_required
async def unreconcile_admin_direct_je_payment(
    request: Request,
    move_id: int = Body(..., gt=0, le=2147483647),
    payment_id: int = Body(..., gt=0, le=2147483647),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    res = await DatabaseHandler.execute_query(
        'CALL public.unreconcile_client_direct_je_payment($1)',
        params=[json.dumps({'move_id': move_id, 'payment_id': payment_id, 'access_scope': 'admin'})],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Payment could not be unreconciled.'}

    if data.get('status'):
        try:
            keys = (await cache.keys('industry_account_move_*') or []) + (
                await cache.keys('industry_account_payment_*') or []
            )
            if keys:
                await cache.delete(*set(keys))
        except Exception:
            pass
    return data


@router.get(
    '/get-admin-direct-journal-entry-reconciled-items/{move_id}',
    tags=["Admin Journal Entries"],
    summary="Get Reconciled Items for an Admin Direct Journal Entry",
    description="Returns reconciled Journal Items for an accessible Admin Manual Direct Journal Entry or Netting-off entry.",
)
@log_api_activity("Journal Entries", "GetAdminDirectJournalEntryReconciledItems")
@admin_login_required
async def get_admin_direct_journal_entry_reconciled_items(
    request: Request,
    move_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
    direct_only: bool = False,
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_direct_journal_entry_reconciled_items($1)",
        params=[json.dumps({'move_id': move_id, 'access_scope': 'admin', 'direct_only': direct_only})],
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {
        'code': 1,
        'status': False,
        'message': res.get('message', 'Unable to retrieve reconciled Journal Items.'),
    }


@router.get(
    '/get-account-journal-entry-details/{move_id}',
    tags=["Journal Entries"],
    summary="Get Journal Entry Details",
    description="Get Journal Entry header details and journal items by move ID.",
)
@log_api_activity("Journal Entries", "GetAccountJournalEntryDetails")
@admin_login_required
async def get_account_journal_entry_details(
    request: Request,
    move_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {'code': 0, 'message': 'Access Denied.', 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_journal_entry_details($1)",
        params=[json.dumps({'move_id': move_id, 'access_scope': 'admin'})]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Journal Entry not found.')
        })
    return response


@router.post(
    '/update-account-payment',
    tags=["Payments"],
    summary="Update Payment",
    description="Endpoint for updating payment details and invoice links.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "UpdateAccountPayment")
@admin_login_required
async def update_account_payment(
    request: Request,
    body: UpdateAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    # State cannot be changed via update payload; only via confirm/cancel/reset buttons
    data.pop('state', None)
    data.pop('state_id', None)
    if 'is_out' in data and data['is_out'] is not None:
        data['is_out'] = bool(data['is_out'])

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.update_account_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.get(
    '/delete-account-payment/{rec_id}',
    tags=["Payments"],
    summary="Delete Payment",
    description="Endpoint for deleting a payment by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "DeleteAccountPayment")
@admin_login_required
async def delete_account_payment(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_account_payment($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/confirm-account-payment',
    tags=["Payments"],
    summary="Confirm Payment (Account Payment)",
    description="Endpoint for confirming a draft payment and setting its state to posted.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Confirmed Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account payment confirmed successfully.",
                                "data": {"id": 1, "state": "posted"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "ConfirmAccountPayment")
@admin_login_required
async def confirm_account_payment(
    request: Request,
    body: ConfirmAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    rec_id = data.get("id") or body.id
    payload = {"rec_id": rec_id, "accounting_origin": "admin"}

    res = await DatabaseHandler.execute_query("CALL public.confirm_account_payment($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/cancel-account-payment',
    tags=["Payments"],
    summary="Cancel Payment (Account Payment)",
    description="Endpoint for cancelling an account payment.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Cancelled Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account payment cancelled successfully.",
                                "data": {"id": 1, "state": "cancelled"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "CancelAccountPayment")
@admin_login_required
async def cancel_account_payment(
    request: Request,
    body: CancelAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    rec_id = data.get("id") or body.id
    payload = {"rec_id": rec_id}

    res = await DatabaseHandler.execute_query("CALL public.cancel_account_payment($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/reset-to-draft-account-payment',
    tags=["Payments"],
    summary="Reset Payment to Draft (Account Payment)",
    description="Endpoint for resetting a confirmed or cancelled payment back to draft state.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Reset to Draft Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account payment reset to draft successfully.",
                                "data": {"id": 1, "state": "draft"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "ResetToDraftAccountPayment")
@admin_login_required
async def reset_to_draft_account_payment(
    request: Request,
    body: ResetAccountPaymentToDraftRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    rec_id = data.get("id") or body.id
    payload = {"rec_id": rec_id, "accounting_origin": "admin"}

    res = await DatabaseHandler.execute_query("CALL public.reset_to_draft_account_payment($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/get-vendor-account-payment-list',
    tags=["Payments"],
    summary="Get Vendor Payment List",
    description="Endpoint for retrieving payments belonging to Vendors (where mobile user is_fuel_vendor = true and type = admin).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Vendor Payment List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "PMT/2026/00001",
                                        "payment_date": "2026-08-14",
                                        "amount": 100.0,
                                        "payment_type_id": 1,
                                        "payment_type_name": "Bank Transfer",
                                        "mobile_user_id": 1,
                                        "mobile_user_name": "Global Vendor",
                                        "industry_id": 1,
                                        "industry_name": "Main Station",
                                        "state": "posted",
                                        "invoices": []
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
@router.get(
    '/get-vendor-account-payment-list',
    tags=["Payments"],
    summary="Get Vendor Payment List via GET",
    description="Endpoint for retrieving vendor payment list via GET request.",
    include_in_schema=False
)
@log_api_activity("Payments", "GetVendorAccountPaymentList")
@admin_login_required
async def get_vendor_account_payment_list(
    request: Request,
    body: GetVendorAccountPaymentListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('admin_manage_subscription') or dictionary['data'].get('admin_manage_users') or dictionary['data'].get('client_manage_users')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_payload = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_payload:
                request_payload[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not request_payload.get('industry_id'):
        request_payload['industry_id'] = fs_id

    request_payload['accounting_origin'] = 'admin'

    res_db = await DatabaseHandler.execute_query("CALL public.get_vendor_account_payment_list($1)", params=[json.dumps(request_payload)])
    if res_db.get('status') and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    '/register-payment',
    tags=["Payments"],
    summary="Register Payment (Admin)",
    description="Endpoint for admins to register a payment and link full amount to an invoice/bill after validating against due amount.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Registered Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment registered successfully.",
                                "data": {
                                    "id": 1,
                                    "name": "PMT/2026/00001",
                                    "move_id": 10,
                                    "amount": 100.0,
                                    "state": "posted",
                                    "remaining_due_amount": 0.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "RegisterPaymentAdmin")
@admin_login_required
async def register_payment_admin(
    request: Request,
    body: RegisterPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Registers a payment and links it to an account move with full payment amount.
        Validates that payment amount does not exceed move due amount.
        Secured with @admin_login_required decorator.
    """
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'
    data['state'] = 'posted'
    data.pop('state_id', None)

    if not (dictionary['data'].get('admin_manage_subscription') or dictionary['data'].get('is_super_user')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.register_account_move_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/client-register-payment',
    tags=["Payments"],
    summary="Register Payment (Client)",
    description="Endpoint for clients to register a payment and link full amount to an invoice/bill after validating against due amount.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Registered Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment registered successfully.",
                                "data": {
                                    "id": 1,
                                    "name": "PMT/2026/00001",
                                    "move_id": 10,
                                    "amount": 100.0,
                                    "state": "posted",
                                    "remaining_due_amount": 0.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/client-register-account-move-payment',
    tags=["Payments"],
    summary="Register Payment (Client)",
    description="Endpoint for clients to register a payment and link full amount to an invoice/bill after validating against due amount.",
    include_in_schema=False
)
@log_api_activity("Payments", "RegisterPaymentClient")
@login_required
async def register_payment_client(
    request: Request,
    body: RegisterPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Registers a payment and links it to an account move with full payment amount.
        Validates that payment amount does not exceed move due amount.
        Secured with @login_required decorator.
    """
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'client'
    data['state'] = 'posted'
    data.pop('state_id', None)
    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not data.get('industry_id'):
        data['industry_id'] = fs_id

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_create_payment') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.register_account_move_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


# ==========================================================
# CLIENT PANEL ACCOUNT PAYMENT APIs (@login_required)
# ==========================================================

@router.post(
    '/create-client-account-payment',
    tags=["Client Payments"],
    summary="Create Payment (Client)",
    description="Endpoint for client users to create a new payment record and link to invoices.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "CreateClientAccountPayment")
@login_required
async def create_client_account_payment(
    request: Request,
    body: CreateAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_create_payment') or
        dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'client'
    # State always starts as draft; state_id is resolved dynamically from state master by code
    data['state'] = 'draft'
    data.pop('state_id', None)
    if data.get('is_out') is None:
        data.pop('is_out', None)
    else:
        data['is_out'] = bool(data['is_out'])

    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not data.get('industry_id'):
        data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_account_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/create-client-posted-account-payment',
    tags=["Client Payments"],
    summary="Create Posted Payment (Client)",
    description="Endpoint for client users to create a new payment record directly in posted state and link to invoices.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "CreateClientPostedAccountPayment")
@login_required
async def create_client_posted_account_payment(
    request: Request,
    body: CreateAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_create_payment') or
        dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'client'
    # State is posted; state_id is resolved dynamically from state master by code
    data['state'] = 'posted'
    data.pop('state_id', None)
    if data.get('is_out') is None:
        data.pop('is_out', None)
    else:
        data['is_out'] = bool(data['is_out'])

    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not data.get('industry_id'):
        data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_account_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/get-client-account-payment-list',
    tags=["Client Payments"],
    summary="Get Payment List (Client)",
    description="Endpoint for retrieving a paginated list of payments for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "PMT/2026/00001",
                                        "payment_date": "2026-08-14",
                                        "amount": 100.0,
                                        "state": "posted",
                                        "invoices": []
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
@log_api_activity("Payments", "GetClientAccountPaymentList")
@login_required
async def get_client_account_payment_list(
    request: Request,
    body: GetAccountPaymentListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_view_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not request_body.get('industry_id'):
        request_body['industry_id'] = fs_id

    has_filter = bool(
        body.id or body.search_word or body.mobile_user_id or body.browser_id or body.browser_day_id or body.daily_operation_id or body.shift_id or getattr(body, 'date', None) or getattr(body, 'from_date', None) or getattr(body, 'to_date', None) or
        getattr(body, 'status_ids', None) or getattr(body, 'state_ids', None) or getattr(body, 'status_id', None) or getattr(body, 'state_id', None) or getattr(body, 'status', None) or
        request_body.get('status_ids') or request_body.get('state_ids') or request_body.get('status_id') or request_body.get('state_id') or request_body.get('status') or request_body.get('state')
    )
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not has_filter
    )

    cache_key = f"industry_client_account_payment_list_fs_{fs_id}_default" if (use_cache and fs_id) else ("industry_account_payment_list_default_all_records" if use_cache else None)

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                result = apply_pagination_filter(json.loads(cached_data), page, limit)
                if isinstance(result, dict):
                    response.update(result)
                return response
        except Exception:
            pass

        request_body.update({
            'page': 1,
            'limit': redis_cache_records_limit
        })

    res_db = await DatabaseHandler.execute_query("CALL public.get_client_account_payment_list($1)", params=[json.dumps(request_body or {})])
    if res_db['status']:
        res_data = res_db.get('data')
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if use_cache:
        cached_data = {
            'data': res_data.get('data', []) if isinstance(res_data, dict) else [],
            'total_records': res_data.get('total_records', 0) if isinstance(res_data, dict) else 0
        }
        if cache_key:
            try:
                await cache.set(cache_key, json.dumps(cached_data), ex=CACHE_DEFAULT_TIMEOUT)
            except Exception:
                pass
        result = apply_pagination_filter(cached_data, page, limit)
        if isinstance(result, dict):
            response.update(result)
    else:
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data

    return response


@router.get(
    '/get-client-account-payment-dropdown-list',
    tags=["Client Payments"],
    summary="Get Payment Dropdown List (Client)",
    description="Endpoint for retrieving payments for dropdown selection for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "PMT/2026/00001",
                                        "amount": 100.0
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
@router.get(
    '/get-client-account-payment-dropdown',
    tags=["Client Payments"],
    summary="Get Payment Dropdown (Client)",
    description="Endpoint for retrieving payments for dropdown selection for client users.",
    include_in_schema=False
)
@log_api_activity("Payments", "GetClientAccountPaymentDropdownList")
@login_required
async def get_client_account_payment_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_view_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')
    cache_key = f"industry_client_account_payment_dropdown_list_fs_{fs_id}_default" if fs_id else "industry_account_payment_dropdown_list_default_all_records"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    params_data = {}
    if fs_id:
        params_data['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_payment_dropdown_list($1)", params=[json.dumps(params_data)])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.get(
    '/get-client-payment-status-dropdown',
    tags=["Client Payments"],
    summary="Get Client Payment Status Dropdown",
    description="Endpoint for retrieving payment statuses (id and name) for dropdown selection on client side."
)
@router.get(
    '/get-client-account-payment-status-dropdown',
    tags=["Client Payments"],
    summary="Get Client Payment Status Dropdown",
    description="Endpoint for retrieving payment statuses (id and name) for dropdown selection on client side.",
    include_in_schema=False
)
@log_api_activity("Payments", "GetClientPaymentStatusDropdown")
@login_required
async def get_client_payment_status_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_view_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    cache_key = "industry_account_payment_status_dropdown"
    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_payment_status_dropdown($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.get(
    '/get-client-account-payment-form/{rec_id}',
    tags=["Client Payments"],
    summary="Get Payment Form (Client)",
    description="Endpoint for retrieving single payment details by ID for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "PMT/2026/00001",
                                    "payment_date": "2026-08-14",
                                    "amount": 100.0,
                                    "state": "posted",
                                    "invoices": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "GetClientAccountPaymentForm")
@login_required
async def get_client_account_payment_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_view_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_payment_form($1)",
        params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})]
    )
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response['data'] = res['data']
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


@router.post(
    '/client-add-account-payment-image',
    tags=["Client Payments"],
    summary="Add Image to Account Payment (Client)",
    description="Uploads and attaches an image to an existing client account payment."
)
@log_api_activity("Payments", "ClientAddAccountPaymentImage")
@login_required
async def client_add_account_payment_image(
    request: Request,
    body: AddAccountPaymentImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_payments')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    target_payment_id = getattr(body, 'payment_id', None)
    if not target_payment_id:
        payload = dict(request.state.payload or {})
        target_payment_id = payload.get('payment_id')

    if not target_payment_id:
        return {'code': 1, 'status': False, 'message': 'payment_id is required.'}

    auth_fs_id = dictionary['data'].get('industry_id')
    is_super = bool(dictionary['data'].get('is_super_user'))

    try:
        from services.attachment_service import save_attachment
        attachment_id = await save_attachment(
            base64_file=body.base64_data,
            filename=body.filename,
            content_type=body.content_type
        )
    except Exception as e:
        return {'code': 1, 'status': False, 'message': f'Failed to save attachment: {str(e)}'}

    if not attachment_id:
        return {'code': 1, 'status': False, 'message': 'Failed to save attachment.'}

    sp_payload = {
        'payment_id': target_payment_id,
        'attachment_id': attachment_id,
        'industry_id': auth_fs_id,
        'is_super_user': is_super,
        'image_url': filestore_url,
    }

    res = await DatabaseHandler.execute_query("CALL public.add_account_payment_image($1)", params=[json.dumps(sp_payload)])
    if res.get('status') and isinstance(res.get('data'), dict):
        sp_res = res['data']
        if sp_res.get('status'):
            response.update(sp_res)
        else:
            try:
                from services.attachment_service import delete_attachment
                await delete_attachment(attachment_id)
            except Exception:
                pass
            return sp_res
    else:
        try:
            from services.attachment_service import delete_attachment
            await delete_attachment(attachment_id)
        except Exception:
            pass
        return {'code': 1, 'status': False, 'message': res.get('message', 'Failed to link attachment to account payment.')}

    try:
        keys = await cache.keys("industry_*account_payment_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass

    response['message'] = 'Image added to payment successfully!'
    return response


@router.post(
    '/client-delete-account-payment-image',
    tags=["Client Payments"],
    summary="Delete Image from Account Payment (Client)",
    description="Deletes an attached image from an existing client account payment."
)
@log_api_activity("Payments", "ClientDeleteAccountPaymentImage")
@login_required
async def client_delete_account_payment_image(
    request: Request,
    body: DeleteAccountPaymentImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_payments')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    auth_fs_id = dictionary['data'].get('industry_id')
    is_super = bool(dictionary['data'].get('is_super_user'))

    sp_payload = {
        'payment_id': body.payment_id,
        'attachment_id': body.attachment_id,
        'industry_id': auth_fs_id,
        'is_super_user': is_super,
    }

    res = await DatabaseHandler.execute_query("CALL public.delete_account_payment_image($1)", params=[json.dumps(sp_payload)])
    if res.get('status') and isinstance(res.get('data'), dict):
        sp_res = dict(res['data'])
        deleted_file_path = sp_res.pop('file_path', None)
        if sp_res.get('status'):
            if deleted_file_path:
                try:
                    from services.attachment_service import storage
                    await storage.delete_file(deleted_file_path)
                except Exception:
                    pass
            response.update(sp_res)
        else:
            return sp_res
    else:
        return {'code': 1, 'status': False, 'message': res.get('message', 'Failed to delete attachment from account payment.')}

    try:
        keys = await cache.keys("industry_*account_payment_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass

    return response


@router.post(
    '/update-client-account-payment',
    tags=["Client Payments"],
    summary="Update Payment (Client)",
    description="Endpoint for updating payment details and invoice links for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "UpdateClientAccountPayment")
@login_required
async def update_client_account_payment(
    request: Request,
    body: UpdateAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    if 'is_out' in data and data['is_out'] is not None:
        data['is_out'] = bool(data['is_out'])
    fs_id = dictionary['data'].get('industry_id')
    if fs_id and not data.get('industry_id'):
        data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.update_account_payment($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.get(
    '/delete-client-account-payment/{rec_id}',
    tags=["Client Payments"],
    summary="Delete Payment (Client)",
    description="Endpoint for deleting a payment by ID for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "DeleteClientAccountPayment")
@login_required
async def delete_client_account_payment(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_account_payment($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_payment_*")
                keys_moves = await cache.keys("industry_account_move_*")
                all_keys = list(set((keys or []) + (keys_moves or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/confirm-client-account-payment',
    tags=["Client Payments"],
    summary="Confirm Payment (Client)",
    description="Endpoint for confirming a draft payment for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Confirmed Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account payment confirmed successfully.",
                                "data": {"id": 1, "state": "posted"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "ConfirmClientAccountPayment")
@login_required
async def confirm_client_account_payment(
    request: Request,
    body: ConfirmAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    rec_id = data.get("id") or body.id
    fs_id = dictionary['data'].get('industry_id')
    payload = {"rec_id": rec_id, "industry_id": fs_id, "accounting_origin": "client"}

    res = await DatabaseHandler.execute_query("CALL public.confirm_account_payment($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                else:
                    payment_keys = await cache.keys("industry_account_payment_*")
                    move_keys = await cache.keys("industry_account_move_*")
                all_keys = list(set((payment_keys or []) + (move_keys or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/cancel-client-account-payment',
    tags=["Client Payments"],
    summary="Cancel Payment (Client)",
    description="Endpoint for cancelling an account payment for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Cancelled Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account payment cancelled successfully.",
                                "data": {"id": 1, "state": "cancelled"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "CancelClientAccountPayment")
@login_required
async def cancel_client_account_payment(
    request: Request,
    body: CancelAccountPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    rec_id = data.get("id") or body.id
    fs_id = dictionary['data'].get('industry_id')
    payload = {"rec_id": rec_id, "industry_id": fs_id}

    res = await DatabaseHandler.execute_query("CALL public.cancel_account_payment($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                else:
                    payment_keys = await cache.keys("industry_account_payment_*")
                    move_keys = await cache.keys("industry_account_move_*")
                all_keys = list(set((payment_keys or []) + (move_keys or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/reset-to-draft-client-account-payment',
    tags=["Client Payments"],
    summary="Reset Payment to Draft (Client)",
    description="Endpoint for resetting a confirmed or cancelled payment back to draft state for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Reset to Draft Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account payment reset to draft successfully.",
                                "data": {"id": 1, "state": "draft"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Payments", "ResetToDraftClientAccountPayment")
@login_required
async def reset_to_draft_client_account_payment(
    request: Request,
    body: ResetAccountPaymentToDraftRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    rec_id = data.get("id") or body.id
    fs_id = dictionary['data'].get('industry_id')
    payload = {"rec_id": rec_id, "industry_id": fs_id, "accounting_origin": "client"}

    res = await DatabaseHandler.execute_query("CALL public.reset_to_draft_account_payment($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                else:
                    payment_keys = await cache.keys("industry_account_payment_*")
                    move_keys = await cache.keys("industry_account_move_*")
                all_keys = list(set((payment_keys or []) + (move_keys or [])))
                if all_keys:
                    await cache.delete(*all_keys)
            except Exception:
                pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/get-client-vendor-account-payment-list',
    tags=["Client Payments"],
    summary="Get Vendor Payment List (Client)",
    description="Endpoint for retrieving vendor payments for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Vendor Payment List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "PMT/2026/00001",
                                        "payment_date": "2026-08-14",
                                        "amount": 100.0,
                                        "payment_type_id": 1,
                                        "payment_type_name": "Bank Transfer",
                                        "mobile_user_id": 1,
                                        "mobile_user_name": "Global Vendor",
                                        "industry_id": 1,
                                        "industry_name": "Main Station",
                                        "state": "posted",
                                        "invoices": []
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
@router.get(
    '/get-client-vendor-account-payment-list',
    tags=["Client Payments"],
    summary="Get Vendor Payment List via GET (Client)",
    description="Endpoint for retrieving vendor payment list via GET request for client users.",
    include_in_schema=False
)
@log_api_activity("Payments", "GetClientVendorAccountPaymentList")
@login_required
async def get_client_vendor_account_payment_list(
    request: Request,
    body: GetVendorAccountPaymentListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payments') or
        dictionary['data'].get('client_view_payments')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_payload = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_payload:
                request_payload[k] = v

    requested_fs_id = request_payload.get('industry_id')
    if requested_fs_id:
        try:
            allowed_fs_ids, station_error = await resolve_client_industry_ids(
                dictionary, [int(requested_fs_id)]
            )
        except (TypeError, ValueError) as exc:
            return {'code': 1, 'message': str(exc), 'status': False}
        if station_error:
            return {'code': 1, 'message': station_error, 'status': False}
        if allowed_fs_ids:
            request_payload['industry_id'] = allowed_fs_ids[0]
        else:
            request_payload.pop('industry_id', None)
    else:
        fs_id = dictionary['data'].get('industry_id')
        if fs_id:
            request_payload['industry_id'] = fs_id

    request_payload['accounting_origin'] = 'client'

    res_db = await DatabaseHandler.execute_query("CALL public.get_vendor_account_payment_list($1)", params=[json.dumps(request_payload)])
    if res_db.get('status') and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response
