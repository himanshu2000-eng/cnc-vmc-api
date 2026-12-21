import json
from typing import Optional
from fastapi import APIRouter, Request, Body, Depends
from sqlalchemy import Column, Integer, String

from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from application.schemas.request.industry_country_master import (
    GetIndustryCountryMasterListRequest,
    CreateIndustryCountryMasterRequest,
    UpdateIndustryCountryMasterRequest,
    GetCountryDropdownRequest
)
from config import ProjectConfig

from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary

router = APIRouter()


class industry_country_master(Base):
    __tablename__ = 'industry_country_master'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)


@router.post('/get-industry-country-master-list',
             tags=["Industry Country Master"],
             summary="Get Industry Country Master List",
             description="Retrieves a paginated list of industry country masters with optional search_word filter.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Country list fetched successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "total_records": 10,
                                         "total_pages": 1,
                                         "page_size": 10,
                                         "data": [
                                             {"id": 1, "name": "United States"},
                                             {"id": 2, "name": "Canada"}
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
@log_api_activity("IndustryCountryMaster", "GetList")
@admin_login_required
async def get_industry_country_master_list(
    request: Request,
    body: GetIndustryCountryMasterListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload validated by `GetIndustryCountryMasterListRequest`.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCountryMaster", "GetList")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_country_master_list($1)` 
            passing serialized JSON payload.

        Response Processing:
            Returns all country records matching search criteria in a direct array under `data`.

        Response:
            Returns code=0, status=True, and list of country objects in `data` field on success.
            Returns code=1, status=False if database operation fails.

        Purpose:
            Provides administrative users with country master data for dropdowns and forms.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

 
    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_country_master_list($1)",
        params=[json.dumps(request_body or {})]
    )

    if res['status']:
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post('/create-industry-country-master',
             tags=["Industry Country Master"],
             summary="Create Industry Country Master",
             description="Creates a new country master record in the system.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Country master created successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Country master created successfully!"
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
@log_api_activity("IndustryCountryMaster", "Create")
@admin_login_required
async def create_industry_country_master(
    request: Request,
    body: CreateIndustryCountryMasterRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload validated by `CreateIndustryCountryMasterRequest`.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCountryMaster", "Create")`.

        Database Integration:
            Invokes stored procedure `CALL public.create_industry_country_master($1)` 
            passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message on creation.
            Returns code=1, status=False if input is invalid or DB operation fails.

        Purpose:
            Enables creation of new country master entities in the database.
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
        "CALL public.create_industry_country_master($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'Country master created successfully!'
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.post('/update-industry-country-master',
             tags=["Industry Country Master"],
             summary="Update Industry Country Master",
             description="Updates an existing country master record.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Country master updated successfully",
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
@log_api_activity("IndustryCountryMaster", "Update")
@admin_login_required
async def update_industry_country_master(
    request: Request,
    body: UpdateIndustryCountryMasterRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing mandatory `res_id` or `id` (int) 
            and optional `name` (string).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCountryMaster", "Update")`.

        Database Integration:
            Invokes stored procedure `CALL public.update_industry_country_master($1)` 
            passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message on update.
            Returns code=1, status=False if record ID is invalid or update fails.

        Purpose:
            Provides authorized users the ability to update existing country master records.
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
        "CALL public.update_industry_country_master($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'Data has been updated successfully!'
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get('/delete-industry-country-master/{country_id}',
            tags=["Industry Country Master"],
            summary="Delete Industry Country Master",
            description="Deletes a country master record by country ID.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "Country master deleted successfully",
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
@log_api_activity("IndustryCountryMaster", "Delete")
@admin_login_required
async def delete_industry_country_master(
    country_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `country_id` as a URL path parameter (integer).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCountryMaster", "Delete")`.

        Database Integration:
            Invokes stored procedure `CALL public.delete_industry_country_master($1)` 
            passing serialized JSON payload `{"rec_id": country_id}`.

        Response:
            Returns code=0, status=True, and success message on deletion.
            Returns code=1, status=False if record is referenced or deletion fails.

        Purpose:
            Deletes an unreferenced country master record while safeguarding referential integrity.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_industry_country_master($1)",
        params=[json.dumps({'rec_id': country_id})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False, 'message': sp_data.get('message', 'Operation failed.')})
        else:
            response['message'] = 'Record has been deleted successfully!'
    else:
        response.update({
            'code': 1,
            'status': False
        })

    return response


@router.get('/get-country-dropdown',
            tags=["Industry Country Master"],
            summary="Get Country Dropdown",
            description="Retrieves all country records (id, name) for dropdown selection.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "Country dropdown fetched successfully",
                                    "value": {
                                        "code": 0,
                                        "status": True,
                                        "data": [
                                            {"id": 1, "name": "India"},
                                            {"id": 2, "name": "United States"}
                                        ]
                                    }
                                }
                            }
                        }
                    }
                }
            })
@log_api_activity("IndustryCountryMaster", "GetDropdown")
@login_required
async def get_country_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No payload required.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryCountryMaster", "GetDropdown")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_country_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of country objects (id, name).
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_country_dropdown($1)",
        params=[json.dumps({})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict):
            response.update(sp_data)
        elif isinstance(sp_data, list):
            response['data'] = sp_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response

