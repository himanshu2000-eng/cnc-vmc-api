from typing import Optional
from fastapi import APIRouter, Body, Request, Depends, BackgroundTasks
from fastapi import Response, status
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
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String, DateTime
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
from sqlalchemy import Boolean, Column, ForeignKey, Integer, String, DateTime, Float, Date
from application import Base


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
    authorize_token = Column(String, nullable=True)
    token_expiry = Column(DateTime, nullable=True)
    country_id = Column(Integer, ForeignKey("industry_country_master.id"), nullable=True)
    state_id = Column(Integer, ForeignKey("industry_state_master.id"), nullable=True)
    city_id = Column(Integer, ForeignKey("industry_city_master.id"), nullable=True)
    street = Column(String, nullable=True)
    user_role_id = Column(Integer, ForeignKey("user_role.id"), nullable=True)
    auto_assign_industry = Column(Boolean, nullable=True, default=False)
    website = Column(String)
    two_factor_authentication = Column(Boolean, nullable=True)
    secret_key = Column(String, nullable=True)
    is_dealer = Column(Boolean, nullable=True, default=False)
    profile_id = Column(
        Integer,
        ForeignKey("attachments.id"),
        nullable=True
    )

    # Reporting & Branding Configuration Fields
    reporting_company_name = Column(String, nullable=True)
    reporting_phone = Column(String, nullable=True)
    reporting_email = Column(String, nullable=True)
    reporting_gst_number = Column(String, nullable=True)
    reporting_vat_number = Column(String, nullable=True)
    reporting_cin_number = Column(String, nullable=True)
    reporting_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_watermark_logo_id = Column(Integer, ForeignKey("attachments.id"), nullable=True)
    reporting_theme_color = Column(String, nullable=True, default="#094E90")
    reporting_street = Column(String, nullable=True)
    reporting_city_id = Column(Integer, ForeignKey("industry_city_master.id"), nullable=True)
    reporting_state_id = Column(Integer, ForeignKey("industry_state_master.id"), nullable=True)
    reporting_country_id = Column(Integer, ForeignKey("industry_country_master.id"), nullable=True)
    reporting_pincode = Column(String, nullable=True)
    reporting_label_color = Column(String, nullable=True, default="#0f172a")
    reporting_value_color = Column(String, nullable=True, default="#212529")
    reporting_table_header_color = Column(String, nullable=True, default="#ffffff")

    # Platform accounting fields.
    is_fuel_customer = Column(Boolean, nullable=True, default=False)
    is_default_customer = Column(Boolean, nullable=True, default=False)
    is_fuel_vendor = Column(Boolean, nullable=True, default=False)
    credit_limit = Column(Float, nullable=True, default=0.0)
    apply_credit = Column(Boolean, nullable=True, default=False)
    account_receivable_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    account_payable_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_sales_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_purchase_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_receivable_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_payable_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_tax_received_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_account_tax_paid_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_payment_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_inventory_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    default_cogs_account_id = Column(Integer, ForeignKey('account_account.id'), nullable=True)
    vat_start_date = Column(Date, nullable=True)
    vat_payment_partner_id = Column(Integer, ForeignKey('mobile_users.id'), nullable=True)
    vat_period_type = Column(String, nullable=True, default='monthly')
    vat_filing_deadline_days = Column(Integer, nullable=True, default=20)
    gst_start_date = Column(Date, nullable=True)
    gst_payment_partner_id = Column(Integer, ForeignKey('mobile_users.id'), nullable=True)
    gst_period_type = Column(String, nullable=True, default='monthly')
    gst_filing_deadline_days = Column(Integer, nullable=True, default=20)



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
    return await authenticate_user(request.state.payload)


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
    return await setup_admin_factor(request.state.payload)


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
    return await verify_admin_factor(request.state.payload)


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
    description="Endpoint for creating a new mobile user in the system with associated details like role, industry, address, and status flags.",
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
    return await send_reset_link(request.state.payload, background_tasks)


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
    return await change_password(request.state.payload)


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
    summary="Get industry List",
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
                        'message': res_data.get('message', 'Failed to switch industry.')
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
    description="Endpoint for creating a new customer (Client type) in the system with associated details like name, email, mobile number, industry, address, and status flag.",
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





@router.get(
    '/get-my-profile',
    tags=["Mobile Users"],
    summary="Get My Profile",
    description="Retrieves the logged-in mobile user's profile and their associated industrys."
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

