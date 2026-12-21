# Phase 1 — Industry ERP Admin Backend Migration Report

## 1. Migrated Modules and Files

**Destination Directory:** `/home/pc-1/workspace/industry-full-stack/cnc-vmc-api/`

### Core Entrypoints & Configuration
- `application/api.py` — FastAPI application setup (`Industry ERP Admin API`), lifespan pool & Redis listener management, and Admin Panel router registration.
- `application/__init__.py` — SQLAlchemy `Base` and ordered model loader for Admin Panel tables.
- `application/api_documentation.py` — Role-filtered OpenAPI / ReDoc documentation router (`Industry ERP Admin API - ReDoc`).
- `config.py` — Environment-driven configuration (`DATABASE_URL`, `TEST_DATABASE_URL`, `CACHE_REDIS_URL`, `ENCRYPTION_KEY`, `STORAGE_TYPE`, `MailConfig`, etc.) with no production secrets.
- `.env.example` — Template environment file for independent deployment.
- `init_db.py` — Independent database initializer (creates SQLAlchemy tables, loads all PostgreSQL stored procedures, seeds baseline master data and initial Super Admin account).
- `alembic.ini`, `env.py`, `script.py.mako` — Alembic migration scaffolding.
- `requirements.txt`, `pytest.ini`, `uvicorn_log_config.yaml`, `.gitignore`.

### Shared Services & Utilities
- `services/db_service.py` — `asyncpg` connection pool, transaction context manager, and audit session config (`app.audit_industry_id`).
- `services/audit_context.py` — Per-request `AuditContext` with `industry_id`.
- `services/redis_cache_managment.py` — Redis cache client and audit log cache invalidation (`ind_{industry_id}`).
- `services/attachment_service.py`, `services/crypto_service.py`, `services/hash_service.py`, `services/two_factor_authentication_service.py`, `services/mail_service.py`, `services/cloudflare_turnstile_service.py`, `services/ip_filter_service.py`, `services/log_service.py`, `services/garbage_collector.py`.
- `utils/db_utils.py`.
- `application/templates/index.html` and `application/templates/email_templates/` (`base_email.html`, `admin_invitation.html`, `2fa_activation.html`, `email_verification_otp.html`, `forgot_password.html`, `generic_notification.html`, `test_email.html`).

### Admin Panel Models, Schemas & Stored Procedures
- **Auth, Users & Roles:** `mobile_users` (`models`, `schemas/request`, `stored_procedures`), `mobile_users_industry_rel`, `user_role`, `user_type`, `login_token`, `otp_verification`, `models`.
- **Industry & Geo Masters:** `industry`, `industry_country_master`, `industry_state_master`, `industry_city_master`.
- **Subscriptions, Plans & Payments:** `subscriptions`, `subscriptions_line`, `subscriptions_status_master`, `subscription_payment`, `product_product` (subscription plans / system products), `payment_type` (admin payment types & master).
- **System Config, Notifications & Audit:** `settings`, `admin_attachments`, `admin_outgoing_mail_server`, `email_template`, `audit_logs`, `extra_api`.

---

## 2. Domain Renaming Summary

| Original Reference | Migrated Industry ERP Reference |
| --- | --- |
| `fuel_station` | `industry` |
| `fuel_stations` | `industries` |
| `FuelStation` / `Fuel Station` | `Industry` |
| `fuel_station_id` | `industry_id` |
| `mobile_users_fuel_station_rel` | `mobile_users_industry_rel` |
| `fuelstation_country_master` | `industry_country_master` |
| `fuelstation_state_master` | `industry_state_master` |
| `fuelstation_city_master` | `industry_city_master` |
| `app.audit_fuel_station_id` | `app.audit_industry_id` |
| `Fuel Station API` | `Industry ERP Admin API` |

---

## 3. Database Schema Changes

- **`industry` table (replaces `fuel_station`):**
  - Added `industry_type` (`manufacturing`, `service`, `hybrid`), `email`, `phone`, `website`, `gst_number`, `vat_number`, `cin_number`, `pincode`, `country_id`, `is_active`, `created_at`.
  - Retained `street`, `city_id`, `state_id`, `profile_id`, and `override_reporting` / `reporting_*` branding fields.
  - Removed fuel-specific and excluded fields: `fuel_company_id`, `debit_invoice_code`, `daily_invoice_code`, `browser_*`, `day_start_time`, `vat_*`, `default_*_account_id`, `cloakroom_workspace_id`, `cloakroom_api_key`.
