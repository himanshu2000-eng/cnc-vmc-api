-- ============================================================================
-- Odoo 20-Style Journal-Item Payment Reconciliation Engine
-- ============================================================================

-- 1. Helper function: Get journal item residual amount
DROP FUNCTION IF EXISTS public.get_account_move_line_residual(INT);
CREATE OR REPLACE FUNCTION public.get_account_move_line_residual(p_line_id INT)
RETURNS NUMERIC(14, 2)
LANGUAGE 'plpgsql'
STABLE
AS $BODY$
DECLARE
    v_line RECORD;
    v_reconciled NUMERIC(14, 2) := 0.0;
    v_residual NUMERIC(14, 2) := 0.0;
BEGIN
    SELECT id, debit, credit, line_type, account_id
    INTO v_line
    FROM account_move_line
    WHERE id = p_line_id;

    IF v_line.id IS NULL THEN
        RETURN 0.0;
    END IF;

    IF COALESCE(v_line.debit, 0.0) > 0 THEN
        SELECT COALESCE(SUM(amount), 0.0)
        INTO v_reconciled
        FROM account_partial_reconcile
        WHERE debit_move_line_id = p_line_id;

        v_residual := GREATEST(ROUND(v_line.debit::numeric, 2) - ROUND(v_reconciled::numeric, 2), 0.0);
    ELSIF COALESCE(v_line.credit, 0.0) > 0 THEN
        SELECT COALESCE(SUM(amount), 0.0)
        INTO v_reconciled
        FROM account_partial_reconcile
        WHERE credit_move_line_id = p_line_id;

        v_residual := GREATEST(ROUND(v_line.credit::numeric, 2) - ROUND(v_reconciled::numeric, 2), 0.0);
    ELSE
        v_residual := 0.0;
    END IF;

    RETURN v_residual;
END;
$BODY$;


-- 2. Core Reconcile Move Lines Procedure
DROP PROCEDURE IF EXISTS public.reconcile_move_lines(INT, INT, NUMERIC, JSON);
DROP PROCEDURE IF EXISTS public.reconcile_move_lines(INT, INT, NUMERIC, JSONB);
DROP PROCEDURE IF EXISTS public.reconcile_move_lines(INT, INT, NUMERIC);
CREATE OR REPLACE PROCEDURE public.reconcile_move_lines(
    IN p_debit_line_id INT,
    IN p_credit_line_id INT,
    IN p_amount NUMERIC,
    INOUT result JSON)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_debit_line RECORD;
    v_credit_line RECORD;
    v_debit_reconciled NUMERIC(14, 2) := 0.0;
    v_credit_reconciled NUMERIC(14, 2) := 0.0;
    v_debit_residual NUMERIC(14, 2) := 0.0;
    v_credit_residual NUMERIC(14, 2) := 0.0;
    v_alloc_amount NUMERIC(14, 2);
    v_partial_id INT;
    v_full_reconcile_id INT := NULL;
    v_full_seq_name VARCHAR;
    v_rem_debit NUMERIC(14, 2);
    v_rem_credit NUMERIC(14, 2);
    v_year VARCHAR(4);
    v_next_full_seq INT;
    v_reconciled_line_ids INT[];
    v_reconciled_partial_ids INT[];
    v_has_outstanding BOOLEAN := FALSE;
