-- Shared station-access check for reporting get/save APIs.
DROP PROCEDURE IF EXISTS public.check_industry_reporting_access(JSONB);
DROP PROCEDURE IF EXISTS public.check_industry_reporting_access(JSON);
CREATE OR REPLACE PROCEDURE public.check_industry_reporting_access(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_user_id INT := NULLIF(local_result->>'user_id', '')::INT;
    v_active_industry_id INT := NULLIF(local_result->>'active_industry_id', '')::INT;
    v_is_admin BOOLEAN := COALESCE((local_result->>'is_admin')::BOOLEAN, FALSE);
    v_access_allowed BOOLEAN := FALSE;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    IF v_is_admin IS TRUE OR v_active_industry_id = v_industry_id THEN
        v_access_allowed := TRUE;
    ELSIF v_user_id IS NOT NULL AND v_user_id > 0 THEN
        SELECT EXISTS (
            SELECT 1
            FROM public.mobile_users_industry_rel rel
            WHERE rel.industry_id = v_industry_id
              AND rel.mobile_user_id = v_user_id
        ) INTO v_access_allowed;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'access_allowed', v_access_allowed
    );
END;
$BODY$;

-- 1. Create Industry Procedure
DROP PROCEDURE IF EXISTS public.create_industry;
CREATE OR REPLACE PROCEDURE public.create_industry(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_fuel_company_id INT := (local_result ->> 'fuel_company_id')::INT;
    v_debit_invoice_code VARCHAR := (local_result ->> 'debit_invoice_code')::VARCHAR;
    v_daily_invoice_code VARCHAR := (local_result ->> 'daily_invoice_code')::VARCHAR;
    v_browser_debit_invoice_code VARCHAR := (local_result ->> 'browser_debit_invoice_code')::VARCHAR;
    v_browser_public_sales_invoice_code VARCHAR := (local_result ->> 'browser_public_sales_invoice_code')::VARCHAR;
    v_day_start_time VARCHAR := COALESCE((local_result ->> 'day_start_time')::VARCHAR, '06:00:00');
    v_street VARCHAR := (local_result ->> 'street')::VARCHAR;
    v_city_id INT := (local_result ->> 'city_id')::INT;
    v_state_id INT := (local_result ->> 'state_id')::INT;
    v_profile_id INT := (local_result ->> 'profile_id')::INT;
    v_user_id INT := (local_result ->> 'user_id')::INT;
    v_default_sales_account_id INT := NULLIF((local_result ->> 'default_sales_account_id')::INT, 0);
    v_default_purchase_account_id INT := NULLIF((local_result ->> 'default_purchase_account_id')::INT, 0);
    v_default_account_receivable_id INT := NULLIF((local_result ->> 'default_account_receivable_id')::INT, 0);
    v_default_account_payable_id INT := NULLIF((local_result ->> 'default_account_payable_id')::INT, 0);
    v_default_account_tax_received_id INT := NULLIF((local_result ->> 'default_account_tax_received_id')::INT, 0);
    v_default_account_tax_paid_id INT := NULLIF((local_result ->> 'default_account_tax_paid_id')::INT, 0);
    v_default_payment_account_id INT := NULLIF((local_result ->> 'default_payment_account_id')::INT, 0);
    v_default_inventory_account_id INT := NULLIF((local_result ->> 'default_inventory_account_id')::INT, 0);
    v_default_cogs_account_id INT := NULLIF((local_result ->> 'default_cogs_account_id')::INT, 0);
    v_override_reporting BOOLEAN := COALESCE((local_result ->> 'override_reporting')::BOOLEAN, FALSE);
    v_reporting_company_name VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_company_name'), '');
    v_reporting_phone VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_phone'), '');
    v_reporting_email VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_email'), '');
    v_reporting_gst_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_gst_number'), '');
    v_reporting_vat_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_vat_number'), '');
    v_reporting_cin_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_cin_number'), '');
    v_reporting_logo_id INT := NULLIF((local_result ->> 'reporting_logo_id')::INT, 0);
    v_reporting_theme_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_theme_color'), ''), '#063bea');
    v_reporting_street VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_street'), '');
    v_reporting_city_id INT := NULLIF((local_result ->> 'reporting_city_id')::INT, 0);
    v_reporting_state_id INT := NULLIF((local_result ->> 'reporting_state_id')::INT, 0);
    v_reporting_country_id INT := NULLIF((local_result ->> 'reporting_country_id')::INT, 0);
    v_reporting_pincode VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_pincode'), '');
    v_owner_role_id INT;
    new_fs_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := json_build_object('success', false, 'message', 'Name is required.');
        RETURN;
    END IF;

    IF v_state_id IS NULL THEN
        result := json_build_object('success', false, 'message', 'State is required.');
        RETURN;
    END IF;

    INSERT INTO industry (
        name,
        industry_type, country_id, email, phone, website, gst_number, vat_number, cin_number, pincode, is_active,
        fuel_company_id,
        debit_invoice_code,
        daily_invoice_code,
        browser_debit_invoice_code,
        browser_public_sales_invoice_code,
        day_start_time,
        street,
        city_id,
        state_id,
        profile_id,
        default_sales_account_id,
        default_purchase_account_id,
        default_account_receivable_id,
        default_account_payable_id,
        default_account_tax_received_id,
        default_account_tax_paid_id,
        default_payment_account_id,
        default_inventory_account_id,
        default_cogs_account_id,
        override_reporting,
        reporting_company_name,
        reporting_phone,
        reporting_email,
        reporting_gst_number,
        reporting_vat_number,
        reporting_cin_number,
        reporting_logo_id,
        reporting_theme_color,
        reporting_street,
        reporting_city_id,
        reporting_state_id,
        reporting_country_id,
        reporting_pincode
    ) VALUES (
        TRIM(v_name),
        COALESCE(NULLIF(local_result ->> 'industry_type', ''), 'manufacturing'),
        NULLIF((local_result ->> 'country_id')::INT, 0),
        NULLIF(TRIM(local_result ->> 'email'), ''),
        NULLIF(TRIM(local_result ->> 'phone'), ''),
        NULLIF(TRIM(local_result ->> 'website'), ''),
        NULLIF(TRIM(local_result ->> 'gst_number'), ''),
        NULLIF(TRIM(local_result ->> 'vat_number'), ''),
        NULLIF(TRIM(local_result ->> 'cin_number'), ''),
        NULLIF(TRIM(local_result ->> 'pincode'), ''),
        COALESCE((local_result ->> 'is_active')::BOOLEAN, TRUE),
        v_fuel_company_id,
        v_debit_invoice_code,
        v_daily_invoice_code,
        v_browser_debit_invoice_code,
        v_browser_public_sales_invoice_code,
        -- v_day_start_time::TIME,
        CASE WHEN NULLIF(TRIM(v_day_start_time), '') IS NULL THEN NULL ELSE TRIM(v_day_start_time)::TIME END,
        CASE WHEN v_street = '' THEN NULL WHEN v_street IS NOT NULL THEN TRIM(v_street) ELSE NULL END,
        v_city_id,
        v_state_id,
        v_profile_id,
        v_default_sales_account_id,
        v_default_purchase_account_id,
        v_default_account_receivable_id,
        v_default_account_payable_id,
        v_default_account_tax_received_id,
        v_default_account_tax_paid_id,
        v_default_payment_account_id,
        v_default_inventory_account_id,
        v_default_cogs_account_id,
        v_override_reporting,
        v_reporting_company_name,
        v_reporting_phone,
        v_reporting_email,
        v_reporting_gst_number,
        v_reporting_vat_number,
        v_reporting_cin_number,
        v_reporting_logo_id,
        v_reporting_theme_color,
        v_reporting_street,
        v_reporting_city_id,
        v_reporting_state_id,
        v_reporting_country_id,
        v_reporting_pincode
    ) RETURNING id INTO new_fs_id;

    -- Auto-create default branch for the newly created industry
    INSERT INTO industry_branch (
        industry_id, name, code, street, city_id, state_id,
        is_default, active, is_deleted, create_uid, create_date, write_uid, write_date
    ) VALUES (
        new_fs_id,
        'Main Branch',
        'MAIN',
        CASE WHEN v_street = '' THEN NULL WHEN v_street IS NOT NULL THEN TRIM(v_street) ELSE NULL END,
        v_city_id,
        v_state_id,
        TRUE,
        TRUE,
        FALSE,
        v_user_id,
        NOW(),
        v_user_id,
        NOW()
    );

    -- Auto-assign new fuel station to all mobile users who have auto_assign_industry = TRUE
    INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id)
    SELECT new_fs_id, mu.id
    FROM mobile_users mu
    WHERE mu.auto_assign_industry = TRUE
    AND NOT EXISTS (
      SELECT 1
      FROM mobile_users_industry_rel mufs
      WHERE mufs.industry_id = new_fs_id
        AND mufs.mobile_user_id = mu.id
  );

    -- Link user_id with Owner role if user_id is provided and relation doesn't exist
    IF v_user_id IS NOT NULL THEN
        SELECT id INTO v_owner_role_id FROM user_role WHERE LOWER(name) = 'owner' LIMIT 1;
        IF NOT EXISTS (
            SELECT 1 FROM mobile_users_industry_rel
            WHERE mobile_user_id = v_user_id AND industry_id = new_fs_id
        ) THEN
            INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
            VALUES (new_fs_id, v_user_id, v_owner_role_id);
        END IF;
    END IF;

    result := json_build_object('success', true, 'id', new_fs_id);
