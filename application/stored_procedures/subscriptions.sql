ALTER TABLE public.subscriptions
    ADD COLUMN IF NOT EXISTS enable_chat BOOLEAN DEFAULT FALSE;

DROP PROCEDURE IF EXISTS public.create_subscription;
CREATE OR REPLACE PROCEDURE public.create_subscription(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR;
    v_status_id INT;
    v_auto_renew BOOLEAN := COALESCE((local_result->>'auto_renew')::BOOLEAN, false);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_start_date DATE := (local_result->>'start_date')::DATE;
    v_end_date DATE := (local_result->>'end_date')::DATE;
    v_is_invoice_cancelled BOOLEAN := COALESCE((local_result->>'is_invoice_cancelled')::BOOLEAN, false);
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_tax_included BOOLEAN := COALESCE((local_result->>'tax_included')::BOOLEAN, TRUE);
    v_lines JSONB := (local_result->'lines')::JSONB;
    l_elem JSONB;
    l_product_id INT;
    l_quantity FLOAT;
    l_price FLOAT;
    l_tax_id INT;
    l_tax_pct FLOAT;
    l_untaxed FLOAT;
    l_tax_amt FLOAT;
    l_subtotal FLOAT;
    new_id INT;
    new_line_id INT;
    v_year VARCHAR(4);
    v_next_number INT;
BEGIN

    /*
     * Generate subscription name:
     *
     * SUB + YEAR + 5 digit number
     *
     * Example:
     * SUB202600001
     * SUB202600002
     */

    v_year := TO_CHAR(CURRENT_DATE, 'YYYY');

    /*
     * Prevent two concurrent transactions from generating
     * the same subscription number.
     */
    PERFORM pg_advisory_xact_lock(
        hashtext('subscription_number_' || v_year)
    );

    /*
     * Get the next number for the current year.
     *
     * SUB202600001
     * SUB202600002
     * etc.
     */
    SELECT COALESCE(
        MAX(
            RIGHT(name, 5)::INT
        ),
        0
    ) + 1
    INTO v_next_number
    FROM subscriptions
    WHERE name LIKE 'SUB/' || v_year || '/%'
      AND RIGHT(name, 5) ~ '^[0-9]{5}$';

    /*
     * Build final name.
     *
     * Example:
     * SUB202600001
     */
    v_name := 'SUB/'
                || v_year || '/'
                || LPAD(v_next_number::TEXT, 5, '0');

    -- Default status for new subscription is 'Draft'
    SELECT id INTO v_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;

    INSERT INTO subscriptions (
        name,
        status_id,
        auto_renew,
        industry_id,
        start_date,
        end_date,
        is_invoice_cancelled,
        mobile_user_id,
        tax_included,
        create_date
    ) VALUES (
        v_name,
        v_status_id,
        v_auto_renew,
        v_industry_id,
        v_start_date,
        v_end_date,
        v_is_invoice_cancelled,
        v_mobile_user_id,
        v_tax_included,
        CURRENT_DATE
    ) RETURNING id INTO new_id;

    -- Insert lines if provided
    IF v_lines IS NOT NULL AND jsonb_array_length(v_lines) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_lines)
        LOOP
            l_product_id := (l_elem->>'product_id')::INT;
            l_quantity := COALESCE((l_elem->>'quantity')::FLOAT, 1.0);
            l_price := COALESCE((l_elem->>'price')::FLOAT, 0.0);

            l_tax_pct := 0.0;

            IF l_elem ? 'tax_ids' AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                SELECT COALESCE(SUM(percentage), 0.0)
                INTO l_tax_pct
                FROM account_tax
                WHERE id IN (
                    SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT
                );
            ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                SELECT COALESCE(percentage, 0.0) INTO l_tax_pct FROM account_tax WHERE id = (l_elem->>'tax_id')::INT;
            END IF;

            IF v_tax_included THEN
                l_subtotal := l_quantity * l_price;
                IF l_tax_pct > 0.0 THEN
                    l_untaxed := ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                    l_tax_amt := l_subtotal - l_untaxed;
                ELSE
                    l_untaxed := l_subtotal;
                    l_tax_amt := 0.0;
                END IF;
            ELSE
                l_untaxed := l_quantity * l_price;
                l_tax_amt := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                l_subtotal := l_untaxed + l_tax_amt;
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
                new_id,
                l_product_id,
                l_quantity,
                l_price,
                l_untaxed,
                l_tax_amt,
                l_subtotal
            ) RETURNING id INTO new_line_id;

            -- Insert into account_tax_rel
            IF l_elem ? 'tax_ids' AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                INSERT INTO account_tax_rel (tax_id, subscription_line_id)
                SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT, new_line_id;
            ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                INSERT INTO account_tax_rel (tax_id, subscription_line_id)
                VALUES ((l_elem->>'tax_id')::INT, new_line_id);
            END IF;
        END LOOP;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Subscription created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;



