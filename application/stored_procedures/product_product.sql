-- ==========================================================
-- Stored Procedures for product_product Management
-- 1. Fuel Types (is_fuel = TRUE, is_service_product = FALSE)
-- 2. System Products (is_fuel = FALSE, is_service_product = TRUE)
-- 3. Station Products (is_fuel = FALSE, is_service_product = FALSE)
-- ==========================================================

-- ----------------------------------------------------------
-- CATEGORY 1: FUEL TYPES (is_fuel = TRUE)
-- ----------------------------------------------------------

-- 1. Create Fuel Type Procedure
DROP PROCEDURE IF EXISTS public.create_fuel_type;
CREATE OR REPLACE PROCEDURE public.create_fuel_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_color_code VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'color_code'), ''), '#10b981');
    v_unit_id INT := (local_result ->> 'unit_id')::INT;
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_average_cost NUMERIC := COALESCE((local_result ->> 'average_cost')::NUMERIC, 0.0);
    v_is_cng BOOLEAN := COALESCE((local_result ->> 'is_cng')::BOOLEAN, FALSE);
    v_sales_tax_ids JSON := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSON := (local_result -> 'purchase_tax_ids');
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' OR v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF v_unit_id IS NULL OR v_unit_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'unit_id is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM fuel_units WHERE id = v_unit_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid unit_id: ' || v_unit_id::TEXT);
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    INSERT INTO product_product(name, is_fuel, is_cng, is_service_product, industry_id, color_code, unit_id, income_account_id, expense_account_id, inventory_account_id, average_cost)
    VALUES (
        TRIM(v_name),
        TRUE,
        v_is_cng,
        FALSE,
        v_industry_id,
        v_color_code,
        v_unit_id,
        CASE WHEN v_income_account_id <= 0 THEN NULL ELSE v_income_account_id END,
        CASE WHEN v_expense_account_id <= 0 THEN NULL ELSE v_expense_account_id END,
        CASE WHEN v_inventory_account_id <= 0 THEN NULL ELSE v_inventory_account_id END,
        v_average_cost
    )
    RETURNING id INTO new_id;

    IF v_sales_tax_ids IS NOT NULL AND json_typeof(v_sales_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_sales_tax_ids)::INT;
    END IF;

    IF v_purchase_tax_ids IS NOT NULL AND json_typeof(v_purchase_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_purchase_tax_ids)::INT;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Fuel type created successfully.'
    );
END;
$BODY$;


-- 2. Update Fuel Type Procedure
DROP PROCEDURE IF EXISTS public.update_fuel_type;
CREATE OR REPLACE PROCEDURE public.update_fuel_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_color_code VARCHAR := (local_result ->> 'color_code')::VARCHAR;
    v_unit_id INT := (local_result ->> 'unit_id')::INT;
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_average_cost NUMERIC := (local_result ->> 'average_cost')::NUMERIC;
    v_is_cng BOOLEAN := (local_result ->> 'is_cng')::BOOLEAN;
    v_sales_tax_ids JSONB := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSONB := (local_result -> 'purchase_tax_ids');
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF local_result ? 'unit_id' AND (v_unit_id IS NULL OR v_unit_id <= 0 OR NOT EXISTS (SELECT 1 FROM fuel_units WHERE id = v_unit_id)) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid unit_id: ' || COALESCE(v_unit_id::TEXT, 'null'));
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    UPDATE product_product
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        color_code = CASE WHEN v_color_code IS NOT NULL AND TRIM(v_color_code) <> '' THEN TRIM(v_color_code) ELSE color_code END,
        unit_id = CASE WHEN local_result ? 'unit_id' THEN v_unit_id ELSE unit_id END,
        is_cng = CASE WHEN local_result ? 'is_cng' AND v_is_cng IS NOT NULL THEN v_is_cng ELSE is_cng END,
        average_cost = CASE WHEN local_result ? 'average_cost' THEN v_average_cost ELSE average_cost END,
        income_account_id = CASE WHEN local_result ? 'income_account_id' THEN (CASE WHEN v_income_account_id <= 0 THEN NULL ELSE v_income_account_id END) ELSE income_account_id END,
        expense_account_id = CASE WHEN local_result ? 'expense_account_id' THEN (CASE WHEN v_expense_account_id <= 0 THEN NULL ELSE v_expense_account_id END) ELSE expense_account_id END,
        inventory_account_id = CASE WHEN local_result ? 'inventory_account_id' THEN (CASE WHEN v_inventory_account_id <= 0 THEN NULL ELSE v_inventory_account_id END) ELSE inventory_account_id END
    WHERE id = v_id AND COALESCE(is_fuel, FALSE) = TRUE;

    IF FOUND THEN
        IF v_sales_tax_ids IS NOT NULL OR v_purchase_tax_ids IS NOT NULL THEN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
            IF v_sales_tax_ids IS NOT NULL AND jsonb_typeof(v_sales_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_sales_tax_ids)::INT;
            END IF;
            IF v_purchase_tax_ids IS NOT NULL AND jsonb_typeof(v_purchase_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_purchase_tax_ids)::INT;
            END IF;
        END IF;

        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel type updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false);
    END IF;
END;
$BODY$;


-- 3. Delete Fuel Type Procedure
DROP PROCEDURE IF EXISTS public.delete_fuel_type;
CREATE OR REPLACE PROCEDURE public.delete_fuel_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Product ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM product_product WHERE id = v_id AND COALESCE(is_fuel, FALSE) = TRUE) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel type record not found.');
        RETURN;
    END IF;

    BEGIN
        BEGIN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
        DELETE FROM industry_product_stock WHERE product_id = v_id;
        DELETE FROM product_product WHERE id = v_id AND COALESCE(is_fuel, FALSE) = TRUE;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel type deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel type record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Operation failed.');
    END;
END;
$BODY$;


-- 4. Get Fuel Type Form Procedure
DROP PROCEDURE IF EXISTS public.get_fuel_type_form;
CREATE OR REPLACE PROCEDURE public.get_fuel_type_form(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    SELECT row_to_json(t) INTO result
    FROM (
        SELECT product_product.id, product_product.name, product_product.is_fuel, COALESCE(product_product.is_cng, FALSE) AS is_cng, product_product.industry_id, COALESCE(product_product.color_code, '#10b981') AS color_code,
               product_product.unit_id,
               fu.name AS unit,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code,
               product_product.inventory_account_id,
               aa_inv.name AS inventory_account_name,
               aa_inv.code AS inventory_account_code,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product
        LEFT JOIN fuel_units fu ON fu.id = product_product.unit_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = product_product.inventory_account_id
        WHERE product_product.id = v_id AND COALESCE(product_product.is_fuel, FALSE) = TRUE
    ) t;

    IF result IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false);
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', result);
    END IF;