END;
$BODY$;


-- 2. Update Industry Procedure
DROP PROCEDURE IF EXISTS public.update_industry;
CREATE OR REPLACE PROCEDURE public.update_industry(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    res_id INT := COALESCE((local_result ->> 'res_id')::INT, (local_result ->> 'id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_fuel_company_id INT := (local_result ->> 'fuel_company_id')::INT;
    v_debit_invoice_code VARCHAR := (local_result ->> 'debit_invoice_code')::VARCHAR;
    v_daily_invoice_code VARCHAR := (local_result ->> 'daily_invoice_code')::VARCHAR;
    v_browser_debit_invoice_code VARCHAR := (local_result ->> 'browser_debit_invoice_code')::VARCHAR;
    v_browser_public_sales_invoice_code VARCHAR := (local_result ->> 'browser_public_sales_invoice_code')::VARCHAR;
    v_day_start_time VARCHAR := (local_result ->> 'day_start_time')::VARCHAR;
    v_street VARCHAR := (local_result ->> 'street')::VARCHAR;
    v_city_id INT := (local_result ->> 'city_id')::INT;
    v_state_id INT := (local_result ->> 'state_id')::INT;
    v_profile_id INT := (local_result ->> 'profile_id')::INT;
BEGIN
    IF res_id IS NULL OR res_id <= 0 THEN
        result := json_build_object('success', false, 'message', 'ID is required.');
        RETURN;
    END IF;

    UPDATE industry
    SET
        name = CASE
            WHEN v_name = '' THEN NULL
            WHEN v_name IS NOT NULL THEN TRIM(v_name)
            ELSE name
        END,
        industry_type = CASE WHEN local_result ? 'industry_type' THEN COALESCE(NULLIF(local_result ->> 'industry_type', ''), 'manufacturing') ELSE industry_type END,
        country_id = CASE WHEN local_result ? 'country_id' THEN NULLIF((local_result ->> 'country_id')::INT, 0) ELSE country_id END,
        email = CASE WHEN local_result ? 'email' THEN NULLIF(TRIM(local_result ->> 'email'), '') ELSE email END,
        phone = CASE WHEN local_result ? 'phone' THEN NULLIF(TRIM(local_result ->> 'phone'), '') ELSE phone END,
        website = CASE WHEN local_result ? 'website' THEN NULLIF(TRIM(local_result ->> 'website'), '') ELSE website END,
        gst_number = CASE WHEN local_result ? 'gst_number' THEN NULLIF(TRIM(local_result ->> 'gst_number'), '') ELSE gst_number END,
        vat_number = CASE WHEN local_result ? 'vat_number' THEN NULLIF(TRIM(local_result ->> 'vat_number'), '') ELSE vat_number END,
        cin_number = CASE WHEN local_result ? 'cin_number' THEN NULLIF(TRIM(local_result ->> 'cin_number'), '') ELSE cin_number END,
        pincode = CASE WHEN local_result ? 'pincode' THEN NULLIF(TRIM(local_result ->> 'pincode'), '') ELSE pincode END,
        is_active = CASE WHEN local_result ? 'is_active' THEN COALESCE((local_result ->> 'is_active')::BOOLEAN, TRUE) ELSE is_active END,
        fuel_company_id = CASE WHEN v_fuel_company_id = 0 THEN NULL WHEN v_fuel_company_id IS NOT NULL THEN v_fuel_company_id ELSE fuel_company_id END,
        debit_invoice_code = CASE
            WHEN v_debit_invoice_code = '' THEN NULL
            WHEN v_debit_invoice_code IS NOT NULL THEN TRIM(v_debit_invoice_code)
            ELSE debit_invoice_code
        END,
        daily_invoice_code = CASE
            WHEN v_daily_invoice_code = '' THEN NULL
            WHEN v_daily_invoice_code IS NOT NULL THEN TRIM(v_daily_invoice_code)
            ELSE daily_invoice_code
        END,
        browser_debit_invoice_code = CASE
            WHEN v_browser_debit_invoice_code = '' THEN NULL
            WHEN v_browser_debit_invoice_code IS NOT NULL THEN TRIM(v_browser_debit_invoice_code)
            ELSE browser_debit_invoice_code
        END,
        browser_public_sales_invoice_code = CASE
            WHEN v_browser_public_sales_invoice_code = '' THEN NULL
            WHEN v_browser_public_sales_invoice_code IS NOT NULL THEN TRIM(v_browser_public_sales_invoice_code)
            ELSE browser_public_sales_invoice_code
        END,
        day_start_time = COALESCE(v_day_start_time::TIME, day_start_time),
        street = CASE
            WHEN v_street = '' THEN NULL
            WHEN v_street IS NOT NULL THEN TRIM(v_street)
            ELSE street
        END,
        city_id = CASE WHEN v_city_id = 0 THEN NULL WHEN v_city_id IS NOT NULL THEN v_city_id ELSE city_id END,
        state_id = CASE WHEN v_state_id = 0 THEN NULL WHEN v_state_id IS NOT NULL THEN v_state_id ELSE state_id END,
        profile_id = CASE WHEN v_profile_id = 0 THEN NULL WHEN v_profile_id IS NOT NULL THEN v_profile_id ELSE profile_id END,
        default_sales_account_id = CASE WHEN local_result ? 'default_sales_account_id' THEN NULLIF((local_result ->> 'default_sales_account_id')::INT, 0) ELSE default_sales_account_id END,
        default_purchase_account_id = CASE WHEN local_result ? 'default_purchase_account_id' THEN NULLIF((local_result ->> 'default_purchase_account_id')::INT, 0) ELSE default_purchase_account_id END,
        default_account_receivable_id = CASE WHEN local_result ? 'default_account_receivable_id' THEN NULLIF((local_result ->> 'default_account_receivable_id')::INT, 0) ELSE default_account_receivable_id END,
        default_account_payable_id = CASE WHEN local_result ? 'default_account_payable_id' THEN NULLIF((local_result ->> 'default_account_payable_id')::INT, 0) ELSE default_account_payable_id END,
        default_account_tax_received_id = CASE WHEN local_result ? 'default_account_tax_received_id' THEN NULLIF((local_result ->> 'default_account_tax_received_id')::INT, 0) ELSE default_account_tax_received_id END,
        default_account_tax_paid_id = CASE WHEN local_result ? 'default_account_tax_paid_id' THEN NULLIF((local_result ->> 'default_account_tax_paid_id')::INT, 0) ELSE default_account_tax_paid_id END,
        default_payment_account_id = CASE WHEN local_result ? 'default_payment_account_id' THEN NULLIF((local_result ->> 'default_payment_account_id')::INT, 0) ELSE default_payment_account_id END,
        default_inventory_account_id = CASE WHEN local_result ? 'default_inventory_account_id' THEN NULLIF((local_result ->> 'default_inventory_account_id')::INT, 0) ELSE default_inventory_account_id END,
        default_cogs_account_id = CASE WHEN local_result ? 'default_cogs_account_id' THEN NULLIF((local_result ->> 'default_cogs_account_id')::INT, 0) ELSE default_cogs_account_id END,
        override_reporting = CASE WHEN local_result ? 'override_reporting' THEN (local_result ->> 'override_reporting')::BOOLEAN ELSE override_reporting END,
        reporting_company_name = CASE WHEN local_result ? 'reporting_company_name' THEN NULLIF(TRIM(local_result ->> 'reporting_company_name'), '') ELSE reporting_company_name END,
        reporting_phone = CASE WHEN local_result ? 'reporting_phone' THEN NULLIF(TRIM(local_result ->> 'reporting_phone'), '') ELSE reporting_phone END,
        reporting_email = CASE WHEN local_result ? 'reporting_email' THEN NULLIF(TRIM(local_result ->> 'reporting_email'), '') ELSE reporting_email END,
        reporting_gst_number = CASE WHEN local_result ? 'reporting_gst_number' THEN NULLIF(TRIM(local_result ->> 'reporting_gst_number'), '') ELSE reporting_gst_number END,
        reporting_vat_number = CASE WHEN local_result ? 'reporting_vat_number' THEN NULLIF(TRIM(local_result ->> 'reporting_vat_number'), '') ELSE reporting_vat_number END,
        reporting_cin_number = CASE WHEN local_result ? 'reporting_cin_number' THEN NULLIF(TRIM(local_result ->> 'reporting_cin_number'), '') ELSE reporting_cin_number END,
        reporting_logo_id = CASE WHEN local_result ? 'reporting_logo_id' THEN NULLIF((local_result ->> 'reporting_logo_id')::INT, 0) ELSE reporting_logo_id END,
        reporting_theme_color = CASE WHEN local_result ? 'reporting_theme_color' THEN COALESCE(NULLIF(TRIM(local_result ->> 'reporting_theme_color'), ''), '#063bea') ELSE reporting_theme_color END,
        reporting_street = CASE WHEN local_result ? 'reporting_street' THEN NULLIF(TRIM(local_result ->> 'reporting_street'), '') ELSE reporting_street END,
        reporting_city_id = CASE WHEN local_result ? 'reporting_city_id' THEN NULLIF((local_result ->> 'reporting_city_id')::INT, 0) ELSE reporting_city_id END,
        reporting_state_id = CASE WHEN local_result ? 'reporting_state_id' THEN NULLIF((local_result ->> 'reporting_state_id')::INT, 0) ELSE reporting_state_id END,
        reporting_country_id = CASE WHEN local_result ? 'reporting_country_id' THEN NULLIF((local_result ->> 'reporting_country_id')::INT, 0) ELSE reporting_country_id END,
        reporting_pincode = CASE WHEN local_result ? 'reporting_pincode' THEN NULLIF(TRIM(local_result ->> 'reporting_pincode'), '') ELSE reporting_pincode END
    WHERE id = res_id;

    result := json_build_object('success', true);
END;
$BODY$;


-- 3. Get Industry List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_list;
CREATE OR REPLACE PROCEDURE public.get_industry_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE(
        (local_result ->> 'mobile_user_id')::INT,
        (local_result ->> 'user_id')::INT,
        (local_result ->> 'customer_id')::INT,
        (local_result ->> 'id')::INT
    );
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    v_column VARCHAR := (local_result ->> 'column')::VARCHAR;
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    v_image_url VARCHAR := (local_result ->> 'image_url')::VARCHAR;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(fs.id)
    INTO total_records
    FROM industry fs
    LEFT JOIN fuel_company fc ON fs.fuel_company_id = fc.id
    LEFT JOIN city_master cm ON fs.city_id = cm.id
    LEFT JOIN state_master sm ON fs.state_id = sm.id
    WHERE (v_user_id IS NULL OR v_user_id <= 0 OR EXISTS (
        SELECT 1 FROM mobile_users_industry_rel rel
        WHERE rel.industry_id = fs.id AND rel.mobile_user_id = v_user_id
    ))
      AND (search_word IS NULL OR TRIM(search_word) = '' OR
           CASE v_column
               WHEN 'name' THEN fs.name ILIKE '%' || search_word || '%'
               WHEN 'company' THEN fc.name ILIKE '%' || search_word || '%'
               WHEN 'state' THEN sm.name ILIKE '%' || search_word || '%'
               WHEN 'city' THEN cm.name ILIKE '%' || search_word || '%'
               ELSE fs.name ILIKE '%' || search_word || '%'
           END
    );

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'industry_type', t.industry_type,
            'country_id', t.country_id,
            'email', t.email,
            'phone', t.phone,
            'is_active', t.is_active,
            'fuel_company_name', t.fuel_company_name,
            'city_name', t.city_name,
            'state_name', t.state_name,
            'profile_id', t.profile_id,
            'image_url', t.image_url,
            'default_sales_account_id', t.default_sales_account_id,
            'default_sales_account_name', t.default_sales_account_name,
            'default_purchase_account_id', t.default_purchase_account_id,
            'default_purchase_account_name', t.default_purchase_account_name,
            'default_account_receivable_id', t.default_account_receivable_id,
            'default_account_receivable_name', t.default_account_receivable_name,
            'default_account_payable_id', t.default_account_payable_id,
            'default_account_payable_name', t.default_account_payable_name,
            'default_account_tax_received_id', t.default_account_tax_received_id,
            'default_account_tax_received_name', t.default_account_tax_received_name,
            'default_account_tax_paid_id', t.default_account_tax_paid_id,
            'default_account_tax_paid_name', t.default_account_tax_paid_name,
            'default_payment_account_id', t.default_payment_account_id,
            'default_payment_account_name', t.default_payment_account_name,
            'default_inventory_account_id', t.default_inventory_account_id,
            'default_inventory_account_name', t.default_inventory_account_name,
            'default_cogs_account_id', t.default_cogs_account_id,
            'default_cogs_account_name', t.default_cogs_account_name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            fs.id,
            fs.name,
            fs.industry_type, fs.country_id, fs.email, fs.phone, fs.website, fs.gst_number, fs.vat_number, fs.cin_number, fs.pincode, fs.is_active,
            fc.name AS fuel_company_name,
            cm.name AS city_name,
            sm.name AS state_name,
            fs.profile_id,
            CASE
                WHEN fs.profile_id IS NOT NULL AND att.file_path IS NOT NULL THEN
                    CASE
                        WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                        WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                        ELSE v_image_url || '/' || att.file_path
                    END
                ELSE NULL
            END AS image_url,
            fs.default_sales_account_id,
            aa_sales.name AS default_sales_account_name,
            fs.default_purchase_account_id,
            aa_purch.name AS default_purchase_account_name,
            fs.default_account_receivable_id,
            aa_rec.name AS default_account_receivable_name,
            fs.default_account_payable_id,
            aa_pay.name AS default_account_payable_name,
            fs.default_account_tax_received_id,
            aa_tax_rec.name AS default_account_tax_received_name,
            fs.default_account_tax_paid_id,
            aa_tax_paid.name AS default_account_tax_paid_name,
            fs.default_payment_account_id,
            aa_paym.name AS default_payment_account_name,
            fs.default_inventory_account_id,
            aa_inv.name AS default_inventory_account_name,
            fs.default_cogs_account_id,
            aa_cogs.name AS default_cogs_account_name
        FROM industry fs
        LEFT JOIN fuel_company fc ON fs.fuel_company_id = fc.id
        LEFT JOIN city_master cm ON fs.city_id = cm.id
        LEFT JOIN state_master sm ON fs.state_id = sm.id
        LEFT JOIN attachments att ON att.id = fs.profile_id
        LEFT JOIN account_account aa_sales ON aa_sales.id = fs.default_sales_account_id
        LEFT JOIN account_account aa_purch ON aa_purch.id = fs.default_purchase_account_id
        LEFT JOIN account_account aa_rec ON aa_rec.id = fs.default_account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = fs.default_account_payable_id
        LEFT JOIN account_account aa_tax_rec ON aa_tax_rec.id = fs.default_account_tax_received_id
        LEFT JOIN account_account aa_tax_paid ON aa_tax_paid.id = fs.default_account_tax_paid_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = fs.default_payment_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = fs.default_inventory_account_id
        LEFT JOIN account_account aa_cogs ON aa_cogs.id = fs.default_cogs_account_id
        WHERE (v_user_id IS NULL OR v_user_id <= 0 OR EXISTS (
            SELECT 1 FROM mobile_users_industry_rel rel
            WHERE rel.industry_id = fs.id AND rel.mobile_user_id = v_user_id
        ))
          AND (search_word IS NULL OR TRIM(search_word) = '' OR
               CASE v_column
                   WHEN 'name' THEN fs.name ILIKE '%' || search_word || '%'
                   WHEN 'company' THEN fc.name ILIKE '%' || search_word || '%'
                   WHEN 'state' THEN sm.name ILIKE '%' || search_word || '%'
                   WHEN 'city' THEN cm.name ILIKE '%' || search_word || '%'
                   ELSE fs.name ILIKE '%' || search_word || '%'
               END
        )
        ORDER BY fs.name ASC
        LIMIT limit_value OFFSET offset_value
    ) t;

    result := jsonb_build_object(
        'total_records', total_records,
        'total_pages', total_pages,
        'page_size', limit_value,
        'data', records
    );
END;
$BODY$;


-- 4. Get Industry Form Procedure
DROP PROCEDURE IF EXISTS public.get_industry_form;
CREATE OR REPLACE PROCEDURE public.get_industry_form(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'id')::INT);
    v_image_url VARCHAR := (local_result ->> 'image_url')::VARCHAR;
BEGIN
    SELECT row_to_json(comp) INTO result
    FROM (
        SELECT
            fs.id,
            fs.name,
            fs.industry_type, fs.country_id, fs.email, fs.phone, fs.website, fs.gst_number, fs.vat_number, fs.cin_number, fs.pincode, fs.is_active,
            EXISTS (
                SELECT 1
                FROM subscriptions sub
                JOIN subscriptions_status_master sub_status ON sub_status.id = sub.status_id
                WHERE sub.industry_id = fs.id
                  AND LOWER(TRIM(sub_status.name)) IN ('active', 'live')
                  AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
            ) AS has_active_subscription,
            EXISTS (
                SELECT 1
                FROM account_account customer_coa
                WHERE customer_coa.customer_id = sub_customer.id
            ) AS has_customer_coa,
            fs.fuel_company_id,
            fc.name AS fuel_company_name,
            fs.debit_invoice_code,
            fs.daily_invoice_code,
            fs.browser_debit_invoice_code,
            fs.browser_public_sales_invoice_code,
            COALESCE(fs.day_start_time::VARCHAR, '06:00:00') AS day_start_time,
            fs.street,
            fs.city_id,
            cm.name AS city_name,
            fs.state_id,
            sm.name AS state_name,
            fs.profile_id,
            CASE
                WHEN fs.profile_id IS NOT NULL AND att.file_path IS NOT NULL THEN
                    CASE
                        WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                        WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                        ELSE v_image_url || '/' || att.file_path
                    END
                ELSE NULL
            END AS image_url,
            fs.default_sales_account_id,
            aa_sales.name AS default_sales_account_name,
            aa_sales.code AS default_sales_account_code,
            fs.default_purchase_account_id,
            aa_purch.name AS default_purchase_account_name,
            aa_purch.code AS default_purchase_account_code,
            fs.default_account_receivable_id,
            aa_rec.name AS default_account_receivable_name,
            aa_rec.code AS default_account_receivable_code,
            fs.default_account_payable_id,
            aa_pay.name AS default_account_payable_name,
            aa_pay.code AS default_account_payable_code,
            fs.default_account_tax_received_id,
            aa_tax_rec.name AS default_account_tax_received_name,
            aa_tax_rec.code AS default_account_tax_received_code,
            fs.default_account_tax_paid_id,
            aa_tax_paid.name AS default_account_tax_paid_name,
            aa_tax_paid.code AS default_account_tax_paid_code,
            fs.default_payment_account_id,
            aa_paym.name AS default_payment_account_name,
            aa_paym.code AS default_payment_account_code,
            fs.default_inventory_account_id,
            aa_inv.name AS default_inventory_account_name,
            aa_inv.code AS default_inventory_account_code,
            fs.default_cogs_account_id,
            aa_cogs.name AS default_cogs_account_name,
            aa_cogs.code AS default_cogs_account_code,
            COALESCE(fs.override_reporting, FALSE) AS override_reporting,
            COALESCE(fs.reporting_company_name, '') AS reporting_company_name,
            COALESCE(fs.reporting_phone, '') AS reporting_phone,
            COALESCE(fs.reporting_email, '') AS reporting_email,
            COALESCE(fs.reporting_gst_number, '') AS reporting_gst_number,
            COALESCE(fs.reporting_vat_number, '') AS reporting_vat_number,
            COALESCE(fs.reporting_cin_number, '') AS reporting_cin_number,
            fs.reporting_logo_id,
            CASE
                WHEN fs.reporting_logo_id IS NOT NULL AND att_rep.file_path IS NOT NULL THEN
                    CASE
                        WHEN v_image_url IS NULL OR v_image_url = '' THEN att_rep.file_path
                        WHEN v_image_url LIKE '%/' THEN v_image_url || att_rep.file_path
                        ELSE v_image_url || '/' || att_rep.file_path
                    END
                ELSE NULL
            END AS reporting_logo_url,
            COALESCE(fs.reporting_theme_color, '#063bea') AS reporting_theme_color,
            COALESCE(fs.reporting_street, '') AS reporting_street,
            fs.reporting_city_id,
            cm_rep.name AS reporting_city_name,
            fs.reporting_state_id,
            sm_rep.name AS reporting_state_name,
            fs.reporting_country_id,
            cn_rep.name AS reporting_country_name,
            COALESCE(fs.reporting_pincode, '') AS reporting_pincode
        FROM industry fs
        LEFT JOIN fuel_company fc ON fs.fuel_company_id = fc.id
        LEFT JOIN city_master cm ON fs.city_id = cm.id
        LEFT JOIN state_master sm ON fs.state_id = sm.id
        LEFT JOIN attachments att ON att.id = fs.profile_id
        LEFT JOIN attachments att_rep ON att_rep.id = fs.reporting_logo_id
        LEFT JOIN city_master cm_rep ON cm_rep.id = fs.reporting_city_id
        LEFT JOIN state_master sm_rep ON sm_rep.id = fs.reporting_state_id
        LEFT JOIN country_master cn_rep ON cn_rep.id = fs.reporting_country_id
        LEFT JOIN LATERAL (
            SELECT sub.mobile_user_id
            FROM subscriptions sub
            JOIN subscriptions_status_master sub_status ON sub_status.id = sub.status_id
            WHERE sub.industry_id = fs.id
              AND LOWER(TRIM(sub_status.name)) IN ('active', 'live')
              AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
              AND sub.mobile_user_id IS NOT NULL
            ORDER BY sub.id DESC
            LIMIT 1
        ) active_subscription ON TRUE
        LEFT JOIN mobile_users sub_customer
            ON sub_customer.id = active_subscription.mobile_user_id
        LEFT JOIN account_account aa_sales ON aa_sales.id = fs.default_sales_account_id
        LEFT JOIN account_account aa_purch ON aa_purch.id = fs.default_purchase_account_id
        LEFT JOIN account_account aa_rec ON aa_rec.id = fs.default_account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = fs.default_account_payable_id
        LEFT JOIN account_account aa_tax_rec ON aa_tax_rec.id = fs.default_account_tax_received_id
        LEFT JOIN account_account aa_tax_paid ON aa_tax_paid.id = fs.default_account_tax_paid_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = fs.default_payment_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = fs.default_inventory_account_id
        LEFT JOIN account_account aa_cogs ON aa_cogs.id = fs.default_cogs_account_id
        WHERE fs.id = rec_id
    ) comp;
END;
$BODY$;


-- 5. Delete Industry Procedure
DROP PROCEDURE IF EXISTS public.delete_industry;
CREATE OR REPLACE PROCEDURE public.delete_industry(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    IF rec_id IS NULL OR rec_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    BEGIN
        -- Clean up rel table entries first
        DELETE FROM mobile_users_industry_rel WHERE industry_id = rec_id;
        DELETE FROM industry WHERE id = rec_id;
        result := json_build_object('success', true);
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := json_build_object('success', false);
    END;
END;
$BODY$;


-- 6. Get Industry Dropdown List Procedure (Without offset/limit)
DROP PROCEDURE IF EXISTS public.get_industry_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_industry_dropdown_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE(
        (local_result ->> 'mobile_user_id')::INT,
        (local_result ->> 'user_id')::INT,
        (local_result ->> 'customer_id')::INT,
        (local_result ->> 'id')::INT
    );
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    v_image_url VARCHAR := (local_result ->> 'image_url')::VARCHAR;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'fuel_company_id', t.fuel_company_id,
            'fuel_company_name', t.fuel_company_name,
            'debit_invoice_code', t.debit_invoice_code,
            'daily_invoice_code', t.daily_invoice_code,
            'browser_debit_invoice_code', t.browser_debit_invoice_code,
            'browser_public_sales_invoice_code', t.browser_public_sales_invoice_code,
            'day_start_time', t.day_start_time,
            'street', t.street,
            'city_id', t.city_id,
            'city_name', t.city_name,
            'state_id', t.state_id,
            'state_name', t.state_name,
            'profile_id', t.profile_id,
            'image_url', t.image_url,
            'default_sales_account_id', t.default_sales_account_id,
            'default_sales_account_name', t.default_sales_account_name,
            'default_purchase_account_id', t.default_purchase_account_id,
            'default_purchase_account_name', t.default_purchase_account_name,
            'default_account_receivable_id', t.default_account_receivable_id,
            'default_account_receivable_name', t.default_account_receivable_name,
            'default_account_payable_id', t.default_account_payable_id,
            'default_account_payable_name', t.default_account_payable_name,
            'default_account_tax_received_id', t.default_account_tax_received_id,
            'default_account_tax_received_name', t.default_account_tax_received_name,
            'default_account_tax_paid_id', t.default_account_tax_paid_id,
            'default_account_tax_paid_name', t.default_account_tax_paid_name,
            'default_payment_account_id', t.default_payment_account_id,
            'default_payment_account_name', t.default_payment_account_name,
            'default_inventory_account_id', t.default_inventory_account_id,
            'default_inventory_account_name', t.default_inventory_account_name,
            'default_cogs_account_id', t.default_cogs_account_id,
            'default_cogs_account_name', t.default_cogs_account_name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            fs.id,
            fs.name,
            fs.fuel_company_id,
            fc.name AS fuel_company_name,
            fs.debit_invoice_code,
            fs.daily_invoice_code,
            fs.browser_debit_invoice_code,
            fs.browser_public_sales_invoice_code,
            COALESCE(fs.day_start_time::VARCHAR, '06:00:00') AS day_start_time,
            fs.street,
            fs.city_id,
            cm.name AS city_name,
            fs.state_id,
            sm.name AS state_name,
            fs.profile_id,
            CASE
                WHEN fs.profile_id IS NOT NULL AND att.file_path IS NOT NULL THEN
                    CASE
                        WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                        WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                        ELSE v_image_url || '/' || att.file_path
                    END
                ELSE NULL
            END AS image_url,
            fs.default_sales_account_id,
            aa_sales.name AS default_sales_account_name,
            fs.default_purchase_account_id,
            aa_purch.name AS default_purchase_account_name,
            fs.default_account_receivable_id,
            aa_rec.name AS default_account_receivable_name,
            fs.default_account_payable_id,
            aa_pay.name AS default_account_payable_name,
            fs.default_account_tax_received_id,
            aa_tax_rec.name AS default_account_tax_received_name,
            fs.default_account_tax_paid_id,
            aa_tax_paid.name AS default_account_tax_paid_name,
            fs.default_payment_account_id,
            aa_paym.name AS default_payment_account_name,
            fs.default_inventory_account_id,
            aa_inv.name AS default_inventory_account_name,
            fs.default_cogs_account_id,
            aa_cogs.name AS default_cogs_account_name
        FROM industry fs
        LEFT JOIN fuel_company fc ON fs.fuel_company_id = fc.id
        LEFT JOIN city_master cm ON fs.city_id = cm.id
        LEFT JOIN state_master sm ON fs.state_id = sm.id
        LEFT JOIN attachments att ON att.id = fs.profile_id
        LEFT JOIN account_account aa_sales ON aa_sales.id = fs.default_sales_account_id
        LEFT JOIN account_account aa_purch ON aa_purch.id = fs.default_purchase_account_id
        LEFT JOIN account_account aa_rec ON aa_rec.id = fs.default_account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = fs.default_account_payable_id
        LEFT JOIN account_account aa_tax_rec ON aa_tax_rec.id = fs.default_account_tax_received_id
        LEFT JOIN account_account aa_tax_paid ON aa_tax_paid.id = fs.default_account_tax_paid_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = fs.default_payment_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = fs.default_inventory_account_id
        LEFT JOIN account_account aa_cogs ON aa_cogs.id = fs.default_cogs_account_id
        WHERE (v_user_id IS NULL OR v_user_id <= 0 OR EXISTS (
            SELECT 1 FROM mobile_users_industry_rel rel
            WHERE rel.industry_id = fs.id AND rel.mobile_user_id = v_user_id
        ))
          AND (search_word IS NULL OR fs.name ILIKE '%' || search_word || '%')
        ORDER BY fs.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 7. Get Industry Reporting Procedure
DROP PROCEDURE IF EXISTS public.get_industry_reporting;
CREATE OR REPLACE PROCEDURE public.get_industry_reporting(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := COALESCE(
        (local_result ->> 'industry_id')::INT,
        (local_result ->> 'rec_id')::INT,
        (local_result ->> 'id')::INT
    );
    v_image_url VARCHAR := (local_result ->> 'image_url')::VARCHAR;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    SELECT row_to_json(comp) INTO result
    FROM (
        SELECT
            fs.id AS industry_id,
            fs.name AS industry_name,
            COALESCE(fs.override_reporting, FALSE) AS override_reporting,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_company_name, '')
                ELSE COALESCE(owner_info.company_name, '')
            END AS reporting_company_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_phone, '')
                ELSE COALESCE(owner_info.phone, '')
            END AS reporting_phone,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_email, '')
                ELSE COALESCE(owner_info.email, '')
            END AS reporting_email,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_gst_number, '')
                ELSE COALESCE(owner_info.gst_number, '')
            END AS reporting_gst_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_vat_number, '')
                ELSE COALESCE(owner_info.vat_number, '')
            END AS reporting_vat_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_cin_number, '')
                ELSE COALESCE(owner_info.cin_number, '')
            END AS reporting_cin_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_logo_id
                ELSE owner_info.logo_id
            END AS reporting_logo_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN
                    CASE
                        WHEN fs.reporting_logo_id IS NOT NULL AND att.file_path IS NOT NULL THEN
                            CASE
                                WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                                WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                                ELSE v_image_url || '/' || att.file_path
                            END
                        ELSE NULL
                    END
                ELSE owner_info.logo_url
            END AS reporting_logo_url,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_watermark_logo_id
                ELSE owner_info.watermark_logo_id
            END AS reporting_watermark_logo_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN
                    CASE
                        WHEN fs.reporting_watermark_logo_id IS NOT NULL AND att_watermark.file_path IS NOT NULL THEN
                            CASE
                                WHEN v_image_url IS NULL OR v_image_url = '' THEN att_watermark.file_path
                                WHEN v_image_url LIKE '%/' THEN v_image_url || att_watermark.file_path
                                ELSE v_image_url || '/' || att_watermark.file_path
                            END
                        ELSE NULL
                    END
                ELSE owner_info.watermark_logo_url
            END AS reporting_watermark_logo_url,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_theme_color, '#063bea')
                ELSE COALESCE(owner_info.theme_color, '#063bea')
            END AS reporting_theme_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(NULLIF(TRIM(fs.reporting_label_color), ''), '#0f172a')
                ELSE COALESCE(owner_info.label_color, '#0f172a')
            END AS reporting_label_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(NULLIF(TRIM(fs.reporting_value_color), ''), '#212529')
                ELSE COALESCE(owner_info.value_color, '#212529')
            END AS reporting_value_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(NULLIF(TRIM(fs.reporting_table_header_color), ''), '#ffffff')
                ELSE COALESCE(owner_info.table_header_color, '#ffffff')
            END AS reporting_table_header_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_street, '')
                ELSE COALESCE(owner_info.street, '')
            END AS reporting_street,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_city_id
                ELSE owner_info.city_id
            END AS reporting_city_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN cm.name
                ELSE owner_info.city_name
            END AS reporting_city_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_state_id
                ELSE owner_info.state_id
            END AS reporting_state_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN sm.name
                ELSE owner_info.state_name
            END AS reporting_state_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_country_id
                ELSE owner_info.country_id
            END AS reporting_country_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN cn.name
                ELSE owner_info.country_name
            END AS reporting_country_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_pincode, '')
                ELSE COALESCE(owner_info.pincode, '')
            END AS reporting_pincode
        FROM industry fs
        LEFT JOIN attachments att ON att.id = fs.reporting_logo_id
        LEFT JOIN attachments att_watermark ON att_watermark.id = fs.reporting_watermark_logo_id
        LEFT JOIN city_master cm ON cm.id = fs.reporting_city_id
        LEFT JOIN state_master sm ON sm.id = fs.reporting_state_id
        LEFT JOIN country_master cn ON cn.id = fs.reporting_country_id
        LEFT JOIN LATERAL (
            SELECT
                mu_o.id AS owner_id,
                COALESCE(mu_o.reporting_company_name, '') AS company_name,
                COALESCE(mu_o.reporting_phone, mu_o.mobile_number, '') AS phone,
                COALESCE(mu_o.reporting_email, mu_o.email, '') AS email,
                COALESCE(mu_o.reporting_gst_number, '') AS gst_number,
                COALESCE(mu_o.reporting_vat_number, '') AS vat_number,
                COALESCE(mu_o.reporting_cin_number, '') AS cin_number,
                mu_o.reporting_logo_id AS logo_id,
                mu_o.reporting_watermark_logo_id AS watermark_logo_id,
                CASE
                    WHEN mu_o.reporting_logo_id IS NOT NULL AND a_o.file_path IS NOT NULL THEN
                        CASE
                            WHEN v_image_url IS NULL OR v_image_url = '' THEN a_o.file_path
                            WHEN v_image_url LIKE '%/' THEN v_image_url || a_o.file_path
                            ELSE v_image_url || '/' || a_o.file_path
                        END
                    ELSE NULL
                END AS logo_url,
                CASE
                    WHEN mu_o.reporting_watermark_logo_id IS NOT NULL AND a_watermark.file_path IS NOT NULL THEN
                        CASE
                            WHEN v_image_url IS NULL OR v_image_url = '' THEN a_watermark.file_path
                            WHEN v_image_url LIKE '%/' THEN v_image_url || a_watermark.file_path
                            ELSE v_image_url || '/' || a_watermark.file_path
                        END
                    ELSE NULL
                END AS watermark_logo_url,
                COALESCE(mu_o.reporting_theme_color, '#063bea') AS theme_color,
                COALESCE(NULLIF(TRIM(mu_o.reporting_label_color), ''), '#0f172a') AS label_color,
                COALESCE(NULLIF(TRIM(mu_o.reporting_value_color), ''), '#212529') AS value_color,
                COALESCE(NULLIF(TRIM(mu_o.reporting_table_header_color), ''), '#ffffff') AS table_header_color,
                COALESCE(mu_o.reporting_street, mu_o.street, '') AS street,
                COALESCE(mu_o.reporting_city_id, mu_o.city_id) AS city_id,
                COALESCE(cm_o.name, '') AS city_name,
                COALESCE(mu_o.reporting_state_id, mu_o.state_id) AS state_id,
                COALESCE(sm_o.name, '') AS state_name,
                COALESCE(mu_o.reporting_country_id, mu_o.country_id) AS country_id,
                COALESCE(cn_o.name, '') AS country_name,
                COALESCE(mu_o.reporting_pincode, '') AS pincode
            FROM (
                SELECT s.mobile_user_id AS owner_id, 1 AS priority, s.id AS sort_id
                FROM public.subscriptions s
                WHERE s.industry_id = fs.id
                UNION ALL
                SELECT mu_sub.id AS owner_id, 2 AS priority, mu_sub.id AS sort_id
                FROM public.mobile_users mu_sub
                JOIN public.user_type ut ON ut.id = mu_sub.type_id AND LOWER(ut.name) = 'client'
                JOIN public.mobile_users_industry_rel rel ON rel.mobile_user_id = mu_sub.id AND rel.industry_id = fs.id
                WHERE mu_sub.is_fuel_customer IS TRUE OR mu_sub.is_dealer IS TRUE
                ORDER BY priority ASC, sort_id DESC
                LIMIT 1
            ) matched_owner
            JOIN public.mobile_users mu_o ON mu_o.id = matched_owner.owner_id
            LEFT JOIN public.attachments a_o ON a_o.id = mu_o.reporting_logo_id
            LEFT JOIN public.attachments a_watermark ON a_watermark.id = mu_o.reporting_watermark_logo_id
            LEFT JOIN public.city_master cm_o ON cm_o.id = COALESCE(mu_o.reporting_city_id, mu_o.city_id)
            LEFT JOIN public.state_master sm_o ON sm_o.id = COALESCE(mu_o.reporting_state_id, mu_o.state_id)
            LEFT JOIN public.country_master cn_o ON cn_o.id = COALESCE(mu_o.reporting_country_id, mu_o.country_id)
        ) owner_info ON TRUE
        WHERE fs.id = v_industry_id
    ) comp;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', result
    );