BEGIN

    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    -- Basic validation
    IF p_debit_line_id IS NULL OR p_credit_line_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit and credit line IDs are required for reconciliation.');
        RETURN;
    END IF;

    IF p_debit_line_id = p_credit_line_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot reconcile a journal item against itself.');
        RETURN;
    END IF;

    -- Ensure transaction-safe row locking in consistent ID order to avoid deadlocks
    IF p_debit_line_id < p_credit_line_id THEN
        SELECT * INTO v_debit_line FROM account_move_line WHERE id = p_debit_line_id FOR UPDATE;
        SELECT * INTO v_credit_line FROM account_move_line WHERE id = p_credit_line_id FOR UPDATE;
    ELSE
        SELECT * INTO v_credit_line FROM account_move_line WHERE id = p_credit_line_id FOR UPDATE;
        SELECT * INTO v_debit_line FROM account_move_line WHERE id = p_debit_line_id FOR UPDATE;
    END IF;

    IF v_debit_line.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit journal item not found.');
        RETURN;
    END IF;

    IF v_credit_line.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Credit journal item not found.');
        RETURN;
    END IF;

    -- Check debit / credit directions
    IF COALESCE(v_debit_line.debit, 0.0) <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Specified debit journal item does not have a positive debit balance.');
        RETURN;
    END IF;

    IF COALESCE(v_credit_line.credit, 0.0) <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Specified credit journal item does not have a positive credit balance.');
        RETURN;
    END IF;

    -- Validate compatible accounts
    IF v_debit_line.account_id IS DISTINCT FROM v_credit_line.account_id THEN
        DECLARE
            v_debit_type_code VARCHAR;
            v_credit_type_code VARCHAR;
        BEGIN
            SELECT at.code INTO v_debit_type_code
            FROM account_account a
            JOIN account_type at ON at.id = a.account_type_id
            WHERE a.id = v_debit_line.account_id;

            SELECT at.code INTO v_credit_type_code
            FROM account_account a
            JOIN account_type at ON at.id = a.account_type_id
            WHERE a.id = v_credit_line.account_id;

            IF v_debit_type_code IS DISTINCT FROM v_credit_type_code
               OR v_debit_type_code NOT IN ('asset_receivable', 'liability_payable') THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Incompatible accounts for reconciliation (' || COALESCE(v_debit_type_code, 'none') || ' vs ' || COALESCE(v_credit_type_code, 'none') || ').'
                );
                RETURN;
            END IF;
        END;
    END IF;

    -- Validate same mobile_user_id (partner)
    IF v_debit_line.mobile_user_id IS NOT NULL
       AND v_credit_line.mobile_user_id IS NOT NULL
       AND v_debit_line.mobile_user_id != v_credit_line.mobile_user_id THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot reconcile journal items belonging to different partners (' || v_debit_line.mobile_user_id::TEXT || ' vs ' || v_credit_line.mobile_user_id::TEXT || ').'
        );
        RETURN;
    END IF;

    -- Calculate current residuals
    SELECT COALESCE(SUM(amount), 0.0) INTO v_debit_reconciled
    FROM account_partial_reconcile
    WHERE debit_move_line_id = p_debit_line_id;

    SELECT COALESCE(SUM(amount), 0.0) INTO v_credit_reconciled
    FROM account_partial_reconcile
    WHERE credit_move_line_id = p_credit_line_id;

    v_debit_residual := GREATEST(ROUND(v_debit_line.debit::numeric, 2) - ROUND(v_debit_reconciled::numeric, 2), 0.0);
    v_credit_residual := GREATEST(ROUND(v_credit_line.credit::numeric, 2) - ROUND(v_credit_reconciled::numeric, 2), 0.0);

    IF v_debit_residual <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit journal item is already fully reconciled.');
        RETURN;
    END IF;

    IF v_credit_residual <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Credit journal item is already fully reconciled.');
        RETURN;
    END IF;

    -- Allowable allocation calculation
    IF p_amount IS NOT NULL AND p_amount > 0.0 THEN
        IF ROUND(p_amount::numeric, 2) > v_debit_residual THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Requested allocation amount (' || p_amount::TEXT || ') exceeds debit line residual (' || v_debit_residual::TEXT || ').'
            );
            RETURN;
        END IF;

        IF ROUND(p_amount::numeric, 2) > v_credit_residual THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Requested allocation amount (' || p_amount::TEXT || ') exceeds credit line residual (' || v_credit_residual::TEXT || ').'
            );
            RETURN;
        END IF;

        v_alloc_amount := ROUND(p_amount::numeric, 2);
    ELSE
        v_alloc_amount := LEAST(v_debit_residual, v_credit_residual);
    END IF;

    IF v_alloc_amount <= 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reconciliation amount must be greater than zero.');
        RETURN;
    END IF;

    -- Insert into account_partial_reconcile
    INSERT INTO account_partial_reconcile (
        debit_move_line_id,
        credit_move_line_id,
        amount,
        created_at,
        updated_at
    ) VALUES (
        p_debit_line_id,
        p_credit_line_id,
        v_alloc_amount,
        NOW() AT TIME ZONE 'UTC',
        NOW() AT TIME ZONE 'UTC'
    ) RETURNING id INTO v_partial_id;

    -- Calculate remaining residuals after this allocation
    v_rem_debit := v_debit_residual - v_alloc_amount;
    v_rem_credit := v_credit_residual - v_alloc_amount;

    -- Check if both lines are now fully settled -> generate account_full_reconcile
    -- IF v_rem_debit = 0.0 AND v_rem_credit = 0.0 THEN
    --     v_year := TO_CHAR(CURRENT_DATE, 'YYYY');
    --     PERFORM pg_advisory_xact_lock(hashtext('account_full_reconcile_' || v_year));

    --     SELECT COALESCE(MAX(RIGHT(name, 5)::INT), 0) + 1
    --     INTO v_next_full_seq
    --     FROM account_full_reconcile
    --     WHERE name LIKE 'REC/' || v_year || '/%' AND RIGHT(name, 5) ~ '^[0-9]{5}$';

    --     v_full_seq_name := 'REC/' || v_year || '/' || LPAD(v_next_full_seq::TEXT, 5, '0');

    --     INSERT INTO account_full_reconcile (name, created_at, updated_at)
    --     VALUES (v_full_seq_name, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC')
    --     RETURNING id INTO v_full_reconcile_id;

    --     -- Update full_reconcile_id on lines and partials
    --     UPDATE account_move_line SET full_reconcile_id = v_full_reconcile_id WHERE id IN (p_debit_line_id, p_credit_line_id);
    --     UPDATE account_partial_reconcile SET full_reconcile_id = v_full_reconcile_id WHERE id = v_partial_id;
    -- END IF;
    IF v_rem_debit = 0.0 AND v_rem_credit = 0.0 THEN

        WITH RECURSIVE reconciliation_lines AS (
            SELECT p_debit_line_id AS id
            UNION
            SELECT p_credit_line_id
            UNION
            SELECT CASE
                WHEN apr.debit_move_line_id = rl.id THEN apr.credit_move_line_id
                ELSE apr.debit_move_line_id
            END
            FROM reconciliation_lines rl
            JOIN account_partial_reconcile apr
                ON apr.debit_move_line_id = rl.id
                OR apr.credit_move_line_id = rl.id
        ),
        reconciliation_partials AS (
            SELECT DISTINCT apr.id
            FROM account_partial_reconcile apr
            WHERE apr.debit_move_line_id IN (SELECT id FROM reconciliation_lines)
            OR apr.credit_move_line_id IN (SELECT id FROM reconciliation_lines)
        )
        SELECT
            ARRAY(SELECT id FROM reconciliation_lines),
            ARRAY(SELECT id FROM reconciliation_partials)
        INTO v_reconciled_line_ids, v_reconciled_partial_ids;

        PERFORM 1
        FROM account_move_line
        WHERE id = ANY(v_reconciled_line_ids)
        ORDER BY id
        FOR UPDATE;

        SELECT EXISTS (
            SELECT 1
            FROM account_move_line aml
            WHERE aml.id = ANY(v_reconciled_line_ids)
            AND (
                (
                    COALESCE(aml.debit, 0) > 0
                    AND ROUND(aml.debit::NUMERIC - COALESCE((
                        SELECT SUM(apr.amount)
                        FROM account_partial_reconcile apr
                        WHERE apr.debit_move_line_id = aml.id
                    ), 0)::NUMERIC, 2) > 0
                )
                OR
                (
                    COALESCE(aml.credit, 0) > 0
                    AND ROUND(aml.credit::NUMERIC - COALESCE((
                        SELECT SUM(apr.amount)
                        FROM account_partial_reconcile apr
                        WHERE apr.credit_move_line_id = aml.id
                    ), 0)::NUMERIC, 2) > 0
                )
            )
        )
        INTO v_has_outstanding;

        IF NOT v_has_outstanding THEN

            v_year := TO_CHAR(CURRENT_DATE, 'YYYY');

            PERFORM pg_advisory_xact_lock(hashtext('account_full_reconcile_' || v_year));

            SELECT COALESCE(MAX(RIGHT(name, 5)::INT), 0) + 1
            INTO v_next_full_seq
            FROM account_full_reconcile
            WHERE name LIKE 'REC/' || v_year || '/%'
            AND RIGHT(name, 5) ~ '^[0-9]{5}$';

            v_full_seq_name := 'REC/' || v_year || '/' || LPAD(v_next_full_seq::TEXT, 5, '0');

            IF EXISTS (
                SELECT 1
                FROM account_move_line
                WHERE id = ANY(v_reconciled_line_ids)
                AND full_reconcile_id IS NOT NULL
            ) OR EXISTS (
                SELECT 1
                FROM account_partial_reconcile
                WHERE id = ANY(v_reconciled_partial_ids)
                AND full_reconcile_id IS NOT NULL
            ) THEN
                RAISE EXCEPTION 'Connected reconciliation group already has a Full Reconcile ID.';
            END IF;

            INSERT INTO account_full_reconcile (name, created_at, updated_at)
            VALUES (v_full_seq_name, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC')
            RETURNING id INTO v_full_reconcile_id;

            UPDATE account_move_line
            SET full_reconcile_id = v_full_reconcile_id
            WHERE id = ANY(v_reconciled_line_ids);

            UPDATE account_partial_reconcile
            SET full_reconcile_id = v_full_reconcile_id
            WHERE id = ANY(v_reconciled_partial_ids);

        END IF;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Lines reconciled successfully.',
        'data', jsonb_build_object(
            'partial_reconcile_id', v_partial_id,
            'amount_reconciled', v_alloc_amount,
            'debit_residual_remaining', v_rem_debit,
            'credit_residual_remaining', v_rem_credit,
            'full_reconcile_id', v_full_reconcile_id
        )
    );
END;
$BODY$;


-- 3. Reconcile Invoice and Payment Procedure
DROP PROCEDURE IF EXISTS public.reconcile_invoice_payment(INT, INT, NUMERIC, JSON);
DROP PROCEDURE IF EXISTS public.reconcile_invoice_payment(INT, INT, NUMERIC, JSONB);
DROP PROCEDURE IF EXISTS public.reconcile_invoice_payment(INT, INT, NUMERIC);
CREATE OR REPLACE PROCEDURE public.reconcile_invoice_payment(
    IN p_invoice_id INT,
    IN p_payment_id INT,
    IN p_amount NUMERIC,
    INOUT result JSON)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_inv_move RECORD;
    v_pmt RECORD;
    v_inv_line RECORD;
    v_pmt_line RECORD;
    v_type_name VARCHAR;
    v_res JSON;
BEGIN
    IF p_invoice_id IS NULL OR p_payment_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'invoice_id and payment_id are required.');
        RETURN;
    END IF;

    -- Fetch invoice move
    SELECT m.*, amt.name AS type_name
    INTO v_inv_move
    FROM account_move m
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.id = p_invoice_id;

    IF v_inv_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Fetch payment
    SELECT * INTO v_pmt FROM account_payment WHERE id = p_payment_id;
    IF v_pmt.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    IF v_pmt.move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment has no posted accounting move.');
        RETURN;
    END IF;

    v_type_name := LOWER(TRIM(COALESCE(v_inv_move.type_name, 'invoice')));

    IF v_type_name = 'bill' THEN
        -- Vendor Bill: Bill line has CREDIT on Accounts Payable, Payment line has DEBIT on Accounts Payable
        SELECT * INTO v_inv_line
        FROM account_move_line
        WHERE move_id = p_invoice_id
          AND COALESCE(exclude_from_invoice_tab, FALSE) = TRUE
          AND line_type = 'payable'
          AND COALESCE(credit, 0.0) > 0.0
        ORDER BY id ASC LIMIT 1;

        SELECT * INTO v_pmt_line
        FROM account_move_line
        WHERE move_id = v_pmt.move_id
          AND COALESCE(exclude_from_invoice_tab, FALSE) = TRUE
          AND line_type = 'payable'
          AND COALESCE(debit, 0.0) > 0.0
        ORDER BY id ASC LIMIT 1;

        IF v_inv_line.id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payable journal item not found on Vendor Bill.');
            RETURN;
        END IF;

        IF v_pmt_line.id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payable journal item not found on Vendor Payment entry.');
            RETURN;
        END IF;

        -- Reconcile: Debit = payment line, Credit = bill line
        CALL public.reconcile_move_lines(v_pmt_line.id, v_inv_line.id, p_amount, v_res);
    ELSE
        -- Customer Invoice: Invoice line has DEBIT on Accounts Receivable, Payment line has CREDIT on Accounts Receivable
        SELECT * INTO v_inv_line
        FROM account_move_line
        WHERE move_id = p_invoice_id
          AND COALESCE(exclude_from_invoice_tab, FALSE) = TRUE
          AND line_type = 'receivable'
          AND COALESCE(debit, 0.0) > 0.0
        ORDER BY id ASC LIMIT 1;

        SELECT * INTO v_pmt_line
        FROM account_move_line
        WHERE move_id = v_pmt.move_id
          AND COALESCE(exclude_from_invoice_tab, FALSE) = TRUE
          AND line_type = 'receivable'
          AND COALESCE(credit, 0.0) > 0.0
        ORDER BY id ASC LIMIT 1;

        IF v_inv_line.id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Receivable journal item not found on Customer Invoice.');
            RETURN;
        END IF;

        IF v_pmt_line.id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Receivable journal item not found on Customer Payment entry.');
            RETURN;
        END IF;

        -- Reconcile: Debit = invoice line, Credit = payment line
        CALL public.reconcile_move_lines(v_inv_line.id, v_pmt_line.id, p_amount, v_res);
    END IF;

    result := v_res;
