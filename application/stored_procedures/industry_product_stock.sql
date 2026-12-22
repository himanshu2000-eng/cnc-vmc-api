-- Stored Procedure for industry_product_stock Management (Invoice, Bill & Manual Stock Moves)
DROP PROCEDURE IF EXISTS public.get_industry_product_stock_list;
CREATE OR REPLACE PROCEDURE public.get_industry_product_stock_list(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_product_id INT := NULLIF((local_result ->> 'product_id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'total_records', 0,
            'total_pages', 0,
            'page_size', limit_value,
            'data', '[]'::jsonb
        );
        RETURN;
    END IF;

    SELECT COUNT(ps.id)
    INTO total_records
    FROM industry_product_stock ps
    LEFT JOIN product_product pp ON pp.id = ps.product_id
    LEFT JOIN industry_product_stock_transaction_type_master tt ON tt.id = ps.transaction_type_id
    WHERE ps.industry_id = v_industry_id
      AND (v_product_id IS NULL OR ps.product_id = v_product_id)
      AND (v_branch_id IS NULL OR pp.branch_id IS NULL OR pp.branch_id = v_branch_id)
      AND (search_word IS NULL OR ps.reference ILIKE '%' || search_word || '%' OR pp.name ILIKE '%' || search_word || '%' OR tt.name ILIKE '%' || search_word || '%');

    IF total_records > 0 AND limit_value > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'product_id', t.product_id,
            'product_name', t.product_name,
            'transaction_type', t.transaction_type,
            'quantity', t.quantity,
            'reference', t.reference,
            'date', TO_CHAR(t.date, 'YYYY-MM-DD HH24:MI:SS')
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            ps.id,
            ps.product_id,
            pp.name AS product_name,
            COALESCE(tt.name, tt.code, 'Stock In') AS transaction_type,
            ps.quantity,
            ps.reference,
            ps.date
        FROM industry_product_stock ps
        LEFT JOIN product_product pp ON pp.id = ps.product_id
        LEFT JOIN industry_product_stock_transaction_type_master tt ON tt.id = ps.transaction_type_id
        WHERE ps.industry_id = v_industry_id
          AND (v_product_id IS NULL OR ps.product_id = v_product_id)
          AND (v_branch_id IS NULL OR pp.branch_id IS NULL OR pp.branch_id = v_branch_id)
          AND (search_word IS NULL OR ps.reference ILIKE '%' || search_word || '%' OR pp.name ILIKE '%' || search_word || '%' OR tt.name ILIKE '%' || search_word || '%')
        ORDER BY ps.date DESC, ps.id DESC
        LIMIT limit_value OFFSET offset_value
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', total_records,
        'total_pages', total_pages,
        'page_size', limit_value,
        'data', records
    );
END;
$BODY$;
