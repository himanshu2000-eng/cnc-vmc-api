-- Procedure: public.create_mobile_users_industry_rel
DROP PROCEDURE IF EXISTS public.create_mobile_users_industry_rel;
CREATE OR REPLACE PROCEDURE public.create_mobile_users_industry_rel(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_mobile_user_id INT := (local_result ->> 'mobile_user_id')::INT;
    v_user_role_id INT := (local_result ->> 'user_role_id')::INT;
    v_new_id INT;
BEGIN
    -- Validation checks
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'industry_id is required.'
        );
        RETURN;
    END IF;

    IF v_mobile_user_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'mobile_user_id is required.'
        );
        RETURN;
    END IF;

    -- Verify industry exists
    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Fuel station record does not exist.'
        );
        RETURN;
    END IF;

    -- Verify mobile_user exists
    IF NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_mobile_user_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Mobile user record does not exist.'
        );
        RETURN;
    END IF;

    -- Insert record
    INSERT INTO mobile_users_industry_rel (
        industry_id,
        mobile_user_id,
        user_role_id
    ) VALUES (
        v_industry_id,
        v_mobile_user_id,
        v_user_role_id
    ) RETURNING id INTO v_new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Mobile user fuel station relation created successfully.',
        'data', jsonb_build_object('id', v_new_id)
    );
END;
$BODY$;


-- Procedure: public.delete_mobile_users_industry_rel
DROP PROCEDURE IF EXISTS public.delete_mobile_users_industry_rel;
CREATE OR REPLACE PROCEDURE public.delete_mobile_users_industry_rel(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_rec_id INT := (local_result ->> 'rec_id')::INT;
    v_user_id INT;
    v_fs_id INT;
    v_next_fs_id INT;
BEGIN
    IF v_rec_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'rec_id is required.'
        );
        RETURN;
    END IF;

    SELECT mobile_user_id, industry_id
    INTO v_user_id, v_fs_id
    FROM mobile_users_industry_rel
    WHERE id = v_rec_id;

    IF v_user_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Record not found.'
        );
        RETURN;
    END IF;

    -- If user's active industry_id matches the relation being deleted
    IF EXISTS (SELECT 1 FROM mobile_users WHERE id = v_user_id AND industry_id = v_fs_id) THEN
        -- Find another fuel station for this user
        SELECT industry_id
        INTO v_next_fs_id
        FROM mobile_users_industry_rel
        WHERE mobile_user_id = v_user_id AND id != v_rec_id AND industry_id IS NOT NULL
        ORDER BY id ASC
        LIMIT 1;

        -- Update user's active industry_id to the next available station or NULL
        UPDATE mobile_users
        SET industry_id = v_next_fs_id
        WHERE id = v_user_id;
    END IF;

    DELETE FROM mobile_users_industry_rel WHERE id = v_rec_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Record has been deleted successfully!'
    );
END;
$BODY$;


-- Procedure: public.get_mobile_users_industry_rel_list
DROP PROCEDURE IF EXISTS public.get_mobile_users_industry_rel_list;
CREATE OR REPLACE PROCEDURE public.get_mobile_users_industry_rel_list(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE(
        (local_result ->> 'mobile_user_id')::INT,
        (local_result ->> 'user_id')::INT,
        (local_result ->> 'id')::INT
    );
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_limit INT := COALESCE((local_result ->> 'limit')::INT, 80);
    v_page INT := COALESCE((local_result ->> 'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    -- 1. Count total records matching filter
    SELECT COUNT(r.id)
    INTO v_total_records
    FROM mobile_users_industry_rel r
    JOIN mobile_users u ON u.id = r.mobile_user_id
    LEFT JOIN user_type ut ON ut.id = u.type_id
    WHERE (v_user_id IS NULL OR r.mobile_user_id = v_user_id)
      AND (v_industry_id IS NULL OR r.industry_id = v_industry_id)
      AND COALESCE(u.is_fuel_customer, FALSE) = FALSE
      AND COALESCE(u.is_fuel_vendor, FALSE) = FALSE
      AND LOWER(TRIM(COALESCE(ut.name, ''))) = 'client';

    -- 2. Calculate pages
    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    -- 3. Fetch paginated records with joined user, station, and role names
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            r.id,
            r.industry_id,
            fs.name AS industry_name,
            r.mobile_user_id,
            u.name AS mobile_user_name,
            r.user_role_id,
            ur.name AS user_role_name
        FROM mobile_users_industry_rel r
        LEFT JOIN industry fs ON fs.id = r.industry_id
        LEFT JOIN mobile_users u ON u.id = r.mobile_user_id
        LEFT JOIN user_type ut ON ut.id = u.type_id
        LEFT JOIN user_role ur ON ur.id = r.user_role_id
        WHERE (v_user_id IS NULL OR r.mobile_user_id = v_user_id)
            AND COALESCE(u.is_fuel_customer, FALSE) = FALSE
            AND COALESCE(u.is_fuel_vendor, FALSE) = FALSE
            AND (v_industry_id IS NULL OR r.industry_id = v_industry_id)
            AND LOWER(TRIM(COALESCE(ut.name, ''))) = 'client'
        ORDER BY r.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    -- 4. Return JSON result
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



-- Procedure: public.get_mobile_users_industry_rel_list
DROP PROCEDURE IF EXISTS public.get_admin_mobile_users_industry_rel_list;
CREATE OR REPLACE PROCEDURE public.get_admin_mobile_users_industry_rel_list(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE(
        (local_result ->> 'mobile_user_id')::INT,
        (local_result ->> 'user_id')::INT,
        (local_result ->> 'id')::INT
    );
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_limit INT := COALESCE((local_result ->> 'limit')::INT, 80);
    v_page INT := COALESCE((local_result ->> 'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    -- 1. Count total records matching filter
    SELECT COUNT(r.id)
    INTO v_total_records
    FROM mobile_users_industry_rel r
    JOIN mobile_users u ON u.id = r.mobile_user_id
    LEFT JOIN user_type ut ON ut.id = u.type_id
    WHERE (v_user_id IS NULL OR r.mobile_user_id = v_user_id)
      AND (v_industry_id IS NULL OR r.industry_id = v_industry_id)
      AND (v_user_id IS NOT NULL OR
           (NOT COALESCE(u.is_fuel_customer, FALSE) AND NOT COALESCE(u.is_fuel_vendor, FALSE)));

    -- 2. Calculate pages
    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    -- 3. Fetch paginated records with joined user, station, and role names
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            r.id,
            r.industry_id,
            fs.name AS industry_name,
            r.mobile_user_id,
            u.name AS mobile_user_name,
            r.user_role_id,
            ur.name AS user_role_name
        FROM mobile_users_industry_rel r
        LEFT JOIN industry fs ON fs.id = r.industry_id
        LEFT JOIN mobile_users u ON u.id = r.mobile_user_id
        LEFT JOIN user_type ut ON ut.id = u.type_id
        LEFT JOIN user_role ur ON ur.id = r.user_role_id
        WHERE (v_user_id IS NULL OR r.mobile_user_id = v_user_id)
            AND (v_user_id IS NOT NULL OR
           (NOT COALESCE(u.is_fuel_customer, FALSE) AND NOT COALESCE(u.is_fuel_vendor, FALSE)))
            AND (v_industry_id IS NULL OR r.industry_id = v_industry_id)
        ORDER BY r.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    -- 4. Return JSON result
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
