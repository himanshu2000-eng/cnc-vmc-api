-- Stored Procedures for System Settings

-- Get the independent admin-side reporting configuration.
DROP PROCEDURE IF EXISTS public.get_admin_reporting;
CREATE OR REPLACE PROCEDURE public.get_admin_reporting(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_image_url VARCHAR := (local_result ->> 'image_url')::VARCHAR;
    v_record JSONB;
BEGIN
    SELECT row_to_json(reporting)::JSONB
    INTO v_record
    FROM (
        SELECT
            s.reporting_company_name,
            s.reporting_phone,
            s.reporting_email,
            s.reporting_gst_number,
            s.reporting_vat_number,
            s.reporting_cin_number,
            s.reporting_logo_id,
            CASE
                WHEN a_logo.file_path IS NULL THEN NULL
                WHEN COALESCE(v_image_url, '') = '' THEN a_logo.file_path
                WHEN v_image_url LIKE '%/' THEN v_image_url || a_logo.file_path
                ELSE v_image_url || '/' || a_logo.file_path
            END AS reporting_logo_url,
            s.reporting_watermark_logo_id,
            CASE
                WHEN a_watermark.file_path IS NULL THEN NULL
                WHEN COALESCE(v_image_url, '') = '' THEN a_watermark.file_path
                WHEN v_image_url LIKE '%/' THEN v_image_url || a_watermark.file_path
                ELSE v_image_url || '/' || a_watermark.file_path
            END AS reporting_watermark_logo_url,
            COALESCE(s.reporting_theme_color, '#063bea') AS reporting_theme_color,
            s.reporting_street,
            s.reporting_city_id,
            city.name AS reporting_city_name,
            s.reporting_state_id,
            state.name AS reporting_state_name,
            s.reporting_country_id,
            country.name AS reporting_country_name,
            s.reporting_pincode,
            COALESCE(NULLIF(TRIM(s.reporting_label_color), ''), '#0f172a') AS reporting_label_color,
            COALESCE(NULLIF(TRIM(s.reporting_value_color), ''), '#212529') AS reporting_value_color,
            COALESCE(NULLIF(TRIM(s.reporting_table_header_color), ''), '#ffffff') AS reporting_table_header_color
        FROM settings s
        LEFT JOIN attachments a_logo ON a_logo.id = s.reporting_logo_id
        LEFT JOIN attachments a_watermark ON a_watermark.id = s.reporting_watermark_logo_id
        LEFT JOIN city_master city ON city.id = s.reporting_city_id
        LEFT JOIN state_master state ON state.id = s.reporting_state_id
        LEFT JOIN country_master country ON country.id = s.reporting_country_id
        ORDER BY s.id ASC
        LIMIT 1
    ) reporting;

    IF v_record IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Admin reporting settings not found.'
        );
    ELSE
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'data', v_record
        );
    END IF;
END;
$BODY$;

