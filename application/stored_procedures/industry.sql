-- Industry Management Stored Procedures

CREATE OR REPLACE PROCEDURE public.create_industry(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_name TEXT := NULLIF(TRIM(local_result->>'name'), '');
    v_industry_type TEXT := COALESCE(NULLIF(LOWER(TRIM(local_result->>'industry_type')), ''), 'manufacturing');
    v_email TEXT := NULLIF(TRIM(local_result->>'email'), '');
    v_phone TEXT := NULLIF(TRIM(local_result->>'phone'), '');
    v_website TEXT := NULLIF(TRIM(local_result->>'website'), '');
    v_gst_number TEXT := NULLIF(TRIM(local_result->>'gst_number'), '');
    v_vat_number TEXT := NULLIF(TRIM(local_result->>'vat_number'), '');
    v_cin_number TEXT := NULLIF(TRIM(local_result->>'cin_number'), '');
    v_street TEXT := NULLIF(TRIM(local_result->>'street'), '');
    v_city_id INT := (local_result->>'city_id')::INT;
    v_state_id INT := (local_result->>'state_id')::INT;
    v_country_id INT := (local_result->>'country_id')::INT;
    v_pincode TEXT := NULLIF(TRIM(local_result->>'pincode'), '');
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_user_id INT := (local_result->>'user_id')::INT;
    v_override_reporting BOOLEAN := COALESCE((local_result->>'override_reporting')::BOOLEAN, FALSE);
    v_reporting_company_name TEXT := NULLIF(TRIM(local_result->>'reporting_company_name'), '');
    v_reporting_phone TEXT := NULLIF(TRIM(local_result->>'reporting_phone'), '');
    v_reporting_email TEXT := NULLIF(TRIM(local_result->>'reporting_email'), '');
    v_reporting_gst_number TEXT := NULLIF(TRIM(local_result->>'reporting_gst_number'), '');
    v_reporting_vat_number TEXT := NULLIF(TRIM(local_result->>'reporting_vat_number'), '');
    v_reporting_cin_number TEXT := NULLIF(TRIM(local_result->>'reporting_cin_number'), '');
    v_reporting_logo_id INT := (local_result->>'reporting_logo_id')::INT;
    v_reporting_watermark_logo_id INT := (local_result->>'reporting_watermark_logo_id')::INT;
    v_reporting_theme_color TEXT := COALESCE(NULLIF(TRIM(local_result->>'reporting_theme_color'), ''), '#094E90');
    v_reporting_street TEXT := NULLIF(TRIM(local_result->>'reporting_street'), '');
    v_reporting_city_id INT := (local_result->>'reporting_city_id')::INT;
    v_reporting_state_id INT := (local_result->>'reporting_state_id')::INT;
    v_reporting_country_id INT := (local_result->>'reporting_country_id')::INT;
    v_reporting_pincode TEXT := NULLIF(TRIM(local_result->>'reporting_pincode'), '');
    v_new_id INT;
    v_owner_role_id INT;
BEGIN
    IF v_name IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry name is required.');
        RETURN;
    END IF;

    IF v_industry_type NOT IN ('manufacturing', 'service', 'hybrid') THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Invalid industry_type. Must be manufacturing, service, or hybrid.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM industry WHERE LOWER(TRIM(name)) = LOWER(v_name)) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry with this name already exists.');
        RETURN;
    END IF;

    INSERT INTO industry (
        name, industry_type, email, phone, website, gst_number, vat_number, cin_number,
        street, city_id, state_id, country_id, pincode, profile_id, is_active,
        override_reporting, reporting_company_name, reporting_phone, reporting_email,
        reporting_gst_number, reporting_vat_number, reporting_cin_number,
        reporting_logo_id, reporting_watermark_logo_id, reporting_theme_color,
        reporting_street, reporting_city_id, reporting_state_id, reporting_country_id, reporting_pincode
    )
    VALUES (
        v_name, v_industry_type, v_email, v_phone, v_website, v_gst_number, v_vat_number, v_cin_number,
        v_street, v_city_id, v_state_id, v_country_id, v_pincode, v_profile_id, v_is_active,
        v_override_reporting, v_reporting_company_name, v_reporting_phone, v_reporting_email,
        v_reporting_gst_number, v_reporting_vat_number, v_reporting_cin_number,
        v_reporting_logo_id, v_reporting_watermark_logo_id, v_reporting_theme_color,
        v_reporting_street, v_reporting_city_id, v_reporting_state_id, v_reporting_country_id, v_reporting_pincode
    )
    RETURNING id INTO v_new_id;

    IF v_user_id IS NOT NULL THEN
        SELECT id INTO v_owner_role_id
        FROM user_role
        WHERE LOWER(TRIM(name)) = 'owner' AND industry_id IS NULL
        LIMIT 1;

        IF NOT EXISTS (
            SELECT 1 FROM mobile_users_industry_rel
            WHERE industry_id = v_new_id AND mobile_user_id = v_user_id
        ) THEN
            INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
            VALUES (v_new_id, v_user_id, v_owner_role_id);
        END IF;
    END IF;

    result := json_build_object(
        'code', 0,
        'status', TRUE,
        'id', v_new_id,
        'message', 'Industry created successfully.'
    );
