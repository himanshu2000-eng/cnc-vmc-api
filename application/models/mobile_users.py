from typing import Optional
from fastapi import APIRouter, Body, Request, Depends, BackgroundTasks
from fastapi import HTTPException, Response, status
from services.log_service import log_api_activity
from services.db_service import DatabaseHandler
from services.audit_context import (
    AuditContext,
    extract_client_ip,
    reset_audit_context,
    set_audit_context,
)
from services.mail_service import EmailHandler
from services.cloudflare_turnstile_service import verify_turnstile
from services.crypto_service import encrypt_data, decrypt_data
from services.hash_service import verify_password, get_crypt_context
from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT
from services.two_factor_authentication_service import AuthenticationService
from application.schemas.request.mobile_users import (
    LoginUserRequest,
    CreateMobileUserRequest,
    UpdateMobileUserRequest,
    GetUserListRequest,
    SendForgotPasswordLinkRequest,
    ResetPasswordRequest,
    CreateCustomerRequest,
    GetCustomerListRequest,
    ChangeIndustryRequest,
    CreateClientCustomerRequest,
    UpdateClientCustomerRequest,
    GetClientCustomerListRequest,
    CreateVendorRequest,
    GetVendorListRequest,
    GetMobileUserDueAmountRequest,
    GetVendorDropdownListRequest,
    GetIndustryCustomersRequest,
    UpdateProfileImageRequest,
    DeleteIndustryUserRequest,
    UpdateMyProfileRequest
)
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String, DateTime, Float, Date
from application import Base
import asyncio
import json
import string
import random
import re
from datetime import datetime, timezone, timedelta
from config import ProjectConfig, GOOGLE_TOKEN_INFO_URL, WEB_CLIENT_ID, MOBILE_CLIENT_ID, filestore_url
from services.attachment_service import save_attachment
import httpx
from functools import wraps
import logging
error_logger = logging.getLogger("uvicorn.error")
error_logger.propagate = True

router = APIRouter()


class mobile_users(Base):
    __tablename__ = 'mobile_users'

    id = Column(Integer, primary_key=True)
    name = Column(String, nullable=False)
    email = Column(String, nullable=False)
    password = Column(String, nullable=True)
    forgot_pwd_token = Column(String, nullable=True)
    type_id = Column(Integer, ForeignKey("user_type.id"), nullable=True)
    mobile_number = Column(String, nullable=True)
    is_active = Column(Boolean, nullable=True, default=True)
    industry_id = Column(Integer, ForeignKey("industry.id"), nullable=True)
    selected_branch_id = Column(Integer, ForeignKey("industry_branch.id"), nullable=True)
    authorize_token = Column(String, nullable=True)
    token_expiry = Column(DateTime, nullable=True)
    country_id = Column(Integer, ForeignKey("country_master.id"), nullable=True)
    state_id = Column(Integer, ForeignKey("state_master.id"), nullable=True)
    city_id = Column(Integer, ForeignKey("city_master.id"), nullable=True)
    street = Column(String, nullable=True)
    user_role_id = Column(Integer, ForeignKey("user_role.id"), nullable=True)
    auto_assign_industry = Column(Boolean, nullable=True, default=False)
    website = Column(String)
    two_factor_authentication = Column(Boolean, nullable=True)
    secret_key = Column(String, nullable=True)
    is_dealer = Column(Boolean, nullable=True, default=False)
    is_fuel_customer = Column(Boolean, nullable=True, default=False)
    is_default_customer = Column(Boolean, nullable=True, default=False)
    is_fuel_vendor = Column(Boolean, nullable=True, default=False)
    credit_limit = Column(Float, nullable=True, default=0.0)
    apply_credit = Column(Boolean, nullable=True, default=False)
    profile_id = Column(
        Integer,
        ForeignKey("attachments.id"),
        nullable=True
    )
    account_receivable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    account_payable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)

    # Customer-level default accounts. Industry defaults remain unchanged.
    default_sales_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_purchase_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_receivable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_payable_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_tax_received_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_account_tax_paid_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_payment_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_inventory_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    default_cogs_account_id = Column(Integer, ForeignKey("account_account.id"), nullable=True)
    # Owner / Customer-level VAT period and filing configuration
    vat_start_date = Column(Date, nullable=True)
    vat_payment_partner_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    vat_period_type = Column(String, nullable=True, default="monthly")
    vat_filing_deadline_days = Column(Integer, nullable=True, default=20)

    # Owner / Customer-level GST period and filing configuration
    gst_start_date = Column(Date, nullable=True)
    gst_payment_partner_id = Column(Integer, ForeignKey("mobile_users.id"), nullable=True)
    gst_period_type = Column(String, nullable=True, default="monthly")
    gst_filing_deadline_days = Column(Integer, nullable=True, default=20)

    # Reporting & Invoicing Configuration Fields
    reporting_company_name = Column(String, nullable=True)
    reporting_phone = Column(String, nullable=True)
    reporting_email = Column(String, nullable=True)
    reporting_gst_number = Column(String, nullable=True)
    reporting_vat_number = Column(String, nullable=True)
    reporting_cin_number = Column(String, nullable=True)
    reporting_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_watermark_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_theme_color = Column(String, nullable=True, default="#063bea")
    reporting_street = Column(String, nullable=True)
    reporting_city_id = Column(Integer, ForeignKey("city_master.id"), nullable=True)
    reporting_state_id = Column(Integer, ForeignKey("state_master.id"), nullable=True)
    reporting_country_id = Column(Integer, ForeignKey("country_master.id"), nullable=True)
    reporting_pincode = Column(String, nullable=True)
    reporting_label_color = Column(String, nullable=True, default="#0f172a")
    reporting_value_color = Column(String, nullable=True, default="#212529")
    reporting_table_header_color = Column(String, nullable=True, default="#ffffff")
    is_cloakroom_invited = Column(Boolean, nullable=True, default=False)



def apply_pagination_filter(cached_data, page, limit):
    total_data = cached_data.get('data') or []
    total_records = cached_data.get('total_records') or len(total_data)
    if limit == -1:
        return {
            'total_records': total_records,
            'total_pages': 1,
            'page_size': total_records,
            'data': total_data
        }
    start = (page - 1) * limit
    end = start + limit

    return {
        'total_records': total_records,
        'total_pages': (total_records + limit - 1) // limit if limit > 0 else 1,
        'page_size': limit,
        'data': total_data[start:end]
    }


def is_valid_email(email: str) -> bool:
    return bool(re.match(r"[^@]+@[^@]+\.[^@]+", email))


async def _save_mobile_user_uploads(uploads):
    """
        Save multiple Base64 mobile user uploads concurrently and return the saved attachment IDs.

        Args:
            uploads (tuple): Items of (upload, id_field, default_filename, error_message).

        Returns:
            dict: Mapping of id_field to the saved attachment ID for every successful upload.

        Each upload is awaited in parallel through asyncio.gather, while a failed upload is
        logged with its own message and never aborts the other uploads (same behaviour as the
        previous per-upload try/except blocks).
    """
    pending_uploads = []
    for upload, id_field, default_filename, error_message in uploads:
        if not upload:
            continue
        upload_dict = upload if isinstance(upload, dict) else (
            upload.model_dump() if hasattr(upload, "model_dump") else getattr(upload, "__dict__", {})
        )
        if not isinstance(upload_dict, dict) or not upload_dict.get("base64_data"):
            continue
        pending_uploads.append((id_field, default_filename, upload_dict, error_message))

    if not pending_uploads:
        return {}

    attachment_results = await asyncio.gather(
        *(
            save_attachment(
                base64_file=upload_dict.get("base64_data"),
                filename=upload_dict.get("filename", default_filename),
                content_type=upload_dict.get("content_type", "image/png")
            )
            for id_field, default_filename, upload_dict, error_message in pending_uploads
        ),
        return_exceptions=True,
    )

    saved_attachments = {}
    for (id_field, default_filename, upload_dict, error_message), attachment_result in zip(pending_uploads, attachment_results):
        if isinstance(attachment_result, Exception):
            error_logger.error(error_message, attachment_result)
            continue
        if attachment_result:
            saved_attachments[id_field] = attachment_result
    return saved_attachments


def generate_random_string(length=16):
    """
        Input Handling:
            Receives an optional input:
                - length (int): Desired length of the random string (default is 16)

        Generation Logic:
            Uses a combination of:
                - Uppercase letters (A-Z)
                - Lowercase letters (a-z)
                - Digits (0-9)

        Processing:
            - Combines characters using `string.ascii_letters` and `string.digits`
            - Randomly selects characters using `random.choices()`
            - Joins the selected characters into a single string

        Response:
            Returns a randomly generated alphanumeric string of the specified length

        Purpose:
            Generates secure and unpredictable random strings that can be used for
            tokens, identifiers, passwords, or other unique values within the system.
    """
    characters = string.ascii_letters + string.digits
    return ''.join(random.choices(characters, k=length))

async def verify_google_id_token(token):
    """
        Input Handling:
            - token (str): Google OAuth ID Token string.

        Processing:
            - Calls Google token verification API (`GOOGLE_TOKEN_INFO_URL`).
            - Validates audience matches client IDs (`WEB_CLIENT_ID`, `MOBILE_CLIENT_ID`).
            - Validates token expiration date.

        Response:
            - Dict with `is_valid` flag and user info or failure message.

        Purpose:
            Verifies Google OAuth ID tokens for social authentication.
    """
    try:
        async with httpx.AsyncClient(timeout=10.0) as client:
            r = await client.get(GOOGLE_TOKEN_INFO_URL, params={"id_token": token})
        if r.status_code != 200:
            return {"is_valid": False, "message": "Google token verification failed."}
        d = r.json()
        if d.get("aud") not in [WEB_CLIENT_ID, MOBILE_CLIENT_ID]:
            return {"is_valid": False, "message": "Google token audience mismatch."}
        if int(datetime.now(timezone.utc).timestamp()) > int(d.get("exp", 0)):
            return {"is_valid": False, "message": "Google token has expired."}
        return {
            "is_valid": True, "google_id": d.get("sub"),
            "google_email": d.get("email"), "display_name": d.get("name", ""),
            "avatar_url": d.get("picture"), "is_email_verified": d.get("email_verified") == "true",
        }
    except httpx.TimeoutException:
        return {"is_valid": False, "message": "Google verification timed out."}
    except Exception as e:
        return {"is_valid": False, "message": f"Google token verification failed: {e}"}


def get_auth_dictionary():
    return None


def admin_login_required(fn):
    """
        Input Handling:
            Receives:
                - fn (function): The function to be wrapped by the decorator
                - Extracts `auth-token` from request headers

        Authentication Logic:
            - Checks if `auth-token` is present in the request headers
            - Decrypts the token using `decrypt_data`
            - Prepares a dictionary containing:
                - login_token (decrypted)
                - current UTC time

        Database Integration:
            - Calls stored procedure `check_login_token_expiry` with token data
            - Validates whether the token is active or expired

        Processing:
            - If token is valid:
                - Merges response data into dictionary
                - Removes sensitive token from dictionary
            - If token is invalid or expired:
                - Returns unauthorized response with message
            - If token is missing:
                - Returns unauthorized response (401)

        Error Handling:
            - Catches exceptions and returns a 500 error with exception details

        Response:
            - If authentication succeeds:
                - Proceeds to execute the wrapped function with updated dictionary
            - If authentication fails:
                - Returns appropriate error response (401 or 500)

        Purpose:
            Acts as a middleware decorator to secure API endpoints by validating
            login tokens, ensuring only authenticated users can access protected
            resources.
    """

    @wraps(fn)
    async def decorator(*args, **kwargs):
        request = kwargs.get('request') or next(
            (arg for arg in args if isinstance(arg, Request)),
            None
        )

        dictionary = {
            'login_token': request.headers.get('auth-token') if request else None,
            'time': datetime.now(timezone.utc).isoformat()
        }

        try:
            if not dictionary['login_token']:
                return {}, 401

            try:
                dictionary['login_token'] = decrypt_data(dictionary['login_token'])
            except Exception:
                return {
                    'message': 'Access Denied.'
                }, 401

            res = await DatabaseHandler.execute_query(
                "CALL public.admn_check_login_token_expiry($1)",
                params=[json.dumps(dictionary)]
            )

            if not (
                res.get('status')
                and isinstance(res.get('data'), dict)
                and 'message' not in res['data']
            ):
                return {
                    'message': (
                        res.get('data', {}).get('message', 'Authentication failed.')
                        if isinstance(res.get('data'), dict)
                        else 'Authentication failed.'
                    )
                }, 401

            if isinstance(res, dict):
                dictionary.update(res)
                if isinstance(res.get('data'), dict):
                    dictionary.update(res['data'])
            dictionary.pop('login_token', None)

            # Inject authenticated dictionary
            kwargs['dictionary'] = dictionary

            auth_data = dictionary.get('data') if isinstance(dictionary.get('data'), dict) else {}
            audit_token = set_audit_context(
                AuditContext(
                    user_id=auth_data.get('user_id'),
                    user_name=auth_data.get('user_name'),
                    user_email=auth_data.get('email'),
                    panel_type='admin',
                    industry_id=None,
                    ip_address=extract_client_ip(request),
                )
            )
            try:
                return await fn(*args, **kwargs)
            finally:
                reset_audit_context(audit_token)

        except HTTPException:
            raise
        except Exception as e:
            return {'message': str(e)}, 500

    return decorator



def login_required(fn):
    """
        Input Handling:
            Receives:
                - fn (function): The function to be wrapped by the decorator
                - Extracts `auth-token` from request headers

        Authentication Logic:
            - Checks if `auth-token` is present in the request headers
            - Decrypts the token using `decrypt_data`
            - Prepares a dictionary containing:
                - login_token (decrypted)
                - current UTC time

        Database Integration:
            - Calls stored procedure `check_login_token_expiry` with token data
            - Validates whether the token is active or expired

        Processing:
            - If token is valid:
                - Merges response data into dictionary
                - Removes sensitive token from dictionary
            - If token is invalid or expired:
                - Returns unauthorized response with message
            - If token is missing:
                - Returns unauthorized response (401)

        Error Handling:
            - Catches exceptions and returns a 500 error with exception details

        Response:
            - If authentication succeeds:
                - Proceeds to execute the wrapped function with updated dictionary
            - If authentication fails:
                - Returns appropriate error response (401 or 500)

        Purpose:
            Acts as a middleware decorator to secure API endpoints by validating
            login tokens, ensuring only authenticated users can access protected
            resources.
    """

    @wraps(fn)
    async def decorator(*args, **kwargs):
        request = kwargs.get('request') or next(
            (arg for arg in args if isinstance(arg, Request)),
            None
        )

        dictionary = {
            'login_token': request.headers.get('auth-token') if request else None,
            'time': datetime.now(timezone.utc).isoformat()
        }

        try:
            if not dictionary['login_token']:
                return {}, 401

            try:
                dictionary['login_token'] = decrypt_data(dictionary['login_token'])
            except Exception:
                return {
                    'message': 'Access Denied.'
                }, 401

            res = await DatabaseHandler.execute_query(
                "CALL public.check_login_token_expiry($1)",
                params=[json.dumps(dictionary)]
            )

            if not (
                res.get('status')
                and isinstance(res.get('data'), dict)
                and 'message' not in res['data']
            ):
                return {
                    'message': (
                        res.get('data', {}).get('message', 'Authentication failed.')
                        if isinstance(res.get('data'), dict)
                        else 'Authentication failed.'
                    )
                }, 401

            if isinstance(res, dict):
                dictionary.update(res)
                if isinstance(res.get('data'), dict):
                    dictionary.update(res['data'])
            dictionary.pop('login_token', None)

            # Inject authenticated dictionary
            kwargs['dictionary'] = dictionary

            auth_data = dictionary.get('data') if isinstance(dictionary.get('data'), dict) else {}
            is_admin_user = bool(auth_data.get('is_super_user'))
            audit_token = set_audit_context(
                AuditContext(
                    user_id=auth_data.get('user_id'),
                    user_name=auth_data.get('user_name'),
                    user_email=auth_data.get('email'),
                    panel_type='admin' if is_admin_user else 'client',
                    industry_id=None if is_admin_user else auth_data.get('industry_id'),
                    ip_address=extract_client_ip(request),
                )
            )
            try:
                return await fn(*args, **kwargs)
            finally:
                reset_audit_context(audit_token)

        except Exception as e:
            return {'message': str(e)}, 500

    return decorator


@router.post(
    '/login-user',
    tags=["Users"],
    summary="Login User",
    description="Endpoint for mobile user login using email and password or Google OAuth ID token. Validates credentials and generates a login token for authenticated sessions.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Login Successful",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Logged In Successfully!",
                                "2fa": False,
                                "type": "Admin",
                                "name": "encrypted_name_string",
                                "email": "encrypted_email_string",
                                "login_token": "encrypted_token_string",
                                "role": "Admin"
                            }
                        },
                        "2fa_required": {
                            "summary": "2FA Required / Setup Needed",
                            "value": {
                                "code": 0,
                                "status": True,
                                "2fa": True,
                                "type": "Admin",
                                "id": 1
                            }
                        },
                        "invalid_password": {
                            "summary": "Invalid Password",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Invalid password."
                            }
                        },
                        "invalid_captcha": {
                            "summary": "Invalid Captcha",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Invalid captcha."
                            }
                        }
                    }
                }
            }
        },
        401: {
            "description": "Unauthorized / Invalid Google Token",
            "content": {
                "application/json": {
                    "example": {
                        "message": "Authentication failed."
                    }
                }
            }
        }
    }
)
@log_api_activity("Authentication", "LoginUser")
async def login_user(
    request: Request,
    body: LoginUserRequest = Body(default={}),
):
    """
        Input Handling:
            Receives request payload via `LoginUserRequest` containing encrypted `email` and `password` (for standard credentials login) or encrypted `auth_token` (for Google OAuth ID token login), and optional `turnstile_token` for CAPTCHA verification.

        Permission Validation:
            Public endpoint. Logs activity via `@log_api_activity("Authentication", "LoginUser")`. If `turnstile_token` is provided, validates it using `verify_turnstile`.

        Database Integration:
            - Executes stored procedure `CALL public.login_user($1)` to fetch user record by email or Google ID.
            - Updates password hash via `CALL public.update_user_password($1)` if password algorithm requires update.
            - Calls stored procedure `CALL public.create_login_token($1)` to store generated session token upon successful login.

        Response:
            - On successful login: Returns `code=0`, `status=True`, `message="Logged In Successfully!"`, encrypted `name`, `email`, `login_token`, `2fa` status, user `type`, and `role`.
            - If 2FA is required or Admin setup is needed: Returns `code=0`, `status=True`, `2fa` status, user `type`, and user `id`.
            - On invalid credentials or CAPTCHA failure: Returns `code=1`, `status=False`, and error message.

        Purpose:
            Authenticates mobile and administrative users using email/password or Google OAuth, manages session tokens, and enforces 2FA verification requirements.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Invalid request payload.'}

    if data.get('turnstile_token') and not await verify_turnstile(data.get('turnstile_token')):
        response.update({
            'code': 1,
            'message': 'Invalid captcha.',
            'status': False
        })
        return response

    if data.get('password'):
        # --- EMAIL / PASSWORD LOGIN FLOW ---
        try:
            data['email'] = decrypt_data(data['email'])
            data['password'] = decrypt_data(data['password'])
        except (ValueError, TypeError, Exception):
            response.update({
                'code': 1,
                'status': False,
                'message': 'Invalid encrypted email or password.'
            })
            return response

        data['email'] = data['email'].lower()
        res = await DatabaseHandler.execute_query("CALL public.login_user($1)", params=[json.dumps(data or {})])
        if res.get('status') and isinstance(res.get('data'), dict) and 'message' not in res['data']:
            if verify_password(data['password'], res['data']['password']):
                pwd_context = get_crypt_context()
                if pwd_context.needs_update(res['data']['password']):
                    new_hash = pwd_context.hash(data['password'])
                    user_id_val = res['data'].get('user_id')
                    await DatabaseHandler.execute_query(
                        "CALL public.update_user_password($1)",
                        params=[json.dumps({'password': new_hash, 'user_id': user_id_val})]
                    )
                if res['data'].get('two_factor_authentication'):
                    response.update({
                                    '2fa': res['data'].get('two_factor_authentication'),
                                    'type': res['data'].get('type'),
                                    'id': res['data'].get('user_id')
                                })
                    return response

                elif not res['data'].get('two_factor_authentication') and res['data'].get('type').lower() == 'admin':
                    response.update({
                                    '2fa': res['data'].get('two_factor_authentication'),
                                    'type': res['data'].get('type'),
                                    'id': res['data'].get('user_id')
                                })
                    return response

                token = generate_random_string()
                exp_days = ProjectConfig.get('login_token_expiration_duration')
                user_id_val = res['data'].get('user_id')
                token_data = {
                    'token': token,
                    'exp_date': (datetime.now(timezone.utc) + timedelta(days=exp_days)).isoformat(),
                    'customer_id': user_id_val,
                    'user_id': user_id_val
                }
                result = await DatabaseHandler.execute_query("CALL public.create_login_token($1)", params=[json.dumps(token_data or {})])
                if result.get('status'):
                    response.update({
                        'message': 'Logged In Successfully!',
                        '2fa': res['data'].get('two_factor_authentication'),
                        'type': res['data'].get('type'),
                        'name': encrypt_data(res['data'].get('name')),
                        'email': encrypt_data(res['data'].get('email')),
                        'login_token': encrypt_data(token),
                        'role': res['data'].get('role'),
                        'id': user_id_val
                    })
                else:
                    response.update({'code': 1, 'status': False})
            else:
                response.update({
                    'code': 1,
                    'message': 'Invalid password.',
                    'status': False
                })
        else:
            msg = res.get('data', {}).get('message', 'Authentication failed.') if isinstance(res.get('data'), dict) else 'Authentication failed.'
            response.update({
                'code': 1,
                'message': msg,
                'status': False
            })

    elif data.get('auth_token'):
        # --- GOOGLE OAUTH LOGIN FLOW ---

        try:
            g_auth_token = decrypt_data(data.get('auth_token'))
        except (ValueError, TypeError, Exception):
            response.update({
                'code': 1,
                'status': False,
                'message': 'Invalid encrypted auth token'
            })
            return response

        g = await verify_google_id_token(g_auth_token)
        error_logger.error(f"Google response: {g}")
        if not g.get("is_valid"):
            return {'message': 'Authentication failed.'}, 401

        if data.get('email'):
            try:
                email_val = decrypt_data(data['email'])
            except Exception:
                response.update({
                                'code': 1,
                                'status': False,
                                'message': 'Invalid encrypted auth token'
                            })
                return response

        if not email_val:
            email_val = g.get('google_email')

        if not email_val:
            response.update({
                'code': 1,
                'message': 'Authentication failed.',
                'status': False
            })
            return response

        data['email'] = email_val.lower()
        data['auth_token'] = g_auth_token
        res = await DatabaseHandler.execute_query("CALL public.login_user($1)", params=[json.dumps(data or {})])
        if res.get('status') and isinstance(res.get('data'), dict) and 'message' not in res['data']:
            token = generate_random_string()
            exp_days = ProjectConfig.get('login_token_expiration_duration')
            user_id_val = res['data'].get('user_id')
            token_data = {
                'token': token,
                'exp_date': (datetime.now(timezone.utc) + timedelta(days=exp_days)).isoformat(),
                'user_id': user_id_val
            }
            result = await DatabaseHandler.execute_query("CALL public.create_login_token($1)", params=[json.dumps(token_data or {})])
            if result.get('status'):
                response.update({
                                'message': 'Logged In Successfully!',
                                '2fa': False,
                                'type': res['data'].get('type'),
                                'name': encrypt_data(res['data'].get('name')),
                                'email': encrypt_data(res['data'].get('email')),
                                'login_token': encrypt_data(token),
                                'role': res['data'].get('role')
                            })
            else:
                response.update({'code': 1, 'status': False})
        else:
            msg = res.get('data', {}).get('message', 'Authentication failed.') if isinstance(res.get('data'), dict) else 'Authentication failed.'
            response.update({
                'code': 1,
                'message': msg,
                'status': False
            })

    else:
        response.update({
            'code': 1,
            'status': False,
            'message': 'Email and password or Google auth token required.'
        })

    return response


@router.post('/admin-send-otp',
             tags=["Admin Login / Signup"],
             summary="Admin Send OTP",
             description="""Dispatches a 6-digit OTP code to the admin user's email for verification.
