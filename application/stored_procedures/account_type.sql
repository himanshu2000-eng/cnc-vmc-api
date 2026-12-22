-- ==========================================================
-- Stored Procedures for account_type
-- ==========================================================


-- 1. Get Account Type Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_account_type_dropdown;
CREATE OR REPLACE PROCEDURE public.get_account_type_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    v_data JSON;
BEGIN
    SELECT COALESCE(JSON_AGG(t_data), '[]'::json)
    INTO v_data
    FROM (
        SELECT id, name, code, classification, normal_balance
        FROM account_type
        WHERE (search_word IS NULL OR name ILIKE '%' || search_word || '%' OR code ILIKE '%' || search_word || '%')
        ORDER BY name ASC, id ASC
    ) t_data;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', v_data
    );
END;
$BODY$;