DROP PROCEDURE IF EXISTS public.get_subscription;
CREATE OR REPLACE PROCEDURE public.get_subscription(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_status_id INT := (local_result->>'status_id')::INT;
    v_status_ids JSON := (local_result->'status_ids');
    v_date DATE := (local_result->>'date')::DATE;
    v_from_date DATE := COALESCE((local_result->>'from_date')::DATE, v_date);
    v_to_date DATE := COALESCE((local_result->>'to_date')::DATE, v_date);
    v_period_date DATE := (local_result->>'period_date')::DATE;
    v_status_arr INT[];
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    IF v_status_ids IS NOT NULL AND json_typeof(v_status_ids) = 'array' THEN
        v_status_arr := ARRAY(SELECT json_array_elements_text(v_status_ids))::INT[];
    END IF;

    SELECT COUNT(sub.id)
    INTO v_total_records
    FROM subscriptions sub
    LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
    LEFT JOIN industry fs ON fs.id = sub.industry_id
    LEFT JOIN mobile_users mu ON mu.id = sub.mobile_user_id
    WHERE (v_id IS NULL OR sub.id = v_id)
      AND (v_mobile_user_id IS NULL OR sub.mobile_user_id = v_mobile_user_id)
      AND (v_industry_id IS NULL OR sub.industry_id = v_industry_id)
      AND (v_status_id IS NULL OR sub.status_id = v_status_id)
      AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR sub.status_id = ANY(v_status_arr))
      AND (v_from_date IS NULL OR sub.create_date::DATE >= v_from_date)
      AND (v_to_date IS NULL OR sub.create_date::DATE <= v_to_date)
      AND (v_period_date IS NULL OR (v_period_date >= sub.start_date AND v_period_date <= sub.end_date))
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           (v_column = 'name' AND sub.name ILIKE '%' || v_search || '%') OR
           (v_column = 'status' AND ssm.name ILIKE '%' || v_search || '%') OR
           (v_column = 'industry' AND fs.name ILIKE '%' || v_search || '%') OR
           (v_column = 'customer' AND mu.name ILIKE '%' || v_search || '%'));

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            sub.id,
            sub.name,
            ssm.name AS status_name,
            fs.name AS industry_name,
            sub.start_date,
            sub.end_date,
            mu.name AS mobile_user_name,
            COALESCE(sub.enable_chat, FALSE) AS enable_chat,
            TO_CHAR(sub.create_date, 'YYYY-MM-DD') AS create_date,
            COALESCE(sums.amount_tax, 0.0) AS amount_tax,
            COALESCE(sums.amount_total, 0.0) AS amount_total
        FROM subscriptions sub
        LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
        LEFT JOIN industry fs ON fs.id = sub.industry_id
        LEFT JOIN mobile_users mu ON mu.id = sub.mobile_user_id
        LEFT JOIN (
            SELECT
                subscription_id,
                COUNT(id) AS invoice_count
            FROM account_move
            WHERE subscription_id IS NOT NULL
            GROUP BY subscription_id
        ) inv_agg ON inv_agg.subscription_id = sub.id
        LEFT JOIN (
            SELECT
                subscriptions_id,
                SUM(COALESCE(untaxed_amount, 0.0)) AS amount_untaxed,
                SUM(COALESCE(tax_amount, 0.0)) AS amount_tax,
                SUM(COALESCE(subtotal, 0.0)) AS amount_total
            FROM subscriptions_line
            GROUP BY subscriptions_id
        ) sums ON sums.subscriptions_id = sub.id
        LEFT JOIN (
            SELECT
                sl.subscriptions_id,
                jsonb_agg(jsonb_build_object(
                    'id', sl.id,
                    'product_id', sl.product_id,
                    'product_name', p.name,
                    'quantity', sl.quantity,
                    'price', sl.price,
                    'tax_ids', COALESCE(tax_rel.tax_ids, '[]'::jsonb),
                    'taxes', COALESCE(tax_rel.taxes, '[]'::jsonb),
                    'tax_name', tax_rel.tax_names,
                    'tax_percentage', COALESCE(tax_rel.total_pct, 0.0),
                    'untaxed_amount', sl.untaxed_amount,
                    'tax_amount', sl.tax_amount,
                    'subtotal', sl.subtotal
                )) AS lines
            FROM subscriptions_line sl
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
                        'percentage', at.percentage
                    )) AS taxes
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                WHERE rel.subscription_line_id IS NOT NULL
                GROUP BY rel.subscription_line_id
            ) tax_rel ON tax_rel.subscription_line_id = sl.id
            GROUP BY sl.subscriptions_id
        ) line_agg ON line_agg.subscriptions_id = sub.id
        WHERE (v_id IS NULL OR sub.id = v_id)
          AND (v_mobile_user_id IS NULL OR sub.mobile_user_id = v_mobile_user_id)
          AND (v_industry_id IS NULL OR sub.industry_id = v_industry_id)
          AND (v_status_id IS NULL OR sub.status_id = v_status_id)
          AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR sub.status_id = ANY(v_status_arr))
          AND (v_from_date IS NULL OR sub.create_date::DATE >= v_from_date)
          AND (v_to_date IS NULL OR sub.create_date::DATE <= v_to_date)
          AND (v_period_date IS NULL OR (v_period_date >= sub.start_date AND v_period_date <= sub.end_date))
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               (v_column = 'name' AND sub.name ILIKE '%' || v_search || '%') OR
               (v_column = 'status' AND ssm.name ILIKE '%' || v_search || '%') OR
               (v_column = 'industry' AND fs.name ILIKE '%' || v_search || '%') OR
               (v_column = 'customer' AND mu.name ILIKE '%' || v_search || '%'))
        ORDER BY sub.id DESC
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


DROP PROCEDURE IF EXISTS public.get_subscription_form;
CREATE OR REPLACE PROCEDURE public.get_subscription_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            sub.id,
            sub.name,
            sub.status_id,
            ssm.name AS status_name,
            sub.auto_renew,
            sub.industry_id,
            fs.name AS industry_name,
            sub.start_date,
            sub.end_date,
            sub.is_invoice_cancelled,
            sub.mobile_user_id,
            mu.name AS mobile_user_name,
            sub.tax_included,
            COALESCE(sub.enable_chat, FALSE) AS enable_chat,
            TO_CHAR(sub.create_date, 'YYYY-MM-DD') AS create_date,
            COALESCE(sums.amount_untaxed, 0.0) AS amount_untaxed,
            COALESCE(sums.amount_tax, 0.0) AS amount_tax,
            COALESCE(sums.amount_total, 0.0) AS amount_total,
            COALESCE(inv_agg.invoice_count, 0) AS invoice_count,
            CASE WHEN COALESCE(inv_agg.invoice_count, 0) = 1 THEN inv_agg.invoice_id ELSE NULL END AS invoice_id,
            COALESCE(line_agg.lines, '[]'::jsonb) AS lines
        FROM subscriptions sub
        LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
        LEFT JOIN industry fs ON fs.id = sub.industry_id
        LEFT JOIN mobile_users mu ON mu.id = sub.mobile_user_id
        LEFT JOIN (
            SELECT
                subscription_id,
                COUNT(id) AS invoice_count,
                MAX(id) AS invoice_id
            FROM account_move
            WHERE subscription_id IS NOT NULL
            GROUP BY subscription_id
        ) inv_agg ON inv_agg.subscription_id = sub.id
        LEFT JOIN (
            SELECT
                subscriptions_id,
                SUM(COALESCE(untaxed_amount, 0.0)) AS amount_untaxed,
                SUM(COALESCE(tax_amount, 0.0)) AS amount_tax,
                SUM(COALESCE(subtotal, 0.0)) AS amount_total
            FROM subscriptions_line
            GROUP BY subscriptions_id
        ) sums ON sums.subscriptions_id = sub.id
        LEFT JOIN (
            SELECT
                sl.subscriptions_id,
                jsonb_agg(jsonb_build_object(
                    'id', sl.id,
                    'product_id', sl.product_id,
                    'product_name', p.name,
                    'quantity', sl.quantity,
                    'price', sl.price,
                    'tax_ids', COALESCE(tax_rel.tax_ids, '[]'::jsonb),
                    'taxes', COALESCE(tax_rel.taxes, '[]'::jsonb),
                    'tax_name', tax_rel.tax_names,
                    'tax_percentage', COALESCE(tax_rel.total_pct, 0.0),
                    'untaxed_amount', sl.untaxed_amount,
                    'tax_amount', sl.tax_amount,
                    'subtotal', sl.subtotal
                )) AS lines
            FROM subscriptions_line sl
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
                        'percentage', at.percentage
                    )) AS taxes
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                WHERE rel.subscription_line_id IS NOT NULL
                GROUP BY rel.subscription_line_id
            ) tax_rel ON tax_rel.subscription_line_id = sl.id
            GROUP BY sl.subscriptions_id
        ) line_agg ON line_agg.subscriptions_id = sub.id
        WHERE sub.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription record not found.');
    END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_subscription;
