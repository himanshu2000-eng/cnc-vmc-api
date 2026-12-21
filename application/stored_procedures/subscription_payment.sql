-- Subscription Payments Stored Procedures

CREATE OR REPLACE PROCEDURE public.record_subscription_payment(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_sub_id INT := (result->>'subscription_id')::INT;
    v_industry_id INT := (result->>'industry_id')::INT;
    v_payment_type_id INT := (result->>'payment_type_id')::INT;
    v_amount FLOAT := (result->>'amount')::FLOAT;
    v_currency TEXT := COALESCE(NULLIF(TRIM(result->>'currency'), ''), 'INR');
    v_tx_ref TEXT := NULLIF(TRIM(result->>'transaction_reference'), '');
    v_pay_date DATE := COALESCE((result->>'payment_date')::DATE, CURRENT_DATE);
    v_status TEXT := COALESCE(NULLIF(LOWER(TRIM(result->>'status')), ''), 'completed');
    v_notes TEXT := NULLIF(TRIM(result->>'notes'), '');
    v_created_by INT := (result->>'created_by')::INT;
    v_new_id INT;
BEGIN
    IF v_sub_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = v_sub_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Valid subscription_id is required.');
        RETURN;
    END IF;

    IF v_industry_id IS NULL THEN
        SELECT industry_id INTO v_industry_id FROM subscriptions WHERE id = v_sub_id;
    END IF;

    INSERT INTO subscription_payment (
        subscription_id, industry_id, payment_type_id, amount, currency,
        transaction_reference, payment_date, status, notes, created_by
    )
    VALUES (
        v_sub_id, v_industry_id, v_payment_type_id, v_amount, v_currency,
        v_tx_ref, v_pay_date, v_status, v_notes, v_created_by
    )
    RETURNING id INTO v_new_id;

    result := json_build_object(
        'code', 0,
        'status', TRUE,
        'id', v_new_id,
        'message', 'Subscription payment recorded successfully.'
    );
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_payment_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_sub_id INT := (result->>'subscription_id')::INT;
    v_industry_id INT := (result->>'industry_id')::INT;
    v_status TEXT := NULLIF(LOWER(TRIM(result->>'status')), '');
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_total INT;
    v_records JSON;
BEGIN
    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', sp.id,
            'subscription_id', sp.subscription_id,
            'subscription_name', sub.name,
            'industry_id', sp.industry_id,
            'industry_name', ind.name,
            'payment_type_id', sp.payment_type_id,
            'payment_type_name', pt.name,
            'amount', sp.amount,
            'currency', sp.currency,
            'transaction_reference', sp.transaction_reference,
            'payment_date', sp.payment_date,
            'status', sp.status,
            'notes', sp.notes,
            'created_at', sp.created_at
        ) AS row_data
        FROM subscription_payment sp
        LEFT JOIN subscriptions sub ON sub.id = sp.subscription_id
        LEFT JOIN industry ind ON ind.id = sp.industry_id
        LEFT JOIN payment_type pt ON pt.id = sp.payment_type_id
        WHERE (v_sub_id IS NULL OR sp.subscription_id = v_sub_id)
          AND (v_industry_id IS NULL OR sp.industry_id = v_industry_id)
          AND (v_status IS NULL OR LOWER(sp.status) = v_status)
          AND (
              v_search IS NULL OR
              COALESCE(sp.transaction_reference, '') ILIKE '%' || v_search || '%' OR
              COALESCE(ind.name, '') ILIKE '%' || v_search || '%' OR
              COALESCE(sub.name, '') ILIKE '%' || v_search || '%'
          )
        ORDER BY sp.id DESC
    ) q;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_subscription_payment_form(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_rec JSON;
BEGIN
    SELECT json_build_object(
        'id', sp.id,
        'subscription_id', sp.subscription_id,
        'subscription_name', sub.name,
        'industry_id', sp.industry_id,
        'industry_name', ind.name,
        'payment_type_id', sp.payment_type_id,
        'payment_type_name', pt.name,
        'amount', sp.amount,
        'currency', sp.currency,
        'transaction_reference', sp.transaction_reference,
        'payment_date', sp.payment_date,
        'status', sp.status,
        'notes', sp.notes,
        'created_by', sp.created_by,
        'created_at', sp.created_at
    )
    INTO v_rec
    FROM subscription_payment sp
    LEFT JOIN subscriptions sub ON sub.id = sp.subscription_id
    LEFT JOIN industry ind ON ind.id = sp.industry_id
    LEFT JOIN payment_type pt ON pt.id = sp.payment_type_id
    WHERE sp.id = v_id;

    IF v_rec IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription payment record not found.');
        RETURN;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_rec);
END;
$$;


CREATE OR REPLACE PROCEDURE public.update_subscription_payment_status(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
    v_status TEXT := LOWER(TRIM(result->>'status'));
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM subscription_payment WHERE id = v_id) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Subscription payment record not found.');
        RETURN;
    END IF;

    UPDATE subscription_payment
    SET
        status = v_status,
        notes = COALESCE(NULLIF(TRIM(result->>'notes'), ''), notes)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Payment status updated successfully.');
END;
$$;

