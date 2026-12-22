-- Shift helpers only. Admin accounting routines are installed by their own modules.
CREATE OR REPLACE FUNCTION public._resolve_user_must_be_shift_member(
    p_user_id INT,
    p_industry_id INT,
    p_flag_column TEXT
) RETURNS BOOLEAN
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_type_name TEXT;
    v_role_id INT;
    v_flag BOOLEAN := FALSE;
BEGIN
    IF p_user_id IS NULL OR p_user_id <= 0 THEN
        RETURN FALSE;
    END IF;

    SELECT LOWER(COALESCE(ut.name, '')), mu.user_role_id
    INTO v_type_name, v_role_id
    FROM mobile_users mu
    LEFT JOIN user_type ut ON ut.id = mu.type_id
    WHERE mu.id = p_user_id
    LIMIT 1;

    IF v_type_name = 'admin' THEN
        RETURN FALSE;
    END IF;

    IF p_industry_id IS NOT NULL AND p_industry_id > 0 THEN
        SELECT COALESCE(rel.user_role_id, v_role_id)
        INTO v_role_id
        FROM mobile_users_industry_rel rel
        WHERE rel.mobile_user_id = p_user_id
          AND rel.industry_id = p_industry_id
        ORDER BY rel.id DESC
        LIMIT 1;
    END IF;

    IF v_role_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT CASE p_flag_column
        WHEN 'client_transaction_must_be_shift_member' THEN COALESCE(ur.client_transaction_must_be_shift_member, FALSE)
        WHEN 'client_non_revenue_must_be_shift_member' THEN COALESCE(ur.client_non_revenue_must_be_shift_member, FALSE)
        WHEN 'client_testing_transaction_must_be_shift_member' THEN COALESCE(ur.client_testing_transaction_must_be_shift_member, FALSE)
        WHEN 'client_self_use_transaction_must_be_shift_member' THEN COALESCE(ur.client_self_use_transaction_must_be_shift_member, FALSE)
        WHEN 'client_debit_invoice_must_be_shift_member' THEN COALESCE(ur.client_debit_invoice_must_be_shift_member, FALSE)
        WHEN 'client_product_sale_must_be_shift_member' THEN COALESCE(ur.client_product_sale_must_be_shift_member, FALSE)
        WHEN 'client_cash_handover_must_be_shift_member' THEN COALESCE(ur.client_cash_handover_must_be_shift_member, FALSE)
        WHEN 'client_load_browser_must_be_shift_member' THEN COALESCE(ur.client_load_browser_must_be_shift_member, FALSE)
        ELSE FALSE
    END
    INTO v_flag
    FROM user_role ur
    WHERE ur.id = v_role_id;

    RETURN COALESCE(v_flag, FALSE);
END;
$BODY$;

CREATE OR REPLACE FUNCTION public._validate_user_shift_membership(
    p_user_id INT,
    p_shift_id INT,
    p_require_member BOOLEAN DEFAULT FALSE,
    p_is_super_user BOOLEAN DEFAULT FALSE
) RETURNS TEXT
LANGUAGE plpgsql
AS $BODY$
BEGIN
    IF COALESCE(p_is_super_user, FALSE) = TRUE OR COALESCE(p_require_member, FALSE) = FALSE THEN
        RETURN NULL;
    END IF;

    IF p_user_id IS NULL OR p_user_id <= 0 OR p_shift_id IS NULL OR p_shift_id <= 0 THEN
        RETURN 'An active assigned shift is required for your role.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM filler_shift_rel fsr
        WHERE fsr.fuel_shift_id = p_shift_id
          AND fsr.mobile_users_id = p_user_id
    ) THEN
        RETURN 'You must be an assigned member of this shift to perform this action.';
    END IF;

    RETURN NULL;
END;
$BODY$;

