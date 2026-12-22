from fastapi import APIRouter, Body, Request, Depends

from sqlalchemy import Column, Float, Integer, String, Boolean, ForeignKey

from application import Base

from services.log_service import log_api_activity

from services.db_service import DatabaseHandler

from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT

from config import ProjectConfig

from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary, apply_pagination_filter

from application.schemas.request.account_tax import (
    CreateTaxRequest,
    UpdateTaxRequest,
    GetTaxListRequest,
    GetTaxDropdownListRequest,
    TaxFormRequest,
    TaxDeleteRequest
)

import json

router = APIRouter()

class account_tax(Base):
    __tablename__ = 'account_tax'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    percentage = Column(Float, nullable=False, default=0.0)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    type_id = Column(Integer, ForeignKey("account_tax_type.id"), nullable=True)
    account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    is_system_tax = Column(Boolean, nullable=True, default=False)
    is_active = Column(Boolean, nullable=True, default=True)
    is_template = Column(Boolean, nullable=True, default=False)
    is_vat = Column(Boolean, nullable=True, default=False)
    min_unit_tax = Column(Float, nullable=True, default=0.0)

@router.post(
    '/create-tax',
    tags=["Admin Taxes"],
    summary="Create System Tax Record",
    description="Endpoint for creating a new system tax entry for admin panel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Taxes", "CreateTax")
@admin_login_required
async def create_tax(
    request: Request,
    body: CreateTaxRequest = Body(default={}),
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

    res = await DatabaseHandler.execute_query("CALL public.create_tax($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_admin_tax_*")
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
    '/get-tax-list',
    tags=["Admin Taxes"],
    summary="Get System Tax List",
    description="Endpoint for retrieving a paginated list of system tax entries.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "VAT 15%",
                                        "percentage": 15.0,
                                        "type_id": 1,
                                        "type_name": "Sales Tax",
                                        "is_system_tax": True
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
@log_api_activity("Taxes", "GetTaxList")
@admin_login_required
async def get_tax_list(
    request: Request,
    body: GetTaxListRequest = Body(default={}),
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
        not (body.search_word or body.id or body.type_id or body.is_vat is not None)
    )

    cache_key = "industry_admin_tax_list_default_all_records" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_tax_list($1)", params=[json.dumps(request_body or {})])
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
    '/get-tax-dropdown-list',
    tags=["Admin Taxes"],
    summary="Get System Tax Dropdown List",
    description="Endpoint for retrieving system tax entries for dropdown selection. Accepts optional 'type' ('sales' or 'purchase') in request body.",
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
                                        "name": "VAT 15%",
                                        "percentage": 15.0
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
@log_api_activity("Taxes", "GetTaxDropdownList")
@admin_login_required
async def get_tax_dropdown_list(
    request: Request,
    body: GetTaxDropdownListRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    payload = dict(request.state.payload or {})
    if body:
        if body.type:
            payload['type'] = body.type
        if body.search_word:
            payload['search_word'] = body.search_word
        if body.type_id:
            payload['type_id'] = body.type_id
        if body.tax_type:
            payload['tax_type'] = body.tax_type
        if body.is_vat is not None:
            payload['is_vat'] = body.is_vat

    tax_type = payload.get('type') or payload.get('tax_type', 'all')
    type_id = payload.get('type_id', 'all')
    is_vat_val = payload.get('is_vat', 'all')
    cache_key = f"industry_admin_tax_dropdown_list_type_{tax_type}_id_{type_id}_vat_{is_vat_val}"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_tax_dropdown_list($1)", params=[json.dumps(payload)])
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
    '/get-tax-form/{rec_id}',
    tags=["Admin Taxes"],
    summary="Get Admin Tax Form",
    description="Endpoint for retrieving single tax entry details by ID for admin panel.",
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
                                    "name": "VAT 15%",
                                    "percentage": 15.0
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
    '/get-tax-form',
    tags=["Admin Taxes"],
    summary="Get Admin Tax Form POST",
    description="Endpoint for retrieving single tax entry details by ID for admin panel.",
    include_in_schema=False
)
@log_api_activity("Taxes", "GetTaxForm")
@admin_login_required
async def get_tax_form(
    request: Request,
    rec_id: int = None,
    body: TaxFormRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    target_id = rec_id or (body.id if body else None)
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    res = await DatabaseHandler.execute_query("CALL public.get_tax_form($1)", params=[json.dumps({'rec_id': target_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response['data'] = res['data']
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response

@router.post(
    '/update-tax',
    tags=["Admin Taxes"],
    summary="Update System Tax",
    description="Endpoint for updating system tax entry details.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Taxes", "UpdateTax")
@admin_login_required
async def update_tax(
    request: Request,
    body: UpdateTaxRequest = Body(default={}),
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

    res = await DatabaseHandler.execute_query("CALL public.update_tax($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_admin_tax_*")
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
    '/delete-tax/{rec_id}',
    tags=["Admin Taxes"],
    summary="Delete System Tax",
    description="Endpoint for deleting a system tax entry by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Tax Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Tax deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/delete-tax',
    tags=["Admin Taxes"],
    summary="Delete System Tax POST",
    description="Endpoint for deleting a system tax entry by ID.",
    include_in_schema=False
)
@log_api_activity("Taxes", "DeleteTax")
@admin_login_required
async def delete_tax(
    request: Request,
    rec_id: int = None,
    body: TaxDeleteRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    target_id = rec_id or (body.id if body else None)
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    res = await DatabaseHandler.execute_query("CALL public.delete_tax($1)", params=[json.dumps({'rec_id': target_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_admin_tax_*")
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