The request payload must contain a single field named request.

Before sending the request:

1. Create a dictionary containing the following credentials:
   - user_id
   - email
2. Convert the dictionary to a JSON string.
3. Encrypt the JSON string.
4. Send the encrypted value as the request field in the request body.

Example payload:

{
  "request": "<encrypted_string>"
}

The decrypted content should be in the following format:

{
  "user_id": id of logged in user,
  "email": "email of logged in user"
}""",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "OTP Sent Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "OTP Sent.",
                                "token": "random_token_string",
                                "timer": 5
                            }
                        },
                        "error": {
                            "summary": "Send OTP Failed",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Internal Server Error"
                            }
                        }
                    }
                }
            }
        }
    })
@log_api_activity("Authentication", "AdminSendOtp")
async def admin_send_otp(request: Request):
    """
        Input Handling:
            Receives request payload via encrypted `request` field containing `user_id` and/or `email`.

        Permission Validation:
            Logs API activity via `@log_api_activity("Authentication", "AdminSendOtp")`.

        Database Integration:
            Executes stored procedure `CALL public.get_user_email($1)` to retrieve recipient email.

        Response:
            - On success: Returns `code=0`, `status=True`, `message="OTP Sent."`, verification `token`, and OTP expiration `timer`.
            - On failure: Returns `code=1`, `status=False`, and error message (`Internal Server Error`).

        Purpose:
            Generates and dispatches a 6-digit OTP email to administrative users for 2FA login or action verification.
    """
    response = {'code': 0, 'message': None, 'status': True}
    data = request.state.payload

    email_res = await DatabaseHandler.execute_query("CALL public.get_user_email($1)", params=[json.dumps(data or {})])

    if not email_res['status']:
        response.update({
            'code': 1,
            'message': 'Internal Server Error',
            'status': False
        })
        return response

    email = email_res['data'].get('email')

    otp = str(random.randint(100000, 999999))
    token = generate_random_string()
    generated_at = datetime.now(timezone.utc)
    expired_at = generated_at + timedelta(minutes=ProjectConfig.get('2fa_otp_expiration_duration'))
    resend = generated_at + timedelta(seconds=ProjectConfig.get('resend_otp_duration'))

    data = {
        'otp': otp,
        'token': token,
        'generated_at': generated_at.isoformat(),
        'expired_at': expired_at.isoformat(),
        'resend' : resend.isoformat()
    }

    await EmailHandler.send_email(
        recipient_email=email,
        subject="Two-Factor Authentication",
        content={"otp": otp},
        template_name="email_verification_otp.html"
    )

    response.update({
        "message": "OTP Sent.",
        "token": token,
        "timer": ProjectConfig.get('2fa_otp_expiration_duration')
    })

    return response


@router.post('/admin-setup-2fa',
             tags=["Admin Login / Signup"],
             summary="Admin Setup 2FA",
             description="""Sets up 2FA for an admin user.
The request payload must contain a single field named request.

Before sending the request:

1. Create a dictionary containing the following 2fa setup credentials:
   - user_id
   - email
2. Convert the dictionary to a JSON string.
3. Encrypt the JSON string.
4. Send the encrypted value as the request field in the request body.

Example payload:

{
  "request": "<encrypted_string>"
}

The decrypted content should be in the following format:

{
  "user_id": id of logged in user,
  "email": "email of logged in user"
}""",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "2FA Setup Successful",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Scan this QR code in your authenticator app",
                                "qr_code": "base64_encoded_qr_image",
                                "secret_key": "JBSWY3DPEBLW64TMMQ=======",
                                "token": "random_token_string",
                                "timer": 5
                            }
                        },
                        "error": {
                            "summary": "Setup Failed",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Internal Server Error"
                            }
                        }
                    }
                }
            }
        }
    })
@log_api_activity("Authentication", "AdminSetup2fa")
async def admin_setup_2fa(request: Request):
    """
        Input Handling:
            Receives request with encrypted `request` field in body containing `user_id` and `email` of the target user.

        Permission Validation:
            Logs API activity via `@log_api_activity("Authentication", "AdminSetup2fa")`.

        Database Integration:
            - Calls stored procedure `CALL public.get_user_email($1)` to retrieve user email.
            - Calls stored procedure `CALL public.admin_set_secret_key($1)` to store the generated 2FA secret key.
            - Calls stored procedure `CALL public.store_otp_column_values($1)` to record generated OTP and expiry metadata.

        Response:
            - On success: Returns `code=0`, `status=True`, `message="Scan this QR code in your authenticator app"`, `qr_code` (Base64 image), `secret_key`, `token`, and OTP expiration `timer`.
            - On failure: Returns `code=1`, `status=False`, and error message (`Internal Server Error`).

        Purpose:
            Initializes two-factor authentication (2FA) for admin users by generating TOTP secret key, QR code, and sending verification OTP via email.
    """
    response = {'code': 0, 'message': None, 'status': True}
    data = request.state.payload

    secret_key = AuthenticationService.generate_secret_key()
    data['secret_key'] = secret_key
    email_res = await DatabaseHandler.execute_query("CALL public.get_user_email($1)", params=[json.dumps(data or {})])

    if not email_res['status']:
        response.update({
            'code': 1,
            'message': 'Internal Server Error',
            'status': False
        })
        return response

    email = email_res['data'].get('email')

    res = await DatabaseHandler.execute_query("CALL public.admin_set_secret_key($1)", params=[json.dumps(data or {})])
    if 'message' not in res['data'].keys():
        otp = str(random.randint(100000, 999999))
        token = generate_random_string()
        generated_at = datetime.now(timezone.utc)
        expired_at = generated_at + timedelta(minutes=ProjectConfig.get('2fa_otp_expiration_duration'))
        resend = generated_at + timedelta(seconds=ProjectConfig.get('resend_otp_duration'))

        data = {
            'otp': otp,
            'token': token,
            'generated_at': generated_at.isoformat(),
            'expired_at': expired_at.isoformat(),
            'resend' : resend.isoformat()
        }

        res = await DatabaseHandler.execute_query("CALL public.store_otp_column_values($1)", params=[json.dumps(data or {})])

        qr_code_base64 = AuthenticationService.generate_qr_code(secret_key, email)

        await EmailHandler.send_email(
            recipient_email=email,
            subject="Two-Factor Authentication",
            content={"otp": otp},
            template_name="email_verification_otp.html"
        )

        response.update({
            "message": "Scan this QR code in your authenticator app",
            "qr_code": qr_code_base64,
            "secret_key": secret_key,
            "token": token,
            "timer": ProjectConfig.get('2fa_otp_expiration_duration')
        })
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post('/admin-verify-2fa',
             tags=["Admin Login / Signup"],
             summary="Admin Verify 2FA",
             description="""Verifies 2FA TOTP code for admin user.
The request payload must contain a single field named request.

Before sending the request:

1. Create a dictionary containing the following 2fa setup credentials:
   - user_id
   - token
   - activate
   - otp
   - auth_otp
   - time
2. Convert the dictionary to a JSON string.
3. Encrypt the JSON string.
4. Send the encrypted value as the request field in the request body.

Example payload:

{
  "request": "<encrypted_string>"
}

The decrypted content should be in the following format:

{
  "user_id": "id of logged in user",
  "token": "random_token_string",
  "activate": "boolean value indicating whether to activate 2FA",
  "otp": "6-digit OTP code from email",
  "auth_otp": "2FA OTP code",
  "time": "timestamp of OTP generation"
}""",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "2FA Verified Successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Log in successfully!",
                                         "name": "encrypted_name",
                                         "email": "encrypted_email",
                                         "login_token": "encrypted_token"
                                     }
                                 },
                                 "invalid_otp": {
                                     "summary": "Invalid OTP",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Invalid 2FA OTP"
                                     }
                                 },
                                 "error": {
                                     "summary": "Verification Failed",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Internal Server Error"
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("Authentication", "AdminVerify2fa")
async def admin_verify_2fa(request: Request):
    """
        Input Handling:
            Receives request with encrypted `request` payload containing `user_id`, `token`, `activate` (boolean), `otp` (email OTP), `auth_otp` (2FA TOTP code), and `time` (OTP generation timestamp).

        Permission Validation:
            Logs API activity via `@log_api_activity("Authentication", "AdminVerify2fa")`.

        Database Integration:
            - Calls stored procedure `CALL public.admin_get_secret_key($1)` to retrieve user's TOTP secret key.
            - Calls stored procedure `CALL public.verify_otp_delete_expired($1)` to validate email OTP and clean up expired entries if `activate` is True.
            - Calls stored procedure `CALL public.admin_activation_2fa($1)` to activate 2FA status for the user when `activate` is True.
            - Calls stored procedure `CALL public.create_login_token($1)` to issue a new session token upon successful 2FA verification.

        Response:
            - On successful verification: Returns `code=0`, `status=True`, `message="Log in successfully!"`, and encrypted `name`, `email`, and `login_token`.
            - On invalid 2FA OTP: Returns `code=1`, `status=False`, and `message="Invalid 2FA OTP"`.
            - On verification or activation failure: Returns `code=1`, `status=False`, and error message.

        Purpose:
            Verifies 2FA TOTP and email OTP for admin users during login/activation and issues an encrypted authentication login token.
    """
    response = {'code': 0, 'message': None, 'status': True}
    data = request.state.payload
    otp = data.get('auth_otp')
    res = await DatabaseHandler.execute_query("CALL public.admin_get_secret_key($1)", params=[json.dumps(data or {})])
    if 'message' not in res['data'].keys():
        secret_key = res['data']['secret_key']
        if AuthenticationService.verify_otp(secret_key, otp):
            if data['activate']:
                time_str = data['time']
                if time_str.endswith('Z'):
                    time_str = time_str[:-1] + '+00:00'
                data['exp_time'] = (datetime.fromisoformat(time_str) - timedelta(days=1)).isoformat()
                res_otp = await DatabaseHandler.execute_query("CALL public.verify_otp_delete_expired($1)", params=[json.dumps(data or {})])
                if not res_otp['data']['success']:
                    response.update({
                        'code': 1,
                        'message': res_otp['data']['message'],
                        'status': False
                    })
                    return response

                status = await DatabaseHandler.execute_query("CALL public.admin_activation_2fa($1)", params=[json.dumps(data or {})])
                if not status['status']:
                    response.update({
                        'code': 1,
                        'status': False
                    })
                    return response
            token = generate_random_string()
            data_token = {'token': token, 'exp_date': (datetime.now(timezone.utc) + timedelta(days=ProjectConfig.get('login_token_expiration_duration'))).isoformat(), 'user_id': data['user_id']}
            result = await DatabaseHandler.execute_query("CALL public.create_login_token($1)", params=[json.dumps(data_token or {})])
            if result.get('data'):
                if not 'message' in result['data'].keys():
                    response.update({
                        'message': 'Log in successfully!',
                        'name': encrypt_data(result['data']['name'] if result['data'] else None),
                        'email': encrypt_data(result['data']['email'] if result['data'] else None),
                        'login_token': encrypt_data(token)
                    })
                else:
                    response.update({
                        'code': 1,
                        'message': result['data']['message'],
                        'status': False
                    })
                return response
        else:
            response.update({'code': 1, 'message': 'Invalid 2FA OTP', 'status': False})
            return response
    else:
        response.update({'code': 1, 'message': res['data']['message'], 'status': False})
        return response

    return response



@router.post('/admin-deactivate-2fa',
             tags=["Users"],
             summary="Admin Deactivate 2FA",
             description="Disables two-factor authentication for a user.",
             responses={
                    200: {
                        "description": "Successful Response",
                        "content": {
                            "application/json": {
                                "examples": {
                                    "success": {
                                        "summary": "2FA deactivated successfully",
                                        "value": {
                                            "code": 0,
                                            "status": True,
                                            "message": "Operation successful"
                                        }
                                    }
                                }
                            }
                        }
                    }
                })
@admin_login_required
@log_api_activity("Users", "Deactivate2fa")
async def admin_deactivate_2fa(request: Request,dictionary: dict = Depends(get_auth_dictionary)):
    """
        Input Handling:
            Receives user ID for which 2FA should be deactivated.

        Permission Validation:
            Validates request using auth token and ensures permission to update
            users.

        Database Integration:
            Calls `admin_deactivate_2fa` to disable two-factor authentication
            and clear login tokens.

        Response:
            Returns operation success message.

        Purpose:
            Allows authorized users to disable 2FA for admin users.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload

    if not isinstance(dictionary, dict) or not isinstance(dictionary.get('data'), dict) or not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.admin_deactivate_2fa($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('status') is False or res_data.get('code') == 1:
                response.update({
                    'code': res_data.get('code', 1),
                    'status': False,
                    'message': res_data.get('message', 'Deactivation failed.')
                })
            else:
                response['message'] = res_data.get('message', 'Operation successful')
        else:
            response['message'] = 'Operation successful'
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Internal Server Error')
        })

    return response


