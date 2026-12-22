import json
import logging
from typing import Optional
from fastapi import APIRouter, Request, Body, Depends
from sqlalchemy import Column, Integer, String, ForeignKey

from application import Base
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity
from services.mail_service import EmailHandler
from services.attachment_service import save_attachment
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig, TEST_TO_EMAIL, filestore_url
from application.schemas.request.fuel_company import (
    GetFuelCompanyListRequest,
    CreateFuelCompanyRequest,
    UpdateFuelCompanyRequest,
    UpdateProfileImageRequest
)
from application.models.mobile_users import login_required, admin_login_required, get_auth_dictionary

error_logger = logging.getLogger("uvicorn.error")

router = APIRouter()


from application.models.industry import apply_pagination_filter


class fuel_company(Base):
    __tablename__ = 'fuel_company'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    profile_id = Column(
        Integer,
        ForeignKey("attachments.id"),
        nullable=True
    )


@router.post('/admin-get-fuel-company-list',
             tags=["Fuel Company"],
             summary="Get Fuel Company List",
             description="Retrieves a paginated list of fuel companies with optional search_word filter.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Fuel company list fetched successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "total_records": 10,
                                         "total_pages": 1,
                                         "page_size": 10,
                                         "data": [
                                             {"id": 1, "name": "Shell"}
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
@log_api_activity("FuelCompany", "GetList")
@admin_login_required
async def get_fuel_company_list(
    request: Request,
    body: GetFuelCompanyListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing optional `search_word` (string) filter.

        Permission Validation:
            Records activity log via `@log_api_activity("FuelCompany", "GetList")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_company_list($1)`
            passing serialized JSON payload.

        Response Processing:
            Returns all fuel companies matching search criteria in a direct array under `data`.

        Response:
            Returns code=0, status=True, and list of fuel company objects in `data` field on success.
            Returns code=1, status=False if database operation fails.

        Purpose:
            Provides administrative and operational users with fuel company master records
            for dropdowns, forms, and configuration screens without pagination overhead.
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
    request_body['image_url'] = filestore_url
    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or getattr(body, 'column', None))
    )

    cache_key = "industry_company_list_default_all_records" if use_cache else None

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
        "CALL public.get_fuel_company_list($1)",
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


@router.get('/admin-get-fuel-company-form/{company_id}',
            tags=["Fuel Company"],
            summary="Get Fuel Company Form Details",
            description="Retrieves single fuel company record details by company ID.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "Fuel company form details fetched successfully",
                                    "value": {
                                        "code": 0,
                                        "status": True,
                                        "data": {
                                            "id": 1,
                                            "name": "Shell"
                                        }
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
@log_api_activity("FuelCompany", "GetForm")
@admin_login_required
async def get_fuel_company_form(
    company_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `company_id` as a URL path parameter (integer).

        Permission Validation:
            Records activity log via `@log_api_activity("FuelCompany", "GetForm")`.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_company_form($1)`
            passing serialized JSON payload `{"rec_id": company_id}`.

        Response:
            Returns code=0, status=True, and company detail object in `data` field on success.
            Returns code=1, status=False if database operation fails.

        Purpose:
            Retrieves specific fuel company entity details for form editing and detailed view screens.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_fuel_company_form($1)",
        params=[json.dumps({'rec_id': company_id, 'image_url': filestore_url})]
    )

    if res['status']:
        response['data'] = res.get('data')
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.post('/admin-create-fuel-company',
             tags=["Fuel Company"],
             summary="Create Fuel Company",
             description="Creates a new fuel company record in the system.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Fuel company created successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Fuel company created successfully!"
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
@log_api_activity("FuelCompany", "Create")
@admin_login_required
async def create_fuel_company(
    request: Request,
    body: CreateFuelCompanyRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing `name` (string).

        Permission Validation:
            Records activity log via `@log_api_activity("FuelCompany", "Create")`.

        Database Integration:
            Invokes stored procedure `CALL public.create_fuel_company($1)`
            passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message on creation.
            Returns code=1, status=False if input is invalid or DB operation fails.

        Purpose:
            Enables creation of new fuel company entities in the master database.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})
    if body.document and body.document.base64_data:
        attachment_id = await save_attachment(
            base64_file=body.document.base64_data,
            filename=body.document.filename,
            content_type=body.document.content_type
        )
        data['profile_id'] = attachment_id

    res = await DatabaseHandler.execute_query(
        "CALL public.create_fuel_company($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'Fuel company created successfully!'
            try:
                keys = await cache.keys("industry_company_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.post('/admin-update-fuel-company',
             tags=["Fuel Company"],
             summary="Update Fuel Company",
             description="Updates an existing fuel company record.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Fuel company updated successfully",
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
@log_api_activity("FuelCompany", "Update")
@admin_login_required
async def update_fuel_company(
    request: Request,
    body: UpdateFuelCompanyRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing mandatory `res_id` or `id` (int)
            and optional `name` (string).

        Permission Validation:
            Records activity log via `@log_api_activity("FuelCompany", "Update")`.

        Database Integration:
            Invokes stored procedure `CALL public.update_fuel_company($1)`
            passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message on update.
            Returns code=1, status=False if record ID is invalid or update fails.

        Purpose:
            Provides authorized users the ability to update existing fuel company attributes.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})
    res_id = data.get('res_id') or data.get('id') or data.get('rec_id') or getattr(body, 'res_id', None) or getattr(body, 'id', None) or getattr(body, 'rec_id', None)
    if res_id:
        data['res_id'] = res_id
        data['id'] = res_id

    doc = data.get('document') or getattr(body, 'document', None)
    if doc:
        doc_dict = doc if isinstance(doc, dict) else (doc.model_dump() if hasattr(doc, 'model_dump') else getattr(doc, '__dict__', {}))
        if isinstance(doc_dict, dict) and doc_dict.get('base64_data'):
            try:
                from services.attachment_service import save_attachment
                att_id = await save_attachment(
                    base64_file=doc_dict.get('base64_data'),
                    filename=doc_dict.get('filename', 'profile.png'),
                    content_type=doc_dict.get('content_type', 'image/png')
                )
                if att_id:
                    data['profile_id'] = att_id
            except Exception as e:
                error_logger.error(f"save_attachment failed in update_fuel_company: {e}")

    res = await DatabaseHandler.execute_query(
        "CALL public.update_fuel_company($1)",
        params=[json.dumps(data or {})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, str):
            try:
                sp_data = json.loads(sp_data)
            except Exception:
                pass
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False, 'message': sp_data.get('message', 'Update failed.')})
        else:
            response['message'] = 'Data has been updated successfully!'
            try:
                keys = await cache.keys("industry_company_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Failed to update fuel company.')})

    return response


@router.post('/admin-update-fuel-company-profile/{company_id}',
             tags=["Fuel Company"],
             summary="Update Fuel Company Profile Image",
             description="Updates the profile image attachment of a fuel company.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Fuel company profile image updated successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Profile image updated successfully!"
                                     }
                                 },
                                 "failure": {
                                     "summary": "Validation error or update failed",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Fuel company record not found."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@router.post('/admin-update-fuel-company-profile',
             tags=["Fuel Company"],
             include_in_schema=False)
@log_api_activity("FuelCompany", "UpdateProfileImage")
@admin_login_required
async def update_fuel_company_profile(
    request: Request,
    company_id: Optional[int] = None,
    body: UpdateProfileImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `company_id` via path parameter or JSON request payload (`company_id`, `res_id`, or `id`)
            along with `base64_data`, `filename`, and `content_type`.

        Permission Validation:
            Requires `admin_manage_master_data` permission.

        Profile Image Update Logic:
            1. Retrieves existing `profile_id` for target fuel company as `rec_id`.
            2. Saves new attachment via `save_attachment`.
            3. Updates `fuel_company.profile_id` with new attachment ID.
            4. Deletes previous attachment via `delete_attachment(rec_id)` if `rec_id` exists.

        Response:
            Returns code=0, status=True, and success message on update.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    target_id = company_id or getattr(body, 'company_id', None) or getattr(body, 'res_id', None) or getattr(body, 'id', None)
    if not target_id:
        payload = dict(request.state.payload or {})
        target_id = payload.get('company_id') or payload.get('res_id') or payload.get('id')

    if not target_id:
        return {'code': 1, 'status': False, 'message': 'Fuel company ID is required.'}

    # Step 1: Read existing profile_id as rec_id
    query_res = await DatabaseHandler.execute_query(
        "SELECT id, profile_id FROM fuel_company WHERE id = $1",
        params=[target_id]
    )
    if not query_res['status'] or query_res.get('data') is None:
        return {'code': 1, 'status': False, 'message': 'Fuel company record not found.'}

    db_data = query_res.get('data')
    rec_id = None
    if isinstance(db_data, list):
        if len(db_data) == 0:
            return {'code': 1, 'status': False, 'message': 'Fuel company record not found.'}
        rec_id = db_data[0].get('profile_id')
    elif isinstance(db_data, dict):
        rec_id = db_data.get('profile_id')
    else:
        rec_id = None

    # Step 2: Save new attachment
    try:
        attachment_id = await save_attachment(
            base64_file=body.base64_data,
            filename=body.filename,
            content_type=body.content_type
        )
    except Exception as e:
        error_logger.error(f"save_attachment failed: {e}")
        return {'code': 1, 'status': False, 'message': f'Failed to save attachment: {str(e)}'}

    if not attachment_id:
        return {'code': 1, 'status': False, 'message': 'Failed to save attachment.'}

    # Step 3: Update profile_id in fuel_company
    update_res = await DatabaseHandler.execute_query(
        "UPDATE fuel_company SET profile_id = $1 WHERE id = $2",
        params=[attachment_id, target_id]
    )

    if not update_res['status']:
        return {'code': 1, 'status': False, 'message': 'Failed to update fuel company profile.'}

    # Step 4: Delete old attachment if rec_id exists
    if rec_id:
        try:
            from services.attachment_service import delete_attachment
            await delete_attachment(rec_id)
        except Exception as e:
            error_logger.error(f"Failed to delete old attachment {rec_id}: {e}")

    try:
        keys = await cache.keys("industry_company_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass

    response['message'] = 'Profile image updated successfully!'
    return response


@router.get('/admin-delete-fuel-company/{company_id}',
            tags=["Fuel Company"],
            summary="Delete Fuel Company",
            description="Deletes a fuel company record by company ID.",
            responses={
                200: {
                    "description": "Successful Response",
                    "content": {
                        "application/json": {
                            "examples": {
                                "success": {
                                    "summary": "Fuel company deleted successfully",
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
@log_api_activity("FuelCompany", "Delete")
@admin_login_required
async def delete_fuel_company(
    company_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `company_id` as a URL path parameter (integer).

        Permission Validation:
            Records activity log via `@log_api_activity("FuelCompany", "Delete")`.

        Database Integration:
            Invokes stored procedure `CALL public.delete_fuel_company($1)`
            passing serialized JSON payload `{"rec_id": company_id}`.

        Response:
            Returns code=0, status=True, and success message on deletion.
            Returns code=1, status=False if record is referenced or deletion fails.

        Purpose:
            Deletes an unreferenced fuel company record while safeguarding referential integrity.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_master_data'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_fuel_company($1)",
        params=[json.dumps({'rec_id': company_id})]
    )

    if res['status']:
        sp_data = res.get('data')
        if isinstance(sp_data, dict) and not sp_data.get('success', True):
            response.update({'code': 1, 'status': False})
        else:
            response['message'] = 'Record has been deleted successfully!'
            try:
                keys = await cache.keys("industry_company_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get(
    '/get-machine-type-dropdown',
    tags=["Fuel Company"],
    summary="Get Machine Type Dropdown",
    description="Retrieves machine types dropdown list (id, name).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Machine Type Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Dispensary"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("FuelCompany", "GetMachineTypeDropdown")
@admin_login_required
async def get_machine_type_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No payload required.

        Authentication:
            Requires authenticated user (@admin_login_required). No specific permission required.

        Database Integration:
            Invokes stored procedure `CALL public.get_machine_type_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of machine types (id, name) in `data`.
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_machine_type_dropdown($1)",
        params=[json.dumps({})]
    )

    if res['status']:
        response['data'] = res.get('data') if res.get('data') is not None else []
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get(
    '/get-fuel-company-dropdown',
    tags=["Fuel Company"],
    summary="Get Fuel Company Dropdown",
    description="Retrieves fuel companies dropdown list (id, name).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Company Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Shell"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("FuelCompany", "GetFuelCompanyDropdown")
@admin_login_required
async def get_fuel_company_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No payload required.

        Authentication:

            Requires authenticated user (@admin_login_required). No specific permission required.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_company_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of fuel companies (id, name) in `data`.
    """
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_fuel_company_dropdown($1)",
        params=[json.dumps({'image_url': filestore_url})]
    )

    if res['status']:
        response['data'] = res.get('data') if res.get('data') is not None else []
    else:
        response.update({'code': 1, 'status': False})

    return response



@router.get(
    '/get-fuel-company-tank-dropdown',
    tags=["Fuel Company"],
    summary="Get Fuel Company Tank Dropdown",
    description="Retrieves fuel company tanks dropdown list (id, name).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Company Tank Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Tank Alpha"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("FuelCompany", "GetFuelCompanyTankDropdown")
@login_required
async def get_fuel_company_tank_dropdown(
    request: Request,
    company_id: Optional[int] = None,
    industry_id: Optional[int] = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Optional query parameters `company_id` or `industry_id`.

        Authentication:
            Requires authenticated user (@admin_login_required). No specific permission required.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_company_tank_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of fuel company tanks (id, name) in `data`.
    """
    response = {'code': 0, 'status': True}
    payload = {}
    if company_id is not None:
        payload['company_id'] = company_id
    if industry_id is not None:
        payload['industry_id'] = industry_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_fuel_company_tank_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res['status']:
        response['data'] = res.get('data') if res.get('data') is not None else []
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.get(
    '/get-fuel-company-machine-dropdown',
    tags=["Fuel Company"],
    summary="Get Fuel Company Machine Dropdown",
    description="Retrieves fuel company machines dropdown list (id, name, number_of_nozzle).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Company Machine Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Dispenser 1",
                                        "number_of_nozzle": 4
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
@log_api_activity("FuelCompany", "GetFuelCompanyMachineDropdown")
@login_required
async def get_fuel_company_machine_dropdown(
    request: Request,
    company_id: Optional[int] = None,
    industry_id: Optional[int] = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Optional query parameters `company_id` or `industry_id`.

        Authentication:
            Requires authenticated user (@admin_login_required). No specific permission required.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_company_machine_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of fuel company machines (id, name, number_of_nozzle) in `data`.
    """
    response = {'code': 0, 'status': True}
    payload = {}
    if company_id is not None:
        payload['company_id'] = company_id
    if industry_id is not None:
        payload['industry_id'] = industry_id

    res = await DatabaseHandler.execute_query(
        "CALL public.get_fuel_company_machine_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res['status']:
        response['data'] = res.get('data') if res.get('data') is not None else []
    else:
        response.update({'code': 1, 'status': False})

    return response

@router.get('/test-smtp-server',
             tags=["Settings"],
             summary="Test SMTP Server",
             description="Tests the SMTP mail server connection by attempting to dispatch a test email.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "SMTP Connection Test Successful",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Connection Test Successfull."
                                     }
                                 },
                                 "failure": {
                                     "summary": "SMTP Connection Test Failed",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Connection Test Failed."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("Settings", "mail_server")
@admin_login_required
async def test_smtp_server(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No request payload required.

        Permission Validation:
            Requires authenticated admin user via `@admin_login_required`. Logs activity via `@log_api_activity("Settings", "mail_server")`.

        Database Integration:
            No direct stored procedure call; dispatches test email via `EmailHandler.send_email(...)`.

        Response:
            - On success: Returns `code=0`, `status=True`, and `message="Connection Test Successfull."`.
            - On failure: Returns `code=1`, `status=False`, and `message="Connection Test Failed."`.

        Purpose:
            Verifies the connectivity and dispatch capability of the configured SMTP email server.
    """
    response = {'code': 0, 'status': True}

    success = await EmailHandler.send_email(
                    recipient_email=TEST_TO_EMAIL,
                    subject="Test SMTP Server",
                    content={},
                    template_name="base_email.html")

    if success:
        response['message'] = 'Connection Test Successfull.'

    else:
        return {
            'code' : 1,
            'mesaage': 'Connection Test Failed.',
            'status': False
        }

    return response
