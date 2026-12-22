from fastapi import Body, Request, Depends

from fastapi import Response, status

from services.log_service import log_api_activity

from services.db_service import DatabaseHandler

from services.redis_cache_managment import cache, CACHE_DEFAULT_TIMEOUT

from application.schemas.request.mobile_users import CreateVendorRequest, GetVendorListRequest, GetVendorDropdownListRequest

import json

import re

from datetime import datetime

from config import ProjectConfig, filestore_url

from services.attachment_service import save_attachment

from fastapi import APIRouter

from application.models.mobile_users import admin_login_required, get_auth_dictionary, apply_pagination_filter

import logging

router = APIRouter()

error_logger = logging.getLogger("uvicorn.error")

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
    # station selected in the header dropdown (/change-fuel-station stores that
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
