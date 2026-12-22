-- 1. Create Invoice-Payment Allocation (delegates to reconcile_invoice_payment)
DROP PROCEDURE IF EXISTS public.create_account_move_payment_rel;
CREATE OR REPLACE PROCEDURE public.create_account_move_payment_rel(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_payment_id INT := (local_result->>'payment_id')::INT;
    v_amount NUMERIC := COALESCE((local_result->>'amount')::NUMERIC, (local_result->>'allocated_amount')::NUMERIC, 0.0);
BEGIN
    IF v_move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    IF v_payment_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    IF v_amount IS NULL OR v_amount <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Allocation amount must be greater than 0.');
        RETURN;
    END IF;

    -- Delegate to core accounting reconciliation engine
    CALL public.reconcile_invoice_payment(v_move_id, v_payment_id, v_amount, result);
END;
$BODY$;


-- 2. Update Invoice-Payment Allocation
DROP PROCEDURE IF EXISTS public.update_account_move_payment_rel;
CREATE OR REPLACE PROCEDURE public.update_account_move_payment_rel(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'id')::INT, (local_result->>'rec_id')::INT);
    v_move_id INT := (local_result->>'move_id')::INT;
    v_payment_id INT := (local_result->>'payment_id')::INT;
    v_amount NUMERIC := COALESCE((local_result->>'amount')::NUMERIC, (local_result->>'allocated_amount')::NUMERIC);
    v_rec RECORD;
    v_unrec_res JSONB;
BEGIN
    IF v_id IS NULL AND (v_move_id IS NULL OR v_payment_id IS NULL) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Allocation ID or (move_id and payment_id) is required.');
        RETURN;
    END IF;

    SELECT pr.id, aml_inv.move_id, p.id AS payment_id
    INTO v_rec
    FROM public.account_partial_reconcile pr
    JOIN public.account_move_line aml_inv ON (aml_inv.id = pr.debit_move_line_id OR aml_inv.id = pr.credit_move_line_id)
    JOIN public.account_move_line aml_pmt ON (aml_pmt.id = pr.debit_move_line_id OR aml_pmt.id = pr.credit_move_line_id)
    JOIN public.account_payment p ON p.move_id = aml_pmt.move_id
    WHERE aml_inv.id <> aml_pmt.id
      AND ((v_id IS NOT NULL AND pr.id = v_id) OR (v_move_id IS NOT NULL AND v_payment_id IS NOT NULL AND aml_inv.move_id = v_move_id AND p.id = v_payment_id))
    LIMIT 1;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Allocation record not found.');
        RETURN;
    END IF;

    IF v_amount IS NULL OR v_amount <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Allocation amount must be greater than 0.');
        RETURN;
    END IF;

    -- Unreconcile old partial allocation
    CALL public.unreconcile_move_lines(v_rec.id, v_unrec_res);

    -- Re-reconcile with updated amount
    CALL public.reconcile_invoice_payment(
        COALESCE(v_move_id, v_rec.move_id),
        COALESCE(v_payment_id, v_rec.payment_id),
        v_amount,
        result
    );
END;
$BODY$;