END;
$$;


CREATE OR REPLACE PROCEDURE public.update_industry(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'res_id')::INT;
    v_name TEXT := NULLIF(TRIM(local_result->>'name'), '');
    v_industry_type TEXT := NULLIF(LOWER(TRIM(local_result->>'industry_type')), '');
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM industry WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry record not found.');
        RETURN;
    END IF;

    IF v_industry_type IS NOT NULL AND v_industry_type NOT IN ('manufacturing', 'service', 'hybrid') THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Invalid industry_type.');
        RETURN;
    END IF;

    IF v_name IS NOT NULL AND EXISTS (
        SELECT 1 FROM industry WHERE LOWER(TRIM(name)) = LOWER(v_name) AND id <> v_id
    ) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Another industry with this name already exists.');
        RETURN;
    END IF;

    UPDATE industry
    SET
        name = COALESCE(v_name, name),
        industry_type = COALESCE(v_industry_type, industry_type),
        email = CASE WHEN local_result::jsonb ? 'email' THEN NULLIF(TRIM(local_result->>'email'), '') ELSE email END,
        phone = CASE WHEN local_result::jsonb ? 'phone' THEN NULLIF(TRIM(local_result->>'phone'), '') ELSE phone END,
        website = CASE WHEN local_result::jsonb ? 'website' THEN NULLIF(TRIM(local_result->>'website'), '') ELSE website END,
        gst_number = CASE WHEN local_result::jsonb ? 'gst_number' THEN NULLIF(TRIM(local_result->>'gst_number'), '') ELSE gst_number END,
        vat_number = CASE WHEN local_result::jsonb ? 'vat_number' THEN NULLIF(TRIM(local_result->>'vat_number'), '') ELSE vat_number END,
        cin_number = CASE WHEN local_result::jsonb ? 'cin_number' THEN NULLIF(TRIM(local_result->>'cin_number'), '') ELSE cin_number END,
        street = CASE WHEN local_result::jsonb ? 'street' THEN NULLIF(TRIM(local_result->>'street'), '') ELSE street END,
        city_id = COALESCE((local_result->>'city_id')::INT, city_id),
        state_id = COALESCE((local_result->>'state_id')::INT, state_id),
        country_id = COALESCE((local_result->>'country_id')::INT, country_id),
        pincode = CASE WHEN local_result::jsonb ? 'pincode' THEN NULLIF(TRIM(local_result->>'pincode'), '') ELSE pincode END,
        profile_id = COALESCE((local_result->>'profile_id')::INT, profile_id),
        is_active = COALESCE((local_result->>'is_active')::BOOLEAN, is_active),
        override_reporting = COALESCE((local_result->>'override_reporting')::BOOLEAN, override_reporting),
        reporting_company_name = COALESCE(NULLIF(TRIM(local_result->>'reporting_company_name'), ''), reporting_company_name),
        reporting_phone = COALESCE(NULLIF(TRIM(local_result->>'reporting_phone'), ''), reporting_phone),
        reporting_email = COALESCE(NULLIF(TRIM(local_result->>'reporting_email'), ''), reporting_email),
        reporting_gst_number = COALESCE(NULLIF(TRIM(local_result->>'reporting_gst_number'), ''), reporting_gst_number),
        reporting_vat_number = COALESCE(NULLIF(TRIM(local_result->>'reporting_vat_number'), ''), reporting_vat_number),
        reporting_cin_number = COALESCE(NULLIF(TRIM(local_result->>'reporting_cin_number'), ''), reporting_cin_number),
        reporting_logo_id = COALESCE((local_result->>'reporting_logo_id')::INT, reporting_logo_id),
        reporting_watermark_logo_id = COALESCE((local_result->>'reporting_watermark_logo_id')::INT, reporting_watermark_logo_id),
        reporting_theme_color = COALESCE(NULLIF(TRIM(local_result->>'reporting_theme_color'), ''), reporting_theme_color),
        reporting_street = COALESCE(NULLIF(TRIM(local_result->>'reporting_street'), ''), reporting_street),
        reporting_city_id = COALESCE((local_result->>'reporting_city_id')::INT, reporting_city_id),
        reporting_state_id = COALESCE((local_result->>'reporting_state_id')::INT, reporting_state_id),
        reporting_country_id = COALESCE((local_result->>'reporting_country_id')::INT, reporting_country_id),
        reporting_pincode = COALESCE(NULLIF(TRIM(local_result->>'reporting_pincode'), ''), reporting_pincode)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Industry updated successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_industry_list(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_column TEXT := NULLIF(TRIM(local_result->>'column'), '');
    v_search TEXT := NULLIF(TRIM(local_result->>'search_word'), '');
    v_user_id INT := (local_result->>'user_id')::INT;
    v_industry_type TEXT := NULLIF(LOWER(TRIM(local_result->>'industry_type')), '');
    v_filestore_url TEXT := COALESCE(local_result->>'filestore_url', '');
    v_records JSON;
    v_total INT;
BEGIN
    SELECT COUNT(*), COALESCE(json_agg(row_data ORDER BY row_data->>'id' DESC), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', ind.id,
            'name', ind.name,
            'industry_type', ind.industry_type,
            'email', ind.email,
            'phone', ind.phone,
            'website', ind.website,
            'gst_number', ind.gst_number,
            'vat_number', ind.vat_number,
            'cin_number', ind.cin_number,
            'street', ind.street,
            'city_id', ind.city_id,
            'city_name', c.name,
            'state_id', ind.state_id,
            'state_name', s.name,
            'country_id', ind.country_id,
            'country_name', co.name,
            'pincode', ind.pincode,
            'is_active', COALESCE(ind.is_active, TRUE),
            'profile_id', ind.profile_id,
            'profile_url', CASE WHEN ind.profile_id IS NOT NULL AND v_filestore_url <> '' THEN v_filestore_url || '/' || ind.profile_id ELSE NULL END,
            'created_at', ind.created_at
        ) AS row_data
        FROM industry ind
        LEFT JOIN industry_city_master c ON c.id = ind.city_id
        LEFT JOIN industry_state_master s ON s.id = ind.state_id
        LEFT JOIN industry_country_master co ON co.id = ind.country_id
        WHERE (v_user_id IS NULL OR EXISTS (
                SELECT 1 FROM mobile_users_industry_rel rel
                WHERE rel.industry_id = ind.id AND rel.mobile_user_id = v_user_id
              ))
          AND (v_industry_type IS NULL OR LOWER(ind.industry_type) = v_industry_type)
          AND (
              v_search IS NULL OR (
                  (v_column = 'name' AND ind.name ILIKE '%' || v_search || '%') OR
                  (v_column = 'industry_type' AND ind.industry_type ILIKE '%' || v_search || '%') OR
                  (v_column = 'email' AND ind.email ILIKE '%' || v_search || '%') OR
                  (v_column = 'state' AND s.name ILIKE '%' || v_search || '%') OR
                  (v_column = 'city' AND c.name ILIKE '%' || v_search || '%') OR
                  (v_column IS NULL AND (ind.name ILIKE '%' || v_search || '%' OR COALESCE(ind.email, '') ILIKE '%' || v_search || '%'))
              )
          )
        ORDER BY ind.id DESC
    ) sub;

    result := json_build_object(
        'code', 0,
        'status', TRUE,
        'total_records', COALESCE(v_total, 0),
        'data', COALESCE(v_records, '[]'::json)
    );
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_industry_form(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'res_id')::INT;
    v_filestore_url TEXT := COALESCE(local_result->>'filestore_url', '');
    v_record JSON;
