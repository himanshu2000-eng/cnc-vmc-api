-- Get Account Tax Type Dropdown
DROP PROCEDURE IF EXISTS public.get_tax_type_dropdown;
CREATE OR REPLACE PROCEDURE public.get_tax_type_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_data JSON;
BEGIN
    SELECT COALESCE(JSON_AGG(t_data), '[]'::json)
    INTO v_data
    FROM (
        SELECT id, name
        FROM account_tax_type
        ORDER BY name ASC, id ASC
    ) t_data;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', v_data
    );
END;
$BODY$;
