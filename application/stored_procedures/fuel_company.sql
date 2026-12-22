-- 1. Create Fuel Company Procedure
DROP PROCEDURE IF EXISTS public.create_fuel_company;
CREATE OR REPLACE PROCEDURE public.create_fuel_company(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cname VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_profile_id INT := (local_result ->> 'profile_id')::INT;
BEGIN
    IF cname IS NULL OR TRIM(cname) = '' THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    INSERT INTO fuel_company(name, profile_id)
    VALUES (TRIM(cname), v_profile_id);

    result := json_build_object('success', true);
END;
$BODY$;


-- 2. Update Fuel Company Procedure
DROP PROCEDURE IF EXISTS public.update_fuel_company;
CREATE OR REPLACE PROCEDURE public.update_fuel_company(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    cname VARCHAR := (local_result ->> 'name')::VARCHAR;
    res_id INT := COALESCE((local_result ->> 'res_id')::INT, (local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT, (local_result ->> 'company_id')::INT);
    v_profile_id INT := (local_result ->> 'profile_id')::INT;
    v_has_profile_id BOOLEAN := (local_result ? 'profile_id');
BEGIN
    IF res_id IS NULL OR res_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    UPDATE fuel_company
    SET
        name = CASE
            WHEN cname = '' THEN NULL
            WHEN cname IS NOT NULL THEN TRIM(cname)
            ELSE name
        END,
        profile_id = CASE
            WHEN v_has_profile_id AND v_profile_id = 0 THEN NULL
            WHEN v_has_profile_id THEN v_profile_id
            ELSE profile_id
        END
    WHERE id = res_id;

    result := json_build_object('success', true);
END;
$BODY$;


-- 3. Get Fuel Company List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_fuel_company_list;
CREATE OR REPLACE PROCEDURE public.get_fuel_company_list(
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
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
BEGIN
    SELECT COUNT(b.id)
    INTO total_records
    FROM fuel_company b
    WHERE (
        search_word IS NULL OR
        CASE search_column
            WHEN 'name' THEN b.name ILIKE '%' || search_word || '%'
            ELSE b.name ILIKE '%' || search_word || '%'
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
            'image_url', t.image_url
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            b.id,
            b.name,
            CASE
                WHEN b.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END AS image_url
        FROM fuel_company b
        LEFT JOIN attachments a ON b.profile_id = a.id
        WHERE (
            search_word IS NULL OR
            CASE search_column
                WHEN 'name' THEN b.name ILIKE '%' || search_word || '%'
                ELSE b.name ILIKE '%' || search_word || '%'
            END
        )
        ORDER BY b.name ASC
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


-- 4. Get Fuel Company Form Procedure
DROP PROCEDURE IF EXISTS public.get_fuel_company_form;
CREATE OR REPLACE PROCEDURE public.get_fuel_company_form(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'company_id')::INT, (local_result ->> 'id')::INT);
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
BEGIN
    SELECT row_to_json(comp) INTO result
    FROM (
        SELECT
            b.id,
            b.name,
            CASE
                WHEN b.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END AS image_url
        FROM fuel_company b
        LEFT JOIN attachments a ON b.profile_id = a.id
        WHERE b.id = rec_id
    ) comp;
END;
$BODY$;


-- 5. Delete Fuel Company Procedure
DROP PROCEDURE IF EXISTS public.delete_fuel_company;
CREATE OR REPLACE PROCEDURE public.delete_fuel_company(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE((local_result ->> 'rec_id')::INT, (local_result ->> 'company_id')::INT, (local_result ->> 'id')::INT);
BEGIN
    IF rec_id IS NULL OR rec_id <= 0 THEN
        result := json_build_object('success', false);
        RETURN;
    END IF;

    BEGIN
        DELETE FROM fuel_company WHERE id = rec_id;
        result := json_build_object('success', true);
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := json_build_object('success', false);
    END;
END;
$BODY$;


-- 6. Get Machine Type Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_machine_type_dropdown;
CREATE OR REPLACE PROCEDURE public.get_machine_type_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    SELECT COALESCE(json_agg(t), '[]'::json) INTO result
    FROM (
        SELECT id, name
        FROM fuel_machine_type
        ORDER BY id ASC
    ) t;
END;
$BODY$;


-- 7. Get Fuel Company Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_fuel_company_dropdown;
CREATE OR REPLACE PROCEDURE public.get_fuel_company_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
BEGIN
    SELECT COALESCE(json_agg(t), '[]'::json) INTO result
    FROM (
        SELECT
            b.id,
            b.name,
            CASE
                WHEN b.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END AS image_url
        FROM fuel_company b
        LEFT JOIN attachments a ON b.profile_id = a.id
        ORDER BY b.name ASC, b.id ASC
    ) t;
END;
$BODY$;


-- 8. Get Fuel Company Tank Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_fuel_company_tank_dropdown;
CREATE OR REPLACE PROCEDURE public.get_fuel_company_tank_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_fuel_company_id INT := COALESCE((local_result->>'company_id')::INT, (local_result->>'fuel_company_id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
BEGIN
    IF v_fuel_company_id IS NULL AND v_industry_id IS NOT NULL THEN
        SELECT fuel_company_id INTO v_fuel_company_id FROM industry WHERE id = v_industry_id;
    END IF;

    SELECT COALESCE(json_agg(t), '[]'::json) INTO result
    FROM (
        SELECT id, name, capacity
        FROM fuel_tank
        WHERE v_fuel_company_id IS NULL OR fuel_company_id = v_fuel_company_id
        ORDER BY id ASC
    ) t;
END;
$BODY$;


-- 9. Get Fuel Company Machine Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_fuel_company_machine_dropdown;
CREATE OR REPLACE PROCEDURE public.get_fuel_company_machine_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_fuel_company_id INT := COALESCE((local_result->>'company_id')::INT, (local_result->>'fuel_company_id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
BEGIN
    IF v_fuel_company_id IS NULL AND v_industry_id IS NOT NULL THEN
        SELECT fuel_company_id INTO v_fuel_company_id FROM industry WHERE id = v_industry_id;
    END IF;

    SELECT COALESCE(json_agg(t), '[]'::json) INTO result
    FROM (

        SELECT
            id,
            name,

            COALESCE(number_of_nozzle, 0) AS number_of_nozzle
        FROM fuel_company_machine
        WHERE v_fuel_company_id IS NULL OR fuel_company_id = v_fuel_company_id
        ORDER BY sequence, id ASC
    ) t;
END;

$BODY$;