-- Save the independent admin-side reporting configuration.
DROP PROCEDURE IF EXISTS public.save_admin_reporting;
CREATE OR REPLACE PROCEDURE public.save_admin_reporting(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_settings_id INT;
    v_company_name VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_company_name'), '');
    v_phone VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_phone'), '');
    v_email VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_email'), '');
    v_gst_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_gst_number'), '');
    v_vat_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_vat_number'), '');
    v_cin_number VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_cin_number'), '');
    v_logo_id INT := NULLIF((local_result ->> 'reporting_logo_id')::INT, 0);
    v_watermark_logo_id INT := NULLIF((local_result ->> 'reporting_watermark_logo_id')::INT, 0);
    v_theme_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_theme_color'), ''), '#063bea');
    v_street VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_street'), '');
    v_city_id INT := NULLIF((local_result ->> 'reporting_city_id')::INT, 0);
    v_state_id INT := NULLIF((local_result ->> 'reporting_state_id')::INT, 0);
    v_country_id INT := NULLIF((local_result ->> 'reporting_country_id')::INT, 0);
    v_pincode VARCHAR := NULLIF(TRIM(local_result ->> 'reporting_pincode'), '');
    v_label_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_label_color'), ''), '#0f172a');
    v_value_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_value_color'), ''), '#212529');
    v_table_header_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_table_header_color'), ''), '#ffffff');
BEGIN
    SELECT id INTO v_settings_id FROM settings ORDER BY id ASC LIMIT 1;
    IF v_settings_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Settings record not found.');
        RETURN;
    END IF;

    UPDATE settings
    SET
        reporting_company_name = CASE WHEN local_result ? 'reporting_company_name' THEN v_company_name ELSE reporting_company_name END,
        reporting_phone = CASE WHEN local_result ? 'reporting_phone' THEN v_phone ELSE reporting_phone END,
        reporting_email = CASE WHEN local_result ? 'reporting_email' THEN v_email ELSE reporting_email END,
        reporting_gst_number = CASE WHEN local_result ? 'reporting_gst_number' THEN v_gst_number ELSE reporting_gst_number END,
        reporting_vat_number = CASE WHEN local_result ? 'reporting_vat_number' THEN v_vat_number ELSE reporting_vat_number END,
        reporting_cin_number = CASE WHEN local_result ? 'reporting_cin_number' THEN v_cin_number ELSE reporting_cin_number END,
        reporting_logo_id = CASE WHEN local_result ? 'reporting_logo_id' THEN v_logo_id ELSE reporting_logo_id END,
        reporting_watermark_logo_id = CASE WHEN local_result ? 'reporting_watermark_logo_id' THEN v_watermark_logo_id ELSE reporting_watermark_logo_id END,
        reporting_theme_color = CASE WHEN local_result ? 'reporting_theme_color' THEN v_theme_color ELSE reporting_theme_color END,
        reporting_street = CASE WHEN local_result ? 'reporting_street' THEN v_street ELSE reporting_street END,
        reporting_city_id = CASE WHEN local_result ? 'reporting_city_id' THEN v_city_id ELSE reporting_city_id END,
        reporting_state_id = CASE WHEN local_result ? 'reporting_state_id' THEN v_state_id ELSE reporting_state_id END,
        reporting_country_id = CASE WHEN local_result ? 'reporting_country_id' THEN v_country_id ELSE reporting_country_id END,
        reporting_pincode = CASE WHEN local_result ? 'reporting_pincode' THEN v_pincode ELSE reporting_pincode END,
        reporting_label_color = CASE WHEN local_result ? 'reporting_label_color' THEN v_label_color ELSE reporting_label_color END,
        reporting_value_color = CASE WHEN local_result ? 'reporting_value_color' THEN v_value_color ELSE reporting_value_color END,
        reporting_table_header_color = CASE WHEN local_result ? 'reporting_table_header_color' THEN v_table_header_color ELSE reporting_table_header_color END
    WHERE id = v_settings_id;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Admin reporting settings saved successfully.');
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid reporting attachment or address ID.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Failed to save admin reporting settings.');
END;
$BODY$;

-- 1. Get General Settings
DROP PROCEDURE IF EXISTS public.get_general_settings;
CREATE OR REPLACE PROCEDURE public.get_general_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_record JSONB;
BEGIN

    SELECT row_to_json(s)::JSONB
    INTO v_record
    FROM (
        SELECT
            name,
            logo_url,
            email,
            tagline
        FROM settings
        LIMIT 1
    ) s;

    IF v_record IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Failed to retrieve general settings.'
        );
    ELSE
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'data', v_record
        );
    END IF;
END;
$BODY$;


-- 2. Get Mail Server Settings
DROP PROCEDURE IF EXISTS public.get_mail_server_settings;
CREATE OR REPLACE PROCEDURE public.get_mail_server_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_mail_servers JSONB;
    v_record JSONB;