CREATE OR REPLACE PROCEDURE public.update_subscription(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_auto_renew BOOLEAN := (local_result->>'auto_renew')::BOOLEAN;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_start_date DATE := (local_result->>'start_date')::DATE;
    v_end_date DATE := (local_result->>'end_date')::DATE;
    v_is_invoice_cancelled BOOLEAN := (local_result->>'is_invoice_cancelled')::BOOLEAN;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_lines JSONB := (local_result->'lines')::JSONB;
    l_elem JSONB;
    l_product_id INT;
    l_quantity FLOAT;
    l_price FLOAT;
    l_tax_id INT;
    l_tax_pct FLOAT;
    l_untaxed FLOAT;
    l_tax_amt FLOAT;
    l_subtotal FLOAT;
    new_line_id INT;
    l_line_id INT;
    v_keep_line_ids INT[] := ARRAY[]::INT[];
    v_new_tax_ids INT[];
    v_old_tax_ids INT[];
    v_cur_status_name VARCHAR;
    v_cur_tax_included BOOLEAN;
    v_new_tax_included BOOLEAN;
    v_tax_included_changed BOOLEAN := FALSE;
    rec_line RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription ID is required.'
        );
        RETURN;
    END IF;

    SELECT ssm.name, sub.tax_included
    INTO v_cur_status_name, v_cur_tax_included
    FROM subscriptions sub
    LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
    WHERE sub.id = v_id;

    IF v_cur_tax_included IS NULL AND NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription record not found.'
        );
        RETURN;
    END IF;

    IF (local_result->'tax_included') IS NOT NULL THEN
        v_new_tax_included := (local_result->>'tax_included')::BOOLEAN;
        IF v_new_tax_included IS DISTINCT FROM v_cur_tax_included THEN
            v_tax_included_changed := TRUE;
            IF LOWER(TRIM(COALESCE(v_cur_status_name, ''))) != 'draft' THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax mode can only be modified in draft state.');
                RETURN;
            END IF;
        END IF;
    ELSE
        v_new_tax_included := COALESCE(v_cur_tax_included, TRUE);
    END IF;

    UPDATE subscriptions
    SET name = COALESCE(NULLIF(v_name, ''), name),
        auto_renew = COALESCE(v_auto_renew, auto_renew),
        industry_id = CASE WHEN v_industry_id = 0 THEN NULL WHEN v_industry_id IS NOT NULL THEN v_industry_id ELSE industry_id END,
        start_date = COALESCE(v_start_date, start_date),
        end_date = COALESCE(v_end_date, end_date),
        is_invoice_cancelled = COALESCE(v_is_invoice_cancelled, is_invoice_cancelled),
        mobile_user_id = CASE WHEN v_mobile_user_id = 0 THEN NULL WHEN v_mobile_user_id IS NOT NULL THEN v_mobile_user_id ELSE mobile_user_id END,
        tax_included = v_new_tax_included
    WHERE id = v_id;

    -- Update lines in-place if provided (only delete removed lines, update existing, insert new)
    IF v_lines IS NOT NULL AND jsonb_typeof(v_lines) = 'array' THEN
        SELECT COALESCE(array_agg((elem->>'id')::INT), ARRAY[]::INT[])
        INTO v_keep_line_ids
        FROM jsonb_array_elements(v_lines) AS elem
        WHERE NULLIF(TRIM(COALESCE(elem->>'id', '')), '') ~ '^[1-9][0-9]*$';

        DELETE FROM account_tax_rel atr
        USING subscriptions_line sl
        WHERE atr.subscription_line_id = sl.id
          AND sl.subscriptions_id = v_id
          AND NOT (sl.id = ANY(v_keep_line_ids));

        DELETE FROM subscriptions_line sl
        WHERE sl.subscriptions_id = v_id
          AND NOT (sl.id = ANY(v_keep_line_ids));

        IF jsonb_array_length(v_lines) > 0 THEN
            FOR l_elem IN SELECT * FROM jsonb_array_elements(v_lines)
            LOOP
                l_line_id := CASE
                    WHEN NULLIF(TRIM(COALESCE(l_elem->>'id', '')), '') ~ '^[1-9][0-9]*$'
                    THEN (l_elem->>'id')::INT
                    ELSE NULL
                END;

                l_product_id := (l_elem->>'product_id')::INT;
                l_quantity := COALESCE((l_elem->>'quantity')::FLOAT, 1.0);
                l_price := COALESCE((l_elem->>'price')::FLOAT, 0.0);

                l_tax_pct := 0.0;
                v_new_tax_ids := ARRAY[]::INT[];

                IF l_elem ? 'tax_ids' AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                    SELECT COALESCE(array_agg(DISTINCT val::INT ORDER BY val::INT), ARRAY[]::INT[])
                    INTO v_new_tax_ids
                    FROM jsonb_array_elements_text(l_elem->'tax_ids') AS val
                    WHERE NULLIF(TRIM(val), '') ~ '^[1-9][0-9]*$';

                    SELECT COALESCE(SUM(percentage), 0.0)
                    INTO l_tax_pct
                    FROM account_tax
                    WHERE id = ANY(v_new_tax_ids);
                ELSIF NULLIF(TRIM(COALESCE(l_elem->>'tax_id', '')), '') ~ '^[1-9][0-9]*$' THEN
                    v_new_tax_ids := ARRAY[(l_elem->>'tax_id')::INT];
                    SELECT COALESCE(percentage, 0.0) INTO l_tax_pct FROM account_tax WHERE id = (l_elem->>'tax_id')::INT;
                END IF;

                IF v_new_tax_included THEN
                    l_subtotal := l_quantity * l_price;
                    IF l_tax_pct > 0.0 THEN
                        l_untaxed := ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                        l_tax_amt := l_subtotal - l_untaxed;
                    ELSE
                        l_untaxed := l_subtotal;
                        l_tax_amt := 0.0;
                    END IF;
                ELSE
                    l_untaxed := l_quantity * l_price;
                    l_tax_amt := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                    l_subtotal := l_untaxed + l_tax_amt;
                END IF;

                IF l_line_id IS NOT NULL AND EXISTS (
                    SELECT 1 FROM subscriptions_line WHERE id = l_line_id AND subscriptions_id = v_id
                ) THEN
                    UPDATE subscriptions_line
                    SET product_id     = l_product_id,
                        quantity       = l_quantity,
                        price          = l_price,
                        untaxed_amount = l_untaxed,
                        tax_amount     = l_tax_amt,
                        subtotal       = l_subtotal
                    WHERE id = l_line_id
                      AND subscriptions_id = v_id;

                    SELECT COALESCE(array_agg(DISTINCT tax_id ORDER BY tax_id), ARRAY[]::INT[])
                    INTO v_old_tax_ids
                    FROM account_tax_rel
                    WHERE subscription_line_id = l_line_id;

                    IF v_old_tax_ids IS DISTINCT FROM v_new_tax_ids THEN
                        DELETE FROM account_tax_rel WHERE subscription_line_id = l_line_id;
                        IF array_length(v_new_tax_ids, 1) IS NOT NULL THEN
                            INSERT INTO account_tax_rel (tax_id, subscription_line_id)
                            SELECT unnest(v_new_tax_ids), l_line_id;
                        END IF;
                    END IF;
                ELSE
                    INSERT INTO subscriptions_line (
                        subscriptions_id,
                        product_id,
                        quantity,
                        price,
                        untaxed_amount,
                        tax_amount,
                        subtotal
                    ) VALUES (
                        v_id,
                        l_product_id,
                        l_quantity,
                        l_price,
                        l_untaxed,
                        l_tax_amt,
                        l_subtotal
                    ) RETURNING id INTO new_line_id;

                    IF array_length(v_new_tax_ids, 1) IS NOT NULL THEN
                        INSERT INTO account_tax_rel (tax_id, subscription_line_id)
                        SELECT unnest(v_new_tax_ids), new_line_id;
                    END IF;
                END IF;
            END LOOP;
        END IF;
    ELSIF v_tax_included_changed THEN
        FOR rec_line IN SELECT id, quantity, price FROM subscriptions_line WHERE subscriptions_id = v_id
        LOOP
            l_tax_pct := 0.0;
            SELECT COALESCE(SUM(at.percentage), 0.0)
            INTO l_tax_pct
            FROM account_tax_rel rel
            JOIN account_tax at ON at.id = rel.tax_id
            WHERE rel.subscription_line_id = rec_line.id;

            l_quantity := COALESCE(rec_line.quantity, 1.0);
            l_price := COALESCE(rec_line.price, 0.0);

            IF v_new_tax_included THEN
                l_subtotal := l_quantity * l_price;
                IF l_tax_pct > 0.0 THEN
                    l_untaxed := ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                    l_tax_amt := l_subtotal - l_untaxed;
                ELSE
                    l_untaxed := l_subtotal;
                    l_tax_amt := 0.0;
                END IF;
            ELSE
                l_untaxed := l_quantity * l_price;
                l_tax_amt := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                l_subtotal := l_untaxed + l_tax_amt;
            END IF;

            UPDATE subscriptions_line
            SET untaxed_amount = l_untaxed,
                tax_amount = l_tax_amt,
                subtotal = l_subtotal
            WHERE id = rec_line.id;
        END LOOP;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Subscription updated successfully.'
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.set_subscription_status;
CREATE OR REPLACE PROCEDURE public.set_subscription_status(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_status_name VARCHAR := (local_result->>'status_name')::VARCHAR;
    v_status_id INT;
    urid INT;
    fsid INT;
    role_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription ID is required.'
        );
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription record not found.'
        );
        RETURN;
    END IF;

    SELECT id INTO v_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = LOWER(TRIM(v_status_name)) LIMIT 1;
    IF v_status_id IS NULL AND LOWER(TRIM(v_status_name)) = 'live' THEN
        SELECT id INTO v_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'active' LIMIT 1;
    ELSIF v_status_id IS NULL AND LOWER(TRIM(v_status_name)) = 'active' THEN
        SELECT id INTO v_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'live' LIMIT 1;
    END IF;
    IF v_status_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid status name.'
        );
        RETURN;
    END IF;

    IF LOWER(TRIM(v_status_name)) IN ('live', 'active') THEN
        SELECT industry_id INTO fsid
        FROM subscriptions
        WHERE id = v_id;

        IF fsid IS NOT NULL THEN
            -- Serialize activations for the same station so concurrent requests
            -- cannot make two subscriptions active at once.
            PERFORM pg_advisory_xact_lock(fsid::BIGINT);

            IF EXISTS (
                SELECT 1
                FROM subscriptions other_sub
                JOIN subscriptions_status_master other_status
                  ON other_status.id = other_sub.status_id
                WHERE other_sub.industry_id = fsid
                  AND other_sub.id <> v_id
                  AND LOWER(TRIM(other_status.name)) IN ('active', 'live')
                  AND CURRENT_DATE BETWEEN other_sub.start_date AND other_sub.end_date
            ) THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Another subscription is already active for this fuel station.'
                );
                RETURN;
            END IF;
        END IF;
    END IF;

    UPDATE subscriptions
    SET status_id = v_status_id
    WHERE id = v_id;

    IF LOWER(TRIM(v_status_name)) IN ('live', 'active') THEN
        SELECT mobile_user_id, industry_id INTO urid, fsid FROM subscriptions WHERE id = v_id;
        IF urid IS NOT NULL AND fsid IS NOT NULL THEN
            IF NOT EXISTS (SELECT 1 FROM mobile_users_industry_rel WHERE industry_id = fsid AND mobile_user_id = urid) THEN
                SELECT id INTO role_id FROM user_role WHERE LOWER(TRIM(name)) = 'owner' LIMIT 1;
                INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id) VALUES (fsid, urid, role_id);
            END IF;
        END IF;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Subscription status updated to ' || v_status_name || ' successfully.'
    );
