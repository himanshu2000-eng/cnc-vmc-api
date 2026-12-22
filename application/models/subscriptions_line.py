from fastapi import APIRouter, Body, Request, Depends
from sqlalchemy import Column, Float, ForeignKey, Integer
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter
from application.schemas.request.subscriptions_line import (
    CreateSubscriptionLineRequest,
    UpdateSubscriptionLineRequest,
    GetSubscriptionLineListRequest
)
import json

router = APIRouter()


class subscriptions_line(Base):
    __tablename__ = 'subscriptions_line'

    id = Column(Integer, primary_key=True)
    subscriptions_id = Column(Integer, ForeignKey("subscriptions.id"), nullable=True)
    product_id = Column(Integer, ForeignKey("product_product.id"), nullable=True)
    quantity = Column(Float, nullable=True, default=0.0)
    price = Column(Float, nullable=True, default=0.0)
    untaxed_amount = Column(Float, nullable=True, default=0.0)
    tax_amount = Column(Float, nullable=True, default=0.0)
    subtotal = Column(Float, nullable=True, default=0.0)


@router.post(
    '/create-subscription-line',
    tags=["Subscriptions"],
    summary="Create Subscription Line",
    description="Endpoint for creating a new line item in a subscription.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Line Created",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription line created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "CreateSubscriptionLine")
@admin_login_required
async def create_subscription_line(
    request: Request,
    body: CreateSubscriptionLineRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateSubscriptionLineRequest` body containing subscription line data.

        Database Integration:
            Invokes stored procedure `public.create_subscription_line($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Creates a new line item in a subscription.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_subscription_line($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_subscriptions_*")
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
    '/get-subscription-line-list',
    tags=["Subscriptions"],
    summary="Get Subscription Line List",
    description="Endpoint for retrieving a paginated list of subscription line items.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Lines Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "subscriptions_id": 1,
                                        "subscription_name": "Monthly Fuel Plan",
                                        "product_id": 1,
                                        "product_name": "Fuel Product",
                                        "quantity": 2.0,
                                        "price": 50.0,
                                        "tax_ids": [1],
                                        "tax_name": "VAT 15%",
                                        "tax_percentage": 15.0,
                                        "untaxed_amount": 100.0,
                                        "tax_amount": 15.0,
                                        "subtotal": 115.0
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
@log_api_activity("Subscriptions", "GetSubscriptionLineList")
@admin_login_required
async def get_subscription_line_list(
    request: Request,
    body: GetSubscriptionLineListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetSubscriptionLineListRequest` containing optional filters (`page`, `limit`, etc.).

        Database Integration:
            Invokes stored procedure `public.get_subscription_line_list($1)` to fetch paginated subscription lines.

        Response Handling:
            Returns a dictionary with `total_records`, `total_pages`, `data`, etc.

        Purpose:
            Retrieves list of subscription line items for display.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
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
        not (body.id or body.subscriptions_id or body.product_id)
    )

    cache_key = "industry_subscriptions_line_list_default_all_records" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_subscription_line_list($1)", params=[json.dumps(request_body or {})])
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


@router.get(
    '/get-subscription-line-form/{rec_id}',
    tags=["Subscriptions"],
    summary="Get Subscription Line Form",
    description="Endpoint for retrieving subscription line details by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Form Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "subscriptions_id": 1,
                                    "subscription_name": "Monthly Fuel Plan",
                                    "product_id": 1,
                                    "product_name": "Fuel Product",
                                    "quantity": 2.0,
                                    "price": 50.0,
                                    "tax_ids": [1],
                                    "tax_name": "VAT 15%",
                                    "tax_percentage": 15.0,
                                    "untaxed_amount": 100.0,
                                    "tax_amount": 15.0,
                                    "subtotal": 115.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "GetSubscriptionLineForm")
@admin_login_required
async def get_subscription_line_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying subscription line ID.

        Database Integration:
            Invokes stored procedure `public.get_subscription_line_form($1)`.

        Response Handling:
            Returns dictionary with subscription line details under `data` or error message if not found.

        Purpose:
            Retrieves subscription line details by ID for form viewing or editing.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_line_form($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response['data'] = res['data']
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


@router.post(
    '/update-subscription-line',
    tags=["Subscriptions"],
    summary="Update Subscription Line",
    description="Endpoint for updating subscription line item details.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Line Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription line updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "UpdateSubscriptionLine")
@admin_login_required
async def update_subscription_line(
    request: Request,
    body: UpdateSubscriptionLineRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `UpdateSubscriptionLineRequest` containing updated line item details.

        Database Integration:
            Invokes stored procedure `public.update_subscription_line($1)`.

        Response Handling:
            Returns success payload or error message on failure.

        Purpose:
            Updates the details of an existing subscription line item.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_subscription_line($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_subscriptions_*")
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
    '/delete-subscription-line/{rec_id}',
    tags=["Subscriptions"],
    summary="Delete Subscription Line",
    description="Endpoint for deleting a subscription line item by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Line Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription line deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "DeleteSubscriptionLine")
@admin_login_required
async def delete_subscription_line(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying subscription line ID to delete.

        Database Integration:
            Invokes stored procedure `public.delete_subscription_line($1)`.

        Response Handling:
            Returns success payload or error message if the deletion fails.

        Purpose:
            Deletes an existing subscription line item by ID.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_subscription_line($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            try:
                keys = await cache.keys("industry_subscriptions_*")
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