@router.post('/reset-login-otp', tags=["Customers"],
    summary="Reset Login OTP",
    description="Resets the OTP for customer login using their phone number.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Login OTP reset successfully",
                            "value": {
                                "code": 0,
                                "status": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("OTP", "loginreset")
async def reset_login_otp(
    request: Request
):
    """
    Reset Login OTP using phone number.
    """
    response = {'code': 0, 'status': True}
    request_body = request.state.payload

    res = await DatabaseHandler.execute_query(
        "CALL public.reset_login_otp($1)",
        params=[json.dumps(request_body or {})]
    )

    if not res.get('status'):
        response.update({
            'code': 1,
            'status': False
        })

    return response


@router.post(
    '/create-user',
    tags=["Users"],
    summary="Create User",
    description="Endpoint for creating a new mobile user in the system with associated details like role, fuel station, address, and status flags.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User created successfully."
                            }
                        },
                        "user_already_exists": {
                            "summary": "User Already Exists",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "User already exist with same email"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "Create")
@admin_login_required
async def create_user(
    request: Request,
    body: CreateMobileUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateMobileUserRequest` body containing user profile details (name, email, mobile_number, industry_id, user_role_id, etc.).

        Database Integration:
            Executes stored procedure `public.create_user($1)` with JSON parameters to insert user record into `mobile_users` table.

        Response Handling:
            - If creation succeeds, returns `{ 'code': 0, 'status': True, 'message': 'User created successfully.' }`.
            - If email already exists or creation fails, returns failure status with error message.

        Purpose:
            Registers new mobile users and initializes user role and station permissions.
    """
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    if not dictionary['data'].get('admin_manage_users'):
        return {
                'code': 0,
                'message': 'Access Denied.',
                'status': True
                    }

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in create_user: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.create_user($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    keys = list(await cache.keys("industry_mobile_users_*") or [])
                    vendor_keys = await cache.keys("industry_vendor_*")
                    all_keys = list(set((keys or []) + (vendor_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'message': res_data.get('message', 'User creation failed.'),
                    'status': False
                })
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
    return response


@router.post(
    '/update-user',
    tags=["Users"],
    summary="Update User",
    description="Endpoint for updating existing mobile user details such as name, mobile number, address, user role, and active status.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User updated successfully."
                            }
                        },
                        "update_failed": {
                            "summary": "Update Failed",
                            "value": {
                                "code": 1,
                                "status": False
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "Update")
@admin_login_required
async def update_user(
    request: Request,
    body: UpdateMobileUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `UpdateMobileUserRequest` body containing target user `id` and updated profile attributes.

        Database Integration:
            Executes stored procedure `public.update_user($1)` to modify existing user columns in PostgreSQL.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'User updated successfully.' }` on success, or `{ 'code': 1, 'status': False }` on failure.

        Purpose:
            Updates user profile information and access configurations.
    """
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    if not dictionary['data'].get('admin_manage_users'):
            return {
                    'code': 0,
                    'message': 'Access Denied.',
                    'status': True
                    }

    doc = data.get('document') or getattr(body, 'document', None)
    rep_logo = data.get('reporting_logo') or getattr(body, 'reporting_logo', None)
    watermark_logo = data.get('reporting_watermark_logo') or getattr(body, 'reporting_watermark_logo', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in update_user: %s"),
        (rep_logo, 'reporting_logo_id', 'reporting_logo.png', "save_attachment failed for reporting_logo in update_user: %s"),
        (watermark_logo, 'reporting_watermark_logo_id', 'station_reporting_watermark.png', "save_attachment failed for reporting watermark logo in update_user: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.update_user($1)", params=[json.dumps(data or {})])
    if res['status']:
        response['message'] = 'User updated successfully.'
        try:
            keys = await cache.keys("industry_mobile_users_*")
            vendor_keys = await cache.keys("industry_vendor_*")
            all_keys = list(set((keys or []) + (vendor_keys or [])))
            if all_keys:
                await cache.delete(*all_keys)
        except Exception:
            pass
    else:
        response.update({
            'code': 1,
            'status': False
        })
    return response


@router.get(
    '/delete-user/{rec_id}',
    tags=["Users"],
    summary="Delete User",
    description="Endpoint to remove a mobile user record from the system by user ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Record has been deleted successfully!"
                            }
                        },
                        "foreign_key_constraint": {
                            "summary": "Foreign Key Restriction",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Cannot delete records because they are referenced in another table."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "Delete")
@admin_login_required
async def create_delete(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives URL path parameter `rec_id` specifying the mobile user ID to be deleted.

        Database Integration:
            Executes stored procedure `public.delete_user($1)` passing `{ 'rec_id': rec_id }`.

        Response Handling:
            - On success: Returns `{ 'code': 0, 'status': True, 'message': 'Record has been deleted successfully!' }`.
            - On foreign key violation: Returns `{ 'code': 1, 'status': False, 'message': 'Cannot delete records because they are referenced in another table.' }`.

        Purpose:
            Deletes an existing mobile user record from the database.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
        return {
                'code': 0,
                'message': 'Access Denied.',
                'status': True
                    }

    res = await DatabaseHandler.execute_query("CALL public.delete_user($1)", params=[json.dumps({'rec_id': rec_id})])

    if not res['data']['success']:
        response.update({
            'code': 1,
            'message': res['data']['msg'],
            'status': False
        })
    else:
        response['message'] = "Record has been deleted successfully!"
        try:
            keys = await cache.keys("industry_mobile_users_*")
            vendor_keys = await cache.keys("industry_vendor_*")
            all_keys = list(set((keys or []) + (vendor_keys or [])))
            if all_keys:
                await cache.delete(*all_keys)
        except Exception:
            pass

    return response


@router.post(
    '/get-user-list',
    tags=["Users"],
    summary="Get User List",
    description="Endpoint for fetching a paginated list of user records statically filtered by the 'Admin' user type.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User List Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "John Doe",
                                        "email": "john.doe@example.com",
                                        "mobile_number": "+1234567890",
                                        "type_id": 1,
                                        "type_name": "Admin",
                                        "industry_id": 1,
                                        "industry_name": "Central Station",
                                        "user_role_id": 2,
                                        "user_role_name": "Manager",
                                        "street": "123 Main St",
                                        "city": "Sample City",
                                        "state_id": 5,
                                        "country_id": 1,
                                        "is_active": True,
                                        "is_dealer": False,
                                        "is_fuel_customer": True,
                                        "is_fuel_vendor": False,
                                        "is_super_user": False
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
@log_api_activity("Users", "GetUserList")
@admin_login_required
async def get_user_list(
    request: Request,
    body: GetUserListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetUserListRequest` body containing optional `id`, `search_word`, `page`, and `limit`.

        Database Integration:
            Invokes stored procedure `public.get_user_list($1)` which statically filters user records by `user_type` where `name = 'Admin'`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page_size': ..., 'data': [...] }`.

        Purpose:
            Retrieves list of Admin user accounts for system management and review.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}

    if not dictionary['data'].get('admin_manage_users'):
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
        not (body.search_word or getattr(body, 'column', None) or body.active is not None or getattr(body, 'is_2fa', None) is not None)
    )

    fs_id = dictionary['data'].get('industry_id') if isinstance(dictionary.get('data'), dict) else None

    if fs_id:
        cache_key = f"industry_mobile_users_list_fs_{fs_id}_default" if use_cache else None
    else:
        cache_key = "industry_mobile_users_list_default_all_records" if use_cache else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_user_list($1)", params=[json.dumps(request_body or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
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
    '/send-forgot-password-link',
    tags=["Users"],
    summary="Send Forgot Password Link",
    description="Sends a password reset link containing a unique generated token to the user's registered email address.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Reset password link sent",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Reset password link sent",
                                "token": "unique_reset_token"
                            }
                        },
                        "invalid_email": {
                            "summary": "Invalid Email",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Invalid Email."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Authentication", "Clientforgotpwd")
async def send_forgot_password_link(
    request: Request,
    background_tasks: BackgroundTasks,
    body: SendForgotPasswordLinkRequest = Body(default={}),
):
    """
        Input Handling:
            Receives request payload via `SendForgotPasswordLinkRequest` body containing `email` and optional `url`.

        Data Processing:
            - Validates email format.
            - Generates secure random reset token and appends to redirect URL.

        Database Integration:
            Invokes stored procedure `public.set_forgot_pwd_token($1)` with JSON payload to store token for user.

        Email Notification:
            Enqueues background email dispatch via `EmailHandler.send_email` using template `forgot_password.html`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Reset password link sent', 'token': token }` on success, or failure error message.

        Purpose:
            Initiates password reset workflow for user authentication.
    """
    response = {"code": 0, "status": True}
    data = request.state.payload
    if data.get('turnstile_token') and not await verify_turnstile(data.get('turnstile_token')):

        response.update({
            'code': 1,
            'message': 'Invalid captcha.',
            'status': False
        })
        return response

    try:
        data['email'] = decrypt_data(data.get('email'))
    except:
        response.update({
                    'code': 1,
                    'status': False
                })
        return response

    email = data.get('email', '').strip().lower()
    if not is_valid_email(email):
        return {
            'code': 1,
            'status': False,
            'message': 'Invalid Email.'
        }

    token = generate_random_string()
    data['email'] = email
    data['token'] = token
    base_url = data.get('url', '')
    url = f"{base_url}&token={token}" if base_url else token

    res = await DatabaseHandler.execute_query("CALL public.set_forgot_pwd_token($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res['data'] if isinstance(res['data'], dict) else {}
        if res_data.get('status') is not False and "message" not in res_data:
            first_name = res_data.get('first_name', '')
            background_tasks.add_task(
                EmailHandler.send_email,
                recipient_email=email,
                subject="Password Reset Request for Your Account",
                content={"url": url, "name": first_name},
                template_name="forgot_password.html"
            )
            response['message'] = "Reset password link sent"
            response['token'] = token
        else:
            response.update({
                'code': 1,
                'status': False,
                'message': res_data.get('message', 'Invalid Email.')
            })
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Invalid Email.')
        })
    return response


@router.post(
    '/reset-password',
    tags=["Users"],
    summary="Reset Password",
    description="Allows users to securely reset their account password using the reset token and updated credentials.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Password Reset Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Password Updated Successfully."
                            }
                        },
                        "password_mismatch": {
                            "summary": "Password Mismatch",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "The password did not match."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Authentication", "ClientResetpwd")
async def reset_password(
    request: Request,
    body: ResetPasswordRequest = Body(default={}),
):
    """
        Input Handling:
            Receives request payload via `ResetPasswordRequest` body containing `token`, `password`, and `confirm_password`.

        Validation:
            Ensures `password` matches `confirm_password`.

        Database Integration:
            Invokes stored procedure `public.reset_password($1)` to update password for user matching reset token.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'message': 'Password Updated Successfully.' }` on success, or failure error message.

        Purpose:
            Completes password reset workflow for user authentication.
    """
    response = {"code": 0, "status": True}
    data = request.state.payload

    if not await verify_turnstile(data.get('turnstile_token')):
        response.update({
            'code': 1,
            'message': 'Invalid captcha.',
            'status': False
        })
        return response

    try:
        data['password'] = decrypt_data(data.get('password'))
        data['confirm_password'] = decrypt_data(data.get('confirm_password'))
    except:
        response.update({
                    'code': 1,
                    'status': False
                })
        return response


    if data.get('password') != data.get('confirm_password'):
        return {
            'code': 1,
            'status': False,
            'message': 'The password did not match.'
        }

    res = await DatabaseHandler.execute_query("CALL public.reset_password($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res['data'] if isinstance(res['data'], dict) else {}
        if res_data.get('status') is False or (res_data.get('code') and res_data.get('code') != 0):
            response.update({
                'code': 1,
                'status': False,
                'message': res_data.get('message', 'Operation failed.')
            })
        else:
            response['message'] = res_data.get('message', 'Password Updated Successfully.')
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response


@router.get(
    '/get-access-rights',
    tags=["Users"],
    summary="Get Access Rights",
    description="Unified access rights API for frontend UI (Client or Admin side) based on auth-token.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "admin_example": {
                            "summary": "Admin Rights Example",
                            "value": {
                                "code": 0,
                                "status": True,
                                "role": "Super Admin",
                                "admin_manage_users": True,
                                "admin_manage_roles": True,
                                "admin_manage_master_data": True,
                                "admin_manage_subscription": True,
                                "admin_manage_settings": True

                            }
                        },
                        "client_example": {
                            "summary": "Client Rights Example",
                            "value": {
                                "code": 0,
                                "status": True,
                                "role": "Station Manager",
                                "client_manage_users": True,
                                "client_manage_roles": True,
                                "client_manage_products": True,
                                "client_manage_operation": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("MobileUsers", "GetAccessRights")
async def get_access_rights(
    request: Request
):
    """
        Input Handling:
            Extracts `auth-token` from request headers and decrypts it.

        Database Integration:
            Invokes `CALL public.get_access_rights($1)` with decrypted login_token to fetch role permission flags.

        Response:
            Returns code=0, status=True, and permission flags (Admin or Client based on user type).
    """
    response = {'code': 0, 'status': True}

    raw_token = request.headers.get('auth-token')
    if not raw_token:
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}, 401

    try:
        decrypted_token = decrypt_data(raw_token)
    except Exception:
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}, 401

    payload = {
        'login_token': decrypted_token,
        'time': datetime.now(timezone.utc).isoformat()
    }

    res = await DatabaseHandler.execute_query(
        "CALL public.get_access_rights($1)",
        params=[json.dumps(payload)]
    )

    if res['status']:
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('status') is False or res_data.get('code') == 1 or 'message' in res_data:
                return {
                    'code': res_data.get('code', 1),
                    'status': False,
                    'message': res_data.get('message', 'Access Denied.')
                }, 401
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.get('/get-access-industry-list', tags=["Users"],
    summary="Get fuel station List",
    description="Retrieve the list of companies along with the currently selected company for the user.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Company List Retrieved Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Company List Retrieved",
                                "selected_company": 100001,
                                "data": [
                                    {
                                        "id": 100001,
                                        "company_name": "Example Company",
                                        "logo_url": "https://example.com/logo.png"
                                    }
                                ]
                            }
                        },
                        "failure": {
                            "summary": "Internal Server Error",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "Internal Server Error"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users","Industrydropdown")
@login_required
async def get_access_industry_list(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'message': None, 'status': True}

    payload = dict(dictionary['data'] or {})
    payload['image_url'] = filestore_url

    res = await DatabaseHandler.execute_query(
        "CALL public.get_access_industry_list($1)",
        params=[json.dumps(payload)]
    )
    if res.get('status'):
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': 'Internal Server Error'
        })

    return response


@router.post('/change-industry', tags=["Users"],
             summary="Change Industry",
             description="Switches the currently active company for the logged-in customer.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Company Selected Successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Company has been switched successfully."
                                     }
                                 },
                                 "failure": {
                                     "summary": "Selection Failed",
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
@log_api_activity("Users","Changeindustry")
@login_required
async def select_company(
    body: ChangeIndustryRequest,
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'message': None, 'status': True}
    if "message" not in dictionary['data'].keys():
        request_body = request.state.payload
        request_body['user_id'] = dictionary['data']['user_id']
        res = await DatabaseHandler.execute_query("CALL public.change_industry($1)", params=[json.dumps(request_body)])
        if res.get('status') and res.get('data'):
            res_data = res.get('data')
            if isinstance(res_data, dict):
                if res_data.get('code') == 0 or res_data.get('status') is True:
                    response.update({
                        'code': 0,
                        'status': True,
                        'message': res_data.get('message', 'Industry has been switched successfully.')
                    })
                else:
                    response.update({
                        'code': res_data.get('code', 1),
                        'status': False,
                        'message': res_data.get('message', 'Failed to switch fuel station.')
                    })
            else:
                response.update({
                    'code': 1,
                    'status': False,
                    'message': 'Internal Server Error'
                })
        else:
            response.update({
                'code': 1,
                'status': False,
                'message': res.get('message', 'Internal Server Error')
            })
    else:
        if isinstance(dictionary.get('data'), dict):
            response.update(dictionary['data'])
    return response


@router.post(
    '/create-customer',
    tags=["Customers"],
    summary="Create Customer",
    description="Endpoint for creating a new customer (Client type) in the system with associated details like name, email, mobile number, fuel station, address, and status flag.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User created successfully."
                            }
                        },
                        "customer_already_exists": {
                            "summary": "Customer Already Exists",
                            "value": {
                                "code": 1,
                                "status": False,
                                "message": "User already exist with same email"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Customers", "Create")
@admin_login_required
async def create_customer(
    request: Request,
    body: CreateCustomerRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateCustomerRequest` body containing customer profile details (name, email, mobile_number, industry_id, street, state_id, city, is_active).

        Database Integration:
            Executes stored procedure `public.create_customer($1)` with JSON parameters to insert customer record into `mobile_users` table.

        Response Handling:
            - If creation succeeds, returns `{ 'code': 0, 'status': True, 'message': 'User created successfully.' }`.
            - If email already exists or creation fails, returns failure status with error message.

        Purpose:
            Registers new customer accounts (Client user type) in the system and initializes station association.
    """
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    if not dictionary['data'].get('admin_manage_users'):
        return {
                'code': 0,
                'message': 'Access Denied.',
                'status': True
                    }

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in create_customer: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.create_customer($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    keys = list(await cache.keys("industry_mobile_users_*") or [])
                    vendor_keys = await cache.keys("industry_vendor_*")
                    keys.append("industry_dealer_list_default_all_records")
                    keys = list(set((keys or []) + (vendor_keys or [])))
                    if keys:
                        await cache.delete(*keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'message': res_data.get('message', 'Customer creation failed.'),
                    'status': False
                })
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
    return response

@router.post(
    '/get-customer-list',
    tags=["Customers"],
    summary="Get Customer List",
    description="Endpoint for fetching a paginated list of customer records statically filtered by the 'Client' user type and dealer status.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer List Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 10,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Jane Customer",
                                        "email": "jane.customer@example.com",
                                        "mobile_number": "+1234567890",
                                        "type_id": 2,
                                        "type_name": "Client",
                                        "industry_id": 1,
                                        "industry_name": "Central Station",
                                        "user_role_id": 3,
                                        "user_role_name": "Owner",
                                        "street": "123 Customer St",
                                        "city": "Sample City",
                                        "state_id": 5,
                                        "country_id": 1,
                                        "is_active": True,
                                        "two_factor_authentication": False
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
@log_api_activity("Customers", "GetcustomerList")
@admin_login_required
async def get_customer_list(
    request: Request,
    body: GetCustomerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetCustomerListRequest` body containing optional `id`, `search_word`, `column`, `page`, and `limit`.

        Database Integration:
            Invokes stored procedure `public.get_customer_list($1)` which statically filters customer records by `user_type` where `name = 'Client'` and `is_dealer = TRUE`.

        Response Handling:
            Returns `{ 'code': 0, 'status': True, 'total_records': ..., 'total_pages': ..., 'page_size': ..., 'data': [...] }`.

        Purpose:
            Retrieves list of Customer (Client) accounts for system management and review.
    """
    response = {'code': 0, 'status': True}
    data = request.state.payload or {}

    if not dictionary['data'].get('admin_manage_users'):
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

    # Admin customer list is admin-level only. It must never follow the fuel
    # station selected in the header dropdown (/change-industry stores that
    # selection on the admin's own user row), so drop any station id entirely.
    request_body.pop('industry_id', None)

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or getattr(body, 'column', None) or getattr(body, 'active', None) is not None)
    )

    cache_key = "industry_mobile_users_list_admin_default" if use_cache else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_customer_list($1)", params=[json.dumps(request_body or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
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
    '/get-industry-users-dropdown',
    tags=["Users"],
    summary="Get Industry Client Users Dropdown",
    description="Retrieves a list of Client-type mobile users associated with the active fuel station for dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Users Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 5,
                                        "name": "John Doe",
                                        "role_name": "Shift Manager"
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
@log_api_activity("Users", "GetIndustryUsersDropdown")
@login_required
async def get_industry_users_dropdown(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Retrieves `industry_id` from the authenticated user's dictionary context.

        Authentication & Authorization:
            Requires active session login (`@login_required`).

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_users_dropdown($1)` passing `industry_id`.
            Filters users from `mobile_users_industry_rel` belonging to the station where user_type is 'Client' (excluding Admin type users).

        Response:
            Returns `{ 'code': 0, 'status': True, 'data': [ { 'id': ..., 'name': ..., 'role_name': ... } ] }`.

        Purpose:
            Provides a clean user dropdown list for Client-side forms and assignment modules.
    """
    response = {'code': 0, 'status': True}

    industry_id = dictionary['data'].get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Fuel station not found.'}

    cache_key = f"industry_mobile_users_dropdown_fs_{industry_id}"
    try:
        cached = await cache.get(cache_key)
        if cached:
            response.update(json.loads(cached))
            return response
    except Exception:
        pass

    payload = {'industry_id': industry_id, 'image_url': filestore_url}
    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_users_dropdown($1)",
        params=[json.dumps(payload)]
    )

    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        elif isinstance(res_data, list):
            response['data'] = res_data

        if response.get('code') == 0:
            try:
                await cache.set(cache_key, json.dumps({'code': 0, 'status': True, 'data': response.get('data', [])}), ex=CACHE_DEFAULT_TIMEOUT)
            except Exception:
                pass
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response

@router.post(
    '/create-industry-user',
    tags=["Users"],
    summary="Admin Create Client Mobile User",
    description="Endpoint for creating a new client mobile user with session fuel station association and entry insertion in mobile_users_industry_rel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User created successfully."
                            }
                        },
                        "access_denied": {
                            "summary": "Access Denied",
                            "value": {
                                "code": 0,
                                "message": "Access Denied.",
                                "status": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "AdminCreateClientUser")
@admin_login_required
async def create_industry_user(
    request: Request,
    body: CreateMobileUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateMobileUserRequest` body containing mobile user profile details.
            Injects `industry_id` from the authenticated user's session dictionary context.

        Permission Check:
            Verifies `client_manage_users` or `is_super_user` permission in dictionary.

        Database Integration:
            Invokes `CALL public.create_user($1)` with JSON parameters to insert user into `mobile_users`.
            Automatically creates/upserts relation entry in `mobile_users_industry_rel`.

        Response:
            Returns code=0, status=True, message on success, or error details on failure.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    data = dict(request.state.payload or {})
    industry_id = data.get('industry_id')
    data['user_type'] = 'Client'

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in create_vendor: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.create_client_user($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    if industry_id:
                        keys = await cache.keys(f"*mobile_users_*fs_{industry_id}*")
                        if not keys:
                            keys = await cache.keys(f"industry_mobile_users_*_fs_{industry_id}_*")
                        if keys:
                            await cache.delete(*keys)
                    else:
                        keys = await cache.keys("industry_mobile_users_*")
                        if keys:
                            await cache.delete(*keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'message': res_data.get('message', 'User creation failed.'),
                    'status': False
                })
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Internal Server Error')
        })
    return response


