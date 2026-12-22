-- Stored procedures for industry_branch (Admin-only creation, Client manage & switch)

CREATE OR REPLACE PROCEDURE public.create_industry_branch(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_code VARCHAR := NULLIF(TRIM(local_result ->> 'code'), '');
    v_street VARCHAR := NULLIF(TRIM(local_result ->> 'street'), '');
    v_city_id INT := NULLIF((local_result ->> 'city_id')::INT, 0);
    v_state_id INT := NULLIF((local_result ->> 'state_id')::INT, 0);
    v_country_id INT := NULLIF((local_result ->> 'country_id')::INT, 0);
    v_pincode VARCHAR := NULLIF(TRIM(local_result ->> 'pincode'), '');
    v_phone VARCHAR := NULLIF(TRIM(local_result ->> 'phone'), '');
    v_email VARCHAR := NULLIF(TRIM(local_result ->> 'email'), '');
    v_is_default BOOLEAN := COALESCE((local_result ->> 'is_default')::BOOLEAN, FALSE);
    v_active BOOLEAN := COALESCE((local_result ->> 'active')::BOOLEAN, TRUE);
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_new_id INT;
BEGIN
    IF v_industry_id IS NULL THEN
        result := json_build_object('success', false, 'message', 'Industry is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := json_build_object('success', false, 'message', 'Industry not found.');
        RETURN;
    END IF;

    IF v_name IS NULL THEN
        result := json_build_object('success', false, 'message', 'Branch name is required.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM industry_branch
        WHERE industry_id = v_industry_id
          AND COALESCE(is_deleted, FALSE) = FALSE
          AND LOWER(TRIM(name)) = LOWER(v_name)
    ) THEN
        result := json_build_object('success', false, 'message', 'Branch with this name already exists in this industry.');
        RETURN;
    END IF;

    IF v_code IS NOT NULL AND EXISTS (
        SELECT 1 FROM industry_branch
        WHERE industry_id = v_industry_id
          AND COALESCE(is_deleted, FALSE) = FALSE
          AND LOWER(TRIM(code)) = LOWER(v_code)
    ) THEN
        result := json_build_object('success', false, 'message', 'Branch with this code already exists in this industry.');
        RETURN;
    END IF;

    -- If this is the first branch for the industry, force it to be default
    IF NOT EXISTS (
        SELECT 1 FROM industry_branch
        WHERE industry_id = v_industry_id AND COALESCE(is_deleted, FALSE) = FALSE
    ) THEN
        v_is_default := TRUE;
    END IF;

    IF v_is_default THEN
        UPDATE industry_branch
        SET is_default = FALSE
        WHERE industry_id = v_industry_id AND COALESCE(is_deleted, FALSE) = FALSE;
    END IF;

    INSERT INTO industry_branch (
        industry_id, name, code, street, city_id, state_id, country_id,
        pincode, phone, email, is_default, active, is_deleted,
        create_uid, create_date, write_uid, write_date
    ) VALUES (
        v_industry_id, v_name, v_code, v_street, v_city_id, v_state_id, v_country_id,
        v_pincode, v_phone, v_email, v_is_default, v_active, FALSE,
        v_user_id, NOW(), v_user_id, NOW()
    ) RETURNING id INTO v_new_id;

    result := json_build_object('success', true, 'id', v_new_id, 'message', 'Branch created successfully.');
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.get_industry_branch_list(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_search VARCHAR := NULLIF(TRIM(local_result ->> 'search'), '');
    v_branches JSONB;
BEGIN
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::jsonb)
    INTO v_branches
    FROM (
        SELECT
            b.id,
            b.industry_id,
            i.name AS industry_name,
            b.name,
            b.code,
            b.street,
            b.city_id,
            cm.name AS city_name,
            b.state_id,
            sm.name AS state_name,
            b.country_id,
            co.name AS country_name,
            b.pincode,
            b.phone,
            b.email,
            COALESCE(b.is_default, FALSE) AS is_default,
            COALESCE(b.active, TRUE) AS active,
            b.create_date
        FROM industry_branch b
        LEFT JOIN industry i ON i.id = b.industry_id
        LEFT JOIN city_master cm ON cm.id = b.city_id
        LEFT JOIN state_master sm ON sm.id = b.state_id
        LEFT JOIN country_master co ON co.id = b.country_id
        WHERE COALESCE(b.is_deleted, FALSE) = FALSE
          AND (v_industry_id IS NULL OR b.industry_id = v_industry_id)
          AND (
              v_search IS NULL
              OR LOWER(b.name) LIKE '%' || LOWER(v_search) || '%'
              OR LOWER(COALESCE(b.code, '')) LIKE '%' || LOWER(v_search) || '%'
              OR LOWER(COALESCE(b.phone, '')) LIKE '%' || LOWER(v_search) || '%'
          )
        ORDER BY COALESCE(b.is_default, FALSE) DESC, b.id ASC
    ) t;

    result := json_build_object('branches', v_branches);
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.get_industry_branch_form(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF((local_result ->> 'id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_branch JSONB;
BEGIN
    SELECT row_to_json(t)::JSONB
    INTO v_branch
    FROM (
        SELECT
            b.id,
            b.industry_id,
            i.name AS industry_name,
            b.name,
            b.code,
            b.street,
            b.city_id,
            b.state_id,
            b.country_id,
            b.pincode,
            b.phone,
            b.email,
            COALESCE(b.is_default, FALSE) AS is_default,
            COALESCE(b.active, TRUE) AS active
        FROM industry_branch b
        LEFT JOIN industry i ON i.id = b.industry_id
        WHERE b.id = v_id
          AND COALESCE(b.is_deleted, FALSE) = FALSE
          AND (v_industry_id IS NULL OR b.industry_id = v_industry_id)
        LIMIT 1
    ) t;

    IF v_branch IS NULL THEN
        result := json_build_object('success', false, 'message', 'Branch not found.');
        RETURN;
    END IF;

    result := json_build_object('success', true, 'branch', v_branch);
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.update_industry_branch(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF((local_result ->> 'id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_existing RECORD;
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_code VARCHAR := NULLIF(TRIM(local_result ->> 'code'), '');
    v_is_default BOOLEAN := (local_result ->> 'is_default')::BOOLEAN;
BEGIN
    SELECT * INTO v_existing
    FROM industry_branch
    WHERE id = v_id
      AND COALESCE(is_deleted, FALSE) = FALSE
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    LIMIT 1;

    IF NOT FOUND THEN
        result := json_build_object('success', false, 'message', 'Branch not found.');
        RETURN;
    END IF;

    IF v_name IS NOT NULL AND EXISTS (
        SELECT 1 FROM industry_branch
        WHERE industry_id = v_existing.industry_id
          AND id != v_id
          AND COALESCE(is_deleted, FALSE) = FALSE
          AND LOWER(TRIM(name)) = LOWER(v_name)
    ) THEN
        result := json_build_object('success', false, 'message', 'Another branch with this name already exists.');
        RETURN;
    END IF;

    IF v_code IS NOT NULL AND EXISTS (
        SELECT 1 FROM industry_branch
        WHERE industry_id = v_existing.industry_id
          AND id != v_id
          AND COALESCE(is_deleted, FALSE) = FALSE
          AND LOWER(TRIM(code)) = LOWER(v_code)
    ) THEN
        result := json_build_object('success', false, 'message', 'Another branch with this code already exists.');
        RETURN;
    END IF;

    IF COALESCE(v_is_default, FALSE) = TRUE THEN
        UPDATE industry_branch
        SET is_default = FALSE
        WHERE industry_id = v_existing.industry_id AND id != v_id;
    END IF;

    UPDATE industry_branch
    SET
        name = COALESCE(v_name, name),
        code = CASE WHEN local_result ? 'code' THEN v_code ELSE code END,
        street = CASE WHEN local_result ? 'street' THEN NULLIF(TRIM(local_result ->> 'street'), '') ELSE street END,
        city_id = CASE WHEN local_result ? 'city_id' THEN NULLIF((local_result ->> 'city_id')::INT, 0) ELSE city_id END,
        state_id = CASE WHEN local_result ? 'state_id' THEN NULLIF((local_result ->> 'state_id')::INT, 0) ELSE state_id END,
        country_id = CASE WHEN local_result ? 'country_id' THEN NULLIF((local_result ->> 'country_id')::INT, 0) ELSE country_id END,
        pincode = CASE WHEN local_result ? 'pincode' THEN NULLIF(TRIM(local_result ->> 'pincode'), '') ELSE pincode END,
        phone = CASE WHEN local_result ? 'phone' THEN NULLIF(TRIM(local_result ->> 'phone'), '') ELSE phone END,
        email = CASE WHEN local_result ? 'email' THEN NULLIF(TRIM(local_result ->> 'email'), '') ELSE email END,
        is_default = COALESCE(v_is_default, is_default),
        active = COALESCE((local_result ->> 'active')::BOOLEAN, active),
        write_uid = v_user_id,
        write_date = NOW()
    WHERE id = v_id;

    result := json_build_object('success', true, 'message', 'Branch updated successfully.');
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.delete_industry_branch(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF((local_result ->> 'id')::INT, 0);
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_existing RECORD;
    v_count INT;
BEGIN
    SELECT * INTO v_existing
    FROM industry_branch
    WHERE id = v_id AND COALESCE(is_deleted, FALSE) = FALSE
    LIMIT 1;

    IF NOT FOUND THEN
        result := json_build_object('success', false, 'message', 'Branch not found.');
        RETURN;
    END IF;

    IF COALESCE(v_existing.is_default, FALSE) THEN
        result := json_build_object('success', false, 'message', 'Default branch cannot be deleted.');
        RETURN;
    END IF;

    SELECT COUNT(*) INTO v_count
    FROM industry_branch
    WHERE industry_id = v_existing.industry_id AND COALESCE(is_deleted, FALSE) = FALSE;

    IF v_count <= 1 THEN
        result := json_build_object('success', false, 'message', 'Industry must have at least one active branch.');
        RETURN;
    END IF;

    UPDATE industry_branch
    SET is_deleted = TRUE, active = FALSE, write_uid = v_user_id, write_date = NOW()
    WHERE id = v_id;

    -- Reassign any users whose selected_branch_id pointed to deleted branch
    UPDATE mobile_users
    SET selected_branch_id = (
        SELECT id FROM industry_branch
        WHERE industry_id = v_existing.industry_id AND COALESCE(is_deleted, FALSE) = FALSE
        ORDER BY COALESCE(is_default, FALSE) DESC, id ASC
        LIMIT 1
    )
    WHERE selected_branch_id = v_id;

    result := json_build_object('success', true, 'message', 'Branch deleted successfully.');
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.get_access_branch_list(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_selected_branch_id INT;
    v_has_all_branch_access BOOLEAN := TRUE;
    v_branches JSONB;
    v_selected_branch JSONB;
BEGIN
    IF v_industry_id IS NULL THEN
        SELECT industry_id, selected_branch_id INTO v_industry_id, v_selected_branch_id
        FROM mobile_users WHERE id = v_user_id;
    ELSE
        SELECT selected_branch_id INTO v_selected_branch_id
        FROM mobile_users WHERE id = v_user_id;
    END IF;

    SELECT COALESCE(rel.has_all_branch_access, TRUE)
    INTO v_has_all_branch_access
    FROM mobile_users_industry_rel rel
    WHERE rel.mobile_user_id = v_user_id AND rel.industry_id = v_industry_id
    LIMIT 1;

    -- Check if user has explicit branch assignments
    IF COALESCE(v_has_all_branch_access, TRUE) = FALSE AND EXISTS (
        SELECT 1 FROM mobile_users_branch_rel
        WHERE mobile_user_id = v_user_id AND industry_id = v_industry_id
    ) THEN
        SELECT COALESCE(json_agg(t)::JSONB, '[]'::jsonb)
        INTO v_branches
        FROM (
            SELECT b.id, b.industry_id, b.name, b.code, COALESCE(b.is_default, FALSE) AS is_default
            FROM industry_branch b
            INNER JOIN mobile_users_branch_rel ubr
                ON ubr.branch_id = b.id AND ubr.mobile_user_id = v_user_id
            WHERE b.industry_id = v_industry_id
              AND COALESCE(b.is_deleted, FALSE) = FALSE
              AND COALESCE(b.active, TRUE) = TRUE
            ORDER BY COALESCE(b.is_default, FALSE) DESC, b.id ASC
        ) t;
    ELSE
        SELECT COALESCE(json_agg(t)::JSONB, '[]'::jsonb)
        INTO v_branches
        FROM (
            SELECT b.id, b.industry_id, b.name, b.code, COALESCE(b.is_default, FALSE) AS is_default
            FROM industry_branch b
            WHERE b.industry_id = v_industry_id
              AND COALESCE(b.is_deleted, FALSE) = FALSE
              AND COALESCE(b.active, TRUE) = TRUE
            ORDER BY COALESCE(b.is_default, FALSE) DESC, b.id ASC
        ) t;
    END IF;

    -- Validate selected_branch_id belongs to accessible branches
    IF v_selected_branch_id IS NULL OR NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_branches) elem
        WHERE (elem ->> 'id')::INT = v_selected_branch_id
    ) THEN
        SELECT (v_branches -> 0 ->> 'id')::INT INTO v_selected_branch_id;
        IF v_selected_branch_id IS NOT NULL THEN
            PERFORM set_config('app.audit_skip', 'true', true);
            UPDATE mobile_users SET selected_branch_id = v_selected_branch_id WHERE id = v_user_id;
            PERFORM set_config('app.audit_skip', 'false', true);
        END IF;
    END IF;

    SELECT elem INTO v_selected_branch
    FROM jsonb_array_elements(v_branches) elem
    WHERE (elem ->> 'id')::INT = v_selected_branch_id
    LIMIT 1;

    result := json_build_object(
        'branches', v_branches,
        'selected_branch_id', v_selected_branch_id,
        'selected_branch', v_selected_branch
    );
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.switch_branch(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    v_has_all_branch_access BOOLEAN := TRUE;
    v_branch JSONB;
BEGIN
    IF v_branch_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Branch is required.');
        RETURN;
    END IF;

    SELECT COALESCE(rel.has_all_branch_access, TRUE)
    INTO v_has_all_branch_access
    FROM mobile_users_industry_rel rel
    WHERE rel.mobile_user_id = v_user_id AND rel.industry_id = v_industry_id
    LIMIT 1;

    SELECT row_to_json(t)::JSONB INTO v_branch
    FROM (
        SELECT id, industry_id, name, code, COALESCE(is_default, FALSE) AS is_default
        FROM industry_branch
        WHERE id = v_branch_id
          AND industry_id = v_industry_id
          AND COALESCE(is_deleted, FALSE) = FALSE
          AND COALESCE(active, TRUE) = TRUE
        LIMIT 1
    ) t;

    IF v_branch IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied.');
        RETURN;
    END IF;

    IF COALESCE(v_has_all_branch_access, TRUE) = FALSE AND EXISTS (
        SELECT 1 FROM mobile_users_branch_rel
        WHERE mobile_user_id = v_user_id AND industry_id = v_industry_id
    ) AND NOT EXISTS (
        SELECT 1 FROM mobile_users_branch_rel
        WHERE mobile_user_id = v_user_id AND industry_id = v_industry_id AND branch_id = v_branch_id
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied for this branch.');
        RETURN;
    END IF;

    PERFORM set_config('app.audit_skip', 'true', true);
    UPDATE mobile_users SET selected_branch_id = v_branch_id WHERE id = v_user_id;
    PERFORM set_config('app.audit_skip', 'false', true);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Branch switched successfully.',
        'selected_branch', v_branch
    );
END;
$BODY$;