END;
$BODY$;


-- 4. Unreconcile Move Lines Procedure
DROP PROCEDURE IF EXISTS public.unreconcile_move_lines(INT, JSON);
DROP PROCEDURE IF EXISTS public.unreconcile_move_lines(INT, JSONB);
DROP PROCEDURE IF EXISTS public.unreconcile_move_lines(INT);
CREATE OR REPLACE PROCEDURE public.unreconcile_move_lines(
    IN p_partial_id INT,
    INOUT result JSON)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_part RECORD;
    v_full_id INT;
BEGIN
    IF p_partial_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'partial_id is required.');
        RETURN;
    END IF;

    SELECT * INTO v_part FROM account_partial_reconcile WHERE id = p_partial_id FOR UPDATE;
    IF v_part.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Partial reconcile record not found.');
        RETURN;
    END IF;

    v_full_id := v_part.full_reconcile_id;

    -- Delete partial reconcile
    DELETE FROM account_partial_reconcile WHERE id = p_partial_id;

    -- If there was a full reconcile, remove it and unlink from lines
    IF v_full_id IS NOT NULL THEN
        UPDATE account_move_line SET full_reconcile_id = NULL WHERE full_reconcile_id = v_full_id;
        UPDATE account_partial_reconcile SET full_reconcile_id = NULL WHERE full_reconcile_id = v_full_id;
        DELETE FROM account_full_reconcile WHERE id = v_full_id;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Unreconciled successfully.',
        'data', jsonb_build_object('partial_id', p_partial_id)
    );
