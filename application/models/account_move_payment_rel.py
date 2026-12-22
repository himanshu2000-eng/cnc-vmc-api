import json
from fastapi import APIRouter, Body, Depends, Request
from sqlalchemy import Column, DateTime, Float, ForeignKey, Integer, UniqueConstraint, func, text
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.account_move_payment_rel import (
    CreateAccountMovePaymentRelRequest,
    UpdateAccountMovePaymentRelRequest,
    GetAccountMovePaymentRelListRequest,
    GetAvailablePaymentsForInvoiceRequest,
    GetAvailableInvoicesForPaymentRequest,
    AccountMovePaymentRelDeleteRequest
)

router = APIRouter()


class account_move_payment_rel(Base):
    __abstract__ = True
    __tablename__ = 'account_move_payment_rel'

    id = Column(Integer, primary_key=True)
    move_id = Column(Integer, ForeignKey("account_move.id"), nullable=False)
    payment_id = Column(Integer, ForeignKey("account_payment.id"), nullable=True)
    payment_move_id = Column(Integer, ForeignKey("account_move.id"), nullable=True)
    amount = Column(Float, nullable=False, default=0.0)
    created_at = Column(DateTime, server_default=text("(now() AT TIME ZONE 'UTC')"), nullable=True)
    updated_at = Column(DateTime, server_default=text("(now() AT TIME ZONE 'UTC')"), onupdate=text("(now() AT TIME ZONE 'UTC')"), nullable=True)


AccountMovePaymentRel = account_move_payment_rel



async def _clear_account_caches():
    try:
        move_keys = await cache.keys("industry_account_move_*")
        if move_keys:
            await cache.delete(*move_keys)
        payment_keys = await cache.keys("industry_account_payment_*")
        if payment_keys:
            await cache.delete(*payment_keys)
    except Exception:
        pass


