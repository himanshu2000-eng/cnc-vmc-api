-- Stored procedures for product_category (with category-level accounting accounts)

CREATE OR REPLACE PROCEDURE public.create_product_category(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    v_parent_id INT := NULLIF((local_result ->> 'parent_id')::INT, 0);
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_code VARCHAR := NULLIF(TRIM(local_result ->> 'code'), '');
    v_income_account_id INT := NULLIF((local_result ->> 'income_account_id')::INT, 0);
    v_expense_account_id INT := NULLIF((local_result ->> 'expense_account_id')::INT, 0);
    v_inventory_account_id INT := NULLIF((local_result ->> 'inventory_account_id')::INT, 0);
    v_active BOOLEAN := COALESCE((local_result ->> 'active')::BOOLEAN, TRUE);
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_new_id INT;
BEGIN
    IF v_industry_id IS NULL THEN
        result := json_build_object('success', false, 'message', 'Industry is required.');
        RETURN;
    END IF;

    IF v_name IS NULL THEN
        result := json_build_object('success', false, 'message', 'Category name is required.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM product_category
        WHERE industry_id = v_industry_id
          AND (v_branch_id IS NULL OR branch_id IS NULL OR branch_id = v_branch_id)
          AND COALESCE(is_deleted, FALSE) = FALSE
          AND LOWER(TRIM(name)) = LOWER(v_name)
    ) THEN
        result := json_build_object('success', false, 'message', 'Product category with this name already exists.');
        RETURN;
    END IF;

    IF v_income_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_income_account_id) THEN
        result := json_build_object('success', false, 'message', 'Invalid income account.');
        RETURN;
    END IF;

    IF v_expense_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_expense_account_id) THEN
        result := json_build_object('success', false, 'message', 'Invalid expense account.');
        RETURN;
    END IF;

    IF v_inventory_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_inventory_account_id) THEN
        result := json_build_object('success', false, 'message', 'Invalid inventory account.');
        RETURN;
    END IF;

    INSERT INTO product_category (
        industry_id, branch_id, parent_id, name, code,
        income_account_id, expense_account_id, inventory_account_id,
        active, is_deleted, create_uid, create_date, write_uid, write_date
    ) VALUES (
        v_industry_id, v_branch_id, v_parent_id, v_name, v_code,
        v_income_account_id, v_expense_account_id, v_inventory_account_id,
        v_active, FALSE, v_user_id, NOW(), v_user_id, NOW()
    ) RETURNING id INTO v_new_id;

    result := json_build_object('success', true, 'id', v_new_id, 'message', 'Product category created successfully.');
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.get_product_category_list(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_branch_id INT := NULLIF((local_result ->> 'branch_id')::INT, 0);
    v_search VARCHAR := NULLIF(TRIM(local_result ->> 'search'), '');
    v_categories JSONB;
BEGIN
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::jsonb)
    INTO v_categories
    FROM (
        SELECT
            pc.id,
            pc.industry_id,
            pc.branch_id,
            pc.parent_id,
            parent_pc.name AS parent_name,
            pc.name,
            pc.code,
            pc.income_account_id,
            inc.name AS income_account_name,
            inc.code AS income_account_code,
            pc.expense_account_id,
            exp.name AS expense_account_name,
            exp.code AS expense_account_code,
            pc.inventory_account_id,
            inv.name AS inventory_account_name,
            inv.code AS inventory_account_code,
            COALESCE(pc.active, TRUE) AS active,
            pc.create_date
        FROM product_category pc
        LEFT JOIN product_category parent_pc ON parent_pc.id = pc.parent_id
        LEFT JOIN account_account inc ON inc.id = pc.income_account_id
        LEFT JOIN account_account exp ON exp.id = pc.expense_account_id
        LEFT JOIN account_account inv ON inv.id = pc.inventory_account_id
        WHERE COALESCE(pc.is_deleted, FALSE) = FALSE
          AND pc.industry_id = v_industry_id
          AND (v_branch_id IS NULL OR pc.branch_id IS NULL OR pc.branch_id = v_branch_id)
          AND (
              v_search IS NULL
              OR LOWER(pc.name) LIKE '%' || LOWER(v_search) || '%'
              OR LOWER(COALESCE(pc.code, '')) LIKE '%' || LOWER(v_search) || '%'
          )
        ORDER BY pc.id DESC
    ) t;

    result := json_build_object('categories', v_categories);
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.get_product_category_form(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF((local_result ->> 'id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_category JSONB;
BEGIN
    SELECT row_to_json(t)::JSONB
    INTO v_category
    FROM (
        SELECT
            pc.id,
            pc.industry_id,
            pc.branch_id,
            pc.parent_id,
            pc.name,
            pc.code,
            pc.income_account_id,
            inc.name AS income_account_name,
            pc.expense_account_id,
            exp.name AS expense_account_name,
            pc.inventory_account_id,
            inv.name AS inventory_account_name,
            COALESCE(pc.active, TRUE) AS active
        FROM product_category pc
        LEFT JOIN account_account inc ON inc.id = pc.income_account_id
        LEFT JOIN account_account exp ON exp.id = pc.expense_account_id
        LEFT JOIN account_account inv ON inv.id = pc.inventory_account_id
        WHERE pc.id = v_id
          AND pc.industry_id = v_industry_id
          AND COALESCE(pc.is_deleted, FALSE) = FALSE
        LIMIT 1
    ) t;

    IF v_category IS NULL THEN
        result := json_build_object('success', false, 'message', 'Product category not found.');
        RETURN;
    END IF;

    result := json_build_object('success', true, 'category', v_category);
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.update_product_category(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF((local_result ->> 'id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_income_account_id INT := NULLIF((local_result ->> 'income_account_id')::INT, 0);
    v_expense_account_id INT := NULLIF((local_result ->> 'expense_account_id')::INT, 0);
    v_inventory_account_id INT := NULLIF((local_result ->> 'inventory_account_id')::INT, 0);
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM product_category
        WHERE id = v_id AND industry_id = v_industry_id AND COALESCE(is_deleted, FALSE) = FALSE
    ) THEN
        result := json_build_object('success', false, 'message', 'Product category not found.');
        RETURN;
    END IF;

    IF v_name IS NOT NULL AND EXISTS (
        SELECT 1 FROM product_category
        WHERE industry_id = v_industry_id AND id != v_id AND COALESCE(is_deleted, FALSE) = FALSE
          AND LOWER(TRIM(name)) = LOWER(v_name)
    ) THEN
        result := json_build_object('success', false, 'message', 'Another category with this name already exists.');
        RETURN;
    END IF;

    UPDATE product_category
    SET
        name = COALESCE(v_name, name),
        code = CASE WHEN local_result ? 'code' THEN NULLIF(TRIM(local_result ->> 'code'), '') ELSE code END,
        parent_id = CASE WHEN local_result ? 'parent_id' THEN NULLIF((local_result ->> 'parent_id')::INT, 0) ELSE parent_id END,
        income_account_id = CASE WHEN local_result ? 'income_account_id' THEN v_income_account_id ELSE income_account_id END,
        expense_account_id = CASE WHEN local_result ? 'expense_account_id' THEN v_expense_account_id ELSE expense_account_id END,
        inventory_account_id = CASE WHEN local_result ? 'inventory_account_id' THEN v_inventory_account_id ELSE inventory_account_id END,
        active = COALESCE((local_result ->> 'active')::BOOLEAN, active),
        write_uid = v_user_id,
        write_date = NOW()
    WHERE id = v_id;

    result := json_build_object('success', true, 'message', 'Product category updated successfully.');
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.delete_product_category(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF((local_result ->> 'id')::INT, 0);
    v_industry_id INT := NULLIF((local_result ->> 'industry_id')::INT, 0);
    v_user_id INT := NULLIF((local_result ->> 'user_id')::INT, 0);
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM product_category
        WHERE id = v_id AND industry_id = v_industry_id AND COALESCE(is_deleted, FALSE) = FALSE
    ) THEN
        result := json_build_object('success', false, 'message', 'Product category not found.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM product_product WHERE category_id = v_id) THEN
        result := json_build_object('success', false, 'message', 'Cannot delete category that is linked to products.');
        RETURN;
    END IF;

    UPDATE product_category
    SET is_deleted = TRUE, active = FALSE, write_uid = v_user_id, write_date = NOW()
    WHERE id = v_id;

    result := json_build_object('success', true, 'message', 'Product category deleted successfully.');
END;
$BODY$;
