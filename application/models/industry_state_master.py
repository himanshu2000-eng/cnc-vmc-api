import json
from typing import Optional
from fastapi import APIRouter, Request, Body, Depends
from sqlalchemy import Column, ForeignKey, Integer, String

from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from application.schemas.request.industry_state_master import (
    GetIndustryStateMasterListRequest,
    CreateIndustryStateMasterRequest,
    UpdateIndustryStateMasterRequest,
    GetStateDropdownRequest
)
from config import ProjectConfig

from application.models.mobile_users import admin_login_required, login_required, get_auth_dictionary

router = APIRouter()


class industry_state_master(Base):
    __tablename__ = 'industry_state_master'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    country_id = Column(Integer, ForeignKey("industry_country_master.id"), nullable=True)


@router.post('/get-industry-state-master-list',
             tags=["Industry State Master"],
             summary="Get Industry State Master List",
             description="Retrieves a paginated list of state master records with optional search_word and country_id filters.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "State master list fetched successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "total_records": 50,
                                         "total_pages": 5,
                                         "page_size": 10,
                                         "data": [
                                             {"id": 1, "name": "California", "country_id": 1, "country_id_name": "United States"},
                                             {"id": 2, "name": "Texas", "country_id": 1, "country_id_name": "United States"}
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
@log_api_activity("IndustryStateMaster", "GetList")
@admin_login_required
async def get_industry_state_master_list(
    request: Request,
    body: GetIndustryStateMasterListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload validated by `GetIndustryStateMasterListRequest`.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryStateMaster", "GetList")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_state_master_list($1)` 
            passing serialized JSON payload.

        Response Processing:
            Returns all state records matching search criteria in a direct array under `data`.

        Response:
            Returns code=0, status=True, and list of state objects in `data` field on success.
            Returns code=1, status=False if database operation fails.

        Purpose:
            Provides administrative users with state master data for dropdowns and forms.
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
        "CALL public.get_industry_state_master_list($1)",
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


@router.post('/create-industry-state-master',
             tags=["Industry State Master"],
             summary="Create Industry State Master",
             description="Creates a new state master record in the system.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "State master created successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "State master created successfully!"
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
@log_api_activity("IndustryStateMaster", "Create")
@admin_login_required
async def create_industry_state_master(
    request: Request,
    body: CreateIndustryStateMasterRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload validated by `CreateIndustryStateMasterRequest`.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryStateMaster", "Create")`.

        Database Integration:
            Invokes stored procedure `CALL public.create_industry_state_master($1)` 
            passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message on creation.
            Returns code=1, status=False if input is invalid or DB operation fails.

        Purpose:
            Enables creation of new state master entities in the database.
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
        "CALL public.create_industry_state_master($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'State master created successfully!'
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.post('/update-industry-state-master',
             tags=["Industry State Master"],
             summary="Update Industry State Master",
             description="Updates an existing state master record.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "State master updated successfully",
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
@log_api_activity("IndustryStateMaster", "Update")
@admin_login_required
async def update_industry_state_master(
    request: Request,
    body: UpdateIndustryStateMasterRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing mandatory `res_id` or `id` (int) 
            and optional `name` (string) and `country_id` (int).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryStateMaster", "Update")`.

        Database Integration:
            Invokes stored procedure `CALL public.update_industry_state_master($1)` 
            passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message on update.
            Returns code=1, status=False if record ID is invalid or update fails.

        Purpose:
            Provides authorized users the ability to update existing state master records.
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
        "CALL public.update_industry_state_master($1)",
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


@router.get('/delete-industry-state-master/{state_id}',
            tags=["Industry State Master"],
            summary="Delete Industry State Master",
            description="Deletes a state master record by state ID.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "State master deleted successfully",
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
@log_api_activity("IndustryStateMaster", "Delete")
@admin_login_required
async def delete_industry_state_master(
    state_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `state_id` as a URL path parameter (integer).

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryStateMaster", "Delete")`.

        Database Integration:
            Invokes stored procedure `CALL public.delete_industry_state_master($1)` 
            passing serialized JSON payload `{"rec_id": state_id}`.

        Response:
            Returns code=0, status=True, and success message on deletion.
            Returns code=1, status=False if record is referenced or deletion fails.

        Purpose:
            Deletes an unreferenced state master record while safeguarding referential integrity.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_industry_state_master($1)",
        params=[json.dumps({'rec_id': state_id})]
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


@router.get('/get-state-dropdown',
            tags=["Industry State Master"],
            summary="Get State Dropdown",
            description="Retrieves all state records (id, name) for India-based dropdown selection without caching.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "State dropdown fetched successfully",
                                    "value": {
                                        "code": 0,
                                        "status": True,
                                        "data": [
                                            {"id": 1, "name": "Gujarat"},
                                            {"id": 2, "name": "Maharashtra"}
                                        ]
                                    }
                                }
                            }
                        }
                    }
                }
            })
@log_api_activity("IndustryStateMaster", "GetDropdown")
@login_required
async def get_state_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives optional JSON request payload.

        Permission Validation:
            Records activity log via `@log_api_activity("IndustryStateMaster", "GetDropdown")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_state_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of state objects (id, name) without caching.
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_state_dropdown($1)",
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