END;
$BODY$;


-- Preserve the existing Nexora renewal API and enforce the same activation rules.
CREATE OR REPLACE PROCEDURE public.renew_subscription(INOUT result JSON)
LANGUAGE plpgsql AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_start DATE := (result->>'new_start_date')::DATE;
    v_end DATE := (result->>'new_end_date')::DATE;
    v_existing_start DATE;
    v_status JSON := json_build_object('id', v_id, 'status_name', 'Active');
BEGIN
    SELECT start_date INTO v_existing_start FROM subscriptions WHERE id = v_id FOR UPDATE;
    IF NOT FOUND OR v_end IS NULL OR v_end < COALESCE(v_start, v_existing_start) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Invalid subscription or dates.');
        RETURN;
    END IF;
    CALL public.set_subscription_status(v_status);
    IF (v_status->>'status')::BOOLEAN IS NOT TRUE THEN
        result := v_status;
        RETURN;
    END IF;
    UPDATE subscriptions SET start_date = COALESCE(v_start, start_date),
        end_date = v_end, auto_renew = COALESCE((result->>'auto_renew')::BOOLEAN, auto_renew)
    WHERE id = v_id;
    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Subscription renewed successfully.');
END;
$$;

DROP PROCEDURE IF EXISTS public.delete_subscription;
CREATE OR REPLACE PROCEDURE public.delete_subscription(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Subscription ID is required.'
        );
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_tax_rel WHERE subscription_line_id IN (SELECT id FROM subscriptions_line WHERE subscriptions_id = v_id);
        DELETE FROM subscriptions_line WHERE subscriptions_id = v_id;
        DELETE FROM subscriptions WHERE id = v_id;

        IF FOUND THEN
            result := jsonb_build_object(
                'code', 0,
                'status', true,
                'message', 'Subscription deleted successfully.'
            );
        ELSE
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Subscription record not found.'
            );
        END IF;

    EXCEPTION
        WHEN foreign_key_violation THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot delete subscription because it is referenced in another table.'
            );
    END;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_dealer_list;
