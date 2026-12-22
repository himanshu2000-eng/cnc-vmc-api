from fastapi import APIRouter, Body, Request, Depends
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import login_required, admin_login_required, get_auth_dictionary
from application.models.industry import apply_pagination_filter
from application.schemas.request.product_product import (
    CreateFuelTypeRequest,
    UpdateFuelTypeRequest,
    GetFuelTypeListRequest,
    CreateSystemProductRequest,
    UpdateSystemProductRequest,
    GetSystemProductListRequest,
    CreateIndustryProductRequest,
    UpdateIndustryProductRequest,
    GetIndustryProductListRequest,
    ProductProductFormRequest
)
from sqlalchemy import Boolean, Column, Float, ForeignKey, Integer, Numeric, String
from application import Base
import json

router = APIRouter()


class product_product(Base):
    __tablename__ = 'product_product'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    is_fuel = Column(Boolean, nullable=True, default=False)
    is_cng = Column(Boolean, nullable=True, default=False)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    category_id = Column(Integer, ForeignKey("product_category.id"), nullable=True)
    sku = Column(String, nullable=True)
    is_service_product = Column(Boolean, nullable=True, default=False)
    industry_available_quantity = Column(Float, nullable=True)
    price = Column(Float, nullable=True)
    color_code = Column(String, nullable=True)
    is_template = Column(Boolean, nullable=True, default=False)
    income_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    expense_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    inventory_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    average_cost = Column(Numeric(14, 4), nullable=True, default=0.0000)
    inventory_value = Column(Numeric(14, 2), nullable=True, default=0.00)
    cost_method = Column(String, nullable=True, default='avco')
    unit_id = Column(Integer, ForeignKey("fuel_units.id"), nullable=True)


# ==========================================================
# CATEGORY 1: FUEL TYPES (is_fuel = TRUE)
# ==========================================================

