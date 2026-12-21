ALTER TABLE public.user_role
    ADD COLUMN IF NOT EXISTS client_invite_to_chat BOOLEAN DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS client_can_chat BOOLEAN DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS client_manage_vat_report BOOLEAN DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS client_manage_gst_report BOOLEAN DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS client_manage_partner_ledger BOOLEAN DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS client_manage_dssr_report BOOLEAN DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS client_manage_sales_register BOOLEAN DEFAULT FALSE;

UPDATE public.user_role
SET client_invite_to_chat = TRUE,
    client_can_chat = TRUE,
    client_manage_vat_report = TRUE,
    client_manage_gst_report = TRUE,
    client_manage_partner_ledger = TRUE,
    client_manage_dssr_report = TRUE,
    client_manage_sales_register = TRUE
WHERE LOWER(TRIM(name)) = 'owner'
  AND (
    client_invite_to_chat IS DISTINCT FROM TRUE
    OR client_can_chat IS DISTINCT FROM TRUE
    OR client_manage_vat_report IS DISTINCT FROM TRUE
    OR client_manage_gst_report IS DISTINCT FROM TRUE
    OR client_manage_partner_ledger IS DISTINCT FROM TRUE
    OR client_manage_dssr_report IS DISTINCT FROM TRUE
    OR client_manage_sales_register IS DISTINCT FROM TRUE
  );

DROP PROCEDURE IF EXISTS public.create_user_role;
CREATE OR REPLACE PROCEDURE public.create_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_admin_users BOOLEAN := COALESCE((local_result->>'admin_manage_users')::BOOLEAN, false);
    v_admin_roles BOOLEAN := COALESCE((local_result->>'admin_manage_roles')::BOOLEAN, false);
    v_admin_master BOOLEAN := COALESCE((local_result->>'admin_manage_master_data')::BOOLEAN, false);
    v_admin_sub BOOLEAN := COALESCE((local_result->>'admin_manage_subscription')::BOOLEAN, false);
    v_admin_settings BOOLEAN := COALESCE((local_result->>'admin_manage_settings')::BOOLEAN, false);
    
    v_client_users BOOLEAN := COALESCE((local_result->>'client_manage_users')::BOOLEAN, false);
    v_client_roles BOOLEAN := COALESCE((local_result->>'client_manage_roles')::BOOLEAN, false);
    v_client_operation BOOLEAN := COALESCE((local_result->>'client_manage_operation')::BOOLEAN, false);
    v_client_transaction BOOLEAN := COALESCE((local_result->>'client_manage_transaction')::BOOLEAN, false);
    v_client_customers BOOLEAN := COALESCE((local_result->>'client_manage_customers')::BOOLEAN, false);
    v_client_vendors BOOLEAN := COALESCE((local_result->>'client_manage_vendors')::BOOLEAN, false);

    admin_type_id INT;
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Role name is required.'
        );
        RETURN;
    END IF;

    SELECT id INTO admin_type_id FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;
    IF admin_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Admin user type not found.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM user_role 
        WHERE LOWER(name) = LOWER(v_name) 
          AND type_id = admin_type_id 
          AND (
            (v_industry_id IS NULL AND industry_id IS NULL)
            OR (v_industry_id IS NOT NULL AND industry_id = v_industry_id)
          )
        LIMIT 1
    ) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'User role already exists with the same name.'
        );
        RETURN;
    END IF;

    INSERT INTO user_role (
        name,
        type_id,
        industry_id,
        admin_manage_users,
        admin_manage_roles,
        admin_manage_master_data,
        admin_manage_subscription,
        admin_manage_settings,
        client_manage_users,
        client_manage_roles,
        client_manage_operation,
        client_manage_transaction
    ) VALUES (
        v_name,
        admin_type_id,
        v_industry_id,
        v_admin_users,
        v_admin_roles,
        v_admin_master,
        v_admin_sub,
        v_admin_settings,
        v_client_users,
        v_client_roles,
        v_client_operation,
        v_client_transaction
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'User role created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_user_role;
CREATE OR REPLACE PROCEDURE public.get_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(ur.id)
    INTO v_total_records
    FROM user_role ur
    JOIN user_type ut ON ut.id = ur.type_id
    WHERE (CASE WHEN v_id IS NOT NULL THEN ur.id = v_id ELSE TRUE END)
      AND (CASE WHEN v_industry_id IS NOT NULL THEN ur.industry_id = v_industry_id ELSE TRUE END)
      AND (CASE WHEN v_search IS NOT NULL AND TRIM(v_search) != '' THEN ur.name ILIKE '%' || v_search || '%' ELSE TRUE END)
      AND LOWER(ut.name) = 'admin';

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            ur.id,
            ur.name,
            fs.name AS industry_name,
            ur.admin_manage_users,
            ur.admin_manage_roles,
            ur.admin_manage_master_data,
            ur.admin_manage_subscription,
            ur.admin_manage_settings,
            ur.client_manage_users,
            ur.client_manage_roles,
            ur.client_manage_operation,
            ur.client_manage_transaction
        FROM user_role ur
        LEFT JOIN user_type ut ON ut.id = ur.type_id
        LEFT JOIN industry fs ON fs.id = ur.industry_id
        WHERE (CASE WHEN v_id IS NOT NULL THEN ur.id = v_id ELSE TRUE END)
          AND (CASE WHEN v_industry_id IS NOT NULL THEN ur.industry_id = v_industry_id ELSE TRUE END)
          AND (CASE WHEN v_search IS NOT NULL AND TRIM(v_search) != '' THEN ur.name ILIKE '%' || v_search || '%' ELSE TRUE END)
          AND LOWER(ut.name) = 'admin'
        ORDER BY ur.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_user_role;
CREATE OR REPLACE PROCEDURE public.update_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_admin_users BOOLEAN := (local_result->>'admin_manage_users')::BOOLEAN;
    v_admin_roles BOOLEAN := (local_result->>'admin_manage_roles')::BOOLEAN;
    v_admin_master BOOLEAN := (local_result->>'admin_manage_master_data')::BOOLEAN;
    v_admin_sub BOOLEAN := (local_result->>'admin_manage_subscription')::BOOLEAN;
    v_admin_settings BOOLEAN := (local_result->>'admin_manage_settings')::BOOLEAN;

    v_client_users BOOLEAN := (local_result->>'client_manage_users')::BOOLEAN;
    v_client_roles BOOLEAN := (local_result->>'client_manage_roles')::BOOLEAN;
    v_client_operation BOOLEAN := (local_result->>'client_manage_operation')::BOOLEAN;
    v_client_transaction BOOLEAN := (local_result->>'client_manage_transaction')::BOOLEAN;

    admin_type_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'User role ID is required.'
        );
        RETURN;
    END IF;

    SELECT id INTO admin_type_id FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;
    IF admin_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Admin user type not found.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND type_id = admin_type_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'User role record not found.'
        );
        RETURN;
    END IF;

    UPDATE user_role
    SET name = COALESCE(NULLIF(v_name, ''), name),
        type_id = admin_type_id,
        industry_id = CASE WHEN v_industry_id = 0 THEN NULL WHEN v_industry_id IS NOT NULL THEN v_industry_id ELSE industry_id END,
        admin_manage_users = COALESCE(v_admin_users, admin_manage_users),
        admin_manage_roles = COALESCE(v_admin_roles, admin_manage_roles),
        admin_manage_master_data = COALESCE(v_admin_master, admin_manage_master_data),
        admin_manage_subscription = COALESCE(v_admin_sub, admin_manage_subscription),
        admin_manage_settings = COALESCE(v_admin_settings, admin_manage_settings),
        client_manage_users = COALESCE(v_client_users, client_manage_users),
        client_manage_roles = COALESCE(v_client_roles, client_manage_roles),
        client_manage_operation = COALESCE(v_client_operation, client_manage_operation),
        client_manage_transaction = COALESCE(v_client_transaction, client_manage_transaction)
    WHERE id = v_id AND type_id = admin_type_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'User role updated successfully.'
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.delete_user_role;
CREATE OR REPLACE PROCEDURE public.delete_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    admin_type_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'User role ID is required.'
        );
        RETURN;
    END IF;

    BEGIN
        SELECT id INTO admin_type_id FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;

        DELETE FROM user_role WHERE id = v_id AND type_id = admin_type_id;

        IF FOUND THEN
            result := jsonb_build_object(
                'code', 0,
                'status', true,
                'message', 'User role deleted successfully.'
            );
        ELSE
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'User role record not found.'
            );
        END IF;

    EXCEPTION
        WHEN foreign_key_violation THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot delete user role because it is referenced in another table.'
            );
    END;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.create_client_user_role;
