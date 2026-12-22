-- 1. Create Admin Tax
DROP PROCEDURE IF EXISTS public.create_tax;
CREATE OR REPLACE PROCEDURE public.create_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := COALESCE((local_result->>'percentage')::FLOAT, 0.0);
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_is_vat BOOLEAN := COALESCE((local_result->>'is_vat')::BOOLEAN, FALSE);
    v_min_unit_tax FLOAT := COALESCE((local_result->>'min_unit_tax')::FLOAT, 0.0);
    new_id INT;
BEGIN
    IF v_name IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Tax name is required.'
        );
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    INSERT INTO account_tax (
        name,
        percentage,
        type_id,
        industry_id,
        account_id,
        is_system_tax,
        is_active,
        is_vat,
        min_unit_tax
    ) VALUES (
        v_name,
        v_percentage,
        v_type_id,
        NULL,
        v_account_id,
        TRUE,
        v_is_active,
        v_is_vat,
        v_min_unit_tax
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


-- 1b. Create Client Tax
DROP PROCEDURE IF EXISTS public.create_client_tax;
CREATE OR REPLACE PROCEDURE public.create_client_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := COALESCE((local_result->>'percentage')::FLOAT, 0.0);
    v_type_id INT := (local_result->>'type_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_is_vat BOOLEAN := COALESCE((local_result->>'is_vat')::BOOLEAN, FALSE);
    v_min_unit_tax FLOAT := COALESCE((local_result->>'min_unit_tax')::FLOAT, 0.0);
    new_id INT;
BEGIN
    IF v_name IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Tax name is required.'
        );
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    INSERT INTO account_tax (
        name,
        percentage,
        type_id,
        industry_id,
        account_id,
        is_system_tax,
        is_active,
        is_vat,
        min_unit_tax
    ) VALUES (
        v_name,
        v_percentage,
        v_type_id,
        v_industry_id,
        v_account_id,
        FALSE,
        v_is_active,
        v_is_vat,
        v_min_unit_tax
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


-- 2. Get Admin Tax List
DROP PROCEDURE IF EXISTS public.get_tax_list;
CREATE OR REPLACE PROCEDURE public.get_tax_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(t.id)
    INTO v_total_records
    FROM account_tax t
    LEFT JOIN account_tax_type tt ON tt.id = t.type_id
    WHERE (v_id IS NULL OR t.id = v_id)
      AND (v_type_id IS NULL OR t.type_id = v_type_id)
      AND (v_account_id IS NULL OR t.account_id = v_account_id)
      AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
      AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
               WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
               WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
               ELSE t.name ILIKE '%' || v_search || '%'
           END
      )
      AND t.industry_id IS NULL
      AND COALESCE(t.is_template, false) = false;

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t_res)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            t.id,
            t.name,
            t.percentage,
            t.type_id,
            tt.name AS type_name,
            t.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            t.industry_id,
            COALESCE(t.is_system_tax, false) AS is_system_tax,
            COALESCE(t.is_active, true) AS is_active,
            COALESCE(t.is_vat, false) AS is_vat,
            COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE (v_id IS NULL OR t.id = v_id)
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
                   WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
                   WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
                   ELSE t.name ILIKE '%' || v_search || '%'
               END
          )
          AND t.industry_id IS NULL
          AND COALESCE(t.is_template, false) = false
        ORDER BY t.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t_res;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;