- **`mobile_users` table:**
  - Updated `fuel_station_id` -> `industry_id`, `auto_assign_fuelstation` -> `auto_assign_industry`, and geo FKs to `industry_*_master`.
  - Removed fuel/accounting/cloakroom columns (`is_fuel_customer`, `is_default_customer`, `is_fuel_vendor`, `credit_limit`, `apply_credit`, `account_receivable_id`, `account_payable_id`, `default_*_account_id`, `vat_*`, `gst_*`, `is_cloakroom_invited`).
- **`product_product` table (Subscription Plans):**
  - Added `billing_cycle`, `max_users`, `description`, `is_active`; removed fuel-specific and accounting FK columns (`is_fuel`, `is_cng`, `fuel_station_id`, `unit_id`, `income_account_id`, `expense_account_id`, `inventory_account_id`, `average_cost`, `inventory_value`, `cost_method`).
- **`subscription_payment` table (New):**
  - Tracks subscription payments (`subscription_id`, `industry_id`, `payment_type_id`, `amount`, `currency`, `transaction_reference`, `payment_date`, `status`, `notes`, `created_by`, `created_at`) independently of excluded Accounting modules.
- **`subscriptions`, `user_role`, `payment_type`, `settings`, `attachments`, `audit_logs`:**
  - Updated `fuel_station_id` -> `industry_id` and removed excluded Accounting/Fuel/Cloakroom foreign keys.

---

## 4. Available Admin Panel APIs

- **Health:** `GET /`
- **Authentication & 2FA:** `POST /login-user`, `POST /admin-send-otp`, `POST /admin-setup-2fa`, `POST /admin-verify-2fa`, `POST /admin-deactivate-2fa`, `POST /reset-login-otp`, `POST /send-forgot-password-link`, `POST /reset-password`, `GET /get-access-rights`, `GET /get-my-profile`, `POST /update-my-profile`
- **Admin Users, Dealers & Roles:** `POST /create-user`, `POST /update-user`, `GET /delete-user/{rec_id}`, `POST /get-user-list`, `POST /create-customer`, `POST /get-customer-list`, `GET /get-mobile-user-form/{rec_id}`, `POST /admin-update-mobile-user-profile/{user_id}`, `GET /get-access-industry-list`, `POST /change-industry`, `POST /create-user-role`, `POST /update-user-role`, `GET /delete-user-role/{rec_id}`, `POST /get-user-role-list`, `GET /get-user-role-dropdown-list`
- **Tenant Access Mapping:** `POST /create-mobile-users-industry-rel`, `GET /delete-mobile-users-industry-rel/{rec_id}`, `POST /get-mobile-users-industry-rel-list`, `POST /get-industry-mobile-users-rel-list`
- **Industry Management:** `POST /create-industry`, `POST /update-industry`, `GET /delete-industry/{rec_id}`, `POST /get-industry-list`, `GET /get-industry-form/{rec_id}`, `POST /admin-update-industry-profile/{industry_id}`, `POST /get-industry-dropdown-list`, `POST /get-industry-reporting`, `POST /save-industry-reporting`
- **Geo Masters:** `/create-industry-country-master`, `/get-industry-country-master-list`, `/create-industry-state-master`, `/get-industry-state-master-list`, `/create-industry-city-master`, `/get-industry-city-master-list` (plus update/delete/dropdown routes)
- **Subscription Plans:** `POST /create-system-product` (`/create-subscription-plan`), `POST /update-system-product`, `GET /delete-system-product/{rec_id}`, `POST /get-system-product-form`, `POST /get-system-product-list`, `GET /get-service-product-dropdown-list`
- **Subscriptions & Lifecycle:** `POST /create-subscription`, `POST /update-subscription`, `GET /delete-subscription/{rec_id}`, `POST /get-subscription-list`, `GET /get-subscription-form/{rec_id}`, `GET /get-subscription-dropdown-list`, `GET /get-subscription-status-dropdown`, `POST /get-dealer-list`, `POST /set-subscription-draft`, `POST /set-subscription-active`, `POST /set-subscription-live`, `POST /renew-subscription`, `POST /set-subscription-expired`, `POST /set-subscription-cancelled`, `POST /create-subscription-line`, `POST /update-subscription-line`, `GET /delete-subscription-line/{rec_id}`, `POST /get-subscription-line-list`, `GET /get-subscription-line-form/{rec_id}`
- **Subscription Payments & Payment Types:** `POST /record-subscription-payment`, `POST /get-subscription-payment-list`, `GET /get-subscription-payment-form/{rec_id}`, `POST /update-subscription-payment-status`, `POST /create-admin-payment-type`, `POST /update-admin-payment-type`, `GET /delete-admin-payment-type/{rec_id}`, `POST /get-admin-payment-type-list`, `GET /get-admin-payment-type-dropdown`, `GET /get-payment-type-master-dropdown`
- **Dashboard Statistics:** `GET /admin-dashboard-stats`
- **System Config, Templates & Audit:** `GET /get-general-settings`, `GET /get-admin-reporting`, `POST /save-admin-reporting`, `GET /get-mail-server-settings`, `POST /update-settings-form`, `POST /get-admin-email-template`, `POST /save-admin-email-template`, `POST /audit-logs/list`

