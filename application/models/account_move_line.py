from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Boolean, Column, Date, Float, ForeignKey, Integer, String, Numeric
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.account_move_line import (
    CreateAccountMoveLineRequest,
    UpdateAccountMoveLineRequest,
    GetAccountMoveLineListRequest
)
import json

router = APIRouter()


class account_move_line(Base):
    __tablename__ = 'account_move_line'

    id = Column(Integer, primary_key=True)
    move_id = Column(Integer, ForeignKey("account_move.id"), nullable=True)
    account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
    nozzle_id = Column(Integer, nullable=True)
    quantity = Column(Float, nullable=True, default=0.0)
    price = Column(Numeric(14, 2), nullable=True, default=0.0)
    untaxed_amount = Column(Numeric(14, 2), nullable=True, default=0.0)
    tax_amount = Column(Numeric(14, 2), nullable=True, default=0.0)
    subtotal = Column(Numeric(14, 2), nullable=True, default=0.0)
    debit = Column(Numeric(14, 2), nullable=True, default=0.0)
    credit = Column(Numeric(14, 2), nullable=True, default=0.0)
    name = Column(String, nullable=True)
    balance = Column(Numeric(14, 2), nullable=True, default=0.0)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True, index=True)
    date_maturity = Column(Date, nullable=True)
    full_reconcile_id = Column(Integer, ForeignKey("account_full_reconcile.id", ondelete="SET NULL"), nullable=True)
    exclude_from_invoice_tab = Column(Boolean, nullable=True, default=False)
    line_type = Column(String, nullable=True, default='product')
    tax_line_id = Column(Integer, ForeignKey("account_tax.id"), nullable=True)
    tax_statement_id = Column(Integer, ForeignKey("tax_statement.id"), nullable=True, index=True)


AccountMoveLine = account_move_line



@router.post(
    '/create-account-move-line',
    tags=["Invoices"],
    summary="Create Invoice Line",
    description="Endpoint for creating a new line item in an invoice (account move).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Line Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice line created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "CreateAccountMoveLine")
@admin_login_required
async def create_account_move_line(
    request: Request,
    body: CreateAccountMoveLineRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_account_move_line($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_move_*")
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
    '/get-account-move-line-list',
    tags=["Invoices"],
    summary="Get Invoice Line List",
    description="Endpoint for retrieving a paginated list of invoice line items.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Lines Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "move_id": 1,
                                        "move_name": "INV/2026/00001",
                                        "account_id": 1,
                                        "account_code": "1001",
                                        "account_name": "Sales",
                                        "product_id": 1,
                                        "product_name": "Fuel Product",
                                        "nozzle_id": None,
                                        "quantity": 2.0,
                                        "price": 50.0,
                                        "tax_id": 1,
                                        "tax_ids": [1],
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "untaxed_amount": 100.0,
                                        "tax_amount": 15.0,
                                        "subtotal": 115.0,
                                        "debit": 0.0,
                                        "credit": 115.0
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
@log_api_activity("Invoices", "GetAccountMoveLineList")
@admin_login_required
async def get_account_move_line_list(
    request: Request,
    body: GetAccountMoveLineListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.id or body.move_id or body.account_id or body.product_id or body.nozzle_id)
    )

    cache_key = "industry_account_move_line_list_default_all_records" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_account_move_line_list($1)", params=[json.dumps(request_body or {})])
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
    '/get-account-move-line-form/{rec_id}',
    tags=["Invoices"],
    summary="Get Invoice Line Form",
    description="Endpoint for retrieving invoice line details by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Form Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "move_id": 1,
                                    "move_name": "INV/2026/00001",
                                    "account_id": 1,
                                    "account_code": "1001",
                                    "account_name": "Sales",
                                    "product_id": 1,
                                    "product_name": "Fuel Product",
                                    "nozzle_id": None,
                                    "quantity": 2.0,
                                    "price": 50.0,
                                    "tax_id": 1,
                                    "tax_ids": [1],
                                    "tax_name": "VAT 15%",
                                    "tax_percentage": 15.0,
                                    "untaxed_amount": 100.0,
                                    "tax_amount": 15.0,
                                    "subtotal": 115.0,
                                    "debit": 0.0,
                                    "credit": 115.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "GetAccountMoveLineForm")
@admin_login_required
async def get_account_move_line_form(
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

    res = await DatabaseHandler.execute_query("CALL public.get_account_move_line_form($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response['data'] = res['data']
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


@router.post(
    '/update-account-move-line',
    tags=["Invoices"],
    summary="Update Invoice Line",
    description="Endpoint for updating invoice line item details.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Line Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice line updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "UpdateAccountMoveLine")
@admin_login_required
async def update_account_move_line(
    request: Request,
    body: UpdateAccountMoveLineRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    data['accounting_origin'] = 'admin'

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_account_move_line($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_move_*")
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


@router.get(
    '/delete-account-move-line/{rec_id}',
    tags=["Invoices"],
    summary="Delete Invoice Line",
    description="Endpoint for deleting an invoice line item by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Invoice Line Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Invoice line deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Invoices", "DeleteAccountMoveLine")
@admin_login_required
async def delete_account_move_line(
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

    res = await DatabaseHandler.execute_query("CALL public.delete_account_move_line($1)", params=[json.dumps({'rec_id': rec_id, 'accounting_origin': 'admin'})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_account_move_*")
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