-- 2b. Get Client Tax List
DROP PROCEDURE IF EXISTS public.get_client_tax_list;
CREATE OR REPLACE PROCEDURE public.get_client_tax_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_id INT := (local_result->>'id')::INT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(t.id)
    INTO v_total_records
    FROM account_tax t
    LEFT JOIN account_tax_type tt ON tt.id = t.type_id
    WHERE (v_id IS NULL OR t.id = v_id)
      AND (v_type_id IS NULL OR t.type_id = v_type_id)
      AND (v_account_id IS NULL OR t.account_id = v_account_id)
      AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
      AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
               WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
               WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
               ELSE t.name ILIKE '%' || v_search || '%'
           END
      )
      AND ((v_industry_id IS NULL AND t.industry_id IS NULL AND COALESCE(t.is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND t.industry_id = v_industry_id))
      AND COALESCE(t.is_system_tax, false) = false;

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t_res)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            t.id,
            t.name,
            t.percentage,
            t.type_id,
            tt.name AS type_name,
            t.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            t.industry_id,
            COALESCE(t.is_system_tax, false) AS is_system_tax,
            COALESCE(t.is_active, true) AS is_active,
            COALESCE(t.is_vat, false) AS is_vat,
            COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE (v_id IS NULL OR t.id = v_id)
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
                   WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
                   WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
                   ELSE t.name ILIKE '%' || v_search || '%'
               END
          )
          AND ((v_industry_id IS NULL AND t.industry_id IS NULL AND COALESCE(t.is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND t.industry_id = v_industry_id))
          AND COALESCE(t.is_system_tax, false) = false
        ORDER BY t.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t_res;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;


-- 3. Get Admin Tax Dropdown List (ONLY ACTIVE TAXES)
DROP PROCEDURE IF EXISTS public.get_tax_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_tax_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_tax_type VARCHAR := COALESCE(NULLIF(TRIM((local_result->>'type')::VARCHAR), ''), NULLIF(TRIM((local_result->>'tax_type')::VARCHAR), ''));
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'percentage', t.percentage,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code,
            'industry_id', t.industry_id,
            'is_system_tax', COALESCE(t.is_system_tax, false),
            'is_active', COALESCE(t.is_active, true),
            'is_vat', COALESCE(t.is_vat, false),
            'min_unit_tax', COALESCE(t.min_unit_tax, 0.0)
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id, t.is_system_tax, t.is_active, COALESCE(t.is_vat, false) AS is_vat, COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.industry_id IS NULL
          AND COALESCE(t.is_template, false) = false
          AND COALESCE(t.is_active, true) = true
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (
              v_tax_type IS NULL OR TRIM(v_tax_type) = '' OR
              (LOWER(v_tax_type) IN ('sales', 'sales_tax', 'sales tax', 'invoice', 'nvoce') AND (tt.name ILIKE '%sales%' OR tt.name ILIKE '%invoice%' OR t.type_id = 1)) OR
              (LOWER(v_tax_type) IN ('purchase', 'purchase_tax', 'purchase tax', 'bill', 'bills', 'bil') AND (tt.name ILIKE '%purchase%' OR tt.name ILIKE '%bill%' OR t.type_id = 2)) OR
              (tt.name ILIKE '%' || v_tax_type || '%')
          )
        ORDER BY t.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 3b. Get Client Tax Dropdown List (ONLY ACTIVE TAXES)
DROP PROCEDURE IF EXISTS public.get_client_tax_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_client_tax_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_tax_type VARCHAR := COALESCE(NULLIF(TRIM((local_result->>'type')::VARCHAR), ''), NULLIF(TRIM((local_result->>'tax_type')::VARCHAR), ''));
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'percentage', t.percentage,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code,
            'industry_id', t.industry_id,
            'is_system_tax', COALESCE(t.is_system_tax, false),
            'is_active', COALESCE(t.is_active, true),
            'is_vat', COALESCE(t.is_vat, false),
            'min_unit_tax', COALESCE(t.min_unit_tax, 0.0)
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id, t.is_system_tax, t.is_active, COALESCE(t.is_vat, false) AS is_vat, COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE (v_industry_id IS NULL OR t.industry_id = v_industry_id)
          AND t.industry_id IS NOT NULL
          AND COALESCE(t.is_template, false) = false
          AND COALESCE(t.is_system_tax, false) = false
          AND COALESCE(t.is_active, true) = true
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (
              v_tax_type IS NULL OR TRIM(v_tax_type) = '' OR
              (LOWER(v_tax_type) IN ('sales', 'sales_tax', 'sales tax', 'invoice', 'nvoce') AND (tt.name ILIKE '%sales%' OR tt.name ILIKE '%invoice%' OR t.type_id = 1)) OR
              (LOWER(v_tax_type) IN ('purchase', 'purchase_tax', 'purchase tax', 'bill', 'bills', 'bil') AND (tt.name ILIKE '%purchase%' OR tt.name ILIKE '%bill%' OR t.type_id = 2)) OR
              (tt.name ILIKE '%' || v_tax_type || '%')
          )
        ORDER BY t.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 4. Get Tax Form
DROP PROCEDURE IF EXISTS public.get_tax_form;
CREATE OR REPLACE PROCEDURE public.get_tax_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id,
               COALESCE(t.is_system_tax, false) AS is_system_tax,
               COALESCE(t.is_active, true) AS is_active,
               COALESCE(t.is_vat, false) AS is_vat,
               COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
    END IF;
END;
$BODY$;


-- 5. Update Admin Tax
DROP PROCEDURE IF EXISTS public.update_tax;
CREATE OR REPLACE PROCEDURE public.update_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := (local_result->>'percentage')::FLOAT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_min_unit_tax FLOAT := (local_result->>'min_unit_tax')::FLOAT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_tax WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    UPDATE account_tax
    SET name = COALESCE(v_name, name),
        percentage = COALESCE(v_percentage, percentage),
        type_id = CASE WHEN local_result ? 'type_id' THEN v_type_id ELSE type_id END,
        account_id = CASE WHEN local_result ? 'account_id' THEN v_account_id ELSE account_id END,
        is_active = CASE WHEN local_result ? 'is_active' THEN v_is_active ELSE is_active END,
        is_vat = CASE WHEN local_result ? 'is_vat' THEN v_is_vat ELSE is_vat END,
        min_unit_tax = CASE WHEN local_result ? 'min_unit_tax' THEN v_min_unit_tax ELSE min_unit_tax END
    WHERE id = v_id;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax updated successfully.');
END;
$BODY$;


-- 5b. Update Client Tax
DROP PROCEDURE IF EXISTS public.update_client_tax;
CREATE OR REPLACE PROCEDURE public.update_client_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := (local_result->>'percentage')::FLOAT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_min_unit_tax FLOAT := (local_result->>'min_unit_tax')::FLOAT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_tax WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    UPDATE account_tax
    SET name = COALESCE(v_name, name),
        percentage = COALESCE(v_percentage, percentage),
        type_id = CASE WHEN local_result ? 'type_id' THEN v_type_id ELSE type_id END,
        account_id = CASE WHEN local_result ? 'account_id' THEN v_account_id ELSE account_id END,
        is_active = CASE WHEN local_result ? 'is_active' THEN v_is_active ELSE is_active END,
        is_vat = CASE WHEN local_result ? 'is_vat' THEN v_is_vat ELSE is_vat END,
        min_unit_tax = CASE WHEN local_result ? 'min_unit_tax' THEN v_min_unit_tax ELSE min_unit_tax END
    WHERE id = v_id AND (v_industry_id IS NULL OR industry_id = v_industry_id OR industry_id IS NULL);

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax updated successfully.');
END;
$BODY$;


-- 6. Delete Admin Tax
DROP PROCEDURE IF EXISTS public.delete_tax;
CREATE OR REPLACE PROCEDURE public.delete_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_tax WHERE id = v_id;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    END;
END;
$BODY$;


-- 6b. Delete Client Tax
DROP PROCEDURE IF EXISTS public.delete_client_tax;
CREATE OR REPLACE PROCEDURE public.delete_client_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_tax
        WHERE id = v_id
          AND (v_industry_id IS NULL OR industry_id = v_industry_id OR industry_id IS NULL)
          AND COALESCE(is_system_tax, false) = false;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    END;
END;
$BODY$;

-- ==========================================================
-- ADMIN TEMPLATE TAXES
-- ==========================================================

-- Create Tax Template Procedure
DROP PROCEDURE IF EXISTS public.create_client_tax_template;
CREATE OR REPLACE PROCEDURE public.create_client_tax_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := COALESCE((local_result->>'percentage')::FLOAT, 0.0);
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_is_vat BOOLEAN := COALESCE((local_result->>'is_vat')::BOOLEAN, FALSE);
    v_min_unit_tax FLOAT := COALESCE((local_result->>'min_unit_tax')::FLOAT, 0.0);
    new_id INT;
BEGIN
    IF v_name IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Tax name is required.'
        );
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    -- Note: We are setting industry_id to NULL and is_template to TRUE
    INSERT INTO account_tax (
        name,
        percentage,
        type_id,
        industry_id,
        account_id,
        is_system_tax,
        is_active,
        is_template,
        is_vat,
        min_unit_tax
    ) VALUES (
        v_name,
        v_percentage,
        v_type_id,
        NULL,
        v_account_id,
        FALSE,
        v_is_active,
        TRUE,
        v_is_vat,
        v_min_unit_tax
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax template created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;

-- Update Tax Template Procedure
DROP PROCEDURE IF EXISTS public.update_client_tax_template;
CREATE OR REPLACE PROCEDURE public.update_client_tax_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := (local_result->>'percentage')::FLOAT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_min_unit_tax FLOAT := (local_result->>'min_unit_tax')::FLOAT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_tax WHERE id = v_id AND is_template = TRUE) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax template record not found.');
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    UPDATE account_tax
    SET name = COALESCE(v_name, name),
        percentage = COALESCE(v_percentage, percentage),
        type_id = CASE WHEN local_result ? 'type_id' THEN v_type_id ELSE type_id END,
        account_id = CASE WHEN local_result ? 'account_id' THEN v_account_id ELSE account_id END,
        is_active = CASE WHEN local_result ? 'is_active' THEN v_is_active ELSE is_active END,
        is_vat = CASE WHEN local_result ? 'is_vat' THEN v_is_vat ELSE is_vat END,
        min_unit_tax = CASE WHEN local_result ? 'min_unit_tax' THEN v_min_unit_tax ELSE min_unit_tax END
    WHERE id = v_id AND is_template = TRUE;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax template updated successfully.');
