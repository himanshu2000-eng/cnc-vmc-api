from fastapi import APIRouter, Body, Request, Depends, Query, Response
from fastapi.responses import JSONResponse
from typing import Optional, List
import json
import logging
import asyncio
import base64
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from datetime import datetime, timezone
from html import escape as html_escape
from io import BytesIO
import os
import re
import shutil
import tempfile
from PIL import Image, ImageDraw
from xhtml2pdf import pisa
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from sqlalchemy import Column, Date, ForeignKey, Integer, String, Boolean, DateTime, Numeric, Text, Index
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig, filestore_url
from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.account_move import (
    CreateAccountMoveRequest,
    UpdateAccountMoveRequest,
    GetAccountMoveListRequest,
    GetAgedReceivableReportRequest,
    GetJournalEntryListRequest,
    GetAdminJournalEntryReconciliationListRequest,
    GetClientJournalEntryReconciliationListRequest,
    ReconcileClientJournalEntryRequest,
    UnreconcileClientJournalEntryRequest,
    ReconcileAdminJournalEntryRequest,
    UnreconcileAdminJournalEntryRequest,
    AccountMoveFormRequest,
    ConfirmAccountMoveRequest,
    ResetAccountMoveToDraftRequest,
    AccountMoveDeleteRequest,
    AddAccountMoveImageRequest,
    DeleteAccountMoveImageRequest,
    GetAccountMoveSplitFormRequest,
    SplitAccountMoveRequest,
    CreateFuelShiftPaymentInvoiceRequest,
    CreateBrowserPublicPaymentInvoiceRequest,
    CreateInternalTransferMoveRequest,
    UpdateInternalTransferMoveRequest,
    GetInternalTransferMoveListRequest,
    CreateDirectJournalEntryRequest,
    CreateClientDirectJournalEntryRequest,
    DraftAccountJournalEntryRequest,
    UpdateDirectJournalEntryRequest,
    ConfirmAccountJounralRequest,
    PrintAccountMovePdfRequest,
    PrintPaymentPdfRequest,
    PrintPartnerLedgerPdfRequest,
    PrintPartnerLedgerReportRequest,
    PrintAdminPartnerLedgerReportRequest,
    PartnerLedgerTransactionPreviewRequest,
)
from application.schemas.request.invoice_bill_settlement import (
    InvoiceBillSettlementRequest,
    UnreconcileNetOffRequest,
    InvoiceBillSettlementOptionsRequest,
)
error_logger = logging.getLogger("uvicorn.error")

router = APIRouter()


