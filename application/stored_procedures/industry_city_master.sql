-- Table DDL
CREATE TABLE IF NOT EXISTS public.industry_city_master (
    id SERIAL PRIMARY KEY,
    name VARCHAR(255),
    state_id INT REFERENCES public.industry_state_master(id) ON DELETE SET NULL
);

-- 1. Create Industry City Master Procedure
DROP PROCEDURE IF EXISTS public.create_industry_city_master;
CREATE OR REPLACE PROCEDURE public.create_industry_city_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cname VARCHAR := (local_result ->> 'name')::VARCHAR;
    s_id INT := (local_result ->> 'state_id')::INT;
BEGIN
    INSERT INTO industry_city_master(name, state_id) 
    VALUES (TRIM(cname), s_id);

    result := json_build_object('success', true);
END;
$BODY$;


-- 2. Update Industry City Master Procedure
DROP PROCEDURE IF EXISTS public.update_industry_city_master;
CREATE OR REPLACE PROCEDURE public.update_industry_city_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cname VARCHAR := (local_result ->> 'name')::VARCHAR;
    s_id INT := (local_result ->> 'state_id')::INT;
    res_id INT := COALESCE((local_result ->> 'res_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    UPDATE industry_city_master
    SET
        name = CASE
            WHEN cname = '' THEN NULL
            WHEN cname IS NOT NULL THEN TRIM(cname)
            ELSE name
        END,
        state_id = CASE
            WHEN s_id = 0 THEN NULL
            WHEN s_id IS NOT NULL THEN s_id
            ELSE state_id
        END
    WHERE id = res_id;

    result := json_build_object('success', true);
END;
$BODY$;


-- 3. Get Industry City Master List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_city_master_list;
CREATE OR REPLACE PROCEDURE public.get_industry_city_master_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    search_column TEXT := local_result ->> 'column';
    filter_state_id INT := (local_result ->> 'state_id')::INT;
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(fcm.id)
    INTO total_records
    FROM industry_city_master fcm
    LEFT JOIN industry_state_master fsm ON fsm.id = fcm.state_id
    WHERE (filter_state_id IS NULL OR filter_state_id <= 0 OR fcm.state_id = filter_state_id)
      AND (
          search_word IS NULL OR
          CASE search_column
              WHEN 'name' THEN fcm.name ILIKE '%' || search_word || '%'
              WHEN 'state' THEN fsm.name ILIKE '%' || search_word || '%'
              ELSE fcm.name ILIKE '%' || search_word || '%' OR fsm.name ILIKE '%' || search_word || '%'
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
            'state_id_name', t.state_id_name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            fcm.id,
            fcm.name,
            fcm.state_id,
            fsm.name AS state_id_name
        FROM industry_city_master fcm
        LEFT JOIN industry_state_master fsm ON fsm.id = fcm.state_id
        WHERE (filter_state_id IS NULL OR filter_state_id <= 0 OR fcm.state_id = filter_state_id)
          AND (
              search_word IS NULL OR
              CASE search_column
                  WHEN 'name' THEN fcm.name ILIKE '%' || search_word || '%'
                  WHEN 'state' THEN fsm.name ILIKE '%' || search_word || '%'
                  ELSE fcm.name ILIKE '%' || search_word || '%' OR fsm.name ILIKE '%' || search_word || '%'
              END
          )
        ORDER BY fcm.name ASC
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


-- 4. Delete Industry City Master Procedure
DROP PROCEDURE IF EXISTS public.delete_industry_city_master;
CREATE OR REPLACE PROCEDURE public.delete_industry_city_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'city_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    BEGIN
        DELETE FROM industry_city_master WHERE id = rec_id;
        result := json_build_object('success', true);
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := json_build_object('success', false);
    END;
END;
$BODY$;


-- 5. Get City Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_city_dropdown;
CREATE OR REPLACE PROCEDURE public.get_city_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_state_id INT := (local_result ->> 'state_id')::INT;
    cities_data JSON;
BEGIN
    SELECT COALESCE(json_agg(t), '[]'::json) INTO cities_data
    FROM (
        SELECT id, name, state_id
        FROM industry_city_master
        WHERE state_id = v_state_id
        ORDER BY name ASC
    ) t;

    result := json_build_object(
        'code', 0,
        'status', true,
        'data', cities_data
    );
END;
$BODY$;