@router.post(
    "/create-fuel-type",
    tags=["Fuel Products"],
    summary="Create Fuel Type",
    description="Creates a new fuel product/type. Automatically sets is_fuel=True and attaches session industry_id.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Type Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "id": 1,
                                "message": "Fuel type created successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "CreateFuelType")
@login_required
async def create_fuel_type(
    request: Request,
    body: CreateFuelTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing entity attributes for creation.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.create_fuel_type($1)` passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message upon successful creation.

        Purpose:
            Registers a new Product Product record in the system.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_fuel_types')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id
    data['branch_id'] = dictionary['data'].get('branch_id')

    res = await DatabaseHandler.execute_query("CALL public.create_fuel_type($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Fuel type created successfully.'
        try:
            keys = await cache.keys("industry_fuel_type_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/update-fuel-type",
    tags=["Fuel Products"],
    summary="Update Fuel Type",
    description="Updates fuel product name by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Type Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel type updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "UpdateFuelType")
@login_required
async def update_fuel_type(
    request: Request,
    body: UpdateFuelTypeRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing updated entity attributes and record identifier (`res_id`).

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.update_fuel_type($1)` passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message upon successful update.

        Purpose:
            Updates existing attributes for a Product Product record.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_fuel_types')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')

    res = await DatabaseHandler.execute_query("CALL public.update_fuel_type($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Fuel type updated successfully.'
        try:
            keys = await cache.keys("industry_fuel_type_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.get(
    "/delete-fuel-type/{rec_id}",
    tags=["Fuel Products"],
    summary="Delete Fuel Type",
    description="Deletes a fuel product by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Type Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel type deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "DeleteFuelType")
@login_required
async def delete_fuel_type(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives target record ID as path parameter or in request payload.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.delete_fuel_type($1)` passing target record ID.

        Response:
            Returns code=0, status=True, and success message upon deletion.

        Purpose:
            Deletes a Product Product record from the system.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_fuel_types')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')

    res = await DatabaseHandler.execute_query("CALL public.delete_fuel_type($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Fuel type deleted successfully.'
        try:
            keys = await cache.keys("industry_fuel_type_*")
            if keys:
                await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-fuel-type-form",
    tags=["Fuel Products"],
    summary="Get Fuel Type Details",
    description="Fetches details for a single fuel product.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Type Details Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "Super Petrol 95",
                                    "color_code": "#10b981",
                                    "is_fuel": True,
                                    "industry_id": 1,
                                    "income_account_id": 1,
                                    "income_account_name": "Sales - Fuel",
                                    "income_account_code": "4001",
                                    "expense_account_id": 2,
                                    "expense_account_name": "Cost of Goods Sold - Fuel",
                                    "expense_account_code": "5001"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "GetFuelTypeForm")
@login_required
async def get_fuel_type_form(
    request: Request,
    body: ProductProductFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives record identifier as path parameter or query parameter.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_type_form($1)` to fetch form details.

        Response:
            Returns code=0, status=True, and detailed record fields in `data` key.

        Purpose:
            Retrieves detailed form data for editing or viewing a Product Product record.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_fuel_types') or
        dictionary['data'].get('client_view_fuel_types')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.get_fuel_type_form($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['data'] = res.get('data')
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-fuel-type-list",
    tags=["Fuel Products"],
    summary="Get Fuel Type List",
    description="Returns a paginated list of fuel products for the active session fuel station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Type List Retreived",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Super Petrol 95",
                                        "color_code": "#10b981",
                                        "income_account_id": 1,
                                        "income_account_name": "Sales - Fuel",
                                        "income_account_code": "4001",
                                        "expense_account_id": 2,
                                        "expense_account_name": "Cost of Goods Sold - Fuel",
                                        "expense_account_code": "5001"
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
@log_api_activity("Products", "GetFuelTypeList")
@login_required
async def get_fuel_type_list(
    request: Request,
    body: GetFuelTypeListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing pagination params (`page`, `limit`), search params (`column`, `search_word`), or filter IDs.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.get_fuel_type_list($1)` to fetch filtered, paginated records.

        Response:
            Returns code=0, status=True, pagination details (`total_records`, `total_pages`, `page_size`), and data array.

        Purpose:
            Retrieves a filtered and paginated list of Product Product records.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_fuel_types') or
        dictionary['data'].get('client_view_fuel_types')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    request_body['industry_id'] = fs_id
    request_body['branch_id'] = dictionary['data'].get('branch_id')

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or getattr(body, 'column', None))
    )

    cache_key = f"industry_fuel_type_list_fs_{fs_id}_default" if use_cache else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_fuel_type_list($1)", params=[json.dumps(request_body or {})])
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


# ==========================================================
# CATEGORY 2: SYSTEM PRODUCTS (is_service_product = TRUE)
# ==========================================================

@router.post(
    "/create-system-product",
    tags=["System Products"],
    summary="Create System Product",
    description="Creates a global system product. Automatically sets is_service_product=True and is_fuel=False.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "System Product Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "id": 5,
                                "message": "System product created successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "CreateSystemProduct")
@login_required
async def create_system_product(
    request: Request,
    body: CreateSystemProductRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing entity attributes for creation.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.create_system_product($1)` passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message upon successful creation.

        Purpose:
            Registers a new Product Product record in the system.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.create_system_product($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'System product created successfully.'
        try:
            try:
                keys = await cache.keys("industry_system_product_*")
                if keys:
                    await cache.delete(*keys)
                keys2 = await cache.keys("industry_service_product_*")
                if keys2:
                    await cache.delete(*keys2)
            except Exception:
                pass
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/update-system-product",
    tags=["System Products"],
    summary="Update System Product",
    description="Updates name and price of a system product.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "System Product Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "System product updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "UpdateSystemProduct")
@login_required
async def update_system_product(
    request: Request,
    body: UpdateSystemProductRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing updated entity attributes and record identifier (`res_id`).

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.update_system_product($1)` passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message upon successful update.

        Purpose:
            Updates existing attributes for a Product Product record.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.update_system_product($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'System product updated successfully.'
        try:
            try:
                keys = await cache.keys("industry_system_product_*")
                if keys:
                    await cache.delete(*keys)
                keys2 = await cache.keys("industry_service_product_*")
                if keys2:
                    await cache.delete(*keys2)
            except Exception:
                pass
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.get(
    "/delete-system-product/{rec_id}",
    tags=["System Products"],
    summary="Delete System Product",
    description="Deletes a system product by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "System Product Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "System product deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "DeleteSystemProduct")
@login_required
async def delete_system_product(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives target record ID as path parameter or in request payload.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.delete_system_product($1)` passing target record ID.

        Response:
            Returns code=0, status=True, and success message upon deletion.

        Purpose:
            Deletes a Product Product record from the system.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_system_product($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'System product deleted successfully.'
        try:
            try:
                keys = await cache.keys("industry_system_product_*")
                if keys:
                    await cache.delete(*keys)
                keys2 = await cache.keys("industry_service_product_*")
                if keys2:
                    await cache.delete(*keys2)
            except Exception:
                pass
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-system-product-form",
    tags=["System Products"],
    summary="Get System Product Details",
    description="Fetches details for a single system product.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "System Product Details Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 5,
                                    "name": "System Standard Fee",
                                    "price": 49.99,
                                    "is_service_product": True,
                                    "income_account_id": 1,
                                    "income_account_name": "Service Income",
                                    "income_account_code": "4100",
                                    "expense_account_id": 2,
                                    "expense_account_name": "Service Expense",
                                    "expense_account_code": "5100"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "GetSystemProductForm")
@login_required
async def get_system_product_form(
    request: Request,
    body: ProductProductFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives record identifier as path parameter or query parameter.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.get_system_product_form($1)` to fetch form details.

        Response:
            Returns code=0, status=True, and detailed record fields in `data` key.

        Purpose:
            Retrieves detailed form data for editing or viewing a Product Product record.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_products') or
        dictionary['data'].get('client_view_products')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.get_system_product_form($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['data'] = res.get('data')
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-system-product-list",
    tags=["System Products"],
    summary="Get System Product List",
    description="Returns a paginated list of global system products.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "System Product List Retreived",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 5,
                                        "name": "System Standard Fee",
                                        "price": 49.99,
                                        "income_account_id": 1,
                                        "income_account_name": "Service Income",
                                        "income_account_code": "4100",
                                        "expense_account_id": 2,
                                        "expense_account_name": "Service Expense",
                                        "expense_account_code": "5100"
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
@log_api_activity("Products", "GetSystemProductList")
@login_required
async def get_system_product_list(
    request: Request,
    body: GetSystemProductListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing pagination params (`page`, `limit`), search params (`column`, `search_word`), or filter IDs.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.get_system_product_list($1)` to fetch filtered, paginated records.

        Response:
            Returns code=0, status=True, pagination details (`total_records`, `total_pages`, `page_size`), and data array.

        Purpose:
            Retrieves a filtered and paginated list of Product Product records.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_products') or
        dictionary['data'].get('client_view_products')
    ):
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
        not (body.search_word or getattr(body, 'column', None))
    )

    cache_key = "industry_system_product_list_default_all_records" if use_cache else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_system_product_list($1)", params=[json.dumps(request_body or {})])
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


@router.post(
    "/get-service-product-dropdown-list",
    tags=["System Products"],
    summary="Get Service Product Dropdown List",
    description="Endpoint for retrieving all service products (is_service_product=TRUE) for dropdown select lists. Accepts optional type filter ('sales' or 'purchase') to filter attached taxes.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown List Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 5,
                                        "name": "System Standard Fee",
                                        "price": 49.99,
                                        "is_service_product": True,
                                        "taxes": [],
                                        "tax_ids": []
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
@log_api_activity("Products", "GetServiceProductDropdownList")
@login_required
async def get_service_product_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            POST request. Accepts optional `type` parameter ('sales' or 'purchase') in payload to filter taxes.

        Authentication & Authorization:
            Checks `is_super_user` or `client_manage_products` permission.

        Database Integration:
            Executes stored procedure `public.get_service_product_dropdown_list($1)` to fetch all service products (is_service_product=TRUE).

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [...] }`.

        Purpose:
            Retrieves all service products (is_service_product=TRUE) for dropdown selection using Redis cache.
    """
    response = {"code": 0, "status": True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_products') or
        dictionary['data'].get('client_view_products')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})
    tax_type = data.get('type', '')
    cache_key = f"industry_service_product_dropdown_list_type_{tax_type}" if tax_type else "industry_service_product_dropdown_list_default_all_records"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_service_product_dropdown_list($1)",
        params=[json.dumps(data)]
    )
    if res_db['status']:
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if response.get('status'):
        try:
            await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


# ==========================================================
# CATEGORY 3: INDUSTRY PRODUCTS (is_fuel=FALSE, is_service_product=FALSE)
# ==========================================================

@router.post(
    "/create-industry-product",
    tags=["Station Products"],
    summary="Create Industry Product",
    description="Creates a station product (e.g. engine oil, snacks). Automatically sets is_fuel=False, is_service_product=False, and attaches session industry_id.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Product Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "id": 10,
                                "message": "Fuel station product created successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "CreateIndustryProduct")
@login_required
async def create_industry_product(
    request: Request,
    body: CreateIndustryProductRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing entity attributes for creation.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.create_industry_product($1)` passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message upon successful creation.

        Purpose:
            Registers a new Product Product record in the system.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id
    data['branch_id'] = dictionary['data'].get('branch_id')

    res = await DatabaseHandler.execute_query("CALL public.create_industry_product($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Fuel station product created successfully.'
        try:
            try:
                keys = await cache.keys("industry_product_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/update-industry-product",
    tags=["Station Products"],
    summary="Update Industry Product",
    description="Updates name, price, available_quantity of a fuel station product.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Product Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel station product updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "UpdateIndustryProduct")
@login_required
async def update_industry_product(
    request: Request,
    body: UpdateIndustryProductRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing updated entity attributes and record identifier (`res_id`).

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.update_industry_product($1)` passing serialized JSON payload.

        Response:
            Returns code=0, status=True, and success message upon successful update.

        Purpose:
            Updates existing attributes for a Product Product record.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')

    res = await DatabaseHandler.execute_query("CALL public.update_industry_product($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Fuel station product updated successfully.'
        try:
            try:
                keys = await cache.keys("industry_product_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.get(
    "/delete-industry-product/{rec_id}",
    tags=["Station Products"],
    summary="Delete Industry Product",
    description="Deletes a fuel station product by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Product Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel station product deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "DeleteIndustryProduct")
@login_required
async def delete_industry_product(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives target record ID as path parameter or in request payload.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.delete_industry_product($1)` passing target record ID.

        Response:
            Returns code=0, status=True, and success message upon deletion.

        Purpose:
            Deletes a Product Product record from the system.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_products')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    fs_id = dictionary['data'].get('industry_id')

    res = await DatabaseHandler.execute_query("CALL public.delete_industry_product($1)", params=[json.dumps({'rec_id': rec_id})])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = 'Fuel station product deleted successfully.'
        try:
            try:
                keys = await cache.keys("industry_product_*")
                if keys:
                    await cache.delete(*keys)
            except Exception:
                pass
        except Exception:
            pass
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-industry-product-form",
    tags=["Station Products"],
    summary="Get Industry Product Details",
    description="Fetches details for a single fuel station product.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Product Details Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 10,
                                    "name": "Engine Oil 5W-30",
                                    "price": 25.50,
                                    "industry_available_quantity": 100.0,
                                    "industry_id": 1,
                                    "income_account_id": 1,
                                    "income_account_name": "Sales - Lubricants",
                                    "income_account_code": "4002",
                                    "expense_account_id": 2,
                                    "expense_account_name": "Cost of Goods Sold - Lubricants",
                                    "expense_account_code": "5002"
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Products", "GetIndustryProductForm")
@login_required
async def get_industry_product_form(
    request: Request,
    body: ProductProductFormRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives record identifier as path parameter or query parameter.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_product_form($1)` to fetch form details.

        Response:
            Returns code=0, status=True, and detailed record fields in `data` key.

        Purpose:
            Retrieves detailed form data for editing or viewing a Product Product record.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_products') or
        dictionary['data'].get('client_view_products')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})

    res = await DatabaseHandler.execute_query("CALL public.get_industry_product_form($1)", params=[json.dumps(data)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['data'] = res.get('data')
    else:
        response.update({'code': 1, 'status': False})
    return response


@router.post(
    "/get-industry-product-list",
    tags=["Station Products"],
    summary="Get Industry Product List",
    description="Returns a paginated list of fuel station products for the active session fuel station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Product List Retreived",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 10,
                                        "name": "Engine Oil 5W-30",
                                        "price": 25.50,
                                        "quantity": 100.0,
                                        "income_account_id": 1,
                                        "income_account_name": "Sales - Lubricants",
                                        "income_account_code": "4002",
                                        "expense_account_id": 2,
                                        "expense_account_name": "Cost of Goods Sold - Lubricants",
                                        "expense_account_code": "5002"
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
@log_api_activity("Products", "GetIndustryProductList")
@login_required
async def get_industry_product_list(
    request: Request,
    body: GetIndustryProductListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives JSON request payload containing pagination params (`page`, `limit`), search params (`column`, `search_word`), or filter IDs.

        Permission Validation:
            Requires authentication (@login_required / @admin_login_required) and role permission authorization.

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_product_list($1)` to fetch filtered, paginated records.

        Response:
            Returns code=0, status=True, pagination details (`total_records`, `total_pages`, `page_size`), and data array.

        Purpose:
            Retrieves a filtered and paginated list of Product Product records.
    """
    response = {'code': 0, 'status': True}

    if not (
        dictionary['data'].get('is_super_user') or
        dictionary['data'].get('client_manage_products') or
        dictionary['data'].get('client_view_products')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    fs_id = dictionary['data'].get('industry_id')
    request_body['industry_id'] = fs_id
    request_body['branch_id'] = dictionary['data'].get('branch_id')

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or getattr(body, 'column', None))
    )

    cache_key = f"industry_product_list_fs_{fs_id}_default" if use_cache else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_industry_product_list($1)", params=[json.dumps(request_body or {})])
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


@router.get(
    "/get-color-fuel-type-dropdown",
    tags=["Fuel Products"],
    summary="Get Color Fuel Type Dropdown List",
    description="Returns a dropdown list of fuel products (types) containing ID, name, and color code for the station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Fuel Type Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Diesel",
                                        "color": "#FF5733"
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
@log_api_activity("Products", "GetColorFuelTypeDropdown")
@login_required
async def get_color_fuel_type_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            No query or body required. Uses authentication header for industry_id filtering.

        Permission Validation:
            Requires authentication (@login_required).

        Database Integration:
            Invokes stored procedure `CALL public.get_color_fuel_type_dropdown($1)`.

        Response:
            Returns code=0, status=True, and list of fuel types with color in `data` key.

        Purpose:
            Provides a dropdown array of fuel types with color mapping for tank setup and layout configurators.
    """
    response = {'code': 0, 'status': True}


    fs_id = dictionary['data'].get('industry_id')
    payload = {'industry_id': fs_id}

    res = await DatabaseHandler.execute_query("CALL public.get_color_fuel_type_dropdown($1)", params=[json.dumps(payload)])
    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        elif isinstance(res.get('data'), list):
            response['data'] = res['data']
    else:
        response.update({'code': 1, 'status': False})

    return response


@router.post(
    "/get-client-invoice-products",
    tags=["Station Products"],
    summary="Get Client Invoice Products Dropdown List",
    description="Returns a dropdown list of products (is_service_product IS NOT TRUE) filtered by industry_id for client invoices/bills. Accepts optional type filter ('sales' or 'purchase') to filter attached taxes.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dropdown List Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Super Petrol 95",
                                        "price": 10.0,
                                        "is_fuel": True,
                                        "is_service_product": False,
                                        "available_quantity": 1000.0,
                                        "color_code": "#10b981",
                                        "taxes": [],
                                        "tax_ids": []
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
@log_api_activity("Products", "GetClientInvoiceProducts")
@login_required
async def get_client_invoice_products(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            POST request. Accepts optional industry_id and `type` ('sales' or 'purchase') in request payload.

        Authentication & Authorization:
            Requires authentication (@login_required).

        Database Integration:
            Executes stored procedure `public.get_client_invoice_products($1)` to fetch products where is_service_product IS NOT TRUE.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'data': [...] }`.

        Purpose:
            Retrieves all non-service products (is_service_product IS NOT TRUE) for dropdown selection in client invoices/bills using Redis caching.
    """
    response = {"code": 0, "status": True}

    data = dict(request.state.payload or {})
    fs_id = data.get('industry_id') or dictionary['data'].get('industry_id')
    data['industry_id'] = fs_id
    tax_type = data.get('type', '')

    # cache_key = f"industry_client_invoice_products_fs_{fs_id}_type_{tax_type}" if fs_id else None

    # if cache_key:
    #     try:
    #         cached_data = await cache.get(cache_key)
    #         if cached_data:
    #             response['data'] = json.loads(cached_data)
    #             return response
    #     except Exception:
    #         pass

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_client_invoice_products($1)",
        params=[json.dumps(data)]
    )
    if res_db['status']:
        res_data = res_db.get('data', [])
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    # if cache_key and response.get('status'):
    #     try:
    #         await cache.set(cache_key, json.dumps(response.get('data', [])), ex=CACHE_DEFAULT_TIMEOUT)
    #     except Exception:
    #         pass

    return response


# ==========================================================
# ADMIN TEMPLATE FUEL TYPES
# ==========================================================

@router.post(
    "/create-fuel-type-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Create Fuel Type Template",
    description="Create a new fuel type template."
)
@log_api_activity("Product", "CreateFuelTypeTemplate")
@admin_login_required
async def create_fuel_type_template(
        request: Request,
        body: CreateFuelTypeRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_fuel_type_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    "/update-fuel-type-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Update Fuel Type Template",
    description="Update an existing fuel type template."
)
@log_api_activity("Product", "UpdateFuelTypeTemplate")
@admin_login_required
async def update_fuel_type_template(
        request: Request,
        body: UpdateFuelTypeRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_fuel_type_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.get(
    "/delete-fuel-type-template/{rec_id}",
    tags=["Product & Service Product & Fuel Type"],
    summary="Delete Fuel Type Template",
    description="Delete a fuel type template."
)
@log_api_activity("Product", "DeleteFuelTypeTemplate")
@admin_login_required
async def delete_fuel_type_template(
        request: Request,
        rec_id: int,
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = {'rec_id': rec_id}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.delete_fuel_type_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    "/get-fuel-type-list-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Get Fuel Type Templates",
    description="Retrieve a list of fuel type templates."
)
@log_api_activity("Product", "GetFuelTypeTemplateList")
@admin_login_required
async def get_fuel_type_template_list(
        request: Request,
        body: GetFuelTypeListRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_fuel_type_template_list($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response

@router.post(
    "/get-fuel-type-form-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Get Fuel Type Form Template",
    description="Get details of a fuel type template."
)
@log_api_activity("Product", "GetFuelTypeFormTemplate")
@admin_login_required
async def get_fuel_type_form_template(
        request: Request,
        body: ProductProductFormRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_fuel_type_form_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    "/create-industry-product-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Create Industry Product Template",
    description="Create a new fuel station product template."
)
@log_api_activity("Product", "CreateIndustryProductTemplate")
@admin_login_required
async def create_industry_product_template(
        request: Request,
        body: CreateIndustryProductRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.create_industry_product_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    "/update-industry-product-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Update Industry Product Template",
    description="Update an existing fuel station product template."
)
@log_api_activity("Product", "UpdateIndustryProductTemplate")
@admin_login_required
async def update_industry_product_template(
        request: Request,
        body: UpdateIndustryProductRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_industry_product_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.get(
    "/delete-industry-product-template/{rec_id}",
    tags=["Product & Service Product & Fuel Type"],
    summary="Delete Industry Product Template",
    description="Delete a fuel station product template."
)
@log_api_activity("Product", "DeleteIndustryProductTemplate")
@admin_login_required
async def delete_industry_product_template(
        request: Request,
        rec_id: int,
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = {'rec_id': rec_id}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.delete_industry_product_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    "/get-industry-product-form-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Get Industry Product Form Template",
    description="Get form details for a fuel station product template."
)
@log_api_activity("Product", "GetIndustryProductFormTemplate")
@admin_login_required
async def get_industry_product_form_template(
        request: Request,
        body: ProductProductFormRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_industry_product_form_template($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response


@router.post(
    "/get-industry-product-list-template",
    tags=["Product & Service Product & Fuel Type"],
    summary="Get Industry Product Templates",
    description="Retrieve a list of fuel station product templates."
)
@log_api_activity("Product", "GetIndustryProductTemplateList")
@admin_login_required
async def get_industry_product_template_list(
        request: Request,
        body: GetIndustryProductListRequest = Body(default={}),
        dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    response = {"code": 0, "message": "success", "status": True}
    data_dict = request.state.payload or {}

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_industry_product_template_list($1)",
        params=[json.dumps(data_dict)]
    )

    if res_db['status']:
        res_data = res_db.get('data', {})
        response.update(res_data)
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
    return response
