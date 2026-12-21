

CREATE OR REPLACE PROCEDURE public.admn_check_login_token_expiry(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	user_token varchar = (local_result ->> 'login_token')::varchar;
	logintime TIMESTAMP = (local_result ->> 'time')::TIMESTAMP;
	stored_token varchar;
	stored_exp_time TIMESTAMP;
	cid INT;
	msg varchar;
BEGIN
	SELECT lt.token, lt.expired_at, mu.id 
    INTO stored_token, stored_exp_time, cid 
    FROM login_token lt
    INNER JOIN mobile_users mu ON lt.mobile_users_id = mu.id
    INNER JOIN user_type ut ON mu.type_id = ut.id
    WHERE lt.token = user_token AND LOWER(ut.name) = 'admin' AND mu.is_active IS TRUE
    ORDER BY lt.id DESC LIMIT 1;

	IF stored_token IS NULL OR cid IS NULL THEN
		msg = 'User Not Found.';
	ELSE
		IF stored_exp_time > logintime THEN
			
            SELECT JSON_BUILD_OBJECT('user_id',mu.id,
            'industry_id',mu.industry_id,
            'role',ur.name,
            'admin_manage_users',ur.admin_manage_users,
            'admin_manage_roles',ur.admin_manage_roles,
            'admin_manage_master_data',ur.admin_manage_master_data,
            'admin_manage_subscription',ur.admin_manage_subscription,
            'admin_manage_settings',ur.admin_manage_settings)INTO result 
            FROM mobile_users mu
            INNER JOIN user_role ur ON mu.user_role_id = ur.id
            WHERE mu.id = cid LIMIT 1;

		ELSE
			msg = 'Token Has Been Expired.';
		END IF;
	END IF;

	IF msg IS NOT NULL THEN
		result = JSON_BUILD_OBJECT('message', msg);
	END IF;
END;
$BODY$;

-- Outstanding overdue invoices for one Partner Ledger partner.
DROP PROCEDURE IF EXISTS public.get_client_overdue_statement(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_overdue_statement(JSON);

CREATE OR REPLACE PROCEDURE public.check_login_token_expiry(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	user_token varchar = (local_result ->> 'login_token')::varchar;
	logintime TIMESTAMP = (local_result ->> 'time')::TIMESTAMP;
	stored_token varchar;
	stored_exp_time TIMESTAMP;
	cid INT;
	msg varchar;
    fsid INT;
    type_name VARCHAR;
    sub_id INT;
    sub_end_date DATE;
    sub_status INT;
    fallback_fsid INT;
    is_sub_valid BOOLEAN := FALSE;
BEGIN
	SELECT lt.token, lt.expired_at, mu.id, mu.industry_id, ut.name
    INTO stored_token, stored_exp_time, cid, fsid, type_name
    FROM login_token lt
    INNER JOIN mobile_users mu ON lt.mobile_users_id = mu.id
    INNER JOIN user_type ut ON mu.type_id = ut.id
    WHERE lt.token = user_token
    ORDER BY lt.id DESC LIMIT 1;

	IF stored_token IS NULL OR cid IS NULL THEN
		msg = 'User Not Found.';
	ELSE
        -- Admin users bypass subscription check completely
        IF LOWER(COALESCE(type_name, '')) = 'admin' THEN
            is_sub_valid := TRUE;
        ELSE
            SELECT id INTO sub_status FROM subscriptions_status_master WHERE LOWER(TRIM(name)) IN ('active', 'live') ORDER BY CASE WHEN LOWER(TRIM(name)) = 'active' THEN 1 ELSE 2 END LIMIT 1;
            
            sub_id := NULL;
            sub_end_date := NULL;

            IF fsid IS NOT NULL THEN
                SELECT id, end_date INTO sub_id, sub_end_date 
                FROM subscriptions 
                WHERE industry_id = fsid AND status_id = sub_status 
                ORDER BY id DESC LIMIT 1;
            END IF;

            IF sub_id IS NOT NULL AND sub_end_date > logintime::DATE THEN
                is_sub_valid := TRUE;
            ELSE
                -- Fallback: Check if user has access to any other industry with a live, non-expired subscription
                SELECT rel.industry_id INTO fallback_fsid
                FROM mobile_users_industry_rel rel
                JOIN subscriptions s ON s.industry_id = rel.industry_id
                WHERE rel.mobile_user_id = cid
                  AND s.status_id = sub_status
                  AND s.end_date > logintime::DATE
                ORDER BY rel.id ASC
                LIMIT 1;

                IF fallback_fsid IS NOT NULL THEN
                    -- Auto-switch user's selected industry to the fallback active station (without audit log)
                    PERFORM set_config('app.audit_skip', 'true', true);
                    UPDATE mobile_users SET industry_id = fallback_fsid WHERE id = cid;
                    PERFORM set_config('app.audit_skip', 'false', true);
                    fsid := fallback_fsid;
                    is_sub_valid := TRUE;
                ELSE
                    IF sub_id IS NOT NULL THEN
                        msg = 'Subscription has been expired.';
                    ELSE
                        msg = 'Subscription not found with your industry.';
                    END IF;
                    is_sub_valid := FALSE;
                END IF;
            END IF;
        END IF;

        IF is_sub_valid THEN
            IF stored_exp_time > logintime THEN
                SELECT (
                    JSONB_BUILD_OBJECT(
                        'user_id', mu.id,
                        'industry_id', mu.industry_id,
                        'role', COALESCE(ur_rel.name, ur_mu.name, ''),
                        'is_super_user', CASE WHEN LOWER(type_name) = 'admin' THEN TRUE ELSE FALSE END,
                        'client_manage_layout', COALESCE(ur_rel.client_manage_layout, ur_mu.client_manage_layout, FALSE),
                        'client_view_layout', COALESCE(ur_rel.client_view_layout, ur_mu.client_view_layout, FALSE),
                        'client_view_positional_layout', COALESCE(ur_rel.client_view_positional_layout, ur_mu.client_view_positional_layout, FALSE),
                        'client_view_own_shift', COALESCE(ur_rel.client_view_own_shift, ur_mu.client_view_own_shift, FALSE),
                        'client_view_all_shift', COALESCE(ur_rel.client_view_all_shift, ur_mu.client_view_all_shift, FALSE),
                        'client_manage_shift', COALESCE(ur_rel.client_manage_shift, ur_mu.client_manage_shift, FALSE),
                        'client_view_shift_overview', COALESCE(ur_rel.client_view_shift_overview, ur_mu.client_view_shift_overview, FALSE),
                        'client_create_non_revenue_fueling', COALESCE(ur_rel.client_create_non_revenue_fueling, ur_mu.client_create_non_revenue_fueling, FALSE),
                        'client_view_own_non_revenue_fueling', COALESCE(ur_rel.client_view_own_non_revenue_fueling, ur_mu.client_view_own_non_revenue_fueling, FALSE),
                        'client_view_all_non_revenue_fueling', COALESCE(ur_rel.client_view_all_non_revenue_fueling, ur_mu.client_view_all_non_revenue_fueling, FALSE),
                        'client_manage_non_revenue_fueling', COALESCE(ur_rel.client_manage_non_revenue_fueling, ur_mu.client_manage_non_revenue_fueling, FALSE),
                        'client_create_debit_invoice', COALESCE(ur_rel.client_create_debit_invoice, ur_mu.client_create_debit_invoice, FALSE),
                        'client_view_own_debit_invoice', COALESCE(ur_rel.client_view_own_debit_invoice, ur_mu.client_view_own_debit_invoice, FALSE),
                        'client_view_all_debit_invoice', COALESCE(ur_rel.client_view_all_debit_invoice, ur_mu.client_view_all_debit_invoice, FALSE),
                        'client_manage_debit_invoice', COALESCE(ur_rel.client_manage_debit_invoice, ur_mu.client_manage_debit_invoice, FALSE)
                    ) || JSONB_BUILD_OBJECT(
                        'client_view_products', COALESCE(ur_rel.client_view_products, ur_mu.client_view_products, FALSE),
                        'client_manage_products', COALESCE(ur_rel.client_manage_products, ur_mu.client_manage_products, FALSE),
                        'client_view_configuration', COALESCE(ur_rel.client_view_configuration, ur_mu.client_view_configuration, FALSE),
                        'client_manage_configuration', COALESCE(ur_rel.client_manage_configuration, ur_mu.client_manage_configuration, FALSE),
                        'client_manage_operation', COALESCE(ur_rel.client_manage_operation, ur_mu.client_manage_operation, FALSE),
                        'client_view_fuel_prices', COALESCE(ur_rel.client_view_fuel_prices, ur_mu.client_view_fuel_prices, FALSE),
                        'client_manage_fuel_prices', COALESCE(ur_rel.client_manage_fuel_prices, ur_mu.client_manage_fuel_prices, FALSE),
                        'client_view_nozzle_reading', COALESCE(ur_rel.client_view_nozzle_reading, ur_mu.client_view_nozzle_reading, FALSE),
                        'client_view_tank_operation', COALESCE(ur_rel.client_view_tank_operation, ur_mu.client_view_tank_operation, FALSE),
                        'client_manage_tank_operation', COALESCE(ur_rel.client_manage_tank_operation, ur_mu.client_manage_tank_operation, FALSE),
                        'client_create_transaction', COALESCE(ur_rel.client_create_transaction, ur_mu.client_create_transaction, FALSE),
                        'client_view_own_transaction', COALESCE(ur_rel.client_view_own_transaction, ur_mu.client_view_own_transaction, FALSE),
                        'client_view_all_transaction', COALESCE(ur_rel.client_view_all_transaction, ur_mu.client_view_all_transaction, FALSE),
                        'client_manage_transaction', COALESCE(ur_rel.client_manage_transaction, ur_mu.client_manage_transaction, FALSE),
                        'client_create_product_sale', COALESCE(ur_rel.client_create_product_sale, ur_mu.client_create_product_sale, FALSE),
                        'client_view_own_product_sale', COALESCE(ur_rel.client_view_own_product_sale, ur_mu.client_view_own_product_sale, FALSE),
                        'client_view_all_product_sale', COALESCE(ur_rel.client_view_all_product_sale, ur_mu.client_view_all_product_sale, FALSE),
                        'client_manage_product_sale', COALESCE(ur_rel.client_manage_product_sale, ur_mu.client_manage_product_sale, FALSE),
                        'client_create_cash_handover', COALESCE(ur_rel.client_create_cash_handover, ur_mu.client_create_cash_handover, FALSE),
                        'client_view_own_cash_handover', COALESCE(ur_rel.client_view_own_cash_handover, ur_mu.client_view_own_cash_handover, FALSE),
                        'client_view_all_cash_handover', COALESCE(ur_rel.client_view_all_cash_handover, ur_mu.client_view_all_cash_handover, FALSE),
                        'client_manage_cash_handover', COALESCE(ur_rel.client_manage_cash_handover, ur_mu.client_manage_cash_handover, FALSE),
                        'client_view_nozzle_and_collection_summary', COALESCE(ur_rel.client_view_nozzle_and_collection_summary, ur_mu.client_view_nozzle_and_collection_summary, FALSE),
                        'client_manage_and_verify_transaction', COALESCE(ur_rel.client_manage_and_verify_transaction, ur_mu.client_manage_and_verify_transaction, FALSE),
                        'client_view_browsers', COALESCE(ur_rel.client_view_browsers, ur_mu.client_view_browsers, FALSE),
                        'client_manage_browsers', COALESCE(ur_rel.client_manage_browsers, ur_mu.client_manage_browsers, FALSE),
                        'client_view_users', COALESCE(ur_rel.client_view_users, ur_mu.client_view_users, FALSE),
                        'client_manage_users', COALESCE(ur_rel.client_manage_users, ur_mu.client_manage_users, FALSE),
                        'client_view_roles', COALESCE(ur_rel.client_view_roles, ur_mu.client_view_roles, FALSE),
                        'client_manage_roles', COALESCE(ur_rel.client_manage_roles, ur_mu.client_manage_roles, FALSE),
                        'client_view_customers', COALESCE(ur_rel.client_view_customers, ur_mu.client_view_customers, FALSE),
                        'client_manage_customers', COALESCE(ur_rel.client_manage_customers, ur_mu.client_manage_customers, FALSE),
                        'client_view_vendors', COALESCE(ur_rel.client_view_vendors, ur_mu.client_view_vendors, FALSE),
                        'client_manage_vendors', COALESCE(ur_rel.client_manage_vendors, ur_mu.client_manage_vendors, FALSE),
                        'client_view_fuel_types', COALESCE(ur_rel.client_view_fuel_types, ur_mu.client_view_fuel_types, FALSE),
                        'client_manage_fuel_types', COALESCE(ur_rel.client_manage_fuel_types, ur_mu.client_manage_fuel_types, FALSE),
                        'client_view_shift_types', COALESCE(ur_rel.client_view_shift_types, ur_mu.client_view_shift_types, FALSE),
                        'client_manage_shift_types', COALESCE(ur_rel.client_manage_shift_types, ur_mu.client_manage_shift_types, FALSE),
                        'client_view_payment_types', COALESCE(ur_rel.client_view_payment_types, ur_mu.client_view_payment_types, FALSE),
                        'client_manage_payment_types', COALESCE(ur_rel.client_manage_payment_types, ur_mu.client_manage_payment_types, FALSE),
                        'client_view_vehicle', COALESCE(ur_rel.client_view_vehicle, ur_mu.client_view_vehicle, FALSE),
                        'client_manage_vehicle', COALESCE(ur_rel.client_manage_vehicle, ur_mu.client_manage_vehicle, FALSE),
                        'client_view_browser_sale', COALESCE(ur_rel.client_view_browser_sale, ur_mu.client_view_browser_sale, FALSE),
                        'client_manage_browser_sale', COALESCE(ur_rel.client_manage_browser_sale, ur_mu.client_manage_browser_sale, FALSE)
                    ) || JSONB_BUILD_OBJECT(
                        'client_manage_invoices', COALESCE(ur_rel.client_manage_invoices, ur_mu.client_manage_invoices, FALSE),
                        'client_create_invoice', COALESCE(ur_rel.client_create_invoice, ur_mu.client_create_invoice, FALSE),
                        'client_view_all_invoices', COALESCE(ur_rel.client_view_all_invoices, ur_mu.client_view_all_invoices, FALSE),
                        'client_view_own_invoices', COALESCE(ur_rel.client_view_own_invoices, ur_mu.client_view_own_invoices, FALSE),
                        'client_manage_bills', COALESCE(ur_rel.client_manage_bills, ur_mu.client_manage_bills, FALSE),
                        'client_create_bill', COALESCE(ur_rel.client_create_bill, ur_mu.client_create_bill, FALSE),
                        'client_view_all_bills', COALESCE(ur_rel.client_view_all_bills, ur_mu.client_view_all_bills, FALSE),
                        'client_view_own_bills', COALESCE(ur_rel.client_view_own_bills, ur_mu.client_view_own_bills, FALSE),
                        'client_manage_payments', COALESCE(ur_rel.client_manage_payments, ur_mu.client_manage_payments, FALSE),
                        'client_create_payment', COALESCE(ur_rel.client_create_payment, ur_mu.client_create_payment, FALSE),
                        'client_view_payments', COALESCE(ur_rel.client_view_payments, ur_mu.client_view_payments, FALSE),
                        'client_create_browser_sale_invoice', COALESCE(ur_rel.client_create_browser_sale_invoice, ur_mu.client_create_browser_sale_invoice, FALSE),
                        'client_create_non_revenue_invoice', COALESCE(ur_rel.client_create_non_revenue_invoice, ur_mu.client_create_non_revenue_invoice, FALSE),
                        'client_manage_testing_transaction', COALESCE(ur_rel.client_manage_testing_transaction, ur_mu.client_manage_testing_transaction, FALSE),
                        'client_create_testing_transaction', COALESCE(ur_rel.client_create_testing_transaction, ur_mu.client_create_testing_transaction, FALSE),
                        'client_view_testing_transaction', COALESCE(ur_rel.client_view_testing_transaction, ur_mu.client_view_testing_transaction, FALSE),
                        'client_manage_self_use_transaction', COALESCE(ur_rel.client_manage_self_use_transaction, ur_mu.client_manage_self_use_transaction, FALSE),
                        'client_create_self_use_transaction', COALESCE(ur_rel.client_create_self_use_transaction, ur_mu.client_create_self_use_transaction, FALSE),
                        'client_view_self_use_transaction', COALESCE(ur_rel.client_view_self_use_transaction, ur_mu.client_view_self_use_transaction, FALSE),
                        'client_invite_to_chat', COALESCE(ur_rel.client_invite_to_chat, ur_mu.client_invite_to_chat, FALSE),
                        'client_can_chat', COALESCE(ur_rel.client_can_chat, ur_mu.client_can_chat, FALSE),
                        'client_create_load_browser', COALESCE(ur_rel.client_create_load_browser, ur_mu.client_create_load_browser, FALSE),
                        'client_view_own_load_browser', COALESCE(ur_rel.client_view_own_load_browser, ur_mu.client_view_own_load_browser, FALSE),
                        'client_view_all_load_browser', COALESCE(ur_rel.client_view_all_load_browser, ur_mu.client_view_all_load_browser, FALSE),
                        'client_manage_load_browser', COALESCE(ur_rel.client_manage_load_browser, ur_mu.client_manage_load_browser, FALSE),
                        'client_load_browser_must_be_shift_member', COALESCE(ur_rel.client_load_browser_must_be_shift_member, ur_mu.client_load_browser_must_be_shift_member, FALSE),
                        'client_transaction_must_be_shift_member', COALESCE(ur_rel.client_transaction_must_be_shift_member, ur_mu.client_transaction_must_be_shift_member, FALSE),
                        'client_non_revenue_must_be_shift_member', COALESCE(ur_rel.client_non_revenue_must_be_shift_member, ur_mu.client_non_revenue_must_be_shift_member, FALSE),
                        'client_testing_transaction_must_be_shift_member', COALESCE(ur_rel.client_testing_transaction_must_be_shift_member, ur_mu.client_testing_transaction_must_be_shift_member, FALSE),
                        'client_self_use_transaction_must_be_shift_member', COALESCE(ur_rel.client_self_use_transaction_must_be_shift_member, ur_mu.client_self_use_transaction_must_be_shift_member, FALSE),
                        'client_debit_invoice_must_be_shift_member', COALESCE(ur_rel.client_debit_invoice_must_be_shift_member, ur_mu.client_debit_invoice_must_be_shift_member, FALSE),
                        'client_product_sale_must_be_shift_member', COALESCE(ur_rel.client_product_sale_must_be_shift_member, ur_mu.client_product_sale_must_be_shift_member, FALSE),
                        'client_cash_handover_must_be_shift_member', COALESCE(ur_rel.client_cash_handover_must_be_shift_member, ur_mu.client_cash_handover_must_be_shift_member, FALSE),
                        'client_manage_vat_report', COALESCE(ur_rel.client_manage_vat_report, ur_mu.client_manage_vat_report, FALSE),
                        'client_manage_gst_report', COALESCE(ur_rel.client_manage_gst_report, ur_mu.client_manage_gst_report, FALSE),
                        'client_manage_partner_ledger', COALESCE(ur_rel.client_manage_partner_ledger, ur_mu.client_manage_partner_ledger, FALSE),
                        'client_manage_dssr_report', COALESCE(ur_rel.client_manage_dssr_report, ur_mu.client_manage_dssr_report, FALSE),
                        'client_manage_sales_register', COALESCE(ur_rel.client_manage_sales_register, ur_mu.client_manage_sales_register, FALSE)
                    )
                )::json INTO result 
                FROM mobile_users mu
                LEFT JOIN mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id AND (fsid IS NULL OR rel.industry_id = fsid)
                LEFT JOIN user_role ur_rel ON rel.user_role_id = ur_rel.id
                LEFT JOIN user_role ur_mu ON mu.user_role_id = ur_mu.id
                WHERE mu.id = cid LIMIT 1;
            ELSE
                msg = 'Token Has Been Expired.';
            END IF;
        END IF;
	END IF;

	IF msg IS NOT NULL THEN
		result = JSON_BUILD_OBJECT('message', msg);
	END IF;
END;
$BODY$;



DROP PROCEDURE IF EXISTS public.login_user;

CREATE OR REPLACE PROCEDURE public.login_user(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    user_email VARCHAR := (local_result->>'email')::VARCHAR;
    user_id INT;
BEGIN

    SELECT mu.id
    INTO user_id
    FROM mobile_users mu
    WHERE LOWER(mu.email) = LOWER(user_email) AND mu.is_active IS TRUE
    LIMIT 1;

    IF user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('message','Authentication failed.');
        RETURN;
    END IF;

    SELECT JSON_BUILD_OBJECT(
                'user_id', mu.id,
                'name', mu.name,
                'email', mu.email,
                'password', mu.password,
                'two_factor_authentication', mu.two_factor_authentication,
                'type', ut.name,
                'role', ur.name
            ) INTO result
    FROM mobile_users mu
    LEFT JOIN user_role ur ON mu.user_role_id = ur.id
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE mu.id = user_id
    LIMIT 1;
	
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.create_login_token;

CREATE OR REPLACE PROCEDURE public.create_login_token(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    v_token VARCHAR := (local_result->>'token')::VARCHAR;
    v_exp_date TIMESTAMP := (local_result->>'exp_date')::TIMESTAMP;
    v_user_id INT := (local_result->>'user_id')::INT;
BEGIN

    IF v_token IS NULL OR v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Token and user_id required.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM mobile_users WHERE is_active = true AND id = v_user_id) THEN

        INSERT INTO login_token (token, expired_at, mobile_users_id)
        VALUES (v_token, v_exp_date, v_user_id);

        SELECT JSON_BUILD_OBJECT(
                    'name', mu.name,
                    'email', mu.email,
                    'role', ur.name,
                    'id', mu.id
                ) INTO result
        FROM mobile_users mu
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        WHERE mu.id = v_user_id
        LIMIT 1;
    
    ELSE
		result := jsonb_build_object('message', 'Your account has been suspended. Please contact support for assistance.');
        RETURN;
	END IF;
	
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_user_password;

CREATE OR REPLACE PROCEDURE public.update_user_password(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE 
    local_result JSON := result;
    v_password VARCHAR := (local_result->>'password')::VARCHAR;
    v_user_id INT := COALESCE(
        (local_result->>'user_id')::INT,
        (local_result->>'customer_id')::INT,
        (local_result->>'mobile_users_id')::INT
    );
BEGIN

    UPDATE mobile_users
    SET password = v_password
    WHERE id = v_user_id;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true);
	
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_customer_password;

CREATE OR REPLACE PROCEDURE public.create_user(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_name TEXT := NULLIF(TRIM(local_result->>'name'), '');
    v_email TEXT := NULLIF(LOWER(TRIM(local_result->>'email')), '');
    v_mobile TEXT := NULLIF(TRIM(local_result->>'mobile_number'), '');
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_role_id INT := (local_result->>'user_role_id')::INT;
    v_street TEXT := NULLIF(TRIM(local_result->>'street'), '');
    v_state_id INT := (local_result->>'state_id')::INT;
    v_country_id INT := (local_result->>'country_id')::INT;
    v_city_id INT := (local_result->>'city_id')::INT;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_is_dealer BOOLEAN := COALESCE((local_result->>'is_dealer')::BOOLEAN, FALSE);
    v_type_id INT;
    v_new_id INT;
BEGIN
    IF v_name IS NULL OR v_email IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Name and email are required.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM mobile_users WHERE LOWER(TRIM(email)) = v_email) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'User already exist with same email');
        RETURN;
    END IF;

    SELECT id INTO v_type_id FROM user_type WHERE LOWER(TRIM(name)) = 'admin' LIMIT 1;
    IF local_result::jsonb ? 'type_id' AND (local_result->>'type_id')::INT IS NOT NULL THEN
        v_type_id := (local_result->>'type_id')::INT;
    END IF;

    INSERT INTO mobile_users (
        name, email, mobile_number, industry_id, user_role_id, type_id,
        street, state_id, country_id, city_id, profile_id, is_active, is_dealer
    )
    VALUES (
        v_name, v_email, v_mobile, v_industry_id, v_role_id, v_type_id,
        v_street, v_state_id, v_country_id, v_city_id, v_profile_id, v_is_active, v_is_dealer
    )
    RETURNING id INTO v_new_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_new_id, 'message', 'User created successfully.');
END;
$$;

CREATE OR REPLACE PROCEDURE public.update_user(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'res_id')::INT, (local_result->>'id')::INT);
    v_email TEXT := NULLIF(LOWER(TRIM(local_result->>'email')), '');
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'User not found.');
        RETURN;
    END IF;

    IF v_email IS NOT NULL AND EXISTS (SELECT 1 FROM mobile_users WHERE LOWER(TRIM(email)) = v_email AND id <> v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Another user already exists with this email.');
        RETURN;
    END IF;

    UPDATE mobile_users
    SET
        name = COALESCE(NULLIF(TRIM(local_result->>'name'), ''), name),
        email = COALESCE(v_email, email),
        mobile_number = CASE WHEN local_result::jsonb ? 'mobile_number' THEN NULLIF(TRIM(local_result->>'mobile_number'), '') ELSE mobile_number END,
        industry_id = COALESCE((local_result->>'industry_id')::INT, industry_id),
        user_role_id = COALESCE((local_result->>'user_role_id')::INT, user_role_id),
        street = CASE WHEN local_result::jsonb ? 'street' THEN NULLIF(TRIM(local_result->>'street'), '') ELSE street END,
        state_id = COALESCE((local_result->>'state_id')::INT, state_id),
        country_id = COALESCE((local_result->>'country_id')::INT, country_id),
        city_id = COALESCE((local_result->>'city_id')::INT, city_id),
        profile_id = COALESCE((local_result->>'profile_id')::INT, profile_id),
        is_active = COALESCE((local_result->>'is_active')::BOOLEAN, is_active),
        is_dealer = COALESCE((local_result->>'is_dealer')::BOOLEAN, is_dealer)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'User updated successfully.');