END;
$BODY$;


-- 5. Unreconcile All Reconciliations for a Payment
DROP PROCEDURE IF EXISTS public.unreconcile_payment(INT, JSON);
DROP PROCEDURE IF EXISTS public.unreconcile_payment(INT, JSONB);
DROP PROCEDURE IF EXISTS public.unreconcile_payment(INT);
CREATE OR REPLACE PROCEDURE public.unreconcile_payment(
    IN p_payment_id INT,
    INOUT result JSON)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_pmt RECORD;
    v_part RECORD;
    v_count INT := 0;
BEGIN
    IF p_payment_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'payment_id is required.');
        RETURN;
    END IF;

    SELECT * INTO v_pmt FROM account_payment WHERE id = p_payment_id;
    IF v_pmt.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    IF v_pmt.move_id IS NOT NULL THEN
        FOR v_part IN
            SELECT pr.id, pr.full_reconcile_id
            FROM account_partial_reconcile pr
            JOIN account_move_line aml ON aml.id IN (pr.debit_move_line_id, pr.credit_move_line_id)
            WHERE aml.move_id = v_pmt.move_id
        LOOP
            IF v_part.full_reconcile_id IS NOT NULL THEN
                UPDATE account_move_line SET full_reconcile_id = NULL WHERE full_reconcile_id = v_part.full_reconcile_id;
                UPDATE account_partial_reconcile SET full_reconcile_id = NULL WHERE full_reconcile_id = v_part.full_reconcile_id;
                DELETE FROM account_full_reconcile WHERE id = v_part.full_reconcile_id;
            END IF;

            DELETE FROM account_partial_reconcile WHERE id = v_part.id;
            v_count := v_count + 1;
        END LOOP;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Payment reconciliations undone successfully.',
        'data', jsonb_build_object('unreconciled_count', v_count)
    );
