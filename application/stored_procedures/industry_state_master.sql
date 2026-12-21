-- 1. Create Industry State Master Procedure
DROP PROCEDURE IF EXISTS public.create_industry_state_master;
CREATE OR REPLACE PROCEDURE public.create_industry_state_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    sname VARCHAR := (local_result ->> 'name')::VARCHAR;
    c_id INT := (local_result ->> 'country_id')::INT;
BEGIN
    IF sname IS NULL OR TRIM(sname) = '' OR c_id is NULL THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    INSERT INTO industry_state_master(name, country_id) 
    VALUES (TRIM(sname), c_id);

    result := json_build_object('success', true);
END;
$BODY$;


-- 2. Update Industry State Master Procedure
DROP PROCEDURE IF EXISTS public.update_industry_state_master;
CREATE OR REPLACE PROCEDURE public.update_industry_state_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    sname VARCHAR := (local_result ->> 'name')::VARCHAR;
    c_id INT := (local_result ->> 'country_id')::INT;
    res_id INT := COALESCE((local_result ->> 'res_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    IF res_id IS NULL OR res_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    UPDATE industry_state_master
    SET
        name = CASE
            WHEN sname = '' THEN NULL
            WHEN sname IS NOT NULL THEN TRIM(sname)
            ELSE name
        END,
        country_id = CASE
            WHEN c_id = 0 THEN NULL
            WHEN c_id IS NOT NULL THEN c_id
            ELSE country_id
        END
    WHERE id = res_id;

    result := json_build_object('success', true);
END;
$BODY$;


-- 3. Get Industry State Master List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_state_master_list;
CREATE OR REPLACE PROCEDURE public.get_industry_state_master_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    search_column TEXT := local_result ->> 'column';
    filter_country_id INT := (local_result ->> 'country_id')::INT;
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(fsm.id)
    INTO total_records
    FROM industry_state_master fsm
    LEFT JOIN industry_country_master fcm ON fcm.id = fsm.country_id
    WHERE (filter_country_id IS NULL OR filter_country_id <= 0 OR fsm.country_id = filter_country_id)
      AND (
          search_word IS NULL OR
          CASE search_column
              WHEN 'name' THEN fsm.name ILIKE '%' || search_word || '%'
              WHEN 'country' THEN fcm.name ILIKE '%' || search_word || '%'
              ELSE fsm.name ILIKE '%' || search_word || '%' OR fcm.name ILIKE '%' || search_word || '%'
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
            'country_id_name', t.country_id_name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            fsm.id,
            fsm.name,
            fsm.country_id,
            fcm.name AS country_id_name
        FROM industry_state_master fsm
        LEFT JOIN industry_country_master fcm ON fcm.id = fsm.country_id
        WHERE (filter_country_id IS NULL OR filter_country_id <= 0 OR fsm.country_id = filter_country_id)
          AND (
              search_word IS NULL OR
              CASE search_column
                  WHEN 'name' THEN fsm.name ILIKE '%' || search_word || '%'
                  WHEN 'country' THEN fcm.name ILIKE '%' || search_word || '%'
                  ELSE fsm.name ILIKE '%' || search_word || '%' OR fcm.name ILIKE '%' || search_word || '%'
              END
          )
        ORDER BY fsm.name ASC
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


-- 4. Delete Industry State Master Procedure
DROP PROCEDURE IF EXISTS public.delete_industry_state_master;
CREATE OR REPLACE PROCEDURE public.delete_industry_state_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'state_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    IF rec_id IS NULL OR rec_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    BEGIN
        DELETE FROM industry_state_master WHERE id = rec_id;
        result := json_build_object('success', true);
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := json_build_object('success', false, 'message', 'Cannot delete state because it is referenced in another table.');
    END;
END;
$BODY$;


-- 5. Get State Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_state_dropdown;
CREATE OR REPLACE PROCEDURE public.get_state_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    states_data JSON;
BEGIN
    SELECT COALESCE(json_agg(t), '[]'::json) INTO states_data
    FROM (
        SELECT id, name
        FROM industry_state_master
        ORDER BY name ASC
    ) t;

    result := json_build_object(
        'code', 0,
        'status', true,
        'data', states_data
    );
END;
$BODY$;

