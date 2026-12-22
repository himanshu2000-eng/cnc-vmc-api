import json
from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Float, ForeignKey, Integer, String, Date, Text
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import login_required, get_auth_dictionary
from application.schemas.request.vat_ledger import (
    GetVatLedgerListRequest,
    GetVatLedgerSummaryRequest,
    GetVatLedgerEntriesListRequest
)

router = APIRouter()


class vat_ledger(Base):
    __tablename__ = 'vat_ledger'

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    ledger_type_id = Column(Integer, ForeignKey("ledger_types.id"), nullable=True)
    move_id = Column(Integer, ForeignKey("account_move.id"), nullable=True)
    tax_id = Column(Integer, ForeignKey("account_tax.id"), nullable=True)
    date = Column(Date, nullable=True)
    payment_id = Column(Integer, ForeignKey("account_payment.id"), nullable=True)
    credit = Column(Float, nullable=True, default=0.0)
    debit = Column(Float, nullable=True, default=0.0)
    balance = Column(Float, nullable=True, default=0.0)
    reference = Column(String, nullable=True)
    remarks = Column(Text, nullable=True)
    statement_id = Column(Integer, ForeignKey("vat_statement.id"), nullable=True)

@router.post(
    '/get-sales-ledger-list',
    tags=["VAT Ledger"],
    summary="Get Sales VAT Ledger List",
    description="Retrieves a paginated list of output VAT sales ledger entries for a given date range.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Sales VAT Ledger List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "invoice_id": 1,
                                        "invoice_name": "INV/2026/00001",
                                        "reference": "INV/2026/00001",
                                        "amount": 150.0,
                                        "tax_id": 1,
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "date": "2026-08-14"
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
@log_api_activity("VAT Ledger", "GetSalesLedgerList")
@login_required
async def get_sales_ledger_list(
    request: Request,
    body: GetVatLedgerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_vat_report')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query("CALL public.get_sales_ledger_list($1)", params=[json.dumps(request_body or {})])
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


@router.post(
    '/get-purchase-ledger-list',
    tags=["VAT Ledger"],
    summary="Get Purchase VAT Ledger List",
    description="Retrieves a paginated list of input VAT purchase ledger entries for a given date range.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Purchase VAT Ledger List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 2,
                                        "invoice_id": 2,
                                        "invoice_name": "BILL/2026/00001",
                                        "reference": "BILL/2026/00001",
                                        "amount": 50.0,
                                        "tax_id": 1,
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "date": "2026-08-14"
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
@log_api_activity("VAT Ledger", "GetPurchaseLedgerList")
@login_required
async def get_purchase_ledger_list(
    request: Request,
    body: GetVatLedgerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_vat_report')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query("CALL public.get_purchase_ledger_list($1)", params=[json.dumps(request_body or {})])
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


@router.post(
    '/get-payments-ledger-list',
    tags=["VAT Ledger"],
    summary="Get Payments VAT Ledger List",
    description="Retrieves a paginated list of VAT statement payment ledger entries.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment VAT Ledger List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "statement_id": 10,
                                        "statement_name": "VAT/2026/09/10",
                                        "payment_id": 5,
                                        "payment_name": "PMT/2026/00001",
                                        "reference": "VAT Payment - VAT/2026/09/10",
                                        "amount": 9.09,
                                        "date": "2026-10-13",
                                        "payment_type_id": 1,
                                        "payment_type_name": "Bank Transfer",
                                        "partner_id": 2,
                                        "partner_name": "Tax Authority"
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
    '/get-payment-ledger-list',
    tags=["VAT Ledger"],
    include_in_schema=False
)
@log_api_activity("VAT Ledger", "GetPaymentsLedgerList")
@login_required
async def get_payments_ledger_list(
    request: Request,
    body: GetVatLedgerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_vat_report')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_payments_ledger_list($1)",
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


@router.post(
    '/get-vat-ledger-summary',
    tags=["VAT Ledger"],
    summary="Get VAT Ledger Summary",
    description="Calculates Output VAT, Input VAT, and Net Payable VAT for a period, with auto period detection and navigation.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "VAT Ledger Summary Calculated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "from_date": "2026-10-18",
                                    "to_date": "2026-10-31",
                                    "period": "monthly",
                                    "deadline_message": "Filing deadline is 20 Nov, 2026 (35 days remaining). Please create and submit your VAT statement.",
                                    "message_color": "orange",
                                    "statement_id": 5,
                                    "statement_name": "VAT/2026/01/01",
                                    "sales_vat": 1500.0,
                                    "purchase_vat": 500.0,
                                    "net_payable_vat": 1000.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)

@log_api_activity("VAT Ledger", "GetVatLedgerSummary")
@login_required
async def get_vat_ledger_summary(
    request: Request,
    body: GetVatLedgerSummaryRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_vat_report')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query("CALL public.get_vat_ledger_summary($1)", params=[json.dumps(request_body or {})])
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res_db.get('message', 'Internal Server Error'), 'status': False})

    return response


# Unified VAT Ledger Entries List (Sales, Purchases, and optionally Payments)
@router.post(
    '/get-vat-ledger-entries-list',
    tags=["VAT Ledger"],
    summary="Get Unified VAT Ledger Entries List",
    description="Returns unified VAT ledger entries (sales and purchases). If statement_id is provided, includes linked payment entries as well.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Unified VAT Ledger Entries Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "filter_status": "pending",
                                "total_records": 3,
                                "total_pages": 1,
                                "page_size": 80,
                                "total_debit": 2500.0,
                                "total_credit": 1500.0,
                                "net_balance": -1000.0,
                                "data": [
                                    {
                                        "id": 1,
                                        "statement_id": 1,
                                        "reference_id": 105,
                                        "reference_name": "INV/2026/09/0001",
                                        "reference_type": "sale",
                                        "date": "2026-09-02",
                                        "debit": 0.0,
                                        "credit": 1500.0,
                                        "tax_id": 1,
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "remarks": "Sale"
                                    },
                                    {
                                        "id": 2,
                                        "statement_id": 1,
                                        "reference_id": 42,
                                        "reference_name": "BILL/2026/09/0001",
                                        "reference_type": "purchase",
                                        "date": "2026-09-05",
                                        "debit": 2500.0,
                                        "credit": 0.0,
                                        "tax_id": 1,
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "remarks": "Purchase"
                                    },
                                    {
                                        "id": 3,
                                        "statement_id": 1,
                                        "reference_id": 12,
                                        "reference_name": "PMT/2026/09/00001",
                                        "reference_type": "payment",
                                        "date": "2026-09-20",
                                        "debit": 1000.0,
                                        "credit": 0.0,
                                        "tax_id": None,
                                        "tax_name": None,
                                        "tax_percentage": None,
                                        "remarks": "VAT Payment"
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
    '/get-ledger-entries-list',
    tags=["VAT Ledger"],
    include_in_schema=False
)
@log_api_activity("VAT Ledger", "GetVatLedgerEntriesList")
@login_required
async def get_vat_ledger_entries_list(
    request: Request,
    body: GetVatLedgerEntriesListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_vat_report')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    request_body = dict(request.state.payload or {})
    if hasattr(body, 'model_dump'):
        for k, v in body.model_dump(exclude_unset=True).items():
            if v is not None and k not in request_body:
                request_body[k] = v

    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_vat_ledger_entries_list($1)",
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
