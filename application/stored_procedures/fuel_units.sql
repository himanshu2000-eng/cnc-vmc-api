-- Get Unit Dropdown Procedure (shared by client and admin template routes)
DROP PROCEDURE IF EXISTS public.get_unit_dropdown;
CREATE OR REPLACE PROCEDURE public.get_unit_dropdown(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
	v_data JSON;
BEGIN
	SELECT COALESCE(JSON_AGG(d_data), '[]'::json) INTO v_data
	FROM (
		SELECT
			id,
			name
		FROM fuel_units
		ORDER BY id ASC
	) d_data;

	result := JSON_BUILD_OBJECT(
		'code', 0,
		'status', true,
		'data', v_data
	);
END;
$BODY$;