END;
$BODY$;

-- Get Tax Form Template
DROP PROCEDURE IF EXISTS public.get_client_tax_form_template;
CREATE OR REPLACE PROCEDURE public.get_client_tax_form_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id,
               COALESCE(t.is_system_tax, false) AS is_system_tax,
               COALESCE(t.is_active, true) AS is_active,
               COALESCE(t.is_vat, false) AS is_vat,
               COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.id = v_id AND t.is_template = TRUE
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax template record not found.');
    END IF;
END;
$BODY$;

-- Delete Tax Template
DROP PROCEDURE IF EXISTS public.delete_client_tax_template;
CREATE OR REPLACE PROCEDURE public.delete_client_tax_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_tax
        WHERE id = v_id AND is_template = TRUE;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax template deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax template record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    END;
END;
$BODY$;

-- Get Tax Template List
DROP PROCEDURE IF EXISTS public.get_client_tax_template_list;
CREATE OR REPLACE PROCEDURE public.get_client_tax_template_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(t.id)
    INTO v_total_records
    FROM account_tax t
    LEFT JOIN account_tax_type tt ON tt.id = t.type_id
    WHERE t.is_template = TRUE
      AND (v_id IS NULL OR t.id = v_id)
      AND (v_type_id IS NULL OR t.type_id = v_type_id)
      AND (v_account_id IS NULL OR t.account_id = v_account_id)
      AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
      AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
               WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
               WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
               ELSE t.name ILIKE '%' || v_search || '%'
           END
      )
      AND COALESCE(t.is_system_tax, false) = false;

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t_res)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            t.id,
            t.name,
            t.percentage,
            t.type_id,
            tt.name AS type_name,
            t.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            COALESCE(t.is_system_tax, false) AS is_system_tax,
            COALESCE(t.is_active, true) AS is_active,
            COALESCE(t.is_vat, false) AS is_vat,
            COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.is_template = TRUE
          AND (v_id IS NULL OR t.id = v_id)
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
                   WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
                   WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
                   ELSE t.name ILIKE '%' || v_search || '%'
               END
          )
          AND COALESCE(t.is_system_tax, false) = false
        ORDER BY t.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t_res;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;

