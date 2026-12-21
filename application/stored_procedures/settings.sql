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
            COALESCE(s.reporting_theme_color, '#094E90') AS reporting_theme_color,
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
        LEFT JOIN industry_city_master city ON city.id = s.reporting_city_id
        LEFT JOIN industry_state_master state ON state.id = s.reporting_state_id
        LEFT JOIN industry_country_master country ON country.id = s.reporting_country_id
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
    v_theme_color VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'reporting_theme_color'), ''), '#094E90');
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
        reporting_company_name = CASE WHEN local_result::jsonb ? 'reporting_company_name' THEN v_company_name ELSE reporting_company_name END,
        reporting_phone = CASE WHEN local_result::jsonb ? 'reporting_phone' THEN v_phone ELSE reporting_phone END,
        reporting_email = CASE WHEN local_result::jsonb ? 'reporting_email' THEN v_email ELSE reporting_email END,
        reporting_gst_number = CASE WHEN local_result::jsonb ? 'reporting_gst_number' THEN v_gst_number ELSE reporting_gst_number END,
        reporting_vat_number = CASE WHEN local_result::jsonb ? 'reporting_vat_number' THEN v_vat_number ELSE reporting_vat_number END,
        reporting_cin_number = CASE WHEN local_result::jsonb ? 'reporting_cin_number' THEN v_cin_number ELSE reporting_cin_number END,
        reporting_logo_id = CASE WHEN local_result::jsonb ? 'reporting_logo_id' THEN v_logo_id ELSE reporting_logo_id END,
        reporting_watermark_logo_id = CASE WHEN local_result::jsonb ? 'reporting_watermark_logo_id' THEN v_watermark_logo_id ELSE reporting_watermark_logo_id END,
        reporting_theme_color = CASE WHEN local_result::jsonb ? 'reporting_theme_color' THEN v_theme_color ELSE reporting_theme_color END,
        reporting_street = CASE WHEN local_result::jsonb ? 'reporting_street' THEN v_street ELSE reporting_street END,
        reporting_city_id = CASE WHEN local_result::jsonb ? 'reporting_city_id' THEN v_city_id ELSE reporting_city_id END,
        reporting_state_id = CASE WHEN local_result::jsonb ? 'reporting_state_id' THEN v_state_id ELSE reporting_state_id END,
        reporting_country_id = CASE WHEN local_result::jsonb ? 'reporting_country_id' THEN v_country_id ELSE reporting_country_id END,
        reporting_pincode = CASE WHEN local_result::jsonb ? 'reporting_pincode' THEN v_pincode ELSE reporting_pincode END,
        reporting_label_color = CASE WHEN local_result::jsonb ? 'reporting_label_color' THEN v_label_color ELSE reporting_label_color END,
        reporting_value_color = CASE WHEN local_result::jsonb ? 'reporting_value_color' THEN v_value_color ELSE reporting_value_color END,
        reporting_table_header_color = CASE WHEN local_result::jsonb ? 'reporting_table_header_color' THEN v_table_header_color ELSE reporting_table_header_color END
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
            password,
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
        password = COALESCE(v_password, password),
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
