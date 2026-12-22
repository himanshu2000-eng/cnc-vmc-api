-- 1. Create Subscription Line
DROP PROCEDURE IF EXISTS public.create_subscription_line;
CREATE OR REPLACE PROCEDURE public.create_subscription_line(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_subscriptions_id INT := (local_result->>'subscriptions_id')::INT;
    v_product_id INT := (local_result->>'product_id')::INT;
    v_quantity FLOAT := COALESCE((local_result->>'quantity')::FLOAT, 1.0);
    v_price FLOAT := COALESCE((local_result->>'price')::FLOAT, 0.0);
    v_tax_pct FLOAT := 0.0;
    v_untaxed FLOAT;
    v_tax_amt FLOAT;
    v_subtotal FLOAT;
    new_id INT;
    v_tax_included BOOLEAN;
BEGIN
    IF v_subscriptions_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription ID (subscriptions_id) is required.'
        );
        RETURN;
    END IF;

    SELECT tax_included INTO v_tax_included FROM subscriptions WHERE id = v_subscriptions_id;
    IF v_tax_included IS NULL AND NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_subscriptions_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription record not found.'
        );
        RETURN;
    END IF;
    v_tax_included := COALESCE(v_tax_included, TRUE);

    -- Calculate tax percentage and single tax_id
    IF local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
        SELECT COALESCE(SUM(percentage), 0.0)
        INTO v_tax_pct
        FROM account_tax
        WHERE id IN (
            SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT
        );
    ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
        SELECT COALESCE(percentage, 0.0) INTO v_tax_pct FROM account_tax WHERE id = (local_result->>'tax_id')::INT;
    END IF;

    IF v_tax_included THEN
        v_subtotal := v_quantity * v_price;
        IF v_tax_pct > 0.0 THEN
            v_untaxed := ROUND((v_subtotal / (1.0 + (v_tax_pct / 100.0)))::numeric, 2)::FLOAT;
            v_tax_amt := v_subtotal - v_untaxed;
        ELSE
            v_untaxed := v_subtotal;
            v_tax_amt := 0.0;
        END IF;
    ELSE
        v_untaxed := v_quantity * v_price;
        v_tax_amt := ROUND((v_untaxed * (v_tax_pct / 100.0))::numeric, 2)::FLOAT;
        v_subtotal := v_untaxed + v_tax_amt;
    END IF;

    INSERT INTO subscriptions_line (
        subscriptions_id,
        product_id,
        quantity,
        price,
        untaxed_amount,
        tax_amount,
        subtotal
    ) VALUES (
        v_subscriptions_id,
        v_product_id,
        v_quantity,
        v_price,
        v_untaxed,
        v_tax_amt,
        v_subtotal
    ) RETURNING id INTO new_id;

    -- Insert into account_tax_rel
    IF local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
        INSERT INTO account_tax_rel (tax_id, subscription_line_id)
        SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT, new_id;
    ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
        INSERT INTO account_tax_rel (tax_id, subscription_line_id)
        VALUES ((local_result->>'tax_id')::INT, new_id);
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Subscription line created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