END;
$BODY$;


-- 5. Get Fuel Type List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_fuel_type_list;
CREATE OR REPLACE PROCEDURE public.get_fuel_type_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM product_product
    WHERE COALESCE(is_fuel, FALSE) = TRUE
      AND ((v_industry_id IS NULL AND industry_id IS NULL AND COALESCE(is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND industry_id = v_industry_id))
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'is_cng', COALESCE(t.is_cng, FALSE),
            'color_code', COALESCE(t.color_code, '#10b981'),
            'unit_id', t.unit_id,
            'unit', t.unit,
            'average_cost', t.average_cost,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code,
            'inventory_account_id', t.inventory_account_id,
            'inventory_account_name', t.inventory_account_name,
            'inventory_account_code', t.inventory_account_code
        )
    ), '[]'::jsonb)

    INTO records
    FROM (
        SELECT product_product.id, product_product.name, product_product.is_fuel, COALESCE(product_product.is_cng, FALSE) AS is_cng, product_product.industry_id, product_product.color_code,
               product_product.unit_id,
               fu.name AS unit,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code,
               product_product.inventory_account_id,
               aa_inv.name AS inventory_account_name,
               aa_inv.code AS inventory_account_code,
               product_product.average_cost
        FROM product_product
        LEFT JOIN fuel_units fu ON fu.id = product_product.unit_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = product_product.inventory_account_id
        WHERE COALESCE(product_product.is_fuel, FALSE) = TRUE
          AND ((v_industry_id IS NULL AND product_product.industry_id IS NULL AND COALESCE(product_product.is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND product_product.industry_id = v_industry_id))
          AND (search_word IS NULL OR product_product.name ILIKE '%' || search_word || '%')
        ORDER BY product_product.name ASC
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


-- ----------------------------------------------------------
-- CATEGORY 2: SYSTEM PRODUCTS (is_service_product = TRUE)
-- ----------------------------------------------------------

-- 6. Create System Product Procedure
DROP PROCEDURE IF EXISTS public.create_system_product;
CREATE OR REPLACE PROCEDURE public.create_system_product(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_price FLOAT := COALESCE((local_result ->> 'price')::FLOAT, 0.0);
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSON := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSON := (local_result -> 'purchase_tax_ids');
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    INSERT INTO product_product(name, price, is_fuel, is_service_product, income_account_id, expense_account_id, inventory_account_id)
    VALUES (
        TRIM(v_name),
        v_price,
        FALSE,
        TRUE,
        CASE WHEN v_income_account_id > 0 THEN v_income_account_id ELSE NULL END,
        CASE WHEN v_expense_account_id > 0 THEN v_expense_account_id ELSE NULL END,
        CASE WHEN v_inventory_account_id > 0 THEN v_inventory_account_id ELSE NULL END
    )
    RETURNING id INTO new_id;

    IF v_sales_tax_ids IS NOT NULL AND json_typeof(v_sales_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_sales_tax_ids)::INT;
    END IF;

    IF v_purchase_tax_ids IS NOT NULL AND json_typeof(v_purchase_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_purchase_tax_ids)::INT;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'System product created successfully.'
    );
END;
$BODY$;


-- 7. Update System Product Procedure
DROP PROCEDURE IF EXISTS public.update_system_product;
CREATE OR REPLACE PROCEDURE public.update_system_product(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_sku VARCHAR := NULLIF(TRIM(local_result ->> 'sku'), '');
    v_category_id INT := NULLIF((local_result ->> 'category_id')::INT, 0);
    v_price FLOAT := (local_result ->> 'price')::FLOAT;
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSONB := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSONB := (local_result -> 'purchase_tax_ids');
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF local_result ? 'income_account_id' AND v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'expense_account_id' AND v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'inventory_account_id' AND v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    UPDATE product_product
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        sku = CASE WHEN local_result ? 'sku' THEN v_sku ELSE sku END,
        category_id = CASE WHEN local_result ? 'category_id' THEN v_category_id ELSE category_id END,
        price = CASE WHEN v_price IS NOT NULL THEN v_price ELSE price END,
        income_account_id = CASE WHEN local_result ? 'income_account_id' THEN (CASE WHEN v_income_account_id <= 0 THEN NULL ELSE v_income_account_id END) ELSE income_account_id END,
        expense_account_id = CASE WHEN local_result ? 'expense_account_id' THEN (CASE WHEN v_expense_account_id <= 0 THEN NULL ELSE v_expense_account_id END) ELSE expense_account_id END,
        inventory_account_id = CASE WHEN local_result ? 'inventory_account_id' THEN (CASE WHEN v_inventory_account_id <= 0 THEN NULL ELSE v_inventory_account_id END) ELSE inventory_account_id END
    WHERE id = v_id AND COALESCE(is_service_product, FALSE) = TRUE;

    IF FOUND THEN
        IF local_result ? 'sales_tax_ids' THEN
            DELETE FROM product_tax_rel tr
            USING account_tax at
            LEFT JOIN account_tax_type tt ON tt.id = at.type_id
            WHERE tr.product_id = v_id
              AND tr.tax_id = at.id
              AND (at.type_id = 1 OR tt.name ILIKE '%sales%');

            IF jsonb_typeof(v_sales_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_sales_tax_ids)::INT;
            END IF;
        END IF;

        IF local_result ? 'purchase_tax_ids' THEN
            DELETE FROM product_tax_rel tr
            USING account_tax at
            LEFT JOIN account_tax_type tt ON tt.id = at.type_id
            WHERE tr.product_id = v_id
              AND tr.tax_id = at.id
              AND (at.type_id = 2 OR tt.name ILIKE '%purchase%');

            IF jsonb_typeof(v_purchase_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_purchase_tax_ids)::INT;
            END IF;
        END IF;

        result := jsonb_build_object('code', 0, 'status', true, 'message', 'System product updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false);
    END IF;
END;
$BODY$;


-- 8. Delete System Product Procedure
DROP PROCEDURE IF EXISTS public.delete_system_product;
CREATE OR REPLACE PROCEDURE public.delete_system_product(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Product ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM product_product WHERE id = v_id AND COALESCE(is_service_product, FALSE) = TRUE) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'System product record not found.');
        RETURN;
    END IF;

    BEGIN
        BEGIN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
        DELETE FROM industry_product_stock WHERE product_id = v_id;
        DELETE FROM product_product WHERE id = v_id AND COALESCE(is_service_product, FALSE) = TRUE;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'System product deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'System product record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Operation failed.');
    END;
END;
$BODY$;


-- 9. Get System Product Form Procedure
DROP PROCEDURE IF EXISTS public.get_system_product_form;
CREATE OR REPLACE PROCEDURE public.get_system_product_form(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    SELECT row_to_json(t) INTO result
    FROM (
        SELECT product_product.id, product_product.name, product_product.sku,
               product_product.category_id, pc.name AS category_name,
               product_product.price, product_product.is_service_product,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code,
               product_product.inventory_account_id,
               aa_inv.name AS inventory_account_name,
               aa_inv.code AS inventory_account_code,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product
        LEFT JOIN product_category pc ON pc.id = product_product.category_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = product_product.inventory_account_id
        WHERE product_product.id = v_id AND COALESCE(product_product.is_service_product, FALSE) = TRUE
    ) t;

    IF result IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false);
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', result);
    END IF;
END;
$BODY$;


-- 10. Get System Product List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_system_product_list;
CREATE OR REPLACE PROCEDURE public.get_system_product_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM product_product
    WHERE COALESCE(is_service_product, FALSE) = TRUE
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'sku', t.sku,
            'category_id', t.category_id,
            'category_name', t.category_name,
            'price', t.price,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code,
            'inventory_account_id', t.inventory_account_id,
            'inventory_account_name', t.inventory_account_name,
            'inventory_account_code', t.inventory_account_code
        )
    ), '[]'::jsonb)

    INTO records
    FROM (
        SELECT product_product.id, product_product.name, product_product.sku,
               product_product.category_id, pc.name AS category_name,
               product_product.price, product_product.is_service_product,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code,
               product_product.inventory_account_id,
               aa_inv.name AS inventory_account_name,
               aa_inv.code AS inventory_account_code
        FROM product_product
        LEFT JOIN product_category pc ON pc.id = product_product.category_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = product_product.inventory_account_id
        WHERE COALESCE(product_product.is_service_product, FALSE) = TRUE
          AND (search_word IS NULL OR product_product.name ILIKE '%' || search_word || '%')
        ORDER BY product_product.name ASC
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


-- ----------------------------------------------------------
-- CATEGORY 3: INDUSTRY PRODUCTS (is_fuel = FALSE, is_service_product = FALSE)
-- ----------------------------------------------------------

-- 11. Create Industry Product Procedure
DROP PROCEDURE IF EXISTS public.create_industry_product;
CREATE OR REPLACE PROCEDURE public.create_industry_product(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_price FLOAT := COALESCE((local_result ->> 'price')::FLOAT, 0.0);
    v_qty FLOAT := COALESCE((local_result ->> 'available_quantity')::FLOAT, (local_result ->> 'industry_available_quantity')::FLOAT, 0.0);
    v_average_cost NUMERIC := COALESCE((local_result ->> 'average_cost')::NUMERIC, 0.0);
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    v_category_id INT := NULLIF((local_result ->> 'category_id')::INT, 0);
    v_sku VARCHAR := NULLIF(TRIM(local_result ->> 'sku'), '');
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSON := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSON := (local_result -> 'purchase_tax_ids');
    new_id INT;
    v_in_type_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' OR v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    INSERT INTO product_product(name, sku, category_id, price, industry_available_quantity, is_fuel, is_service_product, industry_id, branch_id, income_account_id, expense_account_id, inventory_account_id, average_cost)
    VALUES (
        TRIM(v_name),
        v_sku,
        v_category_id,
        v_price,
        v_qty,
        FALSE,
        FALSE,
        v_industry_id,
        v_branch_id,
        CASE WHEN v_income_account_id > 0 THEN v_income_account_id ELSE NULL END,
        CASE WHEN v_expense_account_id > 0 THEN v_expense_account_id ELSE NULL END,
        CASE WHEN v_inventory_account_id > 0 THEN v_inventory_account_id ELSE NULL END,
        v_average_cost
    )
    RETURNING id INTO new_id;

    IF v_sales_tax_ids IS NOT NULL AND json_typeof(v_sales_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_sales_tax_ids)::INT;
    END IF;

    IF v_purchase_tax_ids IS NOT NULL AND json_typeof(v_purchase_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_purchase_tax_ids)::INT;
    END IF;

    -- If initial stock > 0, record manual stock movement entry
    IF v_qty > 0 THEN
        SELECT id INTO v_in_type_id FROM industry_product_stock_transaction_type_master WHERE LOWER(code) = 'in' LIMIT 1;

        BEGIN
            INSERT INTO industry_product_stock(product_id, industry_id, date, transaction_type_id, quantity, reference)
            VALUES (new_id, v_industry_id, NOW() AT TIME ZONE 'UTC', v_in_type_id, v_qty, 'Manual');
        EXCEPTION WHEN OTHERS THEN
            BEGIN
                INSERT INTO industry_product_stock(product_id, industry_id, date, transaction_type, quantity, reference)
                VALUES (new_id, v_industry_id, NOW() AT TIME ZONE 'UTC', 'in', v_qty, 'Manual');
            EXCEPTION WHEN OTHERS THEN
                NULL;
            END;
        END;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Fuel station product created successfully.'
    );
END;
$BODY$;


-- 12. Update Industry Product Procedure
DROP PROCEDURE IF EXISTS public.update_industry_product;
CREATE OR REPLACE PROCEDURE public.update_industry_product(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_sku VARCHAR := NULLIF(TRIM(local_result ->> 'sku'), '');
    v_category_id INT := NULLIF((local_result ->> 'category_id')::INT, 0);
    v_price FLOAT := (local_result ->> 'price')::FLOAT;
    v_qty FLOAT := COALESCE((local_result ->> 'available_quantity')::FLOAT, (local_result ->> 'industry_available_quantity')::FLOAT);
    v_average_cost NUMERIC := (local_result ->> 'average_cost')::NUMERIC;
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSONB := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSONB := (local_result -> 'purchase_tax_ids');
    old_qty FLOAT;
    v_fs_id INT;
    qty_diff FLOAT;
    v_in_type_id INT;
    v_out_type_id INT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF local_result ? 'income_account_id' AND v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'expense_account_id' AND v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'inventory_account_id' AND v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    -- Fetch old stock quantity and industry_id
    SELECT industry_available_quantity, industry_id INTO old_qty, v_fs_id
    FROM product_product
    WHERE id = v_id AND COALESCE(is_fuel, FALSE) = FALSE AND COALESCE(is_service_product, FALSE) = FALSE;

    UPDATE product_product
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        sku = CASE WHEN local_result ? 'sku' THEN v_sku ELSE sku END,
        category_id = CASE WHEN local_result ? 'category_id' THEN v_category_id ELSE category_id END,
        price = CASE WHEN v_price IS NOT NULL THEN v_price ELSE price END,
        industry_available_quantity = CASE WHEN v_qty IS NOT NULL THEN v_qty ELSE industry_available_quantity END,
        average_cost = CASE WHEN local_result ? 'average_cost' THEN v_average_cost ELSE average_cost END,
        income_account_id = CASE WHEN local_result ? 'income_account_id' THEN (CASE WHEN v_income_account_id <= 0 THEN NULL ELSE v_income_account_id END) ELSE income_account_id END,
        expense_account_id = CASE WHEN local_result ? 'expense_account_id' THEN (CASE WHEN v_expense_account_id <= 0 THEN NULL ELSE v_expense_account_id END) ELSE expense_account_id END,
        inventory_account_id = CASE WHEN local_result ? 'inventory_account_id' THEN (CASE WHEN v_inventory_account_id <= 0 THEN NULL ELSE v_inventory_account_id END) ELSE inventory_account_id END
    WHERE id = v_id AND COALESCE(is_fuel, FALSE) = FALSE AND COALESCE(is_service_product, FALSE) = FALSE;

    IF FOUND THEN
        IF v_sales_tax_ids IS NOT NULL OR v_purchase_tax_ids IS NOT NULL THEN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
            IF v_sales_tax_ids IS NOT NULL AND jsonb_typeof(v_sales_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_sales_tax_ids)::INT;
            END IF;
            IF v_purchase_tax_ids IS NOT NULL AND jsonb_typeof(v_purchase_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_purchase_tax_ids)::INT;
            END IF;
        END IF;

        -- Record stock movement if stock quantity changed
        IF v_qty IS NOT NULL AND old_qty IS NOT NULL AND v_qty <> old_qty THEN
            qty_diff := v_qty - old_qty;
            IF qty_diff > 0 THEN
                SELECT id INTO v_in_type_id FROM industry_product_stock_transaction_type_master WHERE LOWER(code) = 'in' LIMIT 1;
                BEGIN
                    INSERT INTO industry_product_stock(product_id, industry_id, date, transaction_type_id, quantity, reference)
                    VALUES (v_id, v_fs_id, NOW() AT TIME ZONE 'UTC', v_in_type_id, qty_diff, 'Manual');
                EXCEPTION WHEN OTHERS THEN
                    BEGIN
                        INSERT INTO industry_product_stock(product_id, industry_id, date, transaction_type, quantity, reference)
                        VALUES (v_id, v_fs_id, NOW() AT TIME ZONE 'UTC', 'in', qty_diff, 'Manual');
                    EXCEPTION WHEN OTHERS THEN NULL;
                    END;
                END;
            ELSIF qty_diff < 0 THEN
                SELECT id INTO v_out_type_id FROM industry_product_stock_transaction_type_master WHERE LOWER(code) = 'out' LIMIT 1;
                BEGIN
                    INSERT INTO industry_product_stock(product_id, industry_id, date, transaction_type_id, quantity, reference)
                    VALUES (v_id, v_fs_id, NOW() AT TIME ZONE 'UTC', v_out_type_id, ABS(qty_diff), 'Manual');
                EXCEPTION WHEN OTHERS THEN
                    BEGIN
                        INSERT INTO industry_product_stock(product_id, industry_id, date, transaction_type, quantity, reference)
                        VALUES (v_id, v_fs_id, NOW() AT TIME ZONE 'UTC', 'out', ABS(qty_diff), 'Manual');
                    EXCEPTION WHEN OTHERS THEN NULL;
                    END;
                END;
            END IF;
        END IF;

        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel station product updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false);
    END IF;
END;
$BODY$;


-- 13. Delete Industry Product Procedure
DROP PROCEDURE IF EXISTS public.delete_industry_product;
CREATE OR REPLACE PROCEDURE public.delete_industry_product(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Product ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM product_product
        WHERE id = v_id
          AND COALESCE(is_fuel, FALSE) = FALSE
          AND COALESCE(is_service_product, FALSE) = FALSE
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station product record not found.');
        RETURN;
    END IF;

    BEGIN
        BEGIN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
        DELETE FROM industry_product_stock WHERE product_id = v_id;
        DELETE FROM product_product
        WHERE id = v_id
          AND COALESCE(is_fuel, FALSE) = FALSE
          AND COALESCE(is_service_product, FALSE) = FALSE;

        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel station product deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station product record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Operation failed.');
    END;
END;
$BODY$;


-- 14. Get Industry Product Form Procedure
DROP PROCEDURE IF EXISTS public.get_industry_product_form;
CREATE OR REPLACE PROCEDURE public.get_industry_product_form(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    SELECT row_to_json(t) INTO result
    FROM (
        SELECT product_product.id, product_product.name, product_product.sku, product_product.category_id,
               pc.name AS category_name,
               product_product.price, product_product.industry_available_quantity, product_product.industry_id, product_product.branch_id,
               COALESCE(pc.income_account_id, product_product.income_account_id) AS income_account_id,
               COALESCE(pc_inc.name, aa_inc.name) AS income_account_name,
               COALESCE(pc_inc.code, aa_inc.code) AS income_account_code,
               COALESCE(pc.expense_account_id, product_product.expense_account_id) AS expense_account_id,
               COALESCE(pc_exp.name, aa_exp.name) AS expense_account_name,
               COALESCE(pc_exp.code, aa_exp.code) AS expense_account_code,
               COALESCE(pc.inventory_account_id, product_product.inventory_account_id) AS inventory_account_id,
               COALESCE(pc_inv.name, aa_inv.name) AS inventory_account_name,
               COALESCE(pc_inv.code, aa_inv.code) AS inventory_account_code,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product
        LEFT JOIN product_category pc ON pc.id = product_product.category_id
        LEFT JOIN account_account pc_inc ON pc_inc.id = pc.income_account_id
        LEFT JOIN account_account pc_exp ON pc_exp.id = pc.expense_account_id
        LEFT JOIN account_account pc_inv ON pc_inv.id = pc.inventory_account_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = product_product.inventory_account_id
        WHERE product_product.id = v_id AND COALESCE(product_product.is_fuel, FALSE) = FALSE AND COALESCE(product_product.is_service_product, FALSE) = FALSE
    ) t;

    IF result IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false);
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', result);
    END IF;
END;
$BODY$;


-- 15. Get Industry Product List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_product_list;
CREATE OR REPLACE PROCEDURE public.get_industry_product_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM product_product
    WHERE COALESCE(is_fuel, FALSE) = FALSE
      AND COALESCE(is_service_product, FALSE) = FALSE
      AND ((v_industry_id IS NULL AND industry_id IS NULL AND COALESCE(is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND industry_id = v_industry_id))
      AND (v_branch_id IS NULL OR branch_id IS NULL OR branch_id = v_branch_id)
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'sku', t.sku,
            'category_id', t.category_id,
            'category_name', t.category_name,
            'price', t.price,
            'average_cost', t.average_cost,
            'quantity', t.industry_available_quantity,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code,
            'inventory_account_id', t.inventory_account_id,
            'inventory_account_name', t.inventory_account_name,
            'inventory_account_code', t.inventory_account_code
        )
    ), '[]'::jsonb)

    INTO records
    FROM (
        SELECT product_product.id, product_product.name, product_product.sku, product_product.category_id,
               pc.name AS category_name,
               product_product.price, product_product.industry_available_quantity, product_product.industry_id,
               COALESCE(pc.income_account_id, product_product.income_account_id) AS income_account_id,
               COALESCE(pc_inc.name, aa_inc.name) AS income_account_name,
               COALESCE(pc_inc.code, aa_inc.code) AS income_account_code,
               COALESCE(pc.expense_account_id, product_product.expense_account_id) AS expense_account_id,
               COALESCE(pc_exp.name, aa_exp.name) AS expense_account_name,
               COALESCE(pc_exp.code, aa_exp.code) AS expense_account_code,
               COALESCE(pc.inventory_account_id, product_product.inventory_account_id) AS inventory_account_id,
               COALESCE(pc_inv.name, aa_inv.name) AS inventory_account_name,
               COALESCE(pc_inv.code, aa_inv.code) AS inventory_account_code,
               product_product.average_cost
        FROM product_product
        LEFT JOIN product_category pc ON pc.id = product_product.category_id
        LEFT JOIN account_account pc_inc ON pc_inc.id = pc.income_account_id
        LEFT JOIN account_account pc_exp ON pc_exp.id = pc.expense_account_id
        LEFT JOIN account_account pc_inv ON pc_inv.id = pc.inventory_account_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = product_product.inventory_account_id
        WHERE COALESCE(product_product.is_fuel, FALSE) = FALSE
          AND COALESCE(product_product.is_service_product, FALSE) = FALSE
          AND ((v_industry_id IS NULL AND product_product.industry_id IS NULL AND COALESCE(product_product.is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND product_product.industry_id = v_industry_id))
          AND (v_branch_id IS NULL OR product_product.branch_id IS NULL OR product_product.branch_id = v_branch_id)
          AND (search_word IS NULL OR product_product.name ILIKE '%' || search_word || '%')
        ORDER BY product_product.name ASC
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


-- 16. Get Service Product Dropdown List Procedure (is_service_product = TRUE)
DROP PROCEDURE IF EXISTS public.get_service_product_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_service_product_dropdown_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_tax_type TEXT := LOWER(NULLIF(TRIM(local_result ->> 'type'), ''));
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'sku', t.sku,
            'category_id', t.category_id,
            'category_name', t.category_name,
            'price', t.price,
            'is_service_product', t.is_service_product,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code,
            'taxes', t.taxes,
            'tax_ids', t.tax_ids
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            p.id,
            p.name,
            p.sku,
            p.category_id,
            pc.name AS category_name,
            p.price,
            p.is_service_product,
            p.income_account_id,
            aa_inc.name AS income_account_name,
            aa_inc.code AS income_account_code,
            p.expense_account_id,
            aa_exp.name AS expense_account_name,
            aa_exp.code AS expense_account_code,
            COALESCE((
                SELECT jsonb_agg(jsonb_build_object('id', at.id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0)) ORDER BY at.id)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = p.id
                  AND COALESCE(at.is_active, TRUE) = TRUE
                  AND (
                      v_tax_type IS NULL OR v_tax_type = ''
                      OR (v_tax_type IN ('sales', 'sales_tax', 'invoice', 'nvoce') AND (at.type_id = 1 OR tt.name ILIKE '%sales%'))
                      OR (v_tax_type IN ('purchase', 'purchase_tax', 'bill', 'bil') AND (at.type_id = 2 OR tt.name ILIKE '%purchase%'))
                  )
            ), '[]'::jsonb) AS taxes,
            COALESCE((
                SELECT jsonb_agg(tr.tax_id ORDER BY tr.tax_id)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = p.id
                  AND COALESCE(at.is_active, TRUE) = TRUE
                  AND (
                      v_tax_type IS NULL OR v_tax_type = ''
                      OR (v_tax_type IN ('sales', 'sales_tax', 'invoice', 'nvoce') AND (at.type_id = 1 OR tt.name ILIKE '%sales%'))
                      OR (v_tax_type IN ('purchase', 'purchase_tax', 'bill', 'bil') AND (at.type_id = 2 OR tt.name ILIKE '%purchase%'))
                  )
            ), '[]'::jsonb) AS tax_ids
        FROM product_product p
        LEFT JOIN product_category pc ON pc.id = p.category_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = p.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = p.expense_account_id
        WHERE COALESCE(p.is_service_product, FALSE) = TRUE
        ORDER BY p.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 17. Get Color Fuel Type Dropdown Procedure (is_fuel = TRUE)
DROP PROCEDURE IF EXISTS public.get_color_fuel_type_dropdown;
CREATE OR REPLACE PROCEDURE public.get_color_fuel_type_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'color', COALESCE(t.color_code, '#10b981'),
            'is_cng', COALESCE(t.is_cng, FALSE)
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name, color_code, is_cng
        FROM product_product
        WHERE COALESCE(is_fuel, FALSE) = TRUE
          AND ((v_industry_id IS NULL AND industry_id IS NULL AND COALESCE(is_template, FALSE) = FALSE) OR (v_industry_id IS NOT NULL AND v_industry_id > 0 AND industry_id = v_industry_id))
        ORDER BY name ASC, id ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 18. Get Client Invoice Products Dropdown Procedure (is_service_product IS NOT TRUE)
DROP PROCEDURE IF EXISTS public.get_client_invoice_products;
CREATE OR REPLACE PROCEDURE public.get_client_invoice_products(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    v_tax_type TEXT := LOWER(NULLIF(TRIM(local_result ->> 'type'), ''));
    records JSONB := '[]'::jsonb;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'data', '[]'::jsonb
        );
        RETURN;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'sku', t.sku,
            'category_id', t.category_id,
            'category_name', t.category_name,
            'price', t.calculated_price,
            'is_fuel', FALSE,
            'is_service_product', COALESCE(t.is_service_product, FALSE),
            'available_quantity', COALESCE(t.industry_available_quantity, 0.0),
            'color_code', t.color_code,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code,
            'inventory_account_id', t.inventory_account_id,
            'inventory_account_name', t.inventory_account_name,
            'inventory_account_code', t.inventory_account_code,
            'taxes', t.taxes,
            'tax_ids', t.tax_ids
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            pp.id,
            pp.name,
            pp.sku,
            pp.category_id,
            pc.name AS category_name,
            COALESCE(pp.price, 0.0) AS calculated_price,
            pp.is_service_product,
            pp.industry_available_quantity,
            pp.color_code,
            COALESCE(pc.income_account_id, pp.income_account_id) AS income_account_id,
            COALESCE(pc_inc.name, aa_inc.name) AS income_account_name,
            COALESCE(pc_inc.code, aa_inc.code) AS income_account_code,
            COALESCE(pc.expense_account_id, pp.expense_account_id) AS expense_account_id,
            COALESCE(pc_exp.name, aa_exp.name) AS expense_account_name,
            COALESCE(pc_exp.code, aa_exp.code) AS expense_account_code,
            COALESCE(pc.inventory_account_id, pp.inventory_account_id) AS inventory_account_id,
            COALESCE(pc_inv.name, aa_inv.name) AS inventory_account_name,
            COALESCE(pc_inv.code, aa_inv.code) AS inventory_account_code,
            COALESCE((
                SELECT jsonb_agg(jsonb_build_object('id', at.id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0)) ORDER BY at.id)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = pp.id
                  AND COALESCE(at.is_active, TRUE) = TRUE
                  AND (
                      v_tax_type IS NULL OR v_tax_type = ''
                      OR (v_tax_type IN ('sales', 'sales_tax', 'invoice', 'nvoce') AND (at.type_id = 1 OR tt.name ILIKE '%sales%'))
                      OR (v_tax_type IN ('purchase', 'purchase_tax', 'bill', 'bil') AND (at.type_id = 2 OR tt.name ILIKE '%purchase%'))
                  )
            ), '[]'::jsonb) AS taxes,
            COALESCE((
                SELECT jsonb_agg(tr.tax_id ORDER BY tr.tax_id)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = pp.id
                  AND COALESCE(at.is_active, TRUE) = TRUE
                  AND (
                      v_tax_type IS NULL OR v_tax_type = ''
                      OR (v_tax_type IN ('sales', 'sales_tax', 'invoice', 'nvoce') AND (at.type_id = 1 OR tt.name ILIKE '%sales%'))
                      OR (v_tax_type IN ('purchase', 'purchase_tax', 'bill', 'bil') AND (at.type_id = 2 OR tt.name ILIKE '%purchase%'))
                  )
            ), '[]'::jsonb) AS tax_ids
        FROM product_product pp
        LEFT JOIN product_category pc ON pc.id = pp.category_id
        LEFT JOIN account_account pc_inc ON pc_inc.id = pc.income_account_id
        LEFT JOIN account_account pc_exp ON pc_exp.id = pc.expense_account_id
        LEFT JOIN account_account pc_inv ON pc_inv.id = pc.inventory_account_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = pp.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = pp.expense_account_id
        LEFT JOIN account_account aa_inv ON aa_inv.id = pp.inventory_account_id
        WHERE COALESCE(pp.is_service_product, FALSE) = FALSE
          AND COALESCE(pp.is_fuel, FALSE) = FALSE
          AND COALESCE(pp.is_template, FALSE) = FALSE
          AND pp.industry_id = v_industry_id
          AND (v_branch_id IS NULL OR pp.branch_id IS NULL OR pp.branch_id = v_branch_id)
        ORDER BY pp.name ASC, pp.id ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;