END;
$BODY$;


-- 6. Unreconcile All Reconciliations for an Invoice / Bill
DROP PROCEDURE IF EXISTS public.unreconcile_invoice(INT, JSON);
DROP PROCEDURE IF EXISTS public.unreconcile_invoice(INT, JSONB);
DROP PROCEDURE IF EXISTS public.unreconcile_invoice(INT);
CREATE OR REPLACE PROCEDURE public.unreconcile_invoice(
    IN p_move_id INT,
    INOUT result JSON)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_part RECORD;
    v_count INT := 0;
BEGIN
    IF p_move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'move_id is required.');
        RETURN;
    END IF;

    FOR v_part IN
        SELECT pr.id, pr.full_reconcile_id
        FROM account_partial_reconcile pr
        JOIN account_move_line aml ON aml.id IN (pr.debit_move_line_id, pr.credit_move_line_id)
        WHERE aml.move_id = p_move_id
    LOOP
        IF v_part.full_reconcile_id IS NOT NULL THEN
            UPDATE account_move_line SET full_reconcile_id = NULL WHERE full_reconcile_id = v_part.full_reconcile_id;
            UPDATE account_partial_reconcile SET full_reconcile_id = NULL WHERE full_reconcile_id = v_part.full_reconcile_id;
            DELETE FROM account_full_reconcile WHERE id = v_part.full_reconcile_id;
        END IF;

        DELETE FROM account_partial_reconcile WHERE id = v_part.id;
        v_count := v_count + 1;
    END LOOP;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Invoice reconciliations undone successfully.',
        'data', jsonb_build_object('unreconciled_count', v_count)
    );
