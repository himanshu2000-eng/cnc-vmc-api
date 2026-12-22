import json

from fastapi import APIRouter, Body, Depends, Request
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String

from application import Base
from application.models.mobile_users import admin_login_required, get_auth_dictionary, login_required
from application.schemas.request.account_payment_term import (
    CreateAccountPaymentTermRequest,
    GetAccountPaymentTermListRequest,
    UpdateAccountPaymentTermRequest,
)
from services.db_service import DatabaseHandler
from services.log_service import log_api_activity

router = APIRouter()


class account_payment_term(Base):
    __tablename__ = 'account_payment_term'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)
    days = Column(Integer, nullable=False)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    is_template = Column(Boolean, nullable=True, default=False)


@router.get(
    "/get-admin-payment-term-dropdown",
    tags=["Admin Payment Terms"],
    summary="Get Admin Payment Term Dropdown"
)
@log_api_activity("PaymentTermAdmin", "GetDropdown")
@admin_login_required
async def get_admin_payment_term_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_payment_term_dropdown($1)",
        params=[json.dumps({})]
    )
    if res.get('status'):
        res_data = res.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.get(
    "/get-client-payment-term-dropdown",
    tags=["Client Payment Terms"],
    summary="Get Client Payment Term Dropdown"
)
@log_api_activity("PaymentTerm", "GetClientDropdown")
@login_required
async def get_client_payment_term_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_configuration') or
        dictionary['data'].get('client_view_configuration')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    payload = {'industry_id': dictionary['data'].get('industry_id')}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_payment_term_dropdown($1)",
        params=[json.dumps(payload)]
    )
    if res.get('status'):
        res_data = res.get('data', {})
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    "/create-admin-payment-term",
    tags=["Admin Payment Terms"],
    summary="Create Admin Payment Term",
    description="Creates a global payment term for all fuel stations."
)
@log_api_activity("PaymentTermAdmin", "Create")
@admin_login_required
async def create_admin_payment_term(
    request: Request,
    body: CreateAccountPaymentTermRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.create_admin_payment_term($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Admin payment term created successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to create payment term.'})
    return response


@router.post(
    "/get-admin-payment-term-list",
    tags=["Admin Payment Terms"],
    summary="Get Admin Payment Term List",
    description="Returns a paginated list of global payment terms."
)
@log_api_activity("PaymentTermAdmin", "GetList")
@admin_login_required
async def get_admin_payment_term_list(
    request: Request,
    body: GetAccountPaymentTermListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_admin_payment_term_list($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    "/update-admin-payment-term",
    tags=["Admin Payment Terms"],
    summary="Update Admin Payment Term",
    description="Updates a global payment term."
)
@log_api_activity("PaymentTermAdmin", "Update")
@admin_login_required
async def update_admin_payment_term(
    request: Request,
    body: UpdateAccountPaymentTermRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.update_admin_payment_term($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Admin payment term updated successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to update payment term.'})
    return response


@router.get(
    "/delete-admin-payment-term/{rec_id}",
    tags=["Admin Payment Terms"],
    summary="Delete Admin Payment Term",
    description="Deletes a global payment term."
)
@log_api_activity("PaymentTermAdmin", "Delete")
@admin_login_required
async def delete_admin_payment_term(
    rec_id: int,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_admin_payment_term($1)",
        params=[json.dumps({'rec_id': rec_id})]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Admin payment term deleted successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to delete payment term.'})
    return response


@router.post(
    "/get-payment-term-list-template",
    tags=["Payment Term Templates"],
    summary="Get Payment Term Template List"
)
@log_api_activity("PaymentTerm", "GetTemplateList")
@admin_login_required
async def get_payment_term_template_list(
    request: Request,
    body: GetAccountPaymentTermListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.get_payment_term_template_list($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    "/get-client-payment-term-list",
    tags=["Client Payment Terms"],
    summary="Get Client Payment Term List"
)
@log_api_activity("PaymentTerm", "GetClientList")
@login_required
async def get_client_payment_term_list(
    request: Request,
    body: GetAccountPaymentTermListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_configuration')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    data['industry_id'] = dictionary['data'].get('industry_id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_payment_term_list($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response



@router.post(
    "/create-payment-term-template",
    tags=["Payment Term Templates"],
    summary="Create Payment Term Template"
)
@log_api_activity("PaymentTerm", "CreateTemplate")
@admin_login_required
async def create_payment_term_template(
    request: Request,
    body: CreateAccountPaymentTermRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = body.model_dump()
    res = await DatabaseHandler.execute_query(
        "CALL public.create_payment_term_template($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment term template created successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to create payment term template.'})
    return response


@router.post(
    "/create-client-payment-term",
    tags=["Client Payment Terms"],
    summary="Create Client Payment Term"
)
@log_api_activity("PaymentTerm", "CreateClient")
@login_required
async def create_client_payment_term(
    request: Request,
    body: CreateAccountPaymentTermRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_configuration')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = body.model_dump()
    data['industry_id'] = dictionary['data'].get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.create_client_payment_term($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Client payment term created successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to create client payment term.'})
    return response


@router.post(
    "/update-payment-term-template",
    tags=["Payment Term Templates"],
    summary="Update Payment Term Template"
)
@log_api_activity("PaymentTerm", "UpdateTemplate")
@admin_login_required
async def update_payment_term_template(
    request: Request,
    body: UpdateAccountPaymentTermRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    res = await DatabaseHandler.execute_query(
        "CALL public.update_payment_term_template($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment term template updated successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to update payment term template.'})
    return response


@router.post(
    "/update-client-payment-term",
    tags=["Client Payment Terms"],
    summary="Update Client Payment Term"
)
@log_api_activity("PaymentTerm", "UpdateClient")
@login_required
async def update_client_payment_term(
    request: Request,
    body: UpdateAccountPaymentTermRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_configuration')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = dict(request.state.payload or (body.model_dump(exclude_unset=True) if hasattr(body, 'model_dump') else {}) or {})
    data['industry_id'] = dictionary['data'].get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.update_client_payment_term($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Client payment term updated successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to update client payment term.'})
    return response


@router.get(
    "/delete-payment-term-template/{rec_id}",
    tags=["Payment Term Templates"],
    summary="Delete Payment Term Template"
)
@log_api_activity("PaymentTerm", "DeleteTemplate")
@admin_login_required
async def delete_payment_term_template(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'status': True}
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_payment_term_template($1)",
        params=[json.dumps({'rec_id': rec_id})]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Payment term template deleted successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to delete payment term template.'})
    return response


@router.get(
    "/delete-client-payment-term/{rec_id}",
    tags=["Client Payment Terms"],
    summary="Delete Client Payment Term"
)
@log_api_activity("PaymentTerm", "DeleteClient")
@login_required
async def delete_client_payment_term(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_configuration')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'status': True}
    data = {
        'rec_id': rec_id,
        'industry_id': dictionary['data'].get('industry_id')
    }
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_client_payment_term($1)",
        params=[json.dumps(data)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Client payment term deleted successfully.'
    else:
        response.update({'code': 1, 'status': False, 'message': 'Failed to delete client payment term.'})
    return response