@router.post(
    '/create-account-move-payment-rel',
    tags=["Accounts"],
    summary="Create Invoice-Payment Allocation",
    description="Endpoint to link an invoice and payment with an allocated amount.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocation Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice-payment allocation created successfully.",
                                "data": {"id": 1, "move_id": 1, "payment_id": 1, "allocated_amount": 100.0}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Accounts", "CreateAccountMovePaymentRel")
@admin_login_required
async def create_account_move_payment_rel(
    request: Request,
    body: CreateAccountMovePaymentRelRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_account_move_payment_rel($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('code') == 0:
                await _clear_account_caches()
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/update-account-move-payment-rel',
    tags=["Accounts"],
    summary="Update Invoice-Payment Allocation",
    description="Endpoint to update the allocated amount between an invoice and payment.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocation Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice-payment allocation updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Accounts", "UpdateAccountMovePaymentRel")
@admin_login_required
async def update_account_move_payment_rel(
    request: Request,
    body: UpdateAccountMovePaymentRelRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_account_move_payment_rel($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('code') == 0:
                await _clear_account_caches()
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.get(
    '/delete-account-move-payment-rel/{rec_id}',
    tags=["Accounts"],
    summary="Delete Invoice-Payment Allocation",
    description="Endpoint to delete an invoice-payment allocation by record ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocation Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice-payment allocation deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Accounts", "DeleteAccountMovePaymentRel")
@admin_login_required
async def delete_account_move_payment_rel(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_account_move_payment_rel($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('code') == 0:
                await _clear_account_caches()
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/get-account-move-payment-rel-list',
    tags=["Accounts"],
    summary="Get Invoice-Payment Allocation List",
    description="Endpoint to retrieve paginated allocation records.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocations Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "move_id": 1,
                                        "move_name": "INV/2026/00001",
                                        "payment_id": 1,
                                        "payment_name": "PMT/2026/00001",
                                        "allocated_amount": 100.0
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
@log_api_activity("Accounts", "GetAccountMovePaymentRelList")
@admin_login_required
async def get_account_move_payment_rel_list(
    request: Request,
    body: GetAccountMovePaymentRelListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_payment_rel_list($1)", params=[json.dumps(request.state.payload or {})])
    if res_db['status'] and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    '/get-available-payments-for-invoice',
    tags=["Accounts"],
    summary="Get Available Payments for Invoice",
    description="Fetch payments for the same Mobile User that have remaining unallocated amounts.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Available Payments Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "payment_id": 1,
                                        "payment_name": "PMT/2026/00001",
                                        "payment_total": 400.0,
                                        "already_allocated": 100.0,
                                        "available_amount": 300.0,
                                        "default_allocation_amount": 200.0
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
@log_api_activity("Accounts", "GetAvailablePaymentsForInvoice")
@admin_login_required
async def get_available_payments_for_invoice(
    request: Request,
    body: GetAvailablePaymentsForInvoiceRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res_db = await DatabaseHandler.execute_query("CALL public.get_available_payments_for_invoice($1)", params=[json.dumps(request.state.payload or {})])
    if res_db['status'] and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    '/get-available-invoices-for-payment',
    tags=["Accounts"],
    summary="Get Available Invoices for Payment",
    description="Fetch invoices for the same Mobile User that have outstanding balances.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Available Invoices Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "move_id": 1,
                                        "move_name": "INV/2026/00001",
                                        "invoice_total": 500.0,
                                        "already_paid": 300.0,
                                        "outstanding_amount": 200.0,
                                        "default_allocation_amount": 200.0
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
@log_api_activity("Accounts", "GetAvailableInvoicesForPayment")
@admin_login_required
async def get_available_invoices_for_payment(
    request: Request,
    body: GetAvailableInvoicesForPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res_db = await DatabaseHandler.execute_query("CALL public.get_available_invoices_for_payment($1)", params=[json.dumps(request.state.payload or {})])
    if res_db['status'] and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


# =========================================================================
# CLIENT APIS FOR ACCOUNT MOVE PAYMENT REL
# =========================================================================

@router.post(
    '/create-client-account-move-payment-rel',
    tags=["Accounts"],
    summary="Create Invoice-Payment Allocation (Client)",
    description="Endpoint for clients to link an invoice and payment with an allocated amount.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocation Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice-payment allocation created successfully.",
                                "data": {"id": 1, "move_id": 1, "payment_id": 1, "allocated_amount": 100.0}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Accounts", "CreateAccountMovePaymentRelClient")
@login_required
async def create_client_account_move_payment_rel(
    request: Request,
    body: CreateAccountMovePaymentRelRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_view_invoices') or
        dictionary['data'].get('user_id')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_account_move_payment_rel($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('code') == 0:
                await _clear_account_caches()
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/update-client-account-move-payment-rel',
    tags=["Accounts"],
    summary="Update Invoice-Payment Allocation (Client)",
    description="Endpoint for clients to update the allocated amount between an invoice and payment.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocation Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice-payment allocation updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Accounts", "UpdateAccountMovePaymentRelClient")
@login_required
async def update_client_account_move_payment_rel(
    request: Request,
    body: UpdateAccountMovePaymentRelRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_view_invoices') or
        dictionary['data'].get('user_id')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_account_move_payment_rel($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('code') == 0:
                await _clear_account_caches()
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.get(
    '/delete-client-account-move-payment-rel/{rec_id}',
    tags=["Accounts"],
    summary="Delete Invoice-Payment Allocation (Client)",
    description="Endpoint for clients to delete an invoice-payment allocation by record ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocation Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice-payment allocation deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Accounts", "DeleteAccountMovePaymentRelClient")
@login_required
async def delete_client_account_move_payment_rel(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_view_invoices') or
        dictionary['data'].get('user_id')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_account_move_payment_rel($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('code') == 0:
                await _clear_account_caches()
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/get-client-account-move-payment-rel-list',
    tags=["Accounts"],
    summary="Get Invoice-Payment Allocation List (Client)",
    description="Endpoint for clients to retrieve paginated allocation records.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Allocations Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "move_id": 1,
                                        "move_name": "INV/2026/00001",
                                        "payment_id": 1,
                                        "payment_name": "PMT/2026/00001",
                                        "allocated_amount": 100.0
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
@log_api_activity("Accounts", "GetAccountMovePaymentRelListClient")
@login_required
async def get_client_account_move_payment_rel_list(
    request: Request,
    body: GetAccountMovePaymentRelListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_view_invoices') or
        dictionary['data'].get('user_id')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_payment_rel_list($1)", params=[json.dumps(request.state.payload or {})])
    if res_db['status'] and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    '/get-client-available-payments-for-invoice',
    tags=["Accounts"],
    summary="Get Available Payments for Invoice (Client)",
    description="Fetch payments for the same Mobile User that have remaining unallocated amounts for clients.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Available Payments Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "payment_id": 1,
                                        "payment_name": "PMT/2026/00001",
                                        "payment_total": 400.0,
                                        "already_allocated": 100.0,
                                        "available_amount": 300.0,
                                        "default_allocation_amount": 200.0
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
    '/get-available-payments-for-invoice-client',
    tags=["Accounts"],
    summary="Get Available Payments for Invoice (Client Alias)",
    description="Fetch payments for the same Mobile User that have remaining unallocated amounts for clients.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetAvailablePaymentsForInvoiceClient")
@login_required
async def get_client_available_payments_for_invoice(
    request: Request,
    body: GetAvailablePaymentsForInvoiceRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_view_invoices') or
        dictionary['data'].get('user_id')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res_db = await DatabaseHandler.execute_query("CALL public.get_available_payments_for_invoice($1)", params=[json.dumps(request.state.payload or {})])
    if res_db['status'] and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    '/get-client-available-invoices-for-payment',
    tags=["Accounts"],
    summary="Get Available Invoices for Payment (Client)",
    description="Fetch invoices for the same Mobile User that have outstanding balances for clients.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Available Invoices Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "move_id": 1,
                                        "move_name": "INV/2026/00001",
                                        "invoice_total": 500.0,
                                        "already_paid": 300.0,
                                        "outstanding_amount": 200.0,
                                        "default_allocation_amount": 200.0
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
    '/get-available-invoices-for-payment-client',
    tags=["Accounts"],
    summary="Get Available Invoices for Payment (Client Alias)",
    description="Fetch invoices for the same Mobile User that have outstanding balances for clients.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetAvailableInvoicesForPaymentClient")
@login_required
async def get_client_available_invoices_for_payment(
    request: Request,
    body: GetAvailableInvoicesForPaymentRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_invoices') or
        dictionary['data'].get('client_view_invoices') or
        dictionary['data'].get('user_id')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res_db = await DatabaseHandler.execute_query("CALL public.get_available_invoices_for_payment($1)", params=[json.dumps(request.state.payload or {})])
    if res_db['status'] and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response
