from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Boolean, Column, ForeignKey, Integer
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.mobile_users_industry_rel import (
    CreateMobileUsersIndustryRelRequest,
    GetMobileUsersIndustryRelListRequest,
    GetIndustryMobileUsersRelListRequest
)
import json

router = APIRouter()


class mobile_users_industry_rel(Base):
    __tablename__ = 'mobile_users_industry_rel'

    id = Column(Integer, primary_key=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    user_role_id = Column(Integer, ForeignKey("user_role.id"), nullable=True)
    has_all_branch_access = Column(Boolean, nullable=True, default=True)


@router.post(
    '/create-mobile-users-industry-rel',
    tags=["Mobile Users Industry Rel"],
    summary="Create Mobile User Industry Relation",
    description="Endpoint for creating a new relation between a mobile user and a fuel station with a user role.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Relation Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Mobile user fuel station relation created successfully.",
                                "data": {"id": 1}
                            }
                        },
                        "access_denied": {
                            "summary": "Access Denied",
                            "value": {
                                "code": 0,
                                "message": "Access Denied.",
                                "status": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("MobileUsersIndustryRel", "CreateMobileUsersIndustryRel")
@admin_login_required
async def create_mobile_users_industry_rel(
    request: Request,
    body: CreateMobileUsersIndustryRelRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateMobileUsersIndustryRelRequest` body containing `industry_id`, `mobile_user_id` (or `user_id`), and `user_role_id`.

        Permission Check:
            Verifies `admin_manage_users` permission in dictionary.

        Database Integration:
            Invokes stored procedure `public.create_mobile_users_industry_rel($1)` with JSON payload.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': '...', 'data': {'id': ...} }` on success or error response on failure.

        Purpose:
            Associates a mobile user with a fuel station and role.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_mobile_users_industry_rel($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_mobile_users_industry_rel_list_*")
                rel_keys = await cache.keys("industry_mobile_users_*")
                all_keys = list(set((keys or []) + (rel_keys or [])))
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
    '/delete-mobile-users-industry-rel/{rec_id}',
    tags=["Mobile Users Industry Rel"],
    summary="Delete Mobile User Industry Relation",
    description="Endpoint for deleting a mobile user fuel station relation record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Relation Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Record has been deleted successfully!"
                            }
                        },
                        "access_denied": {
                            "summary": "Access Denied",
                            "value": {
                                "code": 0,
                                "message": "Access Denied.",
                                "status": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("MobileUsersIndustryRel", "DeleteMobileUsersIndustryRel")
@admin_login_required
async def delete_mobile_users_industry_rel(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying relation ID to delete.

        Permission Check:
            Verifies `admin_manage_users` permission in dictionary.

        Database Integration:
            Invokes stored procedure `public.delete_mobile_users_industry_rel($1)` passing `{ 'rec_id': rec_id }`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Record has been deleted successfully!' }` or error message on failure.

        Purpose:
            Deletes a mobile user fuel station relation.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_mobile_users_industry_rel($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_mobile_users_industry_rel_list_*")
                rel_keys = await cache.keys("industry_mobile_users_*")
                all_keys = list(set((keys or []) + (rel_keys or [])))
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
    '/get-mobile-users-industry-rel-list',
    tags=["Mobile Users Industry Rel"],
    summary="Get Mobile User Industry Relation List",
    description="Endpoint for retrieving a paginated list of mobile user fuel station relations filtered by user_id.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Relations List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "industry_id": 1,
                                        "industry_name": "Station A",
                                        "mobile_user_id": 1,
                                        "mobile_user_name": "John Doe",
                                        "user_role_id": 1,
                                        "user_role_name": "Manager"
                                    }
                                ]
                            }
                        },
                        "access_denied": {
                            "summary": "Access Denied",
                            "value": {
                                "code": 0,
                                "message": "Access Denied.",
                                "status": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("MobileUsersIndustryRel", "GetMobileUsersIndustryRelList")
@admin_login_required
async def get_mobile_users_industry_rel_list(
    request: Request,
    body: GetMobileUsersIndustryRelListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetMobileUsersIndustryRelListRequest` body containing optional filters (`user_id` or `mobile_user_id`, `page`, `limit`).

        Permission Check:
            Verifies `admin_manage_users` permission in dictionary.

        Database Integration:
            Invokes stored procedure `public.get_mobile_users_industry_rel_list($1)` to fetch paginated relation records.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page_size': ..., 'data': [...] }`.

        Purpose:
            Retrieves list of mobile user fuel station relations filtered by user_id.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_users'):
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
        not (body.user_id or getattr(body, 'mobile_user_id', None) or getattr(body, 'industry_id', None))
    )

    cache_key = "industry_mobile_users_industry_rel_list_default_all_records" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_admin_mobile_users_industry_rel_list($1)", params=[json.dumps(request_body or {})])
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
    '/get-industry-mobile-users-rel-list',
    tags=["Mobile Users Industry Rel"],
    summary="Get Industry Mobile Users Relation List",
    description="Endpoint for retrieving a paginated list of mobile user relations filtered by industry_id.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Relations List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "industry_id": 1,
                                        "industry_name": "Station A",
                                        "mobile_user_id": 1,
                                        "mobile_user_name": "John Doe",
                                        "user_role_id": 1,
                                        "user_role_name": "Manager"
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
@log_api_activity("MobileUsersIndustryRel", "GetIndustryMobileUsersRelList")
@admin_login_required
async def get_industry_mobile_users_rel_list(
    request: Request,
    body: GetIndustryMobileUsersRelListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetIndustryMobileUsersRelListRequest` body containing `industry_id`, `page`, `limit`.

        Permission Check:
            Verifies `admin_manage_users` permission in dictionary.

        Database Integration:
            Invokes stored procedure `public.get_mobile_users_industry_rel_list($1)` passing `industry_id` filter.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page_size': ..., 'data': [...] }`.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    request_body = dict(request.state.payload or {})
    res_db = await DatabaseHandler.execute_query("CALL public.get_mobile_users_industry_rel_list($1)", params=[json.dumps(request_body or {})])
    if res_db.get('status'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response