-- 2. Get Subscription Line List
DROP PROCEDURE IF EXISTS public.get_subscription_line_list;
CREATE OR REPLACE PROCEDURE public.get_subscription_line_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_subscriptions_id INT := (local_result->>'subscriptions_id')::INT;
    v_product_id INT := (local_result->>'product_id')::INT;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(sl.id)
    INTO v_total_records
    FROM subscriptions_line sl
    WHERE (v_id IS NULL OR sl.id = v_id)
      AND (v_subscriptions_id IS NULL OR sl.subscriptions_id = v_subscriptions_id)
      AND (v_product_id IS NULL OR sl.product_id = v_product_id);

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            sl.id,
            sl.subscriptions_id,
            sub.name AS subscription_name,
            sl.product_id,
            p.name AS product_name,
            sl.quantity,
            sl.price,
            COALESCE(tax_rel.tax_ids, '[]'::jsonb) AS tax_ids,
            COALESCE(tax_rel.taxes, '[]'::jsonb) AS taxes,
            tax_rel.tax_names AS tax_name,
            COALESCE(tax_rel.total_pct, 0.0) AS tax_percentage,
            sl.untaxed_amount,
            sl.tax_amount,
            sl.subtotal
        FROM subscriptions_line sl
        LEFT JOIN subscriptions sub ON sub.id = sl.subscriptions_id
        LEFT JOIN product_product p ON p.id = sl.product_id
        LEFT JOIN (
            SELECT
                rel.subscription_line_id,
                jsonb_agg(rel.tax_id) AS tax_ids,
                string_agg(at.name, ', ') AS tax_names,
                SUM(COALESCE(at.percentage, 0.0)) AS total_pct,
                jsonb_agg(jsonb_build_object(
                    'id', at.id,
                    'name', at.name,
                    'percentage', at.percentage,
                    'is_vat', COALESCE(at.is_vat, false),
                    'min_unit_tax', COALESCE(at.min_unit_tax, 0.0)
                )) AS taxes
            FROM account_tax_rel rel
            JOIN account_tax at ON at.id = rel.tax_id
            WHERE rel.subscription_line_id IS NOT NULL
            GROUP BY rel.subscription_line_id
        ) tax_rel ON tax_rel.subscription_line_id = sl.id
        WHERE (v_id IS NULL OR sl.id = v_id)
          AND (v_subscriptions_id IS NULL OR sl.subscriptions_id = v_subscriptions_id)
          AND (v_product_id IS NULL OR sl.product_id = v_product_id)
        ORDER BY sl.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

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


-- 3. Get Subscription Line Form
DROP PROCEDURE IF EXISTS public.get_subscription_line_form;
CREATE OR REPLACE PROCEDURE public.get_subscription_line_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'rec_id')::INT;
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription line ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            sl.id,
            sl.subscriptions_id,
            sub.name AS subscription_name,
            sl.product_id,
            p.name AS product_name,
            sl.quantity,
            sl.price,
            COALESCE(tax_rel.tax_ids, '[]'::jsonb) AS tax_ids,
            COALESCE(tax_rel.taxes, '[]'::jsonb) AS taxes,
            tax_rel.tax_names AS tax_name,
            COALESCE(tax_rel.total_pct, 0.0) AS tax_percentage,
            sl.untaxed_amount,
            sl.tax_amount,
            sl.subtotal
        FROM subscriptions_line sl
        LEFT JOIN subscriptions sub ON sub.id = sl.subscriptions_id
        LEFT JOIN product_product p ON p.id = sl.product_id
        LEFT JOIN (
            SELECT
                rel.subscription_line_id,
                jsonb_agg(rel.tax_id) AS tax_ids,
                string_agg(at.name, ', ') AS tax_names,
                SUM(COALESCE(at.percentage, 0.0)) AS total_pct,
                jsonb_agg(jsonb_build_object(
                    'id', at.id,
                    'name', at.name,
                    'percentage', at.percentage,
                    'is_vat', COALESCE(at.is_vat, false),
                    'min_unit_tax', COALESCE(at.min_unit_tax, 0.0)
                )) AS taxes
            FROM account_tax_rel rel
            JOIN account_tax at ON at.id = rel.tax_id
            WHERE rel.subscription_line_id IS NOT NULL
            GROUP BY rel.subscription_line_id
        ) tax_rel ON tax_rel.subscription_line_id = sl.id
        WHERE sl.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription line record not found.');
    END IF;
END;
$BODY$;


