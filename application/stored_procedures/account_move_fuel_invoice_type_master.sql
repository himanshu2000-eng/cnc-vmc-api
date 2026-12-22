-- Get Fuel Invoice Type Dropdown Procedure for Clients
DROP PROCEDURE IF EXISTS public.get_account_move_fuel_invoice_type_master_dropdown;
CREATE OR REPLACE PROCEDURE public.get_account_move_fuel_invoice_type_master_dropdown(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
	v_data JSON;
BEGIN
	SELECT COALESCE(JSON_AGG(t_data), '[]'::json) INTO v_data
	FROM (
		SELECT
			id,
			name
		FROM account_move_fuel_invoice_type_master
		ORDER BY id ASC
	) t_data;

	result := JSON_BUILD_OBJECT(
		'code', 0,
		'status', true,
		'data', v_data
	);
END;
$BODY$;