CREATE OR REPLACE PROCEDURE public.get_dealer_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_records JSONB;
BEGIN
    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            mu.id,
            mu.name
        FROM mobile_users mu
        WHERE mu.is_dealer IS TRUE
          AND (v_search IS NULL OR TRIM(v_search) = '' OR mu.name ILIKE '%' || v_search || '%')
        ORDER BY mu.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_subscription_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_subscription_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'mobile_user_id', t.mobile_user_id,
            'mobile_user_name', t.mobile_user_name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            sub.id,
            sub.name,
            sub.mobile_user_id,
            mu.name AS mobile_user_name
        FROM subscriptions sub
        LEFT JOIN mobile_users mu ON mu.id = sub.mobile_user_id
        ORDER BY sub.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_subscription_status_dropdown;
CREATE OR REPLACE PROCEDURE public.get_subscription_status_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT MIN(id) AS id, name
        FROM subscriptions_status_master
        WHERE LOWER(TRIM(name)) <> 'live'
        GROUP BY name ORDER BY MIN(id)
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_initial_data_template;
CREATE OR REPLACE PROCEDURE public.get_initial_data_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_customer_id INT;
    v_has_active_subscription BOOLEAN;
    v_shift_types JSONB;
    v_fuel_types JSONB;
    v_products JSONB;
    v_taxes JSONB;
    v_payment_types JSONB;
    v_payment_terms JSONB;
    v_roles JSONB;
    v_chart_of_accounts JSONB;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
    ) INTO v_has_active_subscription;

    IF NOT v_has_active_subscription THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station does not have an active subscription.');
        RETURN;
    END IF;

    SELECT sub.mobile_user_id
    INTO v_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) IN ('active', 'live')
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
      AND sub.mobile_user_id IS NOT NULL
    ORDER BY sub.id DESC
    LIMIT 1;

    -- 1. Fetch Tax Templates
    SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_taxes
    FROM (
        SELECT at.id, at.name, at.percentage, at.type_id, tt.name as type_name, COALESCE(at.is_vat, false) AS is_vat, COALESCE(at.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax at
        LEFT JOIN account_tax_type tt ON tt.id = at.type_id
        WHERE at.is_template = TRUE
        ORDER BY at.id ASC
    ) t;

    -- 2. Fetch User Role Templates
    SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_roles
    FROM (
        SELECT id, name,  is_template,
               admin_manage_users, admin_manage_roles, admin_manage_master_data,
               admin_manage_subscription, admin_manage_settings,
               client_manage_layout, client_view_layout, client_view_positional_layout,
               client_view_own_shift, client_view_all_shift, client_manage_shift, client_view_shift_overview,
               client_create_non_revenue_fueling, client_view_own_non_revenue_fueling, client_view_all_non_revenue_fueling, client_manage_non_revenue_fueling, client_create_non_revenue_invoice,
               client_create_debit_invoice, client_view_own_debit_invoice, client_view_all_debit_invoice, client_manage_debit_invoice,
               client_view_products, client_manage_products,
               client_view_configuration, client_manage_configuration,
               client_manage_operation, client_view_fuel_prices, client_manage_fuel_prices, client_view_nozzle_reading, client_view_tank_operation, client_manage_tank_operation,
               client_create_transaction, client_view_own_transaction, client_view_all_transaction, client_manage_transaction,
               client_create_product_sale, client_view_own_product_sale, client_view_all_product_sale, client_manage_product_sale,
               client_create_cash_handover, client_view_own_cash_handover, client_view_all_cash_handover, client_manage_cash_handover,
               client_view_nozzle_and_collection_summary, client_manage_and_verify_transaction,
               client_view_browsers, client_manage_browsers,
               client_create_load_browser, client_view_own_load_browser, client_view_all_load_browser, client_manage_load_browser, client_load_browser_must_be_shift_member,
               client_transaction_must_be_shift_member, client_non_revenue_must_be_shift_member, client_testing_transaction_must_be_shift_member,
               client_self_use_transaction_must_be_shift_member, client_debit_invoice_must_be_shift_member, client_product_sale_must_be_shift_member,
               client_cash_handover_must_be_shift_member,
               client_view_customers, client_manage_customers,
               client_view_vendors, client_manage_vendors,
               client_view_users, client_manage_users,
               client_view_roles, client_manage_roles,
               client_view_fuel_types, client_manage_fuel_types,
               client_view_shift_types, client_manage_shift_types,
               client_view_payment_types, client_manage_payment_types,
               client_view_vehicle, client_manage_vehicle,
               client_view_browser_sale, client_manage_browser_sale, client_create_browser_sale_invoice,
               client_manage_invoices, client_create_invoice, client_view_all_invoices, client_view_own_invoices,
               client_manage_bills, client_create_bill, client_view_all_bills, client_view_own_bills,
               client_manage_payments, client_create_payment, client_view_payments,
               client_manage_testing_transaction, client_create_testing_transaction, client_view_testing_transaction,
               client_manage_self_use_transaction, client_create_self_use_transaction, client_view_self_use_transaction,
               client_invite_to_chat, client_can_chat,
               client_manage_vat_report, client_manage_gst_report, client_manage_partner_ledger,
               client_manage_dssr_report, client_manage_sales_register
        FROM user_role
        WHERE is_template = TRUE
        ORDER BY id ASC
    ) t;

    -- 3. Fetch Payment Type Templates
    SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_payment_types
    FROM (
        SELECT pt.id,
               pt.name,
               pt.type_id,
               COALESCE(ptm.name, 'Bank') AS type_name,
               COALESCE(ptm.code, 'bank') AS type_code
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        WHERE pt.is_template = TRUE
        ORDER BY pt.id ASC
    ) t;

    -- 3b. Fetch Payment Term Templates
    SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_payment_terms
    FROM (
        SELECT id, name, days
        FROM account_payment_term
        WHERE is_template = TRUE
        ORDER BY id ASC
    ) t;

    -- 4. Shift type templates for the initial industry setup.
    SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.id), '[]'::jsonb) INTO v_shift_types
    FROM (SELECT id, name, start_time, end_time FROM fuel_shift_type
          WHERE is_template AND industry_id IS NULL) t;

    -- 5. Fetch Fuel Type Templates
    SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_fuel_types
    FROM (
        SELECT p.id, p.name, p.color_code, p.unit_id, fu.name AS unit, COALESCE(p.is_cng, FALSE) AS is_cng,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE tr.product_id = p.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE tr.product_id = p.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product p
        LEFT JOIN fuel_units fu ON fu.id = p.unit_id
        WHERE p.is_template = TRUE AND p.is_fuel = TRUE
        ORDER BY p.id ASC
    ) t;

    -- 6. Fetch non-fuel Product Templates
    SELECT COALESCE(jsonb_agg(row_to_json(t)), '[]'::jsonb) INTO v_products
    FROM (
        SELECT p.id, p.name, p.price, p.color_code,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE tr.product_id = p.id
                  AND (at.type_id = 1 OR tt.name ILIKE '%sales%')) AS sales_tax_ids,
               (SELECT COALESCE(array_agg(tr.tax_id), ARRAY[]::INT[])
                FROM product_tax_rel tr
                JOIN account_tax at ON tr.tax_id = at.id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE tr.product_id = p.id
                  AND (at.type_id = 2 OR tt.name ILIKE '%purchase%')) AS purchase_tax_ids
        FROM product_product p
        WHERE p.is_template = TRUE AND (p.is_fuel IS NULL OR p.is_fuel = FALSE)
        ORDER BY p.id ASC
    ) t;

    -- 7. Fetch Chart of Accounts owned by the active subscription customer.
    SELECT jsonb_agg(row_to_json(t)) INTO v_chart_of_accounts
    FROM (
        SELECT a.id, a.code, a.name, a.account_type_id, at.name AS account_type_name,
               EXISTS (
                   SELECT 1
                   FROM mobile_users mu
                   WHERE mu.id = v_customer_id
                     AND a.id IN (
                         mu.default_sales_account_id,
                         mu.default_purchase_account_id,
                         mu.default_account_receivable_id,
                         mu.default_account_payable_id,
                         mu.default_account_tax_received_id,
                         mu.default_account_tax_paid_id,
                         mu.default_payment_account_id
                     )
               ) AS is_default_account_in_use
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE a.customer_id = v_customer_id
        ORDER BY a.id ASC
    ) t;

    -- If this customer has no COA yet, return the shared default account templates.
    IF COALESCE(jsonb_array_length(v_chart_of_accounts), 0) = 0 THEN
        SELECT jsonb_agg(row_to_json(t)) INTO v_chart_of_accounts
        FROM (
            SELECT a.id, a.code, a.name, a.account_type_id, at.name AS account_type_name,
                   FALSE AS is_default_account_in_use
            FROM account_account a
            LEFT JOIN account_type at ON at.id = a.account_type_id
            WHERE a.is_template = TRUE
            ORDER BY a.code ASC, a.name ASC, a.id ASC
        ) t;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'shift_types', v_shift_types,
            'products', v_products,
            'fuel_types', v_fuel_types,
            'taxes', v_taxes,
            'payment_types', v_payment_types,
            'payment_terms', v_payment_terms,
            'roles', v_roles,
            'chart_of_accounts', COALESCE(v_chart_of_accounts, '[]'::jsonb)
        )
    );