END;
$BODY$;


-- 8. Save Industry Reporting Procedure
DROP PROCEDURE IF EXISTS public.save_industry_reporting;
CREATE OR REPLACE PROCEDURE public.save_industry_reporting(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result;
    v_industry_id INT := COALESCE(
        (local_result ->> 'industry_id')::INT,
        (local_result ->> 'rec_id')::INT,
        (local_result ->> 'id')::INT
    );
    v_override_reporting BOOLEAN := (local_result ->> 'override_reporting')::BOOLEAN;
    v_company_name VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_company_name'), '');
    v_phone VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_phone'), '');
    v_email VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_email'), '');
    v_gst_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_gst_number'), '');
    v_vat_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_vat_number'), '');
    v_cin_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_cin_number'), '');
    v_logo_id INT := NULLIF((local_result ->> 'reporting_logo_id')::INT, 0);
    v_watermark_logo_id INT := NULLIF((local_result ->> 'reporting_watermark_logo_id')::INT, 0);
    v_theme_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_theme_color'), ''), '#063bea');
    v_label_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_label_color'), ''), '#0f172a');
    v_value_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_value_color'), ''), '#212529');
    v_table_header_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_table_header_color'), ''), '#ffffff');
    v_street VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_street'), '');
    v_city_id INT := NULLIF((local_result ->> 'reporting_city_id')::INT, 0);
    v_state_id INT := NULLIF((local_result ->> 'reporting_state_id')::INT, 0);
    v_country_id INT := NULLIF((local_result ->> 'reporting_country_id')::INT, 0);
    v_pincode VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_pincode'), '');
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    IF v_override_reporting IS TRUE THEN
        UPDATE industry
        SET
            override_reporting = TRUE,
            reporting_company_name = v_company_name,
            reporting_phone = v_phone,
            reporting_email = v_email,
            reporting_gst_number = v_gst_number,
            reporting_vat_number = v_vat_number,
            reporting_cin_number = v_cin_number,
            reporting_logo_id = CASE WHEN local_result ? 'reporting_logo_id' THEN v_logo_id ELSE reporting_logo_id END,
            reporting_watermark_logo_id = CASE WHEN local_result ? 'reporting_watermark_logo_id' THEN v_watermark_logo_id ELSE reporting_watermark_logo_id END,
            reporting_theme_color = v_theme_color,
            reporting_label_color = CASE WHEN local_result ? 'reporting_label_color' THEN v_label_color ELSE reporting_label_color END,
            reporting_value_color = CASE WHEN local_result ? 'reporting_value_color' THEN v_value_color ELSE reporting_value_color END,
            reporting_table_header_color = CASE WHEN local_result ? 'reporting_table_header_color' THEN v_table_header_color ELSE reporting_table_header_color END,
            reporting_street = v_street,
            reporting_city_id = v_city_id,
            reporting_state_id = v_state_id,
            reporting_country_id = v_country_id,
            reporting_pincode = v_pincode
        WHERE id = v_industry_id;
    ELSE
        UPDATE industry
        SET
            override_reporting = FALSE
        WHERE id = v_industry_id;

        UPDATE public.mobile_users
        SET
            reporting_company_name = v_company_name,
            reporting_phone = v_phone,
            reporting_email = v_email,
            reporting_gst_number = v_gst_number,
            reporting_vat_number = v_vat_number,
            reporting_cin_number = v_cin_number,
            reporting_logo_id = CASE WHEN local_result ? 'reporting_logo_id' THEN v_logo_id ELSE reporting_logo_id END,
            reporting_watermark_logo_id = CASE WHEN local_result ? 'reporting_watermark_logo_id' THEN v_watermark_logo_id ELSE reporting_watermark_logo_id END,
            reporting_theme_color = v_theme_color,
            reporting_label_color = CASE WHEN local_result ? 'reporting_label_color' THEN v_label_color ELSE reporting_label_color END,
            reporting_value_color = CASE WHEN local_result ? 'reporting_value_color' THEN v_value_color ELSE reporting_value_color END,
            reporting_table_header_color = CASE WHEN local_result ? 'reporting_table_header_color' THEN v_table_header_color ELSE reporting_table_header_color END,
            reporting_street = v_street,
            reporting_city_id = v_city_id,
            reporting_state_id = v_state_id,
            reporting_country_id = v_country_id,
            reporting_pincode = v_pincode
        WHERE id = (
            SELECT matched_owner.owner_id
            FROM (
                SELECT s.mobile_user_id AS owner_id, 1 AS priority, s.id AS sort_id
                FROM public.subscriptions s
                WHERE s.industry_id = v_industry_id
                UNION ALL
                SELECT mu_sub.id AS owner_id, 2 AS priority, mu_sub.id AS sort_id
                FROM public.mobile_users mu_sub
                JOIN public.user_type ut ON ut.id = mu_sub.type_id AND LOWER(ut.name) = 'client'
                JOIN public.mobile_users_industry_rel rel ON rel.mobile_user_id = mu_sub.id AND rel.industry_id = v_industry_id
                WHERE mu_sub.is_fuel_customer IS TRUE OR mu_sub.is_dealer IS TRUE
                ORDER BY priority ASC, sort_id DESC
                LIMIT 1
            ) matched_owner
        );
    END IF;

    result := json_build_object(
        'code', 0,
        'status', true,
        'message', 'Fuel station reporting information saved successfully.'
    );
END;
$BODY$;


-- 7. Get Client Industry Data (for client profile Station tab)
DROP PROCEDURE IF EXISTS public.get_client_industry_data(JSON);
DROP PROCEDURE IF EXISTS public.get_client_industry_data(JSONB);
CREATE OR REPLACE PROCEDURE public.get_client_industry_data(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_image_url VARCHAR := NULLIF(local_result ->> 'image_url', '')::VARCHAR;
    v_station_data JSONB;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'industry_id is required.');
        RETURN;
    END IF;

    SELECT jsonb_build_object(
        'id', fs.id,
        'name', fs.name,
        'fuel_company_id', fs.fuel_company_id,
        'fuel_company_name', fc.name,
        'debit_invoice_code', fs.debit_invoice_code,
        'daily_invoice_code', fs.daily_invoice_code,
        'browser_debit_invoice_code', fs.browser_debit_invoice_code,
        'browser_public_sales_invoice_code', fs.browser_public_sales_invoice_code,
        'day_start_time', COALESCE(fs.day_start_time::VARCHAR, '06:00:00'),
        'street', fs.street,
        'city_id', fs.city_id,
        'city_name', cm.name,
        'state_id', fs.state_id,
        'state_name', sm.name,
        'profile_id', fs.profile_id,
        'image_url', CASE
            WHEN fs.profile_id IS NOT NULL AND att.file_path IS NOT NULL THEN
                CASE
                    WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                    WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                    ELSE v_image_url || '/' || att.file_path
                END
            ELSE NULL
        END
    )
    INTO v_station_data
    FROM public.industry fs
    LEFT JOIN public.fuel_company fc ON fc.id = fs.fuel_company_id
    LEFT JOIN public.city_master cm ON cm.id = fs.city_id
    LEFT JOIN public.state_master sm ON sm.id = fs.state_id
    LEFT JOIN public.attachments att ON att.id = fs.profile_id
    WHERE fs.id = v_industry_id
    LIMIT 1;

    IF v_station_data IS NULL THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_station_data
    )::JSON;
