import json
from typing import Optional
from fastapi import APIRouter, Request, Body, Depends
from sqlalchemy import Column, ForeignKey, Integer, String

from application import Base
from config import ProjectConfig
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from application.models.industry import apply_pagination_filter
from application.schemas.request.industry_city_master import (
    GetIndustryCityMasterListRequest,
    CreateIndustryCityMasterRequest,
    UpdateIndustryCityMasterRequest,
    GetCityDropdownRequest
)
from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary

router = APIRouter()


class industry_city_master(Base):
    __tablename__ = 'industry_city_master'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    state_id = Column(Integer, ForeignKey("industry_state_master.id"), nullable=True)


@router.post('/get-industry-city-master-list',
             tags=["Industry City Master"],
             summary="Get Industry City Master List",
             description="Retrieves a paginated list of city master records with optional search_word and state_id filters.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "City master list fetched successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "total_records": 50,
                                         "total_pages": 5,
                                         "page_size": 10,
                                         "data": [
                                             {"id": 1, "name": "Los Angeles", "state_id": 1, "state_id_name": "California"},
                                             {"id": 2, "name": "San Francisco", "state_id": 1, "state_id_name": "California"}
                                         ]
                                     }
                                 },
                                 "failure": {
                                     "summary": "Database operation failed",
                                     "value": {
                                         "code": 1,
                                         "status": False
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("IndustryCityMaster", "GetList")
@admin_login_required
async def get_industry_city_master_list(
    request: Request,
    body: GetIndustryCityMasterListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload validated by `GetIndustryCityMasterListRequest`.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCityMaster", "GetList")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_city_master_list($1)` 
            passing serialized JSON payload.

        Caching:
            Implements default Redis caching for non-filtered requests.

        Response:
            Returns code=0, status=True, and list of city objects in `data` field on success.
            Returns code=1, status=False if database operation fails.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    page = body.page or 1
    limit = body.limit or 10
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or getattr(body, 'column', None))
    )

    cache_key = "industry_city_master_list_default_all_records" if use_cache else None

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
        "CALL public.get_industry_city_master_list($1)",
        params=[json.dumps(request_body or {})]
    )

    if res['status']:
        res_data = res.get('data')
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


@router.post('/create-industry-city-master',
             tags=["Industry City Master"],
             summary="Create Industry City Master",
             description="Creates a new city master record in the system.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "City master created successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "City master created successfully!"
                                     }
                                 },
                                 "failure": {
                                     "summary": "Validation error or operation failed",
                                     "value": {
                                         "code": 1,
                                         "status": False
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("IndustryCityMaster", "Create")
@admin_login_required
async def create_industry_city_master(
    request: Request,
    body: CreateIndustryCityMasterRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload validated by `CreateIndustryCityMasterRequest`.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCityMaster", "Create")`.

        Database Integration:
            Invokes stored procedure `CALL public.create_industry_city_master($1)`.

        Response:
            Returns code=0, status=True, and success message on creation.
            Returns code=1, status=False if input is invalid or DB operation fails.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.create_industry_city_master($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'City master created successfully!'
            try:
                keys = await cache.keys("industry_city_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.post('/update-industry-city-master',
             tags=["Industry City Master"],
             summary="Update Industry City Master",
             description="Updates an existing city master record.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "City master updated successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Data has been updated successfully!"
                                     }
                                 },
                                 "failure": {
                                     "summary": "Validation failure or record not found",
                                     "value": {
                                         "code": 1,
                                         "status": False
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("IndustryCityMaster", "Update")
@admin_login_required
async def update_industry_city_master(
    request: Request,
    body: UpdateIndustryCityMasterRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing mandatory `res_id` or `id` (int) 
            and optional `name` (string) and `state_id` (int).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCityMaster", "Update")`.

        Database Integration:
            Invokes stored procedure `CALL public.update_industry_city_master($1)`.

        Response:
            Returns code=0, status=True, and success message on update.
            Returns code=1, status=False if record ID is invalid or update fails.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.update_industry_city_master($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'Data has been updated successfully!'
            try:
                keys = await cache.keys("industry_city_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get('/delete-industry-city-master/{city_id}',
            tags=["Industry City Master"],
            summary="Delete Industry City Master",
            description="Deletes a city master record by city ID.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "City master deleted successfully",
                                    "value": {
                                        "code": 0,
                                        "status": True,
                                        "message": "Record has been deleted successfully!"
                                    }
                                },
                                "failure": {
                                    "summary": "Deletion blocked or failed",
                                    "value": {
                                        "code": 1,
                                        "status": False
                                    }
                                }
                            }
                        }
                    }
                }
            })
@log_api_activity("IndustryCityMaster", "Delete")
@admin_login_required
async def delete_industry_city_master(
    city_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `city_id` as a URL path parameter (integer).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCityMaster", "Delete")`.

        Database Integration:
            Invokes stored procedure `CALL public.delete_industry_city_master($1)` 
            passing serialized JSON payload `{"rec_id": city_id}`.

        Response:
            Returns code=0, status=True, and success message on deletion.
            Returns code=1, status=False if record is referenced or deletion fails.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_industry_city_master($1)",
        params=[json.dumps({'rec_id': city_id})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'Record has been deleted successfully!'
            try:
                keys = await cache.keys("industry_city_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get('/get-city-dropdown',
            tags=["Industry City Master"],
            summary="Get City Dropdown",
            description="Retrieves list of cities (id, name, state_id) for a specific state_id. Requires state_id; returns empty data list if state_id is missing or invalid. Cached state-wise.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "City dropdown fetched successfully",
                                    "value": {
                                        "code": 0,
                                        "status": True,
                                        "data": [
                                            {"id": 1, "name": "Ahmedabad", "state_id": 1},
                                            {"id": 2, "name": "Surat", "state_id": 1}
                                        ]
                                    }
                                },
                                "empty": {
                                    "summary": "Missing state_id",
                                    "value": {
                                        "code": 0,
                                        "status": True,
                                        "data": []
                                    }
                                }
                            }
                        }
                    }
                }
            })
@router.get('/get-city-dropdown/{state_id}', include_in_schema=False)
@log_api_activity("IndustryCityMaster", "GetDropdown")
@login_required
async def get_city_dropdown(
    request: Request,
    state_id: Optional[int] = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing optional `state_id` (int).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCityMaster", "GetDropdown")`.

        Caching:
            If `state_id` is missing or <= 0, returns code=0, status=True, data=[].
            Otherwise, uses Redis cache key `industry_city_dropdown_state_{state_id}`.

        Database Integration:
            Invokes stored procedure `CALL public.get_city_dropdown($1)`.
    """
    response = {'code': 0, 'status': True}

    if not state_id or state_id <= 0:
        response['data'] = []
        return response

    cache_key = f"industry_city_dropdown_state_{state_id}"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res = await DatabaseHandler.execute_query(
        "CALL public.get_city_dropdown($1)",
        params=[json.dumps({'state_id': state_id})]
    )

    if res['status']:
        sp_data = res.get('data')
        cities_list = []
        if isinstance(sp_data, dict):
            cities_list = sp_data.get('data', [])
        elif isinstance(sp_data, list):
            cities_list = sp_data
        
        response['data'] = cities_list

        try:
            await cache.set(cache_key, json.dumps(cities_list), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response