-- ==========================================================
-- ADMIN TEMPLATE FUEL TYPES
-- ==========================================================

-- Create Fuel Type Template Procedure
DROP PROCEDURE IF EXISTS public.create_fuel_type_template;
CREATE OR REPLACE PROCEDURE public.create_fuel_type_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_color_code VARCHAR := COALESCE(NULLIF(TRIM(local_result ->> 'color_code'), ''), '#10b981');
    v_unit_id INT := (local_result ->> 'unit_id')::INT;
    v_is_cng BOOLEAN := COALESCE((local_result ->> 'is_cng')::BOOLEAN, FALSE);
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSON := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSON := (local_result -> 'purchase_tax_ids');
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF v_unit_id IS NULL OR v_unit_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'unit_id is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM fuel_units WHERE id = v_unit_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid unit_id: ' || v_unit_id::TEXT);
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    INSERT INTO product_product(name, is_fuel, is_cng, is_service_product, industry_id, color_code, unit_id, is_template, income_account_id, expense_account_id, inventory_account_id)
    VALUES (
        TRIM(v_name),
        TRUE,
        v_is_cng,
        FALSE,
        NULL,
        v_color_code,
        v_unit_id,
        TRUE,
        CASE WHEN v_income_account_id > 0 THEN v_income_account_id ELSE NULL END,
        CASE WHEN v_expense_account_id > 0 THEN v_expense_account_id ELSE NULL END,
        CASE WHEN v_inventory_account_id > 0 THEN v_inventory_account_id ELSE NULL END
    )
    RETURNING id INTO new_id;

    IF v_sales_tax_ids IS NOT NULL AND json_typeof(v_sales_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_sales_tax_ids)::INT;
    END IF;

    IF v_purchase_tax_ids IS NOT NULL AND json_typeof(v_purchase_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_purchase_tax_ids)::INT;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Fuel type template created successfully.'
    );