END;
$BODY$;

-- Treat the legacy Live status as active without duplicating the Active master.
UPDATE subscriptions AS s SET status_id = (
    SELECT MIN(id) FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'active'
)
WHERE s.status_id IN (SELECT id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) IN ('live', 'active'))
  AND s.status_id <> (SELECT MIN(id) FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'active')
  AND EXISTS (SELECT 1 FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'active');


DROP FUNCTION IF EXISTS public.sync_subscription_customer_chart_of_accounts(INT, JSONB);
CREATE OR REPLACE FUNCTION public.sync_subscription_customer_chart_of_accounts(
    p_industry_id INT,
    p_chart_of_accounts JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
AS $FUNCTION$
DECLARE
    v_customer_id INT;
    v_account JSONB;
    v_account_id INT;
    v_account_to_delete_id INT;
    v_account_code VARCHAR;
    v_account_name VARCHAR;
    v_account_type_id INT;
    v_is_account_referenced BOOLEAN;
    v_reference RECORD;
BEGIN
    IF p_chart_of_accounts IS NULL OR jsonb_typeof(p_chart_of_accounts) = 'null' THEN
        RETURN jsonb_build_object('code', 0, 'status', true);
    END IF;

    IF jsonb_typeof(p_chart_of_accounts) <> 'array' THEN
        RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'Chart of accounts must be an array.');
    END IF;

    SELECT sub.mobile_user_id INTO v_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = p_industry_id
      AND LOWER(TRIM(status.name)) IN ('active', 'live')
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
      AND sub.mobile_user_id IS NOT NULL
    ORDER BY sub.id DESC
    LIMIT 1;

    IF v_customer_id IS NULL THEN
        IF jsonb_array_length(p_chart_of_accounts) = 0 THEN
            RETURN jsonb_build_object('code', 0, 'status', true);
        END IF;
        RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'No active subscription customer was found for this Industry.');
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('customer_chart_of_accounts_' || v_customer_id::TEXT));

    -- Validate the submitted snapshot. A submitted ID is an existing account only
    -- when that ID is already linked to this customer; otherwise it is a new row.
    FOR v_account IN SELECT value FROM jsonb_array_elements(p_chart_of_accounts)
    LOOP
        v_account_id := NULLIF(NULLIF(TRIM(v_account->>'id'), ''), '0')::INT;
        v_account_code := NULLIF(TRIM(v_account->>'code'), '');
        v_account_name := NULLIF(TRIM(v_account->>'name'), '');
        v_account_type_id := NULLIF(TRIM(v_account->>'account_type_id'), '')::INT;

        IF v_account_code IS NULL OR v_account_name IS NULL OR v_account_type_id IS NULL OR v_account_type_id <= 0 THEN
            RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'Account code, name, and account type are required.');
        END IF;

        IF NOT EXISTS (SELECT 1 FROM account_type WHERE id = v_account_type_id) THEN
            RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'Selected account type does not exist.');
        END IF;

        IF v_account_id IS NOT NULL AND (
            SELECT COUNT(*) FROM jsonb_array_elements(p_chart_of_accounts) AS submitted(value)
            WHERE NULLIF(NULLIF(TRIM(submitted.value->>'id'), ''), '0')::INT = v_account_id
        ) > 1 THEN
            RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID cannot appear more than once in chart of accounts.');
        END IF;

        IF EXISTS (
            SELECT 1 FROM account_account existing_account
            WHERE existing_account.customer_id = v_customer_id
              AND LOWER(TRIM(existing_account.code)) = LOWER(v_account_code)
              AND (v_account_id IS NULL OR existing_account.id <> v_account_id)
              AND EXISTS (
                  SELECT 1 FROM jsonb_array_elements(p_chart_of_accounts) AS submitted(value)
                  WHERE NULLIF(NULLIF(TRIM(submitted.value->>'id'), ''), '0')::INT = existing_account.id
              )
        ) OR (
            SELECT COUNT(*) FROM jsonb_array_elements(p_chart_of_accounts) AS submitted(value)
            WHERE LOWER(TRIM(submitted.value->>'code')) = LOWER(v_account_code)
        ) > 1 THEN
            RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'Account with this code already exists.');
        END IF;
    END LOOP;

    -- Check database foreign keys before deleting any omitted account.
    FOR v_account_to_delete_id IN
        SELECT existing_account.id FROM account_account existing_account
        WHERE existing_account.customer_id = v_customer_id
          AND NOT EXISTS (
              SELECT 1 FROM jsonb_array_elements(p_chart_of_accounts) AS submitted(value)
              WHERE NULLIF(NULLIF(TRIM(submitted.value->>'id'), ''), '0')::INT = existing_account.id
          )
    LOOP
        FOR v_reference IN
            SELECT child_schema.nspname AS schema_name,
                   child_table.relname AS table_name,
                   child_column.attname AS column_name
            FROM pg_constraint fk
            JOIN pg_class child_table ON child_table.oid = fk.conrelid
            JOIN pg_namespace child_schema ON child_schema.oid = child_table.relnamespace
            JOIN LATERAL unnest(fk.conkey) WITH ORDINALITY AS child_key(attnum, ord) ON TRUE
            JOIN LATERAL unnest(fk.confkey) WITH ORDINALITY AS parent_key(attnum, ord) ON parent_key.ord = child_key.ord
            JOIN pg_attribute child_column ON child_column.attrelid = fk.conrelid AND child_column.attnum = child_key.attnum
            JOIN pg_attribute parent_column ON parent_column.attrelid = fk.confrelid AND parent_column.attnum = parent_key.attnum
            WHERE fk.contype = 'f'
              AND fk.confrelid = 'public.account_account'::regclass
              AND parent_column.attname = 'id'
        LOOP
            EXECUTE format('SELECT EXISTS (SELECT 1 FROM %I.%I WHERE %I = $1)',
                           v_reference.schema_name, v_reference.table_name, v_reference.column_name)
            INTO v_is_account_referenced USING v_account_to_delete_id;

            IF v_is_account_referenced THEN
                RETURN jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this account because it is being used by other records.');
            END IF;
        END LOOP;
    END LOOP;

    DELETE FROM account_account existing_account
    WHERE existing_account.customer_id = v_customer_id
      AND NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements(p_chart_of_accounts) AS submitted(value)
          WHERE NULLIF(NULLIF(TRIM(submitted.value->>'id'), ''), '0')::INT = existing_account.id
      );

    FOR v_account IN SELECT value FROM jsonb_array_elements(p_chart_of_accounts)
    LOOP
        v_account_id := NULLIF(NULLIF(TRIM(v_account->>'id'), ''), '0')::INT;
        v_account_code := TRIM(v_account->>'code');
        v_account_name := TRIM(v_account->>'name');
        v_account_type_id := (v_account->>'account_type_id')::INT;

        IF v_account_id IS NULL OR NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_account_id AND customer_id = v_customer_id
        ) THEN
            INSERT INTO account_account (code, name, account_type_id, industry_id, customer_id, is_template, report_group)
            VALUES (v_account_code, v_account_name, v_account_type_id, NULL, v_customer_id, FALSE,
                    (SELECT src.report_group
                       FROM account_account src
                      WHERE src.code = v_account_code
                        AND src.account_type_id = v_account_type_id
                        AND src.report_group IS NOT NULL
                        AND NULLIF(TRIM(src.report_group), '') IS NOT NULL
                        AND src.industry_id IS NULL
                        AND src.customer_id IS NULL
                      ORDER BY src.id
                      LIMIT 1));
        ELSE
            UPDATE account_account
            SET code = v_account_code, name = v_account_name, account_type_id = v_account_type_id
            WHERE id = v_account_id
              AND customer_id = v_customer_id
              AND (code IS DISTINCT FROM v_account_code
                   OR name IS DISTINCT FROM v_account_name
                   OR account_type_id IS DISTINCT FROM v_account_type_id);
        END IF;
    END LOOP;

    RETURN jsonb_build_object('code', 0, 'status', true);
