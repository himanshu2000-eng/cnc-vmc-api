-- Subscription Line Stored Procedures

CREATE OR REPLACE PROCEDURE public.create_subscription_line(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_sub_id INT := (result->>'subscriptions_id')::INT;
    v_prod_id INT := (result->>'product_id')::INT;
    v_qty FLOAT := COALESCE((result->>'quantity')::FLOAT, 1.0);
    v_price FLOAT := COALESCE((result->>'price')::FLOAT, 0.0);
    v_tax FLOAT := COALESCE((result->>'tax_amount')::FLOAT, 0.0);
    v_untaxed FLOAT := v_qty * v_price;
    v_subtotal FLOAT := v_untaxed + v_tax;
    v_new_id INT;
BEGIN
    IF v_sub_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_sub_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Valid subscriptions_id is required.');
        RETURN;
    END IF;

    INSERT INTO subscriptions_line (subscriptions_id, product_id, quantity, price, untaxed_amount, tax_amount, subtotal)
    VALUES (v_sub_id, v_prod_id, v_qty, v_price, v_untaxed, v_tax, v_subtotal)
    RETURNING id INTO v_new_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_new_id, 'message', 'Subscription line created successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.update_subscription_line(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_qty FLOAT;
    v_price FLOAT;
    v_tax FLOAT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions_line WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription line not found.');
        RETURN;
    END IF;

    SELECT
        COALESCE((result->>'quantity')::FLOAT, quantity),
        COALESCE((result->>'price')::FLOAT, price),
        COALESCE((result->>'tax_amount')::FLOAT, tax_amount)
    INTO v_qty, v_price, v_tax
    FROM subscriptions_line WHERE id = v_id;

    UPDATE subscriptions_line
    SET
        product_id = COALESCE((result->>'product_id')::INT, product_id),
        quantity = v_qty,
        price = v_price,
        untaxed_amount = v_qty * v_price,
        tax_amount = v_tax,
        subtotal = (v_qty * v_price) + v_tax
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Subscription line updated successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_line_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_sub_id INT := (result->>'subscriptions_id')::INT;
    v_total INT;
    v_records JSON;
BEGIN
    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', sl.id,
            'subscriptions_id', sl.subscriptions_id,
            'product_id', sl.product_id,
            'product_name', p.name,
            'quantity', sl.quantity,
            'price', sl.price,
            'untaxed_amount', sl.untaxed_amount,
            'tax_amount', sl.tax_amount,
            'subtotal', sl.subtotal
        ) AS row_data
        FROM subscriptions_line sl
        LEFT JOIN product_product p ON p.id = sl.product_id
        WHERE v_sub_id IS NULL OR sl.subscriptions_id = v_sub_id
        ORDER BY sl.id DESC
    ) sub;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_line_form(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_rec JSON;
BEGIN
    SELECT json_build_object(
        'id', sl.id,
        'subscriptions_id', sl.subscriptions_id,
        'product_id', sl.product_id,
        'product_name', p.name,
        'quantity', sl.quantity,
        'price', sl.price,
        'untaxed_amount', sl.untaxed_amount,
        'tax_amount', sl.tax_amount,
        'subtotal', sl.subtotal
    )
    INTO v_rec
    FROM subscriptions_line sl
    LEFT JOIN product_product p ON p.id = sl.product_id
    WHERE sl.id = v_id;

    IF v_rec IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription line not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_rec);
END;
$$;


CREATE OR REPLACE PROCEDURE public.delete_subscription_line(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions_line WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription line not found.');
        RETURN;
    END IF;

    DELETE FROM subscriptions_line WHERE id = v_id;
    result := json_build_object('code', 0, 'status', TRUE, 'message', 'Subscription line deleted successfully.');
END;
$$;

