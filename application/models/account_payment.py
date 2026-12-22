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