END;
$$;

CREATE OR REPLACE PROCEDURE public.delete_user(
    INOUT result json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
	local_result JSON := result;
	rec_id INT = (local_result ->> 'rec_id')::INT;
BEGIN

	BEGIN

        DELETE FROM mobile_users_industry_rel WHERE mobile_user_id = rec_id;
		DELETE FROM mobile_users WHERE id = rec_id;

		result := json_build_object('success',true);

	EXCEPTION

		WHEN foreign_key_violation THEN

		result := json_build_object('success',false,'msg','Cannot delete records because they are referenced in another table.');

	END;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_user_list;

CREATE OR REPLACE PROCEDURE public.get_user_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_column TEXT := NULLIF(TRIM(result->>'column'), '');
    v_admin_type_id INT;
    v_total INT;
    v_records JSON;
BEGIN
    SELECT id INTO v_admin_type_id FROM user_type WHERE LOWER(TRIM(name)) = 'admin' LIMIT 1;

    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', mu.id,
            'name', mu.name,
            'email', mu.email,
            'mobile_number', mu.mobile_number,
            'user_role_id', mu.user_role_id,
            'user_role_name', ur.name,
            'is_active', COALESCE(mu.is_active, TRUE),
            'two_factor_authentication', COALESCE(mu.two_factor_authentication, FALSE)
        ) AS row_data
        FROM mobile_users mu
        LEFT JOIN user_role ur ON ur.id = mu.user_role_id
        WHERE mu.type_id = v_admin_type_id
          AND (
              v_search IS NULL OR (
                  (v_column = 'name' AND mu.name ILIKE '%' || v_search || '%') OR
                  (v_column = 'email' AND mu.email ILIKE '%' || v_search || '%') OR
                  (v_column IS NULL AND (mu.name ILIKE '%' || v_search || '%' OR mu.email ILIKE '%' || v_search || '%'))
              )
          )
        ORDER BY mu.id DESC
    ) sub;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;