END;
$BODY$;

-- Update Fuel Type Template Procedure
DROP PROCEDURE IF EXISTS public.update_fuel_type_template;
CREATE OR REPLACE PROCEDURE public.update_fuel_type_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_color_code VARCHAR := (local_result ->> 'color_code')::VARCHAR;
    v_unit_id INT := (local_result ->> 'unit_id')::INT;
    v_is_cng BOOLEAN := (local_result ->> 'is_cng')::BOOLEAN;
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSONB := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSONB := (local_result -> 'purchase_tax_ids');
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF local_result ? 'unit_id' AND (v_unit_id IS NULL OR v_unit_id <= 0 OR NOT EXISTS (SELECT 1 FROM fuel_units WHERE id = v_unit_id)) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid unit_id: ' || COALESCE(v_unit_id::TEXT, 'null'));
        RETURN;
    END IF;

    IF local_result ? 'income_account_id' AND v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'expense_account_id' AND v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'inventory_account_id' AND v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    UPDATE product_product
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        color_code = CASE WHEN v_color_code IS NOT NULL AND TRIM(v_color_code) <> '' THEN TRIM(v_color_code) ELSE color_code END,
        unit_id = CASE WHEN local_result ? 'unit_id' THEN v_unit_id ELSE unit_id END,
        is_cng = CASE WHEN local_result ? 'is_cng' AND v_is_cng IS NOT NULL THEN v_is_cng ELSE is_cng END,
        income_account_id = CASE WHEN local_result ? 'income_account_id' THEN (CASE WHEN v_income_account_id <= 0 THEN NULL ELSE v_income_account_id END) ELSE income_account_id END,
        expense_account_id = CASE WHEN local_result ? 'expense_account_id' THEN (CASE WHEN v_expense_account_id <= 0 THEN NULL ELSE v_expense_account_id END) ELSE expense_account_id END,
        inventory_account_id = CASE WHEN local_result ? 'inventory_account_id' THEN (CASE WHEN v_inventory_account_id <= 0 THEN NULL ELSE v_inventory_account_id END) ELSE inventory_account_id END
    WHERE id = v_id AND COALESCE(is_fuel, FALSE) = TRUE AND is_template = TRUE;

    IF FOUND THEN
        IF local_result ? 'sales_tax_ids' THEN
            DELETE FROM product_tax_rel tr
            USING account_tax at
            LEFT JOIN account_tax_type tt ON tt.id = at.type_id
            WHERE tr.product_id = v_id
              AND tr.tax_id = at.id
              AND (at.type_id = 1 OR tt.name ILIKE '%sales%');

            IF jsonb_typeof(v_sales_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_sales_tax_ids)::INT;
            END IF;
        END IF;

        IF local_result ? 'purchase_tax_ids' THEN
            DELETE FROM product_tax_rel tr
            USING account_tax at
            LEFT JOIN account_tax_type tt ON tt.id = at.type_id
            WHERE tr.product_id = v_id
              AND tr.tax_id = at.id
              AND (at.type_id = 2 OR tt.name ILIKE '%purchase%');

            IF jsonb_typeof(v_purchase_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_purchase_tax_ids)::INT;
            END IF;
        END IF;

        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel type template updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false);
    END IF;
