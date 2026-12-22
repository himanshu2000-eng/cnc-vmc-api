from fastapi import APIRouter, Body, Request, Depends
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.models.mobile_users import login_required, admin_login_required, get_auth_dictionary
from application.schemas.request.payment_type import (
    CreateIndustryPaymentTypeRequest,
    UpdateIndustryPaymentTypeRequest,
    GetIndustryPaymentTypeListRequest,
    IndustryPaymentTypeFormRequest,
    CreateAdminPaymentTypeRequest,
    UpdateAdminPaymentTypeRequest,
    GetAdminPaymentTypeListRequest,
    PaymentTypeTemplateFormRequest,
    GetPaymentEntriesListRequest
)
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String, DateTime
from application import Base
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
import json

router = APIRouter()


class payment_type_master(Base):
    __tablename__ = 'payment_type_master'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)
    code = Column(String, nullable=True)


class payment_type(Base):
    __tablename__ = 'payment_type'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    type_id = Column(Integer, ForeignKey("payment_type_master.id"), nullable=True)
    use_for_daily_transaction_and_product_sale = Column(Boolean, nullable=True, default=True)
    account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True, index=True)
    is_template = Column(Boolean, nullable=True, default=False)
    is_auto_transfer = Column(Boolean, nullable=True, default=False)
    auto_transfer_to_payment_type_id = Column(Integer, ForeignKey("payment_type.id"), nullable=True)
    auto_transfer_start_datetime = Column(DateTime, nullable=True)
    auto_transfer_interval_hours = Column(Integer, nullable=True)
    auto_transfer_next_run_at = Column(DateTime, nullable=True)