-- 3. Delete Invoice-Payment Allocation (unreconcile)
DROP PROCEDURE IF EXISTS public.delete_account_move_payment_rel;
CREATE OR REPLACE PROCEDURE public.delete_account_move_payment_rel(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_move_id INT := (local_result->>'move_id')::INT;
    v_payment_id INT := (local_result->>'payment_id')::INT;
    v_target_id INT;
BEGIN
    IF v_id IS NOT NULL THEN
        v_target_id := v_id;
    ELSIF v_move_id IS NOT NULL AND v_payment_id IS NOT NULL THEN
        SELECT pr.id INTO v_target_id
        FROM public.account_partial_reconcile pr
        JOIN public.account_move_line aml_inv ON (aml_inv.id = pr.debit_move_line_id OR aml_inv.id = pr.credit_move_line_id)
        JOIN public.account_move_line aml_pmt ON (aml_pmt.id = pr.debit_move_line_id OR aml_pmt.id = pr.credit_move_line_id)
        JOIN public.account_payment p ON p.move_id = aml_pmt.move_id
        WHERE aml_inv.id <> aml_pmt.id
          AND aml_inv.move_id = v_move_id
          AND p.id = v_payment_id
        LIMIT 1;
    END IF;

    IF v_target_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Allocation record not found.');
        RETURN;
    END IF;

    CALL public.unreconcile_move_lines(v_target_id, result);
    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Invoice-payment allocation deleted successfully.');
END;
$BODY$;


-- 4. Get Invoice-Payment Allocation List
DROP PROCEDURE IF EXISTS public.get_account_move_payment_rel_list;
CREATE OR REPLACE PROCEDURE public.get_account_move_payment_rel_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_payment_id INT := (local_result->>'payment_id')::INT;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(pr.id)
    INTO v_total_records
    FROM public.account_partial_reconcile pr
    JOIN public.account_move_line aml_inv ON (aml_inv.id = pr.debit_move_line_id OR aml_inv.id = pr.credit_move_line_id)
    JOIN public.account_move_line aml_pmt ON (aml_pmt.id = pr.debit_move_line_id OR aml_pmt.id = pr.credit_move_line_id)
    JOIN public.account_payment p ON p.move_id = aml_pmt.move_id
    WHERE aml_inv.id <> aml_pmt.id
      AND (v_id IS NULL OR pr.id = v_id)
      AND (v_move_id IS NULL OR aml_inv.move_id = v_move_id)
      AND (v_payment_id IS NULL OR p.id = v_payment_id);

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            pr.id,
            aml_inv.move_id,
            m.name AS move_name,
            p.id AS payment_id,
            p.name AS payment_name,
            pr.amount AS allocated_amount,
            pr.created_at,
            pr.updated_at
        FROM public.account_partial_reconcile pr
        JOIN public.account_move_line aml_inv ON (aml_inv.id = pr.debit_move_line_id OR aml_inv.id = pr.credit_move_line_id)
        JOIN public.account_move_line aml_pmt ON (aml_pmt.id = pr.debit_move_line_id OR aml_pmt.id = pr.credit_move_line_id)
        JOIN public.account_move m ON m.id = aml_inv.move_id
        JOIN public.account_payment p ON p.move_id = aml_pmt.move_id
        WHERE aml_inv.id <> aml_pmt.id
          AND (v_id IS NULL OR pr.id = v_id)
          AND (v_move_id IS NULL OR aml_inv.move_id = v_move_id)
          AND (v_payment_id IS NULL OR p.id = v_payment_id)
        ORDER BY pr.id DESC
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


-- 5. Get Available Payments for an Invoice
DROP PROCEDURE IF EXISTS public.get_available_payments_for_invoice;
CREATE OR REPLACE PROCEDURE public.get_available_payments_for_invoice(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_inv_user_id INT;
    v_inv_total NUMERIC;
    v_inv_alloc NUMERIC;
    v_inv_outstanding NUMERIC;
    v_inv_is_out BOOLEAN;
    v_records JSONB;
BEGIN
    IF v_move_id IS NOT NULL THEN
        SELECT mobile_user_id INTO v_inv_user_id FROM account_move WHERE id = v_move_id;
        IF v_mobile_user_id IS NULL THEN
            v_mobile_user_id := v_inv_user_id;
        END IF;

        SELECT COALESCE(SUM(subtotal), 0.0)::NUMERIC INTO v_inv_total FROM account_move_line WHERE move_id = v_move_id;
        SELECT COALESCE(total_paid, 0.0)::NUMERIC INTO v_inv_alloc FROM public.v_account_move_paid_totals WHERE move_id = v_move_id;
        v_inv_outstanding := GREATEST(v_inv_total - COALESCE(v_inv_alloc, 0.0), 0.0);

        -- Document direction: a Vendor Bill is an outgoing (Send) document,
        -- Customer Invoices and Debit Invoices are incoming (Receive) documents.
        SELECT (amt.name = 'Bill')
        INTO v_inv_is_out
        FROM account_move m
        LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_move_id;
        v_inv_is_out := COALESCE(v_inv_is_out, FALSE);
    ELSE
        v_inv_outstanding := 999999999.0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            p.id AS payment_id,
            p.name AS payment_name,
            p.payment_date,
            p.amount AS payment_total,
            p.browser_id,
            p.browser_day_id,
            p.daily_operation_id,
            p.shift_id,
            COALESCE(alloc.total_allocated, 0.0) AS already_allocated,
            GREATEST(p.amount - COALESCE(alloc.total_allocated, 0.0), 0.0) AS available_amount,
            LEAST(v_inv_outstanding, GREATEST(p.amount - COALESCE(alloc.total_allocated, 0.0), 0.0)) AS default_allocation_amount
        FROM account_payment p
        LEFT JOIN public.v_account_payment_allocated_totals alloc ON alloc.payment_id = p.id
        WHERE (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
          AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
          AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
          AND (v_move_id IS NULL OR COALESCE(p.is_out, FALSE) = v_inv_is_out)
          AND GREATEST(p.amount - COALESCE(alloc.total_allocated, 0.0), 0.0) > 0.0001
        ORDER BY p.id DESC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;


-- 6. Get Available Invoices for a Payment
DROP PROCEDURE IF EXISTS public.get_available_invoices_for_payment;
CREATE OR REPLACE PROCEDURE public.get_available_invoices_for_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_payment_id INT := (local_result->>'payment_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_pay_user_id INT;
    v_pay_total NUMERIC;
    v_pay_alloc NUMERIC;
    v_pay_remaining NUMERIC;
    v_pay_is_out BOOLEAN;
    v_records JSONB;
BEGIN
    IF v_payment_id IS NOT NULL THEN
        SELECT mobile_user_id, COALESCE(amount, 0.0)::NUMERIC, COALESCE(is_out, FALSE)
        INTO v_pay_user_id, v_pay_total, v_pay_is_out
        FROM account_payment WHERE id = v_payment_id;
        IF v_mobile_user_id IS NULL THEN
            v_mobile_user_id := v_pay_user_id;
        END IF;

        SELECT COALESCE(total_allocated, 0.0)::NUMERIC INTO v_pay_alloc FROM public.v_account_payment_allocated_totals WHERE payment_id = v_payment_id;
        v_pay_remaining := GREATEST(v_pay_total - COALESCE(v_pay_alloc, 0.0), 0.0);
    ELSE
        v_pay_remaining := 999999999.0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            m.id AS move_id,
            m.name AS move_name,
            m.move_date,
            m.browser_id,
            m.browser_day_id,
            m.daily_operation_id,
            m.shift_id,
            COALESCE(inv_sums.total_amount, 0.0) AS invoice_total,
            COALESCE(paid.total_paid, 0.0) AS already_paid,
            GREATEST(COALESCE(inv_sums.total_amount, 0.0) - COALESCE(paid.total_paid, 0.0), 0.0) AS outstanding_amount,
            LEAST(v_pay_remaining, GREATEST(COALESCE(inv_sums.total_amount, 0.0) - COALESCE(paid.total_paid, 0.0), 0.0)) AS default_allocation_amount
        FROM account_move m
        JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
        JOIN (
            SELECT move_id, SUM(subtotal)::NUMERIC AS total_amount
            FROM account_move_line
            WHERE exclude_from_invoice_tab = FALSE
            GROUP BY move_id
        ) inv_sums ON inv_sums.move_id = m.id
        LEFT JOIN public.v_account_move_paid_totals paid ON paid.move_id = m.id
        WHERE LOWER(ams.name) = 'confirmed'
          AND (v_payment_id IS NULL OR (COALESCE(amt.name, '') = 'Bill') = v_pay_is_out)
        AND (v_mobile_user_id IS NULL OR m.mobile_user_id = v_mobile_user_id)
          AND (v_browser_id IS NULL OR m.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR m.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR m.daily_operation_id = v_daily_operation_id)
          AND (v_shift_id IS NULL OR m.shift_id = v_shift_id)
          AND GREATEST(inv_sums.total_amount - COALESCE(paid.total_paid, 0.0), 0.0) > 0.0001
        ORDER BY m.id DESC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;