-- 4. Update Subscription Line
DROP PROCEDURE IF EXISTS public.update_subscription_line;
CREATE OR REPLACE PROCEDURE public.update_subscription_line(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_subscriptions_id INT := (local_result->>'subscriptions_id')::INT;
    v_product_id INT := (local_result->>'product_id')::INT;
    v_quantity FLOAT := (local_result->>'quantity')::FLOAT;
    v_price FLOAT := (local_result->>'price')::FLOAT;
    v_tax_pct FLOAT := 0.0;
    v_untaxed FLOAT;
    v_tax_amt FLOAT;
    v_subtotal FLOAT;
    v_tax_included BOOLEAN;

    cur_sub_id INT;
    cur_prod_id INT;
    cur_qty FLOAT;
    cur_price FLOAT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription line ID is required.'
        );
        RETURN;
    END IF;

    SELECT subscriptions_id, product_id, quantity, price
    INTO cur_sub_id, cur_prod_id, cur_qty, cur_price
    FROM subscriptions_line
    WHERE id = v_id;

    IF cur_sub_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription line record not found.'
        );
        RETURN;
    END IF;

    v_subscriptions_id := COALESCE(v_subscriptions_id, cur_sub_id);
    v_product_id := COALESCE(v_product_id, cur_prod_id);
    v_quantity := COALESCE(v_quantity, cur_qty, 1.0);
    v_price := COALESCE(v_price, cur_price, 0.0);

    -- Calculate tax
    IF local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
        SELECT COALESCE(SUM(percentage), 0.0)
        INTO v_tax_pct
        FROM account_tax
        WHERE id IN (
            SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT
        );
    ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
        SELECT COALESCE(percentage, 0.0) INTO v_tax_pct FROM account_tax WHERE id = (local_result->>'tax_id')::INT;
    ELSIF local_result ? 'tax_id' OR local_result ? 'tax_ids' THEN
        v_tax_pct := 0.0;
    ELSE
        -- keep current tax
        SELECT COALESCE(SUM(at.percentage), 0.0) INTO v_tax_pct
        FROM account_tax_rel rel
        JOIN account_tax at ON at.id = rel.tax_id
        WHERE rel.subscription_line_id = v_id;
    END IF;

    v_untaxed := v_quantity * v_price;

    SELECT tax_included INTO v_tax_included FROM subscriptions WHERE id = v_subscriptions_id;
    v_tax_included := COALESCE(v_tax_included, TRUE);

    IF v_tax_included THEN
        v_subtotal := v_quantity * v_price;
        IF v_tax_pct > 0.0 THEN
            v_untaxed := ROUND((v_subtotal / (1.0 + (v_tax_pct / 100.0)))::numeric, 2)::FLOAT;
            v_tax_amt := v_subtotal - v_untaxed;
        ELSE
            v_untaxed := v_subtotal;
            v_tax_amt := 0.0;
        END IF;
    ELSE
        v_untaxed := v_quantity * v_price;
        v_tax_amt := ROUND((v_untaxed * (v_tax_pct / 100.0))::numeric, 2)::FLOAT;
        v_subtotal := v_untaxed + v_tax_amt;
    END IF;

    UPDATE subscriptions_line
    SET subscriptions_id = v_subscriptions_id,
        product_id = v_product_id,
        quantity = v_quantity,
        price = v_price,
        untaxed_amount = v_untaxed,
        tax_amount = v_tax_amt,
        subtotal = v_subtotal
    WHERE id = v_id;

    -- Update account_tax_rel if tax parameters passed
    IF (local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array') OR (local_result ? 'tax_id') THEN
        DELETE FROM account_tax_rel WHERE subscription_line_id = v_id;

        IF local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
            INSERT INTO account_tax_rel (tax_id, subscription_line_id)
            SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT, v_id;
        ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
            INSERT INTO account_tax_rel (tax_id, subscription_line_id)
            VALUES ((local_result->>'tax_id')::INT, v_id);
        END IF;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Subscription line updated successfully.'
    );
END;
$BODY$;


-- 5. Delete Subscription Line
DROP PROCEDURE IF EXISTS public.delete_subscription_line;
CREATE OR REPLACE PROCEDURE public.delete_subscription_line(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'rec_id')::INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription line ID is required.'
        );
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_tax_rel WHERE subscription_line_id = v_id;
        DELETE FROM subscriptions_line WHERE id = v_id;

        IF FOUND THEN
            result := jsonb_build_object(
                'code', 0,
                'status', true,
                'message', 'Subscription line deleted successfully.'
            );
        ELSE
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Subscription line record not found.'
            );
        END IF;

    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot delete subscription line because it is referenced in another table.'
        );
    END;
END;
$BODY$;
