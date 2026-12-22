-- Retail Sales Register Report (industry-wise with optional branch_id / branch_ids filter)
DROP PROCEDURE IF EXISTS public.get_sales_register_report;
CREATE OR REPLACE PROCEDURE public.get_sales_register_report(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    v_branch_ids INT[] := COALESCE((
        SELECT ARRAY_AGG(DISTINCT x::INT)
        FROM jsonb_array_elements_text(
            CASE WHEN jsonb_typeof(local_result->'branch_ids') = 'array'
                 THEN local_result->'branch_ids' ELSE '[]'::JSONB END
        ) AS x
        WHERE x ~ '^[0-9]+$' AND x::INT > 0
    ), ARRAY[]::INT[]);
    v_from_date DATE := COALESCE(NULLIF(local_result ->> 'from_date', '')::DATE, DATE_TRUNC('month', CURRENT_DATE)::DATE);
    v_to_date DATE := COALESCE(NULLIF(local_result ->> 'to_date', '')::DATE, CURRENT_DATE);
    v_industry_name VARCHAR := '';
    v_products JSONB := '[]'::jsonb;
    v_rows JSONB := '[]'::jsonb;
    v_monthly JSONB := '[]'::jsonb;
    v_total_qty NUMERIC := 0;
    v_total_rev NUMERIC := 0;
BEGIN
    IF v_branch_id IS NOT NULL AND COALESCE(array_length(v_branch_ids, 1), 0) = 0 THEN
        v_branch_ids := ARRAY[v_branch_id];
    END IF;

    SELECT COALESCE(name, '') INTO v_industry_name FROM industry WHERE id = v_industry_id;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'is_fuel', FALSE, 'unit', 'Unit', 'color_code', COALESCE(p.color_code, '#063bea')
    ) ORDER BY p.name), '[]'::jsonb)
    INTO v_products
    FROM product_product p
    WHERE (v_industry_id IS NULL OR p.industry_id = v_industry_id)
      AND COALESCE(p.is_fuel, FALSE) = FALSE;

    SELECT
        COALESCE(SUM(ABS(COALESCE(aml.quantity, 0))), 0),
        COALESCE(SUM(ABS(COALESCE(aml.subtotal, aml.credit - aml.debit, 0))), 0)
    INTO v_total_qty, v_total_rev
    FROM account_move m
    JOIN account_move_type mt ON mt.id = m.type_id
    JOIN account_move_state ms ON ms.id = m.state_id
    JOIN account_move_line aml ON aml.move_id = m.id
    WHERE LOWER(TRIM(COALESCE(mt.name, ''))) IN ('out_invoice', 'out_refund')
      AND LOWER(TRIM(COALESCE(ms.name, ''))) IN ('posted', 'confirm', 'confirmed')
      AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
      AND m.move_date BETWEEN v_from_date AND v_to_date
      AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
      AND (COALESCE(array_length(v_branch_ids, 1), 0) = 0 OR m.branch_id = ANY(v_branch_ids));

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'date', t.move_date::TEXT,
        'invoice_count', t.inv_cnt,
        'total_volume', t.qty,
        'fuel_revenue', 0,
        'lube_revenue', t.rev,
        'total_revenue', t.rev,
        'products', '[]'::jsonb
    ) ORDER BY t.move_date DESC), '[]'::jsonb)
    INTO v_rows
    FROM (
        SELECT
            m.move_date,
            COUNT(DISTINCT m.id) AS inv_cnt,
            SUM(ABS(COALESCE(aml.quantity, 0))) AS qty,
            SUM(ABS(COALESCE(aml.subtotal, aml.credit - aml.debit, 0))) AS rev
        FROM account_move m
        JOIN account_move_type mt ON mt.id = m.type_id
        JOIN account_move_state ms ON ms.id = m.state_id
        JOIN account_move_line aml ON aml.move_id = m.id
        WHERE LOWER(TRIM(COALESCE(mt.name, ''))) IN ('out_invoice', 'out_refund')
          AND LOWER(TRIM(COALESCE(ms.name, ''))) IN ('posted', 'confirm', 'confirmed')
          AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
          AND m.move_date BETWEEN v_from_date AND v_to_date
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (COALESCE(array_length(v_branch_ids, 1), 0) = 0 OR m.branch_id = ANY(v_branch_ids))
        GROUP BY m.move_date
    ) t;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'month', t.ym,
        'invoice_count', t.inv_cnt,
        'total_volume', t.qty,
        'fuel_revenue', 0,
        'lube_revenue', t.rev,
        'total_revenue', t.rev
    ) ORDER BY t.ym DESC), '[]'::jsonb)
    INTO v_monthly
    FROM (
        SELECT
            TO_CHAR(m.move_date, 'YYYY-MM') AS ym,
            COUNT(DISTINCT m.id) AS inv_cnt,
            SUM(ABS(COALESCE(aml.quantity, 0))) AS qty,
            SUM(ABS(COALESCE(aml.subtotal, aml.credit - aml.debit, 0))) AS rev
        FROM account_move m
        JOIN account_move_type mt ON mt.id = m.type_id
        JOIN account_move_state ms ON ms.id = m.state_id
        JOIN account_move_line aml ON aml.move_id = m.id
        WHERE LOWER(TRIM(COALESCE(mt.name, ''))) IN ('out_invoice', 'out_refund')
          AND LOWER(TRIM(COALESCE(ms.name, ''))) IN ('posted', 'confirm', 'confirmed')
          AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
          AND m.move_date BETWEEN v_from_date AND v_to_date
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (COALESCE(array_length(v_branch_ids, 1), 0) = 0 OR m.branch_id = ANY(v_branch_ids))
        GROUP BY TO_CHAR(m.move_date, 'YYYY-MM')
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'station_info', jsonb_build_object(
            'id', v_industry_id,
            'name', v_industry_name,
            'from_date', v_from_date::TEXT,
            'to_date', v_to_date::TEXT
        ),
        'summary', jsonb_build_object(
            'total_volume', v_total_qty,
            'fuel_revenue', 0,
            'lube_revenue', v_total_rev,
            'total_revenue', v_total_rev
        ),
        'products', v_products,
        'rows', v_rows,
        'monthly_summary', v_monthly
    );
END;
$BODY$;