BEGIN
    SELECT json_build_object(
        'id', ind.id,
        'name', ind.name,
        'industry_type', ind.industry_type,
        'email', ind.email,
        'phone', ind.phone,
        'website', ind.website,
        'gst_number', ind.gst_number,
        'vat_number', ind.vat_number,
        'cin_number', ind.cin_number,
        'street', ind.street,
        'city_id', ind.city_id,
        'city_name', c.name,
        'state_id', ind.state_id,
        'state_name', s.name,
        'country_id', ind.country_id,
        'country_name', co.name,
        'pincode', ind.pincode,
        'is_active', COALESCE(ind.is_active, TRUE),
        'profile_id', ind.profile_id,
        'profile_url', CASE WHEN ind.profile_id IS NOT NULL AND v_filestore_url <> '' THEN v_filestore_url || '/' || ind.profile_id ELSE NULL END,
        'override_reporting', COALESCE(ind.override_reporting, FALSE),
        'reporting_company_name', ind.reporting_company_name,
        'reporting_phone', ind.reporting_phone,
        'reporting_email', ind.reporting_email,
        'reporting_gst_number', ind.reporting_gst_number,
        'reporting_vat_number', ind.reporting_vat_number,
        'reporting_cin_number', ind.reporting_cin_number,
        'reporting_logo_id', ind.reporting_logo_id,
        'reporting_watermark_logo_id', ind.reporting_watermark_logo_id,
        'reporting_theme_color', ind.reporting_theme_color,
        'reporting_street', ind.reporting_street,
        'reporting_city_id', ind.reporting_city_id,
        'reporting_state_id', ind.reporting_state_id,
        'reporting_country_id', ind.reporting_country_id,
        'reporting_pincode', ind.reporting_pincode
    )
    INTO v_record
    FROM industry ind
    LEFT JOIN industry_city_master c ON c.id = ind.city_id
    LEFT JOIN industry_state_master s ON s.id = ind.state_id
    LEFT JOIN industry_country_master co ON co.id = ind.country_id
    WHERE ind.id = v_id;

    IF v_record IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry record not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_record);