@router.post(
    '/update-industry-user',
    tags=["Users"],
    summary="Admin Update Client Mobile User",
    description="Endpoint for admin updating an existing client mobile user details and maintaining fuel station relation.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "AdminUpdateClientUser")
@admin_login_required
async def update_industry_user(
    request: Request,
    body: UpdateMobileUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    industry_id = data.get('industry_id')

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in update_industry_user: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.update_user($1)", params=[json.dumps(data or {})])
    if res['status']:
        response['message'] = 'User updated successfully.'
        try:
            if industry_id:
                keys = await cache.keys(f"*mobile_users_*fs_{industry_id}*")
                if not keys:
                    keys = await cache.keys(f"industry_mobile_users_*_fs_{industry_id}_*")
                if keys:
                    await cache.delete(*keys)
            else:
                keys = await cache.keys("industry_mobile_users_*")
                if keys:
                    await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({
            'code': 1,
            'status': False
        })
    return response


@router.post(
    '/delete-industry-user',
    tags=["Users"],
    summary="Admin Delete Industry User Relation",
    description="Endpoint for removing a mobile user's relation with a fuel station without deleting the user account.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Relation Removed Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Fuel station user relation removed successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "AdminDeleteIndustryUser")
@admin_login_required
async def delete_industry_user(
    request: Request,
    body: DeleteIndustryUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    data = dict(request.state.payload or {})
    industry_id = data.get('industry_id')

    res = await DatabaseHandler.execute_query("CALL public.delete_industry_user($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['message'] = 'Fuel station user relation removed successfully.'
        try:
            if industry_id:
                keys = await cache.keys(f"*mobile_users_*fs_{industry_id}*")
                if not keys:
                    keys = await cache.keys(f"industry_mobile_users_*_fs_{industry_id}_*")
                if keys:
                    await cache.delete(*keys)
            else:
                keys = await cache.keys("industry_mobile_users_*")
                if keys:
                    await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Internal Server Error')
        })
    return response



# ==============================================================================
# CLIENT-SIDE MOBILE USER API ENDPOINTS
# ==============================================================================

@router.post(
    '/create-client-user',
    tags=["Users"],
    summary="Create Client Mobile User",
    description="Endpoint for creating a new client mobile user with session fuel station association and entry insertion in mobile_users_industry_rel.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User created successfully."
                            }
                        },
                        "access_denied": {
                            "summary": "Access Denied",
                            "value": {
                                "code": 0,
                                "message": "Access Denied.",
                                "status": True
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "CreateClientUser")
@login_required
async def create_client_user(
    request: Request,
    body: CreateMobileUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateMobileUserRequest` body containing mobile user profile details.
            Injects `industry_id` from the authenticated user's session dictionary context.

        Permission Check:
            Verifies `client_manage_users` or `is_super_user` permission in dictionary.

        Database Integration:
            Invokes `CALL public.create_user($1)` with JSON parameters to insert user into `mobile_users`.
            Automatically creates/upserts relation entry in `mobile_users_industry_rel`.

        Response:
            Returns code=0, status=True, message on success, or error details on failure.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('client_manage_users')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    industry_id = dictionary['data'].get('industry_id')
    data = dict(request.state.payload or {})
    if industry_id:
        data['industry_id'] = industry_id
    data['user_type'] = 'Client'

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in create_client_user: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.create_client_user($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    if industry_id:
                        keys = await cache.keys(f"*mobile_users_*fs_{industry_id}*")
                        if not keys:
                            keys = await cache.keys(f"industry_mobile_users_*_fs_{industry_id}_*")
                        if keys:
                            await cache.delete(*keys)
                    else:
                        keys = await cache.keys("industry_mobile_users_*")
                        if keys:
                            await cache.delete(*keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'message': res_data.get('message', 'User creation failed.'),
                    'status': False
                })
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Internal Server Error')
        })
    return response


@router.post(
    '/get-client-user-list',
    tags=["Users"],
    summary="Get Client Mobile User List",
    description="Endpoint for fetching a paginated list of client mobile user records filtered by active fuel station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User List Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": []
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "GetClientUserList")
@login_required
async def get_client_user_list(
    request: Request,
    body: GetUserListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `GetUserListRequest` body containing optional `id`, `search_word`, `page`, and `limit`.
            Injects `industry_id` from session context.

        Permission Check:
            Verifies `client_manage_users` or `is_super_user` permission in dictionary.

        Database Integration:
            Invokes `CALL public.get_client_user_list($1)` to fetch client user records.

        Response:
            Returns paginated user list response.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_users')
        or dictionary['data'].get('client_view_users')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    page = body.page or 1
    limit = body.limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body = dict(request.state.payload or {})
    request_body['image_url'] = filestore_url
    fs_id = dictionary['data'].get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id
    if getattr(body, 'active', None) is not None:
        request_body['active'] = body.active

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.search_word or getattr(body, 'column', None) or getattr(body, 'active', None) is not None)
    )

    cache_key = f"industry_mobile_users_list_fs_{fs_id}_default" if (use_cache and fs_id) else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_client_user_list($1)", params=[json.dumps(request_body or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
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
    '/get-client-user-form/{rec_id}',
    tags=["Users"],
    summary="Get Client Mobile User Form",
    description="Endpoint for retrieving full details of a specific client mobile user record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {"id": 1, "name": "John Doe"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "GetClientUserForm")
@login_required
async def get_client_user_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives path parameter `rec_id` specifying user ID.

        Permission Check:
            Verifies `client_manage_users` or `is_super_user` permission in dictionary.

        Database Integration:
            Invokes `CALL public.get_client_user_form($1)`.

        Response:
            Returns user form details.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_users')
        or dictionary['data'].get('client_view_users')):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.get_client_user_form($1)", params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})])
    if res.get('status') and res.get('data'):
        if isinstance(res['data'], dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Internal Server Error')
        })
    return response


@router.post(
    '/update-client-user',
    tags=["Users"],
    summary="Update Client Mobile User",
    description="Endpoint for updating existing client mobile user details and maintaining fuel station relation.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "User updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "UpdateClientUser")
@login_required
async def update_client_user(
    request: Request,
    body: UpdateMobileUserRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `UpdateMobileUserRequest` body.
            Injects `industry_id` from session context.

        Permission Check:
            Verifies `client_manage_users` or `is_super_user` permission in dictionary.

        Database Integration:
            Invokes `CALL public.update_user($1)` to modify user columns and update station relation.

        Response:
            Returns code=0, status=True on success.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_users')
       ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }
    industry_id = dictionary['data'].get('industry_id')
    data = dict(request.state.payload or {})
    if industry_id:
        data['industry_id'] = industry_id

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in update_client_user: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.update_user($1)", params=[json.dumps(data or {})])
    if res['status']:
        response['message'] = 'User updated successfully.'
        try:
            if industry_id:
                keys = await cache.keys(f"*mobile_users_*fs_{industry_id}*")
                if not keys:
                    keys = await cache.keys(f"industry_mobile_users_*_fs_{industry_id}_*")
                if keys:
                    await cache.delete(*keys)
            else:
                keys = await cache.keys("industry_mobile_users_*")
                if keys:
                    await cache.delete(*keys)
        except Exception:
            pass
    else:
        response.update({
            'code': 1,
            'status': False
        })
    return response


@router.get(
    '/delete-client-user/{rec_id}',
    tags=["Users"],
    summary="Delete Client Mobile User",
    description="Endpoint for removing a client mobile user record and its station relation from the system.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "User Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Record has been deleted successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "DeleteClientUser")
@login_required
async def delete_client_user(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives path parameter `rec_id` specifying target user ID.

        Permission Check:
            Verifies `client_manage_users` or `is_super_user` permission in dictionary.

        Database Integration:
            Invokes `CALL public.delete_user($1)` to remove user record and relations.

        Response:
            Returns success message or foreign key failure error.
    """
    response = {'code': 0, 'status': True}

    if not (dictionary['data'].get('is_super_user')
        or dictionary['data'].get('client_manage_users')
    ):
        return {
            'code': 1,
            'message': 'Access Denied.',
            'status': False
        }

    res = await DatabaseHandler.execute_query("CALL public.delete_user($1)", params=[json.dumps({'rec_id': rec_id})])

    if not res['data'].get('success'):
        response.update({
            'code': 1,
            'message': res['data'].get('msg', 'Operation failed.'),
            'status': False
        })
    else:
        response['message'] = "Record has been deleted successfully!"
        fs_id = dictionary['data'].get('industry_id')
        try:
            if fs_id:
                keys = await cache.keys(f"*mobile_users_*fs_{fs_id}*")
                if not keys:
                    keys = await cache.keys(f"industry_mobile_users_*_fs_{fs_id}_*")
                if keys:
                    await cache.delete(*keys)
            else:
                keys = await cache.keys("industry_mobile_users_*")
                if keys:
                    await cache.delete(*keys)
        except Exception:
            pass

    return response


# ==============================================================================
# CLIENT-SIDE CUSTOMER & VENDOR API ENDPOINTS
# ==============================================================================

@router.post(
    '/create-client-customer',
    tags=["Client Customer"],
    summary="Create Client Customer or Vendor",
    description="Endpoint for creating a new customer or vendor record for the active fuel station without creating many-to-many ERP relations.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Client customer created successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/create-client-vendor',
    tags=["Client Vendor"],
    summary="Create Client Vendor",
    description="Endpoint for creating a new client vendor record.",
    include_in_schema=False
)
@log_api_activity("ClientCustomer", "CreateClientCustomer")
@login_required
async def create_client_customer(
    request: Request,
    body: CreateClientCustomerRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateClientCustomerRequest` containing name, email, mobile_number, street, city_id, state_id, is_fuel_customer, is_fuel_vendor, is_active.
            Injects `industry_id` from the authenticated user's session dictionary context.

        Database Integration:
            Invokes `CALL public.create_client_customer($1)` to insert record directly into `mobile_users`.

        Cache Management:
            Invalidates Redis cache keys matching fuel station client customer list.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_customers = bool(user_data.get('client_manage_customers'))
    client_manage_vendors = bool(user_data.get('client_manage_vendors'))

    has_customer_access = is_super_user or client_manage_customers
    has_vendor_access = is_super_user or client_manage_vendors

    data = dict(request.state.payload or {})
    if request.url.path.endswith('/create-client-vendor'):
        if 'is_fuel_vendor' not in data:
            data['is_fuel_vendor'] = True
        if 'is_fuel_customer' not in data:
            data['is_fuel_customer'] = False

    is_fuel_customer = data.get('is_fuel_customer')
    is_fuel_vendor = data.get('is_fuel_vendor')

    if is_fuel_vendor is True and not is_fuel_customer:
        if not has_vendor_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    elif is_fuel_customer is True and not is_fuel_vendor:
        if not has_customer_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    else:
        if not (has_customer_access or has_vendor_access):
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}
    industry_id = user_data.get('industry_id')
    if industry_id:
        data['industry_id'] = industry_id
    if user_data.get('branch_id'):
        data['branch_id'] = user_data.get('branch_id')
    data['is_active'] = False

    doc = data.get('document') or getattr(body, 'document', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in create_client_customer: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.create_client_customer($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    if industry_id:
                        keys = await cache.keys(f"*client_customer_*fs_{industry_id}*")
                    else:
                        keys = await cache.keys("*client_customer_*")
                    vendor_keys = await cache.keys("industry_vendor_*")
                    all_keys = list(set((keys or []) + (vendor_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'status': False,
                    'message': res_data.get('message', 'Operation failed.')
                })
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/update-client-customer',
    tags=["Client Customer"],
    summary="Update Client Customer or Vendor",
    description="Endpoint for updating customer or vendor profile details for the active fuel station.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer Updated Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Client customer updated successfully."
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/update-client-vendor',
    tags=["Client Vendor"],
    include_in_schema=False
)
@log_api_activity("ClientCustomer", "UpdateClientCustomer")
@login_required
async def update_client_customer(
    request: Request,
    body: UpdateClientCustomerRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives payload via `UpdateClientCustomerRequest` containing target ID and updated profile fields.
            Injects `industry_id` from session context.

        Database Integration:
            Invokes `CALL public.update_client_customer($1)`.

        Cache Management:
            Flushes matching Redis cache entries upon successful update.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_customers = bool(user_data.get('client_manage_customers'))
    client_manage_vendors = bool(user_data.get('client_manage_vendors'))

    has_customer_access = is_super_user or client_manage_customers
    has_vendor_access = is_super_user or client_manage_vendors

    data = dict(request.state.payload or {})
    if request.url.path.endswith('/update-client-vendor'):
        if 'is_fuel_vendor' not in data:
            data['is_fuel_vendor'] = True

    elif request.url.path.endswith('/update-client-customer'):
        if 'is_fuel_customer' not in data:
            data['is_fuel_customer'] = True
    is_fuel_customer = data.get('is_fuel_customer')
    is_fuel_vendor = data.get('is_fuel_vendor')

    if is_fuel_vendor is True and not is_fuel_customer:
        if not has_vendor_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    elif is_fuel_customer is True and not is_fuel_vendor:
        if not has_customer_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    else:
        if not (has_customer_access or has_vendor_access):
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}
    industry_id = user_data.get('industry_id')
    if industry_id:
        data['industry_id'] = industry_id
    if user_data.get('branch_id'):
        data['branch_id'] = user_data.get('branch_id')

    if body.document and body.document.base64_data:
        attachment_id = await save_attachment(
            base64_file=body.document.base64_data,
            filename=body.document.filename,
            content_type=body.document.content_type
        )
        data['profile_id'] = attachment_id

    res = await DatabaseHandler.execute_query("CALL public.update_client_customer($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    if industry_id:
                        keys = await cache.keys(f"*client_customer_*fs_{industry_id}*")
                    else:
                        keys = await cache.keys("*client_customer_*")
                    vendor_keys = await cache.keys("industry_vendor_*")
                    all_keys = list(set((keys or []) + (vendor_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'status': False,
                    'message': res_data.get('message', 'Operation failed.')
                })
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/get-client-customer-list',
    tags=["Client Customer"],
    summary="Get Client Customer or Vendor List",
    description="Endpoint for fetching a paginated list of client customer or vendor records filtered by active fuel station and flags with Redis caching.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer List Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": []
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.post(
    '/get-client-vendor-list',
    tags=["Client Vendor"],
    include_in_schema=False
)
@router.get(
    '/get-client-vendor-list',
    tags=["Client Vendor"],
    include_in_schema=False
)
@log_api_activity("ClientCustomer", "GetClientCustomerList")
@login_required
async def get_client_customer_list(
    request: Request,
    body: GetClientCustomerListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives payload via `GetClientCustomerListRequest` containing optional search_word, column, is_fuel_customer, is_fuel_vendor, page, and limit.
            Injects `industry_id` from session context.

        Database Integration & Redis Caching:
            Applies project-standard Redis caching using `apply_pagination_filter` for default queries.
            Executes stored procedure `CALL public.get_client_customer_list($1)`.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_customers = bool(user_data.get('client_manage_customers'))
    client_view_customers = bool(user_data.get('client_view_customers'))
    client_manage_vendors = bool(user_data.get('client_manage_vendors'))
    client_view_vendors = bool(user_data.get('client_view_vendors'))

    has_customer_access = is_super_user or client_manage_customers or client_view_customers
    has_vendor_access = is_super_user or client_manage_vendors or client_view_vendors

    request_body = dict(request.state.payload or {})
    req_is_vendor = request_body.get('is_fuel_vendor') if 'is_fuel_vendor' in request_body else (body.get('is_fuel_vendor') if isinstance(body, dict) else getattr(body, 'is_fuel_vendor', None))
    req_is_customer = request_body.get('is_fuel_customer') if 'is_fuel_customer' in request_body else (body.get('is_fuel_customer') if isinstance(body, dict) else getattr(body, 'is_fuel_customer', None))

    if request.url.path.endswith('/get-client-vendor-list'):
        if req_is_vendor is None:
            request_body['is_fuel_vendor'] = True
            req_is_vendor = True
        if req_is_customer is None:
            request_body['is_fuel_customer'] = False
            req_is_customer = False

    if req_is_vendor is True and not req_is_customer:
        if not has_vendor_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    elif req_is_customer is True and not req_is_vendor:
        if not has_customer_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    else:
        if not (has_customer_access or has_vendor_access):
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}
    page = body.get('page') if isinstance(body, dict) else getattr(body, 'page', 1)
    limit = body.get('limit') if isinstance(body, dict) else getattr(body, 'limit', 80)
    page = page or 1
    limit = limit or 80
    redis_cache_records_limit = ProjectConfig.get("redis_cache_records_limit", 0)

    request_body['image_url'] = filestore_url
    fs_id = user_data.get('industry_id')
    if fs_id:
        request_body['industry_id'] = fs_id
    if user_data.get('branch_id'):
        request_body['branch_id'] = user_data.get('branch_id')

    search_word = body.get('search_word') if isinstance(body, dict) else getattr(body, 'search_word', None)
    column = body.get('column') if isinstance(body, dict) else getattr(body, 'column', None)

    active = body.get('active') if isinstance(body, dict) else getattr(body, 'active', None)

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (search_word or column or req_is_customer is not None or req_is_vendor is not None or active is not None)
    )

    cache_key = f"industry_client_customer_list_fs_{fs_id}_default" if (use_cache and fs_id) else None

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

    res = await DatabaseHandler.execute_query("CALL public.get_client_customer_list($1)", params=[json.dumps(request_body or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})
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
    '/get-client-customer-form/{rec_id}',
    tags=["Client Customer"],
    summary="Get Client Customer or Vendor Form",
    description="Endpoint for retrieving complete details of a specific client customer or vendor record by ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {"id": 1, "name": "Acme Fuels"}
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.get(
    '/get-client-vendor-form/{rec_id}',
    tags=["Client Vendor"],
    include_in_schema=False
)
@log_api_activity("ClientCustomer", "GetClientCustomerForm")
@login_required
async def get_client_customer_form(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives path parameter `rec_id` specifying record ID.

        Database Integration:
            Invokes `CALL public.get_client_customer_form($1)`.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_customers = bool(user_data.get('client_manage_customers'))
    client_view_customers = bool(user_data.get('client_view_customers'))
    client_manage_vendors = bool(user_data.get('client_manage_vendors'))
    client_view_vendors = bool(user_data.get('client_view_vendors'))

    has_customer_access = is_super_user or client_manage_customers or client_view_customers
    has_vendor_access = is_super_user or client_manage_vendors or client_view_vendors

    if not (has_customer_access or has_vendor_access):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}

    res = await DatabaseHandler.execute_query("CALL public.get_client_customer_form($1)", params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})])
    if res.get('status') and res.get('data'):
        if isinstance(res['data'], dict):
            response.update(res['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Internal Server Error')
        })
    return response


@router.post(
    '/delete-client-customer',
    tags=["Client Customer"],
    summary="Delete Client Customer or Vendor",
    description="Endpoint for deleting a client customer or vendor record.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Customer Deleted Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Record has been deleted successfully!"
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.get(
    '/delete-client-customer/{rec_id}',
    tags=["Client Customer"],
    include_in_schema=False
)
@router.post(
    '/delete-client-customer/{rec_id}',
    tags=["Client Customer"],
    include_in_schema=False
)
@router.post(
    '/delete-client-vendor',
    tags=["Client Vendor"],
    include_in_schema=False
)
@router.get(
    '/delete-client-vendor/{rec_id}',
    tags=["Client Vendor"],
    include_in_schema=False
)
@router.post(
    '/delete-client-vendor/{rec_id}',
    tags=["Client Vendor"],
    include_in_schema=False
)
@log_api_activity("ClientCustomer", "DeleteClientCustomer")
@login_required
async def delete_client_customer(
    request: Request,
    rec_id: Optional[int] = None,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives target record ID and `type` from payload body or path parameter.

        Database Integration:
            Invokes `CALL public.delete_client_customer($1)`.

        Cache Management:
            Clears relevant Redis cache entries.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_customers = bool(user_data.get('client_manage_customers'))
    client_manage_vendors = bool(user_data.get('client_manage_vendors'))

    has_customer_access = is_super_user or client_manage_customers
    has_vendor_access = is_super_user or client_manage_vendors

    if '/delete-client-vendor' in request.url.path:
        if not has_vendor_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    elif '/delete-client-customer' in request.url.path:
        if not has_customer_access:
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}
    else:
        if not (has_customer_access or has_vendor_access):
            return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    target_rec_id = rec_id or data.get('rec_id') or data.get('id')
    if not target_rec_id:
        return {'code': 1, 'status': False, 'message': 'Record ID is required.'}

    payload = {
        'rec_id': target_rec_id,
        'is_customer': data.get('is_fuel_customer') or data.get('is_customer'),
        'is_vendor': data.get('is_fuel_vendor') or data.get('is_vendor')
    }

    res = await DatabaseHandler.execute_query("CALL public.delete_client_customer($1)", params=[json.dumps(payload)])

    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                fs_id = dictionary['data'].get('industry_id')
                try:
                    if fs_id:
                        keys = await cache.keys(f"*client_customer_*fs_{fs_id}*")
                    else:
                        keys = await cache.keys("*client_customer_*")
                    vendor_keys = await cache.keys("industry_vendor_*")
                    all_keys = list(set((keys or []) + (vendor_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'message': res_data.get('message', 'Operation failed.'),
                    'status': False
                })
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/create-vendor',
    tags=["Vendors"],
    summary="Create Vendor",
    description="Endpoint for creating a new vendor record in mobile_users table.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Vendor Created Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "message": "Vendor created successfully.",
                                "data": {"id": 1}
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Vendors", "CreateVendor")
@admin_login_required
async def create_vendor(
    request: Request,
    body: CreateVendorRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives request payload via `CreateVendorRequest` body containing vendor attributes.
            Enforces backend values: is_fuel_vendor=TRUE, is_active=FALSE, user_type='admin'.

        Database Integration:
            Invokes stored procedure `public.create_vendor($1)`.
    """
    response = {'code': 0, 'status': True}
    data = dict(request.state.payload or {})

    if not dictionary['data'].get('admin_manage_users'):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    # Enforce mandatory Vendor flags & role
    data['is_fuel_vendor'] = True
    data['is_active'] = False
    data['user_type'] = 'admin'

    if body.document and body.document.base64_data:
        attachment_id = await save_attachment(
            base64_file=body.document.base64_data,
            filename=body.document.filename,
            content_type=body.document.content_type
        )
        data['profile_id'] = attachment_id

    res = await DatabaseHandler.execute_query("CALL public.create_vendor($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            if res_data.get('code') == 0 or res_data.get('status') is True:
                response.update(res_data)
                try:
                    keys = await cache.keys("industry_mobile_users_*")
                    vendor_keys = await cache.keys("industry_vendor_*")
                    all_keys = list(set((keys or []) + (vendor_keys or [])))
                    if all_keys:
                        await cache.delete(*all_keys)
                except Exception:
                    pass
            else:
                response.update({
                    'code': res_data.get('code', 1),
                    'message': res_data.get('message', 'User already exists with this email address.'),
                    'status': False
                })
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/get-vendor-list',
    tags=["Vendors"],
    summary="Get Vendor List",
    description="Endpoint for retrieving a paginated list of vendors (filtered by is_fuel_vendor = TRUE).",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Vendor List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "total_records": 1,
                                "total_pages": 1,
                                "page_size": 80,
                                "data": []
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Vendors", "GetVendorList")
@admin_login_required
async def get_vendor_list(
    request: Request,
    body: GetVendorListRequest = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Receives payload via `GetVendorListRequest` body.

        Database Integration:
            Invokes stored procedure `public.get_vendor_list($1)`.
    """
    response = {'code': 0, 'status': True}

    if not dictionary['data'].get('admin_manage_users'):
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

    # Admin vendor list is admin-level only. It must never follow the fuel
    # station selected in the header dropdown (/change-industry stores that
    # selection on the admin's own user row), so drop any station id entirely.
    request_body.pop('industry_id', None)

    use_cache = (
        redis_cache_records_limit > 0 and
        page * limit <= redis_cache_records_limit and
        not (body.id or body.search_word or getattr(body, 'column', None) or getattr(body, 'active', None) is not None)
    )

    cache_key = "industry_vendor_list_admin_default" if use_cache else None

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

    res_db = await DatabaseHandler.execute_query("CALL public.get_vendor_list($1)", params=[json.dumps(request_body or {})])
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


@router.post(
    '/get-mobile-user-due-amount',
    tags=["Mobile Users"],
    summary="Get Mobile User Due Amount",
    description="Endpoint for calculating and retrieving the total due amount for a specific Mobile User.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Due Amount Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "mobile_user_id": 1,
                                    "mobile_user_name": "John Doe",
                                    "total_invoiced_amount": 1000.0,
                                    "total_paid_amount": 600.0,
                                    "total_due_amount": 400.0,
                                    "unallocated_payment_amount": 0.0,
                                    "net_due_amount": 400.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@router.get(
    '/get-mobile-user-due-amount/{rec_id}',
    tags=["Mobile Users"],
    summary="Get Mobile User Due Amount by Path Parameter",
    description="Endpoint for retrieving total due amount by Mobile User ID path parameter.",
    include_in_schema=False
)
@log_api_activity("Mobile Users", "GetMobileUserDueAmount")
@login_required
async def get_mobile_user_due_amount(
    request: Request,
    rec_id: int = None,
    body: GetMobileUserDueAmountRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('admin_manage_users') or dictionary['data'].get('client_manage_users')):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    mobile_user_id = rec_id or (body.mobile_user_id if body else None)
    if not mobile_user_id:
        return {'code': 1, 'status': False, 'message': 'Mobile User ID is required.'}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_mobile_user_due_amount($1)",
        params=[json.dumps({'mobile_user_id': mobile_user_id})]
    )

    if res.get('status'):
        res_data = res.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


@router.post(
    '/get-vendor-dropdown-list',
    tags=["Mobile Users"],
    summary="Get Vendor Dropdown List",
    description="Endpoint for retrieving vendors (admin user type and fuel vendor flag) for dropdown selection.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Vendor Dropdown List Retrieved",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Global Fuel Vendor",
                                        "email": "vendor@globalfuel.com",
                                        "mobile_number": "+1234567890",
                                        "industry_id": 1,
                                        "industry_name": "Main Station",
                                        "is_fuel_vendor": True,
                                        "is_active": True,
                                        "type_name": "admin"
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
@log_api_activity("Mobile Users", "GetVendorDropdownList")
@admin_login_required
async def get_vendor_dropdown_list(
    request: Request,
    body: GetVendorDropdownListRequest = Body(default=None),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (
        dictionary['data'].get('is_super_user')
        or dictionary['data'].get('admin_manage_users')
        or dictionary['data'].get('admin_manage_subscription')
        or dictionary['data'].get('client_manage_users')
    ):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    request_body = dict(request.state.payload or {})
    request_body['image_url'] = filestore_url
    use_cache = not (body and (body.id or body.search_word))
    cache_key = "industry_vendor_dropdown_list_default" if use_cache else None

    if use_cache and cache_key:
        try:
            cached_data = await cache.get(cache_key)
            if cached_data:
                res_data = json.loads(cached_data)
                if isinstance(res_data, dict) and res_data.get('data'):
                    response.update(res_data)
                    return response
        except Exception:
            pass

    res_db = await DatabaseHandler.execute_query("CALL public.get_vendor_dropdown_list($1)", params=[json.dumps(request_body or {})])
    if res_db.get('status'):
        res_data = res_db.get('data')
        if isinstance(res_data, dict):
            response.update(res_data)
        else:
            response['data'] = res_data
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})
        return response

    if use_cache and cache_key and response.get('code') == 0 and response.get('data'):
        try:
            await cache.set(cache_key, json.dumps(response), ex=CACHE_DEFAULT_TIMEOUT)
        except Exception:
            pass

    return response


@router.get(
    '/get-mobile-user-form/{rec_id}',
    tags=["Users"],
    summary="Get Mobile User Form by ID (GET)",
    description="Endpoint for retrieving full details of a specific mobile user record by path parameter ID.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Mobile User Form Fetched",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": {
                                    "id": 1,
                                    "name": "John Doe",
                                    "email": "john@example.com",
                                    "mobile_number": "+1234567890",
                                    "user_role_id": 1,
                                    "user_role_name": "Manager",
                                    "street": "123 Main St",
                                    "city_id": 10,
                                    "city_name": "City",
                                    "state_id": 5,
                                    "state_name": "State",
                                    "country_id": 1,
                                    "country_name": "India",
                                    "is_active": True,
                                    "total_due_amount": 0.0
                                }
                            }
                        }
                    }
                }
            }
        }
    }
)
@log_api_activity("Users", "GetMobileUserForm")
@admin_login_required
async def get_mobile_user_form_by_id(
    request: Request,
    rec_id: int,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    if not (dictionary['data'].get('admin_manage_users') or dictionary['data'].get('admin_manage_subscription') or dictionary['data'].get('client_manage_users')):
        return {
            'code': 0,
            'message': 'Access Denied.',
            'status': True
        }

    res = await DatabaseHandler.execute_query("CALL public.get_mobile_user_form($1)", params=[json.dumps({'rec_id': rec_id, 'image_url': filestore_url})])
    if res.get('status') and res.get('data'):
        if isinstance(res['data'], dict):
            response.update(res['data'])
        else:
            response['data'] = res['data']
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Record not found.')
        })
    return response