BEGIN
    -- Fetch available mail servers
    SELECT COALESCE(json_agg(m)::JSONB, '[]'::JSONB)
    INTO v_mail_servers
    FROM (
        SELECT id, name
        FROM outgoing_mail_server
        ORDER BY id ASC
    ) m;

    -- Fetch settings mail server configuration record
    SELECT row_to_json(s)::JSONB
    INTO v_record
    FROM (
        SELECT
            username,
            COALESCE(password, '') <> '' AS has_password,
            server,
            default_sender,
            port,
            use_tls,
            use_ssl
        FROM settings
        LIMIT 1
    ) s;

    IF v_record IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Failed to retrieve mail server settings.'
        );
    ELSE
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'data', jsonb_build_object(
                'mail_servers', v_mail_servers,
                'record', v_record
            )
        );
    END IF;
END;
$BODY$;


-- 3. Update Settings Form
DROP PROCEDURE IF EXISTS public.update_settings_form;
CREATE OR REPLACE PROCEDURE public.update_settings_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT;
    v_target_id INT;

    -- General fields
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_logo_url VARCHAR := (local_result ->> 'logo_url')::VARCHAR;
    v_email VARCHAR := (local_result ->> 'email')::VARCHAR;
    v_tagline VARCHAR := (local_result ->> 'tagline')::VARCHAR;

    -- Mail server fields
    v_username VARCHAR := (local_result ->> 'username')::VARCHAR;
    v_password VARCHAR := (local_result ->> 'password')::VARCHAR;
    v_server VARCHAR := (local_result ->> 'server')::VARCHAR;
    v_default_sender VARCHAR := (local_result ->> 'default_sender')::VARCHAR;
    v_port INT := (local_result ->> 'port')::INT;
    v_use_tls BOOLEAN := (local_result ->> 'use_tls')::BOOLEAN;
    v_use_ssl BOOLEAN := (local_result ->> 'use_ssl')::BOOLEAN;
BEGIN

    SELECT id INTO v_id FROM settings ORDER BY id ASC LIMIT 1;

    UPDATE settings
    SET
        name = COALESCE(v_name, name),
        logo_url = COALESCE(v_logo_url, logo_url),
        email = COALESCE(v_email, email),
        tagline = COALESCE(v_tagline, tagline),
        username = COALESCE(v_username, username),
        password = COALESCE(NULLIF(v_password, ''), password),
        server = COALESCE(v_server, server),
        default_sender = COALESCE(v_default_sender, default_sender),
        port = COALESCE(v_port, port),
        use_tls = COALESCE(v_use_tls, use_tls),
        use_ssl = COALESCE(v_use_ssl, use_ssl)
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Data has been updated successfully!'
    );
END;
$BODY$;