END;
$BODY$;


-- Delete Fuel Type Template Procedure
DROP PROCEDURE IF EXISTS public.delete_fuel_type_template;
CREATE OR REPLACE PROCEDURE public.delete_fuel_type_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Product ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM product_product WHERE id = v_id AND COALESCE(is_fuel, FALSE) = TRUE AND is_template = TRUE) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel type record not found.');
        RETURN;
    END IF;

    BEGIN
        BEGIN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
        DELETE FROM product_product WHERE id = v_id AND COALESCE(is_fuel, FALSE) = TRUE AND is_template = TRUE;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel type template deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel type record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Operation failed.');
    END;
END;
$BODY$;


-- Get Fuel Type Template List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_fuel_type_template_list;
CREATE OR REPLACE PROCEDURE public.get_fuel_type_template_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM product_product
    WHERE COALESCE(is_fuel, FALSE) = TRUE
      AND is_template = TRUE
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'is_cng', COALESCE(t.is_cng, FALSE),
            'color_code', COALESCE(t.color_code, '#10b981'),
            'unit_id', t.unit_id,
            'unit', t.unit,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code
        )
    ), '[]'::jsonb)

    INTO records
    FROM (
        SELECT product_product.id, product_product.name, product_product.is_fuel, COALESCE(product_product.is_cng, FALSE) AS is_cng, product_product.industry_id, product_product.color_code,
               product_product.unit_id,
               fu.name AS unit,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code
        FROM product_product
        LEFT JOIN fuel_units fu ON fu.id = product_product.unit_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        WHERE COALESCE(product_product.is_fuel, FALSE) = TRUE
          AND product_product.is_template = TRUE
          AND (search_word IS NULL OR product_product.name ILIKE '%' || search_word || '%')
        ORDER BY product_product.name ASC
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

-- Get Fuel Type Form Template Procedure
DROP PROCEDURE IF EXISTS public.get_fuel_type_form_template;
CREATE OR REPLACE PROCEDURE public.get_fuel_type_form_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    SELECT row_to_json(t) INTO result
    FROM (
        SELECT product_product.id, product_product.name, product_product.is_fuel, COALESCE(product_product.is_cng, FALSE) AS is_cng, product_product.industry_id, COALESCE(product_product.color_code, '#10b981') AS color_code,
               product_product.unit_id,
               fu.name AS unit,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product
        LEFT JOIN fuel_units fu ON fu.id = product_product.unit_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        WHERE product_product.id = v_id AND COALESCE(product_product.is_fuel, FALSE) = TRUE AND product_product.is_template = TRUE
    ) t;

    IF result IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false);
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', result);
    END IF;