CREATE OR REPLACE PROCEDURE public.set_forgot_pwd_token(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_email VARCHAR := LOWER(TRIM(local_result ->> 'email'));
    v_token VARCHAR := (local_result ->> 'token')::VARCHAR;
    v_user_id INT;
    v_name VARCHAR;
BEGIN
    SELECT id, name
    INTO v_user_id, v_name
    FROM mobile_users
    WHERE LOWER(email) = v_email
    LIMIT 1;

    IF v_user_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid Email.'
        );
        RETURN;
    END IF;

    UPDATE mobile_users
    SET forgot_pwd_token = v_token
    WHERE id = v_user_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'first_name', v_name
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.reset_password;

CREATE OR REPLACE PROCEDURE public.reset_password(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_token VARCHAR := (local_result ->> 'token')::VARCHAR;
    v_password VARCHAR := (local_result ->> 'password')::VARCHAR;
    v_user_id INT;
BEGIN
    IF v_token IS NULL OR TRIM(v_token) = '' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid or expired reset token.'
        );
        RETURN;
    END IF;

    SELECT id
    INTO v_user_id
    FROM mobile_users
    WHERE forgot_pwd_token = v_token
    LIMIT 1;

    IF v_user_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid or expired reset token.'
        );
        RETURN;
    END IF;

    UPDATE mobile_users
    SET password = v_password,
        forgot_pwd_token = ''
    WHERE id = v_user_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Password Updated Successfully.'
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.mark_auto_assign_industry;

