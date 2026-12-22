from fastapi import APIRouter, BackgroundTasks, Body, Request, Depends
from sqlalchemy import Boolean, Column, Date, ForeignKey, Integer, String
from application import Base
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.cloakroom_service import provision_cloakroom_workspace, sync_cloakroom_workspace_access
from services.attachment_service import get_attachment
from application.schemas.request.subscriptions import (
    CreateSubscriptionRequest,
    UpdateSubscriptionRequest,
    GetSubscriptionListRequest,
    SubscriptionStatusRequest,
    RenewSubscriptionRequest,
    SubscriptionChatToggleRequest,
    GetDealerListRequest
)
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from config import ProjectConfig
from application.models.mobile_users import get_auth_dictionary, admin_login_required, apply_pagination_filter
import asyncio
import json
import logging

router = APIRouter()


class subscriptions(Base):
    __tablename__ = 'subscriptions'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=True)
    status_id = Column(Integer, ForeignKey("subscriptions_status_master.id"), nullable=True)
    auto_renew = Column(Boolean, nullable=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    start_date = Column(Date, nullable=True)
    end_date = Column(Date, nullable=True)
    is_invoice_cancelled = Column(Boolean, nullable=True, default=False)
    mobile_user_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    tax_included = Column(Boolean, nullable=True, default=True)
    enable_chat = Column(Boolean, nullable=True, default=False)
    create_date = Column(Date, nullable=True)



@router.post(
    '/create-subscription',
    tags=["Subscriptions"],
    summary="Create Subscription",
    description="Endpoint for creating a new subscription record. Sets status to Draft automatically.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "CreateSubscription")
@admin_login_required
async def create_subscription(
    request: Request,
    body: CreateSubscriptionRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateSubscriptionRequest` body.

        Database Integration:
            Invokes stored procedure `public.create_subscription($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Creates a new subscription record.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.create_subscription($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if isinstance(response.get("data"), dict) and response["data"].get("id"):
                response["id"] = response["data"]["id"]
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
    '/get-subscription-list',
    tags=["Subscriptions"],
    summary="Get Subscription List",
    description="Endpoint for retrieving a paginated list of subscriptions.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscriptions Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Monthly Fuel Plan",
                                        "status_id": 1,
                                        "status_name": "Draft",
                                        "auto_renew": True,
                                        "industry_id": 1,
                                        "industry_name": "Station A",
                                        "start_date": "2026-08-10",
                                        "end_date": "2026-09-10",
                                        "is_invoice_cancelled": False,
                                        "mobile_user_id": 1,
                                        "mobile_user_name": "John Doe",
                                         "amount_untaxed": 100.0,
                                        "amount_tax": 15.0,
                                        "amount_total": 115.0,
                                        "invoice_count": 0,
                                        "lines": []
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
@log_api_activity("Subscriptions", "GetSubscriptionList")
@admin_login_required
async def get_subscription_list(
    request: Request,
    body: GetSubscriptionListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetSubscriptionListRequest`.

        Database Integration:
            Invokes stored procedure `public.get_subscription($1)`.

        Response Handling:
            Returns paginated list of subscriptions.

        Purpose:
            Retrieves list of subscriptions for display.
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
        not (body.id or body.search_word or body.column or body.mobile_user_id or body.industry_id or body.status_id or body.date or body.period_date or body.status_ids)
    )

    cache_key = "industry_subscriptions_list_default_all_records" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_subscription($1)", params=[json.dumps(request_body or {})])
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
    '/get-subscription-dropdown-list',
    tags=["Subscriptions"],
    summary="Get Subscription Dropdown List",
    description="Endpoint for retrieving subscriptions list for dropdown select.",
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
                                    {
                                        "id": 1,
                                        "name": "Monthly Fuel Plan",
                                        "mobile_user_id": 5,
                                        "mobile_user_name": "John Doe"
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
    '/get-subscription-dropdown',
    tags=["Subscriptions"],
    summary="Get Subscription Dropdown",
    description="Endpoint for retrieving subscriptions list for dropdown select.",
    include_in_schema=False
)
@log_api_activity("Subscriptions", "GetSubscriptionDropdownList")
@admin_login_required
async def get_subscription_dropdown_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request to get subscription dropdown list.

        Database Integration:
            Invokes stored procedure `public.get_subscription_dropdown_list($1)`.

        Response Handling:
            Returns array of subscriptions formatted for dropdowns.

        Purpose:
            Retrieves subscription list tailored for dropdown selection.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    cache_key = "industry_subscriptions_dropdown_list_default_all_records"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_subscription_dropdown_list($1)", params=[json.dumps({})])
    if res_db.get('status'):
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


@router.get(
    '/get-subscription-form/{rec_id}',
    tags=["Subscriptions"],
    summary="Get Subscription Form",
    description="Endpoint for retrieving subscription details by ID.",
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
                                    "name": "Monthly Fuel Plan",
                                    "status_id": 1,
                                    "status_name": "Draft",
                                    "amount_untaxed": 100.0,
                                    "amount_tax": 15.0,
                                    "amount_total": 115.0,
                                    "invoice_count": 0,
                                    "invoice_id": None,
                                    "lines": []
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "GetSubscriptionForm")
@admin_login_required
async def get_subscription_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying subscription ID.

        Database Integration:
            Invokes stored procedure `public.get_subscription_form($1)`.

        Response Handling:
            Returns dictionary with subscription details.

        Purpose:
            Retrieves subscription details by ID for form viewing or editing.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.get_subscription_form($1)", params=[json.dumps({'rec_id': rec_id})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    else:
        response.update({'code': 1, 'status': False, 'message': 'Record not found.'})
    return response


@router.post(
    '/get-dealer-list',
    tags=["Subscriptions"],
    summary="Get Dealer Mobile Users List",
    description="Endpoint for retrieving list of mobile users where is_dealer is true.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Dealers Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Dealer John"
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
@log_api_activity("Subscriptions", "GetDealerList")
@admin_login_required
async def get_dealer_list(
    request: Request,
    body: GetDealerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetDealerListRequest`.

        Database Integration:
            Invokes stored procedure `public.get_dealer_list($1)`.

        Response Handling:
            Returns list of dealer mobile users.

        Purpose:
            Retrieves mobile users flagged as dealers.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    request_body = dict(request.state.payload or {})
    use_cache = not body.search_word
    cache_key = "industry_dealer_list_default_all_records" if use_cache else None

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                response['data'] = json.loads(cached_data)
                return response
        except Exception:
            pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_dealer_list($1)", params=[json.dumps(request_body or {})])
    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
            if use_cache and cache_key and 'data' in res_data:
                try:
                    await cache.set(cache_key, json.dumps(res_data['data']), ex=CACHE_DEFAULT_TIMEOUT)
                except Exception:
                    pass
        elif isinstance(res_data, list):
            response['data'] = res_data
            if use_cache and cache_key:
                try:
                    await cache.set(cache_key, json.dumps(res_data), ex=CACHE_DEFAULT_TIMEOUT)
                except Exception:
                    pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res_db.get('message', 'Operation failed.')
        })
    return response


@router.post(
    '/update-subscription',
    tags=["Subscriptions"],
    summary="Update Subscription",
    description="Endpoint for updating subscription record details.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "UpdateSubscription")
@admin_login_required
async def update_subscription(
    request: Request,
    body: UpdateSubscriptionRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `UpdateSubscriptionRequest`.

        Database Integration:
            Invokes stored procedure `public.update_subscription($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Updates the details of an existing subscription.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.update_subscription($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if res['data'].get('status') and (data or {}).get('id'):
                await _push_cloakroom_access_for_subscription(int(data['id']))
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
    '/set-subscription-draft',
    tags=["Subscriptions"],
    summary="Set Subscription Status to Draft",
    description="Endpoint for updating subscription status to Draft.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Status Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription status updated to Draft successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "SetSubscriptionDraft")
@admin_login_required
async def set_subscription_draft(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `SubscriptionStatusRequest`.

        Database Integration:
            Invokes stored procedure `public.set_subscription_status($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Updates subscription status to Draft.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    payload = {"id": body.id, "status_name": "Draft"}
    res = await DatabaseHandler.execute_query("CALL public.set_subscription_status($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if res['data'].get('status'):
                await _push_cloakroom_access_for_subscription(body.id)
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


async def _push_cloakroom_access_for_subscription(subscription_id: int) -> dict:
    """Push subscription status, end_date, and enable_chat to Cloakroom for linked workspaces."""
    if not subscription_id:
        return {"status": False, "error": "Missing subscription ID."}
    try:
        info_res = await DatabaseHandler.execute_query(
            """
            SELECT sub.industry_id,
                   ssm.name AS subscription_status,
                   sub.end_date::text AS subscription_end_date,
                   COALESCE(sub.enable_chat, FALSE) AS enable_chat
            FROM subscriptions sub
            LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
            WHERE sub.id = $1
            LIMIT 1
            """,
            params=[int(subscription_id)],
        )
        row = info_res.get("data") if info_res.get("status") else None
        if not isinstance(row, dict) or not row.get("industry_id"):
            return {"status": False, "error": "Subscription or fuel station not found."}
        return await sync_cloakroom_workspace_access(
            industry_id=int(row["industry_id"]),
            subscription_status=row.get("subscription_status"),
            subscription_end_date=row.get("subscription_end_date"),
            enable_chat=bool(row.get("enable_chat")),
        )
    except Exception as exc:
        logging.getLogger("uvicorn.error").warning(
            f"[CLOAKROOM_ACCESS_PUSH_ERROR] subscription_id={subscription_id}: {exc}"
        )
        return {"status": False, "error": str(exc)}


async def _sync_cloakroom_workspace_for_subscription(subscription_id: int) -> dict:
    """
    Best-effort sync to provision a Cloakroom workspace & owner user when a
    subscription is activated. Logs failures without blocking activation.
    """
    if not subscription_id:
        return {"cloakroom_synced": False, "cloakroom_error": "Missing subscription ID."}

    try:
        info_res = await DatabaseHandler.execute_query(
            """
            SELECT fs.id AS industry_id,
                   fs.name AS industry_name,
                   fs.profile_id AS profile_id,
                   mu.email AS owner_email,
                   mu.name AS owner_name,
                   mu.mobile_number AS owner_phone,
                   mu.profile_id AS owner_profile_id,
                   ssm.name AS subscription_status,
                   sub.end_date::text AS subscription_end_date
            FROM subscriptions sub
            JOIN industry fs ON fs.id = sub.industry_id
            JOIN mobile_users mu ON mu.id = sub.mobile_user_id
            LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
            WHERE sub.id = $1
            LIMIT 1
            """,
            params=[int(subscription_id)],
        )
        row = info_res.get("data") if info_res.get("status") else None
        if not isinstance(row, dict):
            msg = f"Subscription {subscription_id} is missing industry or owner customer."
            logging.getLogger("uvicorn.error").warning(f"[CLOAKROOM_SYNC_SKIPPED] {msg}")
            return {"cloakroom_synced": False, "cloakroom_error": msg}

        owner_email = (row.get("owner_email") or "").strip()
        station_name = (row.get("industry_name") or "").strip()
        if not owner_email or not station_name:
            msg = f"Subscription {subscription_id} missing owner_email or industry_name."
            logging.getLogger("uvicorn.error").warning(f"[CLOAKROOM_SYNC_SKIPPED] {msg}")
            return {"cloakroom_synced": False, "cloakroom_error": msg}

        async def _load_station_icon():
            profile_id = row.get("profile_id")
            if not profile_id:
                return None, None, None
            try:
                att = await get_attachment(int(profile_id))
                if att and att.get("base64_content"):
                    return att["base64_content"], att.get("filename"), att.get("content_type")
            except Exception as img_exc:
                logging.getLogger("uvicorn.error").warning(
                    f"[CLOAKROOM_ICON_SKIPPED] industry_id={row['industry_id']} profile_id={profile_id}: {img_exc}"
                )
            return None, None, None

        async def _load_owner_avatar():
            owner_profile_id = row.get("owner_profile_id")
            if not owner_profile_id:
                return None, None, None
            try:
                owner_att = await get_attachment(int(owner_profile_id))
                if owner_att and owner_att.get("base64_content"):
                    return owner_att["base64_content"], owner_att.get("filename"), owner_att.get("content_type")
            except Exception as owner_img_exc:
                logging.getLogger("uvicorn.error").warning(
                    f"[CLOAKROOM_OWNER_AVATAR_SKIPPED] industry_id={row['industry_id']} profile_id={owner_profile_id}: {owner_img_exc}"
                )
            return None, None, None

        (icon_file, icon_filename, icon_mime_type), (owner_avatar_file, owner_avatar_filename, owner_avatar_mime_type) = await asyncio.gather(
            _load_station_icon(),
            _load_owner_avatar(),
        )

        prov = await provision_cloakroom_workspace(
            industry_id=int(row["industry_id"]),
            industry_name=station_name,
            owner_email=owner_email,
            owner_name=row.get("owner_name"),
            owner_phone=row.get("owner_phone"),
            icon_file=icon_file,
            icon_filename=icon_filename,
            icon_mime_type=icon_mime_type,
            owner_avatar_file=owner_avatar_file,
            owner_avatar_filename=owner_avatar_filename,
            owner_avatar_mime_type=owner_avatar_mime_type,
            subscription_status=row.get("subscription_status"),
            subscription_end_date=row.get("subscription_end_date"),
            enable_chat=True,
        )
        if prov.get("status") and prov.get("workspace_id"):
            await DatabaseHandler.execute_query(
                """
                UPDATE industry
                SET cloakroom_workspace_id = $1,
                    cloakroom_api_key = COALESCE($2, cloakroom_api_key)
                WHERE id = $3
                """,
                params=[
                    int(prov["workspace_id"]),
                    prov.get("workspace_api_key"),
                    int(row["industry_id"]),
                ],
            )
            return {
                "cloakroom_synced": True,
                "cloakroom_workspace_id": prov["workspace_id"],
            }

        return {
            "cloakroom_synced": False,
            "cloakroom_error": prov.get("error") or "Cloakroom provisioning failed.",
        }
    except Exception as exc:
        logging.getLogger("uvicorn.error").error(
            f"[CLOAKROOM_SYNC_ERROR] subscription_id={subscription_id}: {exc}"
        )
        return {"cloakroom_synced": False, "cloakroom_error": str(exc)}


@router.post(
    '/set-subscription-active',
    tags=["Subscriptions"],
    summary="Set Subscription Status to Active",
    description="Endpoint for updating subscription status to Active.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Status Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription status updated to Active successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/set-subscription-live',
    tags=["Subscriptions"],
    summary="Set Subscription Status to Active",
    description="Endpoint for updating subscription status to Active.",
    include_in_schema=False
)
@log_api_activity("Subscriptions", "SetSubscriptionActive")
@admin_login_required
async def set_subscription_active(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `SubscriptionStatusRequest`.

        Database Integration:
            Invokes stored procedure `public.set_subscription_status($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Updates subscription status to Active.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    payload = {"id": body.id, "status_name": "Active"}
    res = await DatabaseHandler.execute_query("CALL public.set_subscription_status($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if res['data'].get('status'):
                await _push_cloakroom_access_for_subscription(body.id)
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

async def set_subscription_live(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    return await set_subscription_active(request, body, dictionary)


@router.post(
    '/set-subscription-chat',
    tags=["Subscriptions"],
    summary="Toggle Subscription Chat (Cloakroom)",
    description="Enables or disables Cloakroom chat for a subscription and provisions its Cloakroom workspace when enabled.",
)
@log_api_activity("Subscriptions", "SetSubscriptionChat")
@admin_login_required
async def set_subscription_chat(
    request: Request,
    body: SubscriptionChatToggleRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """Update `subscriptions.enable_chat` and directly provision Cloakroom workspace when enabled."""
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    sub_id = data.get("id")
    enable_chat = bool(data.get("enable_chat"))
    if not sub_id:
        return {
            'code': 1,
            'status': False,
            'message': 'Subscription ID is required.'
        }

    sync_result = {}
    if enable_chat:
        sync_result = await _sync_cloakroom_workspace_for_subscription(int(sub_id))
        if not sync_result.get("cloakroom_synced"):
            return {
                'code': 1,
                'status': False,
                'message': sync_result.get('cloakroom_error') or 'Cloakroom workspace sync failed.',
                **sync_result,
            }

    res = await DatabaseHandler.execute_query(
        """
        WITH updated AS (
            UPDATE subscriptions
            SET enable_chat = $1
            WHERE id = $2
            RETURNING id, COALESCE(enable_chat, FALSE) AS enable_chat
        )
        SELECT id, enable_chat FROM updated
        """,
        params=[enable_chat, int(sub_id)],
    )
    row = res.get('data') if res.get('status') else None
    if not isinstance(row, dict):
        return {
            'code': 1,
            'status': False,
            'message': res.get('message') or 'Subscription record not found.'
        }

    if not enable_chat:
        await _push_cloakroom_access_for_subscription(int(sub_id))

    try:
        keys = await cache.keys("industry_subscriptions_*")
        if keys:
            await cache.delete(*keys)
    except Exception:
        pass

    response.update({
        'id': row['id'],
        'enable_chat': bool(row['enable_chat']),
        'message': 'Chat enabled and Cloakroom workspace synced successfully.' if enable_chat else 'Chat disabled successfully.',
        **sync_result,
    })
    return response


@router.post(
    '/set-subscription-expired',
    tags=["Subscriptions"],
    summary="Set Subscription Status to Expired",
    description="Endpoint for updating subscription status to Expired.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Status Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription status updated to Expired successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "SetSubscriptionExpired")
@admin_login_required
async def set_subscription_expired(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `SubscriptionStatusRequest`.

        Database Integration:
            Invokes stored procedure `public.set_subscription_status($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Updates subscription status to Expired.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    payload = {"id": body.id, "status_name": "Expired"}
    res = await DatabaseHandler.execute_query("CALL public.set_subscription_status($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if res['data'].get('status'):
                await _push_cloakroom_access_for_subscription(body.id)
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
    '/set-subscription-cancelled',
    tags=["Subscriptions"],
    summary="Set Subscription Status to Cancelled",
    description="Endpoint for updating subscription status to Cancelled.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Status Updated",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription status updated to Cancelled successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "SetSubscriptionCancelled")
@admin_login_required
async def set_subscription_cancelled(
    request: Request,
    body: SubscriptionStatusRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `SubscriptionStatusRequest`.

        Database Integration:
            Invokes stored procedure `public.set_subscription_status($1)`.

        Response Handling:
            Returns success payload or error message.

        Purpose:
            Updates subscription status to Cancelled.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    payload = {"id": body.id, "status_name": "Cancelled"}
    res = await DatabaseHandler.execute_query("CALL public.set_subscription_status($1)", params=[json.dumps(payload)])
    if res.get('status') and res.get('data'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
            if res['data'].get('status'):
                await _push_cloakroom_access_for_subscription(body.id)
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
    '/delete-subscription/{rec_id}',
    tags=["Subscriptions"],
    summary="Delete Subscription",
    description="Endpoint for deleting a subscription record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Subscription Deleted",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Subscription deleted successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "DeleteSubscription")
@admin_login_required
async def delete_subscription(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying subscription ID to delete.

        Database Integration:
            Invokes stored procedure `public.delete_subscription($1)`.

        Response Handling:
            Returns success payload or error message if deletion fails.

        Purpose:
            Deletes an existing subscription record by ID.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_subscription($1)", params=[json.dumps({'rec_id': rec_id})])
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
    '/get-subscription-status-dropdown',
    tags=["Subscriptions"],
    summary="Get Subscription Status Dropdown",
    description="Endpoint for retrieving subscription status list for dropdown select.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Status Dropdown Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {"id": 1, "name": "Draft"},
                                    {"id": 2, "name": "Active"}
                                ]
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Subscriptions", "GetSubscriptionStatusDropdown")
@admin_login_required
async def get_subscription_status_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request to get subscription status dropdown list.

        Database Integration:
            Invokes stored procedure `public.get_subscription_status_dropdown($1)`.

        Response Handling:
            Returns array of statuses formatted for dropdowns.

        Purpose:
            Retrieves status list tailored for filtering dropdown selection.
    """
    response = {'code': 0, 'status': True}
    if not dictionary['data'].get('admin_manage_subscription'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    cache_key = "industry_subscriptions_status_dropdown_list"

    try:
        cached_data = await cache.get(cache_key)
        if cached_data:
            response['data'] = json.loads(cached_data)
            return response
    except Exception:
        pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_subscription_status_dropdown($1)", params=[json.dumps({})])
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


@router.get(
    '/get-initial-data-template/{industry_id}',
    tags=["Subscriptions"],
    summary="Get Initial Data Template",
    description="Endpoint for retrieving default template configuration data for new subscriptions.",
    responses={
        200: {
            "description": "Successful Response"
        }
    }
)
@log_api_activity("Subscriptions", "GetInitialDataTemplate")
@admin_login_required
async def get_initial_data_template(
    request: Request,
    industry_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives `industry_id` as a path parameter.

        Database Integration:
            Invokes stored procedure `public.get_initial_data_template($1)`.

        Response Handling:
            Returns template configuration details for shift types, products, taxes, etc.

        Purpose:
            Retrieves template data to speed up the new subscription onboarding process.
    """
    response = {'code': 0, 'status': True}

    # Must use Admin Manage Subscription logic permission check
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_initial_data_template($1)",
        params=[json.dumps({'industry_id': industry_id})]
    )

    if res_db.get('status') and res_db.get('data'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res_db.get('message', 'Operation failed.')
        })

    return response

@router.post(
    '/save-initial-template-data',
    tags=["Subscriptions"],
    summary="Save Initial Template Data to Industry",
    description="Endpoint for cloning initial template forms to a specific fuel station."
)
@log_api_activity("Subscriptions", "SaveInitialTemplateData")
@admin_login_required
async def save_initial_template_data(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    payload = request.state.payload or {}
    res_db = await DatabaseHandler.execute_query("CALL public.save_initial_template_data($1)", params=[json.dumps(payload)])

    if res_db.get('status'):
        if isinstance(res_db.get('data'), dict):
            response.update(res_db['data'])
            if response.get('status'):
                try:
                    keys = await cache.keys("industry_client_customer_coa_list_*")
                    if keys:
                        await cache.delete(*keys)
                except Exception:
                    pass
    else:
        response.update({'code': 1, 'status': False, 'message': res_db.get('message', 'Operation failed.')})
    return response


@router.post("/renew-subscription", tags=["Subscriptions"])
@log_api_activity("Subscriptions", "RenewSubscription")
@admin_login_required
async def renew_subscription(
    request: Request,
    body: RenewSubscriptionRequest,
    dictionary: dict = Depends(get_auth_dictionary),
) -> dict:
    if not dictionary["data"].get("admin_manage_subscription"):
        return {"code": 1, "status": False, "message": "Access Denied."}
    result = await DatabaseHandler.execute_query(
        "CALL public.renew_subscription($1)", params=[body.model_dump_json(exclude_none=True)]
    )
    if not result.get("status") or not isinstance(result.get("data"), dict):
        return {"code": 1, "status": False, "message": "Unable to renew subscription."}
    if result["data"].get("status"):
        keys = await cache.keys("industry_subscriptions_*")
        if keys:
            await cache.delete(*keys)
    return result["data"]


@router.get("/admin-dashboard-stats", tags=["Dashboard"], summary="Get Admin Dashboard Statistics")
@log_api_activity("Dashboard", "GetAdminDashboardStats")
@admin_login_required
async def get_admin_dashboard_stats(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary),
):
    response = {"code": 0, "status": True}
    res = await DatabaseHandler.execute_query("CALL public.get_admin_dashboard_stats($1)", params=[json.dumps({})])
    if res.get("status") and res.get("data"):
        if isinstance(res["data"], dict):
            response.update(res["data"])
    else:
        response.update({"code": 1, "status": False, "message": res.get("message", "Operation failed.")})
    return response