END;
$BODY$;


-- 7. Optimized Views for Move Paid Totals & Payment Allocated Totals
CREATE OR REPLACE VIEW public.v_account_move_paid_totals AS
SELECT
    aml.move_id,
    ROUND(SUM(pr.amount)::numeric, 2)::FLOAT AS total_allocated,
    ROUND(SUM(pr.amount)::numeric, 2)::FLOAT AS total_paid
FROM account_move_line aml
JOIN account_partial_reconcile pr ON (
    (aml.debit > 0 AND pr.debit_move_line_id = aml.id) OR
    (aml.credit > 0 AND pr.credit_move_line_id = aml.id)
)
WHERE aml.exclude_from_invoice_tab IS TRUE
GROUP BY aml.move_id;

CREATE OR REPLACE VIEW public.v_account_payment_allocated_totals AS
SELECT
    p.id AS payment_id,
    ROUND(SUM(pr.amount)::numeric, 2)::FLOAT AS total_allocated
FROM account_payment p
JOIN account_move_line counterpart ON counterpart.move_id = p.move_id
    AND counterpart.exclude_from_invoice_tab IS TRUE
    AND (counterpart.debit > 0 OR counterpart.credit > 0)
JOIN account_partial_reconcile pr ON (
    (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
    (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
)
GROUP BY p.id;


-- 8. Convenience Overloads (without INOUT result) for PL/pgSQL & caller ease
CREATE OR REPLACE PROCEDURE public.reconcile_move_lines(
    IN p_debit_line_id INT,
    IN p_credit_line_id INT,
    IN p_amount NUMERIC
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    dummy JSON;
BEGIN
    CALL public.reconcile_move_lines(p_debit_line_id, p_credit_line_id, p_amount, dummy);
    IF (dummy->>'status')::BOOLEAN IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(dummy->>'message', 'Reconciliation failed.');
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.reconcile_invoice_payment(
    IN p_invoice_id INT,
    IN p_payment_id INT,
    IN p_amount NUMERIC
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    dummy JSON;
BEGIN
    CALL public.reconcile_invoice_payment(p_invoice_id, p_payment_id, p_amount, dummy);
    IF (dummy->>'status')::BOOLEAN IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(dummy->>'message', 'Reconciliation failed.');
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_move_lines(
    IN p_partial_id INT
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    dummy JSON;
BEGIN
    CALL public.unreconcile_move_lines(p_partial_id, dummy);
    IF (dummy->>'status')::BOOLEAN IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(dummy->>'message', 'Unreconcile failed.');
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_payment(
    IN p_payment_id INT
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    dummy JSON;
BEGIN
    CALL public.unreconcile_payment(p_payment_id, dummy);
    IF (dummy->>'status')::BOOLEAN IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(dummy->>'message', 'Unreconcile payment failed.');
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_invoice(
    IN p_move_id INT
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    dummy JSON;
BEGIN
    CALL public.unreconcile_invoice(p_move_id, dummy);
    IF (dummy->>'status')::BOOLEAN IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(dummy->>'message', 'Unreconcile invoice failed.');
    END IF;
END;
$BODY$;


-- 9. Overloads accepting INOUT result JSONB for PL/pgSQL procedures using JSONB
CREATE OR REPLACE PROCEDURE public.reconcile_move_lines(
    IN p_debit_line_id INT,
    IN p_credit_line_id INT,
    IN p_amount NUMERIC,
    INOUT result JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    res_json JSON;
BEGIN
    CALL public.reconcile_move_lines(p_debit_line_id, p_credit_line_id, p_amount, res_json);
    result := res_json::jsonb;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.reconcile_invoice_payment(
    IN p_invoice_id INT,
    IN p_payment_id INT,
    IN p_amount NUMERIC,
    INOUT result JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    res_json JSON;
BEGIN
    CALL public.reconcile_invoice_payment(p_invoice_id, p_payment_id, p_amount, res_json);
    result := res_json::jsonb;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_move_lines(
    IN p_partial_id INT,
    INOUT result JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    res_json JSON;
BEGIN
    CALL public.unreconcile_move_lines(p_partial_id, res_json);
    result := res_json::jsonb;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_payment(
    IN p_payment_id INT,
    INOUT result JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    res_json JSON;
BEGIN
    CALL public.unreconcile_payment(p_payment_id, res_json);
    result := res_json::jsonb;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_invoice(
    IN p_move_id INT,
    INOUT result JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    res_json JSON;
BEGIN
    CALL public.unreconcile_invoice(p_move_id, res_json);
    result := res_json::jsonb;
END;
$BODY$;