CREATE OR REPLACE PROCEDURE public.mark_auto_assign_industry(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE((local_result ->> 'user_id')::INT, (local_result ->> 'id')::INT);
    v_new_state BOOLEAN;
BEGIN
    IF v_user_id IS NULL OR v_user_id <= 0 THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid user ID.'
        );
        RETURN;
    END IF;

    UPDATE mobile_users
    SET auto_assign_industry = NOT COALESCE(auto_assign_industry, FALSE)
    WHERE id = v_user_id
    RETURNING auto_assign_industry INTO v_new_state;

    IF FOUND THEN
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'auto_assign_industry', v_new_state,
            'message', 'Auto assign industry status updated successfully.'
        );
    ELSE
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'User not found.'
        );
    END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.change_industry;

CREATE OR REPLACE PROCEDURE public.change_industry(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'

AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE(
        (local_result ->> 'rec_id')::INT,
        (local_result ->> 'industry_id')::INT
    );
    cid INT := COALESCE(
        (local_result ->> 'user_id')::INT,
        (local_result ->> 'users_id')::INT,
        (local_result ->> 'mobile_user_id')::INT,
        (local_result ->> 'id')::INT
    );
    fs_id INT;
    type_name VARCHAR;
    sub_id INT;
    sub_end_date DATE;
    sub_status INT;
BEGIN

    -- 1. Locate target industry ID and verify user association
    SELECT industry_id INTO fs_id 
    FROM mobile_users_industry_rel 
    WHERE (id = rec_id OR industry_id = rec_id) AND mobile_user_id = cid 
    LIMIT 1;

    IF fs_id IS NULL THEN
        SELECT industry_id INTO fs_id 
        FROM mobile_users 
        WHERE id = cid AND industry_id = rec_id;
    END IF;

    IF fs_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied.');
        RETURN;
    END IF;

    -- 2. Retrieve user type
    SELECT LOWER(COALESCE(ut.name, '')) INTO type_name 
    FROM mobile_users mu 
    LEFT JOIN user_type ut ON mu.type_id = ut.id 
    WHERE mu.id = cid;

    -- 3. Check subscription status & expiry for target industry (non-admin users)
    IF type_name != 'admin' THEN
        SELECT id INTO sub_status 
        FROM subscriptions_status_master 
        WHERE LOWER(TRIM(name)) IN ('active', 'live') 
        ORDER BY CASE WHEN LOWER(TRIM(name)) = 'active' THEN 1 ELSE 2 END 
        LIMIT 1;

        SELECT id, end_date INTO sub_id, sub_end_date 
        FROM subscriptions 
        WHERE industry_id = fs_id AND status_id = sub_status 
        ORDER BY id DESC 
        LIMIT 1;

        IF sub_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription not found with your industry.');
            RETURN;
        ELSIF sub_end_date <= CURRENT_DATE THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription for this industry is expired.');
            RETURN;
        END IF;
    END IF;

    -- 4. Execute industry switch (do not record audit log for station switching)
    PERFORM set_config('app.audit_skip', 'true', true);
    UPDATE mobile_users SET industry_id = fs_id WHERE id = cid;
    PERFORM set_config('app.audit_skip', 'false', true);

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Industry has been switched successfully.');

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_access_rights;

CREATE OR REPLACE PROCEDURE public.get_access_rights(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_login_token VARCHAR := (local_result ->> 'login_token')::VARCHAR;
    v_time TIMESTAMP := COALESCE((local_result ->> 'time')::TIMESTAMP, NOW() AT TIME ZONE 'UTC');
    stored_exp_time TIMESTAMP;
    v_user_id INT;
    v_type_name VARCHAR;
    v_is_super_user BOOLEAN := FALSE;
    v_industry_id INT;
    v_subscription_customer_id INT;
BEGIN
    IF v_login_token IS NULL OR TRIM(v_login_token) = '' THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Access Denied.');
        RETURN;
    END IF;

    -- Lookup user and token expiry
    SELECT mu.id, LOWER(COALESCE(ut.name, '')), lt.expired_at
    INTO v_user_id, v_type_name, stored_exp_time
    FROM login_token lt
    INNER JOIN mobile_users mu ON lt.mobile_users_id = mu.id
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE lt.token = v_login_token
    ORDER BY lt.id DESC
    LIMIT 1;

    IF v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User Not Found.');
        RETURN;
    END IF;

    IF stored_exp_time IS NULL OR stored_exp_time <= v_time THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Token Has Been Expired.');
        RETURN;
    END IF;

    v_is_super_user := (v_type_name = 'admin');

    SELECT industry_id INTO v_industry_id
    FROM mobile_users
    WHERE id = v_user_id;

    IF v_industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id INTO v_subscription_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        ORDER BY sub.id DESC
        LIMIT 1;
    END IF;

    -- If Admin: return metadata with is_super_user = true and admin-side access rights
    IF v_is_super_user THEN
        SELECT JSON_BUILD_OBJECT(
            'code', 0,
            'status', true,
            'user_id', mu.id,
            'industry_id', mu.industry_id,
            'subscription_mobile_user_id', v_subscription_customer_id,
            'role_id', ur.id,
            'role_name', COALESCE(ur.name, ''),
            'user_type', COALESCE(ut.name, 'Admin'),
            'user_name', mu.name,
            'is_super_user', TRUE,
            'admin_manage_users', COALESCE(ur.admin_manage_users, FALSE),
            'admin_manage_roles', COALESCE(ur.admin_manage_roles, FALSE),
            'admin_manage_master_data', COALESCE(ur.admin_manage_master_data, FALSE),
            'admin_manage_subscription', COALESCE(ur.admin_manage_subscription, FALSE),
            'admin_manage_settings', COALESCE(ur.admin_manage_settings, FALSE)
        ) INTO result
        FROM mobile_users mu
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        WHERE mu.id = v_user_id
        LIMIT 1;

    -- If Client: return metadata with is_super_user = false AND all client-side permission flags
    ELSE
        SELECT (
            JSONB_BUILD_OBJECT(
                'code', 0,
                'status', true,
                'user_id', mu.id,
                'industry_id', mu.industry_id,
                'subscription_mobile_user_id', v_subscription_customer_id,
                'role_id', COALESCE(ur_rel.id, ur.id),
                'role_name', COALESCE(ur_rel.name, ur.name, ''),
                'user_type', COALESCE(ut.name, 'Client'),
                'user_name', mu.name,
                'is_super_user', FALSE,
                'client_manage_layout', COALESCE(ur_rel.client_manage_layout, ur.client_manage_layout, FALSE),
                'client_view_layout', COALESCE(ur_rel.client_view_layout, ur.client_view_layout, FALSE),
                'client_view_positional_layout', COALESCE(ur_rel.client_view_positional_layout, ur.client_view_positional_layout, FALSE),
                'client_view_own_shift', COALESCE(ur_rel.client_view_own_shift, ur.client_view_own_shift, FALSE),
                'client_view_all_shift', COALESCE(ur_rel.client_view_all_shift, ur.client_view_all_shift, FALSE),
                'client_manage_shift', COALESCE(ur_rel.client_manage_shift, ur.client_manage_shift, FALSE),
                'client_view_shift_overview', COALESCE(ur_rel.client_view_shift_overview, ur.client_view_shift_overview, FALSE),
                'client_create_non_revenue_fueling', COALESCE(ur_rel.client_create_non_revenue_fueling, ur.client_create_non_revenue_fueling, FALSE),
                'client_view_own_non_revenue_fueling', COALESCE(ur_rel.client_view_own_non_revenue_fueling, ur.client_view_own_non_revenue_fueling, FALSE),
                'client_view_all_non_revenue_fueling', COALESCE(ur_rel.client_view_all_non_revenue_fueling, ur.client_view_all_non_revenue_fueling, FALSE),
                'client_manage_non_revenue_fueling', COALESCE(ur_rel.client_manage_non_revenue_fueling, ur.client_manage_non_revenue_fueling, FALSE),
                'client_create_debit_invoice', COALESCE(ur_rel.client_create_debit_invoice, ur.client_create_debit_invoice, FALSE),
                'client_view_own_debit_invoice', COALESCE(ur_rel.client_view_own_debit_invoice, ur.client_view_own_debit_invoice, FALSE),
                'client_view_all_debit_invoice', COALESCE(ur_rel.client_view_all_debit_invoice, ur.client_view_all_debit_invoice, FALSE),
                'client_manage_debit_invoice', COALESCE(ur_rel.client_manage_debit_invoice, ur.client_manage_debit_invoice, FALSE)
            ) || JSONB_BUILD_OBJECT(
                'client_view_products', COALESCE(ur_rel.client_view_products, ur.client_view_products, FALSE),
                'client_manage_products', COALESCE(ur_rel.client_manage_products, ur.client_manage_products, FALSE),
                'client_view_configuration', COALESCE(ur_rel.client_view_configuration, ur.client_view_configuration, FALSE),
                'client_manage_configuration', COALESCE(ur_rel.client_manage_configuration, ur.client_manage_configuration, FALSE),
                'client_manage_operation', COALESCE(ur_rel.client_manage_operation, ur.client_manage_operation, FALSE),
                'client_view_fuel_prices', COALESCE(ur_rel.client_view_fuel_prices, ur.client_view_fuel_prices, FALSE),
                'client_manage_fuel_prices', COALESCE(ur_rel.client_manage_fuel_prices, ur.client_manage_fuel_prices, FALSE),
                'client_view_nozzle_reading', COALESCE(ur_rel.client_view_nozzle_reading, ur.client_view_nozzle_reading, FALSE),
                'client_view_tank_operation', COALESCE(ur_rel.client_view_tank_operation, ur.client_view_tank_operation, FALSE),
                'client_manage_tank_operation', COALESCE(ur_rel.client_manage_tank_operation, ur.client_manage_tank_operation, FALSE),
                'client_create_transaction', COALESCE(ur_rel.client_create_transaction, ur.client_create_transaction, FALSE),
                'client_view_own_transaction', COALESCE(ur_rel.client_view_own_transaction, ur.client_view_own_transaction, FALSE),
                'client_view_all_transaction', COALESCE(ur_rel.client_view_all_transaction, ur.client_view_all_transaction, FALSE),
                'client_manage_transaction', COALESCE(ur_rel.client_manage_transaction, ur.client_manage_transaction, FALSE),
                'client_create_product_sale', COALESCE(ur_rel.client_create_product_sale, ur.client_create_product_sale, FALSE),
                'client_view_own_product_sale', COALESCE(ur_rel.client_view_own_product_sale, ur.client_view_own_product_sale, FALSE),
                'client_view_all_product_sale', COALESCE(ur_rel.client_view_all_product_sale, ur.client_view_all_product_sale, FALSE),
                'client_manage_product_sale', COALESCE(ur_rel.client_manage_product_sale, ur.client_manage_product_sale, FALSE),
                'client_create_cash_handover', COALESCE(ur_rel.client_create_cash_handover, ur.client_create_cash_handover, FALSE),
                'client_view_own_cash_handover', COALESCE(ur_rel.client_view_own_cash_handover, ur.client_view_own_cash_handover, FALSE),
                'client_view_all_cash_handover', COALESCE(ur_rel.client_view_all_cash_handover, ur.client_view_all_cash_handover, FALSE),
                'client_manage_cash_handover', COALESCE(ur_rel.client_manage_cash_handover, ur.client_manage_cash_handover, FALSE),
                'client_view_nozzle_and_collection_summary', COALESCE(ur_rel.client_view_nozzle_and_collection_summary, ur.client_view_nozzle_and_collection_summary, FALSE),
                'client_manage_and_verify_transaction', COALESCE(ur_rel.client_manage_and_verify_transaction, ur.client_manage_and_verify_transaction, FALSE),
                'client_view_browsers', COALESCE(ur_rel.client_view_browsers, ur.client_view_browsers, FALSE),
                'client_manage_browsers', COALESCE(ur_rel.client_manage_browsers, ur.client_manage_browsers, FALSE),
                'client_view_users', COALESCE(ur_rel.client_view_users, ur.client_view_users, FALSE),
                'client_manage_users', COALESCE(ur_rel.client_manage_users, ur.client_manage_users, FALSE),
                'client_view_roles', COALESCE(ur_rel.client_view_roles, ur.client_view_roles, FALSE),
                'client_manage_roles', COALESCE(ur_rel.client_manage_roles, ur.client_manage_roles, FALSE),
                'client_view_customers', COALESCE(ur_rel.client_view_customers, ur.client_view_customers, FALSE),
                'client_manage_customers', COALESCE(ur_rel.client_manage_customers, ur.client_manage_customers, FALSE),
                'client_view_vendors', COALESCE(ur_rel.client_view_vendors, ur.client_view_vendors, FALSE),
                'client_manage_vendors', COALESCE(ur_rel.client_manage_vendors, ur.client_manage_vendors, FALSE),
                'client_view_fuel_types', COALESCE(ur_rel.client_view_fuel_types, ur.client_view_fuel_types, FALSE),
                'client_manage_fuel_types', COALESCE(ur_rel.client_manage_fuel_types, ur.client_manage_fuel_types, FALSE),
                'client_view_shift_types', COALESCE(ur_rel.client_view_shift_types, ur.client_view_shift_types, FALSE),
                'client_manage_shift_types', COALESCE(ur_rel.client_manage_shift_types, ur.client_manage_shift_types, FALSE),
                'client_view_payment_types', COALESCE(ur_rel.client_view_payment_types, ur.client_view_payment_types, FALSE),
                'client_manage_payment_types', COALESCE(ur_rel.client_manage_payment_types, ur.client_manage_payment_types, FALSE),
                'client_view_vehicle', COALESCE(ur_rel.client_view_vehicle, ur.client_view_vehicle, FALSE),
                'client_manage_vehicle', COALESCE(ur_rel.client_manage_vehicle, ur.client_manage_vehicle, FALSE),
                'client_view_browser_sale', COALESCE(ur_rel.client_view_browser_sale, ur.client_view_browser_sale, FALSE),
                'client_manage_browser_sale', COALESCE(ur_rel.client_manage_browser_sale, ur.client_manage_browser_sale, FALSE)
            ) || JSONB_BUILD_OBJECT(
                'client_manage_invoices', COALESCE(ur_rel.client_manage_invoices, ur.client_manage_invoices, FALSE),
                'client_create_invoice', COALESCE(ur_rel.client_create_invoice, ur.client_create_invoice, FALSE),
                'client_view_all_invoices', COALESCE(ur_rel.client_view_all_invoices, ur.client_view_all_invoices, FALSE),
                'client_view_own_invoices', COALESCE(ur_rel.client_view_own_invoices, ur.client_view_own_invoices, FALSE),
                'client_manage_bills', COALESCE(ur_rel.client_manage_bills, ur.client_manage_bills, FALSE),
                'client_create_bill', COALESCE(ur_rel.client_create_bill, ur.client_create_bill, FALSE),
                'client_view_all_bills', COALESCE(ur_rel.client_view_all_bills, ur.client_view_all_bills, FALSE),
                'client_view_own_bills', COALESCE(ur_rel.client_view_own_bills, ur.client_view_own_bills, FALSE),
                'client_manage_payments', COALESCE(ur_rel.client_manage_payments, ur.client_manage_payments, FALSE),
                'client_create_payment', COALESCE(ur_rel.client_create_payment, ur.client_create_payment, FALSE),
                'client_view_payments', COALESCE(ur_rel.client_view_payments, ur.client_view_payments, FALSE),
                'client_create_browser_sale_invoice', COALESCE(ur_rel.client_create_browser_sale_invoice, ur.client_create_browser_sale_invoice, FALSE),
                'client_create_non_revenue_invoice', COALESCE(ur_rel.client_create_non_revenue_invoice, ur.client_create_non_revenue_invoice, FALSE),
                'client_manage_testing_transaction', COALESCE(ur_rel.client_manage_testing_transaction, ur.client_manage_testing_transaction, FALSE),
                'client_create_testing_transaction', COALESCE(ur_rel.client_create_testing_transaction, ur.client_create_testing_transaction, FALSE),
                'client_view_testing_transaction', COALESCE(ur_rel.client_view_testing_transaction, ur.client_view_testing_transaction, FALSE),
                'client_manage_self_use_transaction', COALESCE(ur_rel.client_manage_self_use_transaction, ur.client_manage_self_use_transaction, FALSE),
                'client_create_self_use_transaction', COALESCE(ur_rel.client_create_self_use_transaction, ur.client_create_self_use_transaction, FALSE),
                'client_view_self_use_transaction', COALESCE(ur_rel.client_view_self_use_transaction, ur.client_view_self_use_transaction, FALSE),
                'client_invite_to_chat', COALESCE(ur_rel.client_invite_to_chat, ur.client_invite_to_chat, FALSE),
                'client_can_chat', COALESCE(ur_rel.client_can_chat, ur.client_can_chat, FALSE),
                'client_create_load_browser', COALESCE(ur_rel.client_create_load_browser, ur.client_create_load_browser, FALSE),
                'client_view_own_load_browser', COALESCE(ur_rel.client_view_own_load_browser, ur.client_view_own_load_browser, FALSE),
                'client_view_all_load_browser', COALESCE(ur_rel.client_view_all_load_browser, ur.client_view_all_load_browser, FALSE),
                'client_manage_load_browser', COALESCE(ur_rel.client_manage_load_browser, ur.client_manage_load_browser, FALSE),
                'client_load_browser_must_be_shift_member', COALESCE(ur_rel.client_load_browser_must_be_shift_member, ur.client_load_browser_must_be_shift_member, FALSE),
                'client_transaction_must_be_shift_member', COALESCE(ur_rel.client_transaction_must_be_shift_member, ur.client_transaction_must_be_shift_member, FALSE),
                'client_non_revenue_must_be_shift_member', COALESCE(ur_rel.client_non_revenue_must_be_shift_member, ur.client_non_revenue_must_be_shift_member, FALSE),
                'client_testing_transaction_must_be_shift_member', COALESCE(ur_rel.client_testing_transaction_must_be_shift_member, ur.client_testing_transaction_must_be_shift_member, FALSE),
                'client_self_use_transaction_must_be_shift_member', COALESCE(ur_rel.client_self_use_transaction_must_be_shift_member, ur.client_self_use_transaction_must_be_shift_member, FALSE),
                'client_debit_invoice_must_be_shift_member', COALESCE(ur_rel.client_debit_invoice_must_be_shift_member, ur.client_debit_invoice_must_be_shift_member, FALSE),
                'client_product_sale_must_be_shift_member', COALESCE(ur_rel.client_product_sale_must_be_shift_member, ur.client_product_sale_must_be_shift_member, FALSE),
                'client_cash_handover_must_be_shift_member', COALESCE(ur_rel.client_cash_handover_must_be_shift_member, ur.client_cash_handover_must_be_shift_member, FALSE),
                'client_manage_vat_report', COALESCE(ur_rel.client_manage_vat_report, ur.client_manage_vat_report, FALSE),
                'client_manage_gst_report', COALESCE(ur_rel.client_manage_gst_report, ur.client_manage_gst_report, FALSE),
                'client_manage_partner_ledger', COALESCE(ur_rel.client_manage_partner_ledger, ur.client_manage_partner_ledger, FALSE),
                'client_manage_dssr_report', COALESCE(ur_rel.client_manage_dssr_report, ur.client_manage_dssr_report, FALSE),
                'client_manage_sales_register', COALESCE(ur_rel.client_manage_sales_register, ur.client_manage_sales_register, FALSE)
            )
        )::JSON INTO result
        FROM mobile_users mu
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id AND rel.industry_id = mu.industry_id
        LEFT JOIN user_role ur_rel ON rel.user_role_id = ur_rel.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        WHERE mu.id = v_user_id
        LIMIT 1;
    END IF;

    IF result IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User or Role not found.');
    END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_user_email;

CREATE OR REPLACE PROCEDURE public.get_user_email(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
	local_result JSON := result;
	user_id INT := (local_result->>'user_id')::INT;
BEGIN

	SELECT JSON_BUILD_OBJECT('email',email) INTO result FROM mobile_users WHERE id = user_id;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.admin_set_secret_key;

CREATE OR REPLACE PROCEDURE public.admin_set_secret_key(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	secret varchar = (local_result ->> 'secret_key')::varchar;
	user_id INT = (local_result ->> 'user_id')::INT;
BEGIN
	IF EXISTS(SELECT id FROM mobile_users WHERE id = user_id) THEN
    	UPDATE mobile_users SET secret_key = secret WHERE id = user_id;
	ELSE
		SELECT row_to_json(fa) FROM (SELECT 'User Not Found' AS "message")fa INTO result;
	END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.store_otp_column_values;

CREATE OR REPLACE PROCEDURE public.store_otp_column_values(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	gen_otp varchar = (local_result ->> 'otp')::varchar;
	user_token varchar = (local_result ->> 'token')::varchar;
	generated_time TIMESTAMP = (local_result ->> 'generated_at')::TIMESTAMP;
	expired_time TIMESTAMP = (local_result ->> 'expired_at')::TIMESTAMP;
	resend_time TIMESTAMP = (local_result ->> 'resend')::TIMESTAMP;
	phone varchar = (local_result ->> 'phone_number')::varchar;
	old_token varchar = (local_result ->> 'old_token')::varchar;
	cid INT = (local_result ->> 'user_id')::INT;
BEGIN

	IF cid IS NOT NULL THEN

		IF EXISTS (SELECT 1 FROM otp_verification WHERE resend_at::TIMESTAMP > NOW() AT TIME ZONE 'UTC' AND customer_id = cid) THEN
			result = json_build_object('message','Please try again later.');
			RETURN;
		END IF;

	ELSEIF old_token IS NOT NULL THEN
		IF EXISTS (SELECT 1 FROM otp_verification WHERE resend_at::TIMESTAMP > NOW() AT TIME ZONE 'UTC' AND token = old_token) THEN
			result = json_build_object('message','Please try again later.');
			RETURN;
		END IF;

	END IF;

	INSERT INTO otp_verification(otp,token,generated_at,expired_at,resend_at,mobile_users_id)
	VALUES (gen_otp,user_token,generated_time,expired_time,resend_time,cid);

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.admin_get_secret_key;

CREATE OR REPLACE PROCEDURE public.admin_get_secret_key(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = (local_result ->> 'user_id')::INT;
	secretkey varchar;
BEGIN

	IF EXISTS(SELECT secret_key FROM mobile_users WHERE id = uid) THEN
		SELECT secret_key INTO secretkey FROM mobile_users WHERE id = uid;
		result := jsonb_build_object('secret_key', secretkey);
	ELSE
		result := jsonb_build_object('message', 'Secret Key Not Found');
	END IF;
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.verify_otp_delete_expired;

CREATE OR REPLACE PROCEDURE public.verify_otp_delete_expired(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	gen_otp varchar = (local_result ->> 'otp')::varchar;
	user_token varchar = (local_result ->> 'token')::varchar;
	time TIMESTAMP = (local_result ->> 'time')::TIMESTAMP;
	delete_from TIMESTAMP = (local_result ->> 'exp_time')::TIMESTAMP;
	stored_otp varchar;
	stored_exp_time TIMESTAMP;
	msg varchar;
	customer_id INT;
	success BOOLEAN = false;
BEGIN

	SELECT otp, expired_at INTO stored_otp, stored_exp_time FROM otp_verification WHERE token = user_token;
	IF stored_otp IS NULL THEN
		msg = 'Internal Server Error';
	ELSE
		IF gen_otp = stored_otp THEN
			IF stored_exp_time > time THEN
				msg = 'OTP verified.';
				success = true;
				DELETE FROM otp_verification WHERE token = user_token;
			ELSE
				msg = 'OTP has been expired.';
				DELETE FROM otp_verification WHERE token = user_token;
			END IF;
		ELSE
			msg = 'Invalid OTP.';
		END IF;
	END IF;

	DELETE FROM otp_verification WHERE expired_at < delete_from;

	SELECT row_to_json(otp) FROM (SELECT msg AS "message",customer_id AS "customer_id",success AS "success")otp INTO result;

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.admin_activation_2fa;

CREATE OR REPLACE PROCEDURE public.admin_activation_2fa(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = (local_result ->> 'user_id')::INT;
BEGIN
	UPDATE mobile_users SET two_factor_authentication = TRUE WHERE id = uid;
	result := jsonb_build_object('success', true);
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.admin_deactivate_2fa;

CREATE OR REPLACE PROCEDURE public.admin_deactivate_2fa(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = COALESCE(
		(local_result ->> 'user_id')::INT,
		(local_result ->> 'id')::INT,
		(local_result ->> 'rec_id')::INT
	);
BEGIN
	IF uid IS NULL OR NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = uid) THEN
		result := jsonb_build_object('code', 1, 'status', false, 'message', 'User not found.');
		RETURN;
	END IF;

	UPDATE mobile_users SET two_factor_authentication = FALSE WHERE id = uid;
	DELETE FROM login_token WHERE mobile_users_id = uid;
	result := jsonb_build_object('code', 0, 'status', true, 'message', 'Operation successful');
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.reset_login_otp;

CREATE OR REPLACE PROCEDURE public.reset_login_otp(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = (local_result ->> 'user_id')::INT;
BEGIN

	DELETE FROM otp_verification WHERE mobile_users_id = uid;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_customer_list;

CREATE OR REPLACE PROCEDURE public.get_customer_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_client_type_id INT;
    v_total INT;
    v_records JSON;
BEGIN
    SELECT id INTO v_client_type_id FROM user_type WHERE LOWER(TRIM(name)) = 'client' LIMIT 1;

    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', mu.id,
            'name', mu.name,
            'email', mu.email,
            'mobile_number', mu.mobile_number,
            'industry_id', mu.industry_id,
            'industry_name', ind.name,
            'is_dealer', COALESCE(mu.is_dealer, FALSE),
            'is_active', COALESCE(mu.is_active, TRUE)
        ) AS row_data
        FROM mobile_users mu
        LEFT JOIN industry ind ON ind.id = mu.industry_id
        WHERE (mu.type_id = v_client_type_id OR COALESCE(mu.is_dealer, FALSE) = TRUE)
          AND (v_search IS NULL OR mu.name ILIKE '%' || v_search || '%' OR mu.email ILIKE '%' || v_search || '%')
        ORDER BY mu.id DESC
    ) sub;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;

CREATE OR REPLACE PROCEDURE public.create_customer(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_name TEXT := NULLIF(TRIM(local_result->>'name'), '');
    v_email TEXT := NULLIF(LOWER(TRIM(local_result->>'email')), '');
    v_mobile TEXT := NULLIF(TRIM(local_result->>'mobile_number'), '');
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_is_dealer BOOLEAN := COALESCE((local_result->>'is_dealer')::BOOLEAN, TRUE);
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_client_type_id INT;
    v_owner_role_id INT;
    v_new_id INT;
BEGIN
    IF v_name IS NULL OR v_email IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Name and email are required.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM mobile_users WHERE LOWER(TRIM(email)) = v_email) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'User already exist with same email');
        RETURN;
    END IF;

    SELECT id INTO v_client_type_id FROM user_type WHERE LOWER(TRIM(name)) = 'client' LIMIT 1;
    SELECT id INTO v_owner_role_id FROM user_role WHERE LOWER(TRIM(name)) = 'owner' AND industry_id IS NULL LIMIT 1;

    INSERT INTO mobile_users (
        name, email, mobile_number, industry_id, type_id, user_role_id,
        street, state_id, country_id, city_id, is_active, is_dealer
    )
    VALUES (
        v_name, v_email, v_mobile, v_industry_id, v_client_type_id, v_owner_role_id,
        NULLIF(TRIM(local_result->>'street'), ''),
        (local_result->>'state_id')::INT,
        (local_result->>'country_id')::INT,
        (local_result->>'city_id')::INT,
        v_is_active, v_is_dealer
    )
    RETURNING id INTO v_new_id;

    IF v_industry_id IS NOT NULL THEN
        INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
        VALUES (v_industry_id, v_new_id, v_owner_role_id);
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_new_id, 'message', 'User created successfully.');
END;
$$;

CREATE OR REPLACE PROCEDURE public.get_access_industry_list(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cid INT := COALESCE(
        (local_result->>'user_id')::INT,
        (local_result->>'users_id')::INT,
        (local_result->>'mobile_user_id')::INT,
        (local_result->>'id')::INT
    );
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_user_type_name VARCHAR;
    v_live_status_id INT;
    v_is_selected_sub_expired BOOLEAN := TRUE;
    industrys JSONB;
    selected_industry JSONB;
BEGIN

    -- Get user type name for user ID
    SELECT LOWER(COALESCE(ut.name, ''))
    INTO v_user_type_name
    FROM mobile_users mu
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE mu.id = cid
    LIMIT 1;

    -- Get active subscription status ID
    SELECT id INTO v_live_status_id 
    FROM subscriptions_status_master 
    WHERE LOWER(TRIM(name)) IN ('active', 'live') 
    ORDER BY CASE WHEN LOWER(TRIM(name)) = 'active' THEN 1 ELSE 2 END 
    LIMIT 1;

    SELECT COALESCE(json_agg(cst)::JSONB, '[]'::jsonb)
    FROM (
        SELECT DISTINCT ON (rel.industry_id)
            rel.id,
            rel.industry_id,
            b.name AS industry,
            b.name AS industry_name,
            (CASE 
                WHEN v_user_type_name = 'admin' THEN FALSE
                WHEN sub.id IS NULL THEN TRUE
                WHEN sub.end_date > CURRENT_DATE THEN FALSE
                ELSE TRUE
            END) AS is_subscription_expired,
            (CASE
                WHEN b.profile_id IS NOT NULL AND att_fs.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl IS NULL OR iurl = '' THEN att_fs.file_path
                        WHEN iurl LIKE '%/' THEN iurl || att_fs.file_path
                        ELSE iurl || '/' || att_fs.file_path
                    END
                ELSE NULL
            END) AS image_url
        FROM mobile_users_industry_rel rel
        LEFT JOIN industry b
            ON rel.industry_id = b.id
        LEFT JOIN attachments att_fs
            ON att_fs.id = b.profile_id
        LEFT JOIN subscriptions sub
            ON sub.industry_id = rel.industry_id 
           AND sub.status_id = v_live_status_id
        WHERE rel.mobile_user_id = cid
        ORDER BY rel.industry_id, rel.id ASC
    ) cst
    INTO industrys;

    SELECT row_to_json(tb)::JSONB
    FROM (
        SELECT
            rel.id,
            COALESCE(c.industry_id, rel.industry_id) AS industry_id,
            b.name AS industry,
            b.name AS industry_name,
            ur.name AS role,
            (CASE 
                WHEN v_user_type_name = 'admin' THEN FALSE
                WHEN sub.id IS NULL THEN TRUE
                WHEN sub.end_date > CURRENT_DATE THEN FALSE
                ELSE TRUE
            END) AS is_subscription_expired,
            (CASE
                WHEN c.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END) AS image_url
        FROM mobile_users c
        LEFT JOIN attachments a ON c.profile_id = a.id
        LEFT JOIN mobile_users_industry_rel rel
            ON rel.mobile_user_id = c.id
            AND (c.industry_id IS NULL OR rel.industry_id = c.industry_id)
        LEFT JOIN industry b
            ON b.id = COALESCE(c.industry_id, rel.industry_id)
        LEFT JOIN user_role ur
            ON ur.id = COALESCE(rel.user_role_id, c.user_role_id)
        LEFT JOIN subscriptions sub
            ON sub.industry_id = COALESCE(c.industry_id, rel.industry_id)
           AND sub.status_id = v_live_status_id
        WHERE c.id = cid AND (c.industry_id IS NOT NULL OR rel.industry_id IS NOT NULL)
        LIMIT 1
    ) tb
    INTO selected_industry;

    IF selected_industry IS NOT NULL AND selected_industry ? 'is_subscription_expired' THEN
        v_is_selected_sub_expired := (selected_industry->>'is_subscription_expired')::BOOLEAN;
    ELSIF industrys IS NOT NULL AND jsonb_array_length(industrys) > 0 THEN
        v_is_selected_sub_expired := COALESCE((industrys->0->>'is_subscription_expired')::BOOLEAN, TRUE);
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'is_subscription_expired', v_is_selected_sub_expired,
        'industries', industrys,
        'selected_industry', selected_industry
    );

END;
$BODY$;


---------------------------- Get Industry Users Dropdown ----------------------------
DROP PROCEDURE IF EXISTS public.get_industry_users_dropdown;

CREATE OR REPLACE PROCEDURE public.get_mobile_user_form(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := COALESCE((result->>'res_id')::INT, (result->>'id')::INT);
    v_rec JSON;
BEGIN
    SELECT json_build_object(
        'id', mu.id,
        'name', mu.name,
        'email', mu.email,
        'mobile_number', mu.mobile_number,
        'industry_id', mu.industry_id,
        'industry_name', ind.name,
        'user_role_id', mu.user_role_id,
        'user_role_name', ur.name,
        'is_active', COALESCE(mu.is_active, TRUE),
        'is_dealer', COALESCE(mu.is_dealer, FALSE),
        'street', mu.street,
        'city_id', mu.city_id,
        'state_id', mu.state_id,
        'country_id', mu.country_id
    )
    INTO v_rec
    FROM mobile_users mu
    LEFT JOIN industry ind ON ind.id = mu.industry_id
    LEFT JOIN user_role ur ON ur.id = mu.user_role_id
    WHERE mu.id = v_id;

    IF v_rec IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'User not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_rec);
END;
$$;

CREATE OR REPLACE PROCEDURE public.get_my_profile(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSON := result;
    v_user_id int;
    v_industry_id int;
    v_image_url text;
    v_user_record record;
BEGIN
    v_user_id := (local_input->>'user_id')::int;
    v_industry_id := (local_input->>'industry_id')::int;
    v_image_url := (local_input->>'image_url')::text;

    IF v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User ID is required.');
        RETURN;
    END IF;

    -- Fetch user details
    SELECT 
        mu.id,
        mu.name,
        mu.email,
        mu.mobile_number,
        mu.street,
        mu.city_id,
        c.name as city_name,
        mu.state_id,
        s.name as state_name,
        mu.country_id,
        co.name as country_name,
        mu.profile_id,
        CASE
            WHEN a.file_path IS NOT NULL THEN
                CASE
                    WHEN COALESCE(v_image_url, '') = '' THEN a.file_path
                    WHEN v_image_url LIKE '%/' THEN v_image_url || a.file_path
                    ELSE v_image_url || '/' || a.file_path
                END
            ELSE NULL
        END as image_url,
        ur.id as user_role_id,
        ur.name as user_role_name,
        COALESCE(mu.reporting_company_name, '') as reporting_company_name,
        COALESCE(mu.reporting_phone, '') as reporting_phone,
        COALESCE(mu.reporting_email, '') as reporting_email,
        COALESCE(mu.reporting_gst_number, '') as reporting_gst_number,
        COALESCE(mu.reporting_vat_number, '') as reporting_vat_number,
        COALESCE(mu.reporting_cin_number, '') as reporting_cin_number,
        mu.reporting_logo_id,
        CASE
            WHEN a_logo.file_path IS NOT NULL THEN
                CASE
                    WHEN COALESCE(v_image_url, '') = '' THEN a_logo.file_path
                    WHEN v_image_url LIKE '%/' THEN v_image_url || a_logo.file_path
                    ELSE v_image_url || '/' || a_logo.file_path
                END
            ELSE NULL
        END as reporting_logo_url,
        COALESCE(mu.reporting_theme_color, '#094E90') as reporting_theme_color,
        COALESCE(mu.reporting_street, '') as reporting_street,
        mu.reporting_city_id,
        c_rep.name as reporting_city_name,
        mu.reporting_state_id,
        s_rep.name as reporting_state_name,
        mu.reporting_country_id,
        co_rep.name as reporting_country_name,
        COALESCE(mu.reporting_pincode, '') as reporting_pincode
    INTO v_user_record
    FROM public.mobile_users mu
    LEFT JOIN public.attachments a ON mu.profile_id = a.id
    LEFT JOIN public.attachments a_logo ON mu.reporting_logo_id = a_logo.id
    LEFT JOIN public.industry_city_master c ON mu.city_id = c.id
    LEFT JOIN public.industry_state_master s ON mu.state_id = s.id
    LEFT JOIN public.industry_country_master co ON mu.country_id = co.id
    LEFT JOIN public.industry_city_master c_rep ON mu.reporting_city_id = c_rep.id
    LEFT JOIN public.industry_state_master s_rep ON mu.reporting_state_id = s_rep.id
    LEFT JOIN public.industry_country_master co_rep ON mu.reporting_country_id = co_rep.id
    LEFT JOIN public.mobile_users_industry_rel mufsr ON mu.id = mufsr.mobile_user_id AND mufsr.industry_id = v_industry_id
    LEFT JOIN public.user_role ur ON mufsr.user_role_id = ur.id
    WHERE mu.id = v_user_id;

    IF NOT FOUND THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User not found.');
        RETURN;
    END IF;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', JSON_BUILD_OBJECT(
            'id', v_user_record.id,
            'name', v_user_record.name,
            'email', v_user_record.email,
            'mobile_number', v_user_record.mobile_number,
            'street', v_user_record.street,
            'city_id', v_user_record.city_id,
            'city_name', v_user_record.city_name,
            'state_id', v_user_record.state_id,
            'state_name', v_user_record.state_name,
            'country_id', v_user_record.country_id,
            'country_name', v_user_record.country_name,
            'image_url', v_user_record.image_url,
            'user_role_id', v_user_record.user_role_id,
            'user_role_name', v_user_record.user_role_name,
            'reporting_company_name', v_user_record.reporting_company_name,
            'reporting_phone', v_user_record.reporting_phone,
            'reporting_email', v_user_record.reporting_email,
            'reporting_gst_number', v_user_record.reporting_gst_number,
            'reporting_vat_number', v_user_record.reporting_vat_number,
            'reporting_cin_number', v_user_record.reporting_cin_number,
            'reporting_logo_id', v_user_record.reporting_logo_id,
            'reporting_logo_url', v_user_record.reporting_logo_url,
            'reporting_theme_color', v_user_record.reporting_theme_color,
            'reporting_street', v_user_record.reporting_street,
            'reporting_city_id', v_user_record.reporting_city_id,
            'reporting_city_name', v_user_record.reporting_city_name,
            'reporting_state_id', v_user_record.reporting_state_id,
            'reporting_state_name', v_user_record.reporting_state_name,
            'reporting_country_id', v_user_record.reporting_country_id,
            'reporting_country_name', v_user_record.reporting_country_name,
            'reporting_pincode', v_user_record.reporting_pincode
        )
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.update_my_profile;

CREATE OR REPLACE PROCEDURE public.update_my_profile(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSONB := result;
    v_user_id int;
    v_name text;
    v_mobile_number text;
    v_street text;
    v_city_id int;
    v_state_id int;
    v_country_id int;
    v_profile_id int;
    v_reporting_company_name text;
    v_reporting_phone text;
    v_reporting_email text;
    v_reporting_gst_number text;
    v_reporting_vat_number text;
    v_reporting_cin_number text;
    v_reporting_logo_id int;
    v_reporting_theme_color text;
    v_reporting_label_color text;
    v_reporting_value_color text;
    v_reporting_street text;
    v_reporting_city_id int;
    v_reporting_state_id int;
    v_reporting_country_id int;
    v_reporting_pincode text;
BEGIN
    v_user_id := (local_input->>'user_id')::int;
    v_name := local_input->>'name';
    v_mobile_number := local_input->>'mobile_number';
    v_street := local_input->>'street';

    -- 0 (or an empty string) means "no value": the reference is cleared below.
    -- Without NULLIF, clients sending placeholder ids (e.g. country_id: 0) would
    -- violate the master-table foreign keys and fail the whole update.
    v_city_id := NULLIF(NULLIF(local_input->>'city_id', '')::int, 0);
    v_state_id := NULLIF(NULLIF(local_input->>'state_id', '')::int, 0);
    v_country_id := NULLIF(NULLIF(local_input->>'country_id', '')::int, 0);
    v_profile_id := NULLIF(NULLIF(local_input->>'profile_id', '')::int, 0);

    IF local_input ? 'reporting_company_name' THEN
        v_reporting_company_name := local_input->>'reporting_company_name';
    END IF;
    IF local_input ? 'reporting_phone' THEN
        v_reporting_phone := local_input->>'reporting_phone';
    END IF;
    IF local_input ? 'reporting_email' THEN
        v_reporting_email := local_input->>'reporting_email';
    END IF;
    IF local_input ? 'reporting_gst_number' THEN
        v_reporting_gst_number := local_input->>'reporting_gst_number';
    END IF;
    IF local_input ? 'reporting_vat_number' THEN
        v_reporting_vat_number := local_input->>'reporting_vat_number';
    END IF;
    IF local_input ? 'reporting_cin_number' THEN
        v_reporting_cin_number := local_input->>'reporting_cin_number';
    END IF;
    IF local_input ? 'reporting_logo_id' THEN
        v_reporting_logo_id := NULLIF(NULLIF(local_input->>'reporting_logo_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_theme_color' THEN
        v_reporting_theme_color := local_input->>'reporting_theme_color';
    END IF;
    IF local_input ? 'reporting_label_color' THEN
        v_reporting_label_color := local_input->>'reporting_label_color';
    END IF;
    IF local_input ? 'reporting_value_color' THEN
        v_reporting_value_color := local_input->>'reporting_value_color';
    END IF;
    IF local_input ? 'reporting_street' THEN
        v_reporting_street := local_input->>'reporting_street';
    END IF;
    IF local_input ? 'reporting_city_id' THEN
        v_reporting_city_id := NULLIF(NULLIF(local_input->>'reporting_city_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_state_id' THEN
        v_reporting_state_id := NULLIF(NULLIF(local_input->>'reporting_state_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_country_id' THEN
        v_reporting_country_id := NULLIF(NULLIF(local_input->>'reporting_country_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_pincode' THEN
        v_reporting_pincode := local_input->>'reporting_pincode';
    END IF;

    IF v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User ID is required.');
        RETURN;
    END IF;

    UPDATE public.mobile_users SET
        name = COALESCE(v_name, name),
        mobile_number = COALESCE(v_mobile_number, mobile_number),
        street = COALESCE(v_street, street),
        city_id = CASE WHEN local_input ? 'city_id' THEN v_city_id ELSE city_id END,
        state_id = CASE WHEN local_input ? 'state_id' THEN v_state_id ELSE state_id END,
        country_id = CASE WHEN local_input ? 'country_id' THEN v_country_id ELSE country_id END,
        profile_id = CASE WHEN local_input ? 'profile_id' THEN v_profile_id ELSE profile_id END,
        reporting_company_name = CASE WHEN local_input ? 'reporting_company_name' THEN v_reporting_company_name ELSE reporting_company_name END,
        reporting_phone = CASE WHEN local_input ? 'reporting_phone' THEN v_reporting_phone ELSE reporting_phone END,
        reporting_email = CASE WHEN local_input ? 'reporting_email' THEN v_reporting_email ELSE reporting_email END,
        reporting_gst_number = CASE WHEN local_input ? 'reporting_gst_number' THEN v_reporting_gst_number ELSE reporting_gst_number END,
        reporting_vat_number = CASE WHEN local_input ? 'reporting_vat_number' THEN v_reporting_vat_number ELSE reporting_vat_number END,
        reporting_cin_number = CASE WHEN local_input ? 'reporting_cin_number' THEN v_reporting_cin_number ELSE reporting_cin_number END,
        reporting_logo_id = CASE WHEN local_input ? 'reporting_logo_id' THEN v_reporting_logo_id ELSE reporting_logo_id END,
        reporting_theme_color = CASE WHEN local_input ? 'reporting_theme_color' THEN v_reporting_theme_color ELSE reporting_theme_color END,
        reporting_label_color = CASE WHEN local_input ? 'reporting_label_color' THEN v_reporting_label_color ELSE reporting_label_color END,
        reporting_value_color = CASE WHEN local_input ? 'reporting_value_color' THEN v_reporting_value_color ELSE reporting_value_color END,
        reporting_street = CASE WHEN local_input ? 'reporting_street' THEN v_reporting_street ELSE reporting_street END,
        reporting_city_id = CASE WHEN local_input ? 'reporting_city_id' THEN v_reporting_city_id ELSE reporting_city_id END,
        reporting_state_id = CASE WHEN local_input ? 'reporting_state_id' THEN v_reporting_state_id ELSE reporting_state_id END,
        reporting_country_id = CASE WHEN local_input ? 'reporting_country_id' THEN v_reporting_country_id ELSE reporting_country_id END,
        reporting_pincode = CASE WHEN local_input ? 'reporting_pincode' THEN v_reporting_pincode ELSE reporting_pincode END
    WHERE id = v_user_id;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true, 'message', 'Profile updated successfully.');
END;
$BODY$;



-- Customer-level Chart of Accounts loader. Kept separate from the existing
-- Industry initial-template procedure to preserve its current behavior.
DROP PROCEDURE IF EXISTS public.save_customer_chart_of_accounts;