CREATE OR REPLACE PROCEDURE public.create_client_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    client_type_id INT;
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Role name is required.');
        RETURN;
    END IF;

    IF LOWER(TRIM(v_name)) = 'owner' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'You cannot manually create an Owner role.');
        RETURN;
    END IF;

    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    IF client_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user type not found.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM user_role 
        WHERE LOWER(name) = LOWER(v_name) 
          AND type_id = client_type_id 
          AND (
            (v_industry_id IS NULL AND industry_id IS NULL)
            OR (v_industry_id IS NOT NULL AND industry_id = v_industry_id)
          )
        LIMIT 1
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role already exists with the same name.');
        RETURN;
    END IF;

    INSERT INTO user_role (
        name, type_id, industry_id,
        -- Legacy & Core Module Access Rights
        client_view_users, client_manage_users, client_view_roles, client_manage_roles,
        -- Layout
        client_manage_layout, client_view_layout, client_view_positional_layout,
        -- Shift
        client_view_own_shift, client_view_all_shift, client_manage_shift, client_view_shift_overview,
        -- Non-Revenue Fueling
        client_create_non_revenue_fueling, client_view_own_non_revenue_fueling, client_view_all_non_revenue_fueling, client_manage_non_revenue_fueling, client_create_non_revenue_invoice,
        -- Debit Invoice
        client_create_debit_invoice, client_view_own_debit_invoice, client_view_all_debit_invoice, client_manage_debit_invoice,
        -- Products & Stock
        client_view_products, client_manage_products,
        -- Fuel Types
        client_view_fuel_types, client_manage_fuel_types,
        -- Shift Types
        client_view_shift_types, client_manage_shift_types,
        -- Payment Types
        client_view_payment_types, client_manage_payment_types,
        -- Configuration
        client_view_configuration, client_manage_configuration,
        -- Operation
        client_manage_operation, client_view_fuel_prices, client_manage_fuel_prices, client_view_nozzle_reading, client_view_tank_operation, client_manage_tank_operation,
        -- Transaction
        client_create_transaction, client_view_own_transaction, client_view_all_transaction, client_manage_transaction,
        -- Product Sale
        client_create_product_sale, client_view_own_product_sale, client_view_all_product_sale, client_manage_product_sale,
        -- Cash Handover
        client_create_cash_handover, client_view_own_cash_handover, client_view_all_cash_handover, client_manage_cash_handover,
        -- Nozzle & Collection Summary
        client_view_nozzle_and_collection_summary, client_manage_and_verify_transaction,
        -- Browsers
        client_view_browsers, client_manage_browsers,
        -- Load Browsers
        client_create_load_browser, client_view_own_load_browser, client_view_all_load_browser, client_manage_load_browser, client_load_browser_must_be_shift_member,
        -- Shift Member Enforcement Flags
        client_transaction_must_be_shift_member, client_non_revenue_must_be_shift_member, client_testing_transaction_must_be_shift_member,
        client_self_use_transaction_must_be_shift_member, client_debit_invoice_must_be_shift_member, client_product_sale_must_be_shift_member,
        client_cash_handover_must_be_shift_member,
        -- Customers
        client_view_customers, client_manage_customers,
        -- Vendors
        client_view_vendors, client_manage_vendors,
        -- Granular Client Panel Permissions (Manage/View)
        client_view_vehicle, client_manage_vehicle,
        client_view_browser_sale, client_manage_browser_sale, client_create_browser_sale_invoice,
        -- Invoices, Bills, Payments Modules
        client_manage_invoices, client_create_invoice, client_view_all_invoices, client_view_own_invoices,
        client_manage_bills, client_create_bill, client_view_all_bills, client_view_own_bills,
        client_manage_payments, client_create_payment, client_view_payments,
        -- Testing & Self Use Transactions Modules
        client_manage_testing_transaction, client_create_testing_transaction, client_view_testing_transaction,
        client_manage_self_use_transaction, client_create_self_use_transaction, client_view_self_use_transaction,
        -- Chat Module
        client_invite_to_chat, client_can_chat,
        -- Reporting Module
        client_manage_vat_report, client_manage_gst_report, client_manage_partner_ledger,
        client_manage_dssr_report, client_manage_sales_register
    ) VALUES (
        v_name, client_type_id, v_industry_id,
        COALESCE((local_result->>'client_view_users')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_users')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_roles')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_roles')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_layout')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_layout')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_positional_layout')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_shift')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_shift')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_shift')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_shift_overview')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_non_revenue_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_products')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_products')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_fuel_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_fuel_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_shift_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_shift_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_payment_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_payment_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_configuration')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_configuration')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_operation')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_fuel_prices')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_fuel_prices')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_nozzle_reading')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_tank_operation')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_tank_operation')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_nozzle_and_collection_summary')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_and_verify_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_browsers')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_browsers')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_load_browser_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_transaction_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_non_revenue_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_testing_transaction_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_self_use_transaction_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_debit_invoice_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_product_sale_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_cash_handover_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_customers')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_customers')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_vendors')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_vendors')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_vehicle')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_vehicle')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_browser_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_browser_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_browser_sale_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_invoices')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_invoices')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_invoices')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_bills')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_bill')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_bills')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_bills')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_payments')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_payment')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_payments')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_testing_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_testing_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_testing_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_self_use_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_self_use_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_self_use_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_invite_to_chat')::BOOLEAN, false),
        COALESCE((local_result->>'client_can_chat')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_vat_report')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_gst_report')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_partner_ledger')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_dssr_report')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_sales_register')::BOOLEAN, false)
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0, 'status', true, 'message', 'Client user role created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_client_user_role;
DROP PROCEDURE IF EXISTS public.get_client_user_role_list;
CREATE OR REPLACE PROCEDURE public.get_client_user_role_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(ur.id) INTO v_total_records
    FROM user_role ur
    JOIN user_type ut ON ut.id = ur.type_id
    WHERE (v_id IS NULL OR ur.id = v_id)
      AND (
          (v_industry_id IS NOT NULL AND v_industry_id > 0 AND ur.industry_id = v_industry_id)
          OR
          (ur.industry_id IS NULL AND COALESCE(ur.is_template, FALSE) = FALSE)
      )
      AND (v_search IS NULL OR TRIM(v_search) = '' OR ur.name ILIKE '%' || v_search || '%')
      AND LOWER(ut.name) = 'client';

    v_total_pages := CASE WHEN v_total_records > 0 THEN CEIL(v_total_records::DECIMAL / v_limit::DECIMAL) ELSE 0 END;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB) INTO v_records
    FROM (
        SELECT ur.id, ur.name
        FROM user_role ur
        JOIN user_type ut ON ut.id = ur.type_id
        LEFT JOIN industry fs ON fs.id = ur.industry_id
        WHERE (v_id IS NULL OR ur.id = v_id)
          AND (
              (v_industry_id IS NOT NULL AND v_industry_id > 0 AND ur.industry_id = v_industry_id)
              OR
              (ur.industry_id IS NULL AND COALESCE(ur.is_template, FALSE) = FALSE)
          )
          AND (v_search IS NULL OR TRIM(v_search) = '' OR ur.name ILIKE '%' || v_search || '%')
          AND LOWER(ut.name) = 'client'
        ORDER BY ur.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'code', 0, 'status', true, 'total_records', v_total_records,
        'total_pages', v_total_pages, 'page_size', v_limit, 'data', v_records
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_client_user_role;
CREATE OR REPLACE PROCEDURE public.update_client_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    client_type_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role ID is required.');
        RETURN;
    END IF;

    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    IF client_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user type not found.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND type_id = client_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user role record not found.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND LOWER(TRIM(name)) = 'owner') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The Owner role cannot be modified.');
        RETURN;
    END IF;

    IF v_name IS NOT NULL AND TRIM(v_name) != '' THEN

        IF LOWER(TRIM(v_name)) = 'owner' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'You cannot rename a role to Owner.');
            RETURN;
        END IF;

        IF EXISTS (
            SELECT 1 FROM user_role
            WHERE LOWER(name) = LOWER(v_name)
              AND type_id = client_type_id
              AND (
                (COALESCE(v_industry_id, (SELECT industry_id FROM user_role WHERE id = v_id)) IS NULL AND industry_id IS NULL)
                OR (industry_id = COALESCE(v_industry_id, (SELECT industry_id FROM user_role WHERE id = v_id)))
              )
              AND id != v_id
            LIMIT 1
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role already exists with the same name.');
            RETURN;
        END IF;
    END IF;

    UPDATE user_role
    SET name = COALESCE(NULLIF(v_name, ''), name),
        type_id = client_type_id,
        industry_id = CASE WHEN v_industry_id = 0 THEN NULL WHEN v_industry_id IS NOT NULL THEN v_industry_id ELSE industry_id END,
        client_view_users = COALESCE((local_result->>'client_view_users')::BOOLEAN, client_view_users),
        client_manage_users = COALESCE((local_result->>'client_manage_users')::BOOLEAN, client_manage_users),
        client_view_roles = COALESCE((local_result->>'client_view_roles')::BOOLEAN, client_view_roles),
        client_manage_roles = COALESCE((local_result->>'client_manage_roles')::BOOLEAN, client_manage_roles),
        client_manage_layout = COALESCE((local_result->>'client_manage_layout')::BOOLEAN, client_manage_layout),
        client_view_layout = COALESCE((local_result->>'client_view_layout')::BOOLEAN, client_view_layout),
        client_view_positional_layout = COALESCE((local_result->>'client_view_positional_layout')::BOOLEAN, client_view_positional_layout),
        client_view_own_shift = COALESCE((local_result->>'client_view_own_shift')::BOOLEAN, client_view_own_shift),
        client_view_all_shift = COALESCE((local_result->>'client_view_all_shift')::BOOLEAN, client_view_all_shift),
        client_manage_shift = COALESCE((local_result->>'client_manage_shift')::BOOLEAN, client_manage_shift),
        client_view_shift_overview = COALESCE((local_result->>'client_view_shift_overview')::BOOLEAN, client_view_shift_overview),
        client_create_non_revenue_fueling = COALESCE((local_result->>'client_create_non_revenue_fueling')::BOOLEAN, client_create_non_revenue_fueling),
        client_view_own_non_revenue_fueling = COALESCE((local_result->>'client_view_own_non_revenue_fueling')::BOOLEAN, client_view_own_non_revenue_fueling),
        client_view_all_non_revenue_fueling = COALESCE((local_result->>'client_view_all_non_revenue_fueling')::BOOLEAN, client_view_all_non_revenue_fueling),
        client_manage_non_revenue_fueling = COALESCE((local_result->>'client_manage_non_revenue_fueling')::BOOLEAN, client_manage_non_revenue_fueling),
        client_create_non_revenue_invoice = COALESCE((local_result->>'client_create_non_revenue_invoice')::BOOLEAN, client_create_non_revenue_invoice),
        client_create_debit_invoice = COALESCE((local_result->>'client_create_debit_invoice')::BOOLEAN, client_create_debit_invoice),
        client_view_own_debit_invoice = COALESCE((local_result->>'client_view_own_debit_invoice')::BOOLEAN, client_view_own_debit_invoice),
        client_view_all_debit_invoice = COALESCE((local_result->>'client_view_all_debit_invoice')::BOOLEAN, client_view_all_debit_invoice),
        client_manage_debit_invoice = COALESCE((local_result->>'client_manage_debit_invoice')::BOOLEAN, client_manage_debit_invoice),
        client_view_products = COALESCE((local_result->>'client_view_products')::BOOLEAN, client_view_products),
        client_manage_products = COALESCE((local_result->>'client_manage_products')::BOOLEAN, client_manage_products),
        client_view_fuel_types = COALESCE((local_result->>'client_view_fuel_types')::BOOLEAN, client_view_fuel_types),
        client_manage_fuel_types = COALESCE((local_result->>'client_manage_fuel_types')::BOOLEAN, client_manage_fuel_types),
        client_view_shift_types = COALESCE((local_result->>'client_view_shift_types')::BOOLEAN, client_view_shift_types),
        client_manage_shift_types = COALESCE((local_result->>'client_manage_shift_types')::BOOLEAN, client_manage_shift_types),
        client_view_payment_types = COALESCE((local_result->>'client_view_payment_types')::BOOLEAN, client_view_payment_types),
        client_manage_payment_types = COALESCE((local_result->>'client_manage_payment_types')::BOOLEAN, client_manage_payment_types),
        client_view_configuration = COALESCE((local_result->>'client_view_configuration')::BOOLEAN, client_view_configuration),
        client_manage_configuration = COALESCE((local_result->>'client_manage_configuration')::BOOLEAN, client_manage_configuration),
        client_manage_operation = COALESCE((local_result->>'client_manage_operation')::BOOLEAN, client_manage_operation),
        client_view_fuel_prices = COALESCE((local_result->>'client_view_fuel_prices')::BOOLEAN, client_view_fuel_prices),
        client_manage_fuel_prices = COALESCE((local_result->>'client_manage_fuel_prices')::BOOLEAN, client_manage_fuel_prices),
        client_view_nozzle_reading = COALESCE((local_result->>'client_view_nozzle_reading')::BOOLEAN, client_view_nozzle_reading),
        client_view_tank_operation = COALESCE((local_result->>'client_view_tank_operation')::BOOLEAN, client_view_tank_operation),
        client_manage_tank_operation = COALESCE((local_result->>'client_manage_tank_operation')::BOOLEAN, client_manage_tank_operation),
        client_create_transaction = COALESCE((local_result->>'client_create_transaction')::BOOLEAN, client_create_transaction),
        client_view_own_transaction = COALESCE((local_result->>'client_view_own_transaction')::BOOLEAN, client_view_own_transaction),
        client_view_all_transaction = COALESCE((local_result->>'client_view_all_transaction')::BOOLEAN, client_view_all_transaction),
        client_manage_transaction = COALESCE((local_result->>'client_manage_transaction')::BOOLEAN, client_manage_transaction),
        client_create_product_sale = COALESCE((local_result->>'client_create_product_sale')::BOOLEAN, client_create_product_sale),
        client_view_own_product_sale = COALESCE((local_result->>'client_view_own_product_sale')::BOOLEAN, client_view_own_product_sale),
        client_view_all_product_sale = COALESCE((local_result->>'client_view_all_product_sale')::BOOLEAN, client_view_all_product_sale),
        client_manage_product_sale = COALESCE((local_result->>'client_manage_product_sale')::BOOLEAN, client_manage_product_sale),
        client_create_cash_handover = COALESCE((local_result->>'client_create_cash_handover')::BOOLEAN, client_create_cash_handover),
        client_view_own_cash_handover = COALESCE((local_result->>'client_view_own_cash_handover')::BOOLEAN, client_view_own_cash_handover),
        client_view_all_cash_handover = COALESCE((local_result->>'client_view_all_cash_handover')::BOOLEAN, client_view_all_cash_handover),
        client_manage_cash_handover = COALESCE((local_result->>'client_manage_cash_handover')::BOOLEAN, client_manage_cash_handover),
        client_view_nozzle_and_collection_summary = COALESCE((local_result->>'client_view_nozzle_and_collection_summary')::BOOLEAN, client_view_nozzle_and_collection_summary),
        client_manage_and_verify_transaction = COALESCE((local_result->>'client_manage_and_verify_transaction')::BOOLEAN, client_manage_and_verify_transaction),
        client_view_browsers = COALESCE((local_result->>'client_view_browsers')::BOOLEAN, client_view_browsers),
        client_manage_browsers = COALESCE((local_result->>'client_manage_browsers')::BOOLEAN, client_manage_browsers),
        client_create_load_browser = COALESCE((local_result->>'client_create_load_browser')::BOOLEAN, client_create_load_browser),
        client_view_own_load_browser = COALESCE((local_result->>'client_view_own_load_browser')::BOOLEAN, client_view_own_load_browser),
        client_view_all_load_browser = COALESCE((local_result->>'client_view_all_load_browser')::BOOLEAN, client_view_all_load_browser),
        client_manage_load_browser = COALESCE((local_result->>'client_manage_load_browser')::BOOLEAN, client_manage_load_browser),
        client_load_browser_must_be_shift_member = COALESCE((local_result->>'client_load_browser_must_be_shift_member')::BOOLEAN, client_load_browser_must_be_shift_member),
        client_transaction_must_be_shift_member = COALESCE((local_result->>'client_transaction_must_be_shift_member')::BOOLEAN, client_transaction_must_be_shift_member),
        client_non_revenue_must_be_shift_member = COALESCE((local_result->>'client_non_revenue_must_be_shift_member')::BOOLEAN, client_non_revenue_must_be_shift_member),
        client_testing_transaction_must_be_shift_member = COALESCE((local_result->>'client_testing_transaction_must_be_shift_member')::BOOLEAN, client_testing_transaction_must_be_shift_member),
        client_self_use_transaction_must_be_shift_member = COALESCE((local_result->>'client_self_use_transaction_must_be_shift_member')::BOOLEAN, client_self_use_transaction_must_be_shift_member),
        client_debit_invoice_must_be_shift_member = COALESCE((local_result->>'client_debit_invoice_must_be_shift_member')::BOOLEAN, client_debit_invoice_must_be_shift_member),
        client_product_sale_must_be_shift_member = COALESCE((local_result->>'client_product_sale_must_be_shift_member')::BOOLEAN, client_product_sale_must_be_shift_member),
        client_cash_handover_must_be_shift_member = COALESCE((local_result->>'client_cash_handover_must_be_shift_member')::BOOLEAN, client_cash_handover_must_be_shift_member),
        client_view_customers = COALESCE((local_result->>'client_view_customers')::BOOLEAN, client_view_customers),
        client_manage_customers = COALESCE((local_result->>'client_manage_customers')::BOOLEAN, client_manage_customers),
        client_view_vendors = COALESCE((local_result->>'client_view_vendors')::BOOLEAN, client_view_vendors),
        client_manage_vendors = COALESCE((local_result->>'client_manage_vendors')::BOOLEAN, client_manage_vendors),
        client_view_vehicle = COALESCE((local_result->>'client_view_vehicle')::BOOLEAN, client_view_vehicle),
        client_manage_vehicle = COALESCE((local_result->>'client_manage_vehicle')::BOOLEAN, client_manage_vehicle),
        client_view_browser_sale = COALESCE((local_result->>'client_view_browser_sale')::BOOLEAN, client_view_browser_sale),
        client_manage_browser_sale = COALESCE((local_result->>'client_manage_browser_sale')::BOOLEAN, client_manage_browser_sale),
        client_create_browser_sale_invoice = COALESCE((local_result->>'client_create_browser_sale_invoice')::BOOLEAN, client_create_browser_sale_invoice),
        client_manage_invoices = COALESCE((local_result->>'client_manage_invoices')::BOOLEAN, client_manage_invoices),
        client_create_invoice = COALESCE((local_result->>'client_create_invoice')::BOOLEAN, client_create_invoice),
        client_view_all_invoices = COALESCE((local_result->>'client_view_all_invoices')::BOOLEAN, client_view_all_invoices),
        client_view_own_invoices = COALESCE((local_result->>'client_view_own_invoices')::BOOLEAN, client_view_own_invoices),
        client_manage_bills = COALESCE((local_result->>'client_manage_bills')::BOOLEAN, client_manage_bills),
        client_create_bill = COALESCE((local_result->>'client_create_bill')::BOOLEAN, client_create_bill),
        client_view_all_bills = COALESCE((local_result->>'client_view_all_bills')::BOOLEAN, client_view_all_bills),
        client_view_own_bills = COALESCE((local_result->>'client_view_own_bills')::BOOLEAN, client_view_own_bills),
        client_manage_payments = COALESCE((local_result->>'client_manage_payments')::BOOLEAN, client_manage_payments),
        client_create_payment = COALESCE((local_result->>'client_create_payment')::BOOLEAN, client_create_payment),
        client_view_payments = COALESCE((local_result->>'client_view_payments')::BOOLEAN, client_view_payments),
        client_manage_testing_transaction = COALESCE((local_result->>'client_manage_testing_transaction')::BOOLEAN, client_manage_testing_transaction),
        client_create_testing_transaction = COALESCE((local_result->>'client_create_testing_transaction')::BOOLEAN, client_create_testing_transaction),
        client_view_testing_transaction = COALESCE((local_result->>'client_view_testing_transaction')::BOOLEAN, client_view_testing_transaction),
        client_manage_self_use_transaction = COALESCE((local_result->>'client_manage_self_use_transaction')::BOOLEAN, client_manage_self_use_transaction),
        client_create_self_use_transaction = COALESCE((local_result->>'client_create_self_use_transaction')::BOOLEAN, client_create_self_use_transaction),
        client_view_self_use_transaction = COALESCE((local_result->>'client_view_self_use_transaction')::BOOLEAN, client_view_self_use_transaction),
        client_invite_to_chat = COALESCE((local_result->>'client_invite_to_chat')::BOOLEAN, client_invite_to_chat),
        client_can_chat = COALESCE((local_result->>'client_can_chat')::BOOLEAN, client_can_chat),
        client_manage_vat_report = COALESCE((local_result->>'client_manage_vat_report')::BOOLEAN, client_manage_vat_report),
        client_manage_gst_report = COALESCE((local_result->>'client_manage_gst_report')::BOOLEAN, client_manage_gst_report),
        client_manage_partner_ledger = COALESCE((local_result->>'client_manage_partner_ledger')::BOOLEAN, client_manage_partner_ledger),
        client_manage_dssr_report = COALESCE((local_result->>'client_manage_dssr_report')::BOOLEAN, client_manage_dssr_report),
        client_manage_sales_register = COALESCE((local_result->>'client_manage_sales_register')::BOOLEAN, client_manage_sales_register)
    WHERE id = v_id AND type_id = client_type_id;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Client user role updated successfully.');
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.delete_client_user_role;
CREATE OR REPLACE PROCEDURE public.delete_client_user_role(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    client_type_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role ID is required.');
        RETURN;
    END IF;

    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    
    IF EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND LOWER(TRIM(name)) = 'owner') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The Owner role cannot be deleted.');
        RETURN;
    END IF;
    
    BEGIN
        DELETE FROM user_role WHERE id = v_id AND type_id = client_type_id;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Client user role deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user role record not found.');
        END IF;
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete user role because it is referenced in another table.');
    END;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_user_role_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_user_role_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    v_records JSONB;
BEGIN
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            ur.id,
            ur.name,
            ur.type_id,
            ut.name AS type_name
        FROM user_role ur
        JOIN user_type ut ON ut.id = ur.type_id
        WHERE LOWER(ut.name) = 'admin'
        ORDER BY ur.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_client_user_role_form;
CREATE OR REPLACE PROCEDURE public.get_client_user_role_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_role_name VARCHAR := '';
    v_access_rights JSONB;

    -- Module 1: Layout
    v_client_manage_layout BOOLEAN := false;
    v_client_view_layout BOOLEAN := false;
    v_client_view_positional_layout BOOLEAN := false;

    -- Module 2: Shift
    v_client_view_own_shift BOOLEAN := false;
    v_client_view_all_shift BOOLEAN := false;
    v_client_manage_shift BOOLEAN := false;
    v_client_view_shift_overview BOOLEAN := false;

    -- Module 3: Non-Revenue Fueling
    v_client_create_non_revenue_fueling BOOLEAN := false;
    v_client_view_own_non_revenue_fueling BOOLEAN := false;
    v_client_view_all_non_revenue_fueling BOOLEAN := false;
    v_client_manage_non_revenue_fueling BOOLEAN := false;
    v_client_create_non_revenue_invoice BOOLEAN := false;

    -- Module 4: Debit Invoice
    v_client_create_debit_invoice BOOLEAN := false;
    v_client_view_own_debit_invoice BOOLEAN := false;
    v_client_view_all_debit_invoice BOOLEAN := false;
    v_client_manage_debit_invoice BOOLEAN := false;

    -- Module 5: Products & Stock
    v_client_view_products BOOLEAN := false;
    v_client_manage_products BOOLEAN := false;

    -- Module 6: Configuration
    v_client_view_configuration BOOLEAN := false;
    v_client_manage_configuration BOOLEAN := false;

    -- Module 7: Operation
    v_client_manage_operation BOOLEAN := false;
    v_client_view_fuel_prices BOOLEAN := false;
    v_client_manage_fuel_prices BOOLEAN := false;
    v_client_view_nozzle_reading BOOLEAN := false;
    v_client_view_tank_operation BOOLEAN := false;
    v_client_manage_tank_operation BOOLEAN := false;

    -- Module 8: Transaction
    v_client_create_transaction BOOLEAN := false;
    v_client_view_own_transaction BOOLEAN := false;
    v_client_view_all_transaction BOOLEAN := false;
    v_client_manage_transaction BOOLEAN := false;

    -- Module 9: Product Sale
    v_client_create_product_sale BOOLEAN := false;
    v_client_view_own_product_sale BOOLEAN := false;
    v_client_view_all_product_sale BOOLEAN := false;
    v_client_manage_product_sale BOOLEAN := false;

    -- Module 10: Cash Handover
    v_client_create_cash_handover BOOLEAN := false;
    v_client_view_own_cash_handover BOOLEAN := false;
    v_client_view_all_cash_handover BOOLEAN := false;
    v_client_manage_cash_handover BOOLEAN := false;

    -- Module 11: Nozzle & Collection Summary
    v_client_view_nozzle_and_collection_summary BOOLEAN := false;
    v_client_manage_and_verify_transaction BOOLEAN := false;

    -- Module 12: Browsers
    v_client_view_browsers BOOLEAN := false;
    v_client_manage_browsers BOOLEAN := false;

    -- Module 12a: Load Browsers
    v_client_create_load_browser BOOLEAN := false;
    v_client_view_own_load_browser BOOLEAN := false;
    v_client_view_all_load_browser BOOLEAN := false;
    v_client_manage_load_browser BOOLEAN := false;
    v_client_load_browser_must_be_shift_member BOOLEAN := false;

    -- Shift Member Enforcement Flags
    v_client_transaction_must_be_shift_member BOOLEAN := false;
    v_client_non_revenue_must_be_shift_member BOOLEAN := false;
    v_client_testing_transaction_must_be_shift_member BOOLEAN := false;
    v_client_self_use_transaction_must_be_shift_member BOOLEAN := false;
    v_client_debit_invoice_must_be_shift_member BOOLEAN := false;
    v_client_product_sale_must_be_shift_member BOOLEAN := false;
    v_client_cash_handover_must_be_shift_member BOOLEAN := false;

    -- Module 13: Users
    v_client_view_users BOOLEAN := false;
    v_client_manage_users BOOLEAN := false;

    -- Module 14: Roles
    v_client_view_roles BOOLEAN := false;
    v_client_manage_roles BOOLEAN := false;

    -- Module 15: Customers
    v_client_view_customers BOOLEAN := false;
    v_client_manage_customers BOOLEAN := false;

    -- Module 16: Vendors
    v_client_view_vendors BOOLEAN := false;
    v_client_manage_vendors BOOLEAN := false;

    -- Module 17: Fuel Types
    v_client_view_fuel_types BOOLEAN := false;
    v_client_manage_fuel_types BOOLEAN := false;

    -- Module 18: Shift Types
    v_client_view_shift_types BOOLEAN := false;
    v_client_manage_shift_types BOOLEAN := false;

    -- Module 19: Payment Types
    v_client_view_payment_types BOOLEAN := false;
    v_client_manage_payment_types BOOLEAN := false;

    -- Manage/View Declarations for Vehicles, Browser Sales
    v_client_view_vehicle BOOLEAN := false;
    v_client_manage_vehicle BOOLEAN := false;

    v_client_view_browser_sale BOOLEAN := false;
    v_client_manage_browser_sale BOOLEAN := false;
    v_client_create_browser_sale_invoice BOOLEAN := false;

    -- Invoices Module
    v_client_manage_invoices BOOLEAN := false;
    v_client_create_invoice BOOLEAN := false;
    v_client_view_all_invoices BOOLEAN := false;
    v_client_view_own_invoices BOOLEAN := false;

    -- Bills Module
    v_client_manage_bills BOOLEAN := false;
    v_client_create_bill BOOLEAN := false;
    v_client_view_all_bills BOOLEAN := false;
    v_client_view_own_bills BOOLEAN := false;

    -- Payments Module
    v_client_manage_payments BOOLEAN := false;
    v_client_create_payment BOOLEAN := false;
    v_client_view_payments BOOLEAN := false;

    -- Testing Transaction Module
    v_client_manage_testing_transaction BOOLEAN := false;
    v_client_create_testing_transaction BOOLEAN := false;
    v_client_view_testing_transaction BOOLEAN := false;

    -- Self Use Transaction Module
    v_client_manage_self_use_transaction BOOLEAN := false;
    v_client_create_self_use_transaction BOOLEAN := false;
    v_client_view_self_use_transaction BOOLEAN := false;

    -- Chat Module
    v_client_invite_to_chat BOOLEAN := false;
    v_client_can_chat BOOLEAN := false;

    -- Reporting Module
    v_client_manage_vat_report BOOLEAN := false;
    v_client_manage_gst_report BOOLEAN := false;
    v_client_manage_partner_ledger BOOLEAN := false;
    v_client_manage_dssr_report BOOLEAN := false;
    v_client_manage_sales_register BOOLEAN := false;
BEGIN
    IF v_id IS NOT NULL THEN
        SELECT
            COALESCE(name, ''),
            COALESCE(client_manage_layout, false),
            COALESCE(client_view_layout, false),
            COALESCE(client_view_positional_layout, false),
            COALESCE(client_view_own_shift, false),
            COALESCE(client_view_all_shift, false),
            COALESCE(client_manage_shift, false),
            COALESCE(client_view_shift_overview, false),
            COALESCE(client_create_non_revenue_fueling, false),
            COALESCE(client_view_own_non_revenue_fueling, false),
            COALESCE(client_view_all_non_revenue_fueling, false),
            COALESCE(client_manage_non_revenue_fueling, false),
            COALESCE(client_create_non_revenue_invoice, false),
            COALESCE(client_create_debit_invoice, false),
            COALESCE(client_view_own_debit_invoice, false),
            COALESCE(client_view_all_debit_invoice, false),
            COALESCE(client_manage_debit_invoice, false),
            COALESCE(client_view_products, false),
            COALESCE(client_manage_products, false),
            COALESCE(client_view_fuel_types, false),
            COALESCE(client_manage_fuel_types, false),
            COALESCE(client_view_shift_types, false),
            COALESCE(client_manage_shift_types, false),
            COALESCE(client_view_payment_types, false),
            COALESCE(client_manage_payment_types, false),
            COALESCE(client_view_configuration, false),
            COALESCE(client_manage_configuration, false),
            COALESCE(client_manage_operation, false),
            COALESCE(client_view_fuel_prices, false),
            COALESCE(client_manage_fuel_prices, false),
            COALESCE(client_view_nozzle_reading, false),
            COALESCE(client_view_tank_operation, false),
            COALESCE(client_manage_tank_operation, false),
            COALESCE(client_create_transaction, false),
            COALESCE(client_view_own_transaction, false),
            COALESCE(client_view_all_transaction, false),
            COALESCE(client_manage_transaction, false),
            COALESCE(client_create_product_sale, false),
            COALESCE(client_view_own_product_sale, false),
            COALESCE(client_view_all_product_sale, false),
            COALESCE(client_manage_product_sale, false),
            COALESCE(client_create_cash_handover, false),
            COALESCE(client_view_own_cash_handover, false),
            COALESCE(client_view_all_cash_handover, false),
            COALESCE(client_manage_cash_handover, false),
            COALESCE(client_view_nozzle_and_collection_summary, false),
            COALESCE(client_manage_and_verify_transaction, false),
            COALESCE(client_view_browsers, false),
            COALESCE(client_manage_browsers, false),
            COALESCE(client_create_load_browser, false),
            COALESCE(client_view_own_load_browser, false),
            COALESCE(client_view_all_load_browser, false),
            COALESCE(client_manage_load_browser, false),
            COALESCE(client_load_browser_must_be_shift_member, false),
            COALESCE(client_transaction_must_be_shift_member, false),
            COALESCE(client_non_revenue_must_be_shift_member, false),
            COALESCE(client_testing_transaction_must_be_shift_member, false),
            COALESCE(client_self_use_transaction_must_be_shift_member, false),
            COALESCE(client_debit_invoice_must_be_shift_member, false),
            COALESCE(client_product_sale_must_be_shift_member, false),
            COALESCE(client_cash_handover_must_be_shift_member, false),
            COALESCE(client_view_users, false),
            COALESCE(client_manage_users, false),
            COALESCE(client_view_roles, false),
            COALESCE(client_manage_roles, false),
            COALESCE(client_view_customers, false),
            COALESCE(client_manage_customers, false),
            COALESCE(client_view_vendors, false),
            COALESCE(client_manage_vendors, false),
            COALESCE(client_view_vehicle, false),
            COALESCE(client_manage_vehicle, false),
            COALESCE(client_view_browser_sale, false),
            COALESCE(client_manage_browser_sale, false),
            COALESCE(client_create_browser_sale_invoice, false),
            COALESCE(client_manage_invoices, false),
            COALESCE(client_create_invoice, false),
            COALESCE(client_view_all_invoices, false),
            COALESCE(client_view_own_invoices, false),
            COALESCE(client_manage_bills, false),
            COALESCE(client_create_bill, false),
            COALESCE(client_view_all_bills, false),
            COALESCE(client_view_own_bills, false),
            COALESCE(client_manage_payments, false),
            COALESCE(client_create_payment, false),
            COALESCE(client_view_payments, false),
            COALESCE(client_manage_testing_transaction, false),
            COALESCE(client_create_testing_transaction, false),
            COALESCE(client_view_testing_transaction, false),
            COALESCE(client_manage_self_use_transaction, false),
            COALESCE(client_create_self_use_transaction, false),
            COALESCE(client_view_self_use_transaction, false),
            COALESCE(client_invite_to_chat, false),
            COALESCE(client_can_chat, false),
            COALESCE(client_manage_vat_report, false),
            COALESCE(client_manage_gst_report, false),
            COALESCE(client_manage_partner_ledger, false),
            COALESCE(client_manage_dssr_report, false),
            COALESCE(client_manage_sales_register, false)
        INTO
            v_role_name,
            v_client_manage_layout,
            v_client_view_layout,
            v_client_view_positional_layout,
            v_client_view_own_shift,
            v_client_view_all_shift,
            v_client_manage_shift,
            v_client_view_shift_overview,
            v_client_create_non_revenue_fueling,
            v_client_view_own_non_revenue_fueling,
            v_client_view_all_non_revenue_fueling,
            v_client_manage_non_revenue_fueling,
            v_client_create_non_revenue_invoice,
            v_client_create_debit_invoice,
            v_client_view_own_debit_invoice,
            v_client_view_all_debit_invoice,
            v_client_manage_debit_invoice,
            v_client_view_products,
            v_client_manage_products,
            v_client_view_fuel_types,
            v_client_manage_fuel_types,
            v_client_view_shift_types,
            v_client_manage_shift_types,
            v_client_view_payment_types,
            v_client_manage_payment_types,
            v_client_view_configuration,
            v_client_manage_configuration,
            v_client_manage_operation,
            v_client_view_fuel_prices,
            v_client_manage_fuel_prices,
            v_client_view_nozzle_reading,
            v_client_view_tank_operation,
            v_client_manage_tank_operation,
            v_client_create_transaction,
            v_client_view_own_transaction,
            v_client_view_all_transaction,
            v_client_manage_transaction,
            v_client_create_product_sale,
            v_client_view_own_product_sale,
            v_client_view_all_product_sale,
            v_client_manage_product_sale,
            v_client_create_cash_handover,
            v_client_view_own_cash_handover,
            v_client_view_all_cash_handover,
            v_client_manage_cash_handover,
            v_client_view_nozzle_and_collection_summary,
            v_client_manage_and_verify_transaction,
            v_client_view_browsers,
            v_client_manage_browsers,
            v_client_create_load_browser,
            v_client_view_own_load_browser,
            v_client_view_all_load_browser,
            v_client_manage_load_browser,
            v_client_load_browser_must_be_shift_member,
            v_client_transaction_must_be_shift_member,
            v_client_non_revenue_must_be_shift_member,
            v_client_testing_transaction_must_be_shift_member,
            v_client_self_use_transaction_must_be_shift_member,
            v_client_debit_invoice_must_be_shift_member,
            v_client_product_sale_must_be_shift_member,
            v_client_cash_handover_must_be_shift_member,
            v_client_view_users,
            v_client_manage_users,
            v_client_view_roles,
            v_client_manage_roles,
            v_client_view_customers,
            v_client_manage_customers,
            v_client_view_vendors,
            v_client_manage_vendors,
            v_client_view_vehicle,
            v_client_manage_vehicle,
            v_client_view_browser_sale,
            v_client_manage_browser_sale,
            v_client_create_browser_sale_invoice,
            v_client_manage_invoices,
            v_client_create_invoice,
            v_client_view_all_invoices,
            v_client_view_own_invoices,
            v_client_manage_bills,
            v_client_create_bill,
            v_client_view_all_bills,
            v_client_view_own_bills,
            v_client_manage_payments,
            v_client_create_payment,
            v_client_view_payments,
            v_client_manage_testing_transaction,
            v_client_create_testing_transaction,
            v_client_view_testing_transaction,
            v_client_manage_self_use_transaction,
            v_client_create_self_use_transaction,
            v_client_view_self_use_transaction,
            v_client_invite_to_chat,
            v_client_can_chat,
            v_client_manage_vat_report,
            v_client_manage_gst_report,
            v_client_manage_partner_ledger,
            v_client_manage_dssr_report,
            v_client_manage_sales_register
        FROM user_role
        WHERE id = v_id;
    END IF;

    v_access_rights := jsonb_build_array(
        jsonb_build_object(
            'module_name', 'Layout',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_layout', 'name', 'Manage Layout', 'is_enabled', v_client_manage_layout, 'tooltip', 'Allows creating and modifying industry layout diagrams.'),
                jsonb_build_object('key', 'client_view_layout', 'name', 'View Fuel Layout', 'is_enabled', v_client_view_layout, 'tooltip', 'Allows viewing live industry tank and pump layout.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Roles',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_roles', 'name', 'Manage Roles', 'is_enabled', v_client_manage_roles, 'tooltip', 'Allows creating, updating, and deleting client user roles.'),
                jsonb_build_object('key', 'client_view_roles', 'name', 'View Roles', 'is_enabled', v_client_view_roles, 'tooltip', 'Allows viewing client user roles list.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Users',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_users', 'name', 'Manage Users', 'is_enabled', v_client_manage_users, 'tooltip', 'Allows creating, updating, and deleting client users.'),
                jsonb_build_object('key', 'client_view_users', 'name', 'View Users', 'is_enabled', v_client_view_users, 'tooltip', 'Allows viewing client users list.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Customers',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_customers', 'name', 'Manage Customers', 'is_enabled', v_client_manage_customers, 'tooltip', 'Allows managing customer profiles and records.'),
                jsonb_build_object('key', 'client_view_customers', 'name', 'View Customers', 'is_enabled', v_client_view_customers, 'tooltip', 'Allows viewing customer profiles and details.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Vendors',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_vendors', 'name', 'Manage Vendors', 'is_enabled', v_client_manage_vendors, 'tooltip', 'Allows managing vendor profiles.'),
                jsonb_build_object('key', 'client_view_vendors', 'name', 'View Vendors', 'is_enabled', v_client_view_vendors, 'tooltip', 'Allows viewing vendor profiles and details.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Vehicles',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_vehicle', 'name', 'Manage Vehicle', 'is_enabled', v_client_manage_vehicle, 'tooltip', 'Allows managing vehicles.'),
                jsonb_build_object('key', 'client_view_vehicle', 'name', 'View Vehicle', 'is_enabled', v_client_view_vehicle, 'tooltip', 'Allows viewing registered vehicles.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Browsers',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_browsers', 'name', 'Manage Browsers', 'is_enabled', v_client_manage_browsers, 'tooltip', 'Full browser access: manage trips, transfers, loading fuel, vehicles, sales, and create/manage browser invoices.'),
                jsonb_build_object('key', 'client_view_browsers', 'name', 'View Browsers', 'is_enabled', v_client_view_browsers, 'tooltip', 'Allows viewing browser trips, loading history, transfers, sales, and vehicles.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Load Browsers',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_load_browser', 'name', 'Manage Load Browser', 'is_enabled', v_client_manage_load_browser, 'tooltip', 'Allows editing and deleting shift browser load entries.'),
                jsonb_build_object('key', 'client_create_load_browser', 'name', 'Create and View Own Load Browser', 'is_enabled', v_client_create_load_browser, 'tooltip', 'Allows loading fuel into browsers inside shift/quick actions and viewing own load entries.'),
                jsonb_build_object('key', 'client_view_own_load_browser', 'name', 'View Own Load Browser', 'is_enabled', v_client_view_own_load_browser, 'tooltip', 'Allows viewing own browser loading entries inside shift.'),
                jsonb_build_object('key', 'client_view_all_load_browser', 'name', 'View All Load Browser', 'is_enabled', v_client_view_all_load_browser, 'tooltip', 'Allows viewing all shift browser loading entries.'),
                jsonb_build_object('key', 'client_load_browser_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_load_browser_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift to load browsers.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Browser Sales',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_browser_sale', 'name', 'Manage Browser Sale', 'is_enabled', v_client_manage_browser_sale, 'tooltip', 'Allows recording, editing, and deleting public and debit browser sales without creating invoices.'),
                jsonb_build_object('key', 'client_view_browser_sale', 'name', 'View Browser Sale', 'is_enabled', v_client_view_browser_sale, 'tooltip', 'Allows viewing browser trips and public/debit sales history without creating invoices.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Products',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_products', 'name', 'Manage Products', 'is_enabled', v_client_manage_products, 'tooltip', 'Allows managing products, fuel types, and stock history.'),
                jsonb_build_object('key', 'client_view_products', 'name', 'View Products', 'is_enabled', v_client_view_products, 'tooltip', 'Allows viewing product list, fuel types, and stock details.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Fuel Types',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_fuel_types', 'name', 'Manage Fuel Types', 'is_enabled', v_client_manage_fuel_types, 'tooltip', 'Allows managing fuel types.'),
                jsonb_build_object('key', 'client_view_fuel_types', 'name', 'View Fuel Types', 'is_enabled', v_client_view_fuel_types, 'tooltip', 'Allows viewing fuel types.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Shift Types',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_shift_types', 'name', 'Manage Shift Types', 'is_enabled', v_client_manage_shift_types, 'tooltip', 'Allows managing shift types.'),
                jsonb_build_object('key', 'client_view_shift_types', 'name', 'View Shift Types', 'is_enabled', v_client_view_shift_types, 'tooltip', 'Allows viewing shift types.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Payment Types',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_payment_types', 'name', 'Manage Payment Types', 'is_enabled', v_client_manage_payment_types, 'tooltip', 'Allows managing payment types.'),
                jsonb_build_object('key', 'client_view_payment_types', 'name', 'View Payment Types', 'is_enabled', v_client_view_payment_types, 'tooltip', 'Allows viewing payment types.')
            )
        ),
        
        
          jsonb_build_object(
            'module_name', 'Operation',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_operation', 'name', 'Manage Operation', 'is_enabled', v_client_manage_operation, 'tooltip', 'Full access to manage all station operations.'),
                jsonb_build_object('key', 'client_manage_fuel_prices', 'name', 'Manage Fuel Prices', 'is_enabled', v_client_manage_fuel_prices, 'tooltip', 'Allows updating daily fuel prices.'),
                jsonb_build_object('key', 'client_view_fuel_prices', 'name', 'View Fuel Prices', 'is_enabled', v_client_view_fuel_prices, 'tooltip', 'Allows viewing daily fuel price updates.'),
                jsonb_build_object('key', 'client_view_nozzle_reading', 'name', 'View Nozzle Reading', 'is_enabled', v_client_view_nozzle_reading, 'tooltip', 'Allows viewing nozzle meter readings.'),
                jsonb_build_object('key', 'client_manage_tank_operation', 'name', 'Manage Tank Operation', 'is_enabled', v_client_manage_tank_operation, 'tooltip', 'Allows updating tank operations and dip measurements.'),
                jsonb_build_object('key', 'client_view_tank_operation', 'name', 'View Tank Operation', 'is_enabled', v_client_view_tank_operation, 'tooltip', 'Allows viewing fuel tank dip readings and inventory.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Shift',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_shift', 'name', 'Manage Shift', 'is_enabled', v_client_manage_shift, 'tooltip', 'Allows starting, stopping, and editing shift assignments.'),
                jsonb_build_object('key', 'client_view_shift_overview', 'name', 'View Shift Overview', 'is_enabled', v_client_view_shift_overview, 'tooltip', 'Allows viewing high level shift summary metrics.'),
                jsonb_build_object('key', 'client_view_all_shift', 'name', 'View All Shift', 'is_enabled', v_client_view_all_shift, 'tooltip', 'Allows viewing shift records of all fillers across the station.'),
                jsonb_build_object('key', 'client_view_own_shift', 'name', 'View Own Shift', 'is_enabled', v_client_view_own_shift, 'tooltip', 'Allows viewing shift records assigned to logged in user.')
            )
        ),
          jsonb_build_object(
            'module_name', 'Debit Invoice',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_debit_invoice', 'name', 'Manage Debit Invoice', 'is_enabled', v_client_manage_debit_invoice, 'tooltip', 'Allows managing and updating debit invoices.'),
                jsonb_build_object('key', 'client_create_debit_invoice', 'name', 'Create and View Own Debit Invoice', 'is_enabled', v_client_create_debit_invoice, 'tooltip', 'Allows generating and viewing own debit invoices.'),
                jsonb_build_object('key', 'client_view_all_debit_invoice', 'name', 'View All Debit Invoice', 'is_enabled', v_client_view_all_debit_invoice, 'tooltip', 'Allows viewing all station debit invoices.'),
                jsonb_build_object('key', 'client_debit_invoice_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_debit_invoice_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for shift debit invoices.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Non-Revenue Fueling',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_non_revenue_fueling', 'name', 'Manage Non-Revenue Fueling', 'is_enabled', v_client_manage_non_revenue_fueling, 'tooltip', 'Allows editing non-revenue fueling entries.'),
                jsonb_build_object('key', 'client_create_non_revenue_fueling', 'name', 'Create and View Own Non-Revenue Fueling', 'is_enabled', v_client_create_non_revenue_fueling, 'tooltip', 'Allows recording and viewing own non-revenue fueling entries.'),
                jsonb_build_object('key', 'client_view_all_non_revenue_fueling', 'name', 'View All Non-Revenue Fueling', 'is_enabled', v_client_view_all_non_revenue_fueling, 'tooltip', 'Allows viewing all non-revenue fueling records.'),
                jsonb_build_object('key', 'client_create_non_revenue_invoice', 'name', 'Create Self Use invoice', 'is_enabled', v_client_create_non_revenue_invoice, 'tooltip', 'Allows generating self-use invoices for non-revenue fueling.'),
                jsonb_build_object('key', 'client_non_revenue_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_non_revenue_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for non-revenue fueling.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Testing Transaction',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_testing_transaction', 'name', 'Manage Testing Transaction', 'is_enabled', v_client_manage_testing_transaction, 'tooltip', 'Allows editing and deleting shift testing transaction entries.'),
                jsonb_build_object('key', 'client_create_testing_transaction', 'name', 'Create and View Own Test Fuel Transaction', 'is_enabled', v_client_create_testing_transaction, 'tooltip', 'Allows recording and viewing own shift test fuel transaction entries.'),
                jsonb_build_object('key', 'client_view_testing_transaction', 'name', 'View Testing Transaction', 'is_enabled', v_client_view_testing_transaction, 'tooltip', 'Allows viewing shift testing transaction records.'),
                jsonb_build_object('key', 'client_testing_transaction_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_testing_transaction_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for testing transactions.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Self Use Transaction',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_self_use_transaction', 'name', 'Manage Self Use Transaction', 'is_enabled', v_client_manage_self_use_transaction, 'tooltip', 'Allows editing and deleting shift self-use transaction entries.'),
                jsonb_build_object('key', 'client_create_self_use_transaction', 'name', 'Create and View Own Self Use Transaction', 'is_enabled', v_client_create_self_use_transaction, 'tooltip', 'Allows recording and viewing own shift self-use transaction entries.'),
                jsonb_build_object('key', 'client_view_self_use_transaction', 'name', 'View Self Use Transaction', 'is_enabled', v_client_view_self_use_transaction, 'tooltip', 'Allows viewing shift self-use transaction records.'),
                jsonb_build_object('key', 'client_self_use_transaction_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_self_use_transaction_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for self-use transactions.')
            )
        ),
      
        jsonb_build_object(
            'module_name', 'Transaction',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_transaction', 'name', 'Manage Transaction', 'is_enabled', v_client_manage_transaction, 'tooltip', 'Allows editing or cancelling completed transactions.'),
                jsonb_build_object('key', 'client_create_transaction', 'name', 'Create and View Own Transaction', 'is_enabled', v_client_create_transaction, 'tooltip', 'Allows entering and viewing own fuel sale transactions.'),
                jsonb_build_object('key', 'client_view_all_transaction', 'name', 'View All Transaction', 'is_enabled', v_client_view_all_transaction, 'tooltip', 'Allows viewing all transactions across the station.'),
                jsonb_build_object('key', 'client_transaction_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_transaction_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for transactions.')
            )
        ),
           jsonb_build_object(
            'module_name', 'Nozzle & Collection Summary',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_and_verify_transaction', 'name', 'Manage and Verify Transaction', 'is_enabled', v_client_manage_and_verify_transaction, 'tooltip', 'Allows verifying sales transactions against nozzle readings.'),
                jsonb_build_object('key', 'client_view_nozzle_and_collection_summary', 'name', 'View Nozzle & Collection Summary', 'is_enabled', v_client_view_nozzle_and_collection_summary, 'tooltip', 'Allows viewing cumulative nozzle meter readings & collection summaries.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Product Sale',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_product_sale', 'name', 'Manage Product Sale', 'is_enabled', v_client_manage_product_sale, 'tooltip', 'Allows editing product sale records.'),
                jsonb_build_object('key', 'client_create_product_sale', 'name', 'Create and View Own Product Sale', 'is_enabled', v_client_create_product_sale, 'tooltip', 'Allows recording and viewing own non-fuel product sales.'),
                jsonb_build_object('key', 'client_view_all_product_sale', 'name', 'View All Product Sale', 'is_enabled', v_client_view_all_product_sale, 'tooltip', 'Allows viewing all product sales.'),
                jsonb_build_object('key', 'client_product_sale_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_product_sale_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for product sales.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Cash Handover',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_cash_handover', 'name', 'Manage Cash Handover', 'is_enabled', v_client_manage_cash_handover, 'tooltip', 'Allows verifying and managing cash handovers.'),
                jsonb_build_object('key', 'client_create_cash_handover', 'name', 'Create and View Own Cash Handover', 'is_enabled', v_client_create_cash_handover, 'tooltip', 'Allows recording and viewing own cash handover entries.'),
                jsonb_build_object('key', 'client_view_all_cash_handover', 'name', 'View All Cash Handover', 'is_enabled', v_client_view_all_cash_handover, 'tooltip', 'Allows viewing all cash handovers.'),
                jsonb_build_object('key', 'client_cash_handover_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_cash_handover_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for shift cash handovers.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Invoices',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_invoices', 'name', 'Manage Invoices', 'is_enabled', v_client_manage_invoices, 'tooltip', 'Allows managing, updating, and cancelling customer invoices.'),
                jsonb_build_object('key', 'client_create_invoice', 'name', 'Create and View Own Invoice', 'is_enabled', v_client_create_invoice, 'tooltip', 'Allows generating and viewing own customer invoices.'),
                jsonb_build_object('key', 'client_view_all_invoices', 'name', 'View All Invoices', 'is_enabled', v_client_view_all_invoices, 'tooltip', 'Allows viewing all customer invoices across the station.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Bills',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_bills', 'name', 'Manage Bills', 'is_enabled', v_client_manage_bills, 'tooltip', 'Allows managing, updating, and cancelling vendor bills.'),
                jsonb_build_object('key', 'client_create_bill', 'name', 'Create and View Own Bill', 'is_enabled', v_client_create_bill, 'tooltip', 'Allows generating and viewing own vendor bills.'),
                jsonb_build_object('key', 'client_view_all_bills', 'name', 'View All Bills', 'is_enabled', v_client_view_all_bills, 'tooltip', 'Allows viewing all vendor bills across the station.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Payments',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_payments', 'name', 'Manage Payments', 'is_enabled', v_client_manage_payments, 'tooltip', 'Allows editing, confirming, and cancelling payments.'),
                jsonb_build_object('key', 'client_create_payment', 'name', 'Create Payment', 'is_enabled', v_client_create_payment, 'tooltip', 'Allows recording and registering new payments.'),
                jsonb_build_object('key', 'client_view_payments', 'name', 'View Payments', 'is_enabled', v_client_view_payments, 'tooltip', 'Allows viewing payment records and history.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Chat',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_invite_to_chat', 'name', 'Invite To Chat', 'is_enabled', v_client_invite_to_chat, 'tooltip', 'Allows inviting users, customers, and vendors to Cloakroom chat.'),
                jsonb_build_object('key', 'client_can_chat', 'name', 'Can Chat', 'is_enabled', v_client_can_chat, 'tooltip', 'Allows chatting with connected users, customers, and vendors in Cloakroom.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Reporting',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_vat_report', 'name', 'Manage VAT', 'is_enabled', v_client_manage_vat_report, 'tooltip', 'Allows viewing VAT reports, ledgers, settings, and managing VAT statements.'),
                jsonb_build_object('key', 'client_manage_gst_report', 'name', 'Manage GST', 'is_enabled', v_client_manage_gst_report, 'tooltip', 'Allows viewing GST reports, ledgers, settings, and managing GST statements.'),
                jsonb_build_object('key', 'client_manage_partner_ledger', 'name', 'Manage Partner Ledger', 'is_enabled', v_client_manage_partner_ledger, 'tooltip', 'Allows viewing, previewing, and printing customer and vendor partner ledgers.'),
                jsonb_build_object('key', 'client_manage_dssr_report', 'name', 'Manage DSSR', 'is_enabled', v_client_manage_dssr_report, 'tooltip', 'Allows viewing Daily Sales and Stock Register (DSSR) reports.'),
                jsonb_build_object('key', 'client_manage_sales_register', 'name', 'Manage Sales Register', 'is_enabled', v_client_manage_sales_register, 'tooltip', 'Allows viewing consolidated daily and monthly Sales Register reports.')
            )
        )
     
    );

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'role_name', v_role_name,
        'access_rights', v_access_rights
    );
END;
$BODY$; 


---------------------------- Get Client User Role Dropdown ----------------------------
DROP PROCEDURE IF EXISTS public.get_client_user_role_dropdown;
CREATE OR REPLACE PROCEDURE public.get_client_user_role_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_records JSONB;
BEGIN
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB) INTO v_records
    FROM (
        SELECT ur.id, ur.name
        FROM user_role ur
        JOIN user_type ut ON ut.id = ur.type_id
        WHERE LOWER(ut.name) = 'client'
          AND COALESCE(ur.is_template, FALSE) = FALSE
          AND (
              (v_industry_id IS NULL AND ur.industry_id IS NULL)
              OR (
                  v_industry_id IS NOT NULL
                  AND v_industry_id > 0
                  AND (ur.industry_id = v_industry_id OR ur.industry_id IS NULL)
              )
          )
        ORDER BY ur.name ASC, ur.id DESC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;


-- ====================================
-- TEMPLATE ROLES
-- ====================================

DROP PROCEDURE IF EXISTS public.create_client_user_role_template;
CREATE OR REPLACE PROCEDURE public.create_client_user_role_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    client_type_id INT;
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Role name is required.');
        RETURN;
    END IF;

    IF LOWER(TRIM(v_name)) = 'owner' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'You cannot manually create an Owner role.');
        RETURN;
    END IF;

    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    IF client_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user type not found.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM user_role 
        WHERE LOWER(name) = LOWER(v_name) 
          AND type_id = client_type_id 
          AND is_template = TRUE
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role already exists with the same name.');
        RETURN;
    END IF;

    INSERT INTO user_role (
        is_template, name, type_id, industry_id,
        -- Legacy & Core Module Access Rights
        client_view_users, client_manage_users, client_view_roles, client_manage_roles,
        -- Layout
        client_manage_layout, client_view_layout, client_view_positional_layout,
        -- Shift
        client_view_own_shift, client_view_all_shift, client_manage_shift, client_view_shift_overview,
        -- Non-Revenue Fueling
        client_create_non_revenue_fueling, client_view_own_non_revenue_fueling, client_view_all_non_revenue_fueling, client_manage_non_revenue_fueling, client_create_non_revenue_invoice,
        -- Debit Invoice
        client_create_debit_invoice, client_view_own_debit_invoice, client_view_all_debit_invoice, client_manage_debit_invoice,
        -- Products & Stock
        client_view_products, client_manage_products,
        -- Fuel Types
        client_view_fuel_types, client_manage_fuel_types,
        -- Shift Types
        client_view_shift_types, client_manage_shift_types,
        -- Payment Types
        client_view_payment_types, client_manage_payment_types,
        -- Configuration
        client_view_configuration, client_manage_configuration,
        -- Operation
        client_manage_operation, client_view_fuel_prices, client_manage_fuel_prices, client_view_nozzle_reading, client_view_tank_operation, client_manage_tank_operation,
        -- Transaction
        client_create_transaction, client_view_own_transaction, client_view_all_transaction, client_manage_transaction,
        -- Product Sale
        client_create_product_sale, client_view_own_product_sale, client_view_all_product_sale, client_manage_product_sale,
        -- Cash Handover
        client_create_cash_handover, client_view_own_cash_handover, client_view_all_cash_handover, client_manage_cash_handover,
        -- Nozzle & Collection Summary
        client_view_nozzle_and_collection_summary, client_manage_and_verify_transaction,
        -- Browsers
        client_view_browsers, client_manage_browsers,
        -- Load Browsers
        client_create_load_browser, client_view_own_load_browser, client_view_all_load_browser, client_manage_load_browser, client_load_browser_must_be_shift_member,
        -- Shift Member Enforcement Flags
        client_transaction_must_be_shift_member, client_non_revenue_must_be_shift_member, client_testing_transaction_must_be_shift_member,
        client_self_use_transaction_must_be_shift_member, client_debit_invoice_must_be_shift_member, client_product_sale_must_be_shift_member,
        client_cash_handover_must_be_shift_member,
        -- Customers
        client_view_customers, client_manage_customers,
        -- Vendors
        client_view_vendors, client_manage_vendors,
        -- Granular Client Panel Permissions (Manage/View)
        client_view_vehicle, client_manage_vehicle,
        client_view_browser_sale, client_manage_browser_sale, client_create_browser_sale_invoice,
        -- Invoices, Bills, Payments Modules
        client_manage_invoices, client_create_invoice, client_view_all_invoices, client_view_own_invoices,
        client_manage_bills, client_create_bill, client_view_all_bills, client_view_own_bills,
        client_manage_payments, client_create_payment, client_view_payments,
        -- Testing & Self Use Transactions Modules
        client_manage_testing_transaction, client_create_testing_transaction, client_view_testing_transaction,
        client_manage_self_use_transaction, client_create_self_use_transaction, client_view_self_use_transaction,
        -- Chat Module
        client_invite_to_chat, client_can_chat,
        -- Reporting Module
        client_manage_vat_report, client_manage_gst_report, client_manage_partner_ledger,
        client_manage_dssr_report, client_manage_sales_register
    ) VALUES (
        TRUE, v_name, client_type_id, NULL,
        COALESCE((local_result->>'client_view_users')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_users')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_roles')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_roles')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_layout')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_layout')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_positional_layout')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_shift')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_shift')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_shift')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_shift_overview')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_non_revenue_fueling')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_non_revenue_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_debit_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_products')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_products')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_fuel_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_fuel_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_shift_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_shift_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_payment_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_payment_types')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_configuration')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_configuration')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_operation')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_fuel_prices')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_fuel_prices')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_nozzle_reading')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_tank_operation')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_tank_operation')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_product_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_cash_handover')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_nozzle_and_collection_summary')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_and_verify_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_browsers')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_browsers')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_load_browser')::BOOLEAN, false),
        COALESCE((local_result->>'client_load_browser_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_transaction_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_non_revenue_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_testing_transaction_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_self_use_transaction_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_debit_invoice_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_product_sale_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_cash_handover_must_be_shift_member')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_customers')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_customers')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_vendors')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_vendors')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_vehicle')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_vehicle')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_browser_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_browser_sale')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_browser_sale_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_invoices')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_invoice')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_invoices')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_invoices')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_bills')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_bill')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_all_bills')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_own_bills')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_payments')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_payment')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_payments')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_testing_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_testing_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_testing_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_self_use_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_create_self_use_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_view_self_use_transaction')::BOOLEAN, false),
        COALESCE((local_result->>'client_invite_to_chat')::BOOLEAN, false),
        COALESCE((local_result->>'client_can_chat')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_vat_report')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_gst_report')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_partner_ledger')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_dssr_report')::BOOLEAN, false),
        COALESCE((local_result->>'client_manage_sales_register')::BOOLEAN, false)
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0, 'status', true, 'message', 'Client user role created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_client_user_role_list_template;
CREATE OR REPLACE PROCEDURE public.get_client_user_role_list_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(ur.id) INTO v_total_records
    FROM user_role ur
    JOIN user_type ut ON ut.id = ur.type_id
    WHERE (v_id IS NULL OR ur.id = v_id)
      AND ((v_industry_id IS NULL AND ur.industry_id IS NULL) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND ur.industry_id = v_industry_id))
      AND (v_search IS NULL OR TRIM(v_search) = '' OR ur.name ILIKE '%' || v_search || '%')
      AND LOWER(ut.name) = 'client'
          AND ur.is_template = TRUE;

    v_total_pages := CASE WHEN v_total_records > 0 THEN CEIL(v_total_records::DECIMAL / v_limit::DECIMAL) ELSE 0 END;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB) INTO v_records
    FROM (
        SELECT ur.id, ur.name
        FROM user_role ur
        JOIN user_type ut ON ut.id = ur.type_id
        LEFT JOIN industry fs ON fs.id = ur.industry_id
        WHERE (v_id IS NULL OR ur.id = v_id)
          AND ((v_industry_id IS NULL AND ur.industry_id IS NULL) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND ur.industry_id = v_industry_id))
          AND (v_search IS NULL OR TRIM(v_search) = '' OR ur.name ILIKE '%' || v_search || '%')
          AND LOWER(ut.name) = 'client'
          AND ur.is_template = TRUE
        ORDER BY ur.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'code', 0, 'status', true, 'total_records', v_total_records,
        'total_pages', v_total_pages, 'page_size', v_limit, 'data', v_records
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_client_user_role_template;
CREATE OR REPLACE PROCEDURE public.update_client_user_role_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    client_type_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role ID is required.');
        RETURN;
    END IF;

    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    IF client_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user type not found.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND type_id = client_type_id AND is_template = TRUE) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user role record not found.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND LOWER(TRIM(name)) = 'owner') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The Owner role cannot be modified.');
        RETURN;
    END IF;

    IF v_name IS NOT NULL AND TRIM(v_name) != '' THEN

        IF LOWER(TRIM(v_name)) = 'owner' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'You cannot rename a role to Owner.');
            RETURN;
        END IF;

        IF EXISTS (
            SELECT 1 FROM user_role
            WHERE LOWER(name) = LOWER(v_name)
              AND type_id = client_type_id AND is_template = TRUE
              AND (
                (COALESCE(v_industry_id, (SELECT industry_id FROM user_role WHERE id = v_id)) IS NULL AND industry_id IS NULL)
                OR (industry_id = COALESCE(v_industry_id, (SELECT industry_id FROM user_role WHERE id = v_id)))
              )
              AND id != v_id
            LIMIT 1
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role already exists with the same name.');
            RETURN;
        END IF;
    END IF;

    UPDATE user_role
    SET name = COALESCE(NULLIF(v_name, ''), name),
        type_id = client_type_id,
        
        client_view_users = COALESCE((local_result->>'client_view_users')::BOOLEAN, client_view_users),
        client_manage_users = COALESCE((local_result->>'client_manage_users')::BOOLEAN, client_manage_users),
        client_view_roles = COALESCE((local_result->>'client_view_roles')::BOOLEAN, client_view_roles),
        client_manage_roles = COALESCE((local_result->>'client_manage_roles')::BOOLEAN, client_manage_roles),
        client_manage_layout = COALESCE((local_result->>'client_manage_layout')::BOOLEAN, client_manage_layout),
        client_view_layout = COALESCE((local_result->>'client_view_layout')::BOOLEAN, client_view_layout),
        client_view_positional_layout = COALESCE((local_result->>'client_view_positional_layout')::BOOLEAN, client_view_positional_layout),
        client_view_own_shift = COALESCE((local_result->>'client_view_own_shift')::BOOLEAN, client_view_own_shift),
        client_view_all_shift = COALESCE((local_result->>'client_view_all_shift')::BOOLEAN, client_view_all_shift),
        client_manage_shift = COALESCE((local_result->>'client_manage_shift')::BOOLEAN, client_manage_shift),
        client_view_shift_overview = COALESCE((local_result->>'client_view_shift_overview')::BOOLEAN, client_view_shift_overview),
        client_create_non_revenue_fueling = COALESCE((local_result->>'client_create_non_revenue_fueling')::BOOLEAN, client_create_non_revenue_fueling),
        client_view_own_non_revenue_fueling = COALESCE((local_result->>'client_view_own_non_revenue_fueling')::BOOLEAN, client_view_own_non_revenue_fueling),
        client_view_all_non_revenue_fueling = COALESCE((local_result->>'client_view_all_non_revenue_fueling')::BOOLEAN, client_view_all_non_revenue_fueling),
        client_manage_non_revenue_fueling = COALESCE((local_result->>'client_manage_non_revenue_fueling')::BOOLEAN, client_manage_non_revenue_fueling),
        client_create_non_revenue_invoice = COALESCE((local_result->>'client_create_non_revenue_invoice')::BOOLEAN, client_create_non_revenue_invoice),
        client_create_debit_invoice = COALESCE((local_result->>'client_create_debit_invoice')::BOOLEAN, client_create_debit_invoice),
        client_view_own_debit_invoice = COALESCE((local_result->>'client_view_own_debit_invoice')::BOOLEAN, client_view_own_debit_invoice),
        client_view_all_debit_invoice = COALESCE((local_result->>'client_view_all_debit_invoice')::BOOLEAN, client_view_all_debit_invoice),
        client_manage_debit_invoice = COALESCE((local_result->>'client_manage_debit_invoice')::BOOLEAN, client_manage_debit_invoice),
        client_view_products = COALESCE((local_result->>'client_view_products')::BOOLEAN, client_view_products),
        client_manage_products = COALESCE((local_result->>'client_manage_products')::BOOLEAN, client_manage_products),
        client_view_fuel_types = COALESCE((local_result->>'client_view_fuel_types')::BOOLEAN, client_view_fuel_types),
        client_manage_fuel_types = COALESCE((local_result->>'client_manage_fuel_types')::BOOLEAN, client_manage_fuel_types),
        client_view_shift_types = COALESCE((local_result->>'client_view_shift_types')::BOOLEAN, client_view_shift_types),
        client_manage_shift_types = COALESCE((local_result->>'client_manage_shift_types')::BOOLEAN, client_manage_shift_types),
        client_view_payment_types = COALESCE((local_result->>'client_view_payment_types')::BOOLEAN, client_view_payment_types),
        client_manage_payment_types = COALESCE((local_result->>'client_manage_payment_types')::BOOLEAN, client_manage_payment_types),
        client_view_configuration = COALESCE((local_result->>'client_view_configuration')::BOOLEAN, client_view_configuration),
        client_manage_configuration = COALESCE((local_result->>'client_manage_configuration')::BOOLEAN, client_manage_configuration),
        client_manage_operation = COALESCE((local_result->>'client_manage_operation')::BOOLEAN, client_manage_operation),
        client_view_fuel_prices = COALESCE((local_result->>'client_view_fuel_prices')::BOOLEAN, client_view_fuel_prices),
        client_manage_fuel_prices = COALESCE((local_result->>'client_manage_fuel_prices')::BOOLEAN, client_manage_fuel_prices),
        client_view_nozzle_reading = COALESCE((local_result->>'client_view_nozzle_reading')::BOOLEAN, client_view_nozzle_reading),
        client_view_tank_operation = COALESCE((local_result->>'client_view_tank_operation')::BOOLEAN, client_view_tank_operation),
        client_manage_tank_operation = COALESCE((local_result->>'client_manage_tank_operation')::BOOLEAN, client_manage_tank_operation),
        client_create_transaction = COALESCE((local_result->>'client_create_transaction')::BOOLEAN, client_create_transaction),
        client_view_own_transaction = COALESCE((local_result->>'client_view_own_transaction')::BOOLEAN, client_view_own_transaction),
        client_view_all_transaction = COALESCE((local_result->>'client_view_all_transaction')::BOOLEAN, client_view_all_transaction),
        client_manage_transaction = COALESCE((local_result->>'client_manage_transaction')::BOOLEAN, client_manage_transaction),
        client_create_product_sale = COALESCE((local_result->>'client_create_product_sale')::BOOLEAN, client_create_product_sale),
        client_view_own_product_sale = COALESCE((local_result->>'client_view_own_product_sale')::BOOLEAN, client_view_own_product_sale),
        client_view_all_product_sale = COALESCE((local_result->>'client_view_all_product_sale')::BOOLEAN, client_view_all_product_sale),
        client_manage_product_sale = COALESCE((local_result->>'client_manage_product_sale')::BOOLEAN, client_manage_product_sale),
        client_create_cash_handover = COALESCE((local_result->>'client_create_cash_handover')::BOOLEAN, client_create_cash_handover),
        client_view_own_cash_handover = COALESCE((local_result->>'client_view_own_cash_handover')::BOOLEAN, client_view_own_cash_handover),
        client_view_all_cash_handover = COALESCE((local_result->>'client_view_all_cash_handover')::BOOLEAN, client_view_all_cash_handover),
        client_manage_cash_handover = COALESCE((local_result->>'client_manage_cash_handover')::BOOLEAN, client_manage_cash_handover),
        client_view_nozzle_and_collection_summary = COALESCE((local_result->>'client_view_nozzle_and_collection_summary')::BOOLEAN, client_view_nozzle_and_collection_summary),
        client_manage_and_verify_transaction = COALESCE((local_result->>'client_manage_and_verify_transaction')::BOOLEAN, client_manage_and_verify_transaction),
        client_view_browsers = COALESCE((local_result->>'client_view_browsers')::BOOLEAN, client_view_browsers),
        client_manage_browsers = COALESCE((local_result->>'client_manage_browsers')::BOOLEAN, client_manage_browsers),
        client_create_load_browser = COALESCE((local_result->>'client_create_load_browser')::BOOLEAN, client_create_load_browser),
        client_view_own_load_browser = COALESCE((local_result->>'client_view_own_load_browser')::BOOLEAN, client_view_own_load_browser),
        client_view_all_load_browser = COALESCE((local_result->>'client_view_all_load_browser')::BOOLEAN, client_view_all_load_browser),
        client_manage_load_browser = COALESCE((local_result->>'client_manage_load_browser')::BOOLEAN, client_manage_load_browser),
        client_load_browser_must_be_shift_member = COALESCE((local_result->>'client_load_browser_must_be_shift_member')::BOOLEAN, client_load_browser_must_be_shift_member),
        client_transaction_must_be_shift_member = COALESCE((local_result->>'client_transaction_must_be_shift_member')::BOOLEAN, client_transaction_must_be_shift_member),
        client_non_revenue_must_be_shift_member = COALESCE((local_result->>'client_non_revenue_must_be_shift_member')::BOOLEAN, client_non_revenue_must_be_shift_member),
        client_testing_transaction_must_be_shift_member = COALESCE((local_result->>'client_testing_transaction_must_be_shift_member')::BOOLEAN, client_testing_transaction_must_be_shift_member),
        client_self_use_transaction_must_be_shift_member = COALESCE((local_result->>'client_self_use_transaction_must_be_shift_member')::BOOLEAN, client_self_use_transaction_must_be_shift_member),
        client_debit_invoice_must_be_shift_member = COALESCE((local_result->>'client_debit_invoice_must_be_shift_member')::BOOLEAN, client_debit_invoice_must_be_shift_member),
        client_product_sale_must_be_shift_member = COALESCE((local_result->>'client_product_sale_must_be_shift_member')::BOOLEAN, client_product_sale_must_be_shift_member),
        client_cash_handover_must_be_shift_member = COALESCE((local_result->>'client_cash_handover_must_be_shift_member')::BOOLEAN, client_cash_handover_must_be_shift_member),
        client_view_customers = COALESCE((local_result->>'client_view_customers')::BOOLEAN, client_view_customers),
        client_manage_customers = COALESCE((local_result->>'client_manage_customers')::BOOLEAN, client_manage_customers),
        client_view_vendors = COALESCE((local_result->>'client_view_vendors')::BOOLEAN, client_view_vendors),
        client_manage_vendors = COALESCE((local_result->>'client_manage_vendors')::BOOLEAN, client_manage_vendors),
        client_view_vehicle = COALESCE((local_result->>'client_view_vehicle')::BOOLEAN, client_view_vehicle),
        client_manage_vehicle = COALESCE((local_result->>'client_manage_vehicle')::BOOLEAN, client_manage_vehicle),
        client_view_browser_sale = COALESCE((local_result->>'client_view_browser_sale')::BOOLEAN, client_view_browser_sale),
        client_manage_browser_sale = COALESCE((local_result->>'client_manage_browser_sale')::BOOLEAN, client_manage_browser_sale),
        client_create_browser_sale_invoice = COALESCE((local_result->>'client_create_browser_sale_invoice')::BOOLEAN, client_create_browser_sale_invoice),
        client_manage_invoices = COALESCE((local_result->>'client_manage_invoices')::BOOLEAN, client_manage_invoices),
        client_create_invoice = COALESCE((local_result->>'client_create_invoice')::BOOLEAN, client_create_invoice),
        client_view_all_invoices = COALESCE((local_result->>'client_view_all_invoices')::BOOLEAN, client_view_all_invoices),
        client_view_own_invoices = COALESCE((local_result->>'client_view_own_invoices')::BOOLEAN, client_view_own_invoices),
        client_manage_bills = COALESCE((local_result->>'client_manage_bills')::BOOLEAN, client_manage_bills),
        client_create_bill = COALESCE((local_result->>'client_create_bill')::BOOLEAN, client_create_bill),
        client_view_all_bills = COALESCE((local_result->>'client_view_all_bills')::BOOLEAN, client_view_all_bills),
        client_view_own_bills = COALESCE((local_result->>'client_view_own_bills')::BOOLEAN, client_view_own_bills),
        client_manage_payments = COALESCE((local_result->>'client_manage_payments')::BOOLEAN, client_manage_payments),
        client_create_payment = COALESCE((local_result->>'client_create_payment')::BOOLEAN, client_create_payment),
        client_view_payments = COALESCE((local_result->>'client_view_payments')::BOOLEAN, client_view_payments),
        client_manage_testing_transaction = COALESCE((local_result->>'client_manage_testing_transaction')::BOOLEAN, client_manage_testing_transaction),
        client_create_testing_transaction = COALESCE((local_result->>'client_create_testing_transaction')::BOOLEAN, client_create_testing_transaction),
        client_view_testing_transaction = COALESCE((local_result->>'client_view_testing_transaction')::BOOLEAN, client_view_testing_transaction),
        client_manage_self_use_transaction = COALESCE((local_result->>'client_manage_self_use_transaction')::BOOLEAN, client_manage_self_use_transaction),
        client_create_self_use_transaction = COALESCE((local_result->>'client_create_self_use_transaction')::BOOLEAN, client_create_self_use_transaction),
        client_view_self_use_transaction = COALESCE((local_result->>'client_view_self_use_transaction')::BOOLEAN, client_view_self_use_transaction),
        client_invite_to_chat = COALESCE((local_result->>'client_invite_to_chat')::BOOLEAN, client_invite_to_chat),
        client_can_chat = COALESCE((local_result->>'client_can_chat')::BOOLEAN, client_can_chat),
        client_manage_vat_report = COALESCE((local_result->>'client_manage_vat_report')::BOOLEAN, client_manage_vat_report),
        client_manage_gst_report = COALESCE((local_result->>'client_manage_gst_report')::BOOLEAN, client_manage_gst_report),
        client_manage_partner_ledger = COALESCE((local_result->>'client_manage_partner_ledger')::BOOLEAN, client_manage_partner_ledger),
        client_manage_dssr_report = COALESCE((local_result->>'client_manage_dssr_report')::BOOLEAN, client_manage_dssr_report),
        client_manage_sales_register = COALESCE((local_result->>'client_manage_sales_register')::BOOLEAN, client_manage_sales_register)
    WHERE id = v_id AND type_id = client_type_id AND is_template = TRUE;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Client user role updated successfully.');
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.delete_client_user_role_template;
CREATE OR REPLACE PROCEDURE public.delete_client_user_role_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    client_type_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User role ID is required.');
        RETURN;
    END IF;

    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    
    IF EXISTS (SELECT 1 FROM user_role WHERE id = v_id AND LOWER(TRIM(name)) = 'owner') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The Owner role cannot be deleted.');
        RETURN;
    END IF;
    
    BEGIN
        DELETE FROM user_role WHERE id = v_id AND type_id = client_type_id AND is_template = TRUE;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Client user role deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client user role record not found.');
        END IF;
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete user role because it is referenced in another table.');
    END;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_client_user_role_dropdown_template;
CREATE OR REPLACE PROCEDURE public.get_client_user_role_dropdown_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_records JSONB;
BEGIN
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB) INTO v_records
    FROM (
        SELECT ur.id, ur.name
        FROM user_role ur
        JOIN user_type ut ON ut.id = ur.type_id
        WHERE LOWER(ut.name) = 'client'
          AND ur.is_template = TRUE
        ORDER BY ur.name ASC, ur.id DESC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;


-- ====================================
-- TEMPLATE ROLES
-- ====================================

DROP PROCEDURE IF EXISTS public.get_client_user_role_form_template;
CREATE OR REPLACE PROCEDURE public.get_client_user_role_form_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_role_name VARCHAR := '';
    v_access_rights JSONB;

    -- Module 1: Layout
    v_client_manage_layout BOOLEAN := false;
    v_client_view_layout BOOLEAN := false;
    v_client_view_positional_layout BOOLEAN := false;

    -- Module 2: Shift
    v_client_view_own_shift BOOLEAN := false;
    v_client_view_all_shift BOOLEAN := false;
    v_client_manage_shift BOOLEAN := false;
    v_client_view_shift_overview BOOLEAN := false;

    -- Module 3: Non-Revenue Fueling
    v_client_create_non_revenue_fueling BOOLEAN := false;
    v_client_view_own_non_revenue_fueling BOOLEAN := false;
    v_client_view_all_non_revenue_fueling BOOLEAN := false;
    v_client_manage_non_revenue_fueling BOOLEAN := false;
    v_client_create_non_revenue_invoice BOOLEAN := false;

    -- Module 4: Debit Invoice
    v_client_create_debit_invoice BOOLEAN := false;
    v_client_view_own_debit_invoice BOOLEAN := false;
    v_client_view_all_debit_invoice BOOLEAN := false;
    v_client_manage_debit_invoice BOOLEAN := false;

    -- Module 5: Products & Stock
    v_client_view_products BOOLEAN := false;
    v_client_manage_products BOOLEAN := false;

    -- Module 6: Configuration
    v_client_view_configuration BOOLEAN := false;
    v_client_manage_configuration BOOLEAN := false;

    -- Module 7: Operation
    v_client_manage_operation BOOLEAN := false;
    v_client_view_fuel_prices BOOLEAN := false;
    v_client_manage_fuel_prices BOOLEAN := false;
    v_client_view_nozzle_reading BOOLEAN := false;
    v_client_view_tank_operation BOOLEAN := false;
    v_client_manage_tank_operation BOOLEAN := false;

    -- Module 8: Transaction
    v_client_create_transaction BOOLEAN := false;
    v_client_view_own_transaction BOOLEAN := false;
    v_client_view_all_transaction BOOLEAN := false;
    v_client_manage_transaction BOOLEAN := false;

    -- Module 9: Product Sale
    v_client_create_product_sale BOOLEAN := false;
    v_client_view_own_product_sale BOOLEAN := false;
    v_client_view_all_product_sale BOOLEAN := false;
    v_client_manage_product_sale BOOLEAN := false;

    -- Module 10: Cash Handover
    v_client_create_cash_handover BOOLEAN := false;
    v_client_view_own_cash_handover BOOLEAN := false;
    v_client_view_all_cash_handover BOOLEAN := false;
    v_client_manage_cash_handover BOOLEAN := false;

    -- Module 11: Nozzle & Collection Summary
    v_client_view_nozzle_and_collection_summary BOOLEAN := false;
    v_client_manage_and_verify_transaction BOOLEAN := false;

    -- Module 12: Browsers
    v_client_view_browsers BOOLEAN := false;
    v_client_manage_browsers BOOLEAN := false;

    -- Module 12a: Load Browsers
    v_client_create_load_browser BOOLEAN := false;
    v_client_view_own_load_browser BOOLEAN := false;
    v_client_view_all_load_browser BOOLEAN := false;
    v_client_manage_load_browser BOOLEAN := false;
    v_client_load_browser_must_be_shift_member BOOLEAN := false;

    -- Shift Member Enforcement Flags
    v_client_transaction_must_be_shift_member BOOLEAN := false;
    v_client_non_revenue_must_be_shift_member BOOLEAN := false;
    v_client_testing_transaction_must_be_shift_member BOOLEAN := false;
    v_client_self_use_transaction_must_be_shift_member BOOLEAN := false;
    v_client_debit_invoice_must_be_shift_member BOOLEAN := false;
    v_client_product_sale_must_be_shift_member BOOLEAN := false;
    v_client_cash_handover_must_be_shift_member BOOLEAN := false;

    -- Module 13: Users
    v_client_view_users BOOLEAN := false;
    v_client_manage_users BOOLEAN := false;

    -- Module 14: Roles
    v_client_view_roles BOOLEAN := false;
    v_client_manage_roles BOOLEAN := false;

    -- Module 15: Customers
    v_client_view_customers BOOLEAN := false;
    v_client_manage_customers BOOLEAN := false;

    -- Module 16: Vendors
    v_client_view_vendors BOOLEAN := false;
    v_client_manage_vendors BOOLEAN := false;

    -- Module 17: Fuel Types
    v_client_view_fuel_types BOOLEAN := false;
    v_client_manage_fuel_types BOOLEAN := false;

    -- Module 18: Shift Types
    v_client_view_shift_types BOOLEAN := false;
    v_client_manage_shift_types BOOLEAN := false;

    -- Module 19: Payment Types
    v_client_view_payment_types BOOLEAN := false;
    v_client_manage_payment_types BOOLEAN := false;

    -- Manage/View Declarations for Vehicles, Browser Sales
    v_client_view_vehicle BOOLEAN := false;
    v_client_manage_vehicle BOOLEAN := false;

    v_client_view_browser_sale BOOLEAN := false;
    v_client_manage_browser_sale BOOLEAN := false;
    v_client_create_browser_sale_invoice BOOLEAN := false;

    -- Invoices Module
    v_client_manage_invoices BOOLEAN := false;
    v_client_create_invoice BOOLEAN := false;
    v_client_view_all_invoices BOOLEAN := false;
    v_client_view_own_invoices BOOLEAN := false;

    -- Bills Module
    v_client_manage_bills BOOLEAN := false;
    v_client_create_bill BOOLEAN := false;
    v_client_view_all_bills BOOLEAN := false;
    v_client_view_own_bills BOOLEAN := false;

    -- Payments Module
    v_client_manage_payments BOOLEAN := false;
    v_client_create_payment BOOLEAN := false;
    v_client_view_payments BOOLEAN := false;

    -- Testing Transaction Module
    v_client_manage_testing_transaction BOOLEAN := false;
    v_client_create_testing_transaction BOOLEAN := false;
    v_client_view_testing_transaction BOOLEAN := false;

    -- Self Use Transaction Module
    v_client_manage_self_use_transaction BOOLEAN := false;
    v_client_create_self_use_transaction BOOLEAN := false;
    v_client_view_self_use_transaction BOOLEAN := false;

    -- Chat Module
    v_client_invite_to_chat BOOLEAN := false;
    v_client_can_chat BOOLEAN := false;

    -- Reporting Module
    v_client_manage_vat_report BOOLEAN := false;
    v_client_manage_gst_report BOOLEAN := false;
    v_client_manage_partner_ledger BOOLEAN := false;
    v_client_manage_dssr_report BOOLEAN := false;
    v_client_manage_sales_register BOOLEAN := false;
BEGIN
    IF v_id IS NOT NULL THEN
        SELECT
            COALESCE(name, ''),
            COALESCE(client_manage_layout, false),
            COALESCE(client_view_layout, false),
            COALESCE(client_view_positional_layout, false),
            COALESCE(client_view_own_shift, false),
            COALESCE(client_view_all_shift, false),
            COALESCE(client_manage_shift, false),
            COALESCE(client_view_shift_overview, false),
            COALESCE(client_create_non_revenue_fueling, false),
            COALESCE(client_view_own_non_revenue_fueling, false),
            COALESCE(client_view_all_non_revenue_fueling, false),
            COALESCE(client_manage_non_revenue_fueling, false),
            COALESCE(client_create_non_revenue_invoice, false),
            COALESCE(client_create_debit_invoice, false),
            COALESCE(client_view_own_debit_invoice, false),
            COALESCE(client_view_all_debit_invoice, false),
            COALESCE(client_manage_debit_invoice, false),
            COALESCE(client_view_products, false),
            COALESCE(client_manage_products, false),
            COALESCE(client_view_fuel_types, false),
            COALESCE(client_manage_fuel_types, false),
            COALESCE(client_view_shift_types, false),
            COALESCE(client_manage_shift_types, false),
            COALESCE(client_view_payment_types, false),
            COALESCE(client_manage_payment_types, false),
            COALESCE(client_view_configuration, false),
            COALESCE(client_manage_configuration, false),
            COALESCE(client_manage_operation, false),
            COALESCE(client_view_fuel_prices, false),
            COALESCE(client_manage_fuel_prices, false),
            COALESCE(client_view_nozzle_reading, false),
            COALESCE(client_view_tank_operation, false),
            COALESCE(client_manage_tank_operation, false),
            COALESCE(client_create_transaction, false),
            COALESCE(client_view_own_transaction, false),
            COALESCE(client_view_all_transaction, false),
            COALESCE(client_manage_transaction, false),
            COALESCE(client_create_product_sale, false),
            COALESCE(client_view_own_product_sale, false),
            COALESCE(client_view_all_product_sale, false),
            COALESCE(client_manage_product_sale, false),
            COALESCE(client_create_cash_handover, false),
            COALESCE(client_view_own_cash_handover, false),
            COALESCE(client_view_all_cash_handover, false),
            COALESCE(client_manage_cash_handover, false),
            COALESCE(client_view_nozzle_and_collection_summary, false),
            COALESCE(client_manage_and_verify_transaction, false),
            COALESCE(client_view_browsers, false),
            COALESCE(client_manage_browsers, false),
            COALESCE(client_create_load_browser, false),
            COALESCE(client_view_own_load_browser, false),
            COALESCE(client_view_all_load_browser, false),
            COALESCE(client_manage_load_browser, false),
            COALESCE(client_load_browser_must_be_shift_member, false),
            COALESCE(client_transaction_must_be_shift_member, false),
            COALESCE(client_non_revenue_must_be_shift_member, false),
            COALESCE(client_testing_transaction_must_be_shift_member, false),
            COALESCE(client_self_use_transaction_must_be_shift_member, false),
            COALESCE(client_debit_invoice_must_be_shift_member, false),
            COALESCE(client_product_sale_must_be_shift_member, false),
            COALESCE(client_cash_handover_must_be_shift_member, false),
            COALESCE(client_view_users, false),
            COALESCE(client_manage_users, false),
            COALESCE(client_view_roles, false),
            COALESCE(client_manage_roles, false),
            COALESCE(client_view_customers, false),
            COALESCE(client_manage_customers, false),
            COALESCE(client_view_vendors, false),
            COALESCE(client_manage_vendors, false),
            COALESCE(client_view_vehicle, false),
            COALESCE(client_manage_vehicle, false),
            COALESCE(client_view_browser_sale, false),
            COALESCE(client_manage_browser_sale, false),
            COALESCE(client_create_browser_sale_invoice, false),
            COALESCE(client_manage_invoices, false),
            COALESCE(client_create_invoice, false),
            COALESCE(client_view_all_invoices, false),
            COALESCE(client_view_own_invoices, false),
            COALESCE(client_manage_bills, false),
            COALESCE(client_create_bill, false),
            COALESCE(client_view_all_bills, false),
            COALESCE(client_view_own_bills, false),
            COALESCE(client_manage_payments, false),
            COALESCE(client_create_payment, false),
            COALESCE(client_view_payments, false),
            COALESCE(client_manage_testing_transaction, false),
            COALESCE(client_create_testing_transaction, false),
            COALESCE(client_view_testing_transaction, false),
            COALESCE(client_manage_self_use_transaction, false),
            COALESCE(client_create_self_use_transaction, false),
            COALESCE(client_view_self_use_transaction, false),
            COALESCE(client_invite_to_chat, false),
            COALESCE(client_can_chat, false),
            COALESCE(client_manage_vat_report, false),
            COALESCE(client_manage_gst_report, false),
            COALESCE(client_manage_partner_ledger, false),
            COALESCE(client_manage_dssr_report, false),
            COALESCE(client_manage_sales_register, false)
        INTO
            v_role_name,
            v_client_manage_layout,
            v_client_view_layout,
            v_client_view_positional_layout,
            v_client_view_own_shift,
            v_client_view_all_shift,
            v_client_manage_shift,
            v_client_view_shift_overview,
            v_client_create_non_revenue_fueling,
            v_client_view_own_non_revenue_fueling,
            v_client_view_all_non_revenue_fueling,
            v_client_manage_non_revenue_fueling,
            v_client_create_non_revenue_invoice,
            v_client_create_debit_invoice,
            v_client_view_own_debit_invoice,
            v_client_view_all_debit_invoice,
            v_client_manage_debit_invoice,
            v_client_view_products,
            v_client_manage_products,
            v_client_view_fuel_types,
            v_client_manage_fuel_types,
            v_client_view_shift_types,
            v_client_manage_shift_types,
            v_client_view_payment_types,
            v_client_manage_payment_types,
            v_client_view_configuration,
            v_client_manage_configuration,
            v_client_manage_operation,
            v_client_view_fuel_prices,
            v_client_manage_fuel_prices,
            v_client_view_nozzle_reading,
            v_client_view_tank_operation,
            v_client_manage_tank_operation,
            v_client_create_transaction,
            v_client_view_own_transaction,
            v_client_view_all_transaction,
            v_client_manage_transaction,
            v_client_create_product_sale,
            v_client_view_own_product_sale,
            v_client_view_all_product_sale,
            v_client_manage_product_sale,
            v_client_create_cash_handover,
            v_client_view_own_cash_handover,
            v_client_view_all_cash_handover,
            v_client_manage_cash_handover,
            v_client_view_nozzle_and_collection_summary,
            v_client_manage_and_verify_transaction,
            v_client_view_browsers,
            v_client_manage_browsers,
            v_client_create_load_browser,
            v_client_view_own_load_browser,
            v_client_view_all_load_browser,
            v_client_manage_load_browser,
            v_client_load_browser_must_be_shift_member,
            v_client_transaction_must_be_shift_member,
            v_client_non_revenue_must_be_shift_member,
            v_client_testing_transaction_must_be_shift_member,
            v_client_self_use_transaction_must_be_shift_member,
            v_client_debit_invoice_must_be_shift_member,
            v_client_product_sale_must_be_shift_member,
            v_client_cash_handover_must_be_shift_member,
            v_client_view_users,
            v_client_manage_users,
            v_client_view_roles,
            v_client_manage_roles,
            v_client_view_customers,
            v_client_manage_customers,
            v_client_view_vendors,
            v_client_manage_vendors,
            v_client_view_vehicle,
            v_client_manage_vehicle,
            v_client_view_browser_sale,
            v_client_manage_browser_sale,
            v_client_create_browser_sale_invoice,
            v_client_manage_invoices,
            v_client_create_invoice,
            v_client_view_all_invoices,
            v_client_view_own_invoices,
            v_client_manage_bills,
            v_client_create_bill,
            v_client_view_all_bills,
            v_client_view_own_bills,
            v_client_manage_payments,
            v_client_create_payment,
            v_client_view_payments,
            v_client_manage_testing_transaction,
            v_client_create_testing_transaction,
            v_client_view_testing_transaction,
            v_client_manage_self_use_transaction,
            v_client_create_self_use_transaction,
            v_client_view_self_use_transaction,
            v_client_invite_to_chat,
            v_client_can_chat,
            v_client_manage_vat_report,
            v_client_manage_gst_report,
            v_client_manage_partner_ledger,
            v_client_manage_dssr_report,
            v_client_manage_sales_register
        FROM user_role
        WHERE id = v_id AND is_template = TRUE;
    END IF;

    v_access_rights := jsonb_build_array(
        jsonb_build_object(
            'module_name', 'Layout',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_layout', 'name', 'Manage Layout', 'is_enabled', v_client_manage_layout, 'tooltip', 'Allows creating and modifying industry layout diagrams.'),
                jsonb_build_object('key', 'client_view_layout', 'name', 'View Fuel Layout', 'is_enabled', v_client_view_layout, 'tooltip', 'Allows viewing live industry tank and pump layout.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Roles',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_roles', 'name', 'Manage Roles', 'is_enabled', v_client_manage_roles, 'tooltip', 'Allows creating, updating, and deleting client user roles.'),
                jsonb_build_object('key', 'client_view_roles', 'name', 'View Roles', 'is_enabled', v_client_view_roles, 'tooltip', 'Allows viewing client user roles list.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Users',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_users', 'name', 'Manage Users', 'is_enabled', v_client_manage_users, 'tooltip', 'Allows creating, updating, and deleting client users.'),
                jsonb_build_object('key', 'client_view_users', 'name', 'View Users', 'is_enabled', v_client_view_users, 'tooltip', 'Allows viewing client users list.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Customers',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_customers', 'name', 'Manage Customers', 'is_enabled', v_client_manage_customers, 'tooltip', 'Allows managing customer profiles and records.'),
                jsonb_build_object('key', 'client_view_customers', 'name', 'View Customers', 'is_enabled', v_client_view_customers, 'tooltip', 'Allows viewing customer profiles and details.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Vendors',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_vendors', 'name', 'Manage Vendors', 'is_enabled', v_client_manage_vendors, 'tooltip', 'Allows managing vendor profiles.'),
                jsonb_build_object('key', 'client_view_vendors', 'name', 'View Vendors', 'is_enabled', v_client_view_vendors, 'tooltip', 'Allows viewing vendor profiles and details.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Vehicles',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_vehicle', 'name', 'Manage Vehicle', 'is_enabled', v_client_manage_vehicle, 'tooltip', 'Allows managing vehicles.'),
                jsonb_build_object('key', 'client_view_vehicle', 'name', 'View Vehicle', 'is_enabled', v_client_view_vehicle, 'tooltip', 'Allows viewing registered vehicles.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Browsers',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_browsers', 'name', 'Manage Browsers', 'is_enabled', v_client_manage_browsers, 'tooltip', 'Full browser access: manage trips, transfers, loading fuel, vehicles, sales, and create/manage browser invoices.'),
                jsonb_build_object('key', 'client_view_browsers', 'name', 'View Browsers', 'is_enabled', v_client_view_browsers, 'tooltip', 'Allows viewing browser trips, loading history, transfers, sales, and vehicles.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Load Browsers',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_load_browser', 'name', 'Manage Load Browser', 'is_enabled', v_client_manage_load_browser, 'tooltip', 'Allows editing and deleting shift browser load entries.'),
                jsonb_build_object('key', 'client_create_load_browser', 'name', 'Create and View Own Load Browser', 'is_enabled', v_client_create_load_browser, 'tooltip', 'Allows loading fuel into browsers inside shift/quick actions and viewing own load entries.'),
                jsonb_build_object('key', 'client_view_own_load_browser', 'name', 'View Own Load Browser', 'is_enabled', v_client_view_own_load_browser, 'tooltip', 'Allows viewing own browser loading entries inside shift.'),
                jsonb_build_object('key', 'client_view_all_load_browser', 'name', 'View All Load Browser', 'is_enabled', v_client_view_all_load_browser, 'tooltip', 'Allows viewing all shift browser loading entries.'),
                jsonb_build_object('key', 'client_load_browser_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_load_browser_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift to load browsers.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Browser Sales',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_browser_sale', 'name', 'Manage Browser Sale', 'is_enabled', v_client_manage_browser_sale, 'tooltip', 'Allows recording, editing, and deleting public and debit browser sales without creating invoices.'),
                jsonb_build_object('key', 'client_view_browser_sale', 'name', 'View Browser Sale', 'is_enabled', v_client_view_browser_sale, 'tooltip', 'Allows viewing browser trips and public/debit sales history without creating invoices.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Products',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_products', 'name', 'Manage Products', 'is_enabled', v_client_manage_products, 'tooltip', 'Allows managing products, fuel types, and stock history.'),
                jsonb_build_object('key', 'client_view_products', 'name', 'View Products', 'is_enabled', v_client_view_products, 'tooltip', 'Allows viewing product list, fuel types, and stock details.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Fuel Types',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_fuel_types', 'name', 'Manage Fuel Types', 'is_enabled', v_client_manage_fuel_types, 'tooltip', 'Allows managing fuel types.'),
                jsonb_build_object('key', 'client_view_fuel_types', 'name', 'View Fuel Types', 'is_enabled', v_client_view_fuel_types, 'tooltip', 'Allows viewing fuel types.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Shift Types',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_shift_types', 'name', 'Manage Shift Types', 'is_enabled', v_client_manage_shift_types, 'tooltip', 'Allows managing shift types.'),
                jsonb_build_object('key', 'client_view_shift_types', 'name', 'View Shift Types', 'is_enabled', v_client_view_shift_types, 'tooltip', 'Allows viewing shift types.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Payment Types',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_payment_types', 'name', 'Manage Payment Types', 'is_enabled', v_client_manage_payment_types, 'tooltip', 'Allows managing payment types.'),
                jsonb_build_object('key', 'client_view_payment_types', 'name', 'View Payment Types', 'is_enabled', v_client_view_payment_types, 'tooltip', 'Allows viewing payment types.')
            )
        ),
        
        
          jsonb_build_object(
            'module_name', 'Operation',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_operation', 'name', 'Manage Operation', 'is_enabled', v_client_manage_operation, 'tooltip', 'Full access to manage all station operations.'),
                jsonb_build_object('key', 'client_manage_fuel_prices', 'name', 'Manage Fuel Prices', 'is_enabled', v_client_manage_fuel_prices, 'tooltip', 'Allows updating daily fuel prices.'),
                jsonb_build_object('key', 'client_view_fuel_prices', 'name', 'View Fuel Prices', 'is_enabled', v_client_view_fuel_prices, 'tooltip', 'Allows viewing daily fuel price updates.'),
                jsonb_build_object('key', 'client_view_nozzle_reading', 'name', 'View Nozzle Reading', 'is_enabled', v_client_view_nozzle_reading, 'tooltip', 'Allows viewing nozzle meter readings.'),
                jsonb_build_object('key', 'client_manage_tank_operation', 'name', 'Manage Tank Operation', 'is_enabled', v_client_manage_tank_operation, 'tooltip', 'Allows updating tank operations and dip measurements.'),
                jsonb_build_object('key', 'client_view_tank_operation', 'name', 'View Tank Operation', 'is_enabled', v_client_view_tank_operation, 'tooltip', 'Allows viewing fuel tank dip readings and inventory.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Shift',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_shift', 'name', 'Manage Shift', 'is_enabled', v_client_manage_shift, 'tooltip', 'Allows starting, stopping, and editing shift assignments.'),
                jsonb_build_object('key', 'client_view_shift_overview', 'name', 'View Shift Overview', 'is_enabled', v_client_view_shift_overview, 'tooltip', 'Allows viewing high level shift summary metrics.'),
                jsonb_build_object('key', 'client_view_all_shift', 'name', 'View All Shift', 'is_enabled', v_client_view_all_shift, 'tooltip', 'Allows viewing shift records of all fillers across the station.'),
                jsonb_build_object('key', 'client_view_own_shift', 'name', 'View Own Shift', 'is_enabled', v_client_view_own_shift, 'tooltip', 'Allows viewing shift records assigned to logged in user.')
            )
        ),
          jsonb_build_object(
            'module_name', 'Debit Invoice',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_debit_invoice', 'name', 'Manage Debit Invoice', 'is_enabled', v_client_manage_debit_invoice, 'tooltip', 'Allows managing and updating debit invoices.'),
                jsonb_build_object('key', 'client_create_debit_invoice', 'name', 'Create and View Own Debit Invoice', 'is_enabled', v_client_create_debit_invoice, 'tooltip', 'Allows generating and viewing own debit invoices.'),
                jsonb_build_object('key', 'client_view_all_debit_invoice', 'name', 'View All Debit Invoice', 'is_enabled', v_client_view_all_debit_invoice, 'tooltip', 'Allows viewing all station debit invoices.'),
                jsonb_build_object('key', 'client_debit_invoice_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_debit_invoice_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for shift debit invoices.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Non-Revenue Fueling',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_non_revenue_fueling', 'name', 'Manage Non-Revenue Fueling', 'is_enabled', v_client_manage_non_revenue_fueling, 'tooltip', 'Allows editing non-revenue fueling entries.'),
                jsonb_build_object('key', 'client_create_non_revenue_fueling', 'name', 'Create and View Own Non-Revenue Fueling', 'is_enabled', v_client_create_non_revenue_fueling, 'tooltip', 'Allows recording and viewing own non-revenue fueling entries.'),
                jsonb_build_object('key', 'client_view_all_non_revenue_fueling', 'name', 'View All Non-Revenue Fueling', 'is_enabled', v_client_view_all_non_revenue_fueling, 'tooltip', 'Allows viewing all non-revenue fueling records.'),
                jsonb_build_object('key', 'client_create_non_revenue_invoice', 'name', 'Create Self Use invoice', 'is_enabled', v_client_create_non_revenue_invoice, 'tooltip', 'Allows generating self-use invoices for non-revenue fueling.'),
                jsonb_build_object('key', 'client_non_revenue_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_non_revenue_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for non-revenue fueling.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Testing Transaction',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_testing_transaction', 'name', 'Manage Testing Transaction', 'is_enabled', v_client_manage_testing_transaction, 'tooltip', 'Allows editing and deleting shift testing transaction entries.'),
                jsonb_build_object('key', 'client_create_testing_transaction', 'name', 'Create and View Own Test Fuel Transaction', 'is_enabled', v_client_create_testing_transaction, 'tooltip', 'Allows recording and viewing own shift test fuel transaction entries.'),
                jsonb_build_object('key', 'client_view_testing_transaction', 'name', 'View Testing Transaction', 'is_enabled', v_client_view_testing_transaction, 'tooltip', 'Allows viewing shift testing transaction records.'),
                jsonb_build_object('key', 'client_testing_transaction_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_testing_transaction_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for testing transactions.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Self Use Transaction',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_self_use_transaction', 'name', 'Manage Self Use Transaction', 'is_enabled', v_client_manage_self_use_transaction, 'tooltip', 'Allows editing and deleting shift self-use transaction entries.'),
                jsonb_build_object('key', 'client_create_self_use_transaction', 'name', 'Create and View Own Self Use Transaction', 'is_enabled', v_client_create_self_use_transaction, 'tooltip', 'Allows recording and viewing own shift self-use transaction entries.'),
                jsonb_build_object('key', 'client_view_self_use_transaction', 'name', 'View Self Use Transaction', 'is_enabled', v_client_view_self_use_transaction, 'tooltip', 'Allows viewing shift self-use transaction records.'),
                jsonb_build_object('key', 'client_self_use_transaction_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_self_use_transaction_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for self-use transactions.')
            )
        ),
      
        jsonb_build_object(
            'module_name', 'Transaction',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_transaction', 'name', 'Manage Transaction', 'is_enabled', v_client_manage_transaction, 'tooltip', 'Allows editing or cancelling completed transactions.'),
                jsonb_build_object('key', 'client_create_transaction', 'name', 'Create and View Own Transaction', 'is_enabled', v_client_create_transaction, 'tooltip', 'Allows entering and viewing own fuel sale transactions.'),
                jsonb_build_object('key', 'client_view_all_transaction', 'name', 'View All Transaction', 'is_enabled', v_client_view_all_transaction, 'tooltip', 'Allows viewing all transactions across the station.'),
                jsonb_build_object('key', 'client_transaction_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_transaction_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for transactions.')
            )
        ),
           jsonb_build_object(
            'module_name', 'Nozzle & Collection Summary',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_and_verify_transaction', 'name', 'Manage and Verify Transaction', 'is_enabled', v_client_manage_and_verify_transaction, 'tooltip', 'Allows verifying sales transactions against nozzle readings.'),
                jsonb_build_object('key', 'client_view_nozzle_and_collection_summary', 'name', 'View Nozzle & Collection Summary', 'is_enabled', v_client_view_nozzle_and_collection_summary, 'tooltip', 'Allows viewing cumulative nozzle meter readings & collection summaries.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Product Sale',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_product_sale', 'name', 'Manage Product Sale', 'is_enabled', v_client_manage_product_sale, 'tooltip', 'Allows editing product sale records.'),
                jsonb_build_object('key', 'client_create_product_sale', 'name', 'Create and View Own Product Sale', 'is_enabled', v_client_create_product_sale, 'tooltip', 'Allows recording and viewing own non-fuel product sales.'),
                jsonb_build_object('key', 'client_view_all_product_sale', 'name', 'View All Product Sale', 'is_enabled', v_client_view_all_product_sale, 'tooltip', 'Allows viewing all product sales.'),
                jsonb_build_object('key', 'client_product_sale_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_product_sale_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for product sales.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Cash Handover',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_cash_handover', 'name', 'Manage Cash Handover', 'is_enabled', v_client_manage_cash_handover, 'tooltip', 'Allows verifying and managing cash handovers.'),
                jsonb_build_object('key', 'client_create_cash_handover', 'name', 'Create and View Own Cash Handover', 'is_enabled', v_client_create_cash_handover, 'tooltip', 'Allows recording and viewing own cash handover entries.'),
                jsonb_build_object('key', 'client_view_all_cash_handover', 'name', 'View All Cash Handover', 'is_enabled', v_client_view_all_cash_handover, 'tooltip', 'Allows viewing all cash handovers.'),
                jsonb_build_object('key', 'client_cash_handover_must_be_shift_member', 'name', 'Must Be Member of Shift', 'is_enabled', v_client_cash_handover_must_be_shift_member, 'tooltip', 'Requires user to be an active assigned member of the shift for shift cash handovers.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Invoices',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_invoices', 'name', 'Manage Invoices', 'is_enabled', v_client_manage_invoices, 'tooltip', 'Allows managing, updating, and cancelling customer invoices.'),
                jsonb_build_object('key', 'client_create_invoice', 'name', 'Create and View Own Invoice', 'is_enabled', v_client_create_invoice, 'tooltip', 'Allows generating and viewing own customer invoices.'),
                jsonb_build_object('key', 'client_view_all_invoices', 'name', 'View All Invoices', 'is_enabled', v_client_view_all_invoices, 'tooltip', 'Allows viewing all customer invoices across the station.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Bills',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_bills', 'name', 'Manage Bills', 'is_enabled', v_client_manage_bills, 'tooltip', 'Allows managing, updating, and cancelling vendor bills.'),
                jsonb_build_object('key', 'client_create_bill', 'name', 'Create and View Own Bill', 'is_enabled', v_client_create_bill, 'tooltip', 'Allows generating and viewing own vendor bills.'),
                jsonb_build_object('key', 'client_view_all_bills', 'name', 'View All Bills', 'is_enabled', v_client_view_all_bills, 'tooltip', 'Allows viewing all vendor bills across the station.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Payments',
            'column', 2,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_payments', 'name', 'Manage Payments', 'is_enabled', v_client_manage_payments, 'tooltip', 'Allows editing, confirming, and cancelling payments.'),
                jsonb_build_object('key', 'client_create_payment', 'name', 'Create Payment', 'is_enabled', v_client_create_payment, 'tooltip', 'Allows recording and registering new payments.'),
                jsonb_build_object('key', 'client_view_payments', 'name', 'View Payments', 'is_enabled', v_client_view_payments, 'tooltip', 'Allows viewing payment records and history.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Chat',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_invite_to_chat', 'name', 'Invite To Chat', 'is_enabled', v_client_invite_to_chat, 'tooltip', 'Allows inviting users, customers, and vendors to Cloakroom chat.'),
                jsonb_build_object('key', 'client_can_chat', 'name', 'Can Chat', 'is_enabled', v_client_can_chat, 'tooltip', 'Allows chatting with connected users, customers, and vendors in Cloakroom.')
            )
        ),
        jsonb_build_object(
            'module_name', 'Reporting',
            'column', 1,
            'permissions', jsonb_build_array(
                jsonb_build_object('key', 'client_manage_vat_report', 'name', 'Manage VAT', 'is_enabled', v_client_manage_vat_report, 'tooltip', 'Allows viewing VAT reports, ledgers, settings, and managing VAT statements.'),
                jsonb_build_object('key', 'client_manage_gst_report', 'name', 'Manage GST', 'is_enabled', v_client_manage_gst_report, 'tooltip', 'Allows viewing GST reports, ledgers, settings, and managing GST statements.'),
                jsonb_build_object('key', 'client_manage_partner_ledger', 'name', 'Manage Partner Ledger', 'is_enabled', v_client_manage_partner_ledger, 'tooltip', 'Allows viewing, previewing, and printing customer and vendor partner ledgers.'),
                jsonb_build_object('key', 'client_manage_dssr_report', 'name', 'Manage DSSR', 'is_enabled', v_client_manage_dssr_report, 'tooltip', 'Allows viewing Daily Sales and Stock Register (DSSR) reports.'),
                jsonb_build_object('key', 'client_manage_sales_register', 'name', 'Manage Sales Register', 'is_enabled', v_client_manage_sales_register, 'tooltip', 'Allows viewing consolidated daily and monthly Sales Register reports.')
            )
        )
     
    );

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'role_name', v_role_name,
        'access_rights', v_access_rights
    );
END;
$BODY$; 


---------------------------- Get Client User Role Dropdown ----------------------------
