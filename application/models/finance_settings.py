from fastapi import Body, Request, Depends

from services.db_service import DatabaseHandler

from services.log_service import log_api_activity

from application.schemas.request.settings import EditAccountSettingsRequest

from application.models.mobile_users import admin_login_required, get_auth_dictionary

import json

from fastapi import APIRouter

from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter

import logging

router = APIRouter()

error_logger = logging.getLogger("uvicorn.error")

@router.get(
    '/get-account-settings',
    tags=["Settings"],
    summary="Get Account Settings",
    description="Retrieves system default account settings for Admin."
)
@log_api_activity("Settings", "GetAccountSettings")
@admin_login_required
async def get_account_settings(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Retrieves system-wide default account settings for Admin.

        Permission Validation:
            Validates admin token via @admin_login_required and checks 'admin_manage_settings'.

        Database Integration:
            Calls the stored procedure `public.get_account_settings($1)`.

        Response:
            Returns default account IDs, names, and codes for sales, purchase, receivable, payable, and taxes.

        Purpose:
            Provides default account settings configuration for Admin.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_account_settings($1)",
        params=[json.dumps({})]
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

@router.post(
    '/edit-account-settings',
    tags=["Settings"],
    summary="Edit Account Settings",
    description="Updates system default account settings for Admin."
)
@log_api_activity("Settings", "EditAccountSettings")
@admin_login_required
async def edit_account_settings(
    request: Request,
    body: EditAccountSettingsRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Accepts default account IDs in the request body.

        Permission Validation:
            Validates admin token via @admin_login_required and checks 'admin_manage_settings'.

        Database Integration:
            Calls the stored procedure `public.edit_account_settings($1)`.

        Response:
            Returns success or failure status and message.

        Purpose:
            Updates system-wide default account settings for Admin.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_settings'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})

    res = await DatabaseHandler.execute_query(
        "CALL public.edit_account_settings($1)",
        params=[json.dumps(data)]
    )

    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })

    return response
