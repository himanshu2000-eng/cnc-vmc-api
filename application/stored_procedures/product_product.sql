-- Subscription Plans / System Products Stored Procedures

CREATE OR REPLACE PROCEDURE public.create_system_product(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_name TEXT := NULLIF(TRIM(result->>'name'), '');
    v_price FLOAT := COALESCE((result->>'price')::FLOAT, 0.0);
    v_billing_cycle TEXT := COALESCE(NULLIF(LOWER(TRIM(result->>'billing_cycle')), ''), 'monthly');
    v_max_users INT := (result->>'max_users')::INT;
    v_description TEXT := NULLIF(TRIM(result->>'description'), '');
    v_is_active BOOLEAN := COALESCE((result->>'is_active')::BOOLEAN, TRUE);
    v_new_id INT;
BEGIN
    IF v_name IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Plan name is required.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM product_product WHERE LOWER(TRIM(name)) = LOWER(v_name) AND is_service_product = TRUE) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription plan with this name already exists.');
        RETURN;
    END IF;

    INSERT INTO product_product (name, is_service_product, price, billing_cycle, max_users, description, is_active, is_template)
    VALUES (v_name, TRUE, v_price, v_billing_cycle, v_max_users, v_description, v_is_active, FALSE)
    RETURNING id INTO v_new_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_new_id, 'message', 'Subscription plan created successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.update_system_product(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_name TEXT := NULLIF(TRIM(result->>'name'), '');
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM product_product WHERE id = v_id AND is_service_product = TRUE) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription plan not found.');
        RETURN;
    END IF;

    UPDATE product_product
    SET
        name = COALESCE(v_name, name),
        price = COALESCE((result->>'price')::FLOAT, price),
        billing_cycle = COALESCE(NULLIF(LOWER(TRIM(result->>'billing_cycle')), ''), billing_cycle),
        max_users = COALESCE((result->>'max_users')::INT, max_users),
        description = CASE WHEN result::jsonb ? 'description' THEN NULLIF(TRIM(result->>'description'), '') ELSE description END,
        is_active = COALESCE((result->>'is_active')::BOOLEAN, is_active)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Subscription plan updated successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.delete_system_product(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM product_product WHERE id = v_id AND is_service_product = TRUE) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription plan not found.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM subscriptions_line WHERE product_id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Cannot delete plan referenced by subscriptions.');
        RETURN;
    END IF;

    DELETE FROM product_product WHERE id = v_id;
    result := json_build_object('code', 0, 'status', TRUE, 'message', 'Subscription plan deleted successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_system_product_form(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_rec JSON;
BEGIN
    SELECT json_build_object(
        'id', id,
        'name', name,
        'price', COALESCE(price, 0.0),
        'billing_cycle', billing_cycle,
        'max_users', max_users,
        'description', description,
        'is_active', COALESCE(is_active, TRUE)
    )
    INTO v_rec
    FROM product_product
    WHERE id = v_id AND is_service_product = TRUE;

    IF v_rec IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription plan not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_rec);
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_system_product_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_column TEXT := NULLIF(TRIM(result->>'column'), '');
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_total INT;
    v_records JSON;
BEGIN
    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', id,
            'name', name,
            'price', COALESCE(price, 0.0),
            'billing_cycle', billing_cycle,
            'max_users', max_users,
            'description', description,
            'is_active', COALESCE(is_active, TRUE)
        ) AS row_data
        FROM product_product
        WHERE is_service_product = TRUE
          AND (
              v_search IS NULL OR (
                  (v_column = 'name' AND name ILIKE '%' || v_search || '%') OR
                  (v_column = 'billing_cycle' AND billing_cycle ILIKE '%' || v_search || '%') OR
                  (v_column IS NULL AND name ILIKE '%' || v_search || '%')
              )
          )
        ORDER BY id DESC
    ) sub;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_service_product_dropdown_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', id, 'name', name, 'price', COALESCE(price, 0.0), 'billing_cycle', billing_cycle) ORDER BY name), '[]'::json)
    INTO v_records
    FROM product_product
    WHERE is_service_product = TRUE AND COALESCE(is_active, TRUE) = TRUE;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;
