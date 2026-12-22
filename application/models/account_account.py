import json
from typing import Optional
from fastapi import APIRouter, Body, Depends, Query, Request
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String

from application import Base
from application.models.mobile_users import admin_login_required, get_auth_dictionary, login_required
from application.models.industry import apply_pagination_filter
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


# ==========================================================
# ADMIN CRUD APIs
# ==========================================================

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


# ==========================================================
# CLIENT CRUD APIs
# ==========================================================

@router.post(
    '/create-client-account-account',
    tags=["Client Accounts"],
    summary="Create Client Account",
    description="Endpoint for creating an account entry in the client portal.",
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
    '/create-client-account',
    tags=["Client Accounts"],
    summary="Create Client Account Alias",
    description="Alias endpoint for creating an account entry in client portal.",
    include_in_schema=False
)
@log_api_activity("Accounts", "CreateClientAccount")
@login_required
async def create_client_account_account(
    request: Request,
    body: CreateAccountAccountRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or (body.model_dump() if hasattr(body, 'model_dump') else {}) or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id
    data['request_user_id'] = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    data['is_super_user'] = dictionary['data'].get('is_super_user', False)

    res = await DatabaseHandler.execute_query(
        "CALL public.create_client_account_account($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('status'):
                try:
                    keys = await cache.keys("industry_client_customer_coa_list_*")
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
    '/create-client-account-account-template',
    tags=["Admin Accounts"],
    summary="Create Client Account Template",
    description="Create a shared account template for client accounts."
)
@log_api_activity("Accounts", "CreateClientAccountTemplate")
@admin_login_required
async def create_client_account_account_template(
    request: Request,
    body: CreateAccountAccountRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'message': 'success', 'status': True}
    data_dict = dict(request.state.payload or (body.model_dump() if hasattr(body, 'model_dump') else {}) or {})

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_account_account_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db.get('status'):
        res_data = res_db.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    '/get-client-account-account-list',
    tags=["Client Accounts"],
    summary="Get Client Account List",
    description="Endpoint for retrieving accounts list for client users.",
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
    '/get-client-account-list',
    tags=["Client Accounts"],
    summary="Get Client Account List Alias",
    description="Alias endpoint for retrieving client accounts list.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetClientAccountList")
@login_required
async def get_client_account_account_list(
    request: Request,
    body: GetAccountAccountListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    fs_id = dictionary['data'].get('industry_id')
    request_body['industry_id'] = fs_id

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or body.column or body.account_type_id)
    )

    cache_key = f"industry_client_customer_coa_list_fs_{fs_id}_default_all_records" if (use_cache and fs_id) else None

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
        "CALL public.get_client_account_account_list($1)",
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