END;
$FUNCTION$;

DROP PROCEDURE IF EXISTS public.save_initial_template_data;
CREATE OR REPLACE PROCEDURE public.save_initial_template_data(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_taxes JSONB := local_result -> 'taxes';
    v_chart_of_accounts JSONB := local_result -> 'chart_of_accounts';
    v_products JSONB := local_result -> 'products';
    v_fuel_types JSONB := local_result -> 'fuel_types';
    v_roles JSONB := local_result -> 'roles';
    v_shift_types JSONB := local_result -> 'shift_types';
    v_payment_types JSONB := local_result -> 'payment_types';
    v_payment_terms JSONB := local_result -> 'payment_terms';
    v_coa_result JSONB;
    v_has_active_subscription BOOLEAN;
    v_active_subscription_count INT := 0;
    v_account_subscription_id INT;
    v_subscription_customer_id INT;
    v_owner_default_payment_account_id INT;
    v_owner_cash_account_id INT;

    l_elem JSONB;
    l_new_id INT;
    l_payment_account_id INT;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    SELECT COUNT(*)::INT
    INTO v_active_subscription_count
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) IN ('active', 'live')
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;

    v_has_active_subscription := v_active_subscription_count > 0;

    IF NOT v_has_active_subscription THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station does not have an active subscription.');
        RETURN;
    END IF;

    IF v_active_subscription_count > 1 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Multiple active subscriptions found for this Industry; subscription owner is ambiguous.');
        RETURN;
    END IF;

    SELECT sub.id, sub.mobile_user_id
    INTO v_account_subscription_id, v_subscription_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) IN ('active', 'live')
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;

    IF v_subscription_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription owner was not found for this Industry.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM user_role WHERE industry_id = v_industry_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Initial templates are already configured for this station.');
        RETURN;
    END IF;


    -- Sync the customer's COA when the request includes the full account list.
    IF v_chart_of_accounts IS NOT NULL AND jsonb_typeof(v_chart_of_accounts) <> 'null' THEN
        v_coa_result := public.sync_subscription_customer_chart_of_accounts(
            v_industry_id,
            v_chart_of_accounts
        );
        IF COALESCE((v_coa_result ->> 'status')::BOOLEAN, FALSE) = FALSE THEN
            result := v_coa_result::JSON;
            RETURN;
        END IF;
    END IF;

    -- Resolve required payment accounts from the subscription owner's COA before creating records.
    IF v_payment_types IS NOT NULL
    AND jsonb_typeof(v_payment_types) = 'array'
    AND jsonb_array_length(v_payment_types) > 0
    THEN
        -- 1. Resolve Default Payment Account for Non-Cash Payment Methods
        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_payment_types) AS payment_type_json(value)
            WHERE LOWER(TRIM(COALESCE(payment_type_json.value->>'type_code', ''))) <> 'cash'
        ) THEN

            SELECT default_payment_account_id
            INTO v_owner_default_payment_account_id
            FROM mobile_users
            WHERE id = v_subscription_customer_id;

            IF v_owner_default_payment_account_id IS NULL
            OR v_owner_default_payment_account_id <= 0
            OR NOT EXISTS (
                SELECT 1
                FROM account_account
                WHERE id = v_owner_default_payment_account_id
                    AND customer_id = v_subscription_customer_id
            )
            THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Subscription owner default payment account is not configured or is invalid.'
                );
                RETURN;
            END IF;
        END IF;

        -- 2. Resolve Cash Account for Cash Payment Methods
        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_payment_types) AS payment_type_json(value)
            WHERE LOWER(TRIM(COALESCE(payment_type_json.value->>'type_code', ''))) = 'cash'
        ) THEN

            SELECT a.id
            INTO v_owner_cash_account_id
            FROM account_account a
            WHERE a.customer_id = v_subscription_customer_id
            AND COALESCE(a.is_template, FALSE) = FALSE
            AND LOWER(TRIM(a.name)) = 'cash on hand'
            ORDER BY a.id ASC
            LIMIT 1;

            IF v_owner_cash_account_id IS NULL THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Cash on Hand account was not found in the subscription owner chart of accounts.'
                );
                RETURN;
            END IF;
        END IF;
    END IF;

    -- Clean up any garbage from previous failed executions on standard connection
    DROP TABLE IF EXISTS _temp_tax_map;
    CREATE TEMP TABLE _temp_tax_map (temp_id TEXT, real_id INT);

    -- 1. Create Taxes
    IF v_taxes IS NOT NULL AND jsonb_array_length(v_taxes) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_taxes)
        LOOP
            INSERT INTO account_tax(
                name, percentage, type_id, industry_id, is_template, is_vat, min_unit_tax
            )
            VALUES (
                (l_elem->>'name')::VARCHAR,
                COALESCE((l_elem->>'percentage')::FLOAT, 0.0),
                CASE WHEN (l_elem->>'type_id') IS NOT NULL THEN (l_elem->>'type_id')::INT ELSE 1 END,
                v_industry_id,
                FALSE,
                COALESCE((l_elem->>'is_vat')::BOOLEAN, FALSE),
                COALESCE((l_elem->>'min_unit_tax')::FLOAT, 0.0)
            ) RETURNING id INTO l_new_id;

            INSERT INTO _temp_tax_map(temp_id, real_id) VALUES (COALESCE((l_elem->>'temp_id')::TEXT, (l_elem->>'id')::TEXT), l_new_id);
        END LOOP;
    END IF;

    -- 2. Create Roles
    IF v_roles IS NOT NULL AND jsonb_array_length(v_roles) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_roles)
        LOOP
            INSERT INTO user_role
            SELECT * FROM jsonb_populate_record(
                (SELECT r FROM user_role r WHERE r.id = (l_elem->>'id')::INT),
                (l_elem) || jsonb_build_object('id', nextval(pg_get_serial_sequence('user_role', 'id')), 'industry_id', v_industry_id, 'is_template', FALSE)
            ) RETURNING id INTO l_new_id;
        END LOOP;
    END IF;


    -- 4. Create Payment Types
    IF v_payment_types IS NOT NULL AND jsonb_array_length(v_payment_types) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_payment_types)
        LOOP
            l_payment_account_id := CASE
                WHEN LOWER(TRIM(COALESCE(l_elem->>'type_code', ''))) = 'cash' THEN v_owner_cash_account_id
                ELSE v_owner_default_payment_account_id
            END;

            INSERT INTO payment_type(name, type_id, account_id, industry_id, is_template)
            VALUES (
                (l_elem->>'name')::VARCHAR,
                (l_elem->>'type_id')::INT,
                l_payment_account_id,
                v_industry_id,
                FALSE
            );
        END LOOP;
    END IF;

    -- 4b. Create Payment Terms
    IF v_payment_terms IS NOT NULL AND jsonb_array_length(v_payment_terms) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_payment_terms)
        LOOP
            INSERT INTO account_payment_term(name, days, industry_id, is_template)
            VALUES (
                (l_elem->>'name')::VARCHAR,
                (l_elem->>'days')::INT,
                v_industry_id,
                FALSE
            );
        END LOOP;
    END IF;

    IF jsonb_typeof(v_shift_types) = 'array' THEN
        INSERT INTO fuel_shift_type (name, start_time, end_time, industry_id, is_template)
        SELECT TRIM(s.name), s.start_time, s.end_time, v_industry_id, FALSE
        FROM jsonb_to_recordset(v_shift_types) AS s(name text, start_time time, end_time time)
        WHERE NOT EXISTS (
            SELECT 1 FROM fuel_shift_type current_shift
            WHERE current_shift.industry_id = v_industry_id AND current_shift.name = TRIM(s.name)
        );
    END IF;

    -- 5. Create Fuel Types (Products)
    IF v_fuel_types IS NOT NULL AND jsonb_array_length(v_fuel_types) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_fuel_types)
        LOOP
            IF NULLIF(TRIM(l_elem->>'name'), '') IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel type name is required.');
                RETURN;
            END IF;

            IF (l_elem->>'unit_id') IS NULL OR NULLIF((l_elem->>'unit_id')::INT, 0) IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'unit_id is required for fuel types.');
                RETURN;
            END IF;

            IF NOT EXISTS (SELECT 1 FROM fuel_units WHERE id = (l_elem->>'unit_id')::INT) THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid unit_id: ' || (l_elem->>'unit_id'));
                RETURN;
            END IF;

            INSERT INTO product_product(name, is_fuel, is_cng, price, color_code, unit_id, industry_id, is_template)
            VALUES (
                (l_elem->>'name')::VARCHAR,
                TRUE,
                COALESCE((l_elem->>'is_cng')::BOOLEAN, FALSE),
                COALESCE((l_elem->>'price')::FLOAT, 0.0),
                (l_elem->>'color_code')::VARCHAR,
                (l_elem->>'unit_id')::INT,
                v_industry_id,
                FALSE
            ) RETURNING id INTO l_new_id;

            IF (l_elem->'sales_tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'sales_tax_ids') = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT l_new_id, m.real_id
                FROM jsonb_array_elements_text(l_elem->'sales_tax_ids') AS tax_temp_id
                JOIN _temp_tax_map m ON m.temp_id = tax_temp_id;
            END IF;
            IF (l_elem->'purchase_tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'purchase_tax_ids') = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT l_new_id, m.real_id
                FROM jsonb_array_elements_text(l_elem->'purchase_tax_ids') AS tax_temp_id
                JOIN _temp_tax_map m ON m.temp_id = tax_temp_id;
            END IF;
        END LOOP;
    END IF;

    -- 6. Create Non-Fuel Products
    IF v_products IS NOT NULL AND jsonb_array_length(v_products) > 0 THEN
        FOR l_elem IN SELECT * FROM jsonb_array_elements(v_products)
        LOOP
            INSERT INTO product_product(name, is_fuel, price, color_code, industry_id, is_template)
            VALUES (
                (l_elem->>'name')::VARCHAR,
                FALSE,
                COALESCE((l_elem->>'price')::FLOAT, 0.0),
                (l_elem->>'color_code')::VARCHAR,
                v_industry_id,
                FALSE
            ) RETURNING id INTO l_new_id;

            IF (l_elem->'sales_tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'sales_tax_ids') = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT l_new_id, m.real_id
                FROM jsonb_array_elements_text(l_elem->'sales_tax_ids') AS tax_temp_id
                JOIN _temp_tax_map m ON m.temp_id = tax_temp_id;
            END IF;
            IF (l_elem->'purchase_tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'purchase_tax_ids') = 'array' THEN
                INSERT INTO product_tax_rel(product_id, tax_id)
                SELECT l_new_id, m.real_id
                FROM jsonb_array_elements_text(l_elem->'purchase_tax_ids') AS tax_temp_id
                JOIN _temp_tax_map m ON m.temp_id = tax_temp_id;
            END IF;
        END LOOP;
    END IF;

    DROP TABLE IF EXISTS _temp_tax_map;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Initial template data successfully cloned to fuel station.');
END;
$BODY$;