---

## 5. Removed Dependencies and Excluded Modules

- **Excluded Operational Fuel Modules:** `fuel_company`, `fuel_tank`, `fuel_machine_type`, `fuel_company_machine`, `dip_measurement`, `fuel_station_tank`, `fuel_station_machine_point`, `machine_nozzle`, `fuel_browser*`, `fuel_shift*`, `daily_operation*`, `fuelstation_daily_price`, `fuelstation_dip_measurement`, `fuelstation_tank_density`, `fuelstation_nozzle_reading`, `incoming_truck`, `fuelstation_layout*`, `fuelstation_nonrevenue*`, `fuel_station_product_stock*`, `fuel_units`, `denomination_master`, `customer_vehicle`, `dssr_report`, `sales_register_report`, `filler_shift_*`.
- **Excluded Accounting & Tax Modules:** `account_account`, `account_move*`, `account_payment*`, `account_tax*`, `account_type`, `account_full_reconcile`, `account_partial_reconcile`, `balance_sheet`, `profit_and_loss`, `trial_balance`, `general_ledger`, `day_book_report`, `cash_flow_statement`, `vat_*`, `tax_*`, `ledger_types`, and accounting cron jobs.
- **Excluded Integrations:** `services/cloakroom_service.py`, Cloakroom workspace/chat columns & routes, Twilio WhatsApp/SMS & Telegram credentials in `config.py`.

---

## 6. Test Results and Remaining Issues

- **Validation Suite:** `application/tests/test_admin_panel.py` executed against isolated PostgreSQL test DB (`industry_erp_test`).
- **Result:** `1 passed in 5.81s` (`test_admin_panel_end_to_end`).
  - Verified: App startup & `/` healthcheck, 401 rejection on unauthenticated requests, Super Admin login + 2FA setup & verification, Geo Masters CRUD, User Role & Admin User CRUD, Permission enforcement (`Access Denied.` for limited role), Industry CRUD (`manufacturing` -> `hybrid`), Subscription Plan CRUD, Subscription lifecycle (`draft` -> `active` -> `live` -> `renew`), Payment Type & Subscription Payment recording, Admin Dashboard Statistics (`/admin-dashboard-stats`), System Settings & Admin Email Templates, and Tenant Isolation (`mobile_users_industry_rel`).
- **Remaining Minor Items:**
  - `application/stored_procedures/audit_logs.sql` and `application/models/audit_logs.py` still contain unused legacy table names in their entity-lookup dictionaries (harmless unless querying audit logs for those non-existent tables); can be pruned in a cleanup pass if desired.

---

## 7. Backend Startup Instructions

```bash
cd /home/pc-1/workspace/industry-full-stack/cnc-vmc-api

# 1. Configure environment
cp .env.example .env
# Edit .env with your PostgreSQL and Redis credentials

# 2. Create virtual environment & install dependencies
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt

# 3. Initialize independent database & stored procedures
# (Ensure PostgreSQL databases 'industry_erp' and 'industry_erp_test' exist)
python init_db.py
# Default Super Admin seeded: admin@industryerp.local / Admin@123

# 4. Run the FastAPI server
uvicorn application.api:app --host 0.0.0.0 --port 8000 --reload

# 5. Run tests
pytest -v application/tests/test_admin_panel.py
```