END;
$BODY$;

-- ==========================================================
-- ADMIN TEMPLATE INDUSTRY PRODUCTS
-- ==========================================================

-- Create Industry Product Template Procedure
DROP PROCEDURE IF EXISTS public.create_industry_product_template;
CREATE OR REPLACE PROCEDURE public.create_industry_product_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_price FLOAT := COALESCE((local_result ->> 'price')::FLOAT, 0.0);
    v_qty FLOAT := COALESCE((local_result ->> 'available_quantity')::FLOAT, (local_result ->> 'industry_available_quantity')::FLOAT, 0.0);
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSON := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSON := (local_result -> 'purchase_tax_ids');
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    INSERT INTO product_product(name, price, industry_available_quantity, is_fuel, is_service_product, industry_id, is_template, income_account_id, expense_account_id, inventory_account_id)
    VALUES (
        TRIM(v_name),
        v_price,
        v_qty,
        FALSE,
        FALSE,
        NULL,
        TRUE,
        CASE WHEN v_income_account_id > 0 THEN v_income_account_id ELSE NULL END,
        CASE WHEN v_expense_account_id > 0 THEN v_expense_account_id ELSE NULL END,
        CASE WHEN v_inventory_account_id > 0 THEN v_inventory_account_id ELSE NULL END
    )
    RETURNING id INTO new_id;

    IF v_sales_tax_ids IS NOT NULL AND json_typeof(v_sales_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_sales_tax_ids)::INT;
    END IF;

    IF v_purchase_tax_ids IS NOT NULL AND json_typeof(v_purchase_tax_ids) = 'array' THEN
        INSERT INTO product_tax_rel(product_id, tax_id)
        SELECT new_id, json_array_elements_text(v_purchase_tax_ids)::INT;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Fuel station product template created successfully.'
    );