CREATE OR REPLACE FUNCTION public.is_nozzle_valid_for_shift(
    p_shift_id INT,
    p_nozzle_id INT
)
RETURNS BOOLEAN
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_in_progress_shift_id INT;
BEGIN
    IF p_shift_id IS NULL OR p_nozzle_id IS NULL THEN
        RETURN FALSE;
    END IF;

    SELECT id INTO v_in_progress_shift_id FROM fuel_shift_state_master WHERE LOWER(TRIM(name)) = 'in progress' LIMIT 1;

    -- SCENARIO 0: Block if the target shift itself is not actively 'In Progress' (e.g. Closed, Not Started, Cancelled).
    IF v_in_progress_shift_id IS NULL OR NOT EXISTS (
        SELECT 1
        FROM fuel_shift fs
        WHERE fs.id = p_shift_id
          AND fs.state_id = v_in_progress_shift_id
    ) THEN
        RETURN FALSE;
    END IF;

    -- SCENARIO 1: Block if it is 'In Progress' or 'Closed' in the CURRENT shift with active dispensed usage.
    -- (If it's 'in progress', someone in this shift is literally pumping fuel from it right now. If it's 'closed', it is locked out.)
    IF EXISTS (
        SELECT 1 FROM fuel_shift_nozzle fn
        JOIN fuel_shift_nozzle_state_master sm ON sm.id = fn.state_id
        WHERE fn.shift_id = p_shift_id
          AND fn.nozzle_id = p_nozzle_id
          AND LOWER(TRIM(sm.name)) IN ('in progress', 'closed')
          AND (
              COALESCE(fn.total_dispensed, GREATEST(COALESCE(fn.end_reading, 0.0) - COALESCE(fn.start_reading, 0.0), 0.0)) > 0.0
              OR COALESCE(fn.customer_litres, 0.0) > 0.0
              OR COALESCE(fn.invoice_litres, 0.0) > 0.0
              OR COALESCE(fn.non_revenue_litres, 0.0) > 0.0
              OR COALESCE(fn.browser_dispensed, 0.0) > 0.0
          )
    ) THEN
        RETURN FALSE;
    END IF;

    -- SCENARIO 2: Block if ANY OTHER running shift has this nozzle marked as 'Active' or 'In Progress' with active dispensed usage.
    -- (If another shift claimed it as 'active', it belongs to them. If it's 'in progress' there, it's busy.)
    IF EXISTS (
        SELECT 1 FROM fuel_shift_nozzle fn
        JOIN fuel_shift fs ON fs.id = fn.shift_id
        JOIN fuel_shift_nozzle_state_master fnsm ON fnsm.id = fn.state_id
        WHERE fn.nozzle_id = p_nozzle_id
          AND fn.shift_id != p_shift_id
          AND fs.state_id = v_in_progress_shift_id
          AND LOWER(TRIM(fnsm.name)) IN ('in progress', 'active')
          AND (
              COALESCE(fn.total_dispensed, GREATEST(COALESCE(fn.end_reading, 0.0) - COALESCE(fn.start_reading, 0.0), 0.0)) > 0.0
              OR COALESCE(fn.customer_litres, 0.0) > 0.0
              OR COALESCE(fn.invoice_litres, 0.0) > 0.0
              OR COALESCE(fn.non_revenue_litres, 0.0) > 0.0
              OR COALESCE(fn.browser_dispensed, 0.0) > 0.0
          )
    ) THEN
        RETURN FALSE;
    END IF;

    -- If no blocks hit, the nozzle either has NO status record at all,
    -- or it is cleanly 'active' in the current shift. Both are 100% VALID.
    RETURN TRUE;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.update_nozzle_reading_helper(
    IN p_shift_id INT,
    IN p_nozzle_id INT,
    IN p_customer_litres FLOAT DEFAULT 0.0,
    IN p_invoice_litres FLOAT DEFAULT 0.0,
    IN p_non_revenue_litres FLOAT DEFAULT 0.0,
    IN p_browser_dispensed FLOAT DEFAULT 0.0
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_cust_delta NUMERIC(12,2) := ROUND(COALESCE(p_customer_litres, 0.0)::NUMERIC, 2);
    v_inv_delta NUMERIC(12,2) := ROUND(COALESCE(p_invoice_litres, 0.0)::NUMERIC, 2);
    v_nr_delta NUMERIC(12,2) := ROUND(COALESCE(p_non_revenue_litres, 0.0)::NUMERIC, 2);
    v_browser_delta NUMERIC(12,2) := ROUND(COALESCE(p_browser_dispensed, 0.0)::NUMERIC, 2);
    v_total_delta FLOAT := ROUND((v_cust_delta + v_inv_delta + v_nr_delta + v_browser_delta)::NUMERIC, 2)::FLOAT;
    v_start_reading FLOAT := 0.0;
    v_daily_op_id INT;
    v_op_date DATE;
    v_op_industry_id INT;
    v_state_id INT;
BEGIN
    IF p_shift_id IS NULL OR p_nozzle_id IS NULL OR v_total_delta = 0 THEN
        RETURN;
    END IF;

    -- Fetch active state_id dynamically using string comparison against fuel_shift_nozzle_state_master
    SELECT id INTO v_state_id
    FROM fuel_shift_nozzle_state_master
    WHERE LOWER(TRIM(name)) = 'active' OR LOWER(TRIM(code)) = 'active'
    LIMIT 1;

    IF v_state_id IS NULL THEN
        SELECT id INTO v_state_id
        FROM fuel_shift_nozzle_state_master
        ORDER BY id ASC LIMIT 1;
    END IF;

    -- 1. Calculate opening reading based on existing shift nozzle, or most recent closed shift nozzle in history, or master fallback
    IF EXISTS (SELECT 1 FROM fuel_shift_nozzle WHERE shift_id = p_shift_id AND nozzle_id = p_nozzle_id) THEN
        SELECT start_reading INTO v_start_reading
        FROM fuel_shift_nozzle
        WHERE shift_id = p_shift_id AND nozzle_id = p_nozzle_id;
    ELSE
        SELECT COALESCE(
            -- Priority 1: End reading of the most recent shift for this specific nozzle
            (SELECT sn.end_reading
             FROM fuel_shift_nozzle sn
             JOIN fuel_shift ps ON ps.id = sn.shift_id
             WHERE sn.nozzle_id = p_nozzle_id
               AND sn.shift_id <> p_shift_id
             ORDER BY ps.start_time DESC, sn.id DESC
             LIMIT 1),
            -- Priority 2: Master machine nozzle end reading / start reading
            (SELECT mn.end_reading FROM machine_nozzle mn WHERE mn.id = p_nozzle_id),
            (SELECT mn.start_reading FROM machine_nozzle mn WHERE mn.id = p_nozzle_id),
            0.0
        ) INTO v_start_reading;
    END IF;

    -- 2. Update fuel_shift_nozzle directly (Shift Nozzle Breakdown)
    IF EXISTS (SELECT 1 FROM fuel_shift_nozzle WHERE shift_id = p_shift_id AND nozzle_id = p_nozzle_id) THEN
        UPDATE fuel_shift_nozzle
        SET customer_litres = ROUND(GREATEST(COALESCE(customer_litres, 0.0) + v_cust_delta, 0.0)::NUMERIC, 2)::FLOAT,
            invoice_litres = ROUND(GREATEST(COALESCE(invoice_litres, 0.0) + v_inv_delta, 0.0)::NUMERIC, 2)::FLOAT,
            non_revenue_litres = ROUND(GREATEST(COALESCE(non_revenue_litres, 0.0) + v_nr_delta, 0.0)::NUMERIC, 2)::FLOAT,
            browser_dispensed = ROUND(GREATEST(COALESCE(browser_dispensed, 0.0) + v_browser_delta, 0.0)::NUMERIC, 2)::FLOAT,
            end_reading = ROUND(GREATEST(COALESCE(end_reading, start_reading, v_start_reading, 0.0) + v_total_delta, COALESCE(start_reading, v_start_reading, 0.0), 0.0)::NUMERIC, 2)::FLOAT,
            total_dispensed = ROUND(GREATEST(GREATEST(COALESCE(end_reading, start_reading, v_start_reading, 0.0) + v_total_delta, COALESCE(start_reading, v_start_reading, 0.0), 0.0) - COALESCE(start_reading, v_start_reading, 0.0), 0.0)::NUMERIC, 2)::FLOAT
        WHERE shift_id = p_shift_id AND nozzle_id = p_nozzle_id;

        -- Remove shift nozzle row when all dispensed volumes return to 0 so invisible rows do not block shift close
        DELETE FROM fuel_shift_nozzle fsn
        WHERE fsn.shift_id = p_shift_id
          AND fsn.nozzle_id = p_nozzle_id
          AND COALESCE(fsn.customer_litres, 0.0) <= 0.0
          AND COALESCE(fsn.invoice_litres, 0.0) <= 0.0
          AND COALESCE(fsn.non_revenue_litres, 0.0) <= 0.0
          AND COALESCE(fsn.browser_dispensed, 0.0) <= 0.0
          AND COALESCE(fsn.total_dispensed, 0.0) <= 0.0
          AND ROUND(COALESCE(fsn.end_reading, fsn.start_reading, 0.0)::NUMERIC, 2) <= ROUND(COALESCE(fsn.start_reading, 0.0)::NUMERIC, 2)
          AND NOT EXISTS (
              SELECT 1
              FROM fuel_shift_nozzle_settlement s
              WHERE s.shift_id = fsn.shift_id
                AND s.nozzle_id = fsn.nozzle_id
          );
    ELSIF v_total_delta <> 0 THEN
        INSERT INTO fuel_shift_nozzle (
            shift_id, nozzle_id, start_reading, end_reading,
            customer_litres, invoice_litres, non_revenue_litres, browser_dispensed,
            state_id, total_dispensed
        )
        VALUES (
            p_shift_id, p_nozzle_id, ROUND(COALESCE(v_start_reading, 0.0)::NUMERIC, 2)::FLOAT, ROUND(GREATEST(COALESCE(v_start_reading, 0.0) + v_total_delta, COALESCE(v_start_reading, 0.0), 0.0)::NUMERIC, 2)::FLOAT,
            ROUND(GREATEST(v_cust_delta, 0.0)::NUMERIC, 2)::FLOAT, ROUND(GREATEST(v_inv_delta, 0.0)::NUMERIC, 2)::FLOAT, ROUND(GREATEST(v_nr_delta, 0.0)::NUMERIC, 2)::FLOAT, ROUND(GREATEST(v_browser_delta, 0.0)::NUMERIC, 2)::FLOAT,
            v_state_id, ROUND(GREATEST(v_total_delta, 0.0)::NUMERIC, 2)::FLOAT
        );
    END IF;

    -- 3. Update fuelstation_nozzle_reading (Daily Operation level)
    SELECT COALESCE(daily_operation_id, next_operation_id) INTO v_daily_op_id FROM fuel_shift WHERE id = p_shift_id;
    IF v_daily_op_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM fuelstation_nozzle_reading WHERE operation_id = v_daily_op_id AND nozzle_id = p_nozzle_id) THEN
            UPDATE fuelstation_nozzle_reading
            SET closing_reading = ROUND(GREATEST(COALESCE(closing_reading, opening_reading, v_start_reading, 0.0) + v_total_delta, 0.0)::NUMERIC, 2)::FLOAT
            WHERE operation_id = v_daily_op_id AND nozzle_id = p_nozzle_id;
        ELSIF v_total_delta <> 0 THEN
            INSERT INTO fuelstation_nozzle_reading (
                operation_id, nozzle_id, fs_machine_point_id,
                opening_reading, closing_reading
            )
            SELECT
                v_daily_op_id, p_nozzle_id, mn.fs_machine_point_id,
                ROUND(COALESCE(v_start_reading, 0.0)::NUMERIC, 2)::FLOAT, ROUND(GREATEST(COALESCE(v_start_reading, 0.0) + v_total_delta, 0.0)::NUMERIC, 2)::FLOAT
            FROM machine_nozzle mn WHERE mn.id = p_nozzle_id;
        END IF;

        -- Keep subsequent daily operations' opening/closing readings in sync when earlier days change
        SELECT date, industry_id
        INTO v_op_date, v_op_industry_id
        FROM daily_operation
        WHERE id = v_daily_op_id;

        IF v_op_date IS NOT NULL AND v_op_industry_id IS NOT NULL AND v_total_delta <> 0 THEN
            UPDATE fuelstation_nozzle_reading fnr
            SET
                opening_reading = ROUND(GREATEST(COALESCE(fnr.opening_reading, 0.0) + v_total_delta, 0.0)::NUMERIC, 2)::FLOAT,
                closing_reading = ROUND(GREATEST(COALESCE(fnr.closing_reading, fnr.opening_reading, 0.0) + v_total_delta, 0.0)::NUMERIC, 2)::FLOAT
            FROM daily_operation next_op
            WHERE next_op.id = fnr.operation_id
              AND next_op.industry_id = v_op_industry_id
              AND next_op.date > v_op_date
              AND fnr.nozzle_id = p_nozzle_id;
        END IF;
    END IF;

    -- 4. Update machine_nozzle (Global Master Nozzle)
    UPDATE machine_nozzle
    SET
        start_reading = ROUND(COALESCE(start_reading, v_start_reading, 0.0)::NUMERIC, 2)::FLOAT,
        end_reading = ROUND(GREATEST(COALESCE(end_reading, start_reading, v_start_reading, 0.0) + v_total_delta, COALESCE(start_reading, v_start_reading, 0.0), 0.0)::NUMERIC, 2)::FLOAT,
        total_dispensed = ROUND(GREATEST(GREATEST(COALESCE(end_reading, start_reading, v_start_reading, 0.0) + v_total_delta, COALESCE(start_reading, v_start_reading, 0.0), 0.0) - COALESCE(start_reading, v_start_reading, 0.0), 0.0)::NUMERIC, 2)::FLOAT
    WHERE id = p_nozzle_id;

END;
$BODY$;