END;
$$;


CREATE OR REPLACE PROCEDURE public.delete_industry(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM industry WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry record not found.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM subscriptions WHERE industry_id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Cannot delete industry with existing subscriptions.');
        RETURN;
    END IF;

    DELETE FROM mobile_users_industry_rel WHERE industry_id = v_id;
    DELETE FROM industry WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'message', 'Industry deleted successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_industry_dropdown_list(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', id, 'name', name, 'industry_type', industry_type) ORDER BY name), '[]'::json)
    INTO v_records
    FROM industry
    WHERE v_search IS NULL OR name ILIKE '%' || v_search || '%';

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_industry_reporting(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_industry_id INT := (result->>'industry_id')::INT;
    v_record JSON;
BEGIN
    SELECT json_build_object(
        'industry_id', ind.id,
        'override_reporting', COALESCE(ind.override_reporting, FALSE),
        'reporting_company_name', ind.reporting_company_name,
        'reporting_phone', ind.reporting_phone,
        'reporting_email', ind.reporting_email,
        'reporting_gst_number', ind.reporting_gst_number,
        'reporting_vat_number', ind.reporting_vat_number,
        'reporting_cin_number', ind.reporting_cin_number,
        'reporting_logo_id', ind.reporting_logo_id,
        'reporting_watermark_logo_id', ind.reporting_watermark_logo_id,
        'reporting_theme_color', ind.reporting_theme_color,
        'reporting_street', ind.reporting_street,
        'reporting_city_id', ind.reporting_city_id,
        'reporting_state_id', ind.reporting_state_id,
        'reporting_country_id', ind.reporting_country_id,
        'reporting_pincode', ind.reporting_pincode
    )
    INTO v_record
    FROM industry ind
    WHERE ind.id = v_industry_id;

    IF v_record IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry record not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_record);
END;
$$;


CREATE OR REPLACE PROCEDURE public.save_industry_reporting(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
BEGIN
    IF v_industry_id IS NULL OR NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Industry record not found.');
        RETURN;
    END IF;

    UPDATE industry
    SET
        override_reporting = COALESCE((local_result->>'override_reporting')::BOOLEAN, override_reporting),
        reporting_company_name = COALESCE(NULLIF(TRIM(local_result->>'reporting_company_name'), ''), reporting_company_name),
        reporting_phone = COALESCE(NULLIF(TRIM(local_result->>'reporting_phone'), ''), reporting_phone),
        reporting_email = COALESCE(NULLIF(TRIM(local_result->>'reporting_email'), ''), reporting_email),
        reporting_gst_number = COALESCE(NULLIF(TRIM(local_result->>'reporting_gst_number'), ''), reporting_gst_number),
        reporting_vat_number = COALESCE(NULLIF(TRIM(local_result->>'reporting_vat_number'), ''), reporting_vat_number),
        reporting_cin_number = COALESCE(NULLIF(TRIM(local_result->>'reporting_cin_number'), ''), reporting_cin_number),
        reporting_logo_id = COALESCE((local_result->>'reporting_logo_id')::INT, reporting_logo_id),
        reporting_watermark_logo_id = COALESCE((local_result->>'reporting_watermark_logo_id')::INT, reporting_watermark_logo_id),
        reporting_theme_color = COALESCE(NULLIF(TRIM(local_result->>'reporting_theme_color'), ''), reporting_theme_color),
        reporting_street = COALESCE(NULLIF(TRIM(local_result->>'reporting_street'), ''), reporting_street),
        reporting_city_id = COALESCE((local_result->>'reporting_city_id')::INT, reporting_city_id),
        reporting_state_id = COALESCE((local_result->>'reporting_state_id')::INT, reporting_state_id),
        reporting_country_id = COALESCE((local_result->>'reporting_country_id')::INT, reporting_country_id),
        reporting_pincode = COALESCE(NULLIF(TRIM(local_result->>'reporting_pincode'), ''), reporting_pincode)
    WHERE id = v_industry_id;

    result := json_build_object('code', 0, 'status', TRUE, 'message', 'Industry reporting settings saved successfully.');
END;
$$;