END;
$BODY$;

-- Update Industry Product Template Procedure
DROP PROCEDURE IF EXISTS public.update_industry_product_template;
CREATE OR REPLACE PROCEDURE public.update_industry_product_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_sku VARCHAR := NULLIF(TRIM(local_result ->> 'sku'), '');
    v_category_id INT := NULLIF((local_result ->> 'category_id')::INT, 0);
    v_price FLOAT := (local_result ->> 'price')::FLOAT;
    v_qty FLOAT := COALESCE((local_result ->> 'available_quantity')::FLOAT, (local_result ->> 'industry_available_quantity')::FLOAT);
    v_income_account_id INT := (local_result ->> 'income_account_id')::INT;
    v_expense_account_id INT := (local_result ->> 'expense_account_id')::INT;
    v_inventory_account_id INT := (local_result ->> 'inventory_account_id')::INT;
    v_sales_tax_ids JSONB := (local_result -> 'sales_tax_ids');
    v_purchase_tax_ids JSONB := (local_result -> 'purchase_tax_ids');
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    IF local_result ? 'income_account_id' AND v_income_account_id IS NOT NULL AND v_income_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid income_account_id: ' || v_income_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'expense_account_id' AND v_expense_account_id IS NOT NULL AND v_expense_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid expense_account_id: ' || v_expense_account_id::TEXT);
        RETURN;
    END IF;

    IF local_result ? 'inventory_account_id' AND v_inventory_account_id IS NOT NULL AND v_inventory_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid inventory_account_id: ' || v_inventory_account_id::TEXT);
        RETURN;
    END IF;

    UPDATE product_product
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        sku = CASE WHEN local_result ? 'sku' THEN v_sku ELSE sku END,
        category_id = CASE WHEN local_result ? 'category_id' THEN v_category_id ELSE category_id END,
        price = CASE WHEN v_price IS NOT NULL THEN v_price ELSE price END,
        industry_available_quantity = CASE WHEN v_qty IS NOT NULL THEN v_qty ELSE industry_available_quantity END,
        income_account_id = CASE WHEN local_result ? 'income_account_id' THEN (CASE WHEN v_income_account_id <= 0 THEN NULL ELSE v_income_account_id END) ELSE income_account_id END,
        expense_account_id = CASE WHEN local_result ? 'expense_account_id' THEN (CASE WHEN v_expense_account_id <= 0 THEN NULL ELSE v_expense_account_id END) ELSE expense_account_id END,
        inventory_account_id = CASE WHEN local_result ? 'inventory_account_id' THEN (CASE WHEN v_inventory_account_id <= 0 THEN NULL ELSE v_inventory_account_id END) ELSE inventory_account_id END
    WHERE id = v_id AND COALESCE(is_fuel, FALSE) = FALSE AND COALESCE(is_service_product, FALSE) = FALSE AND is_template = TRUE;

    IF FOUND THEN
        IF local_result ? 'sales_tax_ids' THEN
            DELETE FROM product_tax_rel tr
            USING account_tax at
            LEFT JOIN account_tax_type tt ON tt.id = at.type_id
            WHERE tr.product_id = v_id
              AND tr.tax_id = at.id
              AND (at.type_id = 1 OR tt.name ILIKE '%sales%');

            IF jsonb_typeof(v_sales_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_sales_tax_ids)::INT;
            END IF;
        END IF;

        IF local_result ? 'purchase_tax_ids' THEN
            DELETE FROM product_tax_rel tr
            USING account_tax at
            LEFT JOIN account_tax_type tt ON tt.id = at.type_id
            WHERE tr.product_id = v_id
              AND tr.tax_id = at.id
              AND (at.type_id = 2 OR tt.name ILIKE '%purchase%');

            IF jsonb_typeof(v_purchase_tax_ids) = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT v_id, jsonb_array_elements_text(v_purchase_tax_ids)::INT;
            END IF;
        END IF;

        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel station product template updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false);
    END IF;
