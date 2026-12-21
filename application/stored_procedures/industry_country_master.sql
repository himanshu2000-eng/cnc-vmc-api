-- 1. Create Industry Country Master Procedure
DROP PROCEDURE IF EXISTS public.create_industry_country_master;
CREATE OR REPLACE PROCEDURE public.create_industry_country_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cname VARCHAR := (local_result ->> 'name')::VARCHAR;
BEGIN
    IF cname IS NULL OR TRIM(cname) = '' THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    INSERT INTO industry_country_master(name) 
    VALUES (TRIM(cname));

    result := json_build_object('success', true);
END;
$BODY$;


-- 2. Update Industry Country Master Procedure
DROP PROCEDURE IF EXISTS public.update_industry_country_master;
CREATE OR REPLACE PROCEDURE public.update_industry_country_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cname VARCHAR := (local_result ->> 'name')::VARCHAR;
    res_id INT := COALESCE((local_result ->> 'res_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    IF res_id IS NULL OR res_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    UPDATE industry_country_master
    SET
        name = CASE
            WHEN cname = '' THEN NULL
            WHEN cname IS NOT NULL THEN TRIM(cname)
            ELSE name
        END
    WHERE id = res_id;

    result := json_build_object('success', true);
END;
$BODY$;


-- 3. Get Industry Country Master List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_country_master_list;
CREATE OR REPLACE PROCEDURE public.get_industry_country_master_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    search_column TEXT := local_result ->> 'column';
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM industry_country_master
    WHERE (
        search_word IS NULL OR
        CASE search_column
            WHEN 'name' THEN name ILIKE '%' || search_word || '%'
            ELSE name ILIKE '%' || search_word || '%'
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
            'name', t.name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name
        FROM industry_country_master
        WHERE (
            search_word IS NULL OR
            CASE search_column
                WHEN 'name' THEN name ILIKE '%' || search_word || '%'
                ELSE name ILIKE '%' || search_word || '%'
            END
        )
        ORDER BY name ASC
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


-- 4. Delete Industry Country Master Procedure
DROP PROCEDURE IF EXISTS public.delete_industry_country_master;
CREATE OR REPLACE PROCEDURE public.delete_industry_country_master(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'country_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    IF rec_id IS NULL OR rec_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    BEGIN
        DELETE FROM industry_country_master WHERE id = rec_id;
        result := json_build_object('success', true);
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := json_build_object('success', false, 'message', 'Cannot delete country because it is referenced in another table.');
    END;
END;
$BODY$;


-- 5. Get Country Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_country_dropdown;
CREATE OR REPLACE PROCEDURE public.get_country_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name
        FROM industry_country_master
        ORDER BY name ASC
    ) t;

    result := jsonb_build_object(
        'data', records
    );
END;
$BODY$;