-- Get Tax Template Dropdown List
DROP PROCEDURE IF EXISTS public.get_client_tax_template_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_client_tax_template_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_tax_type VARCHAR := COALESCE(NULLIF(TRIM((local_result->>'type')::VARCHAR), ''), NULLIF(TRIM((local_result->>'tax_type')::VARCHAR), ''));
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'percentage', t.percentage,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code,
            'industry_id', t.industry_id,
            'is_system_tax', COALESCE(t.is_system_tax, false),
            'is_active', COALESCE(t.is_active, true),
            'is_vat', COALESCE(t.is_vat, false),
            'min_unit_tax', COALESCE(t.min_unit_tax, 0.0)
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id, t.is_system_tax, t.is_active, COALESCE(t.is_vat, false) AS is_vat, COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.is_template = TRUE
          AND COALESCE(t.is_system_tax, false) = false
          AND COALESCE(t.is_active, true) = true
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (
              v_tax_type IS NULL OR TRIM(v_tax_type) = '' OR
              (LOWER(v_tax_type) IN ('sales', 'sales_tax', 'sales tax', 'invoice', 'nvoce') AND (tt.name ILIKE '%sales%' OR tt.name ILIKE '%invoice%' OR t.type_id = 1)) OR
              (LOWER(v_tax_type) IN ('purchase', 'purchase_tax', 'purchase tax', 'bill', 'bills', 'bil') AND (tt.name ILIKE '%purchase%' OR tt.name ILIKE '%bill%' OR t.type_id = 2)) OR
              (tt.name ILIKE '%' || v_tax_type || '%')
          )
        ORDER BY t.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;