END;
$BODY$;

-- Delete Industry Product Template Procedure
DROP PROCEDURE IF EXISTS public.delete_industry_product_template;
CREATE OR REPLACE PROCEDURE public.delete_industry_product_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Product ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM product_product
        WHERE id = v_id
          AND COALESCE(is_fuel, FALSE) = FALSE
          AND COALESCE(is_service_product, FALSE) = FALSE
          AND is_template = TRUE
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station product template record not found.');
        RETURN;
    END IF;

    BEGIN
        BEGIN
            DELETE FROM product_tax_rel WHERE product_id = v_id;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
        DELETE FROM product_product
        WHERE id = v_id
          AND COALESCE(is_fuel, FALSE) = FALSE
          AND COALESCE(is_service_product, FALSE) = FALSE
          AND is_template = TRUE;

        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Fuel station product template deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station product template record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Operation failed.');
    END;
END;
$BODY$;

-- Get Industry Product Form Template Procedure
DROP PROCEDURE IF EXISTS public.get_industry_product_form_template;
CREATE OR REPLACE PROCEDURE public.get_industry_product_form_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false);
        RETURN;
    END IF;

    SELECT row_to_json(t) INTO result
    FROM (
        SELECT product_product.id, product_product.name, product_product.price, product_product.industry_available_quantity, product_product.industry_id,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(json_agg(json_build_object('id', tr.tax_id, 'name', at.name, 'percentage', at.percentage, 'type_id', at.type_id, 'type_name', tt.name, 'is_vat', COALESCE(at.is_vat, false), 'min_unit_tax', COALESCE(at.min_unit_tax, 0.0))), '[]'::json)
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_taxes,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON at.type_id = tt.id
                WHERE tr.product_id = product_product.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        WHERE product_product.id = v_id AND COALESCE(product_product.is_fuel, FALSE) = FALSE AND COALESCE(product_product.is_service_product, FALSE) = FALSE AND product_product.is_template = TRUE
    ) t;

    IF result IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false);
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', result);
    END IF;
END;
$BODY$;

-- Get Industry Product Template List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_product_template_list;
CREATE OR REPLACE PROCEDURE public.get_industry_product_template_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM product_product
    WHERE COALESCE(is_fuel, FALSE) = FALSE
      AND COALESCE(is_service_product, FALSE) = FALSE
      AND is_template = TRUE
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'sku', t.sku,
            'category_id', t.category_id,
            'category_name', t.category_name,
            'price', t.price,
            'quantity', t.industry_available_quantity,
            'income_account_id', t.income_account_id,
            'income_account_name', t.income_account_name,
            'income_account_code', t.income_account_code,
            'expense_account_id', t.expense_account_id,
            'expense_account_name', t.expense_account_name,
            'expense_account_code', t.expense_account_code
        )
    ), '[]'::jsonb)

    INTO records
    FROM (
        SELECT product_product.id, product_product.name, product_product.sku,
               product_product.category_id, pc.name AS category_name, product_product.price, product_product.industry_available_quantity, product_product.industry_id,
               product_product.income_account_id,
               aa_inc.name AS income_account_name,
               aa_inc.code AS income_account_code,
               product_product.expense_account_id,
               aa_exp.name AS expense_account_name,
               aa_exp.code AS expense_account_code
        FROM product_product
        LEFT JOIN product_category pc ON pc.id = product_product.category_id
        LEFT JOIN account_account aa_inc ON aa_inc.id = product_product.income_account_id
        LEFT JOIN account_account aa_exp ON aa_exp.id = product_product.expense_account_id
        WHERE COALESCE(product_product.is_fuel, FALSE) = FALSE
          AND COALESCE(product_product.is_service_product, FALSE) = FALSE
          AND product_product.is_template = TRUE
          AND (search_word IS NULL OR product_product.name ILIKE '%' || search_word || '%')
        ORDER BY product_product.name ASC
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
