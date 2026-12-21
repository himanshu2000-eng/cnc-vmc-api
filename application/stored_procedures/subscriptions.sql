-- Subscriptions & Admin Dashboard Stored Procedures

CREATE OR REPLACE PROCEDURE public.create_subscription(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_name TEXT := NULLIF(TRIM(local_result->>'name'), '');
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_start_date DATE := (local_result->>'start_date')::DATE;
    v_end_date DATE := (local_result->>'end_date')::DATE;
    v_auto_renew BOOLEAN := COALESCE((local_result->>'auto_renew')::BOOLEAN, FALSE);
    v_tax_included BOOLEAN := COALESCE((local_result->>'tax_included')::BOOLEAN, TRUE);
    v_status_id INT;
    v_sub_id INT;
    v_line JSON;
    v_qty FLOAT;
    v_price FLOAT;
    v_tax FLOAT;
    v_untaxed FLOAT;
    v_subtotal FLOAT;
BEGIN
    IF v_industry_id IS NULL OR NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Valid industry_id is required.');
        RETURN;
    END IF;

    IF v_start_date IS NULL OR v_end_date IS NULL OR v_end_date < v_start_date THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Valid start_date and end_date are required.');
        RETURN;
    END IF;

    SELECT id INTO v_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;

    IF v_name IS NULL THEN
        v_name := 'SUB-' || TO_CHAR(CURRENT_DATE, 'YYYYMMDD') || '-' || COALESCE((SELECT MAX(id) + 1 FROM subscriptions), 1);
    END IF;

    INSERT INTO subscriptions (
        name, status_id, auto_renew, industry_id, start_date, end_date,
        is_invoice_cancelled, mobile_user_id, tax_included, create_date
    )
    VALUES (
        v_name, v_status_id, v_auto_renew, v_industry_id, v_start_date, v_end_date,
        FALSE, v_mobile_user_id, v_tax_included, CURRENT_DATE
    )
    RETURNING id INTO v_sub_id;

    IF local_result::jsonb ? 'lines' AND json_typeof(local_result->'lines') = 'array' THEN
        FOR v_line IN SELECT * FROM json_array_elements(local_result->'lines')
        LOOP
            v_qty := COALESCE((v_line->>'quantity')::FLOAT, 1.0);
            v_price := COALESCE((v_line->>'price')::FLOAT, 0.0);
            v_tax := COALESCE((v_line->>'tax_amount')::FLOAT, 0.0);
            v_untaxed := v_qty * v_price;
            v_subtotal := v_untaxed + v_tax;

            INSERT INTO subscriptions_line (
                subscriptions_id, product_id, quantity, price, untaxed_amount, tax_amount, subtotal
            )
            VALUES (
                v_sub_id, (v_line->>'product_id')::INT, v_qty, v_price, v_untaxed, v_tax, v_subtotal
            );
        END LOOP;
    END IF;

    result := json_build_object(
        'code', 0,
        'status', TRUE,
        'id', v_sub_id,
        'message', 'Subscription created successfully.'
    );
END;
$$;


CREATE OR REPLACE PROCEDURE public.update_subscription(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription record not found.');
        RETURN;
    END IF;

    UPDATE subscriptions
    SET
        name = COALESCE(NULLIF(TRIM(local_result->>'name'), ''), name),
        industry_id = COALESCE((local_result->>'industry_id')::INT, industry_id),
        mobile_user_id = COALESCE((local_result->>'mobile_user_id')::INT, mobile_user_id),
        start_date = COALESCE((local_result->>'start_date')::DATE, start_date),
        end_date = COALESCE((local_result->>'end_date')::DATE, end_date),
        auto_renew = COALESCE((local_result->>'auto_renew')::BOOLEAN, auto_renew),
        tax_included = COALESCE((local_result->>'tax_included')::BOOLEAN, tax_included)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Subscription updated successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.set_subscription_status(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_target TEXT := LOWER(TRIM(result->>'target_status'));
    v_status_id INT;
    v_industry_id INT;
    v_user_id INT;
    v_role_id INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription record not found.');
        RETURN;
    END IF;

    SELECT id INTO v_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = v_target LIMIT 1;
    IF v_status_id IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Invalid subscription status: ' || COALESCE(v_target, ''));
        RETURN;
    END IF;

    SELECT industry_id, mobile_user_id INTO v_industry_id, v_user_id FROM subscriptions WHERE id = v_id;

    UPDATE subscriptions SET status_id = v_status_id WHERE id = v_id;

    IF v_target IN ('active', 'live') AND v_industry_id IS NOT NULL AND v_user_id IS NOT NULL THEN
        SELECT id INTO v_role_id FROM user_role WHERE LOWER(TRIM(name)) = 'owner' AND industry_id IS NULL LIMIT 1;
        IF NOT EXISTS (
            SELECT 1 FROM mobile_users_industry_rel WHERE industry_id = v_industry_id AND mobile_user_id = v_user_id
        ) THEN
            INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
            VALUES (v_industry_id, v_user_id, v_role_id);
        END IF;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Subscription status updated to ' || v_target || '.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.renew_subscription(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_new_end_date DATE := (result->>'new_end_date')::DATE;
    v_new_start_date DATE := (result->>'new_start_date')::DATE;
    v_active_status_id INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription record not found.');
        RETURN;
    END IF;

    IF v_new_end_date IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'new_end_date is required.');
        RETURN;
    END IF;

    SELECT id INTO v_active_status_id FROM subscriptions_status_master WHERE LOWER(TRIM(name)) = 'active' LIMIT 1;

    UPDATE subscriptions
    SET
        start_date = COALESCE(v_new_start_date, start_date),
        end_date = v_new_end_date,
        auto_renew = COALESCE((result->>'auto_renew')::BOOLEAN, auto_renew),
        status_id = COALESCE(v_active_status_id, status_id)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Subscription renewed successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_industry_id INT := (result->>'industry_id')::INT;
    v_status_id INT := (result->>'status_id')::INT;
    v_column TEXT := NULLIF(TRIM(result->>'column'), '');
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_total INT;
    v_records JSON;
BEGIN
    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', sub.id,
            'name', sub.name,
            'status_id', sub.status_id,
            'status_name', ssm.name,
            'auto_renew', COALESCE(sub.auto_renew, FALSE),
            'industry_id', sub.industry_id,
            'industry_name', ind.name,
            'industry_type', ind.industry_type,
            'mobile_user_id', sub.mobile_user_id,
            'dealer_name', mu.name,
            'start_date', sub.start_date,
            'end_date', sub.end_date,
            'tax_included', COALESCE(sub.tax_included, TRUE),
            'create_date', sub.create_date,
            'total_amount', COALESCE((SELECT SUM(sl.subtotal) FROM subscriptions_line sl WHERE sl.subscriptions_id = sub.id), 0.0)
        ) AS row_data
        FROM subscriptions sub
        LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
        LEFT JOIN industry ind ON ind.id = sub.industry_id
        LEFT JOIN mobile_users mu ON mu.id = sub.mobile_user_id
        WHERE (v_industry_id IS NULL OR sub.industry_id = v_industry_id)
          AND (v_status_id IS NULL OR sub.status_id = v_status_id)
          AND (
              v_search IS NULL OR (
                  (v_column = 'name' AND sub.name ILIKE '%' || v_search || '%') OR
                  (v_column = 'industry' AND ind.name ILIKE '%' || v_search || '%') OR
                  (v_column = 'status' AND ssm.name ILIKE '%' || v_search || '%') OR
                  (v_column IS NULL AND (sub.name ILIKE '%' || v_search || '%' OR COALESCE(ind.name, '') ILIKE '%' || v_search || '%'))
              )
          )
        ORDER BY sub.id DESC
    ) subq;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_form(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_rec JSON;
BEGIN
    SELECT json_build_object(
        'id', sub.id,
        'name', sub.name,
        'status_id', sub.status_id,
        'status_name', ssm.name,
        'auto_renew', COALESCE(sub.auto_renew, FALSE),
        'industry_id', sub.industry_id,
        'industry_name', ind.name,
        'mobile_user_id', sub.mobile_user_id,
        'dealer_name', mu.name,
        'start_date', sub.start_date,
        'end_date', sub.end_date,
        'tax_included', COALESCE(sub.tax_included, TRUE),
        'create_date', sub.create_date,
        'lines', COALESCE((
            SELECT json_agg(json_build_object(
                'id', sl.id,
                'product_id', sl.product_id,
                'product_name', p.name,
                'quantity', sl.quantity,
                'price', sl.price,
                'untaxed_amount', sl.untaxed_amount,
                'tax_amount', sl.tax_amount,
                'subtotal', sl.subtotal
            ) ORDER BY sl.id)
            FROM subscriptions_line sl
            LEFT JOIN product_product p ON p.id = sl.product_id
            WHERE sl.subscriptions_id = sub.id
        ), '[]'::json)
    )
    INTO v_rec
    FROM subscriptions sub
    LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id
    LEFT JOIN industry ind ON ind.id = sub.industry_id
    LEFT JOIN mobile_users mu ON mu.id = sub.mobile_user_id
    WHERE sub.id = v_id;

    IF v_rec IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription record not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_rec);
END;
$$;


CREATE OR REPLACE PROCEDURE public.delete_subscription(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription record not found.');
        RETURN;
    END IF;

    DELETE FROM subscription_payment WHERE subscription_id = v_id;
    DELETE FROM subscriptions_line WHERE subscriptions_id = v_id;
    DELETE FROM subscriptions WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'message', 'Subscription deleted successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_dropdown_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', id, 'name', name, 'industry_id', industry_id) ORDER BY id DESC), '[]'::json)
    INTO v_records
    FROM subscriptions;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_status_dropdown(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', id, 'name', name) ORDER BY id), '[]'::json)
    INTO v_records
    FROM subscriptions_status_master;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_dealer_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', id, 'name', name, 'email', email) ORDER BY name), '[]'::json)
    INTO v_records
    FROM mobile_users
    WHERE COALESCE(is_dealer, FALSE) = TRUE
      AND (v_search IS NULL OR name ILIKE '%' || v_search || '%' OR email ILIKE '%' || v_search || '%');

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_admin_dashboard_stats(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_total_industries INT;
    v_active_industries INT;
    v_manufacturing INT;
    v_service INT;
    v_hybrid INT;
    v_total_subscriptions INT;
    v_active_subscriptions INT;
    v_live_subscriptions INT;
    v_expired_subscriptions INT;
    v_draft_subscriptions INT;
    v_cancelled_subscriptions INT;
    v_expiring_soon INT;
    v_total_revenue FLOAT;
    v_completed_payments INT;
    v_total_admin_users INT;
    v_total_plans INT;
    v_recent_payments JSON;
BEGIN
    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE COALESCE(is_active, TRUE) = TRUE),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(industry_type, 'manufacturing')) = 'manufacturing'),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(industry_type, '')) = 'service'),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(industry_type, '')) = 'hybrid')
    INTO v_total_industries, v_active_industries, v_manufacturing, v_service, v_hybrid
    FROM industry;

    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'active'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'live'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'expired'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'draft'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) = 'cancelled'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(ssm.name)) IN ('active', 'live') AND sub.end_date BETWEEN CURRENT_DATE AND CURRENT_DATE + INTERVAL '30 days')
    INTO
        v_total_subscriptions, v_active_subscriptions, v_live_subscriptions,
        v_expired_subscriptions, v_draft_subscriptions, v_cancelled_subscriptions, v_expiring_soon
    FROM subscriptions sub
    LEFT JOIN subscriptions_status_master ssm ON ssm.id = sub.status_id;

    SELECT COALESCE(SUM(amount), 0.0), COUNT(*)
    INTO v_total_revenue, v_completed_payments
    FROM subscription_payment
    WHERE status = 'completed';

    SELECT COUNT(*) INTO v_total_admin_users
    FROM mobile_users mu
    JOIN user_type ut ON ut.id = mu.type_id
    WHERE LOWER(TRIM(ut.name)) = 'admin';

    SELECT COUNT(*) INTO v_total_plans
    FROM product_product
    WHERE is_service_product = TRUE AND COALESCE(is_active, TRUE) = TRUE;

    SELECT COALESCE(json_agg(row_data), '[]'::json)
    INTO v_recent_payments
    FROM (
        SELECT json_build_object(
            'id', sp.id,
            'subscription_id', sp.subscription_id,
            'industry_id', sp.industry_id,
            'industry_name', ind.name,
            'amount', sp.amount,
            'currency', sp.currency,
            'status', sp.status,
            'payment_date', sp.payment_date,
            'transaction_reference', sp.transaction_reference
        ) AS row_data
        FROM subscription_payment sp
        LEFT JOIN industry ind ON ind.id = sp.industry_id
        ORDER BY sp.id DESC
        LIMIT 10
    ) p;

    result := json_build_object(
        'code', 0,
        'status', TRUE,
        'data', json_build_object(
            'industries', json_build_object(
                'total', COALESCE(v_total_industries, 0),
                'active', COALESCE(v_active_industries, 0),
                'by_type', json_build_object(
                    'manufacturing', COALESCE(v_manufacturing, 0),
                    'service', COALESCE(v_service, 0),
                    'hybrid', COALESCE(v_hybrid, 0)
                )
            ),
            'subscriptions', json_build_object(
                'total', COALESCE(v_total_subscriptions, 0),
                'draft', COALESCE(v_draft_subscriptions, 0),
                'active', COALESCE(v_active_subscriptions, 0),
                'live', COALESCE(v_live_subscriptions, 0),
                'expired', COALESCE(v_expired_subscriptions, 0),
                'cancelled', COALESCE(v_cancelled_subscriptions, 0),
                'expiring_soon', COALESCE(v_expiring_soon, 0)
            ),
            'payments', json_build_object(
                'total_revenue', COALESCE(v_total_revenue, 0.0),
                'completed_count', COALESCE(v_completed_payments, 0),
                'recent', COALESCE(v_recent_payments, '[]'::json)
            ),
            'total_admin_users', COALESCE(v_total_admin_users, 0),
            'total_plans', COALESCE(v_total_plans, 0)
        )
    );
END;
$$;