@router.post(
    '/get-client-account-account-list-template',
    tags=["Admin Accounts"],
    summary="Get Client Account List Templates",
    description="Retrieve a list of client account templates for administrative users."
)
@log_api_activity("Accounts", "GetClientAccountListTemplate")
@admin_login_required
async def get_client_account_account_list_template(
    request: Request,
    body: GetAccountAccountListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'message': 'success', 'status': True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_template_list($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db.get('status'):
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.get(
    '/get-account-account-template-dropdown/{customer_id}',
    tags=["Admin Accounts"],
    summary="Get Chart of Accounts Template Dropdown",
    description="Returns the customer's Chart of Accounts, or default templates when the customer has none."
)
@log_api_activity("Accounts", "GetAccountAccountTemplateDropdown")
@admin_login_required
async def get_account_account_template_dropdown(
    request: Request,
    customer_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_template_dropdown($1)",
        params=[json.dumps({'customer_id': customer_id})]
    )
    if res_db.get('status'):
        data = res_db.get('data') or {}
        if isinstance(data, dict):
            response = {'code': 0, 'status': True, 'data': data.get('data', [])}
            if data.get('status') is False:
                response.update(data)
            return response
        return {'code': 0, 'status': True, 'data': data if isinstance(data, list) else []}

    return {'code': 1, 'status': False, 'message': res_db.get('message', 'Operation failed.')}


@router.post(
    '/get-client-account-account-form-template',
    tags=["Admin Accounts"],
    summary="Get Client Account Form Template",
    description="Get form details for an account template."
)
@log_api_activity("Accounts", "GetClientAccountFormTemplate")
@admin_login_required
async def get_client_account_account_form_template(
    request: Request,
    body: Optional[AccountAccountFormRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'message': 'success', 'status': True}
    data_dict = request.state.payload or {}
    if not data_dict and body:
        data_dict = body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_form_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db.get('status'):
        res_data = res_db.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    '/update-client-account-account-template',
    tags=["Admin Accounts"],
    summary="Update Client Account Template",
    description="Update an existing account template."
)
@log_api_activity("Accounts", "UpdateClientAccountTemplate")
@admin_login_required
async def update_client_account_account_template(
    request: Request,
    body: UpdateAccountAccountRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'message': 'success', 'status': True}
    data_dict = request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_account_account_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db.get('status'):
        res_data = res_db.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.get(
    '/get-client-account-account-form/{rec_id}',
    tags=["Client Accounts"],
    summary="Get Client Account Form by ID",
    description="Endpoint for retrieving single account details by ID for client users.",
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
    '/get-client-account-account-form',
    tags=["Client Accounts"],
    summary="Get Client Account Form POST",
    description="Endpoint for retrieving single account details by ID via POST body in client panel.",
    include_in_schema=False
)
@router.get(
    '/get-client-account-form/{rec_id}',
    tags=["Client Accounts"],
    summary="Get Client Account Form Alias",
    description="Alias endpoint for retrieving single account details by ID.",
    include_in_schema=False
)
@router.post(
    '/get-client-account-form',
    tags=["Client Accounts"],
    summary="Get Client Account Form POST Alias",
    description="Alias endpoint for retrieving single account details by ID via POST body in client panel.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetClientAccountForm")
@login_required
async def get_client_account_account_form(
    request: Request,
    rec_id: Optional[int] = None,
    body: Optional[AccountAccountFormRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    target_id = rec_id or (body.id or body.rec_id if body else None)
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    fs_id = dictionary['data'].get('industry_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_account_form($1)",
        params=[json.dumps({'rec_id': target_id, 'industry_id': fs_id})]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Record not found.')})

    return response


@router.post(
    '/update-client-account-account',
    tags=["Client Accounts"],
    summary="Update Client Account",
    description="Endpoint for updating account details in client portal.",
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
    '/update-client-account',
    tags=["Client Accounts"],
    summary="Update Client Account Alias",
    description="Alias endpoint for updating account details in client portal.",
    include_in_schema=False
)
@log_api_activity("Accounts", "UpdateClientAccount")
@login_required
async def update_client_account_account(
    request: Request,
    body: UpdateAccountAccountRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id
    data['request_user_id'] = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    data['is_super_user'] = dictionary['data'].get('is_super_user', False)

    res = await DatabaseHandler.execute_query(
        "CALL public.update_client_account_account($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('status'):
                try:
                    keys = await cache.keys("industry_client_customer_coa_list_*")
                    if fs_id:
                        keys.extend(await cache.keys(f"*account_*fs_{fs_id}*"))
                    else:
                        keys.extend(await cache.keys("industry_client_account_*"))
                    keys = list(set(keys))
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
    '/delete-client-account-account/{rec_id}',
    tags=["Client Accounts"],
    summary="Delete Client Account",
    description="Endpoint for deleting an account by ID in client portal.",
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
    '/delete-client-account-account',
    tags=["Client Accounts"],
    summary="Delete Client Account POST",
    description="Endpoint for deleting an account by ID via POST body in client portal.",
    include_in_schema=False
)
@router.get(
    '/delete-client-account/{rec_id}',
    tags=["Client Accounts"],
    summary="Delete Client Account Alias",
    description="Alias endpoint for deleting an account by ID in client portal.",
    include_in_schema=False
)
@router.post(
    '/delete-client-account',
    tags=["Client Accounts"],
    summary="Delete Client Account POST Alias",
    description="Alias endpoint for deleting an account by ID via POST body in client portal.",
    include_in_schema=False
)
@log_api_activity("Accounts", "DeleteClientAccount")
@login_required
async def delete_client_account_account(
    request: Request,
    rec_id: Optional[int] = None,
    body: Optional[AccountAccountDeleteRequest] = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    target_id = rec_id or (body.id or body.rec_id if body else None)
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    fs_id = dictionary['data'].get('industry_id')
    payload = {
        'rec_id': target_id,
        'industry_id': fs_id,
        'request_user_id': dictionary['data'].get('user_id') or dictionary['data'].get('id'),
        'is_super_user': dictionary['data'].get('is_super_user', False)
    }

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_client_account_account($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_client_customer_coa_list_*")
                if fs_id:
                    keys.extend(await cache.keys(f"*account_*fs_{fs_id}*"))
                else:
                    keys.extend(await cache.keys("industry_client_account_*"))
                keys = list(set(keys))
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
    '/delete-client-account-account-template/{rec_id}',
    tags=["Admin Accounts"],
    summary="Delete Client Account Template",
    description="Delete an account template by ID."
)
@log_api_activity("Accounts", "DeleteClientAccountTemplate")
@admin_login_required
async def delete_client_account_account_template(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'message': 'success', 'status': True}
    res_db = await DatabaseHandler.execute_query(
        "CALL public.delete_account_account_template($1)",
        params=[json.dumps({'rec_id': rec_id})]
    )

    if res_db.get('status'):
        res_data = res_db.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.get(
    '/get-client-account-account-dropdown',
    tags=["Client Accounts"],
    summary="Get Client Account Dropdown",
    description="Retrieves a list of accounts for dropdown selection in client portal.",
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
    '/get-client-account-dropdown',
    tags=["Client Accounts"],
    summary="Get Client Account Dropdown Alias",
    description="Alias endpoint for retrieving client accounts dropdown.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetClientAccountDropdown")
@login_required
async def get_client_account_account_dropdown(
    request: Request,
    search_word: Optional[str] = Query(None, description="Optional search keyword."),
    account_type_id: Optional[int] = Query(None, description="Filter by account type ID."),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    fs_id = dictionary['data'].get('industry_id')
    payload = {'industry_id': fs_id}
    if search_word:
        payload['search_word'] = search_word.strip()
    if account_type_id:
        payload['account_type_id'] = account_type_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_account_account_dropdown($1)",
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


# ==========================================================
# CLIENT ACCOUNT SETTINGS APIs
# ==========================================================

@router.get(
    '/get-client-default-accounts',
    tags=["Client Accounts"],
    summary="Get Client Default Accounts",
    description="Retrieves default account settings from the customer on the current Industry's active subscription."
)
@router.get(
    '/get-client-account-settings',
    tags=["Client Accounts"],
    summary="Get Client Account Settings (Legacy Alias)",
    description="Retrieves default account settings from the customer on the current Industry's active subscription.",
    include_in_schema=False
)
@log_api_activity("Accounts", "GetClientDefaultAccounts")
@login_required
async def get_client_default_accounts(
    request: Request,
    body: Optional[GetClientAccountSettingsRequest] = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    session_fs_id = dictionary['data'].get('industry_id')
    fs_id = session_fs_id
    if not fs_id:
        return {'code': 1, 'status': False, 'message': 'Industry ID is missing from the current session.'}
    payload = {'industry_id': fs_id}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_default_accounts($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


get_client_account_settings = get_client_default_accounts



@router.post(
    '/edit-client-default-accounts',
    tags=["Client Accounts"],
    summary="Edit Client Default Accounts",
    description="Updates the default account settings for the fuel station from session."
)
@router.post(
    '/edit-client-account-settings',
    tags=["Client Accounts"],
    summary="Edit Client Account Settings (Legacy Alias)",
    description="Updates the default account settings for the fuel station from session.",
    include_in_schema=False
)
@log_api_activity("Accounts", "EditClientAccountSettings")
@login_required
async def edit_client_account_settings(
    request: Request,
    body: EditClientAccountSettingsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id
    data['request_user_id'] = dictionary['data'].get('user_id') or dictionary['data'].get('id')
    data['is_super_user'] = dictionary['data'].get('is_super_user', False)

    res = await DatabaseHandler.execute_query(
        "CALL public.edit_client_account_settings($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if response.get('status'):
                try:
                    if fs_id:
                        keys = await cache.keys(f"*account_*fs_{fs_id}*")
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
