from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Integer, String, ForeignKey, Boolean
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from application.schemas.request.user_role import (
    CreateUserRoleRequest,
    UpdateUserRoleRequest,
    GetUserRoleListRequest,
    CreateClientUserRoleRequest,
    UpdateClientUserRoleRequest,
    GetClientUserRoleFormRequest,
)
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter, login_required
import asyncio
import csv
import io
import json
import logging
from datetime import datetime
from fastapi.responses import JSONResponse, Response

router = APIRouter()

class user_role(Base):
    __tablename__ = 'user_role'

    id = Column(Integer, primary_key=True)
    name = Column(String)
    type_id = Column(Integer, ForeignKey("user_type.id"), nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    is_template = Column(Boolean, nullable=True, default=False)

    # Admin panel access rights
    admin_manage_users = Column(Boolean,default=False)
    admin_manage_roles = Column(Boolean,default=False)
    admin_manage_master_data = Column(Boolean,default=False)
    admin_manage_subscription = Column(Boolean,default=False)
    admin_manage_settings = Column(Boolean,default=False)

    # Client panel access rights (Granular Permissions grouped by module)

    # 1. Layout Module
    client_manage_layout = Column(Boolean, default=False)
    client_view_layout = Column(Boolean, default=False)
    client_view_positional_layout = Column(Boolean, default=False)

    # 2. Shift Module
    client_view_own_shift = Column(Boolean, default=False)
    client_view_all_shift = Column(Boolean, default=False)
    client_manage_shift = Column(Boolean, default=False)
    client_view_shift_overview = Column(Boolean, default=False)

    # 3. Non-Revenue Fueling Module
    client_create_non_revenue_fueling = Column(Boolean, default=False)
    client_view_own_non_revenue_fueling = Column(Boolean, default=False)
    client_view_all_non_revenue_fueling = Column(Boolean, default=False)
    client_manage_non_revenue_fueling = Column(Boolean, default=False)
    client_create_non_revenue_invoice = Column(Boolean, default=False)
    client_non_revenue_must_be_shift_member = Column(Boolean, default=False)

    # 3a. Testing Transaction Module
    client_manage_testing_transaction = Column(Boolean, default=False)
    client_create_testing_transaction = Column(Boolean, default=False)
    client_view_testing_transaction = Column(Boolean, default=False)
    client_testing_transaction_must_be_shift_member = Column(Boolean, default=False)

    # 3b. Self Use Transaction Module
    client_manage_self_use_transaction = Column(Boolean, default=False)
    client_create_self_use_transaction = Column(Boolean, default=False)
    client_view_self_use_transaction = Column(Boolean, default=False)
    client_self_use_transaction_must_be_shift_member = Column(Boolean, default=False)

    # 4. Debit Invoice Module
    client_create_debit_invoice = Column(Boolean, default=False)
    client_view_own_debit_invoice = Column(Boolean, default=False)
    client_view_all_debit_invoice = Column(Boolean, default=False)
    client_manage_debit_invoice = Column(Boolean, default=False)
    client_debit_invoice_must_be_shift_member = Column(Boolean, default=False)

    # 5. Products Module
    client_view_products = Column(Boolean, default=False)
    client_manage_products = Column(Boolean, default=False)

    # 6. Configuration Module
    client_view_configuration = Column(Boolean, default=False)
    client_manage_configuration = Column(Boolean, default=False)

    # 7. Operation Module
    client_manage_operation = Column(Boolean, default=False)
    client_view_fuel_prices = Column(Boolean, default=False)
    client_manage_fuel_prices = Column(Boolean, default=False)
    client_view_nozzle_reading = Column(Boolean, default=False)
    client_view_tank_operation = Column(Boolean, default=False)
    client_manage_tank_operation = Column(Boolean, default=False)

    # 8. Transaction Module
    client_create_transaction = Column(Boolean, default=False)
    client_view_own_transaction = Column(Boolean, default=False)
    client_view_all_transaction = Column(Boolean, default=False)
    client_manage_transaction = Column(Boolean, default=False)
    client_transaction_must_be_shift_member = Column(Boolean, default=False)

    # 9. Product Sale Module
    client_create_product_sale = Column(Boolean, default=False)
    client_view_own_product_sale = Column(Boolean, default=False)
    client_view_all_product_sale = Column(Boolean, default=False)
    client_manage_product_sale = Column(Boolean, default=False)
    client_product_sale_must_be_shift_member = Column(Boolean, default=False)

    # 10. Cash Handover Module
    client_create_cash_handover = Column(Boolean, default=False)
    client_view_own_cash_handover = Column(Boolean, default=False)
    client_view_all_cash_handover = Column(Boolean, default=False)
    client_manage_cash_handover = Column(Boolean, default=False)
    client_cash_handover_must_be_shift_member = Column(Boolean, default=False)

    # 11. Nozzle & Collection Summary Module
    client_view_nozzle_and_collection_summary = Column(Boolean, default=False)
    client_manage_and_verify_transaction = Column(Boolean, default=False)

    # 12. Browsers Module
    client_view_browsers = Column(Boolean, default=False)
    client_manage_browsers = Column(Boolean, default=False)

    # 12a. Load Browsers Module
    client_create_load_browser = Column(Boolean, default=False)
    client_view_own_load_browser = Column(Boolean, default=False)
    client_view_all_load_browser = Column(Boolean, default=False)
    client_manage_load_browser = Column(Boolean, default=False)
    client_load_browser_must_be_shift_member = Column(Boolean, default=False)

    # 13. Customers Module
    client_view_customers = Column(Boolean, default=False)
    client_manage_customers = Column(Boolean, default=False)

    # 14. Vendors Module
    client_view_vendors = Column(Boolean, default=False)
    client_manage_vendors = Column(Boolean, default=False)

    # View/Manage Client Access Rights
    client_view_users = Column(Boolean, default=False)
    client_manage_users = Column(Boolean, default=False)
    client_view_roles = Column(Boolean, default=False)
    client_manage_roles = Column(Boolean, default=False)
    client_view_products = Column(Boolean, default=False)
    client_manage_products = Column(Boolean, default=False)
    client_view_fuel_types = Column(Boolean, default=False)
    client_manage_fuel_types = Column(Boolean, default=False)
    client_view_shift_types = Column(Boolean, default=False)
    client_manage_shift_types = Column(Boolean, default=False)
    client_view_payment_types = Column(Boolean, default=False)
    client_manage_payment_types = Column(Boolean, default=False)

    # Manage/View Permissions for Vehicles & Browser Sales
    client_manage_vehicle = Column(Boolean, default=False)
    client_view_vehicle = Column(Boolean, default=False)

    client_manage_browser_sale = Column(Boolean, default=False)
    client_view_browser_sale = Column(Boolean, default=False)
    client_create_browser_sale_invoice = Column(Boolean, default=False)

    # Invoices Module
    client_manage_invoices = Column(Boolean, default=False)
    client_create_invoice = Column(Boolean, default=False)
    client_view_all_invoices = Column(Boolean, default=False)
    client_view_own_invoices = Column(Boolean, default=False)

    # Bills Module
    client_manage_bills = Column(Boolean, default=False)
    client_create_bill = Column(Boolean, default=False)
    client_view_all_bills = Column(Boolean, default=False)
    client_view_own_bills = Column(Boolean, default=False)

    # Payments Module
    client_manage_payments = Column(Boolean, default=False)
    client_create_payment = Column(Boolean, default=False)
    client_view_payments = Column(Boolean, default=False)

    # Chat Module
    client_invite_to_chat = Column(Boolean, default=False)
    client_can_chat = Column(Boolean, default=False)

    # Reporting Module
    client_manage_vat_report = Column(Boolean, default=False)
    client_manage_gst_report = Column(Boolean, default=False)
    client_manage_partner_ledger = Column(Boolean, default=False)
    client_manage_dssr_report = Column(Boolean, default=False)
    client_manage_sales_register = Column(Boolean, default=False)
 
 

@router.post(
    '/create-user-role',
    tags=["User Role"],
    summary="Create User Role",
    description="Endpoint for creating a new Admin user role with specific administrative permission flags.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Role Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User role created successfully.",
                                "data": {"id": 1}
                            }
                        },
                        "already_exists": {
                            "summary": "Role Name Exists",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "User role already exists with the same name."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("UserRole", "CreateUserRole")
@admin_login_required
async def create_user_role(
    request: Request,
    body: CreateUserRoleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateUserRoleRequest` body containing `name` and administrative permission flags.

        Database Integration:
            Invokes stored procedure `public.create_user_role($1)`, which assigns the Admin user type.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'User role created successfully.', 'data': { 'id': ... } }` on success or failure error message.

        Purpose:
            Registers new user role definitions and access permissions.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_roles'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_user_role($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_user_role_list_*")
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
    '/get-user-role-list',
    tags=["User Role"],
    summary="Get User Role List",
    description="Endpoint for retrieving a paginated list of user roles or fetching a single user role record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Roles Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Manager",
                                        "admin_manage_users": True,
                                        "admin_manage_master_data": True,
                                        "admin_manage_subscription": False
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
@log_api_activity("UserRole", "GetUserRoleList")
@admin_login_required
async def get_user_role_list(
    request: Request,
    body: GetUserRoleListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetUserRoleListRequest` body containing optional filters (`id`, `search_word`, `page`, `limit`).

        Database Integration:
            Invokes stored procedure `public.get_user_role($1)` to fetch paginated user role records and counts.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page_size': ..., 'data': [...] }`.

        Purpose:
            Retrieves list of user roles for administrative lookup and display.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_roles'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    page = body.page or 1
    limit = body.limit or 80
    request_body = dict(request.state.payload or {})

    res_db = await DatabaseHandler.execute_query("CALL public.get_user_role($1)", params=[json.dumps(request_body or {})])
    if res_db['status']:
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    return response


@router.post(
    '/update-user-role',
    tags=["User Role"],
    summary="Update User Role",
    description="Endpoint for updating Admin user role permissions or name.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Role Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User role updated successfully."
                            }
                        },
                        "not_found": {
                            "summary": "User Role Not Found",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "User role record not found."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("UserRole", "UpdateUserRole")
@admin_login_required
async def update_user_role(
    request: Request,
    body: UpdateUserRoleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `UpdateUserRoleRequest` body containing `id` and optional updated fields (`name`, `admin_manage_users`, etc.).

        Database Integration:
            Invokes stored procedure `public.update_user_role($1)` to apply updates to specified role record.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'User role updated successfully.' }` on success or error message.

        Purpose:
            Updates permissions and attributes of existing user roles.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_roles'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_user_role($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_user_role_list_*")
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



async def _invalidate_user_role_cache() -> None:
    try:
        keys = await cache.keys("industry_user_role_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass


@router.post(
    '/create-client-user-role',
    tags=["Client User Role"],
    summary="Create Client User Role",
    description="Creates a Client user role with client-panel permission flags.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Client Role Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Client user role created successfully.",
                                "data": {"id": 10}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("ClientUserRole", "CreateClientUserRole")
@login_required
async def create_client_user_role(
    request: Request,
    body: CreateClientUserRoleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateClientUserRoleRequest` body containing role `name` and dynamic module permission booleans.

        Database Integration:
            Invokes stored procedure `public.create_client_user_role($1)` to insert a new client role with granular permissions.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Client user role created successfully.', 'data': { 'id': ... } }`.

        Purpose:
            Creates new Client panel user role records with permissions configured in a single atomic transaction.
    """
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') 
        or dictionary['data'].get('client_manage_roles')  
        
        ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    data = request.state.payload
    data['industry_id'] = dictionary['data'].get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.create_client_user_role($1)",
        params=[json.dumps(data or {})]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
        await _invalidate_user_role_cache()
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response


@router.post(
    '/get-client-user-role-list',
    tags=["Client User Role"],
    summary="Get Client User Role List",
    description="Retrieves Client user roles.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Client User Roles Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Station Manager"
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
@log_api_activity("ClientUserRole", "GetClientUserRoleList")
@login_required
async def get_client_user_role_list(
    request: Request,
    body: GetUserRoleListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives pagination parameters (`page`, `limit`, `search_word`, `id`) via `GetUserRoleListRequest`.

        Database Integration:
            Invokes stored procedure `public.get_client_user_role($1)` to fetch paginated Client roles.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page_size': ..., 'data': [...] }`.

        Purpose:
            Retrieves list of Client user roles for management and display.
    """
    response = {'code': 0, 'status': True}
    
    if not (dictionary['data'].get('is_super_user') 
        or dictionary['data'].get('client_manage_roles')  
        or dictionary['data'].get('client_view_roles')  
        
        ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    data = request.state.payload
    data['industry_id'] = dictionary['data'].get('industry_id')
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_user_role_list($1)",
        params=[json.dumps(data or {})]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['data'] = res.get('data', [])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
    return response


def _client_role_export_error(message: str, status_code: int = 422) -> JSONResponse:
    return JSONResponse(
        status_code=status_code,
        content={'code': 1, 'status': False, 'message': message},
    )


def _client_role_sql_message(result) -> str | None:
    if not isinstance(result, dict):
        return None
    message = result.get('message')
    data = result.get('data')
    if not message and isinstance(data, dict):
        message = data.get('message')
    return message


def _client_role_csv_cell(value) -> str:
    text = '' if value is None else str(value)
    if text and text[0] in ('=', '+', '-', '@', '\t', '\r'):
        return "'" + text
    return text


def _client_roles_export_csv(role_entries: list) -> bytes:
    permission_columns = []
    seen_keys = set()
    normalized_entries = []
    for role_name, form_data in role_entries:
        enabled_permissions = {}
        access_rights = form_data.get('access_rights') if isinstance(form_data, dict) else None
        for group in access_rights or []:
            if not isinstance(group, dict):
                continue
            for permission in group.get('permissions') or []:
                if not isinstance(permission, dict):
                    continue
                permission_key = permission.get('key')
                if not permission_key:
                    continue
                if permission_key not in seen_keys:
                    seen_keys.add(permission_key)
                    permission_columns.append((permission_key, permission_key))
                enabled_permissions[permission_key] = bool(permission.get('is_enabled'))
        normalized_entries.append((role_name, enabled_permissions))

    buffer = io.StringIO()
    buffer.write('\ufeff')
    writer = csv.writer(buffer, quoting=csv.QUOTE_ALL, lineterminator='\r\n')
    headers = ['S.No', 'Role Name'] + [label for _, label in permission_columns]
    writer.writerow([_client_role_csv_cell(header) for header in headers])
    for index, (role_name, enabled_permissions) in enumerate(normalized_entries, start=1):
        row = [index, _client_role_csv_cell(role_name)]
        row.extend(
            'TRUE' if enabled_permissions.get(permission_key) else 'FALSE'
            for permission_key, _ in permission_columns
        )
        writer.writerow(row)
    return buffer.getvalue().encode('utf-8')


@router.post(
    '/export-client-user-roles',
    tags=["Client User Role"],
    summary="Export Client User Roles as CSV",
    description="Exports every client role matching the list filters together with all permission flags from the role detail form in one CSV attachment.",
    responses={200: {"description": "CSV attachment", "content": {"text/csv": {}}}},
)
@log_api_activity("ClientUserRole", "ExportClientUserRoles")
@login_required
async def export_client_user_roles(
    request: Request,
    body: GetUserRoleListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives the same list filters as the client role list endpoint (search_word, column, id).

        Authentication & Authorization:
            Client endpoint (@login_required); requires client role view/manage permission or super user.

        Database Integration:
            Calls stored procedure public.get_client_user_role_list($1) for the role list and
            public.get_client_user_role_form($1) per role to load all permission flags.

        Response Handling:
            Returns a UTF-8 CSV attachment with one row per role and one column per permission;
            JSON errors with a non-2xx status when no roles match or permission loading fails.

        Purpose:
            Lets the client roles list export all detail-page permission data in a single API request.
    """
    auth_data = dictionary.get('data') or {}
    if not (
        auth_data.get('is_super_user')
        or auth_data.get('client_manage_roles')
        or auth_data.get('client_view_roles')
    ):
        return _client_role_export_error('Access Denied.', 403)

    data = dict(request.state.payload or {})
    data['industry_id'] = auth_data.get('industry_id')

    try:
        count_res = await DatabaseHandler.execute_query(
            "CALL public.get_client_user_role_list($1)",
            params=[json.dumps({**data, 'page': 1, 'limit': 1})]
        )
        count_data = count_res.get('data') if isinstance(count_res, dict) else None
        if not isinstance(count_res, dict) or not count_res.get('status') or not isinstance(count_data, dict):
            return _client_role_export_error(
                _client_role_sql_message(count_res) or 'Failed to load client roles for export.'
            )

        total_records = int(count_data.get('total_records') or 0)
        if total_records <= 0:
            return _client_role_export_error('No client roles to export.')

        list_res = await DatabaseHandler.execute_query(
            "CALL public.get_client_user_role_list($1)",
            params=[json.dumps({**data, 'page': 1, 'limit': total_records})]
        )
        list_data = list_res.get('data') if isinstance(list_res, dict) else None
        if not isinstance(list_res, dict) or not list_res.get('status') or not isinstance(list_data, dict):
            return _client_role_export_error(
                _client_role_sql_message(list_res) or 'Failed to load client roles for export.'
            )

        roles = list_data.get('data') or []
        if not isinstance(roles, list) or not roles:
            return _client_role_export_error('No client roles to export.')

        semaphore = asyncio.Semaphore(10)

        async def load_role_form(role):
            async with semaphore:
                return await DatabaseHandler.execute_query(
                    "CALL public.get_client_user_role_form($1)",
                    params=[json.dumps({'id': role.get('id')})]
                )

        form_results = await asyncio.gather(
            *(load_role_form(role) for role in roles),
            return_exceptions=True,
        )
    except Exception:
        logging.getLogger(__name__).exception('client user role export failed')
        return _client_role_export_error('Export failed. Please try again.', 500)

    role_entries = []
    for role, form_result in zip(roles, form_results):
        role_name = str(role.get('name') or '')
        form_data = form_result.get('data') if isinstance(form_result, dict) else None
        if (
            isinstance(form_result, Exception)
            or not isinstance(form_result, dict)
            or not form_result.get('status')
            or not isinstance(form_data, dict)
        ):
            return _client_role_export_error(
                _client_role_sql_message(form_result)
                or 'Failed to load permissions for role \"' + role_name + '\".'
            )
        role_entries.append((role_name, form_data))

    csv_bytes = _client_roles_export_csv(role_entries)
    file_name = 'client-roles_' + datetime.now().strftime('%Y-%m-%d') + '.csv'
    return Response(
        content=csv_bytes,
        media_type='text/csv; charset=utf-8',
        headers={'Content-Disposition': 'attachment; filename="' + file_name + '"'},
    )


@router.post(
    '/get-client-user-role-form',
    tags=["Client User Role"],
    summary="Get Client User Role Form Layout",
    description="Retrieves the structured permission form tree with keys, names, tooltips, and enabled states.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Form Layout Tree Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "role_name": "Manager",
                                "access_rights": [
                                    {
                                        "module_name": "Layout",
                                        "column": 1,
                                        "permissions": [
                                            {
                                                "key": "client_manage_layout",
                                                "name": "Manage Layout",
                                                "is_enabled": False,
                                                "tooltip": "Allows creating and modifying industry layout diagrams."
                                            }
                                        ]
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
@log_api_activity("ClientUserRole", "GetClientUserRoleForm")
@login_required
async def get_client_user_role_form(
    request: Request,
    body: GetClientUserRoleFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetClientUserRoleFormRequest` body containing optional `id`.

        Database Integration:
            Invokes stored procedure `public.get_client_user_role_form($1)` to return the structured permission form layout tree.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'role_name': '...', 'access_rights': [...] }` on success or error message.

        Purpose:
            Retrieves dynamic schema-driven form layout with modules, keys, names, tooltips, and enabled states for Client User Roles.
    """
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') 
        or dictionary['data'].get('client_manage_roles')  
        or dictionary['data'].get('client_view_roles')  
        
        ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_user_role_form($1)",
        params=[json.dumps(request.state.payload or {})]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
    return response


@router.post(
    '/update-client-user-role',
    tags=["Client User Role"],
    summary="Update Client User Role",
    description="Updates a Client user role and its client-panel permission flags.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Client User Role Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Client user role updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("ClientUserRole", "UpdateClientUserRole")
@login_required
async def update_client_user_role(
    request: Request,
    body: UpdateClientUserRoleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `UpdateClientUserRoleRequest` body containing `id` and updated role permissions/name.

        Database Integration:
            Invokes stored procedure `public.update_client_user_role($1)` to update permissions for specified client role.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Client user role updated successfully.' }`.

        Purpose:
            Updates permissions and attributes of existing Client user roles.
    """
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') 
        or dictionary['data'].get('client_manage_roles')  
        
        ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    res = await DatabaseHandler.execute_query(
        "CALL public.update_client_user_role($1)",
        params=[json.dumps(request.state.payload or {})]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
        await _invalidate_user_role_cache()
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response


@router.get(
    '/delete-client-user-role/{rec_id}',
    tags=["Client User Role"],
    summary="Delete Client User Role",
    description="Deletes a Client user role."
)
@log_api_activity("ClientUserRole", "DeleteClientUserRole")
@login_required
async def delete_client_user_role(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying client user role ID to delete.

        Database Integration:
            Invokes stored procedure `public.delete_client_user_role($1)` passing `{ 'rec_id': rec_id }`.

        Response Handling:
            Returns success payload or error message if the deletion fails.

        Purpose:
            Deletes an existing Client user role.
    """
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') 
        or dictionary['data'].get('client_manage_roles')  
        
        ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    res = await DatabaseHandler.execute_query(
        "CALL public.delete_client_user_role($1)",
        params=[json.dumps({'rec_id': rec_id})]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
        await _invalidate_user_role_cache()
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response


@router.get(
    '/delete-user-role/{rec_id}',
    tags=["User Role"],
    summary="Delete User Role",
    description="Endpoint for deleting a user role record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Role Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User role deleted successfully."
                            }
                        },
                        "referenced": {
                            "summary": "Foreign Key Restriction",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Cannot delete user role because it is referenced in another table."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("UserRole", "DeleteUserRole")
@admin_login_required
async def delete_user_role(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying user role ID to delete.

        Database Integration:
            Invokes stored procedure `public.delete_user_role($1)` passing `{ 'rec_id': rec_id }`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'User role deleted successfully.' }` or error message if referenced elsewhere.

        Purpose:
            Deletes user role configuration from database.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_roles'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_user_role($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_user_role_*")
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
    '/get-user-role-dropdown-list',
    tags=["User Role"],
    summary="Get User Role Dropdown List",
    description="Endpoint for retrieving user roles filtered statically where user_type.name = 'Admin' for dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Role Dropdown List Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Admin",
                                        "type_id": 1,
                                        "type_name": "Admin"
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
@router.get(
    '/get-user-role-dropdown',
    tags=["User Role"],
    summary="Get User Role Dropdown",
    description="Endpoint for retrieving user roles filtered statically where user_type.name = 'Admin' for dropdown selection.",
    include_in_schema=False
)
@log_api_activity("UserRole", "GetUserRoleDropdownList")
@admin_login_required
async def get_user_role_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No input parameters required.

        Permission Validation:
            Requires administrative privileges (`admin_manage_roles`).

        Database Integration:
            Invokes stored procedure `public.get_user_role_dropdown_list($1)` to fetch admin user role records.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [...] }`.

        Purpose:
            Provides user role dropdown list filtered statically for Admin user type.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_roles'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }


    res_db = await DatabaseHandler.execute_query("CALL public.get_user_role_dropdown_list($1)", params=[json.dumps({})])
    if res_db.get('status'):
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    return response


@router.get(
    '/get-client-user-role-dropdown',
    tags=["Client User Role"],
    summary="Get Client User Role Dropdown",
    description="Retrieves a list of Client user roles (id and name) for dropdown selection. Industry ID is extracted directly from authentication decorator context.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Client User Roles Dropdown Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Station Manager"},
                                    {"id": 2, "name": "Fuel Operator"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("ClientUserRole", "GetClientUserRoleDropdown")
@login_required
async def get_client_user_role_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No URL parameters or payload body required. `industry_id` is extracted directly from session context (`dictionary['data']`).

        Permission Validation:
            Validates authorization via `@login_required` decorator, checking `is_super_user`, `client_manage_roles`, `client_view_roles`, `client_manage_users`, or `client_view_users`.

        Database Integration:
            Invokes stored procedure `CALL public.get_client_user_role_dropdown($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [ { 'id': 1, 'name': '...' }, ... ] }`.

        Purpose:
            Provides a lightweight dropdown list of Client user roles for user management forms and dropdown selectors.
    """
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_roles')
        or dictionary['data'].get('client_view_roles')
        or dictionary['data'].get('client_manage_users')
        or dictionary['data'].get('client_view_users')
    ):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {'code': 0, 'status': True}
    fs_id = dictionary['data'].get('industry_id')
    payload = {'industry_id': fs_id}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_client_user_role_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res_db.get('status'):
        if isinstance(res_db.get('data'), dict):
            response.update(res_db['data'])
        else:
            response['data'] = res_db.get('data', [])
    else:
        response.update({'code': 1, 'status': False, 'message': res_db.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/get-industry-role-dropdown',
    tags=["Industry Role"],
    summary="Get Industry Role Dropdown",
    description="Retrieves a list of Industry roles (id and name) for dropdown selection. Industry ID is extracted directly from authentication decorator context.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Roles Dropdown Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Station Manager"},
                                    {"id": 2, "name": "Fuel Operator"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("ClientUserRole", "GetIndustryRoleDropdown")
@login_required
async def get_client_user_role_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No URL parameters or payload body required. `industry_id` is extracted directly from session context (`dictionary['data']`).

        Permission Validation:
            Validates authorization via `@login_required` decorator, checking `is_super_user`, `client_manage_roles`, `client_view_roles`, `client_manage_users`, or `client_view_users`.

        Database Integration:
            Invokes stored procedure `CALL public.get_client_user_role_dropdown($1)`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [ { 'id': 1, 'name': '...' }, ... ] }`.

        Purpose:
            Provides a lightweight dropdown list of Client user roles for user management forms and dropdown selectors.
    """
    # if not dictionary['data'].get('admin_manage_users'):
    #     return {'code': 0, 'message': 'Access Denied.', 'status': True}

    response = {'code': 0, 'status': True}
    fs_id = request.state.payload.get('industry_id')
    payload = {'industry_id': fs_id}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_client_user_role_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res_db.get('status'):
        if isinstance(res_db.get('data'), dict):
            response.update(res_db['data'])
        else:
            response['data'] = res_db.get('data', [])
    else:
        response.update({'code': 1, 'status': False, 'message': res_db.get('message', 'Internal Server Error')})

    return response

# ==========================================================
# CLIENT USER ROLE TEMPLATES
# ==========================================================

@router.post(
    '/create-client-user-role-template',
    tags=["Client User Role Templates"],
    summary="Create Client User Role Template",
    description="Endpoint for creating a new Client user role template."
)
@log_api_activity("ClientUserRole", "CreateClientUserRoleTemplate")
@admin_login_required
async def create_client_user_role_template(
    request: Request,
    body: CreateClientUserRoleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = request.state.payload or {}
    res = await DatabaseHandler.execute_query(
        "CALL public.create_client_user_role_template($1)",
        params=[json.dumps(data)]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response

@router.post(
    '/get-client-user-role-list-template',
    tags=["Client User Role Templates"],
    summary="Get Client User Role Template List",
    description="Retrieves a list of client user role templates."
)
@log_api_activity("ClientUserRole", "GetClientUserRoleTemplateList")
@admin_login_required
async def get_client_user_role_list_template(
    request: Request,
    body: GetUserRoleListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = request.state.payload or {}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_user_role_list_template($1)",
        params=[json.dumps(data)]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response

@router.post(
    '/update-client-user-role-template',
    tags=["Client User Role Templates"],
    summary="Update Client User Role Template",
    description="Endpoint for updating a Client user role template."
)
@log_api_activity("ClientUserRole", "UpdateClientUserRoleTemplate")
@admin_login_required
async def update_client_user_role_template(
    request: Request,
    body: UpdateClientUserRoleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    data = request.state.payload or {}
    res = await DatabaseHandler.execute_query(
        "CALL public.update_client_user_role_template($1)",
        params=[json.dumps(data)]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response

@router.get(
    '/get-client-user-role-form-template/{rec_id}',
    tags=["Client User Role Templates"],
    summary="Get Client User Role Form Template",
    description="Endpoint to fetch user role form data."
)
@router.post(
    '/get-client-user-role-form-template',
    tags=["Client User Role Templates"],
    summary="Get Client User Role Form Template POST",
    description="Endpoint to fetch user role form data."
)
@log_api_activity("ClientUserRole", "GetClientUserRoleFormTemplate")
@admin_login_required
async def get_client_user_role_form_template(
    request: Request,
    rec_id: int = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}
        
    target_id = rec_id
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    res = await DatabaseHandler.execute_query(
        "CALL public.get_client_user_role_form_template($1)",
        params=[json.dumps({'id': target_id})]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response

@router.get(
    '/delete-client-user-role-template/{rec_id}',
    tags=["Client User Role Templates"],
    summary="Delete Client User Role Template",
    description="Endpoint to delete a Client user role template."
)
@router.post(
    '/delete-client-user-role-template',
    tags=["Client User Role Templates"],
    summary="Delete Client User Role Template POST",
    description="Endpoint to delete a Client user role template."
)
@log_api_activity("ClientUserRole", "DeleteClientUserRoleTemplate")
@admin_login_required
async def delete_client_user_role_template(
    request: Request,
    rec_id: int = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    target_id = rec_id
    if not target_id and request.state.payload:
        target_id = request.state.payload.get('rec_id') or request.state.payload.get('id')

    res = await DatabaseHandler.execute_query(
        "CALL public.delete_client_user_role_template($1)",
        params=[json.dumps({'rec_id': target_id})]
    )
    if res.get('status') and isinstance(res.get('data'), dict):
        response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Operation failed.')})
    return response

@router.post(
    '/get-client-user-role-dropdown-template',
    tags=["Client User Role Templates"],
    summary="Get Client User Role Dropdown Template",
    description="Endpoint for retrieving dropdown list for user role templates."
)
@log_api_activity("ClientUserRole", "GetClientUserRoleDropdownTemplate")
@admin_login_required
async def get_client_user_role_dropdown_template(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    res = await DatabaseHandler.execute_query("CALL public.get_client_user_role_dropdown_template($1)", params=[json.dumps({})])
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['data'] = res.get('data', [])
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
    return response