-- 4. Get Account Settings (Admin)
DROP PROCEDURE IF EXISTS public.get_account_settings;
CREATE OR REPLACE PROCEDURE public.get_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_rec RECORD;
BEGIN
    SELECT
        s.id,
        s.default_sales_account_id,
        aa_sales.name AS default_sales_account_name,
        aa_sales.code AS default_sales_account_code,
        s.default_purchase_account_id,
        aa_purch.name AS default_purchase_account_name,
        aa_purch.code AS default_purchase_account_code,
        s.default_account_receivable_id,
        aa_rec.name AS default_account_receivable_name,
        aa_rec.code AS default_account_receivable_code,
        s.default_account_payable_id,
        aa_pay.name AS default_account_payable_name,
        aa_pay.code AS default_account_payable_code,
        s.default_account_tax_received_id,
        aa_tax_rec.name AS default_account_tax_received_name,
        aa_tax_rec.code AS default_account_tax_received_code,
        s.default_account_tax_paid_id,
        aa_tax_paid.name AS default_account_tax_paid_name,
        aa_tax_paid.code AS default_account_tax_paid_code,
        s.default_payment_account_id,
        aa_paym.name AS default_payment_account_name,
        aa_paym.code AS default_payment_account_code,
        s.default_inventory_account_id,
        aa_inv.name AS default_inventory_account_name,
        aa_inv.code AS default_inventory_account_code,
        s.default_cogs_account_id,
        aa_cogs.name AS default_cogs_account_name,
        aa_cogs.code AS default_cogs_account_code
    INTO v_rec
    FROM settings s
    LEFT JOIN account_account aa_sales ON aa_sales.id = s.default_sales_account_id
    LEFT JOIN account_account aa_purch ON aa_purch.id = s.default_purchase_account_id
    LEFT JOIN account_account aa_rec ON aa_rec.id = s.default_account_receivable_id
    LEFT JOIN account_account aa_pay ON aa_pay.id = s.default_account_payable_id
    LEFT JOIN account_account aa_tax_rec ON aa_tax_rec.id = s.default_account_tax_received_id
    LEFT JOIN account_account aa_tax_paid ON aa_tax_paid.id = s.default_account_tax_paid_id
    LEFT JOIN account_account aa_paym ON aa_paym.id = s.default_payment_account_id
    LEFT JOIN account_account aa_inv ON aa_inv.id = s.default_inventory_account_id
    LEFT JOIN account_account aa_cogs ON aa_cogs.id = s.default_cogs_account_id
    ORDER BY s.id ASC
    LIMIT 1;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'default_sales_account_id', v_rec.default_sales_account_id,
            'default_sales_account_name', v_rec.default_sales_account_name,
            'default_sales_account_code', v_rec.default_sales_account_code,
            'default_purchase_account_id', v_rec.default_purchase_account_id,
            'default_purchase_account_name', v_rec.default_purchase_account_name,
            'default_purchase_account_code', v_rec.default_purchase_account_code,
            'default_account_receivable_id', v_rec.default_account_receivable_id,
            'default_account_receivable_name', v_rec.default_account_receivable_name,
            'default_account_receivable_code', v_rec.default_account_receivable_code,
            'default_account_payable_id', v_rec.default_account_payable_id,
            'default_account_payable_name', v_rec.default_account_payable_name,
            'default_account_payable_code', v_rec.default_account_payable_code,
            'default_account_tax_received_id', v_rec.default_account_tax_received_id,
            'default_account_tax_received_name', v_rec.default_account_tax_received_name,
            'default_account_tax_received_code', v_rec.default_account_tax_received_code,
            'default_account_tax_paid_id', v_rec.default_account_tax_paid_id,
            'default_account_tax_paid_name', v_rec.default_account_tax_paid_name,
            'default_account_tax_paid_code', v_rec.default_account_tax_paid_code,
            'default_payment_account_id', v_rec.default_payment_account_id,
            'default_payment_account_name', v_rec.default_payment_account_name,
            'default_payment_account_code', v_rec.default_payment_account_code,
            'default_inventory_account_id', v_rec.default_inventory_account_id,
            'default_inventory_account_name', v_rec.default_inventory_account_name,
            'default_inventory_account_code', v_rec.default_inventory_account_code,
            'default_cogs_account_id', v_rec.default_cogs_account_id,
            'default_cogs_account_name', v_rec.default_cogs_account_name,
            'default_cogs_account_code', v_rec.default_cogs_account_code
        )
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 5. Edit Account Settings (Admin)
DROP PROCEDURE IF EXISTS public.edit_account_settings;
CREATE OR REPLACE PROCEDURE public.edit_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT;
    v_default_sales_account_id INT := (local_result->>'default_sales_account_id')::INT;
    v_default_purchase_account_id INT := (local_result->>'default_purchase_account_id')::INT;
    v_default_account_receivable_id INT := (local_result->>'default_account_receivable_id')::INT;
    v_default_account_payable_id INT := (local_result->>'default_account_payable_id')::INT;
    v_default_account_tax_received_id INT := (local_result->>'default_account_tax_received_id')::INT;
    v_default_account_tax_paid_id INT := (local_result->>'default_account_tax_paid_id')::INT;
    v_default_payment_account_id INT := (local_result->>'default_payment_account_id')::INT;
    v_default_inventory_account_id INT := (local_result->>'default_inventory_account_id')::INT;
    v_default_cogs_account_id INT := (local_result->>'default_cogs_account_id')::INT;