@router.post(
    "/create-industry-payment-type",
    tags=["Payment Types"],
    summary="Create Industry Payment Type",
    description="Creates a new payment mode (e.g. UPI, POS Card, Cash) for the logged-in fuel station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Type Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "id": 4,
                                "message": "Payment type created successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "Create")
@login_required
async def create_industry_payment_type(
    request: Request,
    body: CreateIndustryPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON payload (`CreateIndustryPaymentTypeRequest`) with `name` and `is_cash` flag.
            `industry_id` is automatically taken from active session.

        Permission Validation:
            Validates authorization via `@login_required` decorator, checking `is_super_user` or `client_manage_payment_types` permission in user dictionary.

        Database Integration:
            Invokes stored procedure `CALL public.create_industry_payment_type($1)`.

        Response:
            Returns `{ 'code': 0, 'status': True, 'id': ..., 'message': 'Payment type created successfully.' }`.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payment_types')

    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.create_industry_payment_type($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment type created successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to create payment type.'})

    return response


@router.post(
    "/update-industry-payment-type",
    tags=["Payment Types"],
    summary="Update Industry Payment Type",
    description="Updates an existing payment mode name or cash flag.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Type Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment type updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "Update")
@login_required
async def update_industry_payment_type(
    request: Request,
    body: UpdateIndustryPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON payload (`UpdateIndustryPaymentTypeRequest`) containing `res_id`, `name`, and `is_cash`.

        Permission Validation:
            Validates authorization via `@login_required` decorator, checking `is_super_user` or `client_manage_payment_types` permission.

        Database Integration:
            Invokes stored procedure `CALL public.update_industry_payment_type($1)`.

        Response:
            Returns `{ 'code': 0, 'status': True, 'message': 'Payment type updated successfully.' }`.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payment_types')

    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.update_industry_payment_type($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment type updated successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to update payment type.'})

    return response


@router.get(
    "/delete-industry-payment-type/{rec_id}",
    tags=["Payment Types"],
    summary="Delete Industry Payment Type",
    description="Deletes a custom payment type record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Type Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment type deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "Delete")
@login_required
async def delete_industry_payment_type(
    rec_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives record ID (`rec_id`) as URL path parameter.

        Permission Validation:
            Validates authorization via `@login_required` decorator, checking `is_super_user` or `client_manage_payment_types` permission.

        Database Integration:
            Invokes stored procedure `CALL public.delete_industry_payment_type($1)`.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payment_types')

    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    res = await DatabaseHandler.execute_query("CALL public.delete_industry_payment_type($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment type deleted successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to delete payment type.'})

    return response



@router.post(
    "/get-industry-payment-type-list",
    tags=["Payment Types"],
    summary="Get Industry Payment Type List",
    description="Returns a paginated list of payment types for the active fuel station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Type List Retreived",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 3,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {"id": 1, "name": "Cash", "is_cash": True},
                                    {"id": 2, "name": "UPI / Online Pay", "is_cash": False},
                                    {"id": 3, "name": "POS Card Pay", "is_cash": False}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "GetList")
@login_required
async def get_industry_payment_type_list(
    request: Request,
    body: GetIndustryPaymentTypeListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request body (`GetIndustryPaymentTypeListRequest`).
            Includes session `industry_id`.

        Permission Validation:
            Validates authorization via `@login_required` decorator.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_payment_type_list($1)`.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payment_types') or
        dictionary['data'].get('client_view_payment_types')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.get_industry_payment_type_list($1)", params=[json.dumps(data)])
    if res['status']:
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    "/get-industry-payment-type-form",
    tags=["Payment Types"],
    summary="Get Industry Payment Type Form",
    description="Returns single payment type configuration and details by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Type Form Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "Cash",
                                    "type_id": 1,
                                    "type_name": "Cash",
                                    "type_code": "cash",
                                    "use_for_daily_transaction_and_product_sale": True,
                                    "account_id": 10,
                                    "account_name": "Cash Account",
                                    "account_code": "1001",
                                    "is_auto_transfer": True,
                                    "auto_transfer_to_payment_type_id": 2,
                                    "auto_transfer_to_payment_type_name": "Bank HDFC",
                                    "auto_transfer_start_datetime": "2026-12-01 10:00:00",
                                    "auto_transfer_interval_hours": 1
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "GetIndustryPaymentTypeForm")
@login_required
async def get_industry_payment_type_form(
    request: Request,
    body: IndustryPaymentTypeFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request body (`IndustryPaymentTypeFormRequest`) containing `id` or `rec_id`.
            Injects active `industry_id` from session.

        Permission Validation:
            Validates authorization via `@login_required` decorator.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_payment_type_form($1)`.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_payment_types') or
        dictionary['data'].get('client_view_payment_types')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.get_industry_payment_type_form($1)", params=[json.dumps(data)])
    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res.get('message', 'Internal Server Error'), 'status': False})

    return response


@router.post(
    "/create-payment-type-template",
    tags=["Payment Type Templates"],
    summary="Create Payment Type Template"
)
@log_api_activity("PaymentTypeTemplate", "Create")
@admin_login_required
async def create_payment_type_template(
    request: Request,
    body: CreateAdminPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query("CALL public.create_payment_type_template($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment type template created successfully.'
        try:
            await cache.delete("industry_payment_type_template_dropdown_list")
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to create payment type.'})
    return response

@router.post(
    "/update-payment-type-template",
    tags=["Payment Type Templates"],
    summary="Update Payment Type Template"
)
@log_api_activity("PaymentTypeTemplate", "Update")
@admin_login_required
async def update_payment_type_template(
    request: Request,
    body: UpdateAdminPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}
    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.update_payment_type_template($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment type template updated successfully.'
        try:
            await cache.delete("industry_payment_type_template_dropdown_list")
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to update payment type.'})
    return response

@router.get(
    "/delete-payment-type-template/{rec_id}",
    tags=["Payment Type Templates"],
    summary="Delete Payment Type Template"
)
@log_api_activity("PaymentTypeTemplate", "Delete")
@admin_login_required
async def delete_payment_type_template(
    rec_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    res = await DatabaseHandler.execute_query("CALL public.delete_payment_type_template($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment type template deleted successfully.'
        try:
            await cache.delete("industry_payment_type_template_dropdown_list")
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to delete payment type.'})
    return response

@router.post(
    "/get-payment-type-list-template",
    tags=["Payment Type Templates"],
    summary="Get Payment Type Template List"
)
@log_api_activity("PaymentTypeTemplate", "GetList")
@admin_login_required
async def get_payment_type_template_list(
    request: Request,
    body: GetAdminPaymentTypeListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}
    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.get_payment_type_template_list($1)", params=[json.dumps(data)])

    if res['status']:
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response



@router.post(
    "/get-payment-type-form-template",
    tags=["Payment Type Templates"],
    summary="Get Industry Payment Type Template Form"
)
@log_api_activity("PaymentTypeTemplate", "GetIndustryTemplateForm")
@admin_login_required
async def get_industry_payment_type_form_template(
    request: Request,
    body: PaymentTypeTemplateFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'message': 'success', 'status': True}
    data = request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_payment_type_template_form($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response

@router.get(
    "/get-payment-type-dropdown-template",
    tags=["Payment Type Templates"],
    summary="Get Payment Type Template Dropdown"
)
@log_api_activity("PaymentTypeTemplate", "GetDropdown")
@admin_login_required
async def get_payment_type_template_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    cache_key = "industry_payment_type_template_dropdown_list"
    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_payment_type_template_dropdown_list($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        response['data'] = res_data.get('data', []) if isinstance(res_data, dict) else res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.post(
    "/create-admin-payment-type",
    tags=["Admin Payment Types"],
    summary="Create Admin Payment Type",
    description="Creates a global payment mode for all fuel stations (industry_id is forced to NULL).",
)
@log_api_activity("PaymentTypeAdmin", "Create")
@admin_login_required
async def create_admin_payment_type(
    request: Request,
    body: CreateAdminPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    # We omit industry_id by design so the DB SP explicitly handles it as NULL
    res = await DatabaseHandler.execute_query("CALL public.create_admin_payment_type($1)", params=[json.dumps(data)])

    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Admin payment type created successfully.'
        try:
            await cache.delete("industry_admin_payment_type_dropdown_list")
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to create payment type.'})
    return response


@router.post(
    "/update-admin-payment-type",
    tags=["Admin Payment Types"],
    summary="Update Admin Payment Type",
    description="Updates a global payment mode for all fuel stations.",
)
@log_api_activity("PaymentTypeAdmin", "Update")
@admin_login_required
async def update_admin_payment_type(
    request: Request,
    body: UpdateAdminPaymentTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.update_admin_payment_type($1)", params=[json.dumps(data)])

    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Admin payment type updated successfully.'
        try:
            await cache.delete("industry_admin_payment_type_dropdown_list")
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to update payment type.'})
    return response


@router.get(
    "/delete-admin-payment-type/{rec_id}",
    tags=["Admin Payment Types"],
    summary="Delete Admin Payment Type",
    description="Deletes a global payment mode record.",
)
@log_api_activity("PaymentTypeAdmin", "Delete")
@admin_login_required
async def delete_admin_payment_type(
    rec_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query("CALL public.delete_admin_payment_type($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Admin payment type deleted successfully.'
        try:
            await cache.delete("industry_admin_payment_type_dropdown_list")
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to delete payment type.'})
    return response


@router.post(
    "/get-admin-payment-type-list",
    tags=["Admin Payment Types"],
    summary="Get Admin Payment Type List",
    description="Returns a paginated list of global payment types.",
)
@log_api_activity("PaymentTypeAdmin", "GetList")
@admin_login_required
async def get_admin_payment_type_list(
    request: Request,
    body: GetAdminPaymentTypeListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.get_admin_payment_type_list($1)", params=[json.dumps(data)])

    if res['status']:
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.get(
    "/get-admin-payment-type-dropdown",
    tags=["Admin Payment Types"],
    summary="Get Admin Payment Type Dropdown",
    description="Returns a list of global payment types for dropdown selection in admin panel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Cash", "is_cash": True},
                                    {"id": 2, "name": "Bank Transfer", "is_cash": False}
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
    "/get-payment-type-dropdown",
    tags=["Admin Payment Types"],
    summary="Get Admin Payment Type Dropdown",
    description="Returns a list of global payment types for dropdown selection in admin panel.",
    include_in_schema=False
)
@log_api_activity("PaymentTypeAdmin", "GetDropdown")
@admin_login_required
async def get_admin_payment_type_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request to get admin payment type dropdown list.

        Database Integration:
            Invokes stored procedure `public.get_admin_payment_type_dropdown($1)`.

        Response Handling:
            Returns array of global payment types formatted for dropdowns.

        Purpose:
            Retrieves global payment type list tailored for admin dropdown selection.
    """
    response = {'code': 0, 'status': True}
    cache_key = "industry_admin_payment_type_dropdown_list"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_admin_payment_type_dropdown($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        response['data'] = res_data.get('data', []) if isinstance(res_data, dict) else res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response



@router.post(
    "/get-payment-entries",
    tags=["Payment Types"],
    summary="Get Payment Type Entries (Ledger)",
    description="Retrieves single real liquidity journal entries (in/out) for a specific payment method, including overall totals, current balance, and cumulative running balance per line.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Payment Entries Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "current_balance": 25400.0,
                                "total_records": 2,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 101,
                                        "name": "PAY/2026/0001 - Cash/Bank",
                                        "reference": "PAY/2026/0001",
                                        "date": "2026-11-01",
                                        "partner_id": 12,
                                        "partner_name": "Acme Logistics",
                                        "debit": 5000.0,
                                        "credit": 0.0,
                                        "running_balance": 5000.0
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
@log_api_activity("PaymentType", "GetPaymentEntries")
@login_required
async def get_payment_entries(
    request: Request,
    body: GetPaymentEntriesListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request body via `GetPaymentEntriesListRequest` containing `payment_type_id` (required),
            and optional `page`, `limit`, `from_date`, `to_date`, `search_word`.
            Injects active `industry_id` from session context.

        Permission Validation:
            Requires authentication via `@login_required` decorator. Checks for `client_manage_payment_types`,
            `client_view_payment_types`, `client_manage_invoices`, `client_view_all_bills`, or `is_super_user`.

        Database Integration:
            Invokes stored procedure `CALL public.get_payment_entries($1)`.

        Response:
            Returns `{ 'code': 0, 'status': True, 'payment_type': {...}, 'data': [...] }`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (
        user_data.get('is_super_user')
        or user_data.get('client_manage_payment_types')
        or user_data.get('client_view_payment_types')
        or user_data.get('client_manage_invoices')
        or user_data.get('client_view_all_invoices')
        or user_data.get('client_manage_bills')
        or user_data.get('client_view_all_bills')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = user_data.get('industry_id')
    data['industry_id'] = fs_id

    res = await DatabaseHandler.execute_query("CALL public.get_payment_entries($1)", params=[json.dumps(data)])
    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': res.get('message', 'Internal Server Error'), 'status': False})

    return response


@router.get(
    "/get-payment-type-master-dropdown",
    tags=["Payment Types"],
    summary="Get Payment Type Master Dropdown",
    description="Returns master types (Cash, Bank, Wallet) for payment type selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Payment type master dropdown retrieved successfully.",
                                "data": [
                                    {"id": 1, "name": "Cash"},
                                    {"id": 2, "name": "Bank"},
                                    {"id": 3, "name": "Wallet"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "GetMasterDropdown")
@login_required
async def get_payment_type_master_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Retrieves the master payment types (Cash, Bank, Wallet).

        Database Integration:
            Invokes stored procedure `public.get_payment_type_master_dropdown($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [{'id': 1, 'name': 'Cash'}, ...] }`.
    """
    response = {'code': 0, 'status': True}
    cache_key = "industry_payment_type_master_dropdown"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_payment_type_master_dropdown($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        response['data'] = res_data.get('data', []) if isinstance(res_data, dict) else res_data
        response['message'] = res_data.get('message', 'Payment type master dropdown retrieved successfully.') if isinstance(res_data, dict) else 'Payment type master dropdown retrieved successfully.'
    else:
        # Fallback to standard master types
        response['data'] = [
            {"id": 1, "name": "Cash"},
            {"id": 2, "name": "Bank"},
            {"id": 3, "name": "Wallet"}
        ]
        response['message'] = 'Payment type master dropdown retrieved successfully.'

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.get(
    "/get-daily-payment-types-dropdown",
    tags=["Payment Types"],
    summary="Get Daily Payment Types Dropdown",
    description="Returns active payment types configured for daily transactions and product sales (with id, name, and type for icon resolution).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Daily payment types dropdown retrieved successfully.",
                                "data": [
                                    {"id": 1, "name": "Cash", "type": "cash"},
                                    {"id": 2, "name": "HDFC Card", "type": "bank"},
                                    {"id": 3, "name": "UPI", "type": "wallet"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("PaymentType", "GetDailyPaymentTypesDropdown")
@login_required
async def get_daily_payment_types_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Retrieves `industry_id` from the logged-in session token (with fallback to query params for super user).

        Database Integration:
            Invokes stored procedure `CALL public.get_daily_payment_types_dropdown($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': '...', 'data': [{'id': 1, 'name': 'Cash', 'type': 'cash'}, ...] }`.
    """
    response = {'code': 0, 'status': True}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    fs_id = user_data.get('industry_id')
    if not fs_id and user_data.get('is_super_user'):
        fs_id = request.query_params.get('industry_id')

    if not fs_id:
        return {
            'code': 1,
            'message': 'Fuel station ID is required.',
            'status': False
        }

    payload = {'industry_id': int(fs_id)}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_daily_payment_types_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status'):
        res_data = res.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({
            'code': 1,
            'message': res.get('message', 'Internal Server Error'),
            'status': False
        })

    return response