@router.post(
    '/get-admin-invoice-bill-settlement-options',
    tags=['Admin Settlements'],
    summary='Get Admin Invoice and Bill Settlement Options',
    description='Returns eligible bills for an invoice or invoices for a bill in the Admin accounting scope.',
)
@log_api_activity('Settlements', 'GetAdminInvoiceBillSettlementOptions')
@admin_login_required
async def get_admin_invoice_bill_settlement_options(
    request: Request,
    body: InvoiceBillSettlementOptionsRequest,
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    res = await DatabaseHandler.execute_query(
        'CALL public.get_invoice_bill_settlement_options($1)',
        [json.dumps({'move_id': body.move_id, 'access_scope': 'admin'})],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to retrieve settlement options.')}
    return res['data']


@router.post(
    '/settle-admin-invoice-bill',
    tags=['Admin Settlements'],
    summary='Settle Admin Invoice and Bill',
    description='Settles a posted Admin invoice and bill by creating and reconciling a net-off journal entry.',
)
@log_api_activity('Settlements', 'SettleAdminInvoiceWithBill')
@admin_login_required
async def settle_admin_invoice_bill(
    request: Request,
    body: InvoiceBillSettlementRequest,
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json')
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        'CALL public.settle_invoice_bill_netoff($1)',
        [json.dumps(payload)],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Invoice and Bill settlement failed.')}
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            client_keys = await cache.keys('*account_move_*fs_*')
            keys = list(set(keys or []) | set(client_keys or []))
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post('/get-client-invoice-bill-settlement-options', tags=['Client Settlements'])
@log_api_activity('Settlements', 'GetInvoiceBillSettlementOptions')
@login_required
async def get_invoice_bill_settlement_options(
    request: Request,
    body: InvoiceBillSettlementOptionsRequest,
    dictionary: dict = Depends(get_auth_dictionary),
):
    user = dictionary.get('data') or {}
    if not (user.get('is_super_user') or user.get('client_manage_invoices') or user.get('client_manage_bills')):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    station_id = user.get('industry_id')
    if not station_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}
    res = await DatabaseHandler.execute_query(
        'CALL public.get_invoice_bill_settlement_options($1)',
        [json.dumps({'move_id': body.move_id, 'industry_id': station_id})],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to retrieve settlement options.')}
    return res['data']


@router.post('/settle-client-invoice-bill', tags=['Client Settlements'])
@log_api_activity('Settlements', 'SettleInvoiceWithBill')
@login_required
async def settle_client_invoice_bill(
    request: Request,
    body: InvoiceBillSettlementRequest,
    dictionary: dict = Depends(get_auth_dictionary),
):
    user = dictionary.get('data') or {}
    if not (user.get('is_super_user') or user.get('client_manage_invoices') or user.get('client_manage_bills')):
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    station_id = user.get('industry_id')
    if not station_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}
    res = await DatabaseHandler.execute_query(
        'CALL public.settle_invoice_bill_netoff($1)',
        [json.dumps({
            'invoice_id': body.invoice_id,
            'bill_id': body.bill_id,
            'amount': str(body.amount),
            'industry_id': station_id,
            'filler_id': user.get('user_id') or user.get('id'),
        })],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Invoice and Bill settlement failed.')}
    if data.get('status'):
        try:
            keys = await cache.keys(f'*account_*fs_{station_id}*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post('/unreconcile-client-net-off', tags=['Client Settlements'])
@log_api_activity('Settlements', 'UnreconcileClientNetOff')
@login_required
async def unreconcile_client_net_off(
    request: Request,
    body: UnreconcileNetOffRequest,
    dictionary: dict = Depends(get_auth_dictionary),
):
    user = dictionary.get('data') or {}
    if not (user.get('is_super_user') or user.get('client_manage_invoices') or user.get('client_manage_bills')):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    station_id = user.get('industry_id')
    if not station_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}

    payload = body.model_dump(mode='json')
    payload['industry_id'] = station_id
    res = await DatabaseHandler.execute_query(
        'CALL public.unreconcile_client_net_off($1)',
        [json.dumps(payload)],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Netting-off settlement could not be unreconciled.'}
    if data.get('status'):
        try:
            keys = await cache.keys(f'*account_*fs_{station_id}*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post('/unreconcile-admin-net-off', tags=['Admin Settlements'])
@log_api_activity('Settlements', 'UnreconcileAdminNetOff')
@admin_login_required
async def unreconcile_admin_net_off(
    request: Request,
    body: UnreconcileNetOffRequest,
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json')
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        'CALL public.unreconcile_client_net_off($1)',
        [json.dumps(payload)],
    )
    data = res.get('data')
    if not res.get('status') or not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Netting-off settlement could not be unreconciled.'}
    if data.get('status'):
        try:
            admin_keys = await cache.keys('industry_account_move_*') or []
            client_keys = await cache.keys('*account_*fs_*') or []
            keys = set(admin_keys) | set(client_keys)
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


def _estimate_document_title_width(title: str, font_size_px: float = 24) -> float:
    """Conservatively estimate rendered title width for the existing SVG curve."""
    width_points = pdfmetrics.stringWidth(str(title or ""), "Helvetica", font_size_px * 0.75)
    return width_points * (96 / 72) + 48


class account_move(Base):
    __tablename__ = 'account_move'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    subscription_id = Column(Integer, ForeignKey("subscriptions.id"), nullable=True)
    type_id = Column(Integer, ForeignKey("account_move_type.id"), nullable=True)
    state_id = Column(Integer, ForeignKey("account_move_state.id"), nullable=True)
    move_date = Column(Date, nullable=True)
    shift_id = Column(Integer, nullable=True)
    payment_history_id = Column(Integer, nullable=True, index=True)
    product_payment_history_id = Column(Integer, nullable=True)
    vehicle_id = Column(Integer, nullable=True, index=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    browser_id = Column(Integer, nullable=True)
    browser_day_id = Column(Integer, nullable=True)
    browser_payment_history_id = Column(Integer, nullable=True, index=True)
    daily_operation_id = Column(Integer, nullable=True)
    fuel_invoice_type_id = Column(Integer, ForeignKey("account_move_fuel_invoice_type_master.id"), nullable=True)
    filler_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    tax_included = Column(Boolean, nullable=True, default=True)
    split_id = Column(Integer, ForeignKey("account_move_split.id"), nullable=True)
    is_invoice_split = Column(Boolean, nullable=True, default=False)
    split_sequence = Column(Integer, nullable=True)
    statement_id = Column(Integer, ForeignKey("vat_statement.id"), nullable=True)
    tax_statement_id = Column(Integer, ForeignKey("tax_statement.id"), nullable=True)
    ref = Column(String, nullable=True)
    narration = Column(Text, nullable=True)
    reversed_entry_id = Column(Integer, ForeignKey("account_move.id"), nullable=True)
    from_payment_type_id = Column(Integer, ForeignKey("payment_type.id"), nullable=True, index=True)
    to_payment_type_id = Column(Integer, ForeignKey("payment_type.id"), nullable=True, index=True)
    payment_term_id = Column(Integer, ForeignKey("account_payment_term.id"), nullable=True)
    due_date = Column(Date, nullable=True)


AccountMove = account_move



@router.post(
    '/create-account-move',
    tags=["Invoices"],
    summary="Create Invoice (Account Move)",
    description="Endpoint for creating a new invoice record with lines.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "CreateAccountMove")
@admin_login_required
async def create_account_move(
    request: Request,
    body: CreateAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.create_account_move($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                move_keys = await cache.keys("industry_account_move_*")
                if move_keys:
                    await cache.delete(*move_keys)
                payment_keys = await cache.keys("industry_account_payment_*")
                if payment_keys:
                    await cache.delete(*payment_keys)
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
    '/get-account-move-list',
    tags=["Invoices"],
    summary="Get Invoice List",
    description="Endpoint for retrieving a paginated list of invoices (account moves).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "INV/2026/00001",
                                        "subscription_id": 1,
                                        "subscription_name": "Monthly Fuel Plan",
                                        "move_date": "2026-08-14",
                                        "state": "draft",
                                        "amount_untaxed": 100.0,
                                        "amount_tax": 15.0,
                                        "amount_total": 115.0,
                                        "amount_residual": 115.0,
                                        "amount_due": 115.0,
                                        "payment_status": "Not Paid",
                                        "lines": []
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
@log_api_activity("Invoices", "GetAccountMoveList")
@admin_login_required
async def get_account_move_list(
    request: Request,
    body: GetAccountMoveListRequest = Body(default={}),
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

    is_filtered = bool(
        body.id or body.type or body.type_id or body.search_word or body.subscription_id or
        body.industry_id or body.mobile_user_id or body.shift_id or body.browser_id or
        body.browser_day_id or body.daily_operation_id or body.filler_id or body.invoice_type or
        getattr(body, 'status_ids', None) or getattr(body, 'payment_status', None) or
        str(request_body.get('due_filter') or 'All').strip().lower() != 'all' or
        getattr(body, 'date', None) or getattr(body, 'from_date', None) or getattr(body, 'to_date', None) or
        request_body.get('invoice_type') or request_body.get('type') or request_body.get('is_split') or request_body.get('is_invoice_split')
    )

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not is_filtered
    )

    cache_key = "industry_account_move_list_default_all_records" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_list($1)", params=[json.dumps(request_body or {})])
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


@router.post(
    '/get-aged-receivable-report',
    tags=["Invoices"],
    summary="Get Aged Receivable Report",
    description="Returns customer-wise outstanding balances from reconciled receivable invoice lines.")
@log_api_activity("Invoices", "GetAgedReceivableReport")
@admin_login_required
async def get_aged_receivable_report(
    request: Request,
    body: GetAgedReceivableReportRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not dictionary['data'].get('admin_manage_subscription'):
        return {'code': 0, 'message': 'Access Denied.', 'status': True}

    data = dict(request.state.payload or {})
    data.update({k: v for k, v in body.model_dump(exclude_unset=True).items() if v is not None})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_aged_receivable_report($1)", params=[json.dumps(data)]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')}


@router.post(
    '/get-account-move-dropdown-list',
    tags=["Invoices"],
    summary="Get Invoice Dropdown List",
    description="Endpoint for retrieving invoices for dropdown selection.",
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
                                        "name": "INV/2026/00001"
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
    '/get-account-move-dropdown',
    tags=["Invoices"],
    summary="Get Invoice Dropdown",
    description="Endpoint for retrieving invoices for dropdown selection.",
    include_in_schema=False
)
@log_api_activity("Invoices", "GetAccountMoveDropdownList")
@admin_login_required
async def get_account_move_dropdown_list(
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

    cache_key = "industry_account_move_dropdown_list_default_all_records"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_dropdown_list($1)", params=[json.dumps({})])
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


def _normalize_account_move_form_journal_entry_ids(procedure_response: dict) -> dict:
    """Keep linked journal-entry IDs numeric in account-move form API responses."""
    move_data = procedure_response.get('data')
    if not isinstance(move_data, dict) and isinstance(procedure_response.get('payments'), list):
        move_data = procedure_response

    if isinstance(move_data, dict) and isinstance(move_data.get('payments'), list):
        for linked_move in move_data['payments']:
            if not isinstance(linked_move, dict):
                continue
            journal_entry_id = linked_move.get('journal_entry_id')
            if journal_entry_id is None:
                continue
            try:
                linked_move['journal_entry_id'] = int(journal_entry_id)
            except (TypeError, ValueError):
                linked_move['journal_entry_id'] = None

    return procedure_response


@router.get(
    '/get-account-move-form/{rec_id}',
    tags=["Invoices"],
    summary="Get Invoice Form",
    description="Endpoint for retrieving single invoice details by ID.",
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
                                    "name": "INV/2026/00001",
                                    "subscription_id": 1,
                                    "amount_untaxed": 100.0,
                                    "amount_tax": 15.0,
                                    "amount_total": 115.0,
                                    "amount_residual": 115.0,
                                    "amount_due": 115.0,
                                    "payment_status": "Not Paid",
                                    "lines": [],
                                    "payments": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "GetAccountMoveForm")
@admin_login_required
async def get_account_move_form(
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

    res = await DatabaseHandler.execute_query("CALL public.get_account_move_form($1)", params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            procedure_response = _normalize_account_move_form_journal_entry_ids(res['data'])
            response.update(procedure_response)
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


@router.get(
    '/get-account-move-status-dropdown',
    tags=["Invoices"],
    summary="Get Invoice Status Dropdown",
    description="Endpoint for retrieving invoice statuses for dropdown selection."
)
@log_api_activity("Invoices", "GetAccountMoveStatusDropdownList")
@login_required
async def get_account_move_status_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    cache_key = "industry_account_move_status_dropdown_list_default_all_records"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_status_dropdown_list($1)", params=[json.dumps({})])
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


@router.post(
    '/update-account-move',
    tags=["Invoices"],
    summary="Update Invoice",
    description="Endpoint for updating invoice details.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "UpdateAccountMove")
@admin_login_required
async def update_account_move(
    request: Request,
    body: UpdateAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.update_account_move($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                move_keys = await cache.keys("industry_account_move_*")
                if move_keys:
                    await cache.delete(*move_keys)
                payment_keys = await cache.keys("industry_account_payment_*")
                if payment_keys:
                    await cache.delete(*payment_keys)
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
    '/confirm-account-move',
    tags=["Invoices"],
    summary="Confirm Invoice (Account Move)",
    description="Endpoint for confirming a draft invoice and generating its final sequence number.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Confirmed Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account move confirmed successfully.",
                                "data": {"id": 1, "name": "INV/2026/1", "state_id": 2}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "ConfirmAccountMove")
@admin_login_required
async def confirm_account_move(
    request: Request,
    body: ConfirmAccountMoveRequest = Body(default={}),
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

    res = await DatabaseHandler.execute_query("CALL public.confirm_account_move($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                move_keys = await cache.keys("industry_account_move_*")
                if move_keys:
                    await cache.delete(*move_keys)
                payment_keys = await cache.keys("industry_account_payment_*")
                if payment_keys:
                    await cache.delete(*payment_keys)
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
    '/reset-account-move-to-draft',
    tags=["Invoices"],
    summary="Reset Invoice to Draft (Account Move)",
    description="Endpoint for resetting a confirmed invoice back to draft state.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Reset to Draft Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account move reset to draft successfully.",
                                "data": {"id": 1, "name": "INV/2026/1", "state_id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "ResetAccountMoveToDraft")
@admin_login_required
async def reset_account_move_to_draft(
    request: Request,
    body: ResetAccountMoveToDraftRequest = Body(default={}),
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

    res = await DatabaseHandler.execute_query("CALL public.reset_account_move_to_draft($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                move_keys = await cache.keys("industry_account_move_*")
                if move_keys:
                    await cache.delete(*move_keys)
                payment_keys = await cache.keys("industry_account_payment_*")
                if payment_keys:
                    await cache.delete(*payment_keys)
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
    '/delete-account-move/{rec_id}',
    tags=["Invoices"],
    summary="Delete Invoice",
    description="Endpoint for deleting an invoice by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "DeleteAccountMove")
@admin_login_required
async def delete_account_move(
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

    res = await DatabaseHandler.execute_query("CALL public.delete_account_move($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                move_keys = await cache.keys("industry_account_move_*")
                if move_keys:
                    await cache.delete(*move_keys)
                payment_keys = await cache.keys("industry_account_payment_*")
                if payment_keys:
                    await cache.delete(*payment_keys)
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
# CLIENT PANEL ACCOUNT MOVE APIs (@login_required)
# ==========================================================

@router.post(
    '/create-client-account-move',
    tags=["Client Invoices"],
    summary="Create Client Invoice (Account Move)",
    description="Endpoint for creating a new invoice record with lines for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/create-client-vendor-bill',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@router.post(
    '/create-client-bill',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "CreateClientAccountMove")
@login_required
async def create_client_account_move(
    request: Request,
    body: CreateAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    data = dict(request.state.payload or {})
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    # data['accounting_origin'] = 'admin' if is_super_user else 'client'
    data['accounting_origin'] = 'client'
    if request.url.path.endswith('/create-client-vendor-bill') or request.url.path.endswith('/create-client-bill'):
        if 'type' not in data:
            data['type'] = 'Bill'

    if not is_super_user:
        move_type = str(data.get('type') or data.get('type_id') or '').strip().lower()
        invoice_type = str(data.get('invoice_type') or '').strip().lower()
        is_bill = (
            move_type in ('bill', 'vendor_bill', 'in_invoice', '2')
            or request.url.path.endswith('/create-client-vendor-bill')
            or request.url.path.endswith('/create-client-bill')
        )

        if is_bill:
            has_perm = bool(
                dictionary['data'].get('client_manage_bills')
                or dictionary['data'].get('client_create_bill')
            )
        elif invoice_type == 'browser_sale' or data.get('browser_id') or data.get('browser_day_id'):
            has_perm = bool(
                dictionary['data'].get('client_manage_browsers')
                or dictionary['data'].get('client_manage_invoices')
            )
        elif invoice_type in ('non_revenue', 'self_use', 'internal'):
            has_perm = bool(
                dictionary['data'].get('client_create_non_revenue_invoice')
                or dictionary['data'].get('client_manage_non_revenue_fueling')
                or dictionary['data'].get('client_manage_self_use_transaction')
                or dictionary['data'].get('client_manage_invoices')
            )
        elif invoice_type == 'debit' or (data.get('shift_id') and not invoice_type):
            has_perm = bool(
                dictionary['data'].get('client_manage_debit_invoice')
                or dictionary['data'].get('client_create_debit_invoice')
                or dictionary['data'].get('client_manage_invoices')
                or dictionary['data'].get('client_create_invoice')
            )
        else:
            has_perm = bool(
                dictionary['data'].get('client_manage_invoices')
                or dictionary['data'].get('client_create_invoice')
            )

        if not has_perm:
            return {
                'code': 0,
                'message': 'Access Denied.',
                'status': True
            }

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        data['industry_id'] = fs_id

    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    data['acting_user_id'] = user_id
    data['is_super_user'] = is_super_user
    data['must_be_shift_member'] = bool(dictionary['data'].get('client_debit_invoice_must_be_shift_member')) and not is_super_user
    if user_id and not data.get('filler_id'):
        data['filler_id'] = user_id

    if data.get('register_payment'):
        payment_dict = dict(data.get('payment') or {})
        if 'payment_type_id' in data and 'payment_type_id' not in payment_dict:
            payment_dict['payment_type_id'] = data['payment_type_id']
        if 'payment_date' in data and 'payment_date' not in payment_dict:
            payment_dict['payment_date'] = data['payment_date']
        if 'payment_amount' in data and 'amount' not in payment_dict:
            payment_dict['amount'] = data['payment_amount']
        elif 'amount' in data and 'amount' not in payment_dict:
            payment_dict['amount'] = data['amount']
        data['payment'] = payment_dict

    res = await DatabaseHandler.execute_query("CALL public.create_client_account_move($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    user_due_keys = await cache.keys(f"*customer_*fs_{fs_id}*")
                    all_keys = list(set((move_keys or []) + (payment_keys or []) + (user_due_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    payment_keys = await cache.keys("industry_account_payment_*")
                    user_due_keys = await cache.keys("industry_client_*")
                    all_keys = list(set((move_keys or []) + (payment_keys or []) + (user_due_keys or [])))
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
    '/create-fuel-shift-payment-invoice',
    tags=["Client Invoices"],
    summary="Create Fuel Shift Payment Invoice",
    description="Creates an invoice directly from shift_id and payment_type_id by preparing complete payload on the backend.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Shift Payment Invoice Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel shift payment invoice created successfully.",
                                "data": {
                                    "invoice_id": 1,
                                    "payment_type_id": 1,
                                    "payment_type_name": "Cash",
                                    "is_cash": True,
                                    "payment_collection_amount": 1000.0,
                                    "is_invoice_split": True,
                                    "invoice_payload": {}
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "CreateFuelShiftPaymentInvoice")
@login_required
async def create_fuel_shift_payment_invoice(
    request: Request,
    body: CreateFuelShiftPaymentInvoiceRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_create_invoice')
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'Access Denied.'
        }

    data = dict(request.state.payload or {})
    # data['accounting_origin'] = 'admin' if dictionary['data'].get('is_super_user') else 'client'
    data['accounting_origin'] = 'client'
    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_fuel_shift_payment_invoice($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    if move_keys:
                        await cache.delete(*move_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    if move_keys:
                        await cache.delete(*move_keys)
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
    '/create-product-shift-payment-invoice',
    tags=["Client Invoices"],
    summary="Create Product Shift Payment Invoice",
    description="Creates an invoice directly from product shift_id and payment_type_id by preparing complete payload on the backend.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Product Shift Payment Invoice Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Product shift payment invoice created successfully.",
                                "data": {
                                    "invoice_id": 1,
                                    "payment_type_id": 1,
                                    "payment_type_name": "Cash",
                                    "is_cash": True,
                                    "payment_collection_amount": 1000.0,
                                    "is_invoice_split": True
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "CreateProductShiftPaymentInvoice")
@login_required
async def create_product_shift_payment_invoice(
    request: Request,
    body: CreateFuelShiftPaymentInvoiceRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_create_invoice')
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'Access Denied.'
        }

    data = dict(request.state.payload or {})
    # data['accounting_origin'] = 'admin' if dictionary['data'].get('is_super_user') else 'client'
    data['accounting_origin'] = 'client'
    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_product_shift_payment_invoice($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    if move_keys:
                        await cache.delete(*move_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    if move_keys:
                        await cache.delete(*move_keys)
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
    '/create-browser-public-payment-invoice',
    tags=["Client Invoices"],
    summary="Create Browser Public Sales Payment Invoice",
    description="Creates a confirmed and paid invoice directly from a completed browser trip and payment_type_id for public sales.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Browser Public Payment Invoice Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Browser public payment invoice created and payment registered successfully.",
                                "data": {
                                    "invoice_id": 1,
                                    "invoice_name": "INV/2026/1-1",
                                    "split_id": 1,
                                    "payment_id": 10,
                                    "payment_type_id": 1,
                                    "payment_type_name": "Cash",
                                    "payment_collection_amount": 1000.0,
                                    "is_invoice_split": True
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "CreateBrowserPublicPaymentInvoice")
@login_required
async def create_browser_public_payment_invoice(
    request: Request,
    body: CreateBrowserPublicPaymentInvoiceRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_browsers') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_create_invoice')
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'Access Denied.'
        }

    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'client'
    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_browser_public_payment_invoice($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                patterns = (
                    [
                        f"*account_move_*fs_{fs_id}*",
                        f"*account_payment_*fs_{fs_id}*",
                        f"industry_browser*_fs_{fs_id}*",
                        "industry_browser*_all_records",
                    ]
                    if fs_id
                    else ["industry_account_move_*", "industry_account_payment_*", "industry_browser*"]
                )
                for pattern in patterns:
                    keys = await cache.keys(pattern)
                    if keys:
                        await cache.delete(*keys)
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
    '/get-client-account-move-list',
    tags=["Client Invoices"],
    summary="Get Client Invoice List",
    description="Endpoint for retrieving a paginated list of invoices (account moves) for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "INV/2026/00001",
                                        "subscription_id": 1,
                                        "subscription_name": "Monthly Fuel Plan",
                                        "move_date": "2026-08-14",
                                        "state": "draft",
                                        "amount_untaxed": 100.0,
                                        "amount_tax": 15.0,
                                        "amount_total": 115.0,
                                        "amount_residual": 115.0,
                                        "amount_due": 115.0,
                                        "payment_status": "Not Paid",
                                        "lines": []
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
@router.post(
    '/get-client-vendor-bill-list',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@router.get(
    '/get-client-vendor-bill-list',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "GetClientAccountMoveList")
@login_required
async def get_client_account_move_list(
    request: Request,
    body: GetAccountMoveListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    is_bill_request = (
        request.url.path.endswith('/get-client-vendor-bill-list')
        or str(request_body.get('type') or '').strip().lower() in ('bill', 'vendor_bill', 'in_invoice')
    )

    is_super = bool(dictionary['data'].get('is_super_user'))

    if is_bill_request:
        is_master_or_all = bool(
            is_super
            or dictionary['data'].get('client_manage_bills')
            or dictionary['data'].get('client_view_all_bills')
        )
        can_view_own = bool(
            dictionary['data'].get('client_create_bill')
            or dictionary['data'].get('client_view_own_bills')
        )
    else:
        is_master_or_all = bool(
            is_super
            or dictionary['data'].get('client_manage_invoices')
            or dictionary['data'].get('client_view_all_invoices')
            or dictionary['data'].get('client_manage_bills')
            or dictionary['data'].get('client_view_all_bills')
            or dictionary['data'].get('client_manage_debit_invoice')
            or dictionary['data'].get('client_view_all_debit_invoice')
        )
        can_view_own = bool(
            dictionary['data'].get('client_create_invoice')
            or dictionary['data'].get('client_view_own_invoices')
            or dictionary['data'].get('client_create_bill')
            or dictionary['data'].get('client_view_own_bills')
            or dictionary['data'].get('client_create_debit_invoice')
            or dictionary['data'].get('client_view_own_debit_invoice')
        )

    is_browser_scoped_list = bool(
        not is_bill_request
        and (
            body.browser_id
            or body.browser_day_id
            or request_body.get('browser_id')
            or request_body.get('browser_day_id')
            or str(request_body.get('invoice_type') or '').strip().lower() == 'browser_sale'
        )
    )
    has_browser_list_perm = is_browser_scoped_list and bool(
        dictionary['data'].get('client_manage_browsers')
        or dictionary['data'].get('client_view_browsers')
        or dictionary['data'].get('client_manage_browser_sale')
        or dictionary['data'].get('client_view_browser_sale')
    )

    if not (is_master_or_all or can_view_own or has_browser_list_perm):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    if not is_master_or_all and can_view_own and not has_browser_list_perm:
        user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
        if user_id:
            request_body['filler_id'] = user_id

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    is_filtered = bool(
        body.id or body.type or body.type_id or body.search_word or body.subscription_id or
        body.industry_id or body.mobile_user_id or body.shift_id or body.browser_id or
        body.browser_day_id or body.daily_operation_id or body.filler_id or body.invoice_type or
        getattr(body, 'status_ids', None) or getattr(body, 'payment_status', None) or
        str(request_body.get('due_filter') or 'All').strip().lower() != 'all' or
        getattr(body, 'date', None) or getattr(body, 'from_date', None) or getattr(body, 'to_date', None) or
        request_body.get('invoice_type') or request_body.get('type') or request_body.get('is_split') or request_body.get('is_invoice_split')
    )

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not is_filtered
    )

    filler_id = request_body.get('filler_id')
    cache_key = (
        f"industry_client_account_move_list_fs_{fs_id}_filler_{filler_id}_default"
        if (use_cache and fs_id and filler_id)
        else (f"industry_client_account_move_list_fs_{fs_id}_default" if (use_cache and fs_id) else ("industry_account_move_list_default_all_records" if use_cache else None))
    )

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_list($1)", params=[json.dumps(request_body or {})])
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


@router.post(
    '/get-client-aged-receivable-report',
    tags=["Client Invoices"],
    summary="Get Client Aged Receivable Report",
    description="Returns customer-wise outstanding balances for the authenticated fuel station.")
@log_api_activity("Invoices", "GetClientAgedReceivableReport")
@login_required
async def get_client_aged_receivable_report(
    request: Request,
    body: GetAgedReceivableReportRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    auth = dictionary['data']
    is_super = bool(auth.get('is_super_user'))
    can_view_all = bool(
        is_super or auth.get('client_manage_invoices') or auth.get('client_view_all_invoices')
        or auth.get('client_manage_debit_invoice') or auth.get('client_view_all_debit_invoice')
    )
    can_view_own = bool(
        auth.get('client_create_invoice') or auth.get('client_view_own_invoices')
        or auth.get('client_create_debit_invoice') or auth.get('client_view_own_debit_invoice')
    )
    if not (can_view_all or can_view_own):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    industry_id = auth.get('industry_id')
    if not industry_id:
        return {'code': 1, 'message': 'Fuel station is not available for the authenticated user.', 'status': False}

    data = dict(request.state.payload or {})
    data.update({k: v for k, v in body.model_dump(exclude_unset=True).items() if v is not None})
    # Never accept a station scope supplied by the client request.
    data['industry_id'] = industry_id
    if not can_view_all:
        user_id = auth.get('user_id') or auth.get('id')
        if not user_id:
            return {'code': 1, 'message': 'Access Denied.', 'status': False}
        data['filler_id'] = user_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_aged_receivable_report($1)", params=[json.dumps(data)]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        return res['data']
    return {'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')}


@router.post(
    '/get-account-journal-entry-list',
    tags=["Journal Entries"],
    summary="Get Journal Entries List (Admin)",
    description="Returns paginated Admin accounting moves using the existing Admin ownership scope.",
)
@log_api_activity("Journal Entries", "GetAdminJournalEntryList")
@admin_login_required
async def get_admin_journal_entry_list(
    request: Request,
    body: GetJournalEntryListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {'code': 0, 'status': True}
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = {
        'status_ids': body.status_ids,
        'start_date': body.from_date,
        'end_date': body.to_date,
        'search_word': body.search_word,
        'column': body.column,
        'page': body.page or 1,
        'limit': body.limit or 80,
    }
    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_journal_entry_list($1)", params=[json.dumps(payload)]
    )
    if not res.get('status'):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to retrieve journal entries.')}
    if isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'total_records': 0, 'total_pages': 0, 'page_size': body.limit or 80, 'data': []})
    return response


@router.post(
    '/get-admin-journal-entry-reconciliation-list',
    tags=["Journal Entries"],
    summary="Get Admin Journal Entry Reconciliation Candidates",
    description="Returns eligible Manual Direct Journal Entry lines matching the selected Admin Journal Entry.",
)
@log_api_activity("Journal Entries", "GetAdminJournalEntryReconciliationList")
@admin_login_required
async def get_admin_journal_entry_reconciliation_list(
    request: Request,
    body: GetAdminJournalEntryReconciliationListRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json')
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_journal_entry_reconciliation_list($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status'):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message', 'Unable to retrieve eligible reconciliation Journal Entry lines.'),
        }
    if isinstance(res.get('data'), dict):
        return res['data']
    return {'code': 0, 'status': True, 'data': []}


@router.post(
    '/get-client-account-journal-entry-list',
    tags=["Client Journal Entries"],
    summary="Get Journal Entries List (Client)",
    description="Returns paginated accounting moves belonging to the authenticated fuel station.",
)
@log_api_activity("Journal Entries", "GetClientJournalEntryList")
@login_required
async def get_client_journal_entry_list(
    request: Request,
    body: GetJournalEntryListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {'code': 0, 'status': True}
    auth_data = dictionary.get('data') or {}
    if not (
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
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    # Client scope comes only from the authenticated session. No client-supplied
    # company or mobile_user_id is accepted for authorization.
    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated fuel station is required.'}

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
    payload = {
        'industry_id': industry_id,
        'filler_id': None if can_view_all else (auth_data.get('user_id') or auth_data.get('id')),
        'status_ids': body.status_ids,
        'start_date': body.from_date,
        'end_date': body.to_date,
        'column': body.column,
        'search_word': body.search_word,
        'page': body.page or 1,
        'limit': body.limit or 80,
    }
    if payload['filler_id'] is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_journal_entry_list($1)", params=[json.dumps(payload)]
    )
    if not res.get('status'):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to retrieve journal entries.')}
    if isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'total_records': 0, 'total_pages': 0, 'page_size': body.limit or 80, 'data': []})
    return response


@router.post(
    '/get-client-journal-entry-reconciliation-list',
    tags=["Client Journal Entries"],
    summary="Get Direct Journal Entry Reconciliation Lines (Client)",
    description="Returns eligible Direct Journal Entry lines for reconciliation with the selected entry.",
)
@log_api_activity("Journal Entries", "GetClientManualDirectJournalEntryReconciliationList")
@login_required
async def get_client_journal_entry_reconciliation_list(
    request: Request,
    body: GetClientJournalEntryReconciliationListRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not (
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
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated fuel station is required.'}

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
    filler_id = None if can_view_all else (auth_data.get('user_id') or auth_data.get('id'))
    if filler_id is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    payload = body.model_dump(mode='json')
    payload.update({
        'industry_id': industry_id,
        'filler_id': filler_id,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_journal_entry_reconciliation_list($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status'):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message', 'Unable to retrieve eligible reconciliation Journal Entry lines.'),
        }
    if isinstance(res.get('data'), dict):
        return res['data']
    return {
        'code': 0,
        'status': True,
        'data': [],
    }


@router.post(
    '/reconcile-client-journal-entry',
    tags=["Client Journal Entries"],
    summary="Reconcile Client Journal Entries",
    description="Reconciles matching Receivable or Payable journal items between two eligible Manual Direct Journal Entries.",
)
@log_api_activity("Journal Entries", "ReconcileClientJournalEntry")
@login_required
async def reconcile_client_journal_entry(
    request: Request,
    body: ReconcileClientJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not (
        auth_data.get('is_super_user')
        or auth_data.get('client_manage_invoices')
        or auth_data.get('client_manage_bills')
        or auth_data.get('client_manage_debit_invoice')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated fuel station is required.'}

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
    filler_id = None if can_view_all else (auth_data.get('user_id') or auth_data.get('id'))
    if filler_id is None and not can_view_all:
        return {'code': 1, 'status': False, 'message': 'Authenticated user scope is unavailable.'}

    # The request logger provides the parsed body here; the schema has already
    # validated both Journal Entry IDs before this handler runs.
    payload = dict(request.state.payload or {})
    payload.update({
        'selected_move_id': body.selected_move_id,
        'candidate_move_id': body.candidate_move_id,
        'industry_id': industry_id,
        'filler_id': filler_id,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.reconcile_client_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message', 'Journal Entries could not be reconciled.'),
        }

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys(f"*account_move_*fs_{industry_id}*")
            if keys:
                for key in keys:
                    await cache.delete(key)
        except Exception:
            pass
    return data


@router.post(
    '/unreconcile-client-journal-entry',
    tags=["Client Journal Entries"],
    summary="Unreconcile selected Client Journal Items",
    description="Unreconciles direct allocations by partial reconciliation ID or uses the legacy journal item selection.",
)
@log_api_activity("Journal Entries", "UnreconcileClientJournalEntry")
@login_required
async def unreconcile_client_journal_entry(
    request: Request,
    body: UnreconcileClientJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    can_unreconcile_net_off = bool(
        auth_data.get('is_super_user')
        or auth_data.get('client_manage_invoices')
        or auth_data.get('client_manage_bills')
    )
    if not (can_unreconcile_net_off or auth_data.get('client_manage_debit_invoice')):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = auth_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry is required.'}

    payload = body.model_dump(mode='json', exclude_none=True)
    payload['industry_id'] = industry_id
    payload['can_unreconcile_net_off'] = can_unreconcile_net_off
    res = await DatabaseHandler.execute_query(
        "CALL public.unreconcile_client_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message') or 'Journal Items could not be unreconciled.',
        }

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys(f'*account_*fs_{industry_id}*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/reconcile-admin-journal-entry',
    tags=["Journal Entries"],
    summary="Reconcile Admin Journal Entries",
    description="Reconciles matching Receivable or Payable journal items between two eligible Admin Manual Direct Journal Entries.",
)
@log_api_activity("Journal Entries", "ReconcileAdminJournalEntry")
@admin_login_required
async def reconcile_admin_journal_entry(
    request: Request,
    body: ReconcileAdminJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json')
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        "CALL public.reconcile_admin_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message', 'Journal Entries could not be reconciled.'),
        }

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            for key in keys:
                await cache.delete(key)
        except Exception:
            pass
    return data


@router.post(
    '/unreconcile-admin-journal-entry',
    tags=["Journal Entries"],
    summary="Unreconcile selected Admin Journal Items",
    description="Unreconciles selected direct allocations or uses the legacy journal item selection.",
)
@log_api_activity("Journal Entries", "UnreconcileAdminJournalEntry")
@admin_login_required
async def unreconcile_admin_journal_entry(
    request: Request,
    body: UnreconcileAdminJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not auth_data.get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json', exclude_none=True)
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        "CALL public.unreconcile_admin_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message') or 'Journal Items could not be unreconciled.',
        }

    data = res['data']
    if data.get('status'):
        try:
            admin_keys = await cache.keys('industry_account_move_*') or []
            client_keys = await cache.keys('*account_*fs_*') or []
            keys = set(admin_keys) | set(client_keys)
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/get-invoice-nozzle-dropdown',
    tags=["Client Invoices"],
    summary="Get Invoice Nozzle Dropdown",
    description="Endpoint for retrieving available nozzles for an invoice line, considering the given fuel type and active fuel shifts.",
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
                                        "name": "Nozzle 01"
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
@log_api_activity("Invoices", "GetInvoiceNozzleDropdown")
@login_required
async def get_invoice_nozzle_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives payload with required `shift_id` and optional `fuel_type_id` to filter the nozzles.

        Permission Validation:
            Requires an authenticated user with `is_super_user`, `client_manage_invoices`, `client_create_invoice`, `client_manage_bills`, or `client_create_bill` permission.
            Uses the authenticated user's active fuel station; a client cannot choose another station.

        Database Integration:
            Invokes stored procedure `CALL public.get_invoice_nozzle_dropdown($1)` passing in `industry_id`, `shift_id`, and `fuel_type_id`.

        Response Handling:
            Returns a list of matching nozzles in the format `[{id: 1, name: 'Nozzle 1'}, ...]`.

        Purpose:
            Provides a dropdown of available nozzles for constructing invoice lines, ensuring nozzles are active and not locked by another shift.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_create_invoice')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_create_bill')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = getattr(request.state, 'payload', {}) or {}
    shift_id = data.get('shift_id')
    fuel_type_id = data.get('fuel_type_id')

    if not shift_id:
        return {
            'code': 1,
            'message': 'Shift ID is required.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')
    payload = {
        'industry_id': fs_id,
        'shift_id': shift_id,
        'fuel_type_id': fuel_type_id
    }

    res_db = await DatabaseHandler.execute_query("CALL public.get_invoice_nozzle_dropdown($1)", params=[json.dumps(payload)])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.get(
    '/get-client-account-move-dropdown-list',
    tags=["Client Invoices"],
    summary="Get Client Invoice Dropdown List",
    description="Endpoint for retrieving invoices for dropdown selection for client users.",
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
                                        "name": "INV/2026/00001"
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
    '/get-client-account-move-dropdown',
    tags=["Client Invoices"],
    summary="Get Client Invoice Dropdown",
    description="Endpoint for retrieving invoices for dropdown selection for client users.",
    include_in_schema=False
)
@log_api_activity("Invoices", "GetClientAccountMoveDropdownList")
@login_required
async def get_client_account_move_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_view_all_invoices')
        or dictionary['data'].get('client_view_own_invoices')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')
    cache_key = f"industry_client_account_move_dropdown_list_fs_{fs_id}_default" if fs_id else "industry_account_move_dropdown_list_default_all_records"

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_dropdown_list($1)", params=[json.dumps(params_data)])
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
    '/get-client-vendor-bill-dropdown',
    tags=["Client Vendor Bills"],
    summary="Get Client Vendor Bill Dropdown",
    description="Endpoint for retrieving vendor bills for dropdown selection for client users.",
    responses={
        200: {
            "description": "Dropdown list retrieved successfully.",
            "content": {
                "application/json": {
                    "example": {
                        "code": 0,
                        "status": True,
                        "data": [
                            {"id": 1, "name": "BILL/2026/001"}
                        ]
                    }
                }
            }
        }
    }
)
@log_api_activity("Vendor Bills", "GetClientVendorBillDropdown")
@login_required
async def get_client_vendor_bill_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_view_all_bills')
        or dictionary['data'].get('client_view_own_bills')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')
    params_data = {}
    if fs_id:
        params_data['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query("CALL public.get_client_vendor_bill_dropdown($1)", params=[json.dumps(params_data)])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    return response





@router.get(
    '/get-client-account-move-form/{rec_id}',
    tags=["Client Invoices"],
    summary="Get Client Invoice Form",
    description="Endpoint for retrieving single invoice details by ID for client users.",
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
                                    "name": "INV/2026/00001",
                                    "subscription_id": 1,
                                    "amount_untaxed": 100.0,
                                    "amount_tax": 15.0,
                                    "amount_total": 115.0,
                                    "amount_residual": 115.0,
                                    "amount_due": 115.0,
                                    "payment_status": "Not Paid",
                                    "lines": [],
                                    "payments": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.get(
    '/get-client-vendor-bill-form/{rec_id}',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "GetClientAccountMoveForm")
@login_required
async def get_client_account_move_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    is_master_or_all = bool(
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_view_all_invoices')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_view_all_bills')
        or dictionary['data'].get('client_manage_debit_invoice')
        or dictionary['data'].get('client_view_all_debit_invoice')
    )
    can_view_own = bool(
        dictionary['data'].get('client_create_invoice')
        or dictionary['data'].get('client_view_own_invoices')
        or dictionary['data'].get('client_create_bill')
        or dictionary['data'].get('client_view_own_bills')
        or dictionary['data'].get('client_create_debit_invoice')
        or dictionary['data'].get('client_view_own_debit_invoice')
    )

    has_browser_invoice_view = bool(
        dictionary['data'].get('client_view_browser_sale')
        or dictionary['data'].get('client_manage_browser_sale')
        or dictionary['data'].get('client_view_browsers')
        or dictionary['data'].get('client_manage_browsers')
    )

    if not (is_master_or_all or can_view_own or has_browser_invoice_view):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')
    form_payload = {'rec_id': rec_id, 'image_url': filestore_url}
    if fs_id:
        form_payload['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.get_account_move_form($1)", params=[json.dumps(form_payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            procedure_response = _normalize_account_move_form_journal_entry_ids(res['data'])
            form_data = procedure_response.get('data') if isinstance(procedure_response.get('data'), dict) else procedure_response
            if not (is_master_or_all or can_view_own) and has_browser_invoice_view:
                if not form_data.get('browser_id'):
                    return {
                        'code': 1,
                        'message': 'Access Denied.',
                        'status': False
                    }
            if not is_master_or_all and can_view_own and not (has_browser_invoice_view and form_data.get('browser_id')):
                current_user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
                record_filler_id = form_data.get('filler_id')
                record_user_id = form_data.get('mobile_user_id')
                if current_user_id is not None:
                    # If filler_id exists, match against filler_id; otherwise match against mobile_user_id if present
                    is_owner = False
                    if record_filler_id is not None and int(record_filler_id) == int(current_user_id):
                        is_owner = True
                    elif record_filler_id is None and record_user_id is not None and int(record_user_id) == int(current_user_id):
                        is_owner = True
                    elif record_filler_id is None and record_user_id is None:
                        is_owner = True

                    if not is_owner:
                        return {
                            'code': 1,
                            'message': 'Access Denied.',
                            'status': False
                        }
            response.update(procedure_response)
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


@router.post(
    '/update-client-account-move',
    tags=["Client Invoices"],
    summary="Update Client Invoice",
    description="Endpoint for updating invoice details for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/update-client-vendor-bill',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "UpdateClientAccountMove")
@login_required
async def update_client_account_move(
    request: Request,
    body: UpdateAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_manage_debit_invoice')
        or dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    # data['accounting_origin'] = 'admin' if dictionary['data'].get('is_super_user') else 'client'
    data['accounting_origin'] = 'client'
    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        data['industry_id'] = fs_id
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    data['acting_user_id'] = user_id
    data['is_super_user'] = is_super_user
    data['must_be_shift_member'] = bool(dictionary['data'].get('client_debit_invoice_must_be_shift_member')) and not is_super_user

    res = await DatabaseHandler.execute_query("CALL public.update_account_move($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    payment_keys = await cache.keys("industry_account_payment_*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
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
    '/update-client-account-move-v2',
    tags=["Client Invoices"],
    summary="Update Client Invoice V2 (UPSERT Lines)",
    description="Endpoint for updating invoice details with line-level UPSERT and linked debit transaction sync.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice updated successfully (v2)."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "UpdateClientAccountMoveV2")
@login_required
async def update_client_account_move_v2(
    request: Request,
    body: UpdateAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_manage_debit_invoice')
        or dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    # data['accounting_origin'] = 'admin' if dictionary['data'].get('is_super_user') else 'client'
    data['accounting_origin'] = 'client'
    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        data['industry_id'] = fs_id
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    data['acting_user_id'] = user_id
    data['is_super_user'] = is_super_user
    data['must_be_shift_member'] = bool(dictionary['data'].get('client_debit_invoice_must_be_shift_member')) and not is_super_user

    res = await DatabaseHandler.execute_query("CALL public.update_account_move_v2($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    payment_keys = await cache.keys("industry_account_payment_*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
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
    '/confirm-client-account-move',
    tags=["Client Invoices"],
    summary="Confirm Client Invoice (Account Move)",
    description="Endpoint for confirming a draft invoice for client users and generating its final sequence number.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Confirmed Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account move confirmed successfully.",
                                "data": {"id": 1, "name": "INV/2026/1", "state_id": 2}
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/confirm-client-vendor-bill',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "ConfirmClientAccountMove")
@login_required
async def confirm_client_account_move(
    request: Request,
    body: ConfirmAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_manage_debit_invoice')
        or dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    rec_id = data.get("id") or body.id
    fs_id = dictionary['data'].get('industry_id')
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    payload = {
        "rec_id": rec_id,
        "industry_id": fs_id,
        "accounting_origin": 'client',
        "acting_user_id": user_id,
        "is_super_user": is_super_user,
        "must_be_shift_member": bool(dictionary['data'].get('client_debit_invoice_must_be_shift_member')) and not is_super_user,
    }

    res = await DatabaseHandler.execute_query("CALL public.confirm_account_move($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    payment_keys = await cache.keys("industry_account_payment_*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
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
    '/reset-client-account-move-to-draft',
    tags=["Client Invoices"],
    summary="Reset Client Invoice to Draft",
    description="Endpoint for resetting a confirmed invoice or bill back to draft state for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Client Invoice Reset to Draft Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account move reset to draft successfully.",
                                "data": {"id": 1, "name": "INV/2026/1", "state_id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/reset-client-vendor-bill-to-draft',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "ResetClientAccountMoveToDraft")
@login_required
async def reset_client_account_move_to_draft(
    request: Request,
    body: ResetAccountMoveToDraftRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_manage_debit_invoice')
        or dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    rec_id = data.get("id") or body.id
    fs_id = dictionary['data'].get('industry_id')
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    payload = {
        "rec_id": rec_id,
        "industry_id": fs_id,
        "acting_user_id": user_id,
        "is_super_user": is_super_user,
        "must_be_shift_member": bool(dictionary['data'].get('client_debit_invoice_must_be_shift_member')) and not is_super_user,
    }

    res = await DatabaseHandler.execute_query("CALL public.reset_account_move_to_draft($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    payment_keys = await cache.keys("industry_account_payment_*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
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
    '/delete-client-account-move/{rec_id}',
    tags=["Client Invoices"],
    summary="Delete Client Invoice",
    description="Endpoint for deleting an invoice by ID for client users.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/delete-client-account-move/{rec_id}',
    tags=["Client Invoices"],
    include_in_schema=False
)
@router.get(
    '/delete-client-vendor-bill/{rec_id}',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@router.post(
    '/delete-client-vendor-bill/{rec_id}',
    tags=["Client Vendor Bills"],
    include_in_schema=False
)
@log_api_activity("Invoices", "DeleteClientAccountMove")
@login_required
async def delete_client_account_move(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_manage_debit_invoice')
        or dictionary['data'].get('client_manage_browsers')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    is_super_user = bool(dictionary['data'].get('is_super_user'))
    delete_payload = {
        'rec_id': rec_id,
        'acting_user_id': user_id,
        'is_super_user': is_super_user,
        'must_be_shift_member': bool(dictionary['data'].get('client_debit_invoice_must_be_shift_member')) and not is_super_user,
    }
    if fs_id:
        delete_payload['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.delete_account_move($1)", params=[json.dumps(delete_payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                if fs_id:
                    move_keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                    payment_keys = await cache.keys(f"*account_payment_*fs_{fs_id}*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                else:
                    move_keys = await cache.keys("industry_account_move_*")
                    payment_keys = await cache.keys("industry_account_payment_*")
                    all_keys = list(set((move_keys or []) + (payment_keys or [])))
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
    '/client-add-account-move-image/{move_id}',
    tags=["Client Invoices"],
    summary="Add Image to Account Move (Client)",
    description="Endpoint for uploading and linking an image attachment to an existing account move.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Image Linked Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Image added to account move successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/client-add-account-move-image',
    tags=["Client Invoices"],
    include_in_schema=False
)
@log_api_activity("Invoices", "ClientAddAccountMoveImage")
@login_required
async def client_add_account_move_image(
    request: Request,
    move_id: Optional[int] = None,
    body: AddAccountMoveImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `AddAccountMoveImageRequest` body containing `move_id`,
            `base64_data`, `filename`, and `content_type`.

        Authorization & Ownership Validation:
            Validates client permissions (`is_super_user`, `client_manage_invoices`, `client_create_invoice`, `client_manage_bills`, or `client_create_bill`).
            Ensures target `account_move` exists and belongs to the authenticated client's `industry_id`.

        Attachment Processing Flow:
            1. Validate move and client ownership.
            2. Call `save_attachment` to store file content and get `attachment_id`.
            3. Update `attachments.move_id = move_id` for `id = attachment_id`.
            4. If DB update fails, cleanup newly created attachment.

        Response:
            Returns code=0, status=True, message on success, or error details on failure.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_create_invoice')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_create_bill')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    target_move_id = move_id or getattr(body, 'move_id', None)
    if not target_move_id:
        payload = dict(request.state.payload or {})
        target_move_id = payload.get('move_id')

    if not target_move_id:
        return {'code': 1, 'status': False, 'message': 'move_id is required.'}

    auth_fs_id = dictionary['data'].get('industry_id')
    is_super = dictionary['data'].get('is_super_user')

    # Step 1: Save attachment file
    try:
        from services.attachment_service import save_attachment
        attachment_id = await save_attachment(
            base64_file=body.base64_data,
            filename=body.filename,
            content_type=body.content_type
        )
    except Exception as e:
        error_logger.error(f"save_attachment failed: {e}")
        return {'code': 1, 'status': False, 'message': f'Failed to save attachment: {str(e)}'}

    if not attachment_id:
        return {'code': 1, 'status': False, 'message': 'Failed to save attachment.'}

    # Step 2: Validate move existence, ownership, and link attachment via Stored Procedure
    sp_payload = {
        'move_id': target_move_id,
        'attachment_id': attachment_id,
        'industry_id': auth_fs_id,
        'is_super_user': is_super
    }

    res = await DatabaseHandler.execute_query("CALL public.add_account_move_image($1)", params=[json.dumps(sp_payload)])
    if res.get('status') and res.get('data') and isinstance(res.get('data'), dict):
        sp_res = res['data']
        if sp_res.get('status'):
            response.update(sp_res)
        else:
            # Cleanup newly created attachment if SP returned error
            try:
                from services.attachment_service import delete_attachment
                await delete_attachment(attachment_id)
            except Exception:
                pass
            return sp_res
    else:
        # Cleanup newly created attachment if DB query failed
        try:
            from services.attachment_service import delete_attachment
            await delete_attachment(attachment_id)
        except Exception:
            pass
        return {'code': 1, 'status': False, 'message': res.get('message', 'Failed to link attachment to account move.')}

    # Clear relevant cache keys
    try:
        if auth_fs_id:
            move_keys = await cache.keys(f"*account_move_*fs_{auth_fs_id}*")
            if move_keys:
                await cache.delete(*move_keys)
        else:
            move_keys = await cache.keys("industry_account_move_*")
            if move_keys:
                await cache.delete(*move_keys)
    except Exception:
        pass

    response['message'] = 'Image added to account move successfully!'
    return response


@router.post(
    '/client-delete-account-move-image',
    tags=["Client Invoices"],
    summary="Delete Image from Account Move (Client)",
    description="Endpoint for deleting an attached image from an existing account move after validating station and invoice ownership.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Image Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Image deleted from account move successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "ClientDeleteAccountMoveImage")
@login_required
async def client_delete_account_move_image(
    request: Request,
    body: DeleteAccountMoveImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `DeleteAccountMoveImageRequest` JSON body containing `move_id` and `attachment_id`.

        Authorization & Ownership Validation:
            Validates client permissions (`is_super_user`, `client_manage_invoices`,
            `client_create_invoice`, `client_manage_bills`, or `client_create_bill`).
            Verifies inside `public.delete_account_move_image` that:
                1. Target `account_move` exists and belongs to the authenticated user's current `industry_id` (unless `is_super_user`).
                2. Target `attachments` record exists and is linked to `move_id`.

        Deletion Flow:
            1. Validate ownership and delete the `attachments` row atomically via `CALL public.delete_account_move_image($1)`.
            2. Delete the physical file from storage using `storage.delete_file` only after DB deletion succeeds.
            3. Clear relevant `account_move` Redis cache keys.

        Response:
            Returns `code=0`, `status=True`, `message` on success, or error details (`code=1`, `status=False`) on failure.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_create_invoice')
        or dictionary['data'].get('client_manage_bills')
        or dictionary['data'].get('client_create_bill')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    auth_fs_id = dictionary['data'].get('industry_id')
    is_super = bool(dictionary['data'].get('is_super_user'))

    sp_payload = {
        'move_id': body.move_id,
        'attachment_id': body.attachment_id,
        'industry_id': auth_fs_id,
        'is_super_user': is_super
    }

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_account_move_image($1)",
        params=[json.dumps(sp_payload)]
    )
    if res.get('status') and res.get('data') and isinstance(res.get('data'), dict):
        sp_res = dict(res['data'])
        deleted_file_path = sp_res.pop('file_path', None)
        if sp_res.get('status'):
            if deleted_file_path:
                try:
                    from services.attachment_service import storage
                    await storage.delete_file(deleted_file_path)
                except Exception as e:
                    error_logger.error(f"Failed to delete attachment file '{deleted_file_path}' from storage: {e}")
            response.update(sp_res)
        else:
            return sp_res
    else:
        return {
            'code': 1,
            'status': False,
            'message': res.get('message', 'Failed to delete attachment from account move.')
        }

    # Clear relevant cache keys
    try:
        if auth_fs_id:
            move_keys = await cache.keys(f"*account_move_*fs_{auth_fs_id}*")
            if move_keys:
                await cache.delete(*move_keys)
        else:
            move_keys = await cache.keys("industry_account_move_*")
            if move_keys:
                await cache.delete(*move_keys)
    except Exception:
        pass

    return response


@router.post(
    '/get-account-move-split-form',
    tags=["Invoices"],
    summary="Get Account Move Split Form",
    description="Fetch invoice details and split options for splitting an invoice.",
)
@router.post(
    '/get-client-account-move-split-form',
    tags=["Invoices"],
    summary="Get Client Account Move Split Form",
    description="Fetch invoice details and split options for client panel.",
    include_in_schema=False
)
@log_api_activity("Invoices", "GetAccountMoveSplitForm")
@login_required
async def get_account_move_split_form(
    request: Request,
    body: GetAccountMoveSplitFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_create_invoice')
        or dictionary['data'].get('client_manage_browser_sale')
        or dictionary['data'].get('client_view_browser_sale')
        or dictionary['data'].get('client_manage_browsers')
        or dictionary['data'].get('client_view_browsers')
    ):
        return {'code': 0, 'message': 'Access Denied.', 'status': True}

    data = request.state.payload or {}
    move_id = data.get('id') or data.get('move_id') or data.get('rec_id') or body.id or body.move_id or body.rec_id

    if not move_id:
        return {'code': 1, 'status': False, 'message': 'Invoice ID is required.'}

    sp_payload = {'rec_id': move_id}
    res = await DatabaseHandler.execute_query("CALL public.get_account_move_split_form($1)", params=[json.dumps(sp_payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Record not found.')})
    return response


@router.post(
    '/split-account-move',
    tags=["Invoices"],
    summary="Split Invoice by Amount",
    description="Split a cash invoice into multiple smaller invoices based on split amount.",
)
@router.post(
    '/split-client-account-move',
    tags=["Invoices"],
    summary="Split Client Invoice by Amount",
    description="Split a cash invoice into multiple smaller invoices for client panel.",
    include_in_schema=False
)
@log_api_activity("Invoices", "SplitAccountMove")
@login_required
async def split_account_move(
    request: Request,
    body: SplitAccountMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_invoices')
        or dictionary['data'].get('client_create_invoice')
        or dictionary['data'].get('client_manage_browsers')
    ):
        return {'code': 0, 'message': 'Access Denied.', 'status': True}

    data = request.state.payload or {}
    move_id = data.get('id') or data.get('move_id') or data.get('rec_id') or body.id or body.move_id or body.rec_id
    split_amount = data.get('split_amount') if data.get('split_amount') is not None else body.split_amount
    shift_id = data.get('shift_id') if data.get('shift_id') is not None else body.shift_id
    payment_history_id = data.get('payment_history_id') if data.get('payment_history_id') is not None else body.payment_history_id

    if not move_id:
        return {'code': 1, 'status': False, 'message': 'Invoice ID is required.'}
    if split_amount is None or float(split_amount) <= 0:
        return {'code': 1, 'status': False, 'message': 'Split amount must be greater than zero.'}

    sp_payload = {
        'rec_id': move_id,
        'split_amount': float(split_amount),
        'accounting_origin':'client'
        # 'accounting_origin': 'admin' if dictionary['data'].get('is_super_user') else 'client'
    }
    if shift_id is not None:
        sp_payload['shift_id'] = shift_id
    if payment_history_id is not None:
        sp_payload['payment_history_id'] = payment_history_id

    res = await DatabaseHandler.execute_query("CALL public.split_account_move($1)", params=[json.dumps(sp_payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            # Clear cache
            try:
                move_keys = await cache.keys("industry_account_move_*")
                if move_keys:
                    await cache.delete(*move_keys)
            except Exception:
                pass
        else:
            response.update({'code': 1, 'status': False, 'message': 'Operation failed.'})
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response


@router.post(
    '/create-account-journal-entry',
    tags=["Journal Entries"],
    summary="Create Direct Journal Entry (Admin)",
    description="Creates a Direct Journal Entry draft using the Admin chart of accounts.",
)
@log_api_activity("Journal Entries", "CreateAdminDirectJournalEntry")
@admin_login_required
async def create_admin_direct_journal_entry(
    request: Request,
    body: CreateDirectJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not dictionary['data'].get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json')
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        "CALL public.create_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status'):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to create Journal Entry.')}
    data = res.get('data')
    if not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Unable to create Journal Entry.'}
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/create-client-account-journal-entry',
    tags=["Client Journal Entries"],
    summary="Create Direct Journal Entry (Client)",
    description="Creates a Direct Journal Entry draft for the authenticated fuel station.",
)
@log_api_activity("Journal Entries", "CreateClientDirectJournalEntry")
@login_required
async def create_client_direct_journal_entry(
    request: Request,
    body: CreateClientDirectJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data') or {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_manage_bills')
        or user_data.get('client_manage_debit_invoice')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = user_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}

    payload = body.model_dump(mode='json')
    payload.update({
        'access_scope': 'client',
        'industry_id': industry_id,
        'filler_id': user_data.get('user_id') or user_data.get('id'),
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.create_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status'):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to create Journal Entry.')}
    data = res.get('data')
    if not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Unable to create Journal Entry.'}
    if data.get('status'):
        try:
            keys = await cache.keys(f"*account_move_*fs_{industry_id}*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/confirm-account-journal-entry',
    tags=["Journal Entries"],
    summary="Confirm Journal Entry (Admin)",
    description="Confirms a balanced Journal Entry using the dedicated confirmation workflow.",
)
@log_api_activity("Journal Entries", "ConfirmAdminJournalEntry")
@admin_login_required
async def confirm_admin_journal_entry(
    request: Request,
    body: ConfirmAccountJounralRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not dictionary['data'].get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    request_data = request.state.payload or {}
    move_id = request_data.get('move_id') or request_data.get('id') or body.id
    payload = {'move_id': move_id, 'access_scope': 'admin'}
    res = await DatabaseHandler.execute_query(
        "CALL public.confirm_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to confirm Journal Entry.')}
    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            keys += await cache.keys('industry_account_payment_*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/confirm-client-account-journal-entry',
    tags=["Client Journal Entries"],
    summary="Confirm Journal Entry (Client)",
    description="Confirms a balanced Journal Entry belonging to the authenticated fuel station.",
)
@log_api_activity("Journal Entries", "ConfirmClientJournalEntry")
@login_required
async def confirm_client_journal_entry(
    request: Request,
    body: ConfirmAccountJounralRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data') or {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_manage_bills')
        or user_data.get('client_manage_debit_invoice')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = user_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}

    request_data = request.state.payload or {}
    move_id = request_data.get('move_id') or request_data.get('id') or body.id
    payload = {
        'move_id': move_id,
        'access_scope': 'client',
        'industry_id': industry_id,
    }
    res = await DatabaseHandler.execute_query(
        "CALL public.confirm_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to confirm Journal Entry.')}
    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys(f"*account_move_*fs_{industry_id}*")
            keys += await cache.keys(f"*account_payment_*fs_{industry_id}*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data



@router.post(
    '/draft-account-journal-entry',
    tags=["Journal Entries"],
    summary="Draft Journal Entry (Admin)",
    description="Return a confirmed Direct Journal Entry to Draft.",
)
@log_api_activity("Journal Entries", "DraftAdminJournalEntry")
@admin_login_required
async def draft_admin_journal_entry(
    request: Request,
    body: DraftAccountJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = {'move_id': body.move_id, 'access_scope': 'admin'}
    res = await DatabaseHandler.execute_query(
        "CALL public.draft_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to draft Journal Entry.')}

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            keys += await cache.keys('industry_account_payment_*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/draft-client-account-journal-entry',
    tags=["Client Journal Entries"],
    summary="Draft Journal Entry (Client)",
    description="Return a confirmed Direct Journal Entry belonging to the authenticated fuel station to Draft.",
)
@log_api_activity("Journal Entries", "DraftClientJournalEntry")
@login_required
async def draft_client_journal_entry(
    request: Request,
    body: DraftAccountJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data') or {}
    is_super_user = bool(user_data.get('is_super_user'))
    industry_id = user_data.get('industry_id')
    if not industry_id and not is_super_user:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}

    if not (
        is_super_user
        or user_data.get('client_manage_invoices')
        or user_data.get('client_manage_bills')
        or user_data.get('client_manage_debit_invoice')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = {
        'move_id': body.move_id,
        'access_scope': 'client',
        'industry_id': industry_id,
        'is_super_user': is_super_user,
    }
    res = await DatabaseHandler.execute_query(
        "CALL public.draft_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to draft Journal Entry.')}

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys(f"*account_move_*fs_{industry_id}*") if industry_id else await cache.keys('industry_account_move_*')
            payment_keys = await cache.keys(f"*account_payment_*fs_{industry_id}*") if industry_id else await cache.keys('industry_account_payment_*')
            keys += payment_keys
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/update-account-journal-entry',
    tags=["Journal Entries"],
    summary="Update Direct Journal Entry (Admin)",
    description="Updates editable header fields and journal items on a Draft Direct Journal Entry.",
)
@log_api_activity("Journal Entries", "UpdateAdminDirectJournalEntry")
@admin_login_required
async def update_admin_direct_journal_entry(
    request: Request,
    body: UpdateDirectJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not dictionary['data'].get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = body.model_dump(mode='json', exclude_unset=True)
    payload['access_scope'] = 'admin'
    res = await DatabaseHandler.execute_query(
        "CALL public.update_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to update Journal Entry.')}

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.post(
    '/update-client-account-journal-entry',
    tags=["Client Journal Entries"],
    summary="Update Direct Journal Entry (Client)",
    description="Updates editable header fields and journal items on a Draft Direct Journal Entry belonging to the authenticated fuel station.",
)
@log_api_activity("Journal Entries", "UpdateClientDirectJournalEntry")
@login_required
async def update_client_direct_journal_entry(
    request: Request,
    body: UpdateDirectJournalEntryRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data') or {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_manage_bills')
        or user_data.get('client_manage_debit_invoice')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = user_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}

    payload = body.model_dump(mode='json', exclude_unset=True)
    payload.update({
        'access_scope': 'client',
        'industry_id': industry_id,
    })
    res = await DatabaseHandler.execute_query(
        "CALL public.update_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to update Journal Entry.')}

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys(f"*account_move_*fs_{industry_id}*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.get(
    '/delete-account-journal-entry/{rec_id}',
    tags=["Journal Entries"],
    summary="Delete Draft Direct Journal Entry (Admin)",
    description="Deletes a Draft Direct Journal Entry and its Journal Items.",
)
@log_api_activity("Journal Entries", "DeleteAdminDirectJournalEntry")
@admin_login_required
async def delete_admin_direct_journal_entry(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = {'move_id': rec_id, 'access_scope': 'admin'}
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to delete Journal Entry.')}

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys('industry_account_move_*')
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data


@router.get(
    '/delete-client-account-journal-entry/{rec_id}',
    tags=["Client Journal Entries"],
    summary="Delete Draft Direct Journal Entry (Client)",
    description="Deletes a Draft Direct Journal Entry belonging to the authenticated fuel station.",
)
@log_api_activity("Journal Entries", "DeleteClientDirectJournalEntry")
@login_required
async def delete_client_direct_journal_entry(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data') or {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_manage_bills')
        or user_data.get('client_manage_debit_invoice')
    ):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    industry_id = user_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Authenticated Industry context is required.'}

    payload = {
        'move_id': rec_id,
        'access_scope': 'client',
        'industry_id': industry_id,
    }
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_journal_entry($1)",
        params=[json.dumps(payload)],
    )
    if not res.get('status') or not isinstance(res.get('data'), dict):
        return {'code': 1, 'status': False, 'message': res.get('message', 'Unable to delete Journal Entry.')}

    data = res['data']
    if data.get('status'):
        try:
            keys = await cache.keys(f"*account_move_*fs_{industry_id}*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    return data



@router.post(
    "/create-internal-transfer-move",
    tags=["Internal Transfers"],
    summary="Create Internal Transfer Move",
    description="Creates an internal money transfer between two payment methods (e.g. Cash to Bank) generating double-entry journal items in account_move and account_move_line.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Transfer Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Internal transfer created successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("InternalTransfer", "CreateInternalTransferMove")
@login_required
async def create_internal_transfer_move(
    request: Request,
    body: CreateInternalTransferMoveRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload (`CreateInternalTransferMoveRequest`) containing `from_payment_type_id`,
            `to_payment_type_id`, `amount`, optional `date`, and optional `narration`.
            Injects active `industry_id` from user session context.

        Validation:
            1. Validates that source and destination payment methods cannot be identical.
            2. Checks that source payment method has sufficient available balance (`>= amount`).

        Database Integration:
            Invokes stored procedure `CALL public.create_internal_transfer_move($1)`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payment_types')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_create_invoice')
        or user_data.get('client_manage_bills')
        or user_data.get('client_create_bill')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = user_data.get('industry_id')
    data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_internal_transfer_move($1)", params=[json.dumps(data)])
    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['message'] = 'Internal transfer created successfully.'
        try:
            if fs_id:
                keys = await cache.keys(f"*account_move_*fs_{fs_id}*")
                if keys:
                    await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Failed to create internal transfer.')})

    return response


@router.get(
    "/get-internal-transfer-form/{rec_id}",
    tags=["Internal Transfers"],
    summary="Get Internal Transfer Form",
    description="Retrieves details and double-entry journal items for a single internal transfer move.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Transfer Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 10,
                                    "name": "TRF/2026/00001",
                                    "date": "2026-11-04",
                                    "amount": 1000.0,
                                    "from_payment_type_id": 1,
                                    "from_payment_type_name": "Cash",
                                    "to_payment_type_id": 2,
                                    "to_payment_type_name": "Bank",
                                    "narration": "Cash deposited to Bank",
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
@log_api_activity("InternalTransfer", "GetInternalTransferForm")
@login_required
async def get_internal_transfer_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives record ID (`rec_id`) via URL path parameter.
            Injects active `industry_id` from session context.

        Database Integration:
            Invokes stored procedure `CALL public.get_internal_transfer_form($1)`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payment_types')
        or user_data.get('client_view_payment_types')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_view_all_invoices')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = user_data.get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.get_internal_transfer_form($1)",
        params=[json.dumps({'id': rec_id, 'industry_id': fs_id})]
    )

    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Record not found.')})

    return response


@router.post(
    '/get-internal-transfer-list',
    response_description="Get Internal Transfer List",
    description="Retrieve paginated list of internal transfers with source payment, to payment, date, and amount.",
    responses={
        200: {
            "description": "Internal transfer list retrieved successfully.",
            "content": {
                "application/json": {
                    "example": {
                        "code": 0,
                        "status": True,
                        "data": {
                            "records": [
                                {
                                    "id": 1,
                                    "name": "TRF/2026/00001",
                                    "date": "2026-11-04",
                                    "amount": 1000.0,
                                    "from_payment_type_id": 1,
                                    "source_payment": "Cash",
                                    "to_payment_type_id": 2,
                                    "to_payment": "Bank",
                                    "state": "posted"
                                }
                            ],
                            "total_records": 1,
                            "page": 1,
                            "limit": 80
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("InternalTransfer", "GetInternalTransferList")
@login_required
async def get_internal_transfer_list(
    request: Request,
    body: GetInternalTransferMoveListRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives pagination, search_word, and optional filters for payment types and date range.
            Injects active `industry_id` from session context.

        Database Integration:
            Invokes stored procedure `CALL public.get_internal_transfer_list($1)`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payment_types')
        or user_data.get('client_view_payment_types')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_view_all_invoices')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    raw_payload = request.state.payload or {}
    payload = body.model_dump()
    payload.update({k: v for k, v in raw_payload.items() if v is not None})

    fs_id = user_data.get('industry_id')
    if fs_id and not payload.get('industry_id'):
        payload['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_internal_transfer_list($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response.update({'code': 1, 'status': False, 'message': 'Operation failed.'})
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})

    return response


@router.post(
    '/update-internal-transfer-move',
    response_description="Update Internal Transfer Move",
    description="Update an existing internal transfer move record and its double-entry liquidity lines.",
    responses={
        200: {
            "description": "Internal transfer updated successfully.",
            "content": {
                "application/json": {
                    "example": {
                        "code": 0,
                        "status": True,
                        "message": "Internal transfer updated successfully."
                    }
                }
            }
        }
    }
)
@log_api_activity("InternalTransfer", "UpdateInternalTransferMove")
@login_required
async def update_internal_transfer_move(
    request: Request,
    body: UpdateInternalTransferMoveRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives transfer ID, from_payment_type_id, to_payment_type_id, amount, date, narration.
            Injects active `industry_id` from session context.

        Database Integration:
            Invokes stored procedure `CALL public.update_internal_transfer_move($1)`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payment_types')
        or user_data.get('client_manage_invoices')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    raw_payload = request.state.payload or {}
    payload = body.model_dump()
    payload.update({k: v for k, v in raw_payload.items() if v is not None})

    fs_id = user_data.get('industry_id')
    if fs_id and not payload.get('industry_id'):
        payload['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query(
        "CALL public.update_internal_transfer_move($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        try:
            move_keys = await cache.keys("industry_account_move_*")
            if move_keys:
                await cache.delete(*move_keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Update failed.')})

    return response


@router.get(
    '/delete-internal-transfer-move/{rec_id}',
    response_description="Delete Internal Transfer Move",
    description="Delete an internal transfer move and its associated move lines.",
    responses={
        200: {
            "description": "Internal transfer deleted successfully.",
            "content": {
                "application/json": {
                    "example": {
                        "code": 0,
                        "status": True,
                        "message": "Internal transfer deleted successfully."
                    }
                }
            }
        }
    }
)
@log_api_activity("InternalTransfer", "DeleteInternalTransferMove")
@login_required
async def delete_internal_transfer_move(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives transfer move ID (`rec_id`) via URL path parameter.
            Injects active `industry_id` from session context.

        Database Integration:
            Invokes stored procedure `CALL public.delete_internal_transfer_move($1)`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payment_types')
        or user_data.get('client_manage_invoices')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = user_data.get('industry_id')
    payload = {'rec_id': rec_id, 'industry_id': fs_id}

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_internal_transfer_move($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        try:
            move_keys = await cache.keys("industry_account_move_*")
            if move_keys:
                await cache.delete(*move_keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Delete failed.')})

    return response


# =====================================================================
# UNIFIED ACCOUNT MOVE PDF GENERATION SERVICE (INVOICE, BILL, LEDGER)
# =====================================================================

_dejavu_registered = False


def _ensure_dejavu_font() -> bool:
    global _dejavu_registered
    if _dejavu_registered:
        return True

    repo_font_dir = os.path.join(os.path.dirname(__file__), "../assets/fonts")
    repo_font = os.path.join(repo_font_dir, "DejaVuSans.ttf")
    repo_bold = os.path.join(repo_font_dir, "DejaVuSans-Bold.ttf")

    host_font = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
    host_bold = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"

    if os.path.isfile(host_font) and not os.path.isfile(repo_font):
        try:
            os.makedirs(repo_font_dir, exist_ok=True)
            shutil.copyfile(host_font, repo_font)
            if os.path.isfile(host_bold):
                shutil.copyfile(host_bold, repo_bold)
        except Exception as ex:
            error_logger.warning("Could not auto-copy host font to repo: %s", str(ex))

    font_candidates = [
        repo_font,
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/local/share/fonts/DejaVuSans.ttf",
    ]
    for fp in font_candidates:
        if os.path.isfile(fp):
            try:
                pdfmetrics.registerFont(TTFont("DejaVuSans", fp))
                bold_fp = fp.replace("DejaVuSans.ttf", "DejaVuSans-Bold.ttf")
                if os.path.isfile(bold_fp):
                    pdfmetrics.registerFont(TTFont("DejaVuSans-Bold", bold_fp))
                _dejavu_registered = True
                return True
            except Exception as ex:
                error_logger.warning("Could not register DejaVuSans font %s: %s", fp, str(ex))
    return False


try:
    _ensure_dejavu_font()
except Exception as _ex:
    error_logger.warning("Error initializing fonts: %s", str(_ex))


def _generate_curved_header_png(theme_hex: str, curve_end_x: int, curve_start_x: int) -> str:
    """
    Draws the header banner with smooth cubic-bezier curve using Pillow.
    Returns a data:image/png;base64 string.
    """
    clean = theme_hex.lstrip("#").strip()
    if len(clean) != 6:
        clean = "094E90"
    r = int(clean[0:2], 16)
    g = int(clean[2:4], 16)
    b = int(clean[4:6], 16)

    r_tint = round(r * 0.08 + 255 * 0.92)
    g_tint = round(g * 0.08 + 255 * 0.92)
    b_tint = round(b * 0.08 + 255 * 0.92)
    fill_rgb = (r_tint, g_tint, b_tint)

    scale = 2
    W = 800 * scale
    H = 148 * scale
    p_end_x = curve_end_x * scale
    p_start_x = curve_start_x * scale
    inflect_x = round((curve_start_x + curve_end_x) / 2) * scale
    y_top_cut = 102 * scale

    curve_pts = []
    steps = 40
    for i in range(steps + 1):
        t = i / steps
        bx = (
            ((1 - t) ** 3) * p_end_x
            + 3 * ((1 - t) ** 2) * t * inflect_x
            + 3 * (1 - t) * (t ** 2) * inflect_x
            + (t ** 3) * p_start_x
        )
        by = (
            ((1 - t) ** 3) * y_top_cut
            + 3 * ((1 - t) ** 2) * t * y_top_cut
            + 3 * (1 - t) * (t ** 2) * H
            + (t ** 3) * H
        )
        curve_pts.append((round(bx), round(by)))

    polygon = [(0, 0), (W, 0), (W, y_top_cut)] + curve_pts + [(0, H), (0, 0)]

    img = Image.new("RGBA", (W, H), (255, 255, 255, 0))
    draw = ImageDraw.Draw(img)
    draw.polygon(polygon, fill=fill_rgb)
    img = img.resize((800, 148), Image.Resampling.LANCZOS)

    buf = BytesIO()
    img.save(buf, format="PNG")
    b64 = base64.b64encode(buf.getvalue()).decode("ascii")
    return f"data:image/png;base64,{b64}"


def _find_chrome_executable() -> Optional[str]:
    candidates = [
        "google-chrome",
        "google-chrome-stable",
        "chromium",
        "chromium-browser",
        "/usr/bin/google-chrome",
        "/usr/bin/google-chrome-stable",
        "/usr/bin/chromium",
        "/usr/bin/chromium-browser",
        "/snap/bin/chromium",
    ]
    for c in candidates:
        p = shutil.which(c)
        if p and os.path.isfile(p):
            return p
    return None


async def _render_pdf_with_chrome(html_content: str) -> bytes:
    chrome_bin = _find_chrome_executable()
    if not chrome_bin:
        raise RuntimeError("No Chrome/Chromium executable found on server.")

    with tempfile.TemporaryDirectory() as tmp_dir:
        input_html_path = os.path.join(tmp_dir, "document.html")
        output_pdf_path = os.path.join(tmp_dir, "output.pdf")
        user_data_dir = os.path.join(tmp_dir, "chrome_profile")
        os.makedirs(user_data_dir, exist_ok=True)

        with open(input_html_path, "w", encoding="utf-8") as f:
            f.write(html_content)

        base_cmd = [
            chrome_bin,
            "--headless=new",
            f"--user-data-dir={user_data_dir}",
            "--no-sandbox",
            "--disable-gpu",
            "--disable-software-rasterizer",
            "--disable-dev-shm-usage",
            "--disable-web-security",
            "--allow-file-access-from-files",
            "--no-pdf-header-footer",
            "--run-all-compositor-stages-before-draw",
            f"--print-to-pdf={output_pdf_path}",
            f"file://{input_html_path}",
        ]

        proc = await asyncio.create_subprocess_exec(
            *base_cmd,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )

        try:
            stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=20.0)
        except asyncio.TimeoutError:
            proc.kill()
            raise RuntimeError("Chrome headless PDF generation timed out after 20s")

        if not os.path.exists(output_pdf_path) or os.path.getsize(output_pdf_path) == 0:
            err_msg = stderr.decode("utf-8", errors="replace") if stderr else ""
            error_logger.warning("Chrome --headless=new failed (stderr: %s). Trying --headless legacy...", err_msg)
            fallback_cmd = list(base_cmd)
            fallback_cmd[1] = "--headless"
            proc2 = await asyncio.create_subprocess_exec(
                *fallback_cmd,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            try:
                stdout2, stderr2 = await asyncio.wait_for(proc2.communicate(), timeout=20.0)
            except asyncio.TimeoutError:
                proc2.kill()
                raise RuntimeError("Chrome legacy headless PDF generation timed out after 20s")

        if not os.path.exists(output_pdf_path) or os.path.getsize(output_pdf_path) == 0:
            err_msg2 = (
                stderr2.decode("utf-8", errors="replace")
                if "stderr2" in locals() and stderr2
                else (stderr.decode("utf-8", errors="replace") if stderr else "")
            )
            raise RuntimeError(f"Chrome headless failed to create PDF file. Stderr: {err_msg2}")

        with open(output_pdf_path, "rb") as f:
            pdf_bytes = f.read()

        return _stamp_page_numbers_pypdf(pdf_bytes)


def _stamp_page_numbers_pypdf(pdf_bytes: bytes) -> bytes:
    try:
        import io
        from pypdf import PdfReader, PdfWriter
        from reportlab.pdfgen import canvas

        writer = PdfWriter(clone_from=io.BytesIO(pdf_bytes))
        total_pages = len(writer.pages)
        if total_pages <= 0:
            return pdf_bytes

        for idx, page in enumerate(writer.pages):
            page_num_str = f"Page {idx + 1} / {total_pages}"
            packet = io.BytesIO()
            page_w = float(page.mediabox.width)
            page_h = float(page.mediabox.height)
            can = canvas.Canvas(packet, pagesize=(page_w, page_h))

            right_margin_pt = 15.0 * 72.0 / 25.4
            x_right = page_w - right_margin_pt
            y_bottom = 6.0 * 72.0 / 25.4

            can.setFillColorRGB(1, 1, 1)
            can.rect(x_right - 70, y_bottom - 2, 72, 16, fill=1, stroke=0)

            can.setFillColorRGB(0.39, 0.45, 0.55)
            can.setFont("Helvetica", 10.5)
            can.drawRightString(x_right, y_bottom, page_num_str)
            can.save()

            packet.seek(0)
            overlay = PdfReader(packet).pages[0]
            page.merge_page(overlay)

        output_stream = io.BytesIO()
        writer.write(output_stream)
        return output_stream.getvalue()
    except Exception as ex:
        error_logger.warning("Error stamping page numbers: %s", str(ex))
        return pdf_bytes


def _render_pdf_with_weasyprint(html_content: str) -> bytes:
    """
    Renders pure HTML5 + CSS + SVG to PDF using WeasyPrint.
    Provides diagnostic reporting if either the python package (from requirements.txt)
    or Linux host C-libraries (libpango, libcairo) are missing.
    """
    try:
        import weasyprint
    except ModuleNotFoundError as e:
        raise RuntimeError(
            "WeasyPrint is not installed in the Python environment. "
            "Please ensure 'weasyprint' in requirements.txt is installed via pip (pip install weasyprint)."
        ) from e
    except (ImportError, OSError) as e:
        err_msg = str(e)
        raise RuntimeError(
            f"Linux host is missing required system C-libraries for WeasyPrint: {err_msg}. "
            "These system libraries cannot be installed from requirements.txt alone. "
            "They require Linux host packages: sudo apt-get update && sudo apt-get install -y libpango-1.0-0 libpangoft2-1.0-0 libcairo2 libgdk-pixbuf2.0-0 libffi-dev"
        ) from e
    except Exception as e:
        raise RuntimeError(f"WeasyPrint initialization failed: {str(e)}") from e

    try:
        raw_bytes = weasyprint.HTML(string=html_content).write_pdf()
        return _stamp_page_numbers_pypdf(raw_bytes)
    except Exception as e:
        raise RuntimeError(f"WeasyPrint PDF rendering failed: {str(e)}") from e


class AccountMovePdfService:
    """
    Uniform, reusable PDF rendering and generation engine for all Account Moves (Invoices and Bills)
    and related Partner Reports (Customer Ledger).
    Uses high-fidelity modern HTML5 vector layouts with headless Chrome primary and xhtml2pdf fallback.
    """

    @staticmethod
    async def get_move_data(move_id: int) -> dict:
        """
        Fetches full invoice/bill data using stored procedure get_account_move_form.
        """
        res = await DatabaseHandler.execute_query(
            "CALL public.get_account_move_form($1)",
            params=[json.dumps({"rec_id": move_id, "image_url": filestore_url})],
        )
        if res.get("status") and res.get("data"):
            data = res["data"]
            if isinstance(data, dict):
                return data.get("data") if isinstance(data.get("data"), dict) else data
        return {}

    @staticmethod
    async def get_payment_data(payment_id: int) -> dict:
        """Fetch payment details using the existing account payment form procedure."""
        res = await DatabaseHandler.execute_query(
            "CALL public.get_account_payment_form($1)",
            params=[json.dumps({"rec_id": payment_id})],
        )
        if res.get("status") and isinstance(res.get("data"), dict):
            data = res["data"]
            if data.get("status") and isinstance(data.get("data"), dict):
                return data["data"]
        return {}

    @classmethod
    async def get_partner_ledger_data(
        cls,
        move_id: int,
        partner_id: Optional[int] = None,
        auth_user_id: Optional[int] = None,
        industry_id: Optional[int] = None,
        start_date: Optional[str] = None,
        end_date: Optional[str] = None,
        user_id: Optional[int] = None,
    ) -> dict:
        """
        Fetches dynamic partner ledger data for the invoice/bill partner using get_partner_ledger SP
        with a direct SQL query fallback to guarantee full transaction history is returned.
        """
        inv_data = await cls.get_move_data(move_id) if move_id else {}

        effective_partner_id = (
            partner_id
            or user_id
            or inv_data.get("mobile_user_id")
            or inv_data.get("customer_id")
            or inv_data.get("partner_id")
            or 0
        )
        effective_station_id = (
            industry_id
            or inv_data.get("industry_id")
            or (inv_data.get("station") or {}).get("id")
            or 0
        )

        # If move_id was provided and we still lack partner or station, query account_move directly
        if move_id:
            try:
                mv_row = await DatabaseHandler.execute_query(
                    "SELECT industry_id, mobile_user_id, name, move_date, type_id FROM public.account_move WHERE id = $1 LIMIT 1;",
                    params=[move_id]
                )
                if mv_row.get("status") and mv_row.get("data"):
                    r_list = mv_row["data"] if isinstance(mv_row["data"], list) else [mv_row["data"]]
                    if r_list and isinstance(r_list[0], dict):
                        r0 = r_list[0]
                        if not effective_partner_id:
                            effective_partner_id = r0.get("mobile_user_id") or 0
                        if not effective_station_id:
                            effective_station_id = r0.get("industry_id") or 0
                        if not inv_data.get("move_date") and r0.get("move_date"):
                            inv_data["move_date"] = str(r0.get("move_date"))
            except Exception as e:
                error_logger.warning("Error fetching account_move row for partner ledger: %s", str(e))

        # Lookup partner meta from mobile_users table
        partner_meta = {}
        if effective_partner_id:
            try:
                cust_res = await DatabaseHandler.execute_query(
                    """SELECT mu.id, mu.name, mu.street, mu.email, mu.mobile_number,
                              mu.is_fuel_customer, mu.is_fuel_vendor,
                              c.name AS city_name, s.name AS state_name
                       FROM public.mobile_users mu
                       LEFT JOIN public.city_master c ON c.id = mu.city_id
                       LEFT JOIN public.state_master s ON s.id = mu.state_id
                       WHERE mu.id = $1 LIMIT 1;""",
                    params=[int(effective_partner_id)]
                )
                if cust_res.get("status") and cust_res.get("data"):
                    c_rows = cust_res["data"] if isinstance(cust_res["data"], list) else [cust_res["data"]]
                    if c_rows and isinstance(c_rows[0], dict):
                        partner_meta = c_rows[0]
                        if not inv_data.get("mobile_user_name"):
                            inv_data["mobile_user_name"] = partner_meta.get("name")
                        if not inv_data.get("customer_street"):
                            inv_data["customer_street"] = partner_meta.get("street")
                        if not inv_data.get("customer_city_name"):
                            inv_data["customer_city_name"] = partner_meta.get("city_name")
                        if not inv_data.get("customer_state_name"):
                            inv_data["customer_state_name"] = partner_meta.get("state_name")
            except Exception as e:
                error_logger.warning("Error fetching partner details for partner ledger: %s", str(e))

        is_vendor = (
            partner_meta.get("is_fuel_vendor") is True
            or str(inv_data.get("type") or "").strip().lower() in ("bill", "vendor bill")
        )

        # Fallback to station / owner reporting details if not in inv_data
        if effective_station_id and not inv_data.get("reporting_company_name"):
            try:
                fs_res = await DatabaseHandler.execute_query(
                    """SELECT fs.name, fs.street, fs.theme_color, fs.mobile, fs.email,
                              fs.override_reporting, fs.reporting_company_name, fs.reporting_phone,
                              fs.reporting_email, fs.reporting_gst_number, fs.reporting_vat_number,
                              fs.reporting_cin_number, fs.reporting_logo_id, fs.reporting_theme_color,
                              fs.reporting_street, fs.reporting_pincode,
                              c.name AS city_name, s.name AS state_name,
                              cm_rep.name AS rep_city_name, sm_rep.name AS rep_state_name, cn_rep.name AS rep_country_name,
                              att_rep.file_path AS rep_logo_path
                       FROM public.industry fs
                       LEFT JOIN public.city_master c ON c.id = fs.city_id
                       LEFT JOIN public.state_master s ON s.id = fs.state_id
                       LEFT JOIN public.attachments att_rep ON att_rep.id = fs.reporting_logo_id
                       LEFT JOIN public.city_master cm_rep ON cm_rep.id = fs.reporting_city_id
                       LEFT JOIN public.state_master sm_rep ON sm_rep.id = fs.reporting_state_id
                       LEFT JOIN public.country_master cn_rep ON cn_rep.id = fs.reporting_country_id
                       WHERE fs.id = $1 LIMIT 1;""",
                    params=[int(effective_station_id)]
                )
                if fs_res.get("status") and fs_res.get("data"):
                    f_rows = fs_res["data"] if isinstance(fs_res["data"], list) else [fs_res["data"]]
                    if f_rows and isinstance(f_rows[0], dict):
                        fr = f_rows[0]
                        inv_data["industry_name"] = fr.get("name")
                        if fr.get("override_reporting") is True:
                            inv_data["reporting_company_name"] = fr.get("reporting_company_name") or fr.get("name")
                            inv_data["reporting_phone"] = fr.get("reporting_phone") or ""
                            inv_data["reporting_email"] = fr.get("reporting_email") or ""
                            inv_data["reporting_gst_number"] = fr.get("reporting_gst_number") or ""
                            inv_data["reporting_vat_number"] = fr.get("reporting_vat_number") or ""
                            inv_data["reporting_cin_number"] = fr.get("reporting_cin_number") or ""
                            inv_data["reporting_theme_color"] = fr.get("reporting_theme_color") or fr.get("theme_color") or "#063bea"
                            inv_data["reporting_street"] = fr.get("reporting_street") or ""
                            inv_data["reporting_city_name"] = fr.get("rep_city_name") or ""
                            inv_data["reporting_state_name"] = fr.get("rep_state_name") or ""
                            inv_data["reporting_country_name"] = fr.get("rep_country_name") or ""
                            inv_data["reporting_pincode"] = fr.get("reporting_pincode") or ""
                            inv_data["reporting_logo_url"] = fr.get("rep_logo_path")
                        else:
                            # Owner level details from active subscription
                            inv_data["reporting_company_name"] = fr.get("name")
                            inv_data["reporting_street"] = fr.get("street")
                            inv_data["reporting_city_name"] = fr.get("city_name")
                            inv_data["reporting_state_name"] = fr.get("state_name")
                            inv_data["reporting_theme_color"] = fr.get("theme_color") or "#063bea"
                            inv_data["industry_mobile"] = fr.get("mobile")
                            inv_data["industry_email"] = fr.get("email")
            except Exception as e:
                error_logger.warning("Error fetching station details for partner ledger: %s", str(e))

        clean_start = str(start_date).strip() if start_date else None
        clean_end = str(end_date).strip() if end_date else None

        # Resolve auth user ID for permission check
        effective_auth_user_id = auth_user_id or 0
        if not effective_auth_user_id and effective_station_id:
            try:
                u_row = await DatabaseHandler.execute_query(
                    """SELECT mu.id FROM public.mobile_users mu
                       LEFT JOIN public.mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id
                       WHERE (mu.industry_id = $1 OR rel.industry_id = $1)
                         AND COALESCE(mu.is_active, TRUE) = TRUE
                       LIMIT 1;""",
                    params=[int(effective_station_id)]
                )
                if u_row.get("status") and u_row.get("data"):
                    u_list = u_row["data"] if isinstance(u_row["data"], list) else [u_row["data"]]
                    if u_list and isinstance(u_list[0], dict):
                        effective_auth_user_id = u_list[0].get("id") or 0
            except Exception as e:
                error_logger.warning("Error resolving fallback auth user: %s", str(e))
        if not effective_auth_user_id:
            effective_auth_user_id = 1

        params_dict = {
            "industry_ids": [int(effective_station_id)] if effective_station_id else [],
            "user_id": int(effective_auth_user_id),
            "partner_ids": [int(effective_partner_id)] if effective_partner_id else [],
            "include_draft": True,
        }
        if clean_start and clean_end:
            params_dict["start_date"] = clean_start
            params_dict["end_date"] = clean_end

        partner_entry = {}
        try:
            res = await DatabaseHandler.execute_query(
                "CALL public.get_partner_ledger($1)",
                params=[json.dumps(params_dict)],
            )
            if res.get("status") and res.get("data"):
                raw_data = res.get("data")
                partner_list = []
                if isinstance(raw_data, dict):
                    if isinstance(raw_data.get("data"), list):
                        partner_list = raw_data["data"]
                    elif raw_data.get("partner_id") or raw_data.get("transactions") or raw_data.get("lines"):
                        partner_entry = raw_data
                elif isinstance(raw_data, list):
                    partner_list = raw_data

                if partner_list and not partner_entry:
                    target_pid = int(effective_partner_id) if effective_partner_id else 0
                    partner_entry = next(
                        (
                            p for p in partner_list
                            if int(p.get("partner_id") or p.get("id") or p.get("mobile_user_id") or 0) == target_pid
                        ),
                        None
                    )
                    if not partner_entry and partner_list:
                        partner_entry = partner_list[0]
        except Exception as e:
            error_logger.warning("get_partner_ledger SP failed: %s", str(e))

        transactions = (
            partner_entry.get("transactions")
            or partner_entry.get("lines")
            or partner_entry.get("journal_items")
            or partner_entry.get("items")
            or partner_entry.get("records")
            or []
        )
        initial_bal = float(
            partner_entry.get("initial_balance")
            if partner_entry.get("initial_balance") is not None
            else (partner_entry.get("opening_balance") or 0.0)
        )
        subtotal = partner_entry.get("subtotal") or {}
        tot_debit = float(
            subtotal.get("total_debit")
            if subtotal.get("total_debit") is not None
            else (
                partner_entry.get("total_debit")
                if partner_entry.get("total_debit") is not None
                else sum(float(t.get("debit") or 0.0) for t in transactions)
            )
        )
        tot_credit = float(
            subtotal.get("total_credit")
            if subtotal.get("total_credit") is not None
            else (
                partner_entry.get("total_credit")
                if partner_entry.get("total_credit") is not None
                else sum(float(t.get("credit") or 0.0) for t in transactions)
            )
        )
        closing_bal = float(
            subtotal.get("closing_balance")
            if subtotal.get("closing_balance") is not None
            else (
                partner_entry.get("closing_balance")
                if partner_entry.get("closing_balance") is not None
                else (initial_bal + tot_debit - tot_credit)
            )
        )

        # Direct SQL fallback: If SP yielded 0 transactions, query account_move and account_move_line directly
        if not transactions and effective_partner_id:
            try:
                error_logger.info(
                    "Executing direct database fallback for partner ledger: partner_id=%s",
                    effective_partner_id
                )
                direct_sql = """
                    SELECT
                        m.id AS move_id,
                        TO_CHAR(m.move_date, 'YYYY-MM-DD') AS date,
                        COALESCE(NULLIF(TRIM(m.name), ''), NULLIF(TRIM(m.ref), ''), CONCAT('MOVE-#', m.id)) AS reference,
                        COALESCE(amt.name, 'Customer Invoice') AS journal,
                        COALESCE(amt.name, 'Invoice') AS move_type,
                        ROUND(COALESCE(
                            CASE
                                WHEN LOWER(TRIM(COALESCE(amt.name, ''))) IN ('invoice', 'customer invoice') THEN
                                    COALESCE(NULLIF(SUM(CASE WHEN aml.line_type = 'receivable' THEN aml.debit ELSE 0 END), 0), SUM(aml.subtotal + COALESCE(aml.tax_amount, 0)), SUM(aml.debit))
                                WHEN LOWER(TRIM(COALESCE(amt.name, ''))) IN ('bill', 'vendor bill') THEN
                                    0.00
                                ELSE
                                    SUM(aml.debit)
                            END, 0.00
                        )::numeric, 2) AS debit,
                        ROUND(COALESCE(
                            CASE
                                WHEN LOWER(TRIM(COALESCE(amt.name, ''))) IN ('bill', 'vendor bill') THEN
                                    COALESCE(NULLIF(SUM(CASE WHEN aml.line_type = 'payable' THEN aml.credit ELSE 0 END), 0), SUM(aml.subtotal + COALESCE(aml.tax_amount, 0)), SUM(aml.credit))
                                WHEN LOWER(TRIM(COALESCE(amt.name, ''))) IN ('invoice', 'customer invoice') THEN
                                    0.00
                                ELSE
                                    SUM(aml.credit)
                        END, 0.00
                        )::numeric, 2) AS credit
                    FROM public.account_move m
                    LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
                    LEFT JOIN public.account_move_state ams ON ams.id = m.state_id
                    JOIN public.account_move_line aml ON aml.move_id = m.id
                    WHERE (m.mobile_user_id = $1 OR aml.mobile_user_id = $1)
                      AND (
                          ams.code IS NULL
                          OR LOWER(TRIM(COALESCE(ams.name, ams.code, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
                      )
                    GROUP BY m.id, m.move_date, m.name, m.ref, amt.name
                    ORDER BY m.move_date ASC, m.id ASC;
                """
                raw_rows = await DatabaseHandler.execute_query(
                    direct_sql,
                    params=[int(effective_partner_id)],
                    result="all"
                )
                if raw_rows.get("status") and raw_rows.get("data"):
                    all_lines = raw_rows["data"] if isinstance(raw_rows["data"], list) else [raw_rows["data"]]

                    running_bal = 0.0
                    period_txns = []
                    tot_deb = 0.0
                    tot_cred = 0.0

                    for line in all_lines:
                        l_date = str(line.get("date") or "")
                        d_val = float(line.get("debit") or 0.0)
                        c_val = float(line.get("credit") or 0.0)

                        if clean_start and l_date < clean_start:
                            running_bal += (d_val - c_val)
                        elif not clean_end or l_date <= clean_end:
                            running_bal += (d_val - c_val)
                            tot_deb += d_val
                            tot_cred += c_val
                            period_txns.append({
                                "move_id": line.get("move_id"),
                                "date": l_date,
                                "reference": line.get("reference"),
                                "journal": line.get("journal"),
                                "debit": d_val,
                                "credit": c_val,
                                "balance": round(running_bal, 2),
                            })

                    initial_bal = round(running_bal - tot_deb + tot_cred, 2)
                    transactions = period_txns
                    tot_debit = round(tot_deb, 2)
                    tot_credit = round(tot_cred, 2)
                    closing_bal = round(running_bal, 2)
            except Exception as ex:
                error_logger.error("Direct fallback query failed for partner ledger: %s", str(ex))

        return {
            "invoice_data": inv_data,
            "partner_name": (
                partner_entry.get("partner_name")
                or partner_meta.get("name")
                or inv_data.get("mobile_user_name")
                or ("Vendor" if is_vendor else "Customer")
            ),
            "partner_id": effective_partner_id,
            "partner_type": "vendor" if is_vendor else "customer",
            "initial_balance": initial_bal,
            "total_debit": tot_debit,
            "total_credit": tot_credit,
            "closing_balance": closing_bal,
            "transactions": transactions,
            "start_date": clean_start,
            "end_date": clean_end,
        }

    @classmethod
    def render_move_html(cls, data: dict, apply_reporting_colors: bool = False) -> str:
        """
        Renders clean A4 HTML invoice or bill matching the high-fidelity vector layout.
        Reusable for both Customer Invoices and Vendor Bills.
        """
        station_name = data.get("industry_name") or "Nexora ERP"
        company_name = str(data.get("reporting_company_name") or station_name).strip()
        theme_color = str(data.get("reporting_theme_color") or "#063bea").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", theme_color):
            theme_color = "#063bea"
        label_color = "#0f172a"
        value_color = "#212529"
        table_header_color = "#ffffff"
        if apply_reporting_colors:
            configured_label_color = str(data.get("reporting_label_color") or "").strip()
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_label_color):
                label_color = configured_label_color
            configured_value_color = str(data.get("reporting_value_color") or "").strip()
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_value_color):
                value_color = configured_value_color
            configured_table_header_color = str(data.get("reporting_table_header_color") or "").strip()
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_table_header_color):
                table_header_color = configured_table_header_color

        def hex_to_rgba(hex_str: str, alpha: float = 0.08) -> str:
            clean = hex_str.lstrip("#").strip()
            if len(clean) == 6:
                r = int(clean[0:2], 16)
                g = int(clean[2:4], 16)
                b = int(clean[4:6], 16)
                return f"rgba({r}, {g}, {b}, {alpha})"
            return f"rgba(9, 78, 144, {alpha})"

        def get_contrast_text_color(hex_str: str) -> str:
            clean = hex_str.lstrip("#").strip()
            if len(clean) == 6:
                r = int(clean[0:2], 16)
                g = int(clean[2:4], 16)
                b = int(clean[4:6], 16)
                luminance = (0.299 * r + 0.587 * g + 0.114 * b)
                return "#ffffff" if luminance < 160 else "#0f172a"
            return "#ffffff"

        theme_text_color = get_contrast_text_color(theme_color)
        table_heading_color = table_header_color if apply_reporting_colors else theme_text_color
        totals_label_color = label_color if apply_reporting_colors else "#334155"
        totals_value_color = value_color if apply_reporting_colors else "#0f172a"
        grand_label_color = table_header_color if apply_reporting_colors else theme_text_color
        meta_label_color = label_color if apply_reporting_colors else "#0f172a"
        meta_value_color = value_color if apply_reporting_colors else "#334155"
        line_value_color = value_color if apply_reporting_colors else "#0f172a"
        line_muted_value_color = value_color if apply_reporting_colors else "#475569"
        grand_value_color = table_header_color if apply_reporting_colors else theme_text_color
        th_border_color = "rgba(255, 255, 255, 0.25)" if theme_text_color == "#ffffff" else "rgba(0, 0, 0, 0.15)"
        header_bg_color = hex_to_rgba(theme_color, 0.08)
        logo_url = data.get("reporting_logo_url") or None

        company_street = str(data.get("reporting_street") or "").strip()
        company_city_parts = [
            str(data.get("reporting_city_name") or "").strip(),
            str(data.get("reporting_state_name") or "").strip(),
            str(data.get("reporting_pincode") or "").strip(),
        ]
        company_city_state = ", ".join(p for p in company_city_parts if p)
        company_country = str(data.get("reporting_country_name") or "").strip()

        company_address_lines = [
            company_street,
            company_city_state,
            company_country,
        ]
        company_address_lines = [line for line in company_address_lines if line]

        gst_val = str(data.get("reporting_gst_number") or data.get("gst_number") or "").strip()
        vat_val = str(data.get("reporting_vat_number") or data.get("vat_number") or "").strip()
        cin_val = str(data.get("reporting_cin_number") or data.get("cin_number") or "").strip()
        tax_lines = []
        if gst_val:
            tax_lines.append(f"GSTIN: {gst_val}")
        if vat_val:
            tax_lines.append(f"VAT: {vat_val}")
        if cin_val:
            tax_lines.append(f"CIN: {cin_val}")
        tax_lines_html = "".join(
            f'<div class="company-tax-line"><span class="company-tax-label">{line.split(":", 1)[0]}:</span> '
            f'<span class="company-tax-value">{line.split(":", 1)[1].strip()}</span></div>'
            for line in tax_lines
        )

        move_type = str(data.get("type") or "Invoice").strip().title()
        if move_type not in ("Invoice", "Bill"):
            move_type = "Invoice"
        doc_prefix = "INV" if move_type == "Invoice" else "BILL"
        invoice_number = data.get("name") or f"{doc_prefix}-{data.get('id', '')}"
        invoice_date = str(data.get("move_date") or "")
        due_date = str(data.get("due_date") or "-")
        payment_term_name = str(data.get("payment_term_name") or "").strip()
        payment_term_html = (
            '<div class="invoice-payment-term">'
            f'<span class="payment-term-label">Payment terms:</span> '
            f'<span class="payment-term-value">{html_escape(payment_term_name, quote=True)}</span>'
            '</div>'
            if payment_term_name else ""
        )
        summary_row_class = "odoo-summary-row has-payment-term" if payment_term_name else "odoo-summary-row"

        title_text = f"{move_type} {invoice_number}"
        approx_title_width = _estimate_document_title_width(title_text)
        text_start_x = round(800 - 57 - approx_title_width)
        curve_end_x = text_start_x - 24
        curve_start_x = curve_end_x - 48
        inflection_x = round((curve_start_x + curve_end_x) / 2)
        header_path_d = f"M 0 0 L 800 0 L 800 102 L {curve_end_x} 102 C {inflection_x} 102 {inflection_x} 154 {curve_start_x} 154 L 0 154 Z"

        customer_name = str(data.get("mobile_user_name") or ("Vendor" if move_type == "Bill" else "Walk-in Customer")).strip()
        cust_street = str(data.get("customer_street") or "").strip()
        cust_city_parts = [
            str(data.get("customer_city_name") or "").strip(),
            str(data.get("customer_state_name") or "").strip(),
        ]
        cust_city_state = ", ".join(p for p in cust_city_parts if p)
        cust_country = str(data.get("customer_country_name") or "").strip()

        customer_lines = [
            customer_name,
            cust_street,
            cust_city_state,
            cust_country,
        ]
        customer_lines = [line for line in customer_lines if line]

        date_label = "Invoice Date" if move_type == "Invoice" else "Bill Date"
        watermark_logo_url = data.get("reporting_watermark_logo_url")
        watermark_html = (
            f'<img class="document-watermark" src="{html_escape(str(watermark_logo_url), quote=True)}" alt="" />'
            if watermark_logo_url else ""
        )

        lines = data.get("lines") or []
        lines_rows = []
        for line in lines:
            prod_name = line.get("product_name") or "Product / Fuel"
            qty = f"{float(line.get('quantity') or 0):,.2f}"
            price = f"{float(line.get('price') or 0):,.2f}"
            subtotal = f"{float(line.get('subtotal') or line.get('amount_total') or 0):,.2f}"

            tax_items = line.get("taxes") or []
            tax_names_list = []
            if isinstance(tax_items, list) and tax_items:
                for t in tax_items:
                    t_name = str(t.get("name") or "").strip()
                    if t_name:
                        t_name = re.sub(r"^([a-zA-Z]+)", lambda m: m.group(1).upper(), t_name)
                        pct = t.get("percentage")
                        if pct is not None and "%" not in t_name:
                            t_name = f"{t_name} {pct}%"
                        tax_names_list.append(t_name)
            elif line.get("tax_name"):
                tax_names_list.append(str(line.get("tax_name")))
            tax_names = ", ".join(tax_names_list) if tax_names_list else "-"

            lines_rows.append(f"""
              <tr style="border-bottom: 1px solid #e2e8f0;">
                <td style="padding: 9px 12px; vertical-align: top; color: {line_value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{prod_name}</td>
                <td style="padding: 9px 12px; vertical-align: top; text-align: right; color: {line_value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{qty}</td>
                <td style="padding: 9px 12px; vertical-align: top; text-align: right; color: {line_value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{price}</td>
                <td style="padding: 9px 12px; vertical-align: top; text-align: right; color: {line_muted_value_color}; font-size: 12px; white-space: nowrap; border-right: 1px solid #e2e8f0;">{tax_names}</td>
                <td style="padding: 9px 12px; vertical-align: top; text-align: right; color: {line_value_color}; font-size: 12px; font-weight: 600;">₹ {subtotal}</td>
              </tr>
            """)
        lines_html = "".join(lines_rows)

        amount_untaxed = f"{float(data.get('amount_untaxed') or 0):,.2f}"
        amount_tax = f"{float(data.get('amount_tax') or 0):,.2f}"
        amount_total = f"{float(data.get('amount_total') or 0):,.2f}"

        tax_breakdown = data.get("tax_breakdown") or []
        if isinstance(tax_breakdown, list) and tax_breakdown:
            tax_rows = []
            for tb in tax_breakdown:
                t_name = str(tb.get("name") or "Tax").strip()
                t_name = re.sub(r"^([a-zA-Z]+)", lambda m: m.group(1).upper(), t_name)
                pct = tb.get("percentage")
                if pct is not None and "%" not in t_name:
                    t_name = f"{t_name} {pct}%"
                amt = f"{float(tb.get('amount') or 0):,.2f}"
                tax_rows.append(f"""
                  <tr>
                    <td class="total-label">{t_name}</td>
                    <td class="total-value">₹ {amt}</td>
                  </tr>
                """)
            tax_breakdown_html = "".join(tax_rows)
        else:
            tax_breakdown_html = f"""
              <tr>
                <td class="total-label">Taxes</td>
                <td class="total-value">₹ {amount_tax}</td>
              </tr>
            """

        company_phone = str(data.get("reporting_phone") or data.get("industry_mobile") or data.get("mobile_number") or "").strip()
        company_email = str(data.get("reporting_email") or data.get("industry_email") or data.get("email") or "").strip()
        contact_parts = [company_phone, company_email]
        footer_contact_text = " | ".join(p for p in contact_parts if p)

        html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title></title>
  <style>
    * {{ box-sizing: border-box; margin: 0; padding: 0; }}
    @page {{
      size: A4 portrait;
      margin-top: 18mm;
      margin-bottom: 18mm;
      margin-left: 0;
      margin-right: 0;
    }}
    @page :first {{
      margin-top: 0;
      margin-bottom: 18mm;
    }}
    html, body {{
      width: 100%;
      height: 100%;
      margin: 0;
      padding: 0;
      background: #ffffff;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
      color: {value_color};
      font-size: 13px;
      line-height: 1.45;
    }}
    body > :not(.odoo-invoice-document) {{
      display: none !important;
    }}
    .odoo-invoice-document {{
      width: 100%;
      max-width: 210mm;
      min-height: 297mm;
      margin: 0 auto;
      padding: 0;
      background: #ffffff;
      position: relative;
      box-sizing: border-box;
    }}
    .document-watermark {{
      position: absolute;
      top: 148mm;
      left: 50%;
      width: 190px;
      max-width: 42%;
      max-height: 30%;
      object-fit: contain;
      opacity: 0.08;
      transform: translate(-50%, -50%);
      z-index: 20;
      pointer-events: none;
    }}
    @media print {{
      .document-watermark {{ position: fixed; top: 50%; }}
    }}
    .header-container {{
      position: relative;
      width: 100%;
      height: 148px;
      overflow: hidden;
    }}
    .header-bg-svg {{
      position: absolute;
      top: 0;
      left: 0;
      width: 100%;
      height: 148px;
      z-index: 1;
      display: block;
    }}
    .header-content {{
      position: relative;
      z-index: 2;
      padding: 0 15mm;
      height: 100%;
      box-sizing: border-box;
    }}
    .header-top-row {{
      display: flex;
      justify-content: space-between;
      align-items: flex-start;
      gap: 20px;
      height: 100%;
    }}
    .company-logo-box {{
      max-width: 45%;
      height: 100%;
      display: flex;
      align-items: center;
    }}
    .company-logo {{
      max-height: 84px;
      max-width: 200px;
      object-fit: contain;
      display: block;
    }}
    .company-details-right {{
      text-align: right;
      max-width: 52%;
      padding-top: 8px;
    }}
    .company-name {{
      font-size: 13px;
      font-weight: 600;
      color: {value_color};
      line-height: 1.25;
      margin-bottom: 2px;
    }}
    .company-address-line {{
      font-size: 10px;
      color: {value_color};
      line-height: 1.2;
    }}
    .company-tax-line {{
      font-size: 9.5px;
      color: {value_color};
      line-height: 1.2;
    }}
    .company-tax-label {{ color: {label_color}; }}
    .company-tax-value {{ color: {value_color}; }}
    .company-tax-label {{ color: {label_color}; }}
    .invoice-title-value {{ color: {theme_color}; }}
    .header-invoice-title {{
      position: absolute;
      right: 15mm;
      bottom: 8px;
      text-align: right;
      font-size: 24px;
      font-weight: 400;
      color: {theme_color};
      letter-spacing: -0.2px;
      line-height: 1.15;
      white-space: nowrap;
    }}
    .invoice-body {{
      padding: 26px 15mm 28mm 15mm;
    }}
    .customer-info-left {{
      max-width: 45%;
      margin-bottom: 26px;
    }}
    .customer-name {{
      font-size: 15px;
      font-weight: 600;
      color: {line_value_color};
      line-height: 1.4;
      margin-bottom: 2px;
    }}
    .customer-address-line {{
      font-size: 12px;
      color: {line_muted_value_color};
      line-height: 1.4;
    }}
    .invoice-meta-row {{
      display: flex;
      background: {header_bg_color};
      border: 1px solid #e2e8f0;
      border-radius: 6px;
      padding: 10px 16px;
      margin-bottom: 22px;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .meta-item-date {{
      width: 50%;
    }}
    .meta-item-due {{
      width: 50%;
    }}
    .meta-item-label {{
      font-size: 12px;
      font-weight: 600;
      color: {meta_label_color};
      margin-bottom: 3px;
    }}
    .meta-item-value {{
      font-size: 12px;
      font-weight: 400;
      color: {meta_value_color};
    }}
    .odoo-table {{
      width: 100%;
      border-collapse: separate;
      border-spacing: 0;
      border: none;
      border-bottom: 1px solid #cbd5e1;
      border-radius: 8px 8px 0 8px;
      margin-top: 10px;
      margin-bottom: 0px;
      page-break-inside: auto;
      break-inside: auto;
    }}
    .odoo-table thead {{
      display: table-header-group !important;
      background-color: {theme_color} !important;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-table thead tr {{
      background-color: {theme_color} !important;
    }}
    .odoo-table th {{
      background-color: {theme_color} !important;
      color: {table_heading_color} !important;
      font-size: 12px;
      font-weight: 600;
      padding: 9px 12px;
      border: none;
      border-right: 1px solid {th_border_color};
    }}
    .odoo-table th:first-child {{
      border-top-left-radius: 8px !important;
      border-left: 1px solid #cbd5e1;
    }}
    .odoo-table th:last-child {{
      border-top-right-radius: 8px !important;
      border-right: 1px solid #cbd5e1;
    }}
    .odoo-table tbody tr {{
      border-bottom: 1px solid #e2e8f0;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-table tbody tr:nth-child(odd) {{
      background-color: #ffffff;
    }}
    .odoo-table tbody tr:nth-child(even) {{
      background-color: #f8fafc;
    }}
    .odoo-table tbody td {{
      padding: 9px 12px;
      font-size: 12px;
      color: #0f172a;
      border-right: 1px solid #e2e8f0;
      border-bottom: 1px solid #e2e8f0;
      vertical-align: top;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-table tbody td:first-child {{
      border-left: 1px solid #cbd5e1;
    }}
    .odoo-table tbody td:last-child {{
      border-right: 1px solid #cbd5e1;
    }}
    .odoo-table tbody tr:last-child td {{
      border-bottom: 1px solid #cbd5e1 !important;
    }}
    .odoo-table tbody tr:last-child td:first-child {{
      border-bottom-left-radius: 8px !important;
    }}
    .odoo-summary-row {{
      display: flex;
      justify-content: flex-end;
      align-items: flex-start;
      width: 100%;
      margin-top: -1px;
      margin-bottom: 25mm;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-summary-row.has-payment-term {{ justify-content: space-between; }}
    .invoice-payment-term {{ flex: 1; min-width: 0; margin-right: 12px; padding-top: 7px; font-size: 12px; line-height: 1.4; overflow-wrap: anywhere; }}
    .payment-term-label {{ color: {label_color}; font-weight: 600; }}
    .payment-term-value {{ color: {value_color}; font-weight: 400; font-size: 12px; }}
    .odoo-totals-wrapper {{
      width: 42%;
      min-width: 290px;
      max-width: 340px;
      border: 1px solid #cbd5e1;
      border-top: none;
      border-radius: 0 0 8px 8px;
      overflow: hidden;
      background: #ffffff;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table {{
      width: 100%;
      border-collapse: separate;
      border-spacing: 0;
      border: none;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table td {{
      padding: 7px 14px;
      font-size: 12px;
      border-bottom: 1px solid #e2e8f0;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table td.total-label {{
      font-weight: 600;
      color: {totals_label_color};
      border-right: 1px solid #e2e8f0;
      text-align: left;
    }}
    .odoo-totals-table td.total-value {{
      font-weight: 600;
      color: {totals_value_color};
      text-align: right;
      white-space: nowrap;
    }}
    .odoo-totals-table tr.total-grand-row td {{
      background-color: {theme_color} !important;
      color: {grand_value_color} !important;
      padding: 9px 14px;
      font-size: 12px;
      font-weight: 600;
      border-bottom: none;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table tr.total-grand-row td.total-label-grand {{
      color: {grand_label_color} !important;
      border-right: 1px solid {th_border_color} !important;
      text-align: left;
      border-bottom-left-radius: 8px !important;
    }}
    .odoo-totals-table tr.total-grand-row td.total-value-grand {{
      color: {grand_value_color} !important;
      text-align: right;
      white-space: nowrap;
      border-bottom-right-radius: 8px !important;
    }}
    .odoo-page-footer {{
      position: absolute;
      bottom: 7mm;
      left: 15mm;
      right: 15mm;
      box-sizing: border-box;
    }}
    .odoo-footer-line {{
      width: 100%;
      height: 1px;
      border-top: 1px solid #cbd5e1;
      margin-bottom: 6px;
    }}
    .odoo-footer-content {{
      display: flex;
      justify-content: space-between;
      align-items: center;
      font-size: 10.5px;
      color: {value_color};
      line-height: 1.3;
    }}
    .odoo-footer-left {{
      flex: 1;
    }}
    .odoo-footer-center {{
      flex: 2;
      text-align: center;
      white-space: nowrap;
    }}
    .odoo-footer-right {{
      flex: 1;
      text-align: right;
      white-space: nowrap;
      font-size: 10.5px;
      color: {value_color};
    }}
    @media print {{
      @page {{
        size: A4 portrait !important;
        margin-top: 18mm !important;
        margin-bottom: 8mm !important;
        margin-left: 0 !important;
        margin-right: 0 !important;
      }}
      @page :first {{
        margin-top: 0 !important;
        margin-bottom: 8mm !important;
      }}
      html, body {{
        width: 100% !important;
        height: 100% !important;
        margin: 0 !important;
        padding: 0 !important;
        background: #ffffff !important;
      }}
      .odoo-invoice-document {{
        padding: 0 !important;
        max-width: 100% !important;
        min-height: auto !important;
        margin: 0 !important;
        position: relative !important;
      }}
      .header-container {{
        height: 148px !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .header-content {{
        padding: 0 15mm !important;
        height: 100% !important;
        position: relative !important;
      }}
      .header-top-row {{
        height: 100% !important;
      }}
      .company-logo-box {{
        height: 100% !important;
        display: flex !important;
        align-items: center !important;
      }}
      .company-details-right {{
        padding-top: 10px !important;
      }}
      .header-invoice-title {{
        position: absolute !important;
        right: 15mm !important;
        bottom: 8px !important;
        white-space: nowrap !important;
      }}
      .invoice-body {{
        padding: 26px 15mm 20mm 15mm !important;
      }}
      .odoo-table {{
        border-collapse: separate !important;
        border-spacing: 0 !important;
        border: none !important;
        border-radius: 8px 8px 0 8px !important;
        margin-bottom: 0 !important;
        page-break-inside: auto !important;
        break-inside: auto !important;
      }}
      .odoo-table thead {{
        display: table-header-group !important;
        background-color: {theme_color} !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-table thead tr {{
        background-color: {theme_color} !important;
      }}
      .odoo-table th {{
        background-color: {theme_color} !important;
        color: {table_heading_color} !important;
        border-right: 1px solid {th_border_color} !important;
      }}
      .odoo-table th:first-child {{
        border-top-left-radius: 8px !important;
        border-left: 1px solid #cbd5e1 !important;
      }}
      .odoo-table th:last-child {{
        border-top-right-radius: 8px !important;
        border-right: 1px solid #cbd5e1 !important;
      }}
      .odoo-table tbody tr, .odoo-table tr {{
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-table tbody td, .odoo-table td {{
        border-right: 1px solid #e2e8f0 !important;
        border-bottom: 1px solid #e2e8f0 !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-table tbody td:first-child, .odoo-table td:first-child {{
        border-left: 1px solid #cbd5e1 !important;
      }}
      .odoo-table tbody td:last-child, .odoo-table td:last-child {{
        border-right: 1px solid #cbd5e1 !important;
      }}
      .odoo-table tbody tr:last-child td:first-child {{
        border-bottom-left-radius: 8px !important;
      }}
      .odoo-summary-row {{
        display: flex !important;
        justify-content: flex-end !important;
        align-items: flex-start !important;
        width: 100% !important;
        margin-top: -1px !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-summary-row.has-payment-term {{ justify-content: space-between !important; }}
      .odoo-totals-wrapper {{
        width: 42% !important;
        min-width: 290px !important;
        max-width: 340px !important;
        border: 1px solid #cbd5e1 !important;
        border-top: none !important;
        border-radius: 0 0 8px 8px !important;
        overflow: hidden !important;
        background: #ffffff !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-table {{
        width: 100% !important;
        border-collapse: separate !important;
        border-spacing: 0 !important;
        border: none !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-table td {{
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-table tr.total-grand-row td {{
        background-color: {theme_color} !important;
        color: {theme_text_color} !important;
      }}
      .odoo-totals-table tr.total-grand-row td.total-label-grand {{
        color: {grand_label_color} !important;
        border-bottom-left-radius: 8px !important;
      }}
      .odoo-totals-table tr.total-grand-row td.total-value-grand {{
        border-bottom-right-radius: 8px !important;
      }}
      .odoo-page-footer {{
        position: fixed !important;
        bottom: 0mm !important;
        left: 15mm !important;
        right: 15mm !important;
        width: calc(100% - 30mm) !important;
        box-sizing: border-box !important;
      }}
      .odoo-footer-line {{
        width: 100% !important;
        height: 1px !important;
        border-top: 1px solid #cbd5e1 !important;
        margin: 0 0 6px 0 !important;
      }}
      .odoo-footer-content {{
        display: flex !important;
        justify-content: space-between !important;
        align-items: center !important;
        font-size: 10.5px !important;
        color: #64748b !important;
      }}
      .odoo-footer-left {{
        flex: 1 !important;
      }}
      .odoo-footer-center {{
        flex: 2 !important;
        text-align: center !important;
      }}
      .odoo-footer-right {{
        flex: 1 !important;
        text-align: right !important;
      }}
      body > :not(.odoo-invoice-document) {{
        display: none !important;
      }}
      * {{
        -webkit-print-color-adjust: exact !important;
        print-color-adjust: exact !important;
      }}
    }}
  </style>
</head>
<body>
  <div class="odoo-invoice-document">
    {watermark_html}
    <div class="header-container">
      <svg class="header-bg-svg" viewBox="0 0 800 154" preserveAspectRatio="none" xmlns="http://www.w3.org/2000/svg">
        <path d="{header_path_d}" fill="{header_bg_color}" />
      </svg>
      <div class="header-content">
        <div class="header-top-row">
          <div class="company-logo-box">
            {f'<img src="{logo_url}" class="company-logo" height="84" style="max-height: 84px; max-width: 170px; height: auto; object-fit: contain;" alt="{company_name}" />' if logo_url else ''}
          </div>
          <div class="company-details-right">
            <div class="company-name">{company_name}</div>
            {''.join(f'<div class="company-address-line">{l}</div>' for l in company_address_lines)}
            {tax_lines_html}
          </div>
        </div>
        <div class="header-invoice-title">
          <span class="invoice-title-label">{move_type}</span> <span class="invoice-title-value">{invoice_number}</span>
        </div>
      </div>
    </div>

    <div class="invoice-body">
      <div class="customer-info-left">
        {''.join(f'<div class="{"customer-name" if idx == 0 else "customer-address-line"}">{l}</div>' for idx, l in enumerate(customer_lines))}
      </div>

      <div class="invoice-meta-row">
        <div class="meta-item-date">
          <div class="meta-item-label">{date_label}</div>
          <div class="meta-item-value">{invoice_date}</div>
        </div>
        <div class="meta-item-due">
          <div class="meta-item-label">Due Date</div>
          <div class="meta-item-value">{due_date}</div>
        </div>
      </div>

      <table class="odoo-table">
        <thead>
          <tr>
            <th style="text-align: left;">Description</th>
            <th style="text-align: right; width: 75px;">Quantity</th>
            <th style="text-align: right; width: 90px;">Unit Price</th>
            <th style="text-align: right; width: 140px;">Taxes</th>
            <th style="text-align: right; width: 110px;">Amount</th>
          </tr>
        </thead>
        <tbody>
          {lines_html}
        </tbody>
      </table>

      <div class="{summary_row_class}">
        {payment_term_html}
        <div class="odoo-totals-wrapper">
          <table class="odoo-totals-table">
            <tbody>
              <tr>
                <td class="total-label">Untaxed Amount</td>
                <td class="total-value">₹ {amount_untaxed}</td>
              </tr>
              {tax_breakdown_html}
              <tr class="total-grand-row">
                <td class="total-label-grand">Total</td>
                <td class="total-value-grand">₹ {amount_total}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>

    <div class="odoo-page-footer">
      <div class="odoo-footer-line"></div>
      <div class="odoo-footer-content">
        <div class="odoo-footer-left"></div>
        <div class="odoo-footer-center">{footer_contact_text}</div>
        <div class="odoo-footer-right"></div>
      </div>
    </div>
  </div>
</body>
</html>"""
        return html

    @classmethod
    def render_direct_journal_entry_html(cls, data: dict, apply_reporting_colors: bool = False) -> str:
        """Render a balanced journal entry in the shared Partner Ledger document style."""
        def val(value) -> str:
            return html_escape(str(value if value is not None and str(value).strip() else "-"), quote=True)

        def number(value) -> float:
            try:
                return float(value or 0)
            except (TypeError, ValueError):
                return 0.0

        def amount(value) -> str:
            return f"₹ {number(value):,.2f}"

        company_name = val(data.get("reporting_company_name") or data.get("industry_name") or "Nexora ERP")
        logo_url = data.get("reporting_logo_url")
        watermark_logo_url = data.get("reporting_watermark_logo_url")
        theme_color = "#f17604"
        label_color = "#0f172a"
        value_color = "#334155"
        header_bg_color = "rgba(241, 118, 4, 0.08)"
        table_header_text_color = "#ffffff"
        table_header_color = "#ffffff"
        if apply_reporting_colors:
            configured_theme_color = str(data.get("reporting_theme_color") or "#063bea").strip()
            configured_label_color = str(data.get("reporting_label_color") or "").strip()
            configured_value_color = str(data.get("reporting_value_color") or "").strip()
            configured_table_header_color = str(data.get("reporting_table_header_color") or "").strip()
            if not re.match(r"^#[0-9A-Fa-f]{6}$", configured_theme_color):
                configured_theme_color = "#063bea"
            theme_color = configured_theme_color
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_label_color):
                label_color = configured_label_color
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_value_color):
                value_color = configured_value_color
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_table_header_color):
                table_header_color = configured_table_header_color
            theme_rgb = tuple(int(theme_color[index:index + 2], 16) for index in (1, 3, 5))
            header_bg_color = f"rgba({theme_rgb[0]}, {theme_rgb[1]}, {theme_rgb[2]}, 0.08)"
            table_header_text_color = table_header_color
        company_value_color = value_color if apply_reporting_colors else "#0f172a"
        company_address_color = value_color if apply_reporting_colors else "#475569"
        company_tax_color = value_color if apply_reporting_colors else "#64748b"
        journal_label_color = label_color if apply_reporting_colors else "#64748b"
        journal_title_color = label_color if apply_reporting_colors else "#0f172a"
        journal_title_value_color = value_color if apply_reporting_colors else theme_color
        summary_value_color = value_color if apply_reporting_colors else "#0f172a"
        meta_value_color = value_color if apply_reporting_colors else "#0f172a"
        journal_table_value_color = value_color if apply_reporting_colors else "#334155"
        journal_total_color = table_header_color if apply_reporting_colors else "#0f172a"
        journal_footer_color = value_color if apply_reporting_colors else "#64748b"
        address_parts = [
            data.get("reporting_street"),
            ", ".join(str(item).strip() for item in (
                data.get("reporting_city_name"), data.get("reporting_state_name"), data.get("reporting_pincode")
            ) if item),
            data.get("reporting_country_name"),
        ]
        address_html = "".join(
            f'<div class="company-address-line">{val(line)}</div>' for line in address_parts if line
        )
        tax_values = (
            ("GSTIN", data.get("reporting_gst_number") or data.get("gst_number")),
            ("VAT", data.get("reporting_vat_number") or data.get("vat_number")),
            ("CIN", data.get("reporting_cin_number") or data.get("cin_number")),
        )
        tax_html = "".join(
            f'<div class="company-tax-line"><span class="company-tax-label">{label}:</span> '
            f'<span class="company-tax-value">{val(value)}</span></div>'
            for label, value in tax_values if value
        )

        entry_name = data.get("name") or f"JE-{data.get('id', '')}"
        entry_date = data.get("move_date")
        status = data.get("state") or data.get("state_name")
        reference = data.get("ref") or data.get("reference")
        partner_name = data.get("mobile_user_name")
        items = [item for item in (data.get("journal_items") or []) if isinstance(item, dict)]
        total_debit = sum(number(item.get("debit")) for item in items)
        total_credit = sum(number(item.get("credit")) for item in items)

        item_rows = []
        for item in items:
            account_name = item.get("account_name") or "Account"
            account_code = item.get("account_code")
            account_label = f"{account_code} – {account_name}" if account_code else account_name
            row_partner = item.get("mobile_user_name") or partner_name
            description = item.get("name") or item.get("description")
            item_rows.append(
                "<tr>"
                f"<td>{val(account_label)}</td>"
                f"<td class=\"partner-cell\">{val(row_partner) if row_partner else '-'}</td>"
                f"<td>{val(description)}</td>"
                f"<td class=\"amount\">{amount(item.get('debit'))}</td>"
                f"<td class=\"amount\">{amount(item.get('credit'))}</td>"
                "</tr>"
            )
        if not item_rows:
            item_rows.append('<tr><td class="empty-row" colspan="5">No journal lines available</td></tr>')
        journal_totals_html = f"""
          <div class="journal-totals">
            <table><colgroup><col style="width: 25%"><col style="width: 20%"><col style="width: 17%"><col style="width: 19%"><col style="width: 19%"></colgroup><tbody><tr class="journal-total-row">
              <td class="journal-total-spacer" colspan="2"></td>
              <td class="journal-total-label">Total</td>
              <td class="amount">{amount(total_debit)}</td>
              <td class="amount">{amount(total_credit)}</td>
            </tr></tbody></table>
          </div>
        """

        date_html = (
            f'<div class="date-item"><span class="meta-label">Date:</span><span class="meta-value">{val(entry_date)}</span></div>'
            if entry_date is not None and str(entry_date).strip() else ""
        )
        status_html = (
            f'<span class="journal-status-badge">{val(str(status).title())}</span>'
            if status is not None and str(status).strip() else ""
        )
        reference_html = (
            f'<div class="meta-item"><span class="meta-label">Reference</span><span class="meta-value">{val(reference)}</span></div>'
            if reference is not None and str(reference).strip() else ""
        )
        meta_html = f'<div class="meta-primary">{date_html}{status_html}</div>{reference_html}'
        logo_html = (
            f'<img src="{val(logo_url)}" class="company-logo" alt="{company_name}" />' if logo_url else ""
        )
        watermark_html = (
            f'<img class="document-watermark" src="{val(watermark_logo_url)}" alt="" />'
            if watermark_logo_url else ""
        )
        journal_title = f"Journal Entry {entry_name}"
        title_width = _estimate_document_title_width(journal_title)
        text_start_x = round(800 - 57 - title_width)
        curve_end_x = text_start_x - 24
        curve_start_x = curve_end_x - 48
        inflection_x = round((curve_start_x + curve_end_x) / 2)
        header_path_d = f"M 0 0 L 800 0 L 800 102 L {curve_end_x} 102 C {inflection_x} 102 {inflection_x} 154 {curve_start_x} 154 L 0 154 Z"
        company_phone = data.get("reporting_phone") or data.get("industry_mobile") or ""
        company_email = data.get("reporting_email") or data.get("industry_email") or ""
        footer_contact = " | ".join(val(part) for part in (company_phone, company_email) if part)

        return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Journal Entry: {val(entry_name)}</title>
  <style>
    * {{ box-sizing: border-box; margin: 0; padding: 0; }}
    @page {{ size: A4 portrait; margin: 0; }}
    html, body {{ width: 100%; min-height: 100%; background: #fff; color: #0f172a; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Arial, sans-serif; font-size: 12px; line-height: 1.45; }}
    .document {{ width: 100%; max-width: 210mm; min-height: 297mm; margin: 0 auto; background: #fff; position: relative; }}
    .document-watermark {{ position: absolute; top: 148mm; left: 50%; width: 190px; max-width: 42%; max-height: 30%; object-fit: contain; opacity: 0.08; transform: translate(-50%, -50%); z-index: 20; pointer-events: none; }}
    @media print {{ .document-watermark {{ position: fixed; top: 50%; }} }}
    .header-container {{ position: relative; width: 100%; height: 148px; overflow: hidden; }}
    .header-bg-svg {{ position: absolute; inset: 0; width: 100%; height: 148px; z-index: 1; display: block; }}
    .header-content {{ position: relative; z-index: 2; height: 100%; padding: 0 15mm; }}
    .header-row {{ display: flex; justify-content: space-between; align-items: flex-start; gap: 20px; height: 100%; }}
    .logo-box {{ max-width: 45%; height: 100%; display: flex; align-items: center; }}
    .company-logo {{ max-height: 84px; max-width: 200px; object-fit: contain; display: block; }}
    .company-details {{ text-align: right; max-width: 52%; padding-top: 8px; }}
    .company-name {{ font-size: 13px; font-weight: 600; line-height: 1.25; margin-bottom: 2px; color: {company_value_color}; }}
    .company-address-line {{ font-size: 10px; color: {company_address_color}; line-height: 1.2; }}
    .company-tax-line {{ font-size: 9.5px; color: {company_tax_color}; line-height: 1.2; }}
    .company-tax-label {{ color: {label_color}; }}
    .journal-title {{ position: absolute; right: 15mm; bottom: 8px; text-align: right; font-size: 24px; font-weight: 400; color: {theme_color}; letter-spacing: -0.2px; line-height: 1.15; white-space: nowrap; }}
    .journal-title span {{ color: {theme_color}; }}
    .body {{ padding: 24px 15mm 28mm; }}
    .title {{ margin: 0 0 18px; font-size: 21px; line-height: 1.25; font-weight: 600; color: {theme_color} !important; }}
    .title span {{ color: {theme_color} !important; font-weight: 500; }}
    .entry-summary {{ display: flex; justify-content: space-between; gap: 18px; padding: 14px 16px; margin-bottom: 20px; background: {header_bg_color}; border-left: 4px solid {theme_color}; border-radius: 0 6px 6px 0; }}
    .summary-label {{ display: block; color: {journal_label_color}; font-size: 10px; text-transform: uppercase; letter-spacing: .04em; margin-bottom: 3px; }}
    .summary-value {{ color: {summary_value_color}; font-weight: 650; font-size: 13px; }}
    .meta-grid {{ display: grid; grid-template-columns: 1fr 1fr; column-gap: 28px; align-items: start; padding-bottom: 12px; margin-bottom: 22px; }}
    .meta-primary {{ grid-column: 1 / -1; display: flex; flex-direction: column; justify-content: flex-start; align-items: flex-start; gap: 6px; width: 100%; }}
    .date-item {{ display: flex; align-items: baseline; gap: 5px; }}
    .meta-item {{ display: flex; justify-content: space-between; gap: 12px; padding: 5px 0; }}
    .meta-label {{ color: {journal_label_color}; }}
    .meta-value {{ color: {meta_value_color}; font-weight: 600; text-align: right; }}
    .date-item .meta-label {{ color: {label_color}; font-weight: 600; }}
    .date-item .meta-value {{ color: {value_color}; text-align: left; font-weight: 400; }}
    .journal-status-badge {{ display: inline-block; padding: 4px 10px; border-radius: 14px; background: #e7f6ed; color: {value_color}; font-size: 12px; }}
    h2 {{ color: {label_color if apply_reporting_colors else theme_color}; font-size: 15px; font-weight: 650; margin: 0 0 10px; }}
    .items-table {{ width: 100%; table-layout: fixed; border-collapse: separate; border-spacing: 0; border: 1px solid #cbd5e1; border-radius: 7px 7px 0 7px; overflow: hidden; }}
    .items-table th {{ background: {theme_color}; color: {table_header_text_color}; padding: 10px 9px; text-align: left; font-size: 12px; font-weight: 650; border-right: 1px solid rgba(255,255,255,.3); }}
    .items-table th:last-child {{ border-right: 0; }}
    .items-table td {{ padding: 10px 9px; border-right: 1px solid #e2e8f0; border-bottom: 1px solid #e2e8f0; vertical-align: top; color: {journal_table_value_color}; }}
    .items-table tbody tr:nth-child(even) {{ background: #f8fafc; }}
    .items-table tbody tr:last-child td {{ border-bottom: 1px solid #cbd5e1; }}
    .items-table td:last-child {{ border-right: 0; }}
    .items-table .amount {{ text-align: right; white-space: nowrap; font-weight: 400; }}
    .items-table .partner-cell {{ text-align: center; vertical-align: middle; overflow-wrap: anywhere; word-break: normal; }}
    .items-table th.amount {{ font-weight: 600; }}
    .items-table .empty-row {{ text-align: center; color: {journal_label_color}; padding: 18px; }}
    .journal-totals {{ width: 100%; margin: -1px 0 0; }}
    .journal-totals table {{ width: 100%; table-layout: fixed; border-collapse: separate; border-spacing: 0; border: 0; }}
    .journal-total-row td {{ padding: 9px 12px; background: {theme_color}; color: {table_header_color if apply_reporting_colors else value_color}; font-size: 12px; font-weight: 600; border-top: 1px solid #cbd5e1; border-bottom: 1px solid #cbd5e1; }}
    .journal-total-row .journal-total-spacer {{ padding: 0; background: transparent; border: 0; }}
    .journal-total-row .journal-total-label {{ color: {table_header_color if apply_reporting_colors else label_color}; text-align: left; border-left: 1px solid #cbd5e1; border-right: 1px solid rgba(255,255,255,.3); border-bottom-left-radius: 7px; }}
    .journal-total-row .amount {{ text-align: right; white-space: nowrap; border-right: 1px solid rgba(255,255,255,.3); }}
    .journal-total-row td:last-child {{ border-right: 1px solid #cbd5e1; border-bottom-right-radius: 7px; }}
    .totals {{ width: 52%; margin: 0 0 0 auto; border: 1px solid #cbd5e1; border-top: 0; border-radius: 0 0 7px 7px; overflow: hidden; }}
    .total-row {{ display: flex; justify-content: space-between; gap: 16px; padding: 11px 12px; border-bottom: 1px solid #e2e8f0; }}
    .total-row:last-child {{ border-bottom: 0; }}
    .total-row strong {{ white-space: nowrap; }}
    .grand-total {{ background: {theme_color}; color: {journal_total_color}; font-weight: 600; }}
    .footer {{ position: absolute; bottom: 10mm; left: 15mm; right: 15mm; }}
    .footer-line {{ border-top: 1px solid #cbd5e1; }}
    .footer-content {{ padding-top: 6px; text-align: center; color: {journal_footer_color}; font-size: 9px; }}
    @media print {{
      html, body {{ width: 100% !important; margin: 0 !important; padding: 0 !important; background: #fff !important; }}
      .document {{ width: 100% !important; max-width: 210mm !important; margin: 0 auto !important; }}
      .header-container, .meta-grid, .journal-totals {{ page-break-inside: avoid !important; break-inside: avoid !important; }}
      .items-table {{ width: 100% !important; page-break-inside: auto !important; break-inside: auto !important; }}
      .items-table thead {{ display: table-header-group !important; }}
      .items-table tr {{ page-break-inside: avoid !important; break-inside: avoid !important; }}
      .footer {{ position: fixed !important; bottom: 10mm !important; left: 15mm !important; right: 15mm !important; }}
      .document-watermark {{ position: fixed !important; top: 50% !important; }}
      * {{ -webkit-print-color-adjust: exact !important; print-color-adjust: exact !important; }}
    }}
  </style>
</head>
<body>
  <div class="document">
    {watermark_html}
    <div class="header-container">
      <svg class="header-bg-svg" viewBox="0 0 800 154" preserveAspectRatio="none" xmlns="http://www.w3.org/2000/svg"><path d="{header_path_d}" fill="{header_bg_color}" /></svg>
      <div class="header-content"><div class="header-row"><div class="logo-box">{logo_html}</div><div class="company-details"><div class="company-name">{company_name}</div>{address_html}{tax_html}</div></div><div class="journal-title">Journal Entry <span>{val(entry_name)}</span></div></div>
    </div>
    <main class="body">
      <div class="meta-grid">{meta_html}</div>
      <h2>Journal Items</h2>
      <table class="items-table"><colgroup><col style="width: 25%"><col style="width: 20%"><col style="width: 17%"><col style="width: 19%"><col style="width: 19%"></colgroup><thead><tr><th>Account</th><th style="text-align: center;">Partner</th><th>Description</th><th class="amount">Debit</th><th class="amount">Credit</th></tr></thead><tbody>{''.join(item_rows)}</tbody></table>
      {journal_totals_html}
    </main>
    <div class="footer"><div class="footer-line"></div><div class="footer-content">{footer_contact}</div></div>
  </div>
</body>
</html>"""

    @classmethod
    def render_payment_html(
        cls,
        move_data: dict,
        payment_data: dict,
        apply_reporting_colors: bool = False,
    ) -> str:
        """Render a payment receipt in the shared A4 invoice document frame."""
        def val(value) -> str:
            return html_escape(str(value if value is not None else ""), quote=True)

        def to_float(value) -> float:
            try:
                return float(value or 0)
            except (TypeError, ValueError):
                return 0.0

        def amount(value) -> str:
            return f"₹ {to_float(value):,.2f}"

        def currency_amount(value) -> Decimal:
            """Normalise a monetary value to the existing two-decimal currency precision."""
            try:
                return Decimal(str(value if value is not None else 0)).quantize(
                    Decimal("0.01"), rounding=ROUND_HALF_UP
                )
            except (InvalidOperation, TypeError, ValueError):
                return Decimal("0.00")

        company_name = val(move_data.get("reporting_company_name") or move_data.get("industry_name") or "Nexora ERP")
        logo_url = move_data.get("reporting_logo_url")
        theme_color = "#f17604"
        label_color = "#0f172a"
        value_color = "#334155"
        table_header_color = "#ffffff"
        if apply_reporting_colors:
            configured_label_color = str(move_data.get("reporting_label_color") or "").strip()
            configured_value_color = str(move_data.get("reporting_value_color") or "").strip()
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_label_color):
                label_color = configured_label_color
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_value_color):
                value_color = configured_value_color
            configured_table_header_color = str(move_data.get("reporting_table_header_color") or "").strip()
            if re.match(r"^#[0-9A-Fa-f]{6}$", configured_table_header_color):
                table_header_color = configured_table_header_color
        header_bg_color = "rgba(241, 118, 4, 0.08)"
        if apply_reporting_colors:
            configured_theme_color = str(move_data.get("reporting_theme_color") or "#063bea").strip()
            if not re.match(r"^#[0-9A-Fa-f]{6}$", configured_theme_color):
                configured_theme_color = "#063bea"
            theme_color = configured_theme_color
            theme_rgb = tuple(int(configured_theme_color[index:index + 2], 16) for index in (1, 3, 5))
            header_bg_color = f"rgba({theme_rgb[0]}, {theme_rgb[1]}, {theme_rgb[2]}, 0.08)"
        theme_rgb = tuple(int(theme_color[index:index + 2], 16) for index in (1, 3, 5))
        advance_badge_bg_color = f"rgba({theme_rgb[0]}, {theme_rgb[1]}, {theme_rgb[2]}, 0.16)"
        related_table_border = "1px solid #cbd5e1" if apply_reporting_colors else "none"
        related_table_collapse = "separate" if apply_reporting_colors else "collapse"
        related_table_spacing = "0" if apply_reporting_colors else "normal"
        related_table_radius = "8px" if apply_reporting_colors else "0"
        related_table_header_color = table_header_color if apply_reporting_colors else label_color
        related_table_header_bg = (
            configured_theme_color
            if apply_reporting_colors else "#ffffff"
        )
        related_table_cell_padding = "9px 12px" if apply_reporting_colors else "9px 7px"
        related_table_header_padding = "9px 12px" if apply_reporting_colors else "8px 7px"
        related_table_header_weight = "600"
        related_table_header_divider = "1px solid #e2e8f0" if apply_reporting_colors else "0"
        related_table_cell_divider = "1px solid #e2e8f0" if apply_reporting_colors else "0"
        related_table_even_bg = "#f8fafc" if apply_reporting_colors else "transparent"
        related_table_last_border = "0" if apply_reporting_colors else "1px solid #e2e8f0"
        address_lines = [
            move_data.get("reporting_street"),
            ", ".join(str(item).strip() for item in (
                move_data.get("reporting_city_name"),
                move_data.get("reporting_state_name"),
                move_data.get("reporting_pincode"),
            ) if item),
            move_data.get("reporting_country_name"),
        ]
        address_html = "".join(
            f'<div class="company-address-line">{val(line)}</div>' for line in address_lines if line
        )
        tax_values = (
            ("GSTIN", move_data.get("reporting_gst_number") or move_data.get("gst_number")),
            ("VAT", move_data.get("reporting_vat_number") or move_data.get("vat_number")),
            ("CIN", move_data.get("reporting_cin_number") or move_data.get("cin_number")),
        )
        tax_html = "".join(
            f'<div class="company-tax-line"><span class="company-tax-label">{label}:</span> '
            f'<span class="company-tax-value">{val(value)}</span></div>'
            for label, value in tax_values if value
        )

        payment_name = payment_data.get("name") or f"PAY-{payment_data.get('id', '')}"
        partner_name = payment_data.get("mobile_user_name") or move_data.get("mobile_user_name") or "Partner"
        payment_amount = to_float(payment_data.get("payment_amount", payment_data.get("amount")))
        direction = "Outgoing" if payment_data.get("is_out") else "Incoming"
        status = payment_data.get("state")
        status_html = (
            f'<span class="status-badge">{val(str(status).title())}</span>'
            if status is not None and str(status).strip() else ""
        )
        direction_html = f'<span class="direction-badge">{val(direction)}</span>'

        meta_fields = (
            ("Payment Date", payment_data.get("payment_date")),
            ("Payment Method", payment_data.get("payment_type_name")),
        )
        meta_html = "".join(
            f'<div class="summary-detail"><span class="meta-label">{val(label)}:</span><span class="meta-value">{val(value)}</span></div>'
            for label, value in meta_fields if value is not None and str(value).strip()
        )
        received_html = (
            f'<div class="summary-detail"><span class="meta-label">Received From:</span>'
            f'<span class="meta-value">{val(partner_name)}</span></div>'
        )

        related_documents = [
            doc for doc in (payment_data.get("invoices") or []) if isinstance(doc, dict)
        ]
        allocated_raw = payment_data.get("allocated_amount")
        allocated_amount = (
            to_float(allocated_raw) if allocated_raw is not None
            else sum(to_float(doc.get("amount_allocated")) for doc in related_documents)
        )
        remaining_raw = payment_data.get("remaining_amount")
        remaining_amount = (
            to_float(remaining_raw) if remaining_raw is not None
            else max(payment_amount - allocated_amount, 0.0)
        )
        # A fully unallocated advance is identified from the existing allocation
        # amounts, not from an empty Related Documents list: a payment reconciled
        # against a direct journal entry has no invoice/bill rows but is still
        # allocated. Currency values are compared at the existing two-decimal
        # precision so sub-cent reconciliation noise does not change the layout.
        # Cancelled payments are not valid advance receipts even when unreconciled.
        payment_state = str(payment_data.get("state") or "").strip().lower()
        is_fully_unallocated_advance = (
            currency_amount(payment_amount) > 0
            and currency_amount(allocated_amount) == 0
            and currency_amount(remaining_amount) == currency_amount(payment_amount)
            and payment_state not in {"cancel", "cancelled", "canceled"}
        )
        related_rows = "".join(
            "<tr>"
            f"<td>{val(doc.get('move_date') or '-')}</td>"
            f"<td>{val(doc.get('move_name') or doc.get('move_id') or '-')}</td>"
            f"<td class=\"amount\">{amount(doc.get('amount_allocated'))}</td>"
            "</tr>"
            for doc in related_documents
        )
        if related_documents:
            related_html = f"""
              <h2>Related Documents</h2>
              <table class="related-table">
                <thead><tr><th>Document Date</th><th>Document Number</th><th class="amount">Allocated Amount</th></tr></thead>
                <tbody>{related_rows}</tbody>
              </table>
            """
            related_section_html = f'<hr class="section-divider" />{related_html}'
            payment_totals_class = "payment-totals"
        else:
            related_html = ""
            # For advance/unallocated payments, keep the totals close to the
            # payment details instead of leaving a blank Related Documents area.
            related_section_html = ""
            payment_totals_class = "payment-totals payment-totals-unallocated"
        payment_totals_html = f"""
          <div class="{payment_totals_class}">
            <table class="payment-totals-table"><tbody>
              <tr><td class="payment-total-label">Unallocated Amount</td><td class="payment-total-value">{amount(remaining_amount)}</td></tr>
              <tr class="payment-grand-row"><td class="payment-grand-label">Total Payment Amount</td><td class="payment-grand-value">{amount(payment_amount)}</td></tr>
            </tbody></table>
          </div>
        """
        advance_flag_html = ""
        payment_note_html = ""
        if is_fully_unallocated_advance:
            # The amount is already shown in the Amount Received box; for a
            # fully unallocated advance the other amount blocks are duplicates.
            related_section_html = ""
            payment_totals_html = ""
            advance_flag_html = '<div class="advance-flag">Advance Payment</div>'
            note_text = (
                "This payment has been made in advance and is available for adjustment against outstanding or future bills."
                if payment_data.get("is_out")
                else "This payment has been received in advance and is available for adjustment against outstanding or future invoices."
            )
            payment_note_html = f"""
              <div class="payment-note">
                <div class="payment-note-title">Payment Note</div>
                <div class="payment-note-text">{val(note_text)}</div>
              </div>
            """

        company_phone = move_data.get("reporting_phone") or move_data.get("industry_mobile") or ""
        company_email = move_data.get("reporting_email") or move_data.get("industry_email") or ""
        footer_contact = " | ".join(val(part) for part in (company_phone, company_email) if part)
        logo_html = (
            f'<img src="{val(logo_url)}" class="company-logo" alt="{company_name}" />'
            if logo_url else ""
        )
        watermark_logo_url = move_data.get("reporting_watermark_logo_url")
        watermark_html = (
            f'<img class="document-watermark" src="{val(watermark_logo_url)}" alt="" />'
            if watermark_logo_url else ""
        )
        payment_title = f"Payment {payment_name}"
        title_width = _estimate_document_title_width(payment_title)
        text_start_x = round(800 - 57 - title_width)
        curve_end_x = text_start_x - 24
        curve_start_x = curve_end_x - 48
        inflection_x = round((curve_start_x + curve_end_x) / 2)
        header_path_d = f"M 0 0 L 800 0 L 800 102 L {curve_end_x} 102 C {inflection_x} 102 {inflection_x} 154 {curve_start_x} 154 L 0 154 Z"

        return f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Payment {val(payment_name)}</title>
  <style>
    * {{ box-sizing: border-box; margin: 0; padding: 0; }}
    @page {{ size: A4 portrait; margin: 0; }}
    html, body {{ width: 100%; min-height: 100%; background: #fff; color: #0f172a; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Arial, sans-serif; font-size: 12px; line-height: 1.45; }}
    .odoo-invoice-document {{ width: 100%; max-width: 210mm; min-height: 297mm; margin: 0 auto; background: #fff; position: relative; }}
    .document-watermark {{ position: absolute; top: 148mm; left: 50%; width: 190px; max-width: 42%; max-height: 30%; object-fit: contain; opacity: 0.08; transform: translate(-50%, -50%); z-index: 20; pointer-events: none; }}
    @media print {{ .document-watermark {{ position: fixed; top: 50%; }} }}
    .header-container {{ position: relative; width: 100%; height: 148px; overflow: hidden; }}
    .header-bg-svg {{ position: absolute; inset: 0; width: 100%; height: 148px; z-index: 1; display: block; }}
    .header-content {{ position: relative; z-index: 2; height: 100%; padding: 0 15mm; }}
    .header-top-row {{ display: flex; justify-content: space-between; align-items: flex-start; gap: 20px; height: 100%; }}
    .company-logo-box {{ max-width: 45%; height: 100%; display: flex; align-items: center; }}
    .company-logo {{ max-height: 84px; max-width: 200px; object-fit: contain; display: block; }}
    .company-details-right {{ text-align: right; max-width: 52%; padding-top: 8px; }}
    .company-name {{ font-size: 13px; font-weight: 600; line-height: 1.25; margin-bottom: 2px; color: {value_color}; }}
    .company-address-line {{ font-size: 10px; color: {value_color}; line-height: 1.2; }}
    .company-tax-line {{ font-size: 9.5px; line-height: 1.2; }}
    .company-tax-label {{ color: {label_color}; }}
    .company-tax-value {{ color: {value_color}; }}
    .payment-title {{ position: absolute; right: 15mm; bottom: 8px; text-align: right; font-size: 24px; font-weight: 400; color: {theme_color}; letter-spacing: -0.2px; line-height: 1.15; white-space: nowrap; }}
    .payment-title-number {{ color: {theme_color}; }}
    .receipt-body {{ padding: 24px 15mm 28mm; }}
    .receipt-summary {{ display: flex; justify-content: space-between; align-items: flex-start; gap: 24px; margin-bottom: 18px; }}
    .received-from {{ flex: 1; padding-top: 3px; }}
    .summary-details {{ display: flex; flex-direction: column; gap: 5px; }}
    .summary-detail {{ display: flex; align-items: baseline; gap: 5px; font-size: 12px; line-height: 1.4; }}
    .summary-badges {{ display: flex; align-items: center; gap: 7px; margin-top: 8px; }}
    .status-badge, .direction-badge {{ display: inline-block; padding: 4px 10px; border-radius: 14px; font-size: 12px; }}
    .status-badge {{ background: #e7f6ed; color: {value_color}; }}
    .direction-badge {{ background: #e8f1fb; color: {value_color}; }}
    .amount-card {{ width: 42%; min-height: 74px; padding: 12px 16px; border-left: 4px solid {theme_color}; background: {header_bg_color}; text-align: right; display: flex; flex-direction: column; justify-content: center; }}
    .amount-label {{ color: {label_color}; font-size: 11px; font-weight: 600; margin-bottom: 3px; }}
    .amount-value {{ color: {value_color}; font-size: 23px; font-weight: 600; line-height: 1.2; }}
    .advance-flag {{ display: inline-block; align-self: flex-end; margin-top: 6px; padding: 3px 9px; border-radius: 10px; background: {advance_badge_bg_color}; color: {theme_color}; font-size: 10px; font-weight: 600; line-height: 1.25; white-space: nowrap; }}
    .payment-note {{ margin: 0 0 18px; padding: 10px 14px; background: {header_bg_color}; border-left: 4px solid {theme_color}; border-radius: 0 6px 6px 0; }}
    .payment-note-title {{ color: {label_color}; font-size: 12px; font-weight: 600; line-height: 1.3; margin-bottom: 3px; }}
    .payment-note-text {{ color: {value_color}; font-size: 11px; line-height: 1.45; }}
    .section-divider {{ border: 0; border-top: 1px solid #e2e8f0; margin: 0 0 12px; }}
    .meta-label {{ color: {label_color}; font-weight: 600; }}
    .meta-value {{ color: {value_color}; font-weight: 400; }}
    h2 {{ color: {label_color}; font-size: 14px; font-weight: 600; margin: 0 0 10px; }}
    .related-table {{ width: 100%; border-collapse: {related_table_collapse}; border-spacing: {related_table_spacing}; margin: 0; border: {related_table_border}; border-radius: {related_table_radius}; overflow: hidden; }}
    .related-table th {{ padding: {related_table_header_padding}; text-align: left; color: {related_table_header_color}; background: {related_table_header_bg}; font-size: 12px; font-weight: {related_table_header_weight}; border-bottom: 1px solid #64748b; border-right: {related_table_header_divider}; }}
    .related-table th:last-child {{ border-right: 0; }}
    .related-table td {{ padding: {related_table_cell_padding}; color: {value_color}; font-size: 12px; font-weight: 400; border-bottom: 1px solid #e2e8f0; border-right: {related_table_cell_divider}; }}
    .related-table td:last-child {{ border-right: 0; }}
    .related-table tbody tr:nth-child(even) {{ background: {related_table_even_bg}; }}
    .related-table tbody tr:last-child td {{ border-bottom: {related_table_last_border}; }}
    .related-table .amount {{ text-align: right; white-space: nowrap; }}
    .payment-totals {{ width: 42%; min-width: 290px; max-width: 340px; margin: -1px 0 0 auto; border: 1px solid #cbd5e1; border-top: 0; border-radius: 0 0 8px 8px; overflow: hidden; }}
    .payment-totals-unallocated {{ margin-top: 0; border-top: 1px solid #cbd5e1; border-radius: 8px; }}
    .payment-totals-table {{ width: 100%; border-collapse: collapse; border: 0; }}
    .payment-totals-table td {{ padding: 7px 14px; font-size: 12px; border-bottom: 1px solid #e2e8f0; }}
    .payment-total-label {{ color: {label_color}; font-weight: 600; text-align: left; border-right: 1px solid #e2e8f0; }}
    .payment-total-value {{ color: {value_color}; font-weight: 600; text-align: right; white-space: nowrap; }}
    .payment-totals-table tr.payment-grand-row td {{ background: {theme_color} !important; padding: 9px 14px; font-size: 12px; font-weight: 600; border-bottom: 0; }}
    .payment-grand-label {{ color: {table_header_color if apply_reporting_colors else label_color} !important; text-align: left; border-right: 1px solid #e2e8f0; }}
    .payment-grand-value {{ color: {table_header_color if apply_reporting_colors else value_color} !important; text-align: right; white-space: nowrap; }}
    .odoo-page-footer {{ position: absolute; bottom: 10mm; left: 15mm; right: 15mm; }}
    .odoo-footer-line {{ border-top: 1px solid #cbd5e1; }}
    .odoo-footer-content {{ display: flex; justify-content: space-between; padding-top: 6px; color: {value_color}; font-size: 9px; }}
    .odoo-footer-left, .odoo-footer-right {{ width: 20%; }}
    .odoo-footer-center {{ flex: 1; text-align: center; }}
    @media print {{
      html, body {{ width: 100% !important; margin: 0 !important; padding: 0 !important; background: #fff !important; }}
      .odoo-invoice-document {{ width: 100% !important; max-width: 210mm !important; margin: 0 auto !important; }}
      .header-container, .receipt-summary, .payment-totals, .payment-note {{ page-break-inside: avoid !important; break-inside: avoid !important; }}
      .related-table {{ width: 100% !important; page-break-inside: auto !important; break-inside: auto !important; }}
      .related-table thead {{ display: table-header-group !important; }}
      .related-table tr {{ page-break-inside: avoid !important; break-inside: avoid !important; }}
      .odoo-page-footer {{ position: fixed !important; bottom: 10mm !important; left: 15mm !important; right: 15mm !important; }}
      .document-watermark {{ position: fixed !important; top: 50% !important; }}
      * {{ -webkit-print-color-adjust: exact !important; print-color-adjust: exact !important; }}
    }}
  </style>
</head>
<body>
  <div class="odoo-invoice-document">
    {watermark_html}
    <div class="header-container">
      <svg class="header-bg-svg" viewBox="0 0 800 154" preserveAspectRatio="none" xmlns="http://www.w3.org/2000/svg"><path d="{header_path_d}" fill="{header_bg_color}" /></svg>
      <div class="header-content">
        <div class="header-top-row">
          <div class="company-logo-box">{logo_html}</div>
          <div class="company-details-right"><div class="company-name">{company_name}</div>{address_html}{tax_html}</div>
        </div>
        <div class="payment-title">Payment <span class="payment-title-number">{val(payment_name)}</span></div>
      </div>
    </div>
    <div class="receipt-body">
      <div class="receipt-summary">
        <div class="received-from"><div class="summary-details">{received_html}{meta_html}</div><div class="summary-badges">{direction_html}{status_html}</div></div>
        <div class="amount-card"><div class="amount-label">Amount received</div><div class="amount-value">{amount(payment_amount)}</div>{advance_flag_html}</div>
      </div>
      {payment_note_html}
      {related_section_html}
      {payment_totals_html}
    </div>
    <div class="odoo-page-footer"><div class="odoo-footer-line"></div><div class="odoo-footer-content"><div class="odoo-footer-left"></div><div class="odoo-footer-center">{footer_contact}</div><div class="odoo-footer-right"></div></div></div>
  </div>
</body>
</html>"""

    @classmethod
    def render_move_html_xhtml2pdf(cls, data: dict) -> str:
        """
        Renders clean A4 HTML invoice or bill tailored specifically for xhtml2pdf.
        Uses DejaVuSans font (with fallback to Rs.) and HTML table layout with Pillow curved PNG.
        """
        _ensure_dejavu_font()
        font_family = "DejaVuSans" if _dejavu_registered else "Helvetica"
        cur_sym = "₹" if _dejavu_registered else "Rs."

        station_name = data.get("industry_name") or "Nexora ERP"
        company_name = str(data.get("reporting_company_name") or station_name).strip()
        theme_color = str(data.get("reporting_theme_color") or "#063bea").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", theme_color):
            theme_color = "#063bea"

        logo_url = data.get("reporting_logo_url") or None

        company_street = str(data.get("reporting_street") or "").strip()
        company_city_parts = [
            str(data.get("reporting_city_name") or "").strip(),
            str(data.get("reporting_state_name") or "").strip(),
            str(data.get("reporting_pincode") or "").strip(),
        ]
        company_city_state = ", ".join(p for p in company_city_parts if p)
        company_country = str(data.get("reporting_country_name") or "").strip()

        company_address_lines = [
            company_street,
            company_city_state,
            company_country,
        ]
        company_address_lines = [line for line in company_address_lines if line]

        gst_val = str(data.get("reporting_gst_number") or data.get("gst_number") or "").strip()
        vat_val = str(data.get("reporting_vat_number") or data.get("vat_number") or "").strip()
        cin_val = str(data.get("reporting_cin_number") or data.get("cin_number") or "").strip()
        tax_lines = []
        if gst_val:
            tax_lines.append(f"GSTIN: {gst_val}")
        if vat_val:
            tax_lines.append(f"VAT: {vat_val}")
        if cin_val:
            tax_lines.append(f"CIN: {cin_val}")
        company_address_html = "".join(f'<div style="font-size: 10px; color: #475569; line-height: 1.35;">{html_escape(line)}</div>' for line in company_address_lines + tax_lines)

        move_type = str(data.get("type") or "Invoice").strip().title()
        if move_type not in ("Invoice", "Bill"):
            move_type = "Invoice"
        doc_prefix = "INV" if move_type == "Invoice" else "BILL"
        invoice_number = data.get("name") or f"{doc_prefix}-{data.get('id', '')}"
        invoice_date = str(data.get("move_date") or "")
        due_date = str(data.get("due_date") or "-")
        title_text = f"{move_type} {invoice_number}"

        customer_name = str(data.get("mobile_user_name") or ("Vendor" if move_type == "Bill" else "Walk-in Customer")).strip()
        cust_street = str(data.get("customer_street") or "").strip()
        cust_city_parts = [
            str(data.get("customer_city_name") or "").strip(),
            str(data.get("customer_state_name") or "").strip(),
        ]
        cust_city_state = ", ".join(p for p in cust_city_parts if p)
        cust_country = str(data.get("customer_country_name") or "").strip()

        customer_lines = [
            customer_name,
            cust_street,
            cust_city_state,
            cust_country,
        ]
        customer_lines = [line for line in customer_lines if line]
        customer_address_html = "".join(f'<div style="font-size: 10.5px; color: #475569; line-height: 1.35;">{l}</div>' for l in customer_lines[1:])

        date_label = "Invoice Date" if move_type == "Invoice" else "Bill Date"

        lines = data.get("lines") or []
        lines_rows = []
        for idx, line in enumerate(lines):
            prod_name = line.get("product_name") or "Product / Fuel"
            qty = f"{float(line.get('quantity') or 0):,.2f}"
            price = f"{float(line.get('price') or 0):,.2f}"
            subtotal = f"{float(line.get('subtotal') or line.get('amount_total') or 0):,.2f}"

            tax_items = line.get("taxes") or []
            tax_names_list = []
            if isinstance(tax_items, list) and tax_items:
                for t in tax_items:
                    t_name = str(t.get("name") or "").strip()
                    if t_name:
                        t_name = re.sub(r"^([a-zA-Z]+)", lambda m: m.group(1).upper(), t_name)
                        pct = t.get("percentage")
                        if pct is not None and "%" not in t_name:
                            t_name = f"{t_name} {pct}%"
                        tax_names_list.append(t_name)
            elif line.get("tax_name"):
                tax_names_list.append(str(line.get("tax_name")))
            tax_names = ", ".join(tax_names_list) if tax_names_list else "-"

            bg_style = ' style="background-color: #f8fafc;"' if idx % 2 == 1 else ''
            lines_rows.append(f"""
              <tr{bg_style}>
                <td style="padding: 7px 6px; vertical-align: top; font-size: 10.5px; color: #0f172a;">{prod_name}</td>
                <td style="padding: 7px 6px; vertical-align: top; text-align: right; font-size: 10.5px; color: #0f172a;">{qty}</td>
                <td style="padding: 7px 6px; vertical-align: top; text-align: right; font-size: 10.5px; color: #0f172a;">{price}</td>
                <td style="padding: 7px 6px; vertical-align: top; text-align: right; font-size: 9.5px; color: #475569;">{tax_names}</td>
                <td style="padding: 7px 6px; vertical-align: top; text-align: right; font-size: 10.5px; color: #0f172a;">{cur_sym} {subtotal}</td>
              </tr>
            """)
        lines_html = "".join(lines_rows)

        amount_untaxed = f"{float(data.get('amount_untaxed') or 0):,.2f}"
        amount_tax = f"{float(data.get('amount_tax') or 0):,.2f}"
        amount_total = f"{float(data.get('amount_total') or 0):,.2f}"

        tax_breakdown = data.get("tax_breakdown") or []
        if isinstance(tax_breakdown, list) and tax_breakdown:
            tax_rows = []
            for tb in tax_breakdown:
                t_name = str(tb.get("name") or "Tax").strip()
                t_name = re.sub(r"^([a-zA-Z]+)", lambda m: m.group(1).upper(), t_name)
                pct = tb.get("percentage")
                if pct is not None and "%" not in t_name:
                    t_name = f"{t_name} {pct}%"
                amt = f"{float(tb.get('amount') or 0):,.2f}"
                tax_rows.append(f"""
                  <tr>
                    <td style="padding: 4px 6px; font-size: 10.5px; color: #475569;">{t_name}</td>
                    <td style="padding: 4px 6px; font-size: 10.5px; text-align: right; color: #0f172a;">{cur_sym} {amt}</td>
                  </tr>
                """)
            tax_breakdown_html = "".join(tax_rows)
        else:
            tax_breakdown_html = f"""
                <tr>
                  <td style="padding: 4px 6px; font-size: 10.5px; color: #475569;">Taxes</td>
                  <td style="padding: 4px 6px; font-size: 10.5px; text-align: right; color: #0f172a;">{cur_sym} {amount_tax}</td>
                </tr>
            """

        footer_parts = [
            company_name,
            str(data.get("reporting_email") or data.get("email") or "").strip(),
            str(data.get("reporting_phone") or data.get("mobile_number") or "").strip(),
        ]
        footer_text = " • ".join(p for p in footer_parts if p)

        approx_title_width = round(len(title_text) * 12.8)
        text_start_x = max(380, 800 - 57 - approx_title_width)
        curve_end_x = text_start_x - 18
        curve_start_x = curve_end_x - 48
        curved_png_data = _generate_curved_header_png(theme_color, curve_end_x, curve_start_x)

        clean = theme_color.lstrip("#")
        r = int(clean[0:2], 16)
        g = int(clean[2:4], 16)
        b = int(clean[4:6], 16)
        r_tint = round(r * 0.08 + 255 * 0.92)
        g_tint = round(g * 0.08 + 255 * 0.92)
        b_tint = round(b * 0.08 + 255 * 0.92)
        header_bg_color = f"#{r_tint:02x}{g_tint:02x}{b_tint:02x}"
        theme_text_color = "#ffffff" if (0.299 * r + 0.587 * g + 0.114 * b) < 160 else "#0f172a"

        html = f"""<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <style>
    @page {{
      size: a4 portrait;
      margin: 0mm;
      @bottom-center {{
        content: "";
      }}
    }}
    body {{
      font-family: "{font_family}", sans-serif;
      font-size: 11px;
      color: #0f172a;
      margin: 0;
      padding: 0;
    }}
    .header-table {{
      width: 100%;
      height: 148px;
      background-image: url("{curved_png_data}");
      background-repeat: no-repeat;
    }}
  </style>
</head>
<body>
  <!-- Curved Header -->
  <table class="header-table" cellpadding="0" cellspacing="0" style="margin-bottom: 22px;">
    <tr>
      <td style="width: 48%; padding-left: 20px; padding-top: 15px; vertical-align: top;">
        {f'<img src="{logo_url}" height="70" style="max-height: 70px; max-width: 150px;" />' if logo_url else ''}
      </td>
      <td style="width: 52%; padding-right: 20px; padding-top: 15px; text-align: right; vertical-align: top;">
        <div style="font-size: 13px; font-weight: bold; color: #0f172a; margin-bottom: 2px;">{company_name}</div>
        {company_address_html}
      </td>
    </tr>
    <tr>
      <td style="padding-left: 20px; padding-bottom: 10px; vertical-align: bottom;"></td>
      <td style="padding-right: 20px; padding-bottom: 10px; text-align: right; vertical-align: bottom;">
        <div style="font-size: 21px; font-weight: bold; color: {theme_color};">
          {title_text}
        </div>
      </td>
    </tr>
  </table>

  <!-- Partner & Dates Meta -->
  <table style="width: 100%; margin-bottom: 20px; padding-left: 20px; padding-right: 20px;">
    <tr>
      <td style="width: 55%; vertical-align: top;">
        <div style="font-size: 12.5px; font-weight: bold; color: #0f172a; margin-bottom: 2px;">{customer_name}</div>
        {customer_address_html}
      </td>
      <td style="width: 45%; vertical-align: top;">
        <table style="width: 100%;">
          <tr>
            <td style="text-align: right; padding-right: 12px;">
              <div style="font-size: 10.5px; font-weight: bold; color: #0f172a;">{date_label}</div>
              <div style="font-size: 10.5px; color: #475569;">{invoice_date}</div>
            </td>
            <td style="text-align: right;">
              <div style="font-size: 10.5px; font-weight: bold; color: #0f172a;">Due Date</div>
              <div style="font-size: 10.5px; color: #475569;">{due_date}</div>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>

  <!-- Items Table -->
  <div style="padding-left: 20px; padding-right: 20px;">
    <table style="width: 100%; margin-bottom: 16px; border-collapse: collapse;">
      <thead>
        <tr style="background-color: {theme_color};">
          <th style="padding: 6px 8px; text-align: left; font-size: 10px; font-weight: bold; color: {theme_text_color};">Description</th>
          <th style="padding: 6px 8px; text-align: right; width: 70px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Quantity</th>
          <th style="padding: 6px 8px; text-align: right; width: 85px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Unit Price</th>
          <th style="padding: 6px 8px; text-align: right; width: 130px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Taxes</th>
          <th style="padding: 6px 8px; text-align: right; width: 95px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Amount</th>
        </tr>
      </thead>
      <tbody>
        {lines_html}
      </tbody>
    </table>

    <!-- Totals Table -->
    <table style="width: 100%; margin-top: 10px;">
      <tr>
        <td style="width: 50%;"></td>
        <td style="width: 50%;">
          <table style="width: 100%; border-collapse: collapse;">
            <tr>
              <td style="padding: 4px 6px; font-size: 10.5px; color: #475569;">Untaxed Amount</td>
              <td style="padding: 4px 6px; font-size: 10.5px; text-align: right; color: #0f172a;">{cur_sym} {amount_untaxed}</td>
            </tr>
            {tax_breakdown_html}
            <tr style="background-color: {theme_color}; font-weight: bold;">
              <td style="padding: 6px 8px; font-size: 11px; color: {theme_text_color};">Total</td>
              <td style="padding: 6px 8px; font-size: 11px; text-align: right; color: {theme_text_color};">{cur_sym} {amount_total}</td>
            </tr>
          </table>
        </td>
      </tr>
    </table>
  </div>

  <!-- Footer Line -->
  <div style="position: fixed; bottom: 5mm; left: 15mm; right: 15mm; border-top: 1px solid #cbd5e1;"></div>
</body>
</html>"""
        return html

    @classmethod
    def render_partner_ledger_html(cls, data: dict) -> str:
        """
        Renders Customer Ledger report with centered Statement Period pill.
        """
        inv_data = data.get("invoice_data") or {}
        station_name = inv_data.get("industry_name") or "Nexora ERP"
        company_name = str(inv_data.get("reporting_company_name") or station_name).strip()
        theme_color = str(inv_data.get("reporting_theme_color") or "#063bea").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", theme_color):
            theme_color = "#063bea"
        label_color = str(inv_data.get("reporting_label_color") or "#0f172a").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", label_color):
            label_color = "#0f172a"
        value_color = str(inv_data.get("reporting_value_color") or "#212529").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", value_color):
            value_color = "#212529"
        table_header_color = str(inv_data.get("reporting_table_header_color") or "#ffffff").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", table_header_color):
            table_header_color = "#ffffff"

        def hex_to_rgba(hex_str: str, alpha: float = 0.08) -> str:
            clean = hex_str.lstrip("#").strip()
            if len(clean) == 6:
                r = int(clean[0:2], 16)
                g = int(clean[2:4], 16)
                b = int(clean[4:6], 16)
                return f"rgba({r}, {g}, {b}, {alpha})"
            return f"rgba(9, 78, 144, {alpha})"

        def get_contrast_text_color(hex_str: str) -> str:
            clean = hex_str.lstrip("#").strip()
            if len(clean) == 6:
                r = int(clean[0:2], 16)
                g = int(clean[2:4], 16)
                b = int(clean[4:6], 16)
                luminance = (0.299 * r + 0.587 * g + 0.114 * b)
                return "#ffffff" if luminance < 160 else "#0f172a"
            return "#ffffff"

        theme_text_color = get_contrast_text_color(theme_color)
        th_border_color = "rgba(255, 255, 255, 0.25)" if theme_text_color == "#ffffff" else "rgba(0, 0, 0, 0.15)"
        header_bg_color = hex_to_rgba(theme_color, 0.08)
        logo_url = inv_data.get("reporting_logo_url") or None
        watermark_logo_url = inv_data.get("reporting_watermark_logo_url") or None
        watermark_html = (
            f'<img class="document-watermark" src="{html_escape(str(watermark_logo_url), quote=True)}" alt="" />'
            if watermark_logo_url else ""
        )

        company_street = str(inv_data.get("reporting_street") or "").strip()
        company_city_parts = [
            str(inv_data.get("reporting_city_name") or "").strip(),
            str(inv_data.get("reporting_state_name") or "").strip(),
            str(inv_data.get("reporting_pincode") or "").strip(),
        ]
        company_city_state = ", ".join(p for p in company_city_parts if p)
        company_country = str(inv_data.get("reporting_country_name") or "").strip()

        company_address_lines = [
            company_street,
            company_city_state,
            company_country,
        ]
        company_address_lines = [line for line in company_address_lines if line]

        gst_val = str(inv_data.get("reporting_gst_number") or inv_data.get("gst_number") or "").strip()
        vat_val = str(inv_data.get("reporting_vat_number") or inv_data.get("vat_number") or "").strip()
        cin_val = str(inv_data.get("reporting_cin_number") or inv_data.get("cin_number") or "").strip()
        tax_lines = []
        if gst_val:
            tax_lines.append(f"GSTIN: {gst_val}")
        if vat_val:
            tax_lines.append(f"VAT: {vat_val}")
        if cin_val:
            tax_lines.append(f"CIN: {cin_val}")
        tax_lines_html = "".join(
            f'<div class="company-tax-line"><span class="company-tax-label">{line.split(":", 1)[0]}:</span> '
            f'<span class="company-tax-value">{line.split(":", 1)[1].strip()}</span></div>'
            for line in tax_lines
        )

        title_text = "Partner Ledger"
        approx_title_width = 240
        text_start_x = max(340, 800 - 57 - approx_title_width)
        curve_end_x = text_start_x - 18
        curve_start_x = curve_end_x - 48
        inflection_x = round((curve_start_x + curve_end_x) / 2)
        header_path_d = f"M 0 0 L 800 0 L 800 102 L {curve_end_x} 102 C {inflection_x} 102 {inflection_x} 154 {curve_start_x} 154 L 0 154 Z"

        customer_name = str(data.get("partner_name") or inv_data.get("mobile_user_name") or "Customer").strip()
        cust_street = str(inv_data.get("customer_street") or "").strip()
        cust_city_parts = [
            str(inv_data.get("customer_city_name") or "").strip(),
            str(inv_data.get("customer_state_name") or "").strip(),
        ]
        cust_city_state = ", ".join(p for p in cust_city_parts if p)
        cust_country = str(inv_data.get("customer_country_name") or "").strip()

        customer_lines = [
            customer_name,
            cust_street,
            cust_city_state,
            cust_country,
        ]
        customer_lines = [line for line in customer_lines if line]

        statement_date = str(inv_data.get("move_date") or "")
        start_date = data.get("start_date")
        end_date = data.get("end_date")
        if start_date and end_date:
            date_col1_label = "From Date"
            date_col1_val = str(start_date)
            date_col2_label = "To Date"
            date_col2_val = str(end_date)
        elif start_date:
            date_col1_label = "From Date"
            date_col1_val = str(start_date)
            date_col2_label = "To Date"
            date_col2_val = "-"
        elif end_date:
            date_col1_label = "Statement Date"
            date_col1_val = statement_date or "-"
            date_col2_label = "To Date"
            date_col2_val = str(end_date)
        else:
            date_col1_label = "Statement Date"
            date_col1_val = statement_date or "All Time"
            date_col2_label = "Statement Period"
            date_col2_val = "All Time"

        def fmt_curr(val: Optional[float]) -> str:
            if val is None or abs(val) < 0.001:
                return "₹ 0.00"
            if val < 0:
                return f"-₹ {abs(val):,.2f}"
            return f"₹ {val:,.2f}"

        initial_bal = data.get("initial_balance", 0.0)
        total_debit = data.get("total_debit", 0.0)
        total_credit = data.get("total_credit", 0.0)
        closing_bal = data.get("closing_balance", 0.0)

        rows_list = []
        rows_list.append(f"""
          <tr style="background-color: #f1f5f9; font-weight: 600; border-bottom: 1px solid #e2e8f0;">
            <td style="padding: 8px 10px; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">-</td>
            <td style="padding: 8px 10px; color: {value_color}; font-weight: 600; font-size: 12px; border-right: 1px solid #e2e8f0;">Opening Balance</td>
            <td style="padding: 8px 10px; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">Initial Balance Brought Forward</td>
            <td style="padding: 8px 10px; text-align: right; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{fmt_curr(0)}</td>
            <td style="padding: 8px 10px; text-align: right; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{fmt_curr(0)}</td>
            <td style="padding: 8px 10px; text-align: right; color: {value_color}; font-weight: 600; font-size: 12px;">{fmt_curr(initial_bal)}</td>
          </tr>
        """)

        transactions = data.get("transactions") or []
        if not transactions:
            rows_list.append(f"""
              <tr style="background-color: #ffffff;">
                <td colspan="6" style="padding: 18px 10px; text-align: center; color: {value_color}; font-size: 12px;">
                  No transactions recorded for this partner.
                </td>
              </tr>
            """)
        else:
            for idx, t in enumerate(transactions):
                bg_color = "#f8fafc" if (idx % 2 == 1) else "#ffffff"
                d_str = str(t.get("date") or t.get("move_date") or "")
                ref_str = str(
                    t.get("reference")
                    or t.get("move_name")
                    or t.get("name")
                    or t.get("ref")
                    or (f"MOVE-#{t.get('move_id')}" if t.get('move_id') else "-")
                )
                desc_parts = [
                    str(t.get("journal") or t.get("journal_name") or "").strip(),
                    str(t.get("account_name") or t.get("account") or "").strip(),
                ]
                desc_str = " • ".join(p for p in desc_parts if p) or str(t.get("description") or t.get("name") or t.get("transaction_type") or "-")
                deb_val = float(t.get("debit") or 0.0)
                cred_val = float(t.get("credit") or 0.0)
                bal_val = float(
                    t.get("balance")
                    if t.get("balance") is not None
                    else (t.get("cumulative_balance") or 0.0)
                )

                rows_list.append(f"""
                  <tr style="background-color: {bg_color}; border-bottom: 1px solid #e2e8f0;">
                    <td style="padding: 8px 10px; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{d_str}</td>
                    <td style="padding: 8px 10px; font-weight: 600; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{ref_str}</td>
                    <td style="padding: 8px 10px; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{desc_str}</td>
                    <td style="padding: 8px 10px; text-align: right; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{fmt_curr(deb_val)}</td>
                    <td style="padding: 8px 10px; text-align: right; color: {value_color}; font-size: 12px; border-right: 1px solid #e2e8f0;">{fmt_curr(cred_val)}</td>
                    <td style="padding: 8px 10px; text-align: right; font-weight: 600; color: {value_color}; font-size: 12px;">{fmt_curr(bal_val)}</td>
                  </tr>
                """)

        lines_html = "".join(rows_list)

        company_phone = str(inv_data.get("reporting_phone") or inv_data.get("industry_mobile") or "").strip()
        company_email = str(inv_data.get("reporting_email") or inv_data.get("industry_email") or "").strip()
        contact_parts = [company_phone, company_email]
        footer_contact_text = " | ".join(p for p in contact_parts if p)

        html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>{title_text} - {customer_name}</title>
  <style>
    @page {{
      size: A4 portrait;
      margin-top: 18mm;
      margin-bottom: 18mm;
      margin-left: 0;
      margin-right: 0;
    }}
    @page :first {{
      margin-top: 0;
      margin-bottom: 18mm;
    }}
    *, *::before, *::after {{
      box-sizing: border-box;
    }}
    html, body {{
      margin: 0;
      padding: 0;
      background: #ffffff;
      color: {value_color};
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
      font-size: 12px;
      line-height: 1.4;
      -webkit-print-color-adjust: exact !important;
      print-color-adjust: exact !important;
    }}
    .odoo-invoice-document {{
      width: 100%;
      min-height: 297mm;
      position: relative;
      background: #ffffff;
    }}
    .document-watermark {{
      position: fixed;
      top: 50%;
      left: 50%;
      width: 190px;
      max-width: 42%;
      max-height: 30%;
      object-fit: contain;
      opacity: 0.08;
      transform: translate(-50%, -50%);
      z-index: 20;
      pointer-events: none;
    }}
    .header-container {{
      position: relative;
      width: 100%;
      height: 154px;
      overflow: hidden;
    }}
    .header-bg-svg {{
      position: absolute;
      top: 0;
      left: 0;
      width: 100%;
      height: 154px;
      display: block;
      pointer-events: none;
    }}
    .header-content {{
      position: relative;
      z-index: 1;
      height: 100%;
      padding: 0 15mm;
    }}
    .header-top-row {{
      display: flex;
      justify-content: space-between;
      align-items: flex-start;
      gap: 20px;
      height: 100%;
    }}
    .company-logo-box {{
      max-width: 45%;
      height: 100%;
      display: flex;
      align-items: center;
    }}
    .company-logo {{
      max-height: 84px;
      max-width: 200px;
      object-fit: contain;
      display: block;
    }}
    .company-details-right {{
      text-align: right;
      max-width: 52%;
      padding-top: 8px;
    }}
    .company-name {{
      font-size: 13px;
      font-weight: 700;
      color: {value_color};
      line-height: 1.25;
      margin-bottom: 2px;
    }}
    .company-address-line {{
      font-size: 10px;
      color: {value_color};
      line-height: 1.2;
    }}
    .company-tax-line {{
      font-size: 9.5px;
      color: {value_color};
      line-height: 1.2;
    }}
    .header-invoice-title {{
      position: absolute;
      right: 15mm;
      bottom: 8px;
      text-align: right;
      font-size: 24px;
      font-weight: 400;
      color: {theme_color};
      letter-spacing: -0.2px;
      line-height: 1.15;
      white-space: nowrap;
    }}
    .invoice-body {{
      padding: 26px 57px 28mm 57px;
    }}
    .customer-info-left {{
      margin-bottom: 20px;
    }}
    .customer-name {{
      font-size: 14px;
      font-weight: 700;
      color: {value_color};
      margin-bottom: 3px;
    }}
    .customer-address-line {{
      font-size: 12px;
      color: {value_color};
      line-height: 1.38;
    }}
    .invoice-meta-row {{
      display: flex;
      background: {header_bg_color};
      border: 1px solid #e2e8f0;
      border-radius: 6px;
      padding: 10px 16px;
      margin-bottom: 22px;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .meta-item-date {{
      width: 50%;
    }}
    .meta-item-due {{
      width: 50%;
    }}
    .meta-item-label {{
      font-size: 12px;
      font-weight: 700;
      color: {label_color};
      margin-bottom: 3px;
    }}
    .meta-item-value {{
      font-size: 12px;
      font-weight: 400;
      color: {value_color};
    }}
    .odoo-table {{
      width: 100%;
      border-collapse: separate;
      border-spacing: 0;
      border: none;
      border-radius: 8px 8px 0 8px;
      margin-top: 10px;
      margin-bottom: 0px;
      page-break-inside: auto;
      break-inside: auto;
    }}
    .odoo-table thead {{
      display: table-header-group !important;
      background-color: {theme_color} !important;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-table thead tr {{
      background-color: {theme_color} !important;
    }}
    .odoo-table th {{
      background-color: {theme_color} !important;
      color: {table_header_color} !important;
      font-size: 12px;
      font-weight: 600;
      padding: 9px 12px;
      border: none;
      border-right: 1px solid {th_border_color};
    }}
    .odoo-table th:first-child {{
      border-top-left-radius: 8px !important;
      border-left: 1px solid #cbd5e1;
    }}
    .odoo-table th:last-child {{
      border-top-right-radius: 8px !important;
      border-right: 1px solid #cbd5e1;
    }}
    .odoo-table tbody tr {{
      border-bottom: 1px solid #e2e8f0;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-table tbody tr:nth-child(odd) {{
      background-color: #ffffff;
    }}
    .odoo-table tbody tr:nth-child(even) {{
      background-color: #f8fafc;
    }}
    .odoo-table tbody td {{
      padding: 9px 12px;
      font-size: 12px;
      color: {value_color};
      border-right: 1px solid #e2e8f0;
      border-bottom: 1px solid #e2e8f0;
      vertical-align: top;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-table tbody td:first-child {{
      border-left: 1px solid #cbd5e1;
    }}
    .odoo-table tbody td:last-child {{
      border-right: 1px solid #cbd5e1;
    }}
    .odoo-table tbody tr:last-child td {{
      border-bottom: none;
    }}
    .odoo-table tbody tr:last-child td:first-child {{
      border-bottom-left-radius: 8px !important;
    }}
    .odoo-summary-row {{
      display: flex;
      justify-content: flex-end;
      width: 100%;
      margin-top: -1px;
      margin-bottom: 25mm;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-wrapper {{
      width: 42%;
      min-width: 290px;
      max-width: 340px;
      border: 1px solid #cbd5e1;
      border-top: none;
      border-radius: 0 0 8px 8px;
      overflow: hidden;
      background: #ffffff;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table {{
      width: 100%;
      border-collapse: separate;
      border-spacing: 0;
      border: none;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table td {{
      padding: 7px 14px;
      font-size: 12px;
      border-bottom: 1px solid #e2e8f0;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table td.total-label {{
      font-weight: 600;
      color: {label_color};
      border-right: 1px solid #e2e8f0;
      text-align: left;
    }}
    .odoo-totals-table td.total-value {{
      font-weight: 500;
      color: {value_color};
      text-align: right;
      white-space: nowrap;
    }}
    .odoo-totals-table tr.total-grand-row td {{
      background-color: {theme_color} !important;
      color: {table_header_color} !important;
      padding: 9px 14px;
      font-size: 12px;
      font-weight: 600;
      border-bottom: none;
      page-break-inside: avoid !important;
      break-inside: avoid !important;
    }}
    .odoo-totals-table tr.total-grand-row td.total-label-grand {{
      color: {table_header_color} !important;
      border-right: 1px solid {th_border_color} !important;
      text-align: left;
      border-bottom-left-radius: 8px !important;
    }}
    .odoo-totals-table tr.total-grand-row td.total-value-grand {{
      color: {table_header_color} !important;
      text-align: right;
      white-space: nowrap;
      border-bottom-right-radius: 8px !important;
    }}
    .odoo-page-footer {{
      position: absolute;
      bottom: 7mm;
      left: 15mm;
      right: 15mm;
      box-sizing: border-box;
    }}
    .odoo-footer-line {{
      width: 100%;
      height: 1px;
      border-top: 1px solid #cbd5e1;
      margin-bottom: 6px;
    }}
    .odoo-footer-content {{
      display: flex;
      justify-content: space-between;
      align-items: center;
      font-size: 10.5px;
      color: {value_color};
      line-height: 1.3;
    }}
    .odoo-footer-left {{
      flex: 1;
    }}
    .odoo-footer-center {{
      flex: 2;
      text-align: center;
      white-space: nowrap;
    }}
    .odoo-footer-right {{
      flex: 1;
      text-align: right;
      white-space: nowrap;
      font-size: 10.5px;
      color: {value_color};
    }}
    @media print {{
      @page {{
        size: A4 portrait !important;
        margin-top: 18mm !important;
        margin-bottom: 8mm !important;
        margin-left: 0 !important;
        margin-right: 0 !important;
      }}
      @page :first {{
        margin-top: 0 !important;
        margin-bottom: 8mm !important;
      }}
      html, body {{
        width: 100% !important;
        height: 100% !important;
        margin: 0 !important;
        padding: 0 !important;
        background: #ffffff !important;
      }}
      .odoo-invoice-document {{
        padding: 0 !important;
        max-width: 100% !important;
        min-height: auto !important;
        margin: 0 !important;
        position: relative !important;
      }}
      .header-container {{
        height: 154px !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .header-content {{
        padding: 0 15mm !important;
        height: 100% !important;
        position: relative !important;
      }}
      .header-top-row {{
        height: 100% !important;
      }}
      .company-logo-box {{
        height: 100% !important;
        display: flex !important;
        align-items: center !important;
      }}
      .company-details-right {{
        padding-top: 8px !important;
      }}
      .company-name {{
        font-size: 13px !important;
        line-height: 1.25 !important;
      }}
      .company-address-line {{
        font-size: 10px !important;
        line-height: 1.2 !important;
      }}
      .company-tax-line {{
        font-size: 9.5px !important;
        line-height: 1.2 !important;
      }}
      .header-invoice-title {{
        position: absolute !important;
        right: 15mm !important;
        bottom: 8px !important;
        white-space: nowrap !important;
        min-width: 260px !important;
        text-align: right !important;
      }}
      .customer-info-left {{
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .invoice-body {{
        padding: 26px 15mm 20mm 15mm !important;
      }}
      .odoo-table {{
        border-collapse: separate !important;
        border-spacing: 0 !important;
        border: none !important;
        border-radius: 8px 8px 0 8px !important;
        margin-bottom: 0 !important;
        page-break-inside: auto !important;
        break-inside: auto !important;
      }}
      .odoo-table thead {{
        display: table-header-group !important;
        background-color: {theme_color} !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-table thead tr {{
        background-color: {theme_color} !important;
      }}
      .odoo-table th {{
        background-color: {theme_color} !important;
        color: {table_header_color} !important;
        border-right: 1px solid {th_border_color} !important;
      }}
      .odoo-table th:first-child {{
        border-top-left-radius: 8px !important;
        border-left: 1px solid #cbd5e1 !important;
      }}
      .odoo-table th:last-child {{
        border-top-right-radius: 8px !important;
        border-right: 1px solid #cbd5e1 !important;
      }}
      .odoo-table tbody tr, .odoo-table tr {{
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-table tbody td, .odoo-table td {{
        border-right: 1px solid #e2e8f0 !important;
        border-bottom: 1px solid #e2e8f0 !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-table tbody td:first-child, .odoo-table td:first-child {{
        border-left: 1px solid #cbd5e1 !important;
      }}
      .odoo-table tbody td:last-child, .odoo-table td:last-child {{
        border-right: 1px solid #cbd5e1 !important;
      }}
      .odoo-table tbody tr:last-child td:first-child {{
        border-bottom-left-radius: 8px !important;
      }}
      .odoo-summary-row {{
        display: flex !important;
        justify-content: flex-end !important;
        width: 100% !important;
        margin-top: -1px !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-wrapper {{
        width: 42% !important;
        min-width: 290px !important;
        max-width: 340px !important;
        border: 1px solid #cbd5e1 !important;
        border-top: none !important;
        border-radius: 0 0 8px 8px !important;
        overflow: hidden !important;
        background: #ffffff !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-table {{
        width: 100% !important;
        border-collapse: separate !important;
        border-spacing: 0 !important;
        border: none !important;
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-table td {{
        page-break-inside: avoid !important;
        break-inside: avoid !important;
      }}
      .odoo-totals-table tr.total-grand-row td {{
        background-color: {theme_color} !important;
        color: {table_header_color} !important;
      }}
      .odoo-totals-table tr.total-grand-row td.total-label-grand {{
        border-bottom-left-radius: 8px !important;
      }}
      .odoo-totals-table tr.total-grand-row td.total-value-grand {{
        border-bottom-right-radius: 8px !important;
      }}
      .odoo-page-footer {{
        position: fixed !important;
        bottom: 0mm !important;
        left: 15mm !important;
        right: 15mm !important;
        width: calc(100% - 30mm) !important;
        box-sizing: border-box !important;
      }}
      .odoo-footer-line {{
        width: 100% !important;
        height: 1px !important;
        border-top: 1px solid #cbd5e1 !important;
        margin: 0 0 6px 0 !important;
      }}
      .odoo-footer-content {{
        display: flex !important;
        justify-content: space-between !important;
        align-items: center !important;
        font-size: 10.5px !important;
        color: {value_color} !important;
      }}
      .odoo-footer-left {{
        flex: 1 !important;
      }}
      .odoo-footer-center {{
        flex: 2 !important;
        text-align: center !important;
      }}
      .odoo-footer-right {{
        flex: 1 !important;
        text-align: right !important;
      }}
      body > :not(.odoo-invoice-document) {{
        display: none !important;
      }}
      * {{
        -webkit-print-color-adjust: exact !important;
        print-color-adjust: exact !important;
      }}
    }}
  </style>
</head>
<body>
  <div class="odoo-invoice-document">
    {watermark_html}
    <div class="header-container">
      <svg class="header-bg-svg" viewBox="0 0 800 154" preserveAspectRatio="none" xmlns="http://www.w3.org/2000/svg">
        <path d="{header_path_d}" fill="{header_bg_color}" />
      </svg>
      <div class="header-content">
        <div class="header-top-row">
          <div class="company-logo-box">
            {f'<img src="{logo_url}" class="company-logo" height="84" style="max-height: 84px; max-width: 170px; height: auto; object-fit: contain;" alt="{company_name}" />' if logo_url else ''}
          </div>
          <div class="company-details-right">
            <div class="company-name">{company_name}</div>
            {''.join(f'<div class="company-address-line">{l}</div>' for l in company_address_lines)}
            {tax_lines_html}
          </div>
        </div>
        <div class="header-invoice-title">
          {title_text}
        </div>
      </div>
    </div>

    <div class="invoice-body">
      <div class="customer-info-left">
        {''.join(f'<div class="{"customer-name" if idx == 0 else "customer-address-line"}">{l}</div>' for idx, l in enumerate(customer_lines))}
      </div>

      <div class="invoice-meta-row">
        <div class="meta-item-date">
          <div class="meta-item-label">{date_col1_label}</div>
          <div class="meta-item-value">{date_col1_val}</div>
        </div>
        <div class="meta-item-due">
          <div class="meta-item-label">{date_col2_label}</div>
          <div class="meta-item-value">{date_col2_val}</div>
        </div>
      </div>

      <table class="odoo-table">
        <thead>
          <tr>
            <th style="text-align: left; width: 85px;">Date</th>
            <th style="text-align: left; width: 120px;">Reference</th>
            <th style="text-align: left;">Journal / Description</th>
            <th style="text-align: right; width: 95px;">Debit</th>
            <th style="text-align: right; width: 95px;">Credit</th>
            <th style="text-align: right; width: 110px;">Balance</th>
          </tr>
        </thead>
        <tbody>
          {lines_html}
        </tbody>
      </table>

      <div class="odoo-summary-row">
        <div class="odoo-totals-wrapper">
          <table class="odoo-totals-table">
            <tbody>
              <tr>
                <td class="total-label">Initial Balance</td>
                <td class="total-value">{fmt_curr(initial_bal)}</td>
              </tr>
              <tr>
                <td class="total-label">Total Debits</td>
                <td class="total-value">{fmt_curr(total_debit)}</td>
              </tr>
              <tr>
                <td class="total-label">Total Credits</td>
                <td class="total-value">{fmt_curr(total_credit)}</td>
              </tr>
              <tr class="total-grand-row">
                <td class="total-label-grand">Closing Balance</td>
                <td class="total-value-grand">{fmt_curr(closing_bal)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>

    <div class="odoo-page-footer">
      <div class="odoo-footer-line"></div>
      <div class="odoo-footer-content">
        <div class="odoo-footer-left"></div>
        <div class="odoo-footer-center">{footer_contact_text}</div>
        <div class="odoo-footer-right"></div>
      </div>
    </div>
  </div>
</body>
</html>"""
        return html

    @classmethod
    async def generate_overdue_statement_pdf_bytes(
        cls,
        result: dict,
        start_date: Optional[str] = None,
        end_date: Optional[str] = None,
        industry_id: Optional[int] = None,
        is_admin: bool = False,
    ) -> tuple[bytes, str]:
        """Render overdue rows inside the existing invoice document template."""
        # Reuse the shared accounting currency formatter used by other reports.
        from application.models.balance_sheet import _format_currency

        raw_invoices = result.get("data") or []
        if not isinstance(raw_invoices, list):
            raise ValueError("Overdue statement returned invalid invoice data.")
        # Overdue obligations are positive receivable residuals only; Credit
        # Journal Entries are adjustments and must not be shown or netted here.
        invoices = [
            row for row in raw_invoices
            if isinstance(row, dict) and float(row.get("outstanding_amount") or 0) > 0
        ]
        statement_date = datetime.now(timezone.utc).strftime('%Y-%m-%d')
        first_invoice = invoices[0] if invoices else {}
        partner_name = str(result.get("partner_name") or first_invoice.get("partner_name") or "Customer")
        partner_street = str(
            result.get("partner_street") or first_invoice.get("customer_street") or ""
        ).strip()
        partner_city_name = str(
            result.get("partner_city_name") or first_invoice.get("customer_city_name") or ""
        ).strip()
        partner_state_name = str(
            result.get("partner_state_name") or first_invoice.get("customer_state_name") or ""
        ).strip()
        partner_country_name = str(
            result.get("partner_country_name") or first_invoice.get("customer_country_name") or ""
        ).strip()
        station_id = (
            result.get("industry_id") or first_invoice.get("industry_id") or industry_id
        )
        station_name = str(
            result.get("industry_name")
            or first_invoice.get("industry_name")
            or "Nexora ERP"
        )
        reporting = {}
        if is_admin or station_id:
            try:
                reporting_res = await DatabaseHandler.execute_query(
                    "CALL public.get_admin_reporting($1)" if is_admin else "CALL public.get_industry_reporting($1)",
                    params=[json.dumps({
                        **({} if is_admin else {"industry_id": station_id}),
                        "image_url": filestore_url,
                    })],
                )
                reporting = reporting_res.get("data") if reporting_res.get("status") else {}
                if isinstance(reporting, list):
                    reporting = reporting[0] if reporting else {}
                while isinstance(reporting, dict) and isinstance(reporting.get("data"), dict):
                    reporting = reporting["data"]
                if not isinstance(reporting, dict) or reporting.get("status") is False or reporting.get("code") == 1:
                    raise RuntimeError("Invalid fuel station reporting configuration response.")
            except Exception:
                error_logger.exception("Failed to load branding for overdue statement PDF.")
                reporting = {}
        reporting = reporting if isinstance(reporting, dict) else {}
        table_total_bg = str(reporting.get("reporting_theme_color") or "#063bea")
        if not re.fullmatch(r"#[0-9A-Fa-f]{6}", table_total_bg):
            table_total_bg = "#063bea"
        table_total_fg = str(reporting.get("reporting_table_header_color") or "#ffffff")
        if not re.fullmatch(r"#[0-9A-Fa-f]{6}", table_total_fg):
            table_total_fg = "#ffffff"
        total = 0.0
        document_count = 0
        rows = []
        for document in invoices:
            if not isinstance(document, dict):
                continue
            document_count += 1
            # Invoice rows and Direct Journal Entry rows share this shape. The
            # amount is already a signed residual, so Credit Journal Entries
            # reduce the total instead of being displayed as positive amounts.
            amount = float(document.get("outstanding_amount") or 0)
            total += amount
            rows.append(
                f"<tr><td>{html_escape(str(document.get('invoice_date') or document.get('document_date') or '-'), quote=True)}</td>"
                f"<td>{html_escape(str(document.get('name') or document.get('document_number') or document.get('reference') or '-'), quote=True)}</td>"
                f"<td>{html_escape(str(document.get('due_date') or '-'), quote=True)}</td>"
                f'<td style="text-align:right">{html_escape(_format_currency(amount), quote=True)}</td></tr>'
            )
        if not rows:
            rows.append('<tr><td colspan="4" style="text-align:center">No overdue documents.</td></tr>')

        # Start from the same HTML used by Partner Ledger invoice previews so the
        # configured logo, watermark, curved heading, typography, and palette match.
        template_data = dict(reporting)
        template_data.update({
            "industry_name": reporting.get("industry_name") or station_name,
            "reporting_company_name": reporting.get("reporting_company_name") or station_name,
            "type": "Invoice",
            "name": "Overdue Statement",
            "mobile_user_name": partner_name,
            "customer_street": partner_street,
            "customer_city_name": partner_city_name,
            "customer_state_name": partner_state_name,
            "customer_country_name": partner_country_name,
            "move_date": start_date or "",
            "due_date": end_date or "",
            "lines": [],
            "amount_untaxed": total,
            "amount_tax": 0,
            "amount_total": total,
        })
        html_doc = cls.render_move_html(template_data, apply_reporting_colors=True)
        html_doc = re.sub(
            r'<div class="header-invoice-title">.*?</div>',
            '<div class="header-invoice-title"><span class="invoice-title-label">Overdue Statement</span></div>',
            html_doc,
            count=1,
            flags=re.DOTALL,
        )
        html_doc = re.sub(
            r'<div class="invoice-meta-row">.*?(?=<table class="odoo-table">)',
            '<div class="invoice-meta-row">'
            '<div class="meta-item-date">'
            '<div class="meta-item-label">Statement Date</div>'
            f'<div class="meta-item-value">{statement_date}</div>'
            '</div>'
            '<div class="meta-item-due">'
            '<div class="meta-item-label">Overdue Documents</div>'
            f'<div class="meta-item-value">{document_count}</div>'
            '</div>'
            '</div>',
            html_doc,
            count=1,
            flags=re.DOTALL,
        )
        overdue_table = (
            '<table class="odoo-table"><thead><tr>'
            '<th style="text-align:left">Document Date</th>'
            '<th style="text-align:left">Document Number</th>'
            '<th style="text-align:left">Due Date</th>'
            '<th style="text-align:right">Outstanding Amount</th></tr></thead><tbody>'
            f"{''.join(rows)}"
            f'<tr class="overdue-total"><td colspan="3">Total Outstanding Amount</td><td style="text-align:right">{html_escape(_format_currency(total), quote=True)}</td></tr>'
            '</tbody></table>'
        )
        html_doc = re.sub(
            r'<table class="odoo-table">.*?</table>', overdue_table, html_doc, count=1, flags=re.DOTALL
        )
        html_doc = html_doc.replace(
            '</head>',
            '<style>@media print { .odoo-summary-row { display:none !important; } '
            f'.overdue-total td {{ font-weight:600 !important; background:{table_total_bg} !important; '
            f'color:{table_total_fg} !important; }} }}</style></head>',
            1,
        )
        if _find_chrome_executable():
            try:
                pdf_bytes = await _render_pdf_with_chrome(html_doc)
            except Exception as chrome_error:
                error_logger.warning("Chrome overdue statement PDF failed (%s), switching to WeasyPrint", chrome_error)
                pdf_bytes = _render_pdf_with_weasyprint(html_doc)
        else:
            pdf_bytes = _render_pdf_with_weasyprint(html_doc)
        safe_partner = "".join(c for c in partner_name if c.isalnum() or c in ("-", "_")) or "Customer"
        return pdf_bytes, f"Overdue_Statement_{safe_partner}.pdf"

    @classmethod
    def render_partner_ledger_html_xhtml2pdf(cls, data: dict) -> str:
        """
        Renders Customer Ledger report tailored specifically for xhtml2pdf.
        Uses DejaVuSans font (for native ₹ symbol without black boxes) and HTML table layout.
        """
        _ensure_dejavu_font()
        font_family = "DejaVuSans" if _dejavu_registered else "Helvetica"
        cur_sym = "₹" if _dejavu_registered else "Rs."

        inv_data = data.get("invoice_data") or {}
        station_name = inv_data.get("industry_name") or "Nexora ERP"
        company_name = str(inv_data.get("reporting_company_name") or station_name).strip()
        theme_color = str(inv_data.get("reporting_theme_color") or "#063bea").strip()
        if not re.match(r"^#[0-9A-Fa-f]{6}$", theme_color):
            theme_color = "#063bea"

        logo_url = inv_data.get("reporting_logo_url") or None

        company_street = str(inv_data.get("reporting_street") or "").strip()
        company_city_parts = [
            str(inv_data.get("reporting_city_name") or "").strip(),
            str(inv_data.get("reporting_state_name") or "").strip(),
            str(inv_data.get("reporting_pincode") or "").strip(),
        ]
        company_city_state = ", ".join(p for p in company_city_parts if p)
        company_country = str(inv_data.get("reporting_country_name") or "").strip()

        company_address_html = "".join(
            f'<div style="font-size: 10px; color: #334155; line-height: 1.35;">{line}</div>'
            for line in [company_street, company_city_state, company_country]
            if line
        )

        title_text = "Partner Ledger"
        approx_title_width = round(len(title_text) * 12.8)
        text_start_x = max(380, 800 - 57 - approx_title_width)
        curve_end_x = text_start_x - 18
        curve_start_x = curve_end_x - 48
        curved_png_data = _generate_curved_header_png(theme_color, curve_end_x, curve_start_x)

        customer_name = str(data.get("partner_name") or inv_data.get("mobile_user_name") or "Customer").strip()
        cust_street = str(inv_data.get("customer_street") or "").strip()
        cust_city_parts = [
            str(inv_data.get("customer_city_name") or "").strip(),
            str(inv_data.get("customer_state_name") or "").strip(),
        ]
        cust_city_state = ", ".join(p for p in cust_city_parts if p)
        cust_country = str(inv_data.get("customer_country_name") or "").strip()

        customer_address_html = "".join(
            f'<div style="font-size: 10.5px; color: #475569; line-height: 1.35;">{line}</div>'
            for line in [cust_street, cust_city_state, cust_country]
            if line
        )

        statement_date = str(inv_data.get("move_date") or "")
        start_date = data.get("start_date")
        end_date = data.get("end_date")
        if start_date and end_date:
            date_col1_label = "From Date"
            date_col1_val = str(start_date)
            date_col2_label = "To Date"
            date_col2_val = str(end_date)
        elif start_date:
            date_col1_label = "From Date"
            date_col1_val = str(start_date)
            date_col2_label = "To Date"
            date_col2_val = "-"
        elif end_date:
            date_col1_label = "Statement Date"
            date_col1_val = statement_date or "-"
            date_col2_label = "To Date"
            date_col2_val = str(end_date)
        else:
            date_col1_label = "Statement Date"
            date_col1_val = statement_date or "All Time"
            date_col2_label = "Statement Period"
            date_col2_val = "All Time"

        def fmt_curr(val: Optional[float]) -> str:
            if val is None or abs(val) < 0.001:
                return f"{cur_sym} 0.00"
            if val < 0:
                return f"-{cur_sym} {abs(val):,.2f}"
            return f"{cur_sym} {val:,.2f}"

        initial_bal = data.get("initial_balance", 0.0)
        total_debit = data.get("total_debit", 0.0)
        total_credit = data.get("total_credit", 0.0)
        closing_bal = data.get("closing_balance", 0.0)

        rows_list = []
        rows_list.append(f"""
          <tr style="background-color: #f1f5f9;">
            <td style="padding: 6px 8px; font-size: 9.5px; color: #475569;">-</td>
            <td style="padding: 6px 8px; font-size: 9.5px; font-weight: bold; color: #0f172a;">Opening Balance</td>
            <td style="padding: 6px 8px; font-size: 9.5px; color: #64748b;">Initial Balance Brought Forward</td>
            <td style="padding: 6px 8px; font-size: 9.5px; text-align: right; color: #64748b;">{fmt_curr(0)}</td>
            <td style="padding: 6px 8px; font-size: 9.5px; text-align: right; color: #64748b;">{fmt_curr(0)}</td>
            <td style="padding: 6px 8px; font-size: 9.5px; font-weight: bold; text-align: right; color: #0f172a;">{fmt_curr(initial_bal)}</td>
          </tr>
        """)

        transactions = data.get("transactions") or []
        if not transactions:
            rows_list.append(f"""
              <tr style="background-color: #ffffff;">
                <td colspan="6" style="padding: 14px 8px; text-align: center; font-size: 10px; color: #64748b;">
                  No transactions recorded for this partner.
                </td>
              </tr>
            """)
        else:
            for idx, t in enumerate(transactions):
                bg_color = "#f8fafc" if (idx % 2 == 1) else "#ffffff"
                d_str = str(t.get("date") or t.get("move_date") or "")
                ref_str = str(
                    t.get("reference")
                    or t.get("move_name")
                    or t.get("name")
                    or t.get("ref")
                    or (f"MOVE-#{t.get('move_id')}" if t.get('move_id') else "-")
                )
                desc_parts = [
                    str(t.get("journal") or t.get("journal_name") or "").strip(),
                    str(t.get("account_name") or t.get("account") or "").strip(),
                ]
                desc_str = " • ".join(p for p in desc_parts if p) or str(t.get("description") or t.get("name") or t.get("transaction_type") or "-")
                deb_val = float(t.get("debit") or 0.0)
                cred_val = float(t.get("credit") or 0.0)
                bal_val = float(
                    t.get("balance")
                    if t.get("balance") is not None
                    else (t.get("cumulative_balance") or 0.0)
                )

                rows_list.append(f"""
                  <tr style="background-color: {bg_color}; border-bottom: 1px solid #e2e8f0;">
                    <td style="padding: 5px 8px; font-size: 9.5px; color: #334155;">{d_str}</td>
                    <td style="padding: 5px 8px; font-size: 9.5px; font-weight: bold; color: #0f172a;">{ref_str}</td>
                    <td style="padding: 5px 8px; font-size: 9.5px; color: #475569;">{desc_str}</td>
                    <td style="padding: 5px 8px; font-size: 9.5px; text-align: right; color: #0f172a;">{fmt_curr(deb_val)}</td>
                    <td style="padding: 5px 8px; font-size: 9.5px; text-align: right; color: #0f172a;">{fmt_curr(cred_val)}</td>
                    <td style="padding: 5px 8px; font-size: 9.5px; font-weight: bold; text-align: right; color: #0f172a;">{fmt_curr(bal_val)}</td>
                  </tr>
                """)

        lines_html = "".join(rows_list)

        company_phone = str(inv_data.get("reporting_phone") or inv_data.get("industry_mobile") or "").strip()
        company_email = str(inv_data.get("reporting_email") or inv_data.get("industry_email") or "").strip()
        contact_parts = [company_phone, company_email]
        footer_contact_text = " | ".join(p for p in contact_parts if p)

        clean = theme_color.lstrip("#")
        r = int(clean[0:2], 16)
        g = int(clean[2:4], 16)
        b = int(clean[4:6], 16)
        r_tint = round(r * 0.08 + 255 * 0.92)
        g_tint = round(g * 0.08 + 255 * 0.92)
        b_tint = round(b * 0.08 + 255 * 0.92)
        header_bg_color = f"#{r_tint:02x}{g_tint:02x}{b_tint:02x}"
        theme_text_color = "#ffffff" if (0.299 * r + 0.587 * g + 0.114 * b) < 160 else "#0f172a"

        html = f"""<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <style>
    @page {{
      size: a4 portrait;
      margin: 0mm;
      @bottom-center {{
        content: "";
      }}
    }}
    body {{
      font-family: "{font_family}", sans-serif;
      font-size: 11px;
      color: #0f172a;
      margin: 0;
      padding: 0;
    }}
    .header-table {{
      width: 100%;
      height: 148px;
      background-image: url("{curved_png_data}");
      background-repeat: no-repeat;
    }}
  </style>
</head>
<body>
  <!-- Curved Header -->
  <table class="header-table" cellpadding="0" cellspacing="0" style="margin-bottom: 18px;">
    <tr>
      <td style="width: 48%; padding-left: 20px; padding-top: 15px; vertical-align: top;">
        {f'<img src="{logo_url}" height="70" style="max-height: 70px; max-width: 150px;" />' if logo_url else ''}
      </td>
      <td style="width: 52%; padding-right: 20px; padding-top: 15px; text-align: right; vertical-align: top;">
        <div style="font-size: 13px; font-weight: bold; color: #0f172a; margin-bottom: 2px;">{company_name}</div>
        {company_address_html}
      </td>
    </tr>
    <tr>
      <td style="padding-left: 20px; padding-bottom: 10px; vertical-align: bottom;"></td>
      <td style="padding-right: 20px; padding-bottom: 10px; text-align: right; vertical-align: bottom;">
        <div style="font-size: 21px; font-weight: bold; color: {theme_color};">
          {title_text}
        </div>
      </td>
    </tr>
  </table>

  <!-- Partner Meta -->
  <table style="width: 100%; margin-bottom: 12px; padding-left: 20px; padding-right: 20px;">
    <tr>
      <td style="vertical-align: top;">
        <div style="font-size: 12.5px; font-weight: bold; color: #0f172a; margin-bottom: 2px;">{customer_name}</div>
        {customer_address_html}
      </td>
    </tr>
  </table>

  <!-- Statement Dates Metadata (Matches clean Invoice Date / Due Date layout) -->
  <div style="margin-bottom: 20px; padding-left: 20px; padding-right: 20px;">
    <table style="width: 100%;">
      <tr>
        <td style="width: 52%; vertical-align: top;">
          <div style="font-size: 10.5px; font-weight: bold; color: #0f172a; margin-bottom: 2px;">{date_col1_label}</div>
          <div style="font-size: 10.5px; color: #475569;">{date_col1_val}</div>
        </td>
        <td style="width: 48%; vertical-align: top;">
          <div style="font-size: 10.5px; font-weight: bold; color: #0f172a; margin-bottom: 2px;">{date_col2_label}</div>
          <div style="font-size: 10.5px; color: #475569;">{date_col2_val}</div>
        </td>
      </tr>
    </table>
  </div>

  <!-- Transactions Table -->
  <div style="padding-left: 20px; padding-right: 20px;">
    <table style="width: 100%; margin-bottom: 16px; border-collapse: collapse;">
      <thead>
        <tr style="background-color: {theme_color};">
          <th style="padding: 6px 8px; text-align: left; font-size: 10px; font-weight: bold; color: {theme_text_color}; width: 75px;">Date</th>
          <th style="padding: 6px 8px; text-align: left; font-size: 10px; font-weight: bold; color: {theme_text_color}; width: 105px;">Reference</th>
          <th style="padding: 6px 8px; text-align: left; font-size: 10px; font-weight: bold; color: {theme_text_color};">Journal / Description</th>
          <th style="padding: 6px 8px; text-align: right; width: 85px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Debit</th>
          <th style="padding: 6px 8px; text-align: right; width: 85px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Credit</th>
          <th style="padding: 6px 8px; text-align: right; width: 95px; font-size: 10px; font-weight: bold; color: {theme_text_color};">Balance</th>
        </tr>
      </thead>
      <tbody>
        {lines_html}
      </tbody>
    </table>

    <!-- Summary Block -->
    <table style="width: 100%; margin-top: 10px;">
      <tr>
        <td style="width: 48%;"></td>
        <td style="width: 52%;">
          <table style="width: 100%; border-collapse: collapse;">
            <tr>
              <td style="padding: 3px 6px; font-size: 10px; color: #475569;">Initial Balance</td>
              <td style="padding: 3px 6px; font-size: 10px; text-align: right; color: #0f172a;">{fmt_curr(initial_bal)}</td>
            </tr>
            <tr>
              <td style="padding: 3px 6px; font-size: 10px; color: #475569;">Total Debits</td>
              <td style="padding: 3px 6px; font-size: 10px; text-align: right; color: #0f172a;">{fmt_curr(total_debit)}</td>
            </tr>
            <tr>
              <td style="padding: 3px 6px; font-size: 10px; color: #475569;">Total Credits</td>
              <td style="padding: 3px 6px; font-size: 10px; text-align: right; color: #0f172a;">{fmt_curr(total_credit)}</td>
            </tr>
            <tr style="background-color: {theme_color}; font-weight: bold;">
              <td style="padding: 6px 8px; font-size: 11px; color: {theme_text_color};">Closing Balance</td>
              <td style="padding: 6px 8px; font-size: 11px; text-align: right; color: {theme_text_color};">{fmt_curr(closing_bal)}</td>
            </tr>
          </table>
        </td>
      </tr>
    </table>
  </div>

  <!-- Footer Line -->
  <div style="position: fixed; bottom: 5mm; left: 15mm; right: 15mm; border-top: 1px solid #cbd5e1;"></div>
</body>
</html>"""
        return html

    @classmethod
    async def generate_account_move_pdf_bytes(cls, move_id: int, is_admin: bool = False) -> tuple[bytes, str]:
        """
        Generates official PDF bytes for an Account Move (Customer Invoice or Vendor Bill).
        Returns (pdf_bytes, filename).
        """
        data = await cls.get_move_data(move_id)
        if not data:
            raise ValueError(f"Could not load account move data for #{move_id}")

        industry_id = data.get("industry_id")
        if is_admin or industry_id:
            try:
                reporting_res = await DatabaseHandler.execute_query(
                    "CALL public.get_admin_reporting($1)" if is_admin else "CALL public.get_industry_reporting($1)",
                    params=[json.dumps({
                        **({} if is_admin else {"industry_id": industry_id}),
                        "image_url": filestore_url,
                    })],
                )
                if reporting_res.get("status"):
                    reporting_data = reporting_res.get("data")
                    if isinstance(reporting_data, list) and reporting_data:
                        reporting_data = reporting_data[0]
                    while isinstance(reporting_data, dict) and isinstance(reporting_data.get("data"), dict):
                        reporting_data = reporting_data["data"]
                    if isinstance(reporting_data, dict):
                        reporting_fields = (
                            "reporting_theme_color", "reporting_label_color", "reporting_value_color",
                            "reporting_table_header_color", "reporting_watermark_logo_id",
                            "reporting_watermark_logo_url", "reporting_logo_id", "reporting_logo_url",
                        )
                        for field in reporting_fields:
                            data[field] = reporting_data.get(field)
                        if is_admin:
                            company_name = reporting_data.get("reporting_company_name") or "Nexora ERP"
                            data.update({
                                "reporting_company_name": company_name,
                                "industry_name": company_name,
                                "reporting_phone": reporting_data.get("reporting_phone"),
                                "industry_mobile": reporting_data.get("reporting_phone"),
                                "reporting_email": reporting_data.get("reporting_email"),
                                "reporting_gst_number": reporting_data.get("reporting_gst_number"),
                                "reporting_vat_number": reporting_data.get("reporting_vat_number"),
                                "reporting_cin_number": reporting_data.get("reporting_cin_number"),
                                "reporting_street": reporting_data.get("reporting_street"),
                                "reporting_city_name": reporting_data.get("reporting_city_name"),
                                "reporting_state_name": reporting_data.get("reporting_state_name"),
                                "reporting_country_name": reporting_data.get("reporting_country_name"),
                                "reporting_pincode": reporting_data.get("reporting_pincode"),
                            })
            except Exception:
                error_logger.exception(
                    "Failed to fetch reporting configuration for account move PDF, move_id=%s, industry_id=%s",
                    move_id,
                    industry_id,
                )

        move_type = str(data.get("type") or "Invoice").strip().title()
        if move_type not in ("Invoice", "Bill"):
            move_type = "Invoice"
        doc_prefix = "INV" if move_type == "Invoice" else "BILL"
        inv_name = data.get("name") or f"{doc_prefix}_{move_id}"
        clean_name = "".join(c for c in inv_name if c.isalnum() or c in ("-", "_")).strip()
        filename = f"{clean_name}.pdf"

        # 1. Primary: headless Chrome if available
        chrome_bin = _find_chrome_executable()
        if chrome_bin:
            try:
                html_chrome = cls.render_move_html(data, apply_reporting_colors=True)
                pdf_bytes = await _render_pdf_with_chrome(html_chrome)
                return pdf_bytes, filename
            except Exception as e:
                error_logger.warning("Chrome PDF generation failed (%s), switching to WeasyPrint", str(e))

        # 2. Modern WeasyPrint (pure HTML5 + CSS + SVG with native ₹ and true fonts)
        html_doc = cls.render_move_html(data, apply_reporting_colors=True)
        pdf_bytes = _render_pdf_with_weasyprint(html_doc)
        return pdf_bytes, filename

    @classmethod
    async def generate_account_payment_pdf_bytes(
        cls,
        payment_id: int,
        authorized_industry_id: Optional[int] = None,
        is_super_user: bool = False,
        is_admin: bool = False,
    ) -> tuple[bytes, str]:
        """Generate a payment PDF using the shared payment receipt template."""
        payment_data = await cls.get_payment_data(payment_id)
        if not payment_data:
            raise LookupError(f"Payment #{payment_id} was not found.")

        payment_industry_id = payment_data.get("industry_id")
        if not is_admin and not is_super_user and (
            authorized_industry_id is None
            or str(payment_industry_id) != str(authorized_industry_id)
        ):
            raise PermissionError("Access denied for this payment.")

        move_data = {}
        payment_move_id = payment_data.get("move_id")
        if payment_move_id:
            move_data = await cls.get_move_data(int(payment_move_id)) or {}

        # The payment form provides a useful fallback for draft/legacy payments
        # that do not yet have a linked account move.
        move_data["industry_id"] = move_data.get("industry_id") or payment_industry_id
        move_data["industry_name"] = move_data.get("industry_name") or payment_data.get("industry_name")
        reporting_industry_id = payment_industry_id or move_data.get("industry_id")
        if is_admin or reporting_industry_id:
            try:
                reporting_res = await DatabaseHandler.execute_query(
                    "CALL public.get_admin_reporting($1)" if is_admin else "CALL public.get_industry_reporting($1)",
                    params=[json.dumps({
                        **({} if is_admin else {"industry_id": reporting_industry_id}),
                        "image_url": filestore_url,
                    })],
                )
                if reporting_res.get("status"):
                    reporting_data = reporting_res.get("data")
                    if isinstance(reporting_data, list) and reporting_data:
                        reporting_data = reporting_data[0]
                    while isinstance(reporting_data, dict) and isinstance(reporting_data.get("data"), dict):
                        reporting_data = reporting_data["data"]
                    if isinstance(reporting_data, dict) and reporting_data.get("status") is not False and reporting_data.get("code") != 1:
                        reporting_fields = (
                            "reporting_company_name", "reporting_phone", "reporting_email",
                            "reporting_gst_number", "reporting_vat_number", "reporting_cin_number",
                            "reporting_logo_url", "reporting_watermark_logo_url", "reporting_theme_color",
                            "reporting_label_color", "reporting_value_color", "reporting_table_header_color",
                            "reporting_street", "reporting_city_name", "reporting_state_name",
                            "reporting_country_name", "reporting_pincode",
                        )
                        for field in reporting_fields:
                            if reporting_data.get(field) is not None:
                                move_data[field] = reporting_data[field]
                        if reporting_data.get("reporting_company_name"):
                            move_data["industry_name"] = reporting_data["reporting_company_name"]
                        if is_admin:
                            move_data.update({
                                "industry_name": reporting_data.get("reporting_company_name") or "Nexora ERP",
                                "industry_mobile": reporting_data.get("reporting_phone"),
                            })
            except Exception:
                error_logger.exception(
                    "Failed to fetch reporting configuration for payment PDF, payment_id=%s, is_admin=%s, industry_id=%s",
                    payment_id,
                    is_admin,
                    reporting_industry_id,
                )

        payment_name = str(payment_data.get("name") or f"PAY-{payment_id}")
        clean_name = "".join(char for char in payment_name if char.isalnum() or char in ("-", "_")).strip()
        filename = f"Payment_{clean_name or payment_id}.pdf"
        html_doc = cls.render_payment_html(move_data, payment_data, apply_reporting_colors=True)
        page_top_margin_rule = "@page :first { margin-top: 0 !important; }"
        print_overrides = "<style>" + page_top_margin_rule + """
          @media print {
            *, *::before, *::after {
              -webkit-print-color-adjust: exact !important;
              print-color-adjust: exact !important;
            }
          }
        </style>"""
        html_doc = html_doc.replace("</head>", f"{print_overrides}</head>", 1)

        if _find_chrome_executable():
            try:
                return await _render_pdf_with_chrome(html_doc), filename
            except Exception as chrome_error:
                error_logger.warning(
                    "Chrome PDF generation failed for payment_id=%s (%s), switching to WeasyPrint",
                    payment_id,
                    str(chrome_error),
                )
        return _render_pdf_with_weasyprint(html_doc), filename

    @classmethod
    async def generate_partner_ledger_pdf_bytes(
        cls,
        move_id: int,
        partner_id: Optional[int] = None,
        auth_user_id: Optional[int] = None,
        industry_id: Optional[int] = None,
        start_date: Optional[str] = None,
        end_date: Optional[str] = None,
        user_id: Optional[int] = None,
    ) -> tuple[bytes, str]:
        """
        Generates official PDF bytes for Customer Ledger report using WeasyPrint.
        Returns (pdf_bytes, filename).
        """
        effective_partner_id = partner_id if partner_id is not None else user_id
        data = await cls.get_partner_ledger_data(
            move_id=move_id,
            partner_id=effective_partner_id,
            auth_user_id=auth_user_id,
            industry_id=industry_id,
            start_date=start_date,
            end_date=end_date,
        )
        if not data:
            raise ValueError(f"Could not load ledger data for invoice #{move_id}")

        invoice_data = data.get("invoice_data") or {}
        reporting_industry_id = invoice_data.get("industry_id") or industry_id
        if reporting_industry_id:
            try:
                reporting_res = await DatabaseHandler.execute_query(
                    "CALL public.get_industry_reporting($1)",
                    params=[json.dumps({
                        "industry_id": reporting_industry_id,
                        "image_url": filestore_url,
                    })],
                )
                if reporting_res.get("status"):
                    reporting_data = reporting_res.get("data")
                    if isinstance(reporting_data, list) and reporting_data:
                        reporting_data = reporting_data[0]
                    while isinstance(reporting_data, dict) and isinstance(reporting_data.get("data"), dict):
                        reporting_data = reporting_data["data"]
                    if isinstance(reporting_data, dict) and reporting_data.get("status") is not False and reporting_data.get("code") != 1:
                        for field in (
                            "reporting_theme_color",
                            "reporting_label_color",
                            "reporting_value_color",
                            "reporting_table_header_color",
                            "reporting_watermark_logo_url",
                        ):
                            data["invoice_data"][field] = reporting_data.get(field) or invoice_data.get(field)
            except Exception:
                error_logger.exception(
                    "Failed to fetch reporting configuration for Partner Ledger PDF, move_id=%s, industry_id=%s",
                    move_id,
                    reporting_industry_id,
                )

        partner_name = data.get("partner_name") or "Partner"
        clean_cust = "".join(c for c in partner_name if c.isalnum() or c in ("-", "_")).strip() or "Partner"
        filename = f"Partner_Ledger_{clean_cust}.pdf"

        # 1. Primary: headless Chrome if available
        chrome_bin = _find_chrome_executable()
        if chrome_bin:
            try:
                html_chrome = cls.render_partner_ledger_html(data)
                pdf_bytes = await _render_pdf_with_chrome(html_chrome)
                return pdf_bytes, filename
            except Exception as e:
                error_logger.warning("Chrome PDF generation failed (%s), switching to WeasyPrint", str(e))

        # 2. Modern WeasyPrint (pure HTML5 + CSS + SVG with native ₹ and true fonts)
        html_doc = cls.render_partner_ledger_html(data)
        pdf_bytes = _render_pdf_with_weasyprint(html_doc)
        return pdf_bytes, filename

    @classmethod
    async def generate_filtered_partner_ledger_pdf_bytes(
        cls,
        *,
        partner_id: int,
        auth_user_id: int,
        industry_ids: List[int],
        context_industry_id: int,
        start_date: Optional[str] = None,
        end_date: Optional[str] = None,
        account_classifications: Optional[List[str]] = None,
        include_draft: bool = False,
        is_admin: bool = False,
    ) -> tuple[bytes, str]:
        """Generate a one-partner PDF from the same filtered ledger procedure as the report API."""
        report_payload = (
            {"partner_ids": [partner_id], "include_draft": include_draft}
            if is_admin else {
                "user_id": auth_user_id,
                "industry_ids": industry_ids,
                "partner_ids": [partner_id],
                "include_draft": include_draft,
            }
        )
        if start_date is not None:
            report_payload["start_date"] = start_date
            report_payload["end_date"] = end_date
        if account_classifications is not None:
            report_payload["account_classifications"] = account_classifications

        ledger_res = await DatabaseHandler.execute_query(
            "CALL public.get_admin_partner_ledger($1)" if is_admin else "CALL public.get_partner_ledger($1)",
            params=[json.dumps(report_payload)],
        )
        if not ledger_res.get("status") or not isinstance(ledger_res.get("data"), dict):
            raise RuntimeError(ledger_res.get("message") or "Unable to retrieve Partner Ledger data.")
        ledger_result = ledger_res["data"]
        if ledger_result.get("status") is False or ledger_result.get("code") == 1:
            message = ledger_result.get("message") or "Unable to retrieve Partner Ledger data."
            if "not assigned" in message.lower() or "do not belong" in message.lower():
                raise PermissionError(message)
            raise ValueError(message)

        partner_rows = ledger_result.get("data")
        if not isinstance(partner_rows, list):
            raise RuntimeError("Partner Ledger returned an invalid response.")
        partner_entry = next(
            (
                row for row in partner_rows
                if isinstance(row, dict) and int(row.get("partner_id") or 0) == partner_id
            ),
            None,
        )
        if not partner_entry:
            raise LookupError("No Partner Ledger data was found for the selected partner and filters.")

        partner_res = await DatabaseHandler.execute_query(
            """SELECT mu.id, mu.name, mu.street, mu.email, mu.mobile_number,
                      c.name AS city_name, s.name AS state_name, cn.name AS country_name
               FROM public.mobile_users mu
               LEFT JOIN public.city_master c ON c.id = mu.city_id
               LEFT JOIN public.state_master s ON s.id = mu.state_id
               LEFT JOIN public.country_master cn ON cn.id = mu.country_id
               WHERE mu.id = $1 LIMIT 1;""",
            params=[partner_id],
        )
        partner_rows_meta = partner_res.get("data") if partner_res.get("status") else None
        if isinstance(partner_rows_meta, dict):
            partner_meta = partner_rows_meta
        elif isinstance(partner_rows_meta, list) and partner_rows_meta:
            partner_meta = partner_rows_meta[0]
        else:
            raise LookupError("Selected partner was not found.")

        station_res = await DatabaseHandler.execute_query(
            "CALL public.get_admin_reporting($1)" if is_admin else "CALL public.get_industry_reporting($1)",
            params=[json.dumps(
                {"image_url": filestore_url} if is_admin else
                {"industry_id": context_industry_id, "image_url": filestore_url}
            )],
        )
        station_result = station_res.get("data") if station_res.get("status") else None
        if isinstance(station_result, list) and station_result and isinstance(station_result[0], dict):
            station_result = station_result[0]
        while isinstance(station_result, dict) and isinstance(station_result.get("data"), dict):
            station_result = station_result["data"]
        if not isinstance(station_result, dict) or station_result.get("status") is False or station_result.get("code") == 1:
            raise RuntimeError("Unable to load Partner Ledger company details.")
        station_data = station_result

        if is_admin:
            admin_company_name = station_data.get("reporting_company_name") or "Nexora ERP"

        invoice_data = dict(station_data)
        invoice_data.update({
            "industry_name": station_data.get("industry_name") or "Nexora ERP",
            "mobile_user_name": partner_meta.get("name") or partner_entry.get("partner_name"),
            "customer_street": partner_meta.get("street"),
            "customer_city_name": partner_meta.get("city_name"),
            "customer_state_name": partner_meta.get("state_name"),
            "customer_country_name": partner_meta.get("country_name"),
        })
        if is_admin:
            invoice_data.update({
                "reporting_company_name": admin_company_name,
                "industry_name": admin_company_name,
                "reporting_logo_url": station_data.get("reporting_logo_url"),
                "reporting_watermark_logo_url": station_data.get("reporting_watermark_logo_url"),
                "reporting_theme_color": station_data.get("reporting_theme_color"),
                "reporting_label_color": station_data.get("reporting_label_color"),
                "reporting_value_color": station_data.get("reporting_value_color"),
                "reporting_table_header_color": station_data.get("reporting_table_header_color"),
                "reporting_street": station_data.get("reporting_street"),
                "reporting_city_name": station_data.get("reporting_city_name"),
                "reporting_state_name": station_data.get("reporting_state_name"),
                "reporting_country_name": station_data.get("reporting_country_name"),
                "reporting_pincode": station_data.get("reporting_pincode"),
                "reporting_gst_number": station_data.get("reporting_gst_number"),
                "reporting_vat_number": station_data.get("reporting_vat_number"),
                "reporting_cin_number": station_data.get("reporting_cin_number"),
            })
        subtotal = partner_entry.get("subtotal") or {}
        ledger_data = {
            "invoice_data": invoice_data,
            "partner_name": partner_entry.get("partner_name") or partner_meta.get("name") or "Partner",
            "partner_id": partner_id,
            "partner_type": "vendor" if partner_meta.get("is_fuel_vendor") else "customer",
            "initial_balance": partner_entry.get("initial_balance", subtotal.get("initial_balance", 0.0)),
            "total_debit": subtotal.get("total_debit", 0.0),
            "total_credit": subtotal.get("total_credit", 0.0),
            "closing_balance": subtotal.get("closing_balance", subtotal.get("balance", 0.0)),
            "transactions": partner_entry.get("transactions") or [],
            "start_date": start_date,
            "end_date": end_date,
        }

        partner_name = ledger_data["partner_name"]
        clean_name = "".join(char for char in partner_name if char.isalnum() or char in ("-", "_")).strip() or "Partner"
        filename = f"Partner_Ledger_{clean_name}.pdf"
        html_doc = cls.render_partner_ledger_html(ledger_data)

        if _find_chrome_executable():
            try:
                pdf_bytes = await _render_pdf_with_chrome(html_doc)
                return pdf_bytes, filename
            except Exception as chrome_error:
                error_logger.warning(
                    "Chrome PDF generation failed for filtered Partner Ledger (%s), switching to WeasyPrint",
                    str(chrome_error),
                )
        pdf_bytes = _render_pdf_with_weasyprint(html_doc)
        return pdf_bytes, filename

    # Compatibility aliases
    generate_invoice_pdf_bytes = generate_account_move_pdf_bytes
    get_invoice_data = get_move_data


async def _get_partner_ledger_preview_move(move_id: int, auth_data: dict, is_admin: bool = False) -> tuple[Optional[dict], int]:
    """Fetch an accessible move header through the dedicated PostgreSQL procedure."""
    payload = {
        'move_id': move_id,
        'industry_id': auth_data.get('industry_id'),
        'user_id': auth_data.get('user_id') or auth_data.get('id'),
        'is_admin': bool(is_admin),
    }
    result = await DatabaseHandler.execute_query(
        "CALL public.get_partner_ledger_preview_move($1)",
        params=[json.dumps(payload)],
    )
    if not result.get('status'):
        raise RuntimeError(result.get('message') or 'Unable to validate transaction access.')

    procedure_data = result.get('data')
    if not isinstance(procedure_data, dict):
        raise RuntimeError('Partner Ledger preview procedure returned an invalid response.')
    if not procedure_data.get('status') and procedure_data.get('access_status') not in {400, 403, 404}:
        raise RuntimeError(procedure_data.get('message') or 'Unable to validate transaction access.')

    access_status = procedure_data.get('access_status', 500)
    move_row = procedure_data.get('data')
    if access_status == 200 and isinstance(move_row, dict):
        return move_row, 200
    return None, access_status if access_status in {400, 403, 404} else 500


async def _generate_partner_ledger_transaction_preview(
    move_id: int,
    auth_data: dict,
    is_admin: bool = False,
    apply_reporting_colors: bool = False,
):
    if is_admin and not auth_data.get('admin_manage_subscription'):
        return JSONResponse(status_code=403, content={
            'success': False, 'message': 'Access denied.', 'data': None,
        })

    try:
        move_row, access_status = await _get_partner_ledger_preview_move(move_id, auth_data, is_admin)
    except Exception:
        error_logger.exception('Failed to validate Partner Ledger preview access for move_id=%s', move_id)
        return JSONResponse(status_code=500, content={
            'success': False,
            'message': 'Unable to validate transaction access.',
            'data': None,
        })
    if move_row is None:
        message = 'Access denied for this transaction.' if access_status == 403 else 'Transaction not found.'
        return JSONResponse(status_code=access_status, content={
            'success': False,
            'message': message,
            'data': None,
        })

    try:
        move_data = await AccountMovePdfService.get_move_data(move_id)
        if not move_data or not isinstance(move_data, dict):
            return JSONResponse(status_code=404, content={
                'success': False, 'message': 'Transaction not found.', 'data': None,
            })

        def normalize_transaction_type(value):
            normalized = str(value or '').strip().lower()
            if normalized in {'invoice', 'customer invoice', 'customer invoices', 'out_invoice'}:
                return 'invoice'
            if normalized in {'bill', 'vendor bill', 'vendor bills', 'in_invoice'}:
                return 'bill'
            if normalized in {'payment', 'customer payment', 'vendor payment', 'customer_payment', 'vendor_payment'}:
                return 'payment'
            if normalized in {'entry', 'journal entry', 'journal entries', 'journal_entry', 'manual_journal_entry'}:
                return 'journal_entry'
            return None

        move_row_type = normalize_transaction_type(move_row.get('transaction_type'))
        move_data_type_value = move_data.get('type') or move_data.get('type_name')
        payment_data = None
        if move_row_type == 'payment':
            payment_id = move_row.get('payment_id')
            if payment_id:
                payment_data = await AccountMovePdfService.get_payment_data(int(payment_id))
            payment_move_id = payment_data.get('move_id') if isinstance(payment_data, dict) else None
            header_type = str(move_data_type_value or '').strip().lower()
            is_journal_entry = header_type in {'journal entry', 'entry'}
            move_data_type = (
                'payment'
                if is_journal_entry and payment_data and str(payment_move_id) == str(move_id)
                else None
            )
        else:
            move_data_type = normalize_transaction_type(move_data_type_value)

        if move_row_type is None:
            return JSONResponse(status_code=400, content={
                'success': False,
                'message': f"Unsupported or unavailable transaction type: {move_data_type_value or move_row.get('transaction_type') or 'unknown'}.",
                'data': None,
            })
        if move_data_type is None or move_row_type != move_data_type:
            error_logger.error(
                'Partner Ledger preview transaction type mismatch for move_id=%s: access lookup=%s, move data=%s',
                move_id,
                move_row_type,
                move_data_type or move_data_type_value or 'matching payment record unavailable',
            )
            return JSONResponse(status_code=409, content={
                'success': False,
                'message': 'Transaction type changed or is inconsistent. Please refresh and try again.',
                'data': None,
            })

        transaction_type = move_row_type
        if not is_admin:
            is_super_user = bool(auth_data.get('is_super_user'))
            if transaction_type == 'invoice':
                allowed = is_super_user or auth_data.get('client_manage_invoices') or auth_data.get('client_create_invoice')
            elif transaction_type == 'bill':
                allowed = is_super_user or auth_data.get('client_manage_bills') or auth_data.get('client_create_bill')
            elif transaction_type == 'payment':
                allowed = is_super_user or auth_data.get('client_manage_payments') or auth_data.get('client_view_payments')
            else:
                allowed = is_super_user or any(auth_data.get(permission) for permission in (
                    'client_manage_invoices', 'client_create_invoice',
                    'client_view_all_invoices', 'client_view_own_invoices',
                    'client_manage_bills', 'client_create_bill',
                    'client_view_all_bills', 'client_view_own_bills',
                    'client_manage_payments', 'client_view_payments',
                    'client_manage_debit_invoice', 'client_create_debit_invoice',
                    'client_view_all_debit_invoice', 'client_view_own_debit_invoice',
                ))
            if not allowed:
                return JSONResponse(status_code=403, content={
                    'success': False, 'message': 'Access denied.', 'data': None,
                })

        use_reporting_colors = apply_reporting_colors or is_admin
        if use_reporting_colors and transaction_type in {'invoice', 'bill', 'payment', 'journal_entry'}:
            try:
                if is_admin:
                    reporting_res = await DatabaseHandler.execute_query(
                        "CALL public.get_admin_reporting($1)",
                        params=[json.dumps({'image_url': filestore_url})],
                    )
                else:
                    industry_id = move_data.get('industry_id')
                    reporting_res = await DatabaseHandler.execute_query(
                        "CALL public.get_industry_reporting($1)",
                        params=[json.dumps({
                            'industry_id': industry_id,
                            'image_url': filestore_url,
                        })],
                    ) if industry_id else {'status': False, 'message': 'Fuel station context is missing.'}

                if not reporting_res.get('status'):
                    raise RuntimeError(reporting_res.get('message') or 'Unable to load reporting configuration.')

                reporting_data = reporting_res.get('data')
                if isinstance(reporting_data, list) and reporting_data:
                    reporting_data = reporting_data[0]
                while isinstance(reporting_data, dict) and isinstance(reporting_data.get('data'), dict):
                    reporting_data = reporting_data['data']
                if not isinstance(reporting_data, dict) or reporting_data.get('status') is False or reporting_data.get('code') == 1:
                    raise RuntimeError(reporting_data.get('message') if isinstance(reporting_data, dict) else 'Invalid reporting configuration response.')

                if is_admin:
                    admin_company_name = reporting_data.get('reporting_company_name') or 'Nexora ERP'
                    admin_phone = reporting_data.get('reporting_phone') or ''
                    admin_email = reporting_data.get('reporting_email') or ''
                    admin_gst = reporting_data.get('reporting_gst_number') or ''
                    admin_vat = reporting_data.get('reporting_vat_number') or ''
                    admin_cin = reporting_data.get('reporting_cin_number') or ''
                    move_data.update({
                        'reporting_company_name': admin_company_name,
                        'industry_name': admin_company_name,
                        'reporting_phone': admin_phone,
                        'industry_mobile': admin_phone,
                        'mobile_number': admin_phone,
                        'reporting_email': admin_email,
                        'industry_email': admin_email,
                        'email': admin_email,
                        'reporting_gst_number': admin_gst,
                        'gst_number': admin_gst,
                        'reporting_vat_number': admin_vat,
                        'vat_number': admin_vat,
                        'reporting_cin_number': admin_cin,
                        'cin_number': admin_cin,
                        'reporting_logo_id': reporting_data.get('reporting_logo_id'),
                        'reporting_logo_url': reporting_data.get('reporting_logo_url'),
                        'reporting_watermark_logo_id': reporting_data.get('reporting_watermark_logo_id'),
                        'reporting_watermark_logo_url': reporting_data.get('reporting_watermark_logo_url'),
                        'reporting_theme_color': reporting_data.get('reporting_theme_color'),
                        'reporting_street': reporting_data.get('reporting_street'),
                        'reporting_city_id': reporting_data.get('reporting_city_id'),
                        'reporting_city_name': reporting_data.get('reporting_city_name'),
                        'reporting_state_id': reporting_data.get('reporting_state_id'),
                        'reporting_state_name': reporting_data.get('reporting_state_name'),
                        'reporting_country_id': reporting_data.get('reporting_country_id'),
                        'reporting_country_name': reporting_data.get('reporting_country_name'),
                        'reporting_pincode': reporting_data.get('reporting_pincode'),
                        'reporting_label_color': reporting_data.get('reporting_label_color'),
                        'reporting_value_color': reporting_data.get('reporting_value_color'),
                        'reporting_table_header_color': reporting_data.get('reporting_table_header_color'),
                    })
                else:
                    move_data['reporting_theme_color'] = reporting_data.get('reporting_theme_color')
                    move_data['reporting_label_color'] = reporting_data.get('reporting_label_color')
                    move_data['reporting_value_color'] = reporting_data.get('reporting_value_color')
                    move_data['reporting_table_header_color'] = reporting_data.get('reporting_table_header_color')
                    move_data['reporting_watermark_logo_url'] = reporting_data.get('reporting_watermark_logo_url')
            except Exception:
                error_logger.exception(
                    'Failed to fetch reporting configuration for Partner Ledger transaction preview, move_id=%s, is_admin=%s',
                    move_id,
                    is_admin,
                )
                if is_admin:
                    return JSONResponse(status_code=500, content={
                        'success': False,
                        'message': 'Unable to load admin reporting configuration.',
                        'data': None,
                    })

        html = (
            AccountMovePdfService.render_payment_html(
                move_data,
                payment_data,
                apply_reporting_colors=use_reporting_colors,
            )
            if transaction_type == 'payment'
            else AccountMovePdfService.render_direct_journal_entry_html(
                move_data,
                apply_reporting_colors=use_reporting_colors,
            )
            if transaction_type == 'journal_entry'
            else AccountMovePdfService.render_move_html(
                move_data,
                apply_reporting_colors=use_reporting_colors,
            )
        )
        if not html:
            return JSONResponse(status_code=500, content={
                'success': False, 'message': 'Unable to generate transaction preview.', 'data': None,
            })
        return {
            'success': True,
            'message': 'Transaction preview generated successfully',
            'data': {'transaction_type': transaction_type, 'html': html},
        }
    except Exception:
        error_logger.exception('Failed to generate Partner Ledger transaction preview for move_id=%s', move_id)
        return JSONResponse(status_code=500, content={
            'success': False,
            'message': 'Unable to generate transaction preview.',
            'data': None,
        })


@router.post(
    '/preview-client-partner-ledger-transaction',
    tags=["Tax Reports"],
    summary="Preview Partner Ledger Invoice, Bill, Payment, or Journal Entry",
    description="Returns the matching HTML preview for an authorized Partner Ledger transaction.",
)
@log_api_activity("PartnerLedger", "PreviewTransaction")
@login_required
async def preview_client_partner_ledger_transaction(
    request: Request,
    body: PartnerLedgerTransactionPreviewRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not (auth_data.get('is_super_user') or auth_data.get('client_manage_partner_ledger')):
        return JSONResponse(status_code=403, content={
            'success': False, 'message': 'Access denied.', 'data': None,
        })
    return await _generate_partner_ledger_transaction_preview(
        body.move_id,
        auth_data,
        apply_reporting_colors=True,
    )


@router.post(
    '/preview-admin-partner-ledger-transaction',
    tags=["Tax Reports"],
    summary="Admin Preview Partner Ledger Invoice, Bill, Payment, or Journal Entry",
    description="Returns the matching HTML preview for an Admin Partner Ledger transaction.",
)
@log_api_activity("PartnerLedger", "AdminPreviewTransaction")
@admin_login_required
async def preview_admin_partner_ledger_transaction(
    request: Request,
    body: PartnerLedgerTransactionPreviewRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or dictionary
    return await _generate_partner_ledger_transaction_preview(body.move_id, auth_data, is_admin=True)


async def _generate_partner_ledger_transaction_pdf(
    move_id: int,
    auth_data: dict,
    is_admin: bool = False,
):
    """Render the authorized Partner Ledger preview HTML as PDF bytes."""
    preview_result = await _generate_partner_ledger_transaction_preview(
        move_id,
        auth_data,
        is_admin=is_admin,
        # Both preview endpoints render with the reporting palette.
        apply_reporting_colors=True,
    )
    if isinstance(preview_result, JSONResponse):
        return preview_result

    try:
        preview_data = (preview_result.get('data') or {}) if isinstance(preview_result, dict) else {}
        html = preview_data.get('html')
        transaction_type = str(preview_data.get('transaction_type') or 'transaction')
        if not html:
            return JSONResponse(status_code=500, content={
                'success': False,
                'message': 'Unable to generate transaction PDF.',
                'data': None,
            })

        # Preserve the preview colors in the downloaded PDF.
        pdf_rendering_overrides = """<style>
          @media print {
            *, *::before, *::after {
              -webkit-print-color-adjust: exact !important;
              print-color-adjust: exact !important;
            }
          }
        </style>"""
        html = html.replace("</head>", f"{pdf_rendering_overrides}</head>", 1)

        pdf_typography_by_type = {
            'invoice': """<style>@media print {
              html, body { font-size: 13px !important; }
              .company-name { font-size: 13px !important; font-weight: 600 !important; }
              .company-address-line { font-size: 10px !important; }
              .company-tax-line { font-size: 9.5px !important; }
              .header-invoice-title { font-size: 24px !important; }
              .customer-name { font-size: 15px !important; font-weight: 600 !important; }
              .customer-address-line, .meta-item-label, .meta-item-value { font-size: 12px !important; }
              .meta-item-label, .odoo-table th, .payment-term-label,
              .odoo-totals-table td.total-label, .odoo-totals-table td.total-value,
              .odoo-totals-table tr.total-grand-row td { font-weight: 600 !important; }
              .odoo-table th, .odoo-table td, .invoice-payment-term,
              .payment-term-value, .odoo-totals-table td,
              .odoo-totals-table tr.total-grand-row td { font-size: 12px !important; }
              .odoo-footer-content { font-size: 10.5px !important; }
            }</style>""",
            'bill': """<style>@media print {
              html, body { font-size: 13px !important; }
              .company-name { font-size: 13px !important; font-weight: 600 !important; }
              .company-address-line { font-size: 10px !important; }
              .company-tax-line { font-size: 9.5px !important; }
              .header-invoice-title { font-size: 24px !important; }
              .customer-name { font-size: 15px !important; font-weight: 600 !important; }
              .customer-address-line, .meta-item-label, .meta-item-value { font-size: 12px !important; }
              .meta-item-label, .odoo-table th, .payment-term-label,
              .odoo-totals-table td.total-label, .odoo-totals-table td.total-value,
              .odoo-totals-table tr.total-grand-row td { font-weight: 600 !important; }
              .odoo-table th, .odoo-table td, .invoice-payment-term,
              .payment-term-value, .odoo-totals-table td,
              .odoo-totals-table tr.total-grand-row td { font-size: 12px !important; }
              .odoo-footer-content { font-size: 10.5px !important; }
            }</style>""",
            'payment': """<style>@media print {
              html, body { font-size: 12px !important; }
              .company-name { font-size: 13px !important; font-weight: 600 !important; }
              .company-address-line { font-size: 10px !important; }
              .company-tax-line { font-size: 9.5px !important; }
              .payment-title { font-size: 24px !important; }
              .summary-detail, .status-badge, .direction-badge,
              .related-table th, .related-table td,
              .payment-totals-table td,
              .payment-totals-table tr.payment-grand-row td { font-size: 12px !important; }
              .related-table th, .payment-total-label, .payment-total-value,
              .payment-totals-table tr.payment-grand-row td { font-weight: 600 !important; }
              .amount-label { font-size: 11px !important; }
              .amount-value { font-size: 23px !important; font-weight: 600 !important; }
              h2 { font-size: 14px !important; font-weight: 600 !important; }
              .odoo-footer-content { font-size: 9px !important; }
            }</style>""",
            'journal_entry': """<style>@media print {
              html, body { font-size: 12px !important; }
              .company-name { font-size: 13px !important; font-weight: 600 !important; }
              .company-address-line { font-size: 10px !important; }
              .company-tax-line { font-size: 9.5px !important; }
              .journal-title { font-size: 24px !important; }
              .date-item, .date-item .meta-label, .date-item .meta-value,
              .journal-status-badge { font-size: 12px !important; }
              .date-item .meta-label { font-weight: 600 !important; }
              .date-item .meta-value { font-weight: 400 !important; }
              h2 { font-size: 15px !important; }
              .items-table th, .items-table td,
              .journal-total-row td { font-size: 12px !important; }
              .items-table th { font-weight: 650 !important; }
              .items-table th.amount { font-weight: 600 !important; }
              .items-table .amount { font-weight: 400 !important; }
              .journal-total-row td { font-weight: 600 !important; }
              .footer-content { font-size: 9px !important; }
            }</style>""",
        }
        # Admin downloads must retain the preview's own font sizes and weights.
        # The client-only overrides below are intentionally not applied to them.
        pdf_typography_override = None if is_admin else pdf_typography_by_type.get(transaction_type)
        if pdf_typography_override:
            html = html.replace("</head>", f"{pdf_typography_override}</head>", 1)

        if transaction_type == 'journal_entry':
            journal_pdf_meta_layout = """<style>
              @media print {
                .meta-grid {
                  display: flex !important;
                  flex-direction: column !important;
                  align-items: flex-start !important;
                  justify-content: flex-start !important;
                  text-align: left !important;
                }
                .meta-primary {
                  display: flex !important;
                  flex-direction: column !important;
                  align-items: flex-start !important;
                  justify-content: flex-start !important;
                  width: 100% !important;
                  text-align: left !important;
                }
                .date-item {
                  display: flex !important;
                  align-items: baseline !important;
                  align-self: flex-start !important;
                  margin: 0 0 6px !important;
                  white-space: nowrap !important;
                }
                .date-item .meta-label,
                .date-item .meta-value {
                  display: inline !important;
                }
                .date-item .meta-label {
                  margin-right: 5px !important;
                }
                .journal-status-badge {
                  display: inline-block !important;
                  align-self: flex-start !important;
                  margin: 0 !important;
                }
              }
            </style>"""
            html = html.replace("</head>", f"{journal_pdf_meta_layout}</head>", 1)

        if transaction_type in {'invoice', 'bill', 'payment', 'journal_entry'}:
            first_page_top_margin = "5mm" if is_admin else "0"
            pdf_top_spacing = f"<style>@page :first {{ margin-top: {first_page_top_margin} !important; }}</style>"
            html = html.replace("</head>", f"{pdf_top_spacing}</head>", 1)

        if _find_chrome_executable():
            try:
                pdf_bytes = await _render_pdf_with_chrome(html)
            except Exception as chrome_error:
                error_logger.warning(
                    'Chrome PDF generation failed for Partner Ledger move_id=%s (%s), switching to WeasyPrint',
                    move_id,
                    str(chrome_error),
                )
                pdf_bytes = _render_pdf_with_weasyprint(html)
        else:
            pdf_bytes = _render_pdf_with_weasyprint(html)

        filename = f"partner-ledger-{transaction_type.replace('_', '-')}-{move_id}.pdf"
        return Response(
            content=pdf_bytes,
            media_type='application/pdf',
            headers={'Content-Disposition': f'attachment; filename="{filename}"'},
        )
    except Exception:
        error_logger.exception(
            'Failed to generate Partner Ledger transaction PDF for move_id=%s', move_id
        )
        return JSONResponse(status_code=500, content={
            'success': False,
            'message': 'Unable to generate transaction PDF.',
            'data': None,
        })


@router.post(
    '/download-client-partner-ledger-transaction',
    tags=["Tax Reports"],
    summary="Download Partner Ledger Transaction PDF",
    description="Generates and downloads the matching PDF for an authorized Partner Ledger transaction.",
)
@log_api_activity("PartnerLedger", "DownloadTransaction")
@login_required
async def download_client_partner_ledger_transaction(
    request: Request,
    body: PartnerLedgerTransactionPreviewRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or {}
    if not (auth_data.get('is_super_user') or auth_data.get('client_manage_partner_ledger')):
        return JSONResponse(status_code=403, content={
            'success': False, 'message': 'Access denied.', 'data': None,
        })
    return await _generate_partner_ledger_transaction_pdf(body.move_id, auth_data)


@router.post(
    '/download-admin-partner-ledger-transaction',
    tags=["Tax Reports"],
    summary="Admin Download Partner Ledger Transaction PDF",
    description="Generates and downloads the matching PDF for an authorized admin Partner Ledger transaction.",
)
@log_api_activity("PartnerLedger", "AdminDownloadTransaction")
@admin_login_required
async def download_admin_partner_ledger_transaction(
    request: Request,
    body: PartnerLedgerTransactionPreviewRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or dictionary
    return await _generate_partner_ledger_transaction_pdf(body.move_id, auth_data, is_admin=True)


@router.post(
    '/print-account-move-pdf',
    tags=["Invoices"],
    summary="Print Account Move PDF",
    description="Generates and streams the official PDF bytes for an account move (Customer Invoice or Vendor Bill).",
)
@log_api_activity("AccountMove", "PrintAccountMovePdf")
@login_required
async def print_account_move_pdf(
    request: Request,
    body: PrintAccountMovePdfRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Returns raw PDF binary stream for the specified invoice or bill.
    Works for both Customer Invoices and Vendor Bills uniformly.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_create_invoice')
        or user_data.get('client_manage_bills')
        or user_data.get('client_create_bill')
        or user_data.get('client_manage_browsers')
        or user_data.get('client_view_browsers')
        or user_data.get('client_manage_browser_sale')
        or user_data.get('client_view_browser_sale')
        or user_data.get('client_manage_partner_ledger')
    ):
        return Response(content="Access Denied.", status_code=403)

    try:
        pdf_bytes, filename = await AccountMovePdfService.generate_account_move_pdf_bytes(body.move_id)
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'}
        )
    except Exception as e:
        error_logger.error("Failed to generate account move PDF: %s", str(e))
        return Response(
            content=json.dumps({"code": 1, "status": False, "message": str(e)}),
            media_type="application/json",
            status_code=500,
        )


@router.post(
    '/print-payment-pdf',
    tags=["Payments"],
    summary="Print Account Payment PDF",
    description="Generates and streams the official PDF receipt for an authorized client payment.",
)
@log_api_activity("Payments", "PrintPaymentPdf")
@login_required
async def print_payment_pdf(
    request: Request,
    body: PrintPaymentPdfRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payments')
        or user_data.get('client_view_payments')
        or user_data.get('client_create_payment')
    ):
        return Response(content="Access Denied.", status_code=403)

    try:
        pdf_bytes, filename = await AccountMovePdfService.generate_account_payment_pdf_bytes(
            payment_id=body.payment_id,
            authorized_industry_id=user_data.get('industry_id'),
            is_super_user=bool(user_data.get('is_super_user')),
        )
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'},
        )
    except PermissionError as e:
        return Response(content=json.dumps({"code": 1, "status": False, "message": str(e)}), media_type="application/json", status_code=403)
    except LookupError as e:
        return Response(content=json.dumps({"code": 1, "status": False, "message": str(e)}), media_type="application/json", status_code=404)
    except Exception as e:
        error_logger.error("Failed to generate payment PDF: %s", str(e))
        return Response(
            content=json.dumps({"code": 1, "status": False, "message": str(e)}),
            media_type="application/json",
            status_code=500,
        )


@router.post(
    '/print-admin-payment-pdf',
    tags=["Payments"],
    summary="Admin Print Account Payment PDF",
    description="Generates and streams a payment PDF using Admin reporting settings.",
)
@log_api_activity("Payments", "AdminPrintPaymentPdf")
@admin_login_required
async def print_admin_payment_pdf(
    request: Request,
    body: PrintPaymentPdfRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    admin_data = dictionary.get('data') or dictionary if isinstance(dictionary, dict) else {}
    if not admin_data.get('admin_manage_subscription'):
        return Response(content="Access Denied.", status_code=403)

    try:
        pdf_bytes, filename = await AccountMovePdfService.generate_account_payment_pdf_bytes(
            payment_id=body.payment_id,
            is_admin=True,
        )
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'},
        )
    except LookupError as e:
        return Response(content=json.dumps({"code": 1, "status": False, "message": str(e)}), media_type="application/json", status_code=404)
    except Exception as e:
        error_logger.error("Failed to generate admin payment PDF: %s", str(e))
        return Response(
            content=json.dumps({"code": 1, "status": False, "message": str(e)}),
            media_type="application/json",
            status_code=500,
        )


@router.post(
    '/print-admin-account-move-pdf',
    tags=["Invoices"],
    summary="Admin Print Account Move PDF",
    description="Generates the PDF for an invoice or bill using Admin reporting settings.",
)
@log_api_activity("AccountMove", "AdminPrintAccountMovePdf")
@admin_login_required
async def print_admin_account_move_pdf(
    request: Request,
    body: PrintAccountMovePdfRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    admin_data = dictionary.get('data') or dictionary if isinstance(dictionary, dict) else {}
    if not admin_data.get('admin_manage_subscription'):
        return Response(content="Access Denied.", status_code=403)

    try:
        pdf_bytes, filename = await AccountMovePdfService.generate_account_move_pdf_bytes(
            body.move_id, is_admin=True
        )
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'},
        )
    except Exception as e:
        error_logger.error("Failed to generate admin account move PDF: %s", str(e))
        return Response(
            content=json.dumps({"code": 1, "status": False, "message": str(e)}),
            media_type="application/json",
            status_code=500,
        )


@router.post(
    '/print-partner-ledger-pdf',
    tags=["Invoices"],
    summary="Print Partner Ledger PDF",
    description="Generates and streams the official PDF bytes for Customer Ledger using WeasyPrint.",
)
@log_api_activity("AccountMove", "PrintPartnerLedgerPdf")
@login_required
async def print_partner_ledger_pdf(
    request: Request,
    body: PrintPartnerLedgerPdfRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
    Returns raw PDF binary stream for the customer ledger statement.
    Uses WeasyPrint with exact SVG curve header, genuine ₹ symbol, and centered statement period badge.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_create_invoice')
        or user_data.get('client_manage_bills')
        or user_data.get('client_create_bill')
        or user_data.get('client_manage_browsers')
        or user_data.get('client_view_browsers')
        or user_data.get('client_manage_browser_sale')
        or user_data.get('client_view_browser_sale')
        or user_data.get('client_manage_partner_ledger')
    ):
        return Response(content="Access Denied.", status_code=403)

    try:
        auth_user_id = (dictionary.get("data") or {}).get("user_id") or dictionary.get("user_id") or 0
        auth_fs_id = (dictionary.get("data") or {}).get("industry_id") or dictionary.get("industry_id") or 0
        pdf_bytes, filename = await AccountMovePdfService.generate_partner_ledger_pdf_bytes(
            move_id=body.move_id,
            partner_id=body.user_id,
            auth_user_id=auth_user_id,
            industry_id=auth_fs_id,
            start_date=body.start_date,
            end_date=body.end_date,
        )
        return Response(
            content=pdf_bytes,
            media_type="application/pdf",
            headers={"Content-Disposition": f'inline; filename="{filename}"'}
        )
    except Exception as e:
        error_logger.error("Failed to generate partner ledger PDF: %s", str(e))
        return Response(
            content=json.dumps({"code": 1, "status": False, "message": str(e)}),
            media_type="application/json",
            status_code=500,
        )


@router.post(
    '/print-partner-ledger-report',
    tags=["Invoices"],
    summary="Print Partner Ledger Report",
    description="Generates a PDF for one selected partner using the Partner Ledger report filters.",
)
@log_api_activity("AccountMove", "PrintPartnerLedgerReport")
@login_required
async def print_partner_ledger_report(
    request: Request,
    body: PrintPartnerLedgerReportRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (user_data.get('is_super_user') or user_data.get('client_manage_partner_ledger')):
        return JSONResponse(status_code=403, content={
            'code': 1, 'status': False, 'message': 'Access Denied.'
        })
    auth_user_id = user_data.get('user_id')
    if type(auth_user_id) is not int or auth_user_id <= 0:
        return JSONResponse(status_code=401, content={
            'code': 1, 'status': False, 'message': 'Authenticated user is required to retrieve the Partner Ledger PDF.'
        })

    industry_ids = body.industry_ids
    if industry_ids is None:
        active_industry_id = user_data.get('industry_id')
        if type(active_industry_id) is not int or active_industry_id <= 0:
            return JSONResponse(status_code=400, content={
                'code': 1, 'status': False,
                'message': 'industry_ids must be a non-empty list of positive Industry IDs.'
            })
        industry_ids = [active_industry_id]
    elif not industry_ids or any(type(station_id) is not int or station_id <= 0 for station_id in industry_ids):
        return JSONResponse(status_code=400, content={
            'code': 1, 'status': False,
            'message': 'industry_ids must be a non-empty list of positive integer IDs.'
        })
    else:
        industry_ids = list(dict.fromkeys(industry_ids))

    start_date = body.start_date
    end_date = body.end_date
    if (start_date is None) != (end_date is None):
        return JSONResponse(status_code=400, content={
            'code': 1, 'status': False,
            'message': 'Both start_date and end_date are required when filtering by date.'
        })
    if start_date is not None:
        date_pattern = r'^\d{4}-\d{2}-\d{2}$'
        if not re.fullmatch(date_pattern, start_date) or not re.fullmatch(date_pattern, end_date):
            return JSONResponse(status_code=400, content={
                'code': 1, 'status': False,
                'message': 'start_date and end_date must use YYYY-MM-DD format.'
            })
        try:
            parsed_start = datetime.strptime(start_date, '%Y-%m-%d').date()
            parsed_end = datetime.strptime(end_date, '%Y-%m-%d').date()
        except ValueError:
            return JSONResponse(status_code=400, content={
                'code': 1, 'status': False,
                'message': 'start_date and end_date must be valid calendar dates.'
            })
        if parsed_start > parsed_end:
            return JSONResponse(status_code=400, content={
                'code': 1, 'status': False, 'message': 'start_date cannot be greater than end_date.'
            })


    account_classifications = body.account_classifications
    if account_classifications is not None:
        allowed_classifications = {
            'receivable', 'non_trade_receivable', 'payable', 'non_trade_payable'
        }
        if any(
            not isinstance(value, str) or value.strip().lower() not in allowed_classifications
            for value in account_classifications
        ):
            return JSONResponse(status_code=400, content={
                'code': 1, 'status': False,
                'message': 'account_classifications must contain only receivable, non_trade_receivable, payable, and non_trade_payable.'
            })
        account_classifications = list(dict.fromkeys(value.strip().lower() for value in account_classifications))

    context_industry_id = (
        user_data.get('industry_id')
        if user_data.get('industry_id') in industry_ids
        else industry_ids[0]
    )
    try:
        pdf_bytes, filename = await AccountMovePdfService.generate_filtered_partner_ledger_pdf_bytes(
            partner_id=body.partner_id,
            auth_user_id=auth_user_id,
            industry_ids=industry_ids,
            context_industry_id=context_industry_id,
            start_date=start_date,
            end_date=end_date,
            account_classifications=account_classifications,
            include_draft=body.include_draft,
        )
        return Response(
            content=pdf_bytes,
            media_type='application/pdf',
            headers={'Content-Disposition': f'inline; filename="{filename}"'},
        )
    except PermissionError as e:
        return JSONResponse(status_code=403, content={'code': 1, 'status': False, 'message': str(e)})
    except LookupError as e:
        return JSONResponse(status_code=404, content={'code': 1, 'status': False, 'message': str(e)})
    except ValueError as e:
        return JSONResponse(status_code=400, content={'code': 1, 'status': False, 'message': str(e)})
    except Exception as e:
        error_logger.exception('Failed to generate filtered Partner Ledger PDF for partner_id=%s', body.partner_id)
        return JSONResponse(status_code=500, content={'code': 1, 'status': False, 'message': str(e)})


@router.post(
    '/print-admin-partner-ledger-report',
    tags=["Invoices"],
    summary="Admin Print Partner Ledger Report",
    description="Generates a selected partner's Partner Ledger PDF using Admin reporting settings.",
)
@log_api_activity("PartnerLedger", "AdminPrintPartnerLedgerReport")
@admin_login_required
async def print_admin_partner_ledger_report(
    request: Request,
    body: PrintAdminPartnerLedgerReportRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    auth_data = dictionary.get('data') or dictionary
    if not auth_data.get('admin_manage_subscription'):
        return JSONResponse(status_code=403, content={'code': 1, 'status': False, 'message': 'Access denied.'})

    auth_user_id = auth_data.get('user_id') or auth_data.get('id')
    if type(auth_user_id) is not int or auth_user_id <= 0:
        return JSONResponse(status_code=401, content={'code': 1, 'status': False, 'message': 'Authenticated admin is required.'})
    start_date, end_date = body.start_date, body.end_date
    if (start_date is None) != (end_date is None):
        return JSONResponse(status_code=400, content={'code': 1, 'status': False, 'message': 'Both start_date and end_date are required when filtering by date.'})
    if start_date is not None:
        try:
            parsed_start = datetime.strptime(start_date, '%Y-%m-%d').date()
            parsed_end = datetime.strptime(end_date, '%Y-%m-%d').date()
        except (TypeError, ValueError):
            return JSONResponse(status_code=400, content={'code': 1, 'status': False, 'message': 'Dates must be valid and use YYYY-MM-DD format.'})
        if parsed_start.isoformat() != start_date or parsed_end.isoformat() != end_date or parsed_start > parsed_end:
            return JSONResponse(status_code=400, content={'code': 1, 'status': False, 'message': 'Dates must use YYYY-MM-DD format and start_date cannot exceed end_date.'})

    classifications = body.account_classifications
    if classifications is not None:
        allowed = {'receivable', 'non_trade_receivable', 'payable', 'non_trade_payable'}
        if any(not isinstance(value, str) or value.strip().lower() not in allowed for value in classifications):
            return JSONResponse(status_code=400, content={'code': 1, 'status': False, 'message': 'Invalid account_classifications.'})
        classifications = list(dict.fromkeys(value.strip().lower() for value in classifications))

    try:
        pdf_bytes, filename = await AccountMovePdfService.generate_filtered_partner_ledger_pdf_bytes(
            partner_id=body.partner_id,
            auth_user_id=auth_user_id,
            industry_ids=[],
            context_industry_id=0,
            start_date=start_date,
            end_date=end_date,
            account_classifications=classifications,
            include_draft=body.include_draft,
            is_admin=True,
        )
        return Response(content=pdf_bytes, media_type='application/pdf', headers={
            'Content-Disposition': f'inline; filename="{filename}"',
        })
    except PermissionError as exc:
        return JSONResponse(status_code=403, content={'code': 1, 'status': False, 'message': str(exc)})
    except LookupError as exc:
        return JSONResponse(status_code=404, content={'code': 1, 'status': False, 'message': str(exc)})
    except ValueError as exc:
        return JSONResponse(status_code=400, content={'code': 1, 'status': False, 'message': str(exc)})
    except Exception as exc:
        error_logger.exception('Failed to generate admin Partner Ledger PDF for partner_id=%s', body.partner_id)
        return JSONResponse(status_code=500, content={'code': 1, 'status': False, 'message': str(exc)})




# ---------------------------------------------------------------------------
# Invoice / Bill line CSV export (admin + client)
# ---------------------------------------------------------------------------

_ACCOUNT_MOVE_EXPORT_MAX_IDS = 20000


def _csv_quote(text: str) -> str:
    return '"' + str(text).replace('"', '""') + '"'


def _csv_text(value) -> str:
    """Quote a text cell and neutralise spreadsheet formula injection."""
    text = '' if value is None else str(value)
    if text[:1] in ('=', '+', '-', '@'):
        text = "'" + text
    return _csv_quote(text)


def _csv_number(value, places: int = 2, trim: bool = False) -> str:
    try:
        number = float(value)
    except (TypeError, ValueError):
        number = 0.0
    text = f'{number:.{places}f}'
    if trim and '.' in text:
        text = text.rstrip('0').rstrip('.')
    return _csv_quote(text if text not in ('', '-0', '-') else '0')


def _account_move_export_csv(rows: List[dict], is_bill: bool) -> bytes:
    """Render exported invoice/bill lines as a UTF-8 (BOM) CSV document."""
    party_header = 'Vendor' if is_bill else 'Customer'
    headers = [
        'Document No.', 'Date', 'Due Date', party_header, 'Product', 'Quantity',
        'Unit Price', 'Untaxed Amount', 'Taxes', 'Tax Amount', 'Line Total',
        'Status', 'Payment Status',
    ]
    lines = [','.join(_csv_quote(header) for header in headers)]
    for row in rows:
        lines.append(','.join((
            _csv_text(row.get('doc_no')),
            _csv_text(row.get('doc_date')),
            _csv_text(row.get('due_date')),
            _csv_text(row.get('party')),
            _csv_text(row.get('product')),
            _csv_number(row.get('quantity'), 3, trim=True),
            _csv_number(row.get('unit_price')),
            _csv_number(row.get('untaxed')),
            _csv_text(row.get('taxes')),
            _csv_number(row.get('tax_amount')),
            _csv_number(row.get('line_total')),
            _csv_text(row.get('state')),
            _csv_text(row.get('payment_status')),
        )))
    return ('\ufeff' + '\r\n'.join(lines) + '\r\n').encode('utf-8')


async def _export_account_move_lines(body: dict, dictionary: dict, is_admin: bool):
    """Shared implementation of the admin/client invoice and bill line CSV export."""
    document_type = str((body or {}).get('document_type') or 'invoice').strip().lower()
    is_bill = document_type in ('bill', 'vendor_bill', 'in_invoice')

    payload: dict = {
        key: value
        for key, value in (body or {}).items()
        if key not in ('ids', 'document_type') and value is not None and value != ''
    }

    if is_bill and not payload.get('type'):
        payload['type'] = 'bill'

    if not is_admin:
        auth_data = dictionary.get('data') or {}
        station_id = auth_data.get('industry_id')
        if not station_id:
            return JSONResponse(status_code=403, content={
                'code': 1, 'status': False, 'message': 'Fuel station not available for this user.',
            })
        is_super = bool(auth_data.get('is_super_user'))
        if is_bill:
            is_master_or_all = bool(
                is_super or auth_data.get('client_manage_bills') or auth_data.get('client_view_all_bills')
            )
            can_view_own = bool(
                auth_data.get('client_create_bill') or auth_data.get('client_view_own_bills')
            )
        else:
            is_master_or_all = bool(
                is_super
                or auth_data.get('client_manage_invoices') or auth_data.get('client_view_all_invoices')
                or auth_data.get('client_manage_bills') or auth_data.get('client_view_all_bills')
                or auth_data.get('client_manage_debit_invoice') or auth_data.get('client_view_all_debit_invoice')
            )
            can_view_own = bool(
                auth_data.get('client_create_invoice') or auth_data.get('client_view_own_invoices')
                or auth_data.get('client_create_bill') or auth_data.get('client_view_own_bills')
                or auth_data.get('client_create_debit_invoice') or auth_data.get('client_view_own_debit_invoice')
            )
        if not (is_master_or_all or can_view_own):
            return JSONResponse(status_code=403, content={
                'code': 1, 'status': False, 'message': 'Access Denied.',
            })
        payload['industry_id'] = station_id
        if not is_master_or_all and can_view_own:
            user_id = auth_data.get('user_id') or auth_data.get('id')
            if user_id:
                payload['filler_id'] = user_id

    try:
        res = await DatabaseHandler.execute_query(
            "CALL public.get_account_move_line_export($1)", params=[json.dumps(payload)]
        )
    except Exception:
        logging.getLogger(__name__).exception('account move line export failed')
        return JSONResponse(status_code=500, content={
            'code': 1, 'status': False, 'message': 'Export failed. Please try again.',
        })

    result = res.get('data') if isinstance(res, dict) else None
    if not isinstance(result, dict) or result.get('status') is False:
        message = result.get('message') if isinstance(result, dict) else None
        return JSONResponse(status_code=422, content={
            'code': 1, 'status': False, 'message': message or 'Export failed.',
        })

    csv_bytes = _account_move_export_csv(result.get('data') or [], is_bill=is_bill)
    file_name = ('bills' if is_bill else 'invoices') + '_' + datetime.now().strftime('%Y-%m-%d') + '.csv'
    return Response(
        content=csv_bytes,
        media_type='text/csv; charset=utf-8',
        headers={'Content-Disposition': 'attachment; filename="' + file_name + '"'},
    )


@router.post(
    '/export-admin-account-move-lines',
    tags=["Invoices"],
    summary="Export Admin Invoice / Bill Lines as CSV",
    description="Streams a denormalised CSV of every line of the selected invoices or bills (header data repeated on each line).",
    responses={200: {"description": "CSV attachment", "content": {"text/csv": {}}}},
)
@log_api_activity("Invoices", "ExportAdminAccountMoveLines")
@admin_login_required
async def export_admin_account_move_lines(
    request: Request,
    body: dict = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
        Input Handling:
            Receives `ids` (list of account move ids) and optional `document_type` (`invoice` or `bill`).

        Authentication & Authorization:
            Admin-only endpoint (`@admin_login_required`); the stored procedure validates every id.

        Database Integration:
            Calls stored procedure `public.get_account_move_line_export($1)` with the id list.

        Response Handling:
            Returns the CSV file as an attachment; JSON errors for invalid or missing selections.

        Purpose:
            Lets the customer invoice and vendor bill lists export their lines in one file.
    """
    return await _export_account_move_lines(body, dictionary, is_admin=True)


@router.post(
    '/export-client-account-move-lines',
    tags=["Client Invoices"],
    summary="Export Client Invoice / Bill Lines as CSV",
    description="Streams a denormalised CSV of every line of the selected client invoices or bills, scoped to the logged-in fuel station.",
    responses={200: {"description": "CSV attachment", "content": {"text/csv": {}}}},
)
@log_api_activity("Invoices", "ExportClientAccountMoveLines")
@login_required
async def export_client_account_move_lines(
    request: Request,
    body: dict = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    """
        Input Handling:
            Receives `ids` (list of account move ids) and optional `document_type` (`invoice` or `bill`).

        Authentication & Authorization:
            Client endpoint (`@login_required`); the fuel station id comes from the auth token and the
            stored procedure rejects any document that does not belong to that station.

        Database Integration:
            Calls stored procedure `public.get_account_move_line_export($1)`.

        Response Handling:
            Returns the CSV file as an attachment; JSON errors for invalid or foreign document ids.

        Purpose:
            Lets the client invoice and vendor bill lists export their lines in one file.
    """
    return await _export_account_move_lines(body, dictionary, is_admin=False)