@router.get(
    '/get-industry-customers',
    tags=["Client Customer"],
    summary="Get Industry Customers Dropdown",
    description="Endpoint for retrieving dropdown list of mobile users filtered by active fuel station, user type = client, is_fuel_customer = true, and is_fuel_vendor = false.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Customers Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Jane Customer",
                                        "email": "jane@example.com",
                                        "mobile_number": "+1234567890",
                                        "industry_id": 1,
                                        "is_fuel_customer": True,
                                        "is_fuel_vendor": False,
                                        "is_active": True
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
@log_api_activity("ClientCustomer", "GetIndustryCustomers")
@login_required
async def get_industry_customers(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Injects `industry_id` from authenticated session dictionary context.
            Accepts optional `search_word` or `id` filter.

        Authentication & Authorization:
            Requires active user session (`@login_required`).

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_customers($1)`.
            Filters `mobile_users` table where `type` = 'client', `is_fuel_customer` = TRUE, `is_fuel_vendor` = FALSE, and `industry_id` matches session.

        Response:
            Returns `{ 'code': 0, 'status': True, 'data': [ ... ] }`.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_customers = bool(user_data.get('client_manage_customers'))
    client_view_customers = bool(user_data.get('client_view_customers'))

    if not (is_super_user or client_manage_customers or client_view_customers):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}

    industry_id = user_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Fuel station not found.'}

    request_body = dict(request.state.payload or {}) if hasattr(request.state, 'payload') and request.state.payload else {}
    request_body['industry_id'] = industry_id
    request_body['image_url'] = filestore_url

    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_customers($1)",
        params=[json.dumps(request_body)]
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


@router.get(
    '/get-industry-vendors',
    tags=["Client Vendor"],
    summary="Get Industry Vendors Dropdown",
    description="Endpoint for retrieving dropdown list of mobile users filtered by active fuel station, user type = client, is_fuel_customer = false, and is_fuel_vendor = true.",
    responses={
        200: {
            "description": "Successful Response",
            "content": {
                "application/json": {
                    "examples": {
                        "success": {
                            "summary": "Industry Vendors Fetched Successfully",
                            "value": {
                                "code": 0,
                                "status": True,
                                "data": [
                                    {
                                        "id": 1,
                                        "name": "Global Fuel Vendor",
                                        "email": "vendor@example.com",
                                        "mobile_number": "+1234567890",
                                        "industry_id": 1,
                                        "is_fuel_customer": False,
                                        "is_fuel_vendor": True,
                                        "is_active": True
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
@router.post(
    '/get-industry-vendors',
    tags=["Client Vendor"],
    include_in_schema=False
)
@router.get(
    '/get-client-vendor-dropdown',
    tags=["Client Vendor"],
    summary="Get Client Vendor Dropdown",
    description="Endpoint for retrieving dropdown list of fuel station vendors for client users.",
)
@router.post(
    '/get-client-vendor-dropdown',
    tags=["Client Vendor"],
    include_in_schema=False
)
@router.get(
    '/get-client-vendor-dropdown-list',
    tags=["Client Vendor"],
    summary="Get Client Vendor Dropdown List",
    description="Endpoint for retrieving dropdown list of fuel station vendors for client users.",
)
@router.post(
    '/get-client-vendor-dropdown-list',
    tags=["Client Vendor"],
    include_in_schema=False
)
@log_api_activity("ClientVendor", "GetIndustryVendors")
@login_required
async def get_industry_vendors(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    """
        Input Handling:
            Injects `industry_id` from authenticated session dictionary context.

        Authentication & Authorization:
            Requires active user session (`@login_required`).

        Database Integration:
            Invokes stored procedure `CALL public.get_industry_vendors($1)`.
            Filters `mobile_users` table where `type` = 'client', `is_fuel_customer` = FALSE, `is_fuel_vendor` = TRUE, and `industry_id` matches session.

        Response:
            Returns `{ 'code': 0, 'status': True, 'data': [ ... ] }`.
    """
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    is_super_user = bool(user_data.get('is_super_user'))
    client_manage_vendors = bool(user_data.get('client_manage_vendors'))
    client_view_vendors = bool(user_data.get('client_view_vendors'))
    client_manage_operation = bool(user_data.get('client_manage_operation'))
    client_manage_invoices = bool(user_data.get('client_manage_invoices'))

    if not (is_super_user or client_manage_vendors or client_view_vendors or client_manage_operation or client_manage_invoices):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    response = {'code': 0, 'status': True}

    industry_id = user_data.get('industry_id')
    if not industry_id:
        return {'code': 1, 'status': False, 'message': 'Fuel station not found.'}

    payload = dict(request.state.payload or {}) if hasattr(request.state, 'payload') and request.state.payload else {}
    request_body = {**payload, 'industry_id': industry_id, 'image_url': filestore_url}

    res = await DatabaseHandler.execute_query(
        "CALL public.get_industry_vendors($1)",
        params=[json.dumps(request_body)]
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


async def update_mobile_user_profile_image(
    user_id: int,
    base64_data: str,
    filename: str,
    content_type: str
):
    """
        Common reusable profile image update logic for mobile users.

        Flow:
            1. Retrieve existing profile_id from mobile_users table as rec_id.
            2. Save new attachment using save_attachment.
            3. Update mobile_users.profile_id = attachment_id.
            4. Delete old attachment via delete_attachment(rec_id) after DB update succeeds.
    """
    query_res = await DatabaseHandler.execute_query(
        "SELECT id, profile_id FROM mobile_users WHERE id = $1",
        params=[user_id]
    )
    if not query_res['status'] or query_res.get('data') is None:
        return {'code': 1, 'status': False, 'message': 'Mobile user record not found.'}

    db_data = query_res.get('data')
    rec_id = None
    if isinstance(db_data, list):
        if len(db_data) == 0:
            return {'code': 1, 'status': False, 'message': 'Mobile user record not found.'}
        rec_id = db_data[0].get('profile_id')
    elif isinstance(db_data, dict):
        rec_id = db_data.get('profile_id')
    else:
        rec_id = None

    try:
        from services.attachment_service import save_attachment
        attachment_id = await save_attachment(
            base64_file=base64_data,
            filename=filename,
            content_type=content_type
        )
    except Exception as e:
        error_logger.error(f"save_attachment failed: {e}")
        return {'code': 1, 'status': False, 'message': f'Failed to save attachment: {str(e)}'}

    if not attachment_id:
        return {'code': 1, 'status': False, 'message': 'Failed to save attachment.'}

    update_res = await DatabaseHandler.execute_query(
        "UPDATE mobile_users SET profile_id = $1 WHERE id = $2",
        params=[attachment_id, user_id]
    )

    if not update_res['status']:
        return {'code': 1, 'status': False, 'message': 'Failed to update user profile.'}

    if rec_id:
        try:
            from services.attachment_service import delete_attachment
            await delete_attachment(rec_id)
        except Exception as e:
            error_logger.error(f"Failed to delete old attachment {rec_id}: {e}")

    try:
        keys = await cache.keys("industry_mobile_users_*")
        vendor_keys = await cache.keys("industry_vendor_*")
        all_keys = list(set((keys or []) + (vendor_keys or [])))
        if all_keys:
            await cache.delete(*all_keys)
    except Exception:
        pass

    return {
        'code': 0,
        'status': True,
        'message': 'Profile image updated successfully!'
    }


@router.post('/admin-update-mobile-user-profile/{user_id}',
             tags=["Mobile User Profile"],
             summary="Admin Update Mobile User Profile Image",
             description="Allows an admin to update a mobile user's profile image.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Profile image updated successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Profile image updated successfully!"
                                     }
                                 },
                                 "failure": {
                                     "summary": "Operation failed or user not found",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Mobile user record not found."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@router.post('/admin-update-mobile-user-profile',
             tags=["Mobile User Profile"],
             include_in_schema=False)
@log_api_activity("MobileUser", "AdminUpdateProfileImage")
@admin_login_required
async def admin_update_mobile_user_profile(
    request: Request,
    user_id: Optional[int] = None,
    body: UpdateProfileImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    target_user_id = user_id or getattr(body, 'user_id', None) or getattr(body, 'id', None) or getattr(body, 'rec_id', None)
    if not target_user_id:
        payload = dict(request.state.payload or {})
        target_user_id = payload.get('user_id') or payload.get('id') or payload.get('rec_id')

    if not target_user_id:
        return {'code': 1, 'status': False, 'message': 'Mobile user ID is required.'}

    return await update_mobile_user_profile_image(
        user_id=target_user_id,
        base64_data=body.base64_data,
        filename=body.filename,
        content_type=body.content_type
    )


@router.post('/client-update-mobile-user-profile',
             tags=["Mobile User Profile"],
             summary="Client Update Mobile User Profile Image",
             description="Allows an authenticated mobile user to update their profile image.",
             responses={
                 200: {
                     "description": "Successful Response",
                     "content": {
                         "application/json": {
                             "examples": {
                                 "success": {
                                     "summary": "Profile image updated successfully",
                                     "value": {
                                         "code": 0,
                                         "status": True,
                                         "message": "Profile image updated successfully!"
                                     }
                                 },
                                 "failure": {
                                     "summary": "Operation failed or user not found",
                                     "value": {
                                         "code": 1,
                                         "status": False,
                                         "message": "Mobile user record not found."
                                     }
                                 }
                             }
                         }
                     }
                 }
             })
@log_api_activity("MobileUser", "ClientUpdateProfileImage")
@login_required
async def client_update_mobile_user_profile(
    request: Request,
    user_id: Optional[int] = None,
    body: UpdateProfileImageRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    user_dict = dictionary.get('data') if isinstance(dictionary.get('data'), dict) else dictionary
    auth_user_id = user_dict.get('id') or user_dict.get('user_id') if isinstance(user_dict, dict) else None

    payload = dict(request.state.payload or {})
    target_user_id = payload.get('user_id') or payload.get('id') or payload.get('rec_id') or getattr(body, 'user_id', None) or getattr(body, 'id', None) or getattr(body, 'rec_id', None) or user_id

    if not target_user_id:
        target_user_id = auth_user_id

    if not target_user_id:
        return {'code': 1, 'status': False, 'message': 'Mobile user ID is required.'}

    return await update_mobile_user_profile_image(
        user_id=target_user_id,
        base64_data=body.base64_data,
        filename=body.filename,
        content_type=body.content_type
    )


@router.get(
    '/get-my-profile',
    tags=["Mobile Users"],
    summary="Get My Profile",
    description="Retrieves the logged-in mobile user's profile and their associated fuel stations."
)
@log_api_activity("MobileUsers", "GetMyProfile")
@login_required
async def get_my_profile_api(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')

    if not user_id:
        return {'code': 1, 'status': False, 'message': 'User ID is required.'}

    payload = {
        'user_id': user_id,
        'image_url': filestore_url,
        'industry_id': dictionary['data'].get('industry_id')
    }

    res = await DatabaseHandler.execute_query("CALL public.get_my_profile($1)", params=[json.dumps(payload)])

    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': 'Internal Server Error'})

    return response


@router.post(
    '/update-my-profile',
    tags=["Mobile Users"],
    summary="Update My Profile",
    description="Updates the logged-in mobile user's profile details except email."
)
@log_api_activity("MobileUsers", "UpdateMyProfile")
@login_required
async def update_my_profile_api(
    request: Request,
    body: UpdateMyProfileRequest = Body(...),
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}
    user_id = dictionary['data'].get('user_id') or dictionary['data'].get('id')

    if not user_id:
        return {'code': 1, 'status': False, 'message': 'User ID is required.'}

    data = dict(request.state.payload or {})
    data['user_id'] = user_id

    doc = data.get('document') or getattr(body, 'document', None)
    rep_logo = data.get('reporting_logo') or getattr(body, 'reporting_logo', None)

    data.update(await _save_mobile_user_uploads((
        (doc, 'profile_id', 'profile.png', "save_attachment failed in update_my_profile: %s"),
        (rep_logo, 'reporting_logo_id', 'reporting_logo.png', "save_attachment failed for reporting_logo in update_my_profile: %s"),
    )))

    res = await DatabaseHandler.execute_query("CALL public.update_my_profile($1)", params=[json.dumps(data)])

    if res['status']:
        if isinstance(res.get('data'), dict):
            response.update(res['data'])
        else:
            response['message'] = "Profile updated successfully."
    else:
        response.update({'code': 1, 'status': False, 'message': res.get('message', 'Internal Server Error')})

    return response


@router.post(
    '/save-customer-chart-of-accounts',
    tags=["Subscriptions"],
    summary="Load Chart of Accounts for Customer",
    description="Creates customer accounts from templates when needed and saves the selected default accounts."
)
@log_api_activity("Subscriptions", "SaveCustomerChartOfAccounts")
@admin_login_required
async def save_customer_chart_of_accounts(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    payload = request.state.payload or {}
    customer_payload = {
        'customer_id': payload.get('customer_id'),
        'chart_of_accounts': payload.get('chart_of_accounts') or []
    }
    for default_key in (
        'default_sales_account_id',
        'default_purchase_account_id',
        'default_account_receivable_id',
        'default_account_payable_id',
        'default_account_tax_received_id',
        'default_account_tax_paid_id',
        'default_payment_account_id',
        'default_inventory_account_id',
        'default_cogs_account_id'
    ):
        if default_key in payload:
            customer_payload[default_key] = payload[default_key]

    res_db = await DatabaseHandler.execute_query(
        "CALL public.save_customer_chart_of_accounts($1)",
        params=[json.dumps(customer_payload)]
    )

    response = {'code': 0, 'status': True}
    if res_db.get('status'):
        if isinstance(res_db.get('data'), dict):
            response.update(res_db['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res_db.get('message', 'Operation failed.')})
    return response


@router.post(
    '/get-customer-default-accounts',
    tags=["Subscriptions"],
    summary="Get Customer Default Accounts",
    description="Returns a customer's default account IDs and their account details for UI binding."
)
@log_api_activity("Subscriptions", "GetCustomerDefaultAccounts")
@admin_login_required
async def get_customer_default_accounts(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    payload = request.state.payload or {}
    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_customer_default_accounts($1)",
        params=[json.dumps({'customer_id': payload.get('customer_id')})]
    )

    response = {'code': 0, 'status': True}
    if res_db.get('status'):
        if isinstance(res_db.get('data'), dict):
            response.update(res_db['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res_db.get('message', 'Operation failed.')})
    return response


@router.post(
    '/update-customer-default-accounts',
    tags=["Subscriptions"],
    summary="Update Customer Default Accounts",
    description="Updates selected customer default accounts using accounts assigned to that customer's Chart of Accounts."
)
@log_api_activity("Subscriptions", "UpdateCustomerDefaultAccounts")
@admin_login_required
async def update_customer_default_accounts(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary['data'].get('is_super_user') or dictionary['data'].get('admin_manage_subscription')):
        return {'code': 1, 'message': 'Access Denied.', 'status': False}

    payload = request.state.payload or {}
    res_db = await DatabaseHandler.execute_query(
        "CALL public.update_customer_default_accounts($1)",
        params=[json.dumps(payload)]
    )

    response = {'code': 0, 'status': True}
    if res_db.get('status'):
        if isinstance(res_db.get('data'), dict):
            response.update(res_db['data'])
    else:
        response.update({'code': 1, 'status': False, 'message': res_db.get('message', 'Operation failed.')})
    return response



@router.post(
    '/get-partner-ledger',
    tags=["Tax Reports"],
    summary="Get Partner Ledger",
    description="Returns the authenticated Industry's customer and vendor ledger entries, optionally including drafts.",
)
@log_api_activity("PartnerLedger", "GetPartnerLedger")
@login_required
async def get_partner_ledger(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    response = {'code': 0, 'status': True}

    payload = dict(request.state.payload or {})
    start_date = payload.get('start_date')
    end_date = payload.get('end_date')
    account_classifications = payload.get('account_classifications')
    partner_ids = payload.get('partner_ids')
    include_draft = payload.get('include_draft', False)
    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (user_data.get('is_super_user') or user_data.get('client_manage_partner_ledger')):
        return {
            'code': 1,
            'status': False,
            'message': 'Access Denied.',
        }

    user_id = user_data.get('user_id')

    if type(user_id) is not int or user_id <= 0:
        return {
            'code': 1,
            'status': False,
            'message': 'Authenticated user is required to retrieve the Partner Ledger.',
        }

    industry_ids = payload.get('industry_ids')
    if industry_ids is None:
        legacy_industry_id = (
            payload.get('industry_id')
            if 'industry_id' in payload
            else user_data.get('industry_id')
        )
        if type(legacy_industry_id) is not int or legacy_industry_id <= 0:
            return {
                'code': 1,
                'status': False,
                'message': 'industry_ids must be a non-empty list of positive Industry IDs.',
            }
        industry_ids = [legacy_industry_id]
    elif (
        not isinstance(industry_ids, list)
        or not industry_ids
        or any(type(industry_id) is not int or industry_id <= 0 for industry_id in industry_ids)
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'industry_ids must be a non-empty list of positive integer IDs.',
        }
    else:
        industry_ids = list(dict.fromkeys(industry_ids))

    payload['industry_ids'] = industry_ids
    payload['user_id'] = user_id
    payload.pop('industry_id', None)

    if not isinstance(include_draft, bool):
        return {
            'code': 1,
            'status': False,
            'message': 'include_draft must be a boolean.',
        }
    payload['include_draft'] = include_draft

    if partner_ids is not None and (
        not isinstance(partner_ids, list)
        or any(type(partner_id) is not int or partner_id <= 0 for partner_id in partner_ids)
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'partner_ids must be a list of positive partner IDs.',
        }

    if account_classifications is not None and (
        not isinstance(account_classifications, list)
        or any(
            not isinstance(account_classification, str)
            or account_classification.strip().lower() not in {
                'receivable',
                'non_trade_receivable',
                'payable',
                'non_trade_payable',
            }
            for account_classification in account_classifications
        )
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'account_classifications must be a list containing only receivable, non_trade_receivable, payable, and non_trade_payable.',
        }

    if (start_date is None) != (end_date is None):
        return {
            'code': 1,
            'status': False,
            'message': 'Both start_date and end_date are required when filtering by date.',
        }

    if start_date is not None and end_date is not None:
        date_pattern = r'^\d{4}-\d{2}-\d{2}$'
        if (
            not isinstance(start_date, str)
            or not re.fullmatch(date_pattern, start_date)
            or not isinstance(end_date, str)
            or not re.fullmatch(date_pattern, end_date)
        ):
            return {
                'code': 1,
                'status': False,
                'message': 'start_date and end_date must use YYYY-MM-DD format.',
            }

        try:
            parsed_start_date = datetime.strptime(start_date, '%Y-%m-%d').date()
            parsed_end_date = datetime.strptime(end_date, '%Y-%m-%d').date()
        except ValueError:
            return {
                'code': 1,
                'status': False,
                'message': 'start_date and end_date must be valid calendar dates.',
            }

        if parsed_start_date > parsed_end_date:
            return {
                'code': 1,
                'status': False,
                'message': 'start_date cannot be greater than end_date.',
            }

    res_db = await DatabaseHandler.execute_query(
        "CALL public.get_partner_ledger($1)",
        params=[json.dumps(payload)]
    )
    if res_db.get('status') and isinstance(res_db.get('data'), dict):
        response.update(res_db['data'])
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res_db.get('message', 'Internal Server Error')
        })
    return response


def _overdue_statement_amount_header(value) -> str:
    """Format an adjustment amount as a plain numeric response-header value."""
    try:
        amount = float(value if value is not None else 0)
    except (TypeError, ValueError):
        amount = 0.0
    formatted = f'{amount:.2f}'.rstrip('0').rstrip('.')
    return formatted or '0'


def _overdue_statement_adjustment_eligibility(statement_data: dict) -> dict:
    """Return the adjustment availability that is effective for a statement.

    The stored procedure reports partner-wide advance payments and outstanding
    bills. They can only be netted off against the eligible overdue documents:
    advance payments require an overdue Customer Invoice or a positive Debit
    Direct Journal Entry, while outstanding bills require an overdue Customer
    Invoice.
    """
    has_overdue_receivable_invoice = statement_data.get('has_overdue_receivable_invoice')
    has_overdue_debit_direct_je = statement_data.get('has_overdue_debit_direct_je')
    has_document_type_metadata = (
        has_overdue_receivable_invoice is not None
        or has_overdue_debit_direct_je is not None
    )

    if not has_document_type_metadata:
        # Statements without document-type metadata keep the previous
        # document-presence check.
        overdue_documents = statement_data.get('data')
        has_overdue_receivable_invoice = isinstance(overdue_documents, list) and any(
            isinstance(document, dict)
            and float(document.get('outstanding_amount') or 0) > 0
            for document in overdue_documents
        )
        has_overdue_debit_direct_je = False

    can_show_advance_payment = (
        bool(has_overdue_receivable_invoice) or bool(has_overdue_debit_direct_je)
    )
    can_show_outstanding_bill = bool(has_overdue_receivable_invoice)
    if not has_document_type_metadata:
        can_show_advance_payment = can_show_advance_payment and bool(
            statement_data.get('has_advance_payment', False)
        )
        can_show_outstanding_bill = can_show_outstanding_bill and bool(
            statement_data.get('has_outstanding_bill', False)
        )

    advance_payments = statement_data.get('advance_payments')
    if not can_show_advance_payment or not isinstance(advance_payments, list):
        advance_payments = []
    else:
        advance_payments = [
            payment for payment in advance_payments
            if isinstance(payment, dict)
            and float(payment.get('available_amount') or 0) > 0
        ]
    outstanding_bills = statement_data.get('outstanding_bills')
    if not can_show_outstanding_bill or not isinstance(outstanding_bills, list):
        outstanding_bills = []
    else:
        outstanding_bills = [
            bill for bill in outstanding_bills
            if isinstance(bill, dict)
            and float(bill.get('outstanding_amount') or 0) > 0
        ]

    # Matching Journal Entries are only meaningful when the statement contains
    # an eligible overdue Direct Journal Entry. Partially reconciled entries
    # contribute only their residual via the stored procedure.
    can_show_matching_journal_entry = bool(has_overdue_debit_direct_je)
    matching_journal_entries = statement_data.get('matching_journal_entries')
    if not can_show_matching_journal_entry or not isinstance(matching_journal_entries, list):
        matching_journal_entries = []
    else:
        matching_journal_entries = [
            entry for entry in matching_journal_entries
            if isinstance(entry, dict)
            and float(entry.get('residual_amount') or 0) > 0
        ]

    if has_document_type_metadata:
        # Current stored procedures return both eligibility metadata and the
        # final eligible records. Trust the records so flags, counts and totals
        # stay consistent when stale metadata is present.
        advance_payment_amount = sum(
            (float(payment.get('available_amount') or 0) for payment in advance_payments),
            0.0,
        )
        outstanding_bill_amount = sum(
            (float(bill.get('outstanding_amount') or 0) for bill in outstanding_bills),
            0.0,
        )
        matching_journal_entry_amount = sum(
            (float(entry.get('residual_amount') or 0) for entry in matching_journal_entries),
            0.0,
        )
        has_advance_payment = bool(advance_payments)
        has_outstanding_bill = bool(outstanding_bills)
        has_matching_journal_entry = bool(matching_journal_entries)
    else:
        advance_payment_amount = (
            statement_data.get('advance_payment_amount', 0) if can_show_advance_payment else 0
        )
        outstanding_bill_amount = (
            statement_data.get('outstanding_bill_amount', 0) if can_show_outstanding_bill else 0
        )
        matching_journal_entry_amount = (
            statement_data.get('matching_journal_entry_amount', 0)
            if can_show_matching_journal_entry else 0
        )
        has_advance_payment = can_show_advance_payment
        has_outstanding_bill = can_show_outstanding_bill
        has_matching_journal_entry = bool(matching_journal_entries) or (
            can_show_matching_journal_entry
            and bool(statement_data.get('has_matching_journal_entry', False))
        )

    return {
        'has_advance_payment': has_advance_payment,
        'advance_payment_amount': advance_payment_amount,
        'advance_payments': advance_payments,
        'has_outstanding_bill': has_outstanding_bill,
        'outstanding_bill_amount': outstanding_bill_amount,
        'outstanding_bills': outstanding_bills,
        'has_matching_journal_entry': has_matching_journal_entry,
        'matching_journal_entry_amount': matching_journal_entry_amount,
        'matching_journal_entries': matching_journal_entries,
    }


@router.post(
    '/download-client-overdue-statement',
    tags=["Mobile Users"],
    summary="Download Client Overdue Statement",
    description="Downloads the outstanding overdue statement PDF for a partner at its assigned Industry.",
    responses={status.HTTP_204_NO_CONTENT: {"description": "The partner has no overdue entries."}},
)
@log_api_activity("PartnerLedger", "DownloadClientOverdueStatement")
@login_required
async def download_client_overdue_statement(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    payload = dict(request.state.payload or {})
    partner_id = payload.get('partner_id')
    if type(partner_id) is not int or partner_id <= 0:
        return {'code': 1, 'status': False, 'message': 'partner_id must be a positive integer.'}


    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (user_data.get('is_super_user') or user_data.get('client_manage_partner_ledger')):
        return {
            'code': 1,
            'status': False,
            'message': 'Access Denied.',
        }


    user_id = user_data.get('user_id')
    if type(user_id) is not int or user_id <= 0:
        return {'code': 1, 'status': False, 'message': 'Authenticated user is required to retrieve overdue invoices.'}

    fs_id = payload.get('industry_id') or user_data.get('industry_id')
    if type(fs_id) is not int or fs_id <= 0:
        return {'code': 1, 'status': False, 'message': 'industry_id must be a positive integer.'}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_client_overdue_statement($1)",
        params=[json.dumps({
            'user_id': user_id,
            'partner_id': partner_id,
            'industry_id': fs_id,
        })],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        statement_data = result['data']
        if statement_data.get('status') is False or statement_data.get('code') == 1:
            return statement_data

        documents = statement_data.get('data')
        if not isinstance(documents, list):
            return {'code': 1, 'status': False, 'message': 'Unable to retrieve overdue invoices.'}
        # Only positive receivable residuals are overdue receivable obligations.
        # Credit Journal Entries (negative residuals) are available adjustments and
        # must not net down the overdue amount before reconciliation.
        overdue_documents = [
            document
            for document in documents
            if isinstance(document, dict)
            and float(document.get('outstanding_amount') or 0) > 0
        ]
        if not overdue_documents:
            return Response(status_code=status.HTTP_204_NO_CONTENT)
        overdue_amount = sum(
            float(document.get('outstanding_amount') or 0) for document in overdue_documents
        )
        overdue_transaction_count = len(overdue_documents)

        adjustments = _overdue_statement_adjustment_eligibility(statement_data)
        has_advance_payment = adjustments['has_advance_payment']
        has_outstanding_bill = adjustments['has_outstanding_bill']
        advance_payment_amount = adjustments['advance_payment_amount']
        outstanding_bill_amount = adjustments['outstanding_bill_amount']
        has_matching_journal_entry = adjustments['has_matching_journal_entry']
        matching_journal_entry_amount = adjustments['matching_journal_entry_amount']

        try:
            # Import lazily because account_move imports the authentication decorators
            # from this module.
            from application.models.account_move import AccountMovePdfService

            pdf_bytes, filename = await AccountMovePdfService.generate_overdue_statement_pdf_bytes(
                statement_data,
                # start_date=start_date,
                # end_date=end_date,
                industry_id=fs_id
            )
            return Response(
                content=pdf_bytes,
                media_type='application/pdf',
                headers={
                    'Content-Disposition': f'attachment; filename="{filename}"',
                    'X-Has-Overdue-Entries': 'true',
                    'X-Overdue-Amount': _overdue_statement_amount_header(overdue_amount),
                    'X-Overdue-Transaction-Count': str(overdue_transaction_count),
                    'X-Has-Advance-Payment': 'true' if has_advance_payment else 'false',
                    'X-Advance-Payment-Amount': _overdue_statement_amount_header(advance_payment_amount),
                    'X-Has-Outstanding-Bill': 'true' if has_outstanding_bill else 'false',
                    'X-Outstanding-Bill-Amount': _overdue_statement_amount_header(outstanding_bill_amount),
                    'X-Has-Matching-Journal-Entry': 'true' if has_matching_journal_entry else 'false',
                    'X-Matching-Journal-Entry-Amount': _overdue_statement_amount_header(matching_journal_entry_amount),
                    'Access-Control-Expose-Headers': (
                        'Content-Disposition, X-Has-Overdue-Entries, X-Overdue-Amount, '
                        'X-Overdue-Transaction-Count, X-Has-Advance-Payment, X-Advance-Payment-Amount, '
                        'X-Has-Outstanding-Bill, X-Outstanding-Bill-Amount, '
                        'X-Has-Matching-Journal-Entry, X-Matching-Journal-Entry-Amount'
                    ),
                },
            )
        except Exception:
            error_logger.exception('Failed to generate client overdue statement PDF for partner_id=%s', partner_id)
            return {'code': 1, 'status': False, 'message': 'Unable to generate overdue statement PDF.'}
    return {'code': 1, 'status': False, 'message': result.get('message', 'Unable to retrieve overdue invoices.')}


@router.post(
    '/get-client-overdue-adjustments',
    tags=["Mobile Users"],
    summary="Get Client Overdue Adjustments",
    description="Returns the advance payments and outstanding bills available to adjust against a partner's overdue invoices.",
)
@log_api_activity("PartnerLedger", "GetClientOverdueAdjustments")
@login_required
async def get_client_overdue_adjustments(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    payload = dict(request.state.payload or {})
    partner_id = payload.get('partner_id')
    if type(partner_id) is not int or partner_id <= 0:
        return {'code': 1, 'status': False, 'message': 'partner_id must be a positive integer.'}

    user_data = dictionary.get('data', {}) if isinstance(dictionary, dict) else {}
    if not (user_data.get('is_super_user') or user_data.get('client_manage_partner_ledger')):
        return {
            'code': 1,
            'status': False,
            'message': 'Access Denied.',
        }

    user_id = user_data.get('user_id')
    if type(user_id) is not int or user_id <= 0:
        return {'code': 1, 'status': False, 'message': 'Authenticated user is required to retrieve overdue invoices.'}

    fs_id = payload.get('industry_id') or user_data.get('industry_id')
    if type(fs_id) is not int or fs_id <= 0:
        return {'code': 1, 'status': False, 'message': 'industry_id must be a positive integer.'}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_client_overdue_statement($1)",
        params=[json.dumps({
            'user_id': user_id,
            'partner_id': partner_id,
            'industry_id': fs_id,
        })],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        statement_data = result['data']
        if statement_data.get('status') is False or statement_data.get('code') == 1:
            return statement_data

        return {
            'code': 0,
            'status': True,
            'data': _overdue_statement_adjustment_eligibility(statement_data),
        }
    return {'code': 1, 'status': False, 'message': result.get('message', 'Unable to retrieve overdue invoices.')}


@router.post(
    '/get-client-partners',
    tags=["Mobile Users"],
    summary="Get Client Partners",
    description="Returns unique customer and vendor partners for the selected Industries.",
)
@log_api_activity("PartnerLedger", "GetClientPartners")
@login_required
async def get_client_partners(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    payload = dict(request.state.payload or {})
    industry_ids = payload.get('industry_ids')
    if (
        not isinstance(industry_ids, list)
        or not industry_ids
        or any(type(station_id) is not int or station_id <= 0 for station_id in industry_ids)
    ):
        return {'code': 1, 'status': False, 'message': 'industry_ids must be a non-empty list of positive integer IDs.'}
    industry_ids = list(dict.fromkeys(industry_ids))

    result = await DatabaseHandler.execute_query(
        "CALL public.get_client_partners($1)",
        params=[json.dumps({'industry_ids': industry_ids})],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        return result['data']
    return {
        'code': 1,
        'status': False,
        'message': result.get('message', 'Unable to retrieve partners.'),
    }


@router.get(
    '/get-admin-partners',
    tags=["Mobile Users"],
    summary="Get Admin Partners",
    description="Returns admin customer and vendor partners.",
)
@log_api_activity("PartnerLedger", "GetAdminPartners")
@admin_login_required
async def get_admin_partners(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_admin_partners($1)",
        params=[json.dumps({})],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        return result['data']
    return {
        'code': 1,
        'status': False,
        'message': result.get('message', 'Unable to retrieve partners.'),
    }


@router.post(
    '/get-admin-partner-ledger',
    tags=["Tax Reports"],
    summary="Get Admin Partner Ledger",
    description="Returns customer and vendor ledger entries across all Admin transactions, optionally including drafts.",
)
@log_api_activity("PartnerLedger", "GetAdminPartnerLedger")
@admin_login_required
async def get_admin_partner_ledger(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = request.state.payload or {}
    start_date = payload.get('start_date')
    end_date = payload.get('end_date')
    account_types = payload.get('account_types')
    account_classifications = payload.get('account_classifications')
    partner_ids = payload.get('partner_ids')
    include_draft = payload.get('include_draft', False)

    if not isinstance(include_draft, bool):
        return {'code': 1, 'status': False, 'message': 'include_draft must be a boolean.'}
    if partner_ids is not None and (
        not isinstance(partner_ids, list)
        or any(type(partner_id) is not int or partner_id <= 0 for partner_id in partner_ids)
    ):
        return {'code': 1, 'status': False, 'message': 'partner_ids must be a list of positive partner IDs.'}
    if account_types is not None and (
        not isinstance(account_types, list)
        or any(
            not isinstance(account_type, str)
            or account_type.strip().lower() not in {'receivable', 'payable'}
            for account_type in account_types
        )
    ):
        return {'code': 1, 'status': False, 'message': 'account_types must contain only receivable and payable.'}
    if account_classifications is not None and (
        not isinstance(account_classifications, list)
        or any(
            not isinstance(account_classification, str)
            or account_classification.strip().lower() not in {
                'receivable',
                'non_trade_receivable',
                'payable',
                'non_trade_payable',
            }
            for account_classification in account_classifications
        )
    ):
        return {
            'code': 1,
            'status': False,
            'message': 'account_classifications must be a list containing only receivable, non_trade_receivable, payable, and non_trade_payable.',
        }
    if (start_date is None) != (end_date is None):
        return {'code': 1, 'status': False, 'message': 'Both start_date and end_date are required when filtering by date.'}
    if start_date is not None and end_date is not None:
        date_pattern = r'^\d{4}-\d{2}-\d{2}$'
        if (
            not isinstance(start_date, str)
            or not re.fullmatch(date_pattern, start_date)
            or not isinstance(end_date, str)
            or not re.fullmatch(date_pattern, end_date)
        ):
            return {'code': 1, 'status': False, 'message': 'start_date and end_date must use YYYY-MM-DD format.'}
        try:
            parsed_start_date = datetime.strptime(start_date, '%Y-%m-%d').date()
            parsed_end_date = datetime.strptime(end_date, '%Y-%m-%d').date()
        except ValueError:
            return {'code': 1, 'status': False, 'message': 'start_date and end_date must be valid calendar dates.'}
        if parsed_start_date > parsed_end_date:
            return {'code': 1, 'status': False, 'message': 'start_date cannot be greater than end_date.'}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_admin_partner_ledger($1)",
        params=[json.dumps(payload)],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        return result['data']
    return {
        'code': 1,
        'status': False,
        'message': result.get('message', 'Internal Server Error'),
    }



@router.post(
    '/download-admin-overdue-statement',
    tags=["Tax Reports"],
    summary="Download Admin Overdue Statement",
    description="Downloads the outstanding overdue statement PDF for an eligible Admin partner.",
    responses={status.HTTP_204_NO_CONTENT: {"description": "The partner has no overdue entries."}},
)
@log_api_activity("PartnerLedger", "DownloadAdminOverdueStatement")
@admin_login_required
async def download_admin_overdue_statement(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = dict(request.state.payload or {})
    partner_id = payload.get('partner_id')
    if type(partner_id) is not int or partner_id <= 0:
        return {'code': 1, 'status': False, 'message': 'partner_id must be a positive integer.'}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_admin_overdue_statement($1)",
        params=[json.dumps({'partner_id': partner_id})],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        statement_data = result['data']
        if statement_data.get('status') is False or statement_data.get('code') == 1:
            return statement_data

        documents = statement_data.get('data')
        if not isinstance(documents, list):
            return {'code': 1, 'status': False, 'message': 'Unable to retrieve overdue invoices.'}
        # Only positive receivable residuals are overdue receivable obligations.
        # Credit Journal Entries (negative residuals) are available adjustments and
        # must not net down the overdue amount before reconciliation.
        overdue_documents = [
            document
            for document in documents
            if isinstance(document, dict)
            and float(document.get('outstanding_amount') or 0) > 0
        ]
        if not overdue_documents:
            return Response(status_code=status.HTTP_204_NO_CONTENT)
        overdue_amount = sum(
            float(document.get('outstanding_amount') or 0) for document in overdue_documents
        )
        overdue_transaction_count = len(overdue_documents)

        adjustments = _overdue_statement_adjustment_eligibility(statement_data)
        has_advance_payment = adjustments['has_advance_payment']
        has_outstanding_bill = adjustments['has_outstanding_bill']
        advance_payment_amount = adjustments['advance_payment_amount']
        outstanding_bill_amount = adjustments['outstanding_bill_amount']
        has_matching_journal_entry = adjustments['has_matching_journal_entry']
        matching_journal_entry_amount = adjustments['matching_journal_entry_amount']

        try:
            # Import lazily because account_move imports the authentication decorators
            # from this module.
            from application.models.account_move import AccountMovePdfService

            pdf_bytes, filename = await AccountMovePdfService.generate_overdue_statement_pdf_bytes(
                statement_data,
                is_admin=True,
            )
            return Response(
                content=pdf_bytes,
                media_type='application/pdf',
                headers={
                    'Content-Disposition': f'attachment; filename="{filename}"',
                    'X-Has-Overdue-Entries': 'true',
                    'X-Overdue-Amount': _overdue_statement_amount_header(overdue_amount),
                    'X-Overdue-Transaction-Count': str(overdue_transaction_count),
                    'X-Has-Advance-Payment': 'true' if has_advance_payment else 'false',
                    'X-Advance-Payment-Amount': _overdue_statement_amount_header(advance_payment_amount),
                    'X-Has-Outstanding-Bill': 'true' if has_outstanding_bill else 'false',
                    'X-Outstanding-Bill-Amount': _overdue_statement_amount_header(outstanding_bill_amount),
                    'X-Has-Matching-Journal-Entry': 'true' if has_matching_journal_entry else 'false',
                    'X-Matching-Journal-Entry-Amount': _overdue_statement_amount_header(matching_journal_entry_amount),
                    'Access-Control-Expose-Headers': (
                        'Content-Disposition, X-Has-Overdue-Entries, X-Overdue-Amount, '
                        'X-Overdue-Transaction-Count, X-Has-Advance-Payment, X-Advance-Payment-Amount, '
                        'X-Has-Outstanding-Bill, X-Outstanding-Bill-Amount, '
                        'X-Has-Matching-Journal-Entry, X-Matching-Journal-Entry-Amount'
                    ),
                },
            )
        except Exception:
            error_logger.exception('Failed to generate admin overdue statement PDF for partner_id=%s', partner_id)
            return {'code': 1, 'status': False, 'message': 'Unable to generate overdue statement PDF.'}
    return {'code': 1, 'status': False, 'message': result.get('message', 'Unable to retrieve overdue invoices.')}


@router.post(
    '/get-admin-overdue-adjustments',
    tags=["Tax Reports"],
    summary="Get Admin Overdue Adjustments",
    description="Returns the advance payments and outstanding bills available to adjust against an Admin partner's overdue statement.",
)
@log_api_activity("PartnerLedger", "GetAdminOverdueAdjustments")
@admin_login_required
async def get_admin_overdue_adjustments(
    request: Request,
    dictionary: dict = Depends(get_auth_dictionary)
):
    if not (dictionary.get('data') or {}).get('admin_manage_subscription'):
        return {'code': 1, 'status': False, 'message': 'Access Denied.'}

    payload = dict(request.state.payload or {})
    partner_id = payload.get('partner_id')
    if type(partner_id) is not int or partner_id <= 0:
        return {'code': 1, 'status': False, 'message': 'partner_id must be a positive integer.'}

    result = await DatabaseHandler.execute_query(
        "CALL public.get_admin_overdue_statement($1)",
        params=[json.dumps({'partner_id': partner_id})],
    )
    if result.get('status') and isinstance(result.get('data'), dict):
        statement_data = result['data']
        if statement_data.get('status') is False or statement_data.get('code') == 1:
            return statement_data

        return {
            'code': 0,
            'status': True,
            'data': _overdue_statement_adjustment_eligibility(statement_data),
        }
    return {'code': 1, 'status': False, 'message': result.get('message', 'Unable to retrieve overdue invoices.')}


async def _invalidate_fs_mobile_user_caches(industry_id: int) -> None:
    """Clear cached FS user, customer, and vendor lists for this station when Cloakroom status changes."""
    try:
        for pattern in (
            f"*mobile_users_*fs_{industry_id}*",
            f"*customer*fs_{industry_id}*",
            f"*vendor*fs_{industry_id}*",
        ):
            keys = await cache.keys(pattern)
            if keys:
                await cache.delete(*keys)
    except Exception:
        pass


@router.post(
    '/send-cloakroom-workspace-invite',
    tags=["Users"],
    summary="Invite User, Customer, or Vendor to Cloakroom Workspace",
    description="Sends a Cloakroom workspace invitation for the active fuel station using its encrypted workspace API key.",
)
@log_api_activity("Users", "SendCloakroomWorkspaceInvite")
@login_required
async def send_cloakroom_workspace_invite(
    request: Request,
    body: dict = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    from services.cloakroom_service import send_cloakroom_workspace_invites

    data = getattr(request.state, "payload", None) or body or {}
    auth_data = dictionary.get("data") or {}
    entity_type = (data.get("entity_type") or "user").strip().lower()
    if entity_type not in ("user", "customer", "vendor"):
        return {"code": 1, "status": False, "message": "Invalid entity_type. Must be user, customer, or vendor."}

    if not (auth_data.get("is_super_user") or auth_data.get("client_invite_to_chat")):
        return {"code": 0, "status": True, "message": "Access Denied."}

    industry_id = auth_data.get("industry_id")
    if not industry_id:
        return {"code": 1, "status": False, "message": "No active fuel station selected."}

    # Enforce role rules:
    # - Customers & Vendors are always 'anonymous_member'
    # - Users may be 'member', 'manager', or 'owner' ('admin' is strictly disallowed)
    if entity_type in ("customer", "vendor"):
        role = "anonymous_member"
    else:
        role = (data.get("role") or "member").strip().lower()
        if role == "admin" or role not in ("member", "manager", "owner"):
            return {
                "code": 1,
                "status": False,
                "message": "Invalid Cloakroom role. Allowed roles for users are member, manager, or owner (admin is not allowed).",
            }

    raw_emails = data.get("emails")
    if isinstance(raw_emails, str):
        emails = [raw_emails.strip().lower()] if raw_emails.strip() else []
    elif isinstance(raw_emails, list):
        emails = [str(e).strip().lower() for e in raw_emails if str(e).strip()]
    else:
        single_email = (data.get("email") or "").strip().lower()
        emails = [single_email] if single_email else []

    if not emails:
        return {"code": 1, "status": False, "message": "A valid email address is required to send an invitation."}

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_workspace_id, cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    fs_row = fs_res.get("data") if fs_res.get("status") else None
    if not isinstance(fs_row, dict) or not fs_row.get("cloakroom_api_key"):
        return {
            "code": 1,
            "status": False,
            "message": "Cloakroom workspace is not provisioned for this fuel station yet.",
        }

    invite_res = await send_cloakroom_workspace_invites(
        workspace_api_key=fs_row["cloakroom_api_key"],
        emails=emails,
        role=role,
    )
    if not invite_res.get("status"):
        return {
            "code": 1,
            "status": False,
            "message": invite_res.get("message") or "Failed to send Cloakroom workspace invitation.",
            "data": invite_res.get("data"),
        }

    mobile_user_id = data.get("mobile_user_id")
    if mobile_user_id:
        await DatabaseHandler.execute_query(
            "UPDATE mobile_users SET is_cloakroom_invited = TRUE WHERE id = $1",
            params=[int(mobile_user_id)],
        )
    else:
        await DatabaseHandler.execute_query(
            "UPDATE mobile_users SET is_cloakroom_invited = TRUE WHERE LOWER(TRIM(email)) = ANY($1::text[])",
            params=[emails],
        )

    await _invalidate_fs_mobile_user_caches(int(industry_id))

    return {
        "code": 0,
        "status": True,
        "message": invite_res.get("message") or "Cloakroom workspace invitation sent successfully.",
        "data": invite_res.get("data"),
    }


@router.post(
    '/remove-cloakroom-workspace-member',
    tags=["Users"],
    summary="Remove User, Customer, or Vendor from Cloakroom Workspace",
    description="Removes a FS user/customer/vendor from the station's Cloakroom workspace and resets is_cloakroom_invited to false so they can be re-invited.",
)
@log_api_activity("Users", "RemoveCloakroomWorkspaceMember")
@login_required
async def remove_cloakroom_workspace_member_endpoint(
    request: Request,
    body: dict = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    from services.cloakroom_service import remove_cloakroom_workspace_member

    data = getattr(request.state, "payload", None) or body or {}
    auth_data = dictionary.get("data") or {}
    entity_type = (data.get("entity_type") or "user").strip().lower()
    if entity_type not in ("user", "customer", "vendor"):
        return {"code": 1, "status": False, "message": "Invalid entity_type. Must be user, customer, or vendor."}

    if not (auth_data.get("is_super_user") or auth_data.get("client_invite_to_chat")):
        return {"code": 1, "status": False, "message": "Access Denied."}

    industry_id = auth_data.get("industry_id")
    if not industry_id:
        return {"code": 1, "status": False, "message": "No active fuel station selected."}

    email = (data.get("email") or "").strip().lower()
    mobile_user_id = data.get("mobile_user_id")
    if not email and mobile_user_id:
        u_res = await DatabaseHandler.execute_query(
            "SELECT email FROM mobile_users WHERE id = $1 LIMIT 1",
            params=[int(mobile_user_id)],
        )
        u_row = u_res.get("data") if u_res.get("status") else None
        if isinstance(u_row, dict):
            email = (u_row.get("email") or "").strip().lower()
        elif isinstance(u_row, str):
            email = u_row.strip().lower()

    if not email:
        return {"code": 1, "status": False, "message": "A valid email address is required."}

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_workspace_id, cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    fs_row = fs_res.get("data") if fs_res.get("status") else None
    if not isinstance(fs_row, dict) or not fs_row.get("cloakroom_api_key"):
        return {
            "code": 1,
            "status": False,
            "message": "Cloakroom workspace is not provisioned for this fuel station yet.",
        }

    rm_res = await remove_cloakroom_workspace_member(
        workspace_api_key=fs_row["cloakroom_api_key"],
        email=email,
        actor_email=auth_data.get("email"),
    )
    if not rm_res.get("status"):
        return {
            "code": 1,
            "status": False,
            "message": rm_res.get("message") or "Failed to remove user from Cloakroom chat.",
            "data": rm_res.get("data"),
        }

    if mobile_user_id:
        await DatabaseHandler.execute_query(
            "UPDATE mobile_users SET is_cloakroom_invited = FALSE WHERE id = $1",
            params=[int(mobile_user_id)],
        )
    else:
        await DatabaseHandler.execute_query(
            "UPDATE mobile_users SET is_cloakroom_invited = FALSE WHERE LOWER(TRIM(email)) = $1",
            params=[email],
        )

    await _invalidate_fs_mobile_user_caches(int(industry_id))

    return {
        "code": 0,
        "status": True,
        "message": rm_res.get("message") or "User removed from Cloakroom chat.",
        "data": {"email": email, "is_cloakroom_invited": False},
    }


@router.post(
    '/toggle-cloakroom-member-active',
    tags=["Users"],
    summary="Activate or Deactivate User/Customer/Vendor Chat Workspace Access",
    description="Toggles a user/customer/vendor's active state in the station's Cloakroom workspace. Deactivated users cannot log into the workspace.",
)
@log_api_activity("Users", "ToggleCloakroomMemberActive")
@login_required
async def toggle_cloakroom_member_active_endpoint(
    request: Request,
    payload: dict = Body(...),
    dictionary: dict = Depends(get_auth_dictionary),
):
    from services.cloakroom_service import toggle_cloakroom_member_active

    auth_data = dictionary.get("data") or {}
    if not (auth_data.get("is_super_user") or auth_data.get("client_invite_to_chat")):
        return {"code": 1, "status": False, "message": "Access Denied. You do not have permission to manage Chat access."}

    industry_id = auth_data.get("industry_id")
    if not industry_id:
        return {"code": 1, "status": False, "message": "No active fuel station found in session."}

    mobile_user_id = payload.get("mobile_user_id")
    email = (payload.get("email") or "").strip().lower()
    is_active = bool(payload.get("is_active"))

    if not email and mobile_user_id:
        u_res = await DatabaseHandler.execute_query(
            "SELECT email FROM mobile_users WHERE id = $1 LIMIT 1",
            params=[int(mobile_user_id)],
        )
        u_data = u_res.get("data") if u_res.get("status") else None
        if isinstance(u_data, dict):
            email = (u_data.get("email") or "").strip().lower()
        elif isinstance(u_data, str):
            email = u_data.strip().lower()

    if not email:
        return {"code": 1, "status": False, "message": "A valid email address is required."}

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    fs_data = fs_res.get("data") if fs_res.get("status") else None
    workspace_api_key = (
        fs_data.get("cloakroom_api_key")
        if isinstance(fs_data, dict)
        else (fs_data if isinstance(fs_data, str) else None)
    )
    if not workspace_api_key or not isinstance(workspace_api_key, str):
        return {"code": 1, "status": False, "message": "Cloakroom workspace is not connected for this fuel station."}

    actor_email = None
    if auth_data.get("user_id"):
        a_res = await DatabaseHandler.execute_query(
            "SELECT email FROM mobile_users WHERE id = $1 LIMIT 1",
            params=[int(auth_data["user_id"])],
        )
        a_data = a_res.get("data") if a_res.get("status") else None
        if isinstance(a_data, dict):
            actor_email = (a_data.get("email") or "").strip().lower() or None
        elif isinstance(a_data, str):
            actor_email = a_data.strip().lower() or None

    res = await toggle_cloakroom_member_active(
        workspace_api_key=workspace_api_key,
        email=email,
        is_active=is_active,
        actor_email=actor_email,
    )
    if not res.get("status"):
        return {
            "code": 1,
            "status": False,
            "message": res.get("message") or "Failed to update Chat workspace status.",
            "data": res.get("data"),
        }

    await _invalidate_fs_mobile_user_caches(int(industry_id))

    # Record audit log for Chat Active / Deactive toggle
    try:
        from services.redis_cache_managment import invalidate_audit_logs_cache
        target_id = int(mobile_user_id) if mobile_user_id else 0
        target_name = email
        t_res = await DatabaseHandler.execute_query(
            "SELECT id, name FROM mobile_users WHERE LOWER(TRIM(email)) = $1 LIMIT 1",
            params=[email],
        )
        t_row = t_res.get("data") if t_res.get("status") else None
        if isinstance(t_row, dict):
            target_id = int(t_row.get("id") or target_id)
            target_name = (t_row.get("name") or email).strip()

        actor_name = actor_email
        if auth_data.get("user_id"):
            an_res = await DatabaseHandler.execute_query(
                "SELECT name FROM mobile_users WHERE id = $1 LIMIT 1",
                params=[int(auth_data["user_id"])],
            )
            an_data = an_res.get("data") if an_res.get("status") else None
            if isinstance(an_data, dict) and an_data.get("name"):
                actor_name = str(an_data["name"]).strip()
            elif isinstance(an_data, str) and an_data.strip():
                actor_name = an_data.strip()

        panel_type = "admin" if auth_data.get("is_super_user") else "client"
        ip_address = request.client.host if request.client else None
        changed_fields_json = json.dumps({"is_chat_active": {"old": not is_active, "new": is_active}})

        await DatabaseHandler.execute_query(
            """
            INSERT INTO audit_logs (
                model_id, record_id, record_label, action, panel_type,
                industry_id, actor_user_id, actor_name, actor_email,
                changed_fields, ip_address
            )
            VALUES (
                (SELECT id FROM models WHERE LOWER(TRIM(model_name)) = 'mobile_users' LIMIT 1),
                $1, $2, 'UPDATE', $3,
                $4, $5, $6, $7,
                $8::jsonb, $9
            )
            """,
            params=[
                target_id,
                target_name,
                panel_type,
                int(industry_id),
                int(auth_data["user_id"]) if auth_data.get("user_id") else None,
                actor_name,
                actor_email,
                changed_fields_json,
                ip_address,
            ],
        )
        await DatabaseHandler.execute_query(
            "SELECT pg_notify('audit_log_changed', $1)",
            params=[str(int(industry_id))],
        )
        await invalidate_audit_logs_cache(int(industry_id))
    except Exception as audit_exc:
        error_logger.warning(f"[TOGGLE_CHAT_AUDIT_ERROR] {audit_exc}")

    return {
        "code": 0,
        "status": True,
        "message": res.get("message") or ("User chat access activated." if is_active else "User chat access deactivated."),
        "data": {"email": email, "is_chat_active": is_active, "is_deactivated": not is_active},
    }


@router.post(
    '/sync-cloakroom-member-status',
    tags=["Users"],
    summary="Sync Cloakroom Member Status for FS Users",
    description="Checks Cloakroom workspace membership/pending invites for given emails and resets is_cloakroom_invited=FALSE for removed users.",
)
@log_api_activity("Users", "SyncCloakroomMemberStatus")
@login_required
async def sync_cloakroom_member_status(
    request: Request,
    body: dict = Body(default={}),
    dictionary: dict = Depends(get_auth_dictionary),
):
    from services.cloakroom_service import check_cloakroom_member_status

    data = getattr(request.state, "payload", None) or body or {}
    auth_data = dictionary.get("data") or {}
    industry_id = auth_data.get("industry_id")
    if not industry_id:
        return {"code": 1, "status": False, "message": "No active fuel station selected."}

    raw_emails = data.get("emails")
    if isinstance(raw_emails, str):
        emails = [raw_emails.strip().lower()] if raw_emails.strip() else []
    elif isinstance(raw_emails, list):
        emails = list({str(e).strip().lower() for e in raw_emails if str(e).strip()})
    else:
        single_email = (data.get("email") or "").strip().lower()
        emails = [single_email] if single_email else []

    if not emails:
        return {"code": 0, "status": True, "message": "No emails to sync.", "data": {"statuses": {}}}

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    fs_data = fs_res.get("data") if fs_res.get("status") else None
    workspace_api_key = (
        fs_data.get("cloakroom_api_key")
        if isinstance(fs_data, dict)
        else (fs_data if isinstance(fs_data, str) else None)
    )
    if not workspace_api_key or not isinstance(workspace_api_key, str):
        return {"code": 0, "status": True, "message": "Cloakroom not configured.", "data": {"statuses": {}}}

    check_res = await check_cloakroom_member_status(workspace_api_key, emails)
    if not check_res.get("status"):
        return {"code": 1, "status": False, "message": check_res.get("message") or "Status check failed."}

    statuses = (check_res.get("data") or {}).get("statuses") or {}
    to_enable = [em for em, st in statuses.items() if st.get("is_invited_or_connected")]
    to_disable = [em for em, st in statuses.items() if not st.get("is_invited_or_connected")]

    if to_enable:
        await DatabaseHandler.execute_query(
            "UPDATE mobile_users SET is_cloakroom_invited = TRUE WHERE LOWER(TRIM(email)) = ANY($1::text[]) AND COALESCE(is_cloakroom_invited, FALSE) = FALSE",
            params=[to_enable],
        )
    if to_disable:
        await DatabaseHandler.execute_query(
            "UPDATE mobile_users SET is_cloakroom_invited = FALSE WHERE LOWER(TRIM(email)) = ANY($1::text[]) AND COALESCE(is_cloakroom_invited, FALSE) = TRUE",
            params=[to_disable],
        )
    if to_enable or to_disable:
        await _invalidate_fs_mobile_user_caches(int(industry_id))

    return {
        "code": 0,
        "status": True,
        "message": "Cloakroom member statuses synced.",
        "data": {"statuses": statuses},
    }


@router.get(
    '/cloakroom-chat-context',
    tags=["Users"],
    summary="Get Chat Context for User, Customer, or Vendor",
    description="Checks whether both the logged-in FS user and target record are connected in Cloakroom and returns DM conversation & Socket.IO session details.",
)
@log_api_activity("Users", "GetCloakroomChatContext")
@login_required
async def get_cloakroom_chat_context_endpoint(
    request: Request,
    target_email: str,
    entity_type: str = "user",
    dictionary: dict = Depends(get_auth_dictionary),
):
    from services.cloakroom_service import get_cloakroom_chat_context

    auth_data = dictionary.get("data") or {}
    norm_entity = (entity_type or "user").strip().lower()
    if norm_entity not in ("user", "customer", "vendor"):
        return {"code": 1, "status": False, "message": "Invalid entity_type."}

    if not (auth_data.get("is_super_user") or auth_data.get("client_can_chat")):
        return {"code": 0, "status": True, "message": "Access Denied.", "data": {"is_target_connected": False, "is_sender_connected": False}}

    industry_id = auth_data.get("industry_id")
    sender_user_id = auth_data.get("user_id")
    if not industry_id or not sender_user_id:
        return {"code": 1, "status": False, "message": "No active fuel station or user session."}

    clean_target_email = (target_email or "").strip().lower()
    if not clean_target_email:
        return {"code": 1, "status": False, "message": "Target email is required."}

    sender_res = await DatabaseHandler.execute_query(
        "SELECT email FROM mobile_users WHERE id = $1 LIMIT 1",
        params=[int(sender_user_id)],
    )
    sender_email = (sender_res.get("data") or "").strip().lower() if isinstance(sender_res.get("data"), str) else ""
    if not sender_email:
        return {"code": 1, "status": False, "message": "Logged-in user email not found."}

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    workspace_api_key = fs_res.get("data") if fs_res.get("status") else None
    if not workspace_api_key or not isinstance(workspace_api_key, str):
        return {
            "code": 0,
            "status": True,
            "message": "Chat workspace is not active for this fuel station.",
            "data": {"is_target_connected": False, "is_sender_connected": False},
        }

    ctx_res = await get_cloakroom_chat_context(
        workspace_api_key=workspace_api_key,
        sender_email=sender_email,
        target_email=clean_target_email,
    )
    if not ctx_res.get("status"):
        return {"code": 1, "status": False, "message": ctx_res.get("message") or "Unable to fetch chat context."}

    return {
        "code": 0,
        "status": True,
        "message": ctx_res.get("message") or "Chat context fetched.",
        "data": ctx_res.get("data"),
    }


async def _sync_missing_cloakroom_avatars(workspace_api_key: str, missing_emails: list[str]) -> None:
    """Background-sync Industry user profile pics for Cloakroom workspace members missing avatars."""
    import asyncio
    from services.attachment_service import get_attachment
    from services.cloakroom_service import sync_cloakroom_member_avatars

    cleaned = [str(e).strip().lower() for e in (missing_emails or []) if str(e).strip()]
    if not cleaned:
        return
    try:
        rows_res = await DatabaseHandler.execute_query(
            """
            SELECT LOWER(TRIM(email)) AS email, profile_id
            FROM mobile_users
            WHERE LOWER(TRIM(email)) = ANY($1::TEXT[])
              AND profile_id IS NOT NULL
            """,
            params=[cleaned],
        )
        rows = rows_res.get("data") if rows_res.get("status") else None
        if isinstance(rows, dict):
            rows = [rows]
        if not isinstance(rows, list) or not rows:
            return

        async def _build_avatar_payload(row):
            email = row.get("email")
            profile_id = row.get("profile_id")
            if not email or not profile_id:
                return None
            try:
                att = await get_attachment(int(profile_id))
                if att and att.get("base64_content") and (att.get("content_type") or "").startswith("image/"):
                    return {
                        "email": email,
                        "avatar_file": att["base64_content"],
                        "avatar_filename": att.get("filename") or "avatar.jpg",
                        "avatar_mime_type": att["content_type"],
                    }
            except Exception:
                return None
            return None

        payload_items = [
            payload
            for payload in await asyncio.gather(*(_build_avatar_payload(row) for row in rows))
            if payload
        ]

        if payload_items:
            await sync_cloakroom_member_avatars(workspace_api_key, payload_items)
    except Exception:
        pass


@router.get(
    '/cloakroom-workspace-session',
    tags=["Users"],
    summary="Get Cloakroom Workspace Session & Unread Count",
    description="Checks station Cloakroom activation and current user's workspace membership, returning an encrypted Cloakroom token, total unread count, and optional DM conversation ID.",
)
@log_api_activity("Users", "GetCloakroomWorkspaceSession")
@login_required
async def get_cloakroom_workspace_session_endpoint(
    request: Request,
    background_tasks: BackgroundTasks,
    target_email: Optional[str] = None,
    dictionary: dict = Depends(get_auth_dictionary),
):
    import asyncio
    from services.attachment_service import get_attachment
    from services.cloakroom_service import get_cloakroom_workspace_session

    auth_data = dictionary.get("data") or {}
    if not (auth_data.get("is_super_user") or auth_data.get("client_can_chat") or auth_data.get("client_invite_to_chat")):
        return {
            "code": 0,
            "status": True,
            "message": "Access Denied.",
            "data": {"is_station_enabled": False, "is_connected": False},
        }

    industry_id = auth_data.get("industry_id")
    sender_user_id = auth_data.get("user_id")
    if not industry_id or not sender_user_id:
        return {"code": 1, "status": False, "message": "No active fuel station or user session."}

    fs_res = await DatabaseHandler.execute_query(
        "SELECT cloakroom_api_key FROM industry WHERE id = $1 LIMIT 1",
        params=[int(industry_id)],
    )
    workspace_api_key = fs_res.get("data") if fs_res.get("status") else None
    if not workspace_api_key or not isinstance(workspace_api_key, str):
        return {
            "code": 0,
            "status": True,
            "message": "Chat workspace is not active for this fuel station.",
            "data": {"is_station_enabled": False, "is_connected": False, "total_unread_count": 0},
        }

    sender_res = await DatabaseHandler.execute_query(
        "SELECT email, profile_id FROM mobile_users WHERE id = $1 LIMIT 1",
        params=[int(sender_user_id)],
    )
    sender_row = sender_res.get("data") if sender_res.get("status") else None
    if isinstance(sender_row, dict):
        sender_email = (sender_row.get("email") or "").strip().lower()
        sender_profile_id = sender_row.get("profile_id")
    elif isinstance(sender_row, str):
        sender_email = sender_row.strip().lower()
        sender_profile_id = None
    else:
        sender_email = ""
        sender_profile_id = None
    if not sender_email:
        return {"code": 1, "status": False, "message": "Logged-in user email not found."}

    user_avatar_file = None
    user_avatar_filename = None
    user_avatar_mime_type = None
    if sender_profile_id:
        try:
            att = await get_attachment(int(sender_profile_id))
            if att and att.get("base64_content") and (att.get("content_type") or "").startswith("image/"):
                user_avatar_file = att["base64_content"]
                user_avatar_filename = att.get("filename")
                user_avatar_mime_type = att["content_type"]
        except Exception:
            pass

    clean_target_email = (target_email or "").strip().lower() or None
    sess_res = await get_cloakroom_workspace_session(
        workspace_api_key=workspace_api_key,
        user_email=sender_email,
        target_email=clean_target_email,
        user_avatar_file=user_avatar_file,
        user_avatar_filename=user_avatar_filename,
        user_avatar_mime_type=user_avatar_mime_type,
    )
    if not sess_res.get("status"):
        return {"code": 1, "status": False, "message": sess_res.get("message") or "Unable to initialize Cloakroom workspace session."}

    data = sess_res.get("data") or {}
    missing_avatar_emails = data.pop("missing_avatar_emails", None) or []
    if missing_avatar_emails:
        background_tasks.add_task(_sync_missing_cloakroom_avatars, workspace_api_key, missing_avatar_emails)
    data["is_station_enabled"] = True
    return {
        "code": 0,
        "status": True,
        "message": sess_res.get("message") or "Workspace session fetched.",
        "data": data,
    }


# Browser admin authentication helpers retained for the Nexora adapter.

async def authenticate_user(data: dict) -> dict:
    response = {'code': 0, 'status': True}

    if not isinstance(data, dict):
        return {'code': 1, 'status': False, 'message': 'Invalid request payload.'}

    if data.get('turnstile_token') and not await verify_turnstile(data.get('turnstile_token')):
        response.update({
            'code': 1,
            'message': 'Invalid captcha.',
            'status': False
        })
        return response

    if data.get('password'):
        # --- EMAIL / PASSWORD LOGIN FLOW ---
        try:
            data['email'] = decrypt_data(data['email'])
            data['password'] = decrypt_data(data['password'])
        except (ValueError, TypeError, Exception):
            response.update({
                'code': 1,
                'status': False,
                'message': 'Invalid encrypted email or password.'
            })
            return response

        data['email'] = data['email'].lower()
        res = await DatabaseHandler.execute_query("CALL public.login_user($1)", params=[json.dumps(data or {})])
        if res.get('status') and isinstance(res.get('data'), dict) and 'message' not in res['data']:
            if verify_password(data['password'], res['data']['password']):
                pwd_context = get_crypt_context()
                if pwd_context.needs_update(res['data']['password']):
                    new_hash = pwd_context.hash(data['password'])
                    user_id_val = res['data'].get('user_id')
                    await DatabaseHandler.execute_query(
                        "CALL public.update_user_password($1)",
                        params=[json.dumps({'password': new_hash, 'user_id': user_id_val})]
                    )
                if res['data'].get('two_factor_authentication'):
                    response.update({
                                    '2fa': res['data'].get('two_factor_authentication'),
                                    'type': res['data'].get('type'),
                                    'id': res['data'].get('user_id')
                                })
                    return response

                token = generate_random_string()
                exp_days = ProjectConfig.get('login_token_expiration_duration')
                user_id_val = res['data'].get('user_id')
                token_data = {
                    'token': token,
                    'exp_date': (datetime.now(timezone.utc) + timedelta(days=exp_days)).isoformat(),
                    'customer_id': user_id_val,
                    'user_id': user_id_val
                }
                result = await DatabaseHandler.execute_query("CALL public.create_login_token($1)", params=[json.dumps(token_data or {})])
                if result.get('status'):
                    response.update({
                        'message': 'Logged In Successfully!',
                        '2fa': res['data'].get('two_factor_authentication'),
                        'type': res['data'].get('type'),
                        'name': encrypt_data(res['data'].get('name')),
                        'email': encrypt_data(res['data'].get('email')),
                        'login_token': encrypt_data(token),
                        'role': res['data'].get('role'),
                        'id': user_id_val
                    })
                else:
                    response.update({'code': 1, 'status': False})
            else:
                response.update({
                    'code': 1,
                    'message': 'Invalid password.',
                    'status': False
                })
        else:
            msg = res.get('data', {}).get('message', 'Authentication failed.') if isinstance(res.get('data'), dict) else 'Authentication failed.'
            response.update({
                'code': 1,
                'message': msg,
                'status': False
            })

    elif data.get('auth_token'):
        # --- GOOGLE OAUTH LOGIN FLOW ---

        try:
            g_auth_token = decrypt_data(data.get('auth_token'))
        except (ValueError, TypeError, Exception):
            response.update({
                'code': 1,
                'status': False,
                'message': 'Invalid encrypted auth token'
            })
            return response

        g = await verify_google_id_token(g_auth_token)
        error_logger.error(f"Google response: {g}")
        if not g.get("is_valid"):
            return {'message': 'Authentication failed.'}, 401

        if data.get('email'):
            try:
                email_val = decrypt_data(data['email'])
            except Exception:
                response.update({
                                'code': 1,
                                'status': False,
                                'message': 'Invalid encrypted auth token'
                            })
                return response

        if not email_val:
            email_val = g.get('google_email')

        if not email_val:
            response.update({
                'code': 1,
                'message': 'Authentication failed.',
                'status': False
            })
            return response

        data['email'] = email_val.lower()
        data['auth_token'] = g_auth_token
        res = await DatabaseHandler.execute_query("CALL public.login_user($1)", params=[json.dumps(data or {})])
        if res.get('status') and isinstance(res.get('data'), dict) and 'message' not in res['data']:
            token = generate_random_string()
            exp_days = ProjectConfig.get('login_token_expiration_duration')
            user_id_val = res['data'].get('user_id')
            token_data = {
                'token': token,
                'exp_date': (datetime.now(timezone.utc) + timedelta(days=exp_days)).isoformat(),
                'user_id': user_id_val
            }
            result = await DatabaseHandler.execute_query("CALL public.create_login_token($1)", params=[json.dumps(token_data or {})])
            if result.get('status'):
                response.update({
                                'message': 'Logged In Successfully!',
                                '2fa': False,
                                'type': res['data'].get('type'),
                                'name': encrypt_data(res['data'].get('name')),
                                'email': encrypt_data(res['data'].get('email')),
                                'login_token': encrypt_data(token),
                                'role': res['data'].get('role')
                            })
            else:
                response.update({'code': 1, 'status': False})
        else:
            msg = res.get('data', {}).get('message', 'Authentication failed.') if isinstance(res.get('data'), dict) else 'Authentication failed.'
            response.update({
                'code': 1,
                'message': msg,
                'status': False
            })

    else:
        response.update({
            'code': 1,
            'status': False,
            'message': 'Email and password or Google auth token required.'
        })

    return response


async def setup_admin_factor(data: dict) -> dict:
    response = {'code': 0, 'message': None, 'status': True}

    secret_key = AuthenticationService.generate_secret_key()
    data['secret_key'] = secret_key
    email_res = await DatabaseHandler.execute_query("CALL public.get_user_email($1)", params=[json.dumps(data or {})])

    if not email_res['status']:
        response.update({
            'code': 1,
            'message': 'Internal Server Error',
            'status': False
        })
        return response

    email = email_res['data'].get('email')

    res = await DatabaseHandler.execute_query("CALL public.admin_set_secret_key($1)", params=[json.dumps(data or {})])
    if 'message' not in res['data'].keys():
        otp = str(random.randint(100000, 999999))
        token = generate_random_string()
        generated_at = datetime.now(timezone.utc)
        expired_at = generated_at + timedelta(minutes=ProjectConfig.get('2fa_otp_expiration_duration'))
        resend = generated_at + timedelta(seconds=ProjectConfig.get('resend_otp_duration'))

        data = {
            'otp': otp,
            'token': token,
            'generated_at': generated_at.isoformat(),
            'expired_at': expired_at.isoformat(),
            'resend' : resend.isoformat()
        }

        res = await DatabaseHandler.execute_query("CALL public.store_otp_column_values($1)", params=[json.dumps(data or {})])

        qr_code_base64 = AuthenticationService.generate_qr_code(secret_key, email)

        await EmailHandler.send_email(
            recipient_email=email,
            subject="Two-Factor Authentication",
            content={"otp": otp},
            template_name="email_verification_otp.html"
        )

        response.update({
            "message": "Scan this QR code in your authenticator app",
            "qr_code": qr_code_base64,
            "secret_key": secret_key,
            "token": token,
            "timer": ProjectConfig.get('2fa_otp_expiration_duration')
        })
    else:
        response.update({'code': 1, 'message': 'Internal Server Error', 'status': False})

    return response


async def verify_admin_factor(data: dict) -> dict:
    response = {'code': 0, 'message': None, 'status': True}
    otp = data.get('auth_otp')
    res = await DatabaseHandler.execute_query("CALL public.admin_get_secret_key($1)", params=[json.dumps(data or {})])
    if 'message' not in res['data'].keys():
        secret_key = res['data']['secret_key']
        if AuthenticationService.verify_otp(secret_key, otp):
            if data['activate']:
                time_str = data['time']
                if time_str.endswith('Z'):
                    time_str = time_str[:-1] + '+00:00'
                data['exp_time'] = (datetime.fromisoformat(time_str) - timedelta(days=1)).isoformat()
                res_otp = await DatabaseHandler.execute_query("CALL public.verify_otp_delete_expired($1)", params=[json.dumps(data or {})])
                if not res_otp['data']['success']:
                    response.update({
                        'code': 1,
                        'message': res_otp['data']['message'],
                        'status': False
                    })
                    return response

                status = await DatabaseHandler.execute_query("CALL public.admin_activation_2fa($1)", params=[json.dumps(data or {})])
                if not status['status']:
                    response.update({
                        'code': 1,
                        'status': False
                    })
                    return response
            token = generate_random_string()
            data_token = {'token': token, 'exp_date': (datetime.now(timezone.utc) + timedelta(days=ProjectConfig.get('login_token_expiration_duration'))).isoformat(), 'user_id': data['user_id']}
            result = await DatabaseHandler.execute_query("CALL public.create_login_token($1)", params=[json.dumps(data_token or {})])
            if result.get('data'):
                if not 'message' in result['data'].keys():
                    response.update({
                        'message': 'Log in successfully!',
                        'name': encrypt_data(result['data']['name'] if result['data'] else None),
                        'email': encrypt_data(result['data']['email'] if result['data'] else None),
                        'login_token': encrypt_data(token)
                    })
                else:
                    response.update({
                        'code': 1,
                        'message': result['data']['message'],
                        'status': False
                    })
                return response
        else:
            response.update({'code': 1, 'message': 'Invalid 2FA OTP', 'status': False})
            return response
    else:
        response.update({'code': 1, 'message': res['data']['message'], 'status': False})
        return response

    return response


async def send_reset_link(data: dict, background_tasks: BackgroundTasks) -> dict:
    response = {"code": 0, "status": True}
    if data.get('turnstile_token') and not await verify_turnstile(data.get('turnstile_token')):

        response.update({
            'code': 1,
            'message': 'Invalid captcha.',
            'status': False
        })
        return response

    try:
        data['email'] = decrypt_data(data.get('email'))
    except:
        response.update({
                    'code': 1,
                    'status': False
                })
        return response

    email = data.get('email', '').strip().lower()
    if not is_valid_email(email):
        return {
            'code': 1,
            'status': False,
            'message': 'Invalid Email.'
        }

    token = generate_random_string()
    data['email'] = email
    data['token'] = token
    base_url = data.get('url', '')
    url = f"{base_url}&token={token}" if base_url else token

    res = await DatabaseHandler.execute_query("CALL public.set_forgot_pwd_token($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res['data'] if isinstance(res['data'], dict) else {}
        if res_data.get('status') is not False and "message" not in res_data:
            first_name = res_data.get('first_name', '')
            background_tasks.add_task(
                EmailHandler.send_email,
                recipient_email=email,
                subject="Password Reset Request for Your Account",
                content={"url": url, "name": first_name},
                template_name="forgot_password.html"
            )
            response['message'] = "Reset password link sent"
            response['token'] = token
        else:
            response.update({
                'code': 1,
                'status': False,
                'message': res_data.get('message', 'Invalid Email.')
            })
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Invalid Email.')
        })
    return response


async def change_password(data: dict) -> dict:
    response = {"code": 0, "status": True}

    if not await verify_turnstile(data.get('turnstile_token')):
        response.update({
            'code': 1,
            'message': 'Invalid captcha.',
            'status': False
        })
        return response

    try:
        data['password'] = decrypt_data(data.get('password'))
        data['confirm_password'] = decrypt_data(data.get('confirm_password'))
    except:
        response.update({
                    'code': 1,
                    'status': False
                })
        return response


    if data.get('password') != data.get('confirm_password'):
        return {
            'code': 1,
            'status': False,
            'message': 'The password did not match.'
        }

    res = await DatabaseHandler.execute_query("CALL public.reset_password($1)", params=[json.dumps(data or {})])
    if res.get('status') and res.get('data'):
        res_data = res['data'] if isinstance(res['data'], dict) else {}
        if res_data.get('status') is False or (res_data.get('code') and res_data.get('code') != 0):
            response.update({
                'code': 1,
                'status': False,
                'message': res_data.get('message', 'Operation failed.')
            })
        else:
            response['message'] = res_data.get('message', 'Password Updated Successfully.')
    else:
        response.update({
            'code': 1,
            'status': False,
            'message': res.get('message', 'Operation failed.')
        })
    return response