END;
$BODY$;


-- 8. Save Client Industry Data (updates editable station fields; fuel_company_id is never modified)
DROP PROCEDURE IF EXISTS public.save_client_industry_data(JSON);
DROP PROCEDURE IF EXISTS public.save_client_industry_data(JSONB);
CREATE OR REPLACE PROCEDURE public.save_client_industry_data(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_debit_invoice_code VARCHAR := (local_result ->> 'debit_invoice_code')::VARCHAR;
    v_daily_invoice_code VARCHAR := (local_result ->> 'daily_invoice_code')::VARCHAR;
    v_browser_debit_invoice_code VARCHAR := (local_result ->> 'browser_debit_invoice_code')::VARCHAR;
    v_browser_public_sales_invoice_code VARCHAR := (local_result ->> 'browser_public_sales_invoice_code')::VARCHAR;
    v_day_start_time VARCHAR := NULLIF(TRIM(local_result ->> 'day_start_time'), '')::VARCHAR;
    v_street VARCHAR := (local_result ->> 'street')::VARCHAR;
    v_city_id INT := NULLIF(local_result ->> 'city_id', '')::INT;
    v_state_id INT := NULLIF(local_result ->> 'state_id', '')::INT;
    v_profile_id INT := NULLIF(local_result ->> 'profile_id', '')::INT;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'industry_id is required.');
        RETURN;
    END IF;

    IF local_result ? 'name' AND (v_name IS NULL OR TRIM(v_name) = '') THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Fuel station name cannot be empty.');
        RETURN;
    END IF;

    UPDATE public.industry
    SET
        name = CASE
            WHEN local_result ? 'name' THEN TRIM(v_name)
            ELSE name
        END,
        debit_invoice_code = CASE
            WHEN local_result ? 'debit_invoice_code' THEN NULLIF(TRIM(v_debit_invoice_code), '')
            ELSE debit_invoice_code
        END,
        daily_invoice_code = CASE
            WHEN local_result ? 'daily_invoice_code' THEN NULLIF(TRIM(v_daily_invoice_code), '')
            ELSE daily_invoice_code
        END,
        browser_debit_invoice_code = CASE
            WHEN local_result ? 'browser_debit_invoice_code' THEN NULLIF(TRIM(v_browser_debit_invoice_code), '')
            ELSE browser_debit_invoice_code
        END,
        browser_public_sales_invoice_code = CASE
            WHEN local_result ? 'browser_public_sales_invoice_code' THEN NULLIF(TRIM(v_browser_public_sales_invoice_code), '')
            ELSE browser_public_sales_invoice_code
        END,
        day_start_time = CASE
            WHEN local_result ? 'day_start_time' AND v_day_start_time IS NOT NULL THEN v_day_start_time::TIME
            ELSE day_start_time
        END,
        street = CASE
            WHEN local_result ? 'street' THEN NULLIF(TRIM(v_street), '')
            ELSE street
        END,
        city_id = CASE
            WHEN local_result ? 'city_id' THEN NULLIF(v_city_id, 0)
            ELSE city_id
        END,
        state_id = CASE
            WHEN local_result ? 'state_id' THEN NULLIF(v_state_id, 0)
            ELSE state_id
        END,
        profile_id = CASE
            WHEN local_result ? 'profile_id' THEN NULLIF(v_profile_id, 0)
            ELSE profile_id
        END
    WHERE id = v_industry_id;

    IF NOT FOUND THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    result := json_build_object(
        'code', 0,
        'status', true,
        'message', 'Fuel station details saved successfully.'
    );
END;
$BODY$;
