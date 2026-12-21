-- 10. Get All Models.
DROP PROCEDURE IF EXISTS public.get_all_models;
CREATE OR REPLACE PROCEDURE public.get_all_models(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
	SELECT JSON_AGG(models) FROM (
		SELECT
			id AS "id",
			model_name AS "name"
		FROM
			models
		order by name
	)models INTO result;

END;
$BODY$;
