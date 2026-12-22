import json

from typing import Optional

from fastapi import APIRouter, Body, Depends, Query, Request

from sqlalchemy import Boolean, Column, ForeignKey, Integer, String

from application import Base

from application.models.mobile_users import admin_login_required, get_auth_dictionary, login_required

from application.models.mobile_users import apply_pagination_filter

from application.schemas.request.account_account import (
    AccountAccountDeleteRequest,
    AccountAccountFormRequest,
    CreateAccountAccountRequest,
    EditClientAccountSettingsRequest,
    GetAccountAccountDropdownRequest,
    GetAccountAccountListRequest,
    GetClientAccountSettingsRequest,
    UpdateAccountAccountRequest,
)

from config import ProjectConfig

from services.db_service import DatabaseHandler

from services.log_service import log_api_activity

from services.redis_cache_managment import CACHE_DEFAULT_TIMEOUT, cache

router = APIRouter()

class account_account(Base):
    __tablename__ = 'account_account'

    id = Column(Integer, primary_key=True)
    code = Column(String, nullable=False)
    name = Column(String, nullable=False)
    account_type_id = Column(Integer, ForeignKey("account_type.id"), nullable=False)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    customer_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    parent_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    reconcile = Column(Boolean, nullable=True, default=False)
    is_active = Column(Boolean, nullable=True, default=True)
    allow_manual_entries = Column(Boolean, nullable=True, default=True)
    is_template = Column(Boolean, nullable=True, default=False)
    is_non_trade = Column(Boolean, nullable=True, default=False)

AccountAccount = account_account

@router.post(
    '/create-account-account',
    tags=["Admin Accounts"],
    summary="Create Account (Admin)",
    description="Creates a new account in the system for administrative management.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Account Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account created successfully.",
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
    '/create-account',
    tags=["Admin Accounts"],
    summary="Create Account Alias (Admin)",
    description="Alias endpoint for creating a new account.",
    include_in_schema=False
)
@log_api_activity("Accounts", "CreateAccount")
@admin_login_required
async def create_account_account(
    request: Request,
    body: CreateAccountAccountRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or (body.model_dump() if hasattr(body, 'model_dump') else {}) or {})
    data['industry_id'] = None

    res = await DatabaseHandler.execute_query(
        "CALL public.create_account_account($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('status'):
                try:
                    keys = await cache.keys("industry_admin_account_*")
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
    '/get-account-account-list',
    tags=["Admin Accounts"],
    summary="Get Account List (Admin)",
    description="Retrieves a paginated and filterable list of accounts for administrative review.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Accounts Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "code": "1001",
                                        "name": "Cash on Hand",
                                        "account_type_id": 1,
                                        "account_type_name": "Asset"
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
    '/get-account-list',
    tags=["Admin Accounts"],
    summary="Get Account List Alias (Admin)",
    description="Alias endpoint for retrieving accounts list.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetAccountList")
@admin_login_required
async def get_account_account_list(
    request: Request,
    body: GetAccountAccountListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    request_body['industry_id'] = None
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or body.column or body.account_type_id)
    )

    cache_key = "industry_admin_account_list_default_all_records" if use_cache else None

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

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_list($1)",
        params=[json.dumps(request_body)]
    )

    if res.get('status') and res.get('data'):
        res_data = res.get('data')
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
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response

@router.get(
    '/get-account-account-form/{rec_id}',
    tags=["Admin Accounts"],
    summary="Get Account Form by ID (Admin)",
    description="Retrieves a single account record details by ID for editing/viewing.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Account Found",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "code": "1001",
                                    "name": "Cash on Hand",
                                    "account_type_id": 1,
                                    "account_type_name": "Asset"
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
    '/get-account-account-form',
    tags=["Admin Accounts"],
    summary="Get Account Form POST (Admin)",
    description="Endpoint for retrieving single account details by ID via POST body.",
    include_in_schema=False
)
@router.get(
    '/get-account-form/{rec_id}',
    tags=["Admin Accounts"],
    summary="Get Account Form Alias (Admin)",
    description="Alias endpoint for retrieving single account details by ID.",
    include_in_schema=False
)
@router.post(
    '/get-account-form',
    tags=["Admin Accounts"],
    summary="Get Account Form POST Alias (Admin)",
    description="Alias endpoint for retrieving single account details by ID via POST body.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetAccountForm")
@admin_login_required
async def get_account_account_form(
    request: Request,
    rec_id: Optional[int] = None,
    body: Optional[AccountAccountFormRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    target_id = rec_id or (body.id or body.rec_id if body else None)
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_form($1)",
        params=[json.dumps({'rec_id': target_id, 'industry_id': None})]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Record not found.')})

    return response

@router.post(
    '/update-account-account',
    tags=["Admin Accounts"],
    summary="Update Account (Admin)",
    description="Updates existing account attributes in administrative panel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Account Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/update-account',
    tags=["Admin Accounts"],
    summary="Update Account Alias (Admin)",
    description="Alias endpoint for updating an existing account.",
    include_in_schema=False
)
@log_api_activity("Accounts", "UpdateAccount")
@admin_login_required
async def update_account_account(
    request: Request,
    body: UpdateAccountAccountRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    data['industry_id'] = None

    res = await DatabaseHandler.execute_query(
        "CALL public.update_account_account($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('status'):
                try:
                    keys = await cache.keys("industry_admin_account_*")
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
    '/delete-account-account/{rec_id}',
    tags=["Admin Accounts"],
    summary="Delete Account (Admin)",
    description="Deletes an account entry by ID for administrators.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Account Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Account deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/delete-account-account',
    tags=["Admin Accounts"],
    summary="Delete Account POST (Admin)",
    description="Endpoint for deleting an account by ID via POST body.",
    include_in_schema=False
)
@router.get(
    '/delete-account/{rec_id}',
    tags=["Admin Accounts"],
    summary="Delete Account Alias (Admin)",
    description="Alias endpoint for deleting an account by ID.",
    include_in_schema=False
)
@router.post(
    '/delete-account',
    tags=["Admin Accounts"],
    summary="Delete Account POST Alias (Admin)",
    description="Alias endpoint for deleting an account by ID via POST body.",
    include_in_schema=False
)
@log_api_activity("Accounts", "DeleteAccount")
@admin_login_required
async def delete_account_account(
    request: Request,
    rec_id: Optional[int] = None,
    body: Optional[AccountAccountDeleteRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    target_id = rec_id or (body.id or body.rec_id if body else None)
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_account_account($1)",
        params=[json.dumps({'rec_id': target_id, 'industry_id': None})]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_admin_account_*")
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
    '/get-account-account-dropdown',
    tags=["Admin Accounts"],
    summary="Get Account Dropdown (Admin)",
    description="Retrieves a list of accounts for dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Accounts Dropdown Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "code": "1001", "name": "Cash on Hand", "account_type_id": 1}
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
    '/get-account-dropdown',
    tags=["Admin Accounts"],
    summary="Get Account Dropdown Alias (Admin)",
    description="Alias endpoint for retrieving accounts dropdown.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetAccountDropdown")
@admin_login_required
async def get_account_account_dropdown(
    request: Request,
    search_word: Optional[str] = Query(None, description="Optional search keyword."),
    account_type_id: Optional[int] = Query(None, description="Filter by account type ID."),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    payload = {'industry_id': None}
    if search_word:
        payload['search_word'] = search_word.strip()
    if account_type_id:
        payload['account_type_id'] = account_type_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status'):
        res_data = res.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'status': False, 'message': 'Internal Server Error'})

    return response