BEGIN
    SELECT id INTO v_id FROM settings ORDER BY id ASC LIMIT 1;
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Settings record not found.');
        RETURN;
    END IF;

    IF local_result ? 'default_sales_account_id' AND v_default_sales_account_id IS NOT NULL AND v_default_sales_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_sales_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_sales_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_purchase_account_id' AND v_default_purchase_account_id IS NOT NULL AND v_default_purchase_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_purchase_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_purchase_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_receivable_id' AND v_default_account_receivable_id IS NOT NULL AND v_default_account_receivable_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_receivable_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_receivable_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_payable_id' AND v_default_account_payable_id IS NOT NULL AND v_default_account_payable_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_payable_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_payable_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_tax_received_id' AND v_default_account_tax_received_id IS NOT NULL AND v_default_account_tax_received_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_tax_received_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_tax_received_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_tax_paid_id' AND v_default_account_tax_paid_id IS NOT NULL AND v_default_account_tax_paid_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_tax_paid_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_tax_paid_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_payment_account_id' AND v_default_payment_account_id IS NOT NULL AND v_default_payment_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_payment_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_payment_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_inventory_account_id' AND v_default_inventory_account_id IS NOT NULL AND v_default_inventory_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_inventory_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_inventory_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_cogs_account_id' AND v_default_cogs_account_id IS NOT NULL AND v_default_cogs_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_cogs_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_cogs_account_id.');
            RETURN;
        END IF;
    END IF;

    UPDATE settings
    SET
        default_sales_account_id = CASE WHEN local_result ? 'default_sales_account_id' THEN (CASE WHEN v_default_sales_account_id <= 0 THEN NULL ELSE v_default_sales_account_id END) ELSE default_sales_account_id END,
        default_purchase_account_id = CASE WHEN local_result ? 'default_purchase_account_id' THEN (CASE WHEN v_default_purchase_account_id <= 0 THEN NULL ELSE v_default_purchase_account_id END) ELSE default_purchase_account_id END,
        default_account_receivable_id = CASE WHEN local_result ? 'default_account_receivable_id' THEN (CASE WHEN v_default_account_receivable_id <= 0 THEN NULL ELSE v_default_account_receivable_id END) ELSE default_account_receivable_id END,
        default_account_payable_id = CASE WHEN local_result ? 'default_account_payable_id' THEN (CASE WHEN v_default_account_payable_id <= 0 THEN NULL ELSE v_default_account_payable_id END) ELSE default_account_payable_id END,
        default_account_tax_received_id = CASE WHEN local_result ? 'default_account_tax_received_id' THEN (CASE WHEN v_default_account_tax_received_id <= 0 THEN NULL ELSE v_default_account_tax_received_id END) ELSE default_account_tax_received_id END,
        default_account_tax_paid_id = CASE WHEN local_result ? 'default_account_tax_paid_id' THEN (CASE WHEN v_default_account_tax_paid_id <= 0 THEN NULL ELSE v_default_account_tax_paid_id END) ELSE default_account_tax_paid_id END,
        default_payment_account_id = CASE WHEN local_result ? 'default_payment_account_id' THEN (CASE WHEN v_default_payment_account_id <= 0 THEN NULL ELSE v_default_payment_account_id END) ELSE default_payment_account_id END,
        default_inventory_account_id = CASE WHEN local_result ? 'default_inventory_account_id' THEN (CASE WHEN v_default_inventory_account_id <= 0 THEN NULL ELSE v_default_inventory_account_id END) ELSE default_inventory_account_id END,
        default_cogs_account_id = CASE WHEN local_result ? 'default_cogs_account_id' THEN (CASE WHEN v_default_cogs_account_id <= 0 THEN NULL ELSE v_default_cogs_account_id END) ELSE default_cogs_account_id END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account settings updated successfully.'
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account ID reference.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;
