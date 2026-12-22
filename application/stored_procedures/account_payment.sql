-- ============================================================================
-- Account Payment Stored Procedures & Functions
-- Odoo 20-Style Journal-Item Double-Entry Posting and Reconciliation
-- ============================================================================

-- Helper: Shared Per-Station Sequence Generator for account_payment
DROP FUNCTION IF EXISTS public.get_next_account_payment_sequence(INT, TEXT);
CREATE OR REPLACE FUNCTION public.get_next_account_payment_sequence(
    p_industry_id INT,
    p_year TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_next_number INT;
BEGIN
    PERFORM pg_advisory_xact_lock(
        hashtext(
            'account_payment_number_'
            || COALESCE(p_industry_id, 0)::TEXT || '_'
            || COALESCE(p_year, '')
        )
    );

    SELECT COALESCE(
        MAX(RIGHT(name, 5)::INT),
        0
    ) + 1
    INTO v_next_number
    FROM account_payment
    WHERE industry_id IS NOT DISTINCT FROM p_industry_id
      AND name LIKE 'PMT/' || p_year || '/%'
      AND RIGHT(name, 5) ~ '^[0-9]{5}$';

    RETURN 'PMT/' || p_year || '/' || LPAD(v_next_number::TEXT, 5, '0');
END;
$BODY$;

-- Helper: Post Payment Journal Entry (creates balanced account_move and move lines)
DROP PROCEDURE IF EXISTS public.post_payment_journal_entry;
CREATE OR REPLACE PROCEDURE public.post_payment_journal_entry(
    p_payment_id INT,
    INOUT result JSONB DEFAULT '{}'::JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payment RECORD;
    v_is_out BOOLEAN;
    v_is_vendor BOOLEAN := FALSE;
    v_liquidity_acc INT;
    v_counterpart_acc INT;
    v_entry_type_id INT;
    v_posted_state_id INT;
    v_move_id INT;
    v_line_id INT;
    v_active_subscription_count INT := 0;
    v_account_subscription_id INT;
    v_subscription_customer_id INT;
    v_customer_default_payment_account_id INT;
    v_customer_default_payable_account_id INT;
    v_customer_default_receivable_account_id INT;
    v_accounting_origin TEXT := LOWER(TRIM(COALESCE(result->>'accounting_origin', '')));
BEGIN
    IF v_accounting_origin NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid accounting_origin (admin or client) is required.');
        RETURN;
    END IF;

    IF p_payment_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    SELECT p.*, mu.is_fuel_vendor, mu.is_fuel_customer, mu.account_receivable_id, mu.account_payable_id
    INTO v_payment
    FROM account_payment p
    LEFT JOIN mobile_users mu ON mu.id = p.mobile_user_id
    WHERE p.id = p_payment_id
    FOR UPDATE OF p;

    IF v_payment.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    -- If payment already has an accounting move that is ALREADY posted/confirmed, keep it in sync without rebuilding.
    -- If the move is in draft/cancelled (e.g. after reset-to-draft + edit), fall through to rebuild balanced lines.
    IF v_payment.move_id IS NOT NULL THEN
        SELECT id INTO v_posted_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'posted' OR LOWER(TRIM(code)) = 'posted' LIMIT 1;
        IF v_posted_state_id IS NULL THEN
            SELECT id INTO v_posted_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;
        END IF;

        IF v_posted_state_id IS NOT NULL AND EXISTS (
            SELECT 1 FROM account_move WHERE id = v_payment.move_id AND state_id = v_posted_state_id
        ) AND EXISTS (
            SELECT 1 FROM account_move_line WHERE move_id = v_payment.move_id
        ) THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment move already posted.', 'move_id', v_payment.move_id);
            RETURN;
        END IF;
    END IF;

    -- Resolve the Industry's subscription customer for payment account defaults.
    -- Active means Active/Live status with today's date within the subscription term.
    IF v_payment.industry_id IS NOT NULL AND v_accounting_origin = 'client' THEN
        SELECT COUNT(*)::INT
        INTO v_active_subscription_count
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_payment.industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;

        IF v_active_subscription_count > 1 THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Multiple active subscriptions found for this Industry; customer account defaults are ambiguous.'
            );
            RETURN;
        ELSIF v_active_subscription_count = 1 THEN
            SELECT sub.id
            INTO v_account_subscription_id
            FROM subscriptions sub
            JOIN subscriptions_status_master status ON status.id = sub.status_id
            WHERE sub.industry_id = v_payment.industry_id
              AND LOWER(TRIM(status.name)) IN ('active', 'live')
              AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;
        ELSE
            -- No active subscription: select latest by start/creation date.
            -- ID is a deterministic tie-breaker only.
            SELECT sub.id
            INTO v_account_subscription_id
            FROM subscriptions sub
            WHERE sub.industry_id = v_payment.industry_id
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST,
                     sub.start_date DESC NULLS LAST,
                     sub.create_date DESC NULLS LAST,
                     sub.id DESC
            LIMIT 1;
        END IF;

        IF v_account_subscription_id IS NOT NULL THEN
            SELECT sub.mobile_user_id
            INTO v_subscription_customer_id
            FROM subscriptions sub
            WHERE sub.id = v_account_subscription_id;
        END IF;

        IF v_subscription_customer_id IS NOT NULL THEN
            SELECT default_payment_account_id,
                   default_account_payable_id,
                   default_account_receivable_id
            INTO v_customer_default_payment_account_id,
                 v_customer_default_payable_account_id,
                 v_customer_default_receivable_account_id
            FROM mobile_users
            WHERE id = v_subscription_customer_id;
        END IF;
    END IF;

    -- The caller resolves payment direction from document context or the stored payment.
    v_is_out := COALESCE(v_payment.is_out, FALSE);

    -- 1. Resolve Liquidity Account (Cash/Bank)
    v_liquidity_acc := v_payment.payment_account_id;
    IF v_liquidity_acc IS NULL OR v_liquidity_acc <= 0 THEN
        IF v_payment.payment_type_id IS NOT NULL THEN
            SELECT account_id INTO v_liquidity_acc FROM payment_type WHERE id = v_payment.payment_type_id;
        END IF;
        IF v_liquidity_acc IS NULL AND v_accounting_origin = 'client' THEN
            v_liquidity_acc := v_customer_default_payment_account_id;
        END IF;
        IF v_liquidity_acc IS NULL AND v_accounting_origin = 'admin' THEN
            SELECT default_payment_account_id INTO v_liquidity_acc FROM settings ORDER BY id ASC LIMIT 1;
        END IF;
    END IF;

    -- 2. Resolve Counterpart Account (Receivable or Payable)
    IF v_is_out THEN
        -- Vendor Payment -> Accounts Payable
        v_counterpart_acc := v_payment.account_payable_id;
        IF v_counterpart_acc IS NULL AND v_accounting_origin = 'client' THEN
            v_counterpart_acc := v_customer_default_payable_account_id;
        END IF;
        IF v_counterpart_acc IS NULL AND v_accounting_origin = 'admin' THEN
            SELECT default_account_payable_id INTO v_counterpart_acc FROM settings ORDER BY id ASC LIMIT 1;
        END IF;
    ELSE
        -- Customer Receipt -> Accounts Receivable
        v_counterpart_acc := v_payment.account_receivable_id;
        IF v_counterpart_acc IS NULL AND v_accounting_origin = 'client' THEN
            v_counterpart_acc := v_customer_default_receivable_account_id;
        END IF;
        IF v_counterpart_acc IS NULL AND v_accounting_origin = 'admin' THEN
            SELECT default_account_receivable_id INTO v_counterpart_acc FROM settings ORDER BY id ASC LIMIT 1;
        END IF;
    END IF;

    IF v_liquidity_acc IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment liquidity account is not configured.');
        RETURN;
    END IF;

    UPDATE account_payment
    SET payment_account_id = v_liquidity_acc
    WHERE id = p_payment_id
      AND (payment_account_id IS NULL OR payment_account_id <= 0);

    IF v_counterpart_acc IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer receivable or vendor payable account is not configured.');
        RETURN;
    END IF;

    -- Resolve Move Type (entry) & State (posted)
    SELECT id INTO v_entry_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'entry' OR LOWER(TRIM(code)) = 'entry' LIMIT 1;
    IF v_entry_type_id IS NULL THEN
        SELECT id INTO v_entry_type_id FROM account_move_type ORDER BY id ASC LIMIT 1;
    END IF;

    SELECT id INTO v_posted_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'posted' OR LOWER(TRIM(code)) = 'posted' LIMIT 1;
    IF v_posted_state_id IS NULL THEN
        SELECT id INTO v_posted_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;
    END IF;

    -- Create or reuse account_move
    IF v_payment.move_id IS NOT NULL AND EXISTS (SELECT 1 FROM account_move WHERE id = v_payment.move_id) THEN
        v_move_id := v_payment.move_id;
        UPDATE account_move
        SET name = v_payment.name,
            move_date = v_payment.payment_date,
            state_id = v_posted_state_id,
            industry_id = v_payment.industry_id,
            mobile_user_id = v_payment.mobile_user_id
        WHERE id = v_move_id;

        DELETE FROM account_move_line WHERE move_id = v_move_id;
    ELSE
        INSERT INTO account_move (
            name,
            type_id,
            move_date,
            state_id,
            industry_id,
            mobile_user_id,
            shift_id,
            browser_id,
            browser_day_id,
            daily_operation_id
        ) VALUES (
            v_payment.name,
            v_entry_type_id,
            v_payment.payment_date,
            v_posted_state_id,
            v_payment.industry_id,
            v_payment.mobile_user_id,
            v_payment.shift_id,
            v_payment.browser_id,
            v_payment.browser_day_id,
            v_payment.daily_operation_id
        ) RETURNING id INTO v_move_id;

        UPDATE account_payment
        SET move_id = v_move_id
        WHERE id = p_payment_id;
    END IF;

    -- Create balanced journal items
    IF v_is_out THEN
        -- Outbound / Vendor Payment:
        -- 1. Counterpart: Debit Accounts Payable
        INSERT INTO account_move_line (
            move_id,
            account_id,
            mobile_user_id,
            name,
            debit,
            credit,
            balance,
            line_type,
            exclude_from_invoice_tab
        ) VALUES (
            v_move_id,
            v_counterpart_acc,
            v_payment.mobile_user_id,
            v_payment.name || ' - Vendor Payable',
            ROUND(v_payment.amount::numeric, 2),
            0.00,
            ROUND(v_payment.amount::numeric, 2),
            'payable',
            TRUE
        );

        -- 2. Liquidity: Credit Cash/Bank
        INSERT INTO account_move_line (
            move_id,
            account_id,
            mobile_user_id,
            name,
            debit,
            credit,
            balance,
            line_type,
            exclude_from_invoice_tab
        ) VALUES (
            v_move_id,
            v_liquidity_acc,
            v_payment.mobile_user_id,
            v_payment.name || ' - Cash/Bank',
            0.00,
            ROUND(v_payment.amount::numeric, 2),
            -ROUND(v_payment.amount::numeric, 2),
            'liquidity',
            TRUE
        );
    ELSE
        -- Inbound / Customer Receipt:
        -- 1. Liquidity: Debit Cash/Bank
        INSERT INTO account_move_line (
            move_id,
            account_id,
            mobile_user_id,
            name,
            debit,
            credit,
            balance,
            line_type,
            exclude_from_invoice_tab
        ) VALUES (
            v_move_id,
            v_liquidity_acc,
            v_payment.mobile_user_id,
            v_payment.name || ' - Cash/Bank',
            ROUND(v_payment.amount::numeric, 2),
            0.00,
            ROUND(v_payment.amount::numeric, 2),
            'liquidity',
            TRUE
        );

        -- 2. Counterpart: Credit Accounts Receivable
        INSERT INTO account_move_line (
            move_id,
            account_id,
            mobile_user_id,
            name,
            debit,
            credit,
            balance,
            line_type,
            exclude_from_invoice_tab
        ) VALUES (
            v_move_id,
            v_counterpart_acc,
            v_payment.mobile_user_id,
            v_payment.name || ' - Customer Receivable',
            0.00,
            ROUND(v_payment.amount::numeric, 2),
            -ROUND(v_payment.amount::numeric, 2),
            'receivable',
            TRUE
        );
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Payment journal entry posted successfully.',
        'move_id', v_move_id
    );
END;
$BODY$;


-- 1. Create Account Payment
DROP PROCEDURE IF EXISTS public.create_account_payment;
CREATE OR REPLACE PROCEDURE public.create_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_payment_date DATE := COALESCE((local_result->>'payment_date')::DATE, CURRENT_DATE);
    v_amount NUMERIC(14, 2) := ROUND(COALESCE((local_result->>'amount')::NUMERIC, 0.0), 2);
    v_payment_type_id INT := (local_result->>'payment_type_id')::INT;
    v_payment_account_id INT := (local_result->>'payment_account_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_state VARCHAR := COALESCE(NULLIF(TRIM((local_result->>'state')::VARCHAR), ''), 'draft');
    v_state_id INT := (local_result->>'state_id')::INT;
    v_is_out BOOLEAN := COALESCE((local_result->>'is_out')::BOOLEAN, FALSE);
    v_invoices JSONB := (local_result->'invoices')::JSONB;
    inv_elem JSONB;
    inv_move_id INT;
    inv_amt NUMERIC(14, 2);
    new_id INT;
    v_year VARCHAR(4);
    v_next_number INT;
    v_post_res JSONB;
    v_recon_res JSONB;
    v_accounting_origin TEXT := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_active_subscription_count INT := 0;
    v_account_subscription_id INT;
    v_subscription_customer_id INT;
BEGIN
    IF v_accounting_origin NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid accounting_origin (admin or client) is required.');
        RETURN;
    END IF;

    IF v_accounting_origin = 'admin' THEN
        v_industry_id := NULL;
    ELSIF v_industry_id IS NULL AND v_mobile_user_id IS NOT NULL THEN
        SELECT industry_id INTO v_industry_id FROM mobile_users WHERE id = v_mobile_user_id;
    END IF;

    -- Preserve an explicit Send/Receive choice. Only apply the legacy vendor
    -- default when the caller omitted is_out (or sent null).
    IF (NOT (local_result ? 'is_out') OR local_result->'is_out' = 'null'::JSONB)
       AND v_mobile_user_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM mobile_users WHERE id = v_mobile_user_id AND is_fuel_vendor IS TRUE) THEN
            v_is_out := TRUE;
        END IF;
    END IF;

    -- Resolve the selected payment item's account before applying an origin-specific default.
    IF v_payment_account_id IS NULL OR v_payment_account_id <= 0 THEN
        IF v_payment_type_id IS NOT NULL AND v_payment_type_id > 0 THEN
            SELECT account_id INTO v_payment_account_id FROM payment_type WHERE id = v_payment_type_id;
        END IF;
    END IF;

    IF (v_payment_account_id IS NULL OR v_payment_account_id <= 0) AND v_accounting_origin = 'client' AND v_industry_id IS NOT NULL THEN
        SELECT COUNT(*)::INT
        INTO v_active_subscription_count
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;

        IF v_active_subscription_count > 1 THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Multiple active subscriptions found for this Industry; payment account default is ambiguous.');
            RETURN;
        ELSIF v_active_subscription_count = 1 THEN
            SELECT sub.id
            INTO v_account_subscription_id
            FROM subscriptions sub
            JOIN subscriptions_status_master status ON status.id = sub.status_id
            WHERE sub.industry_id = v_industry_id
              AND LOWER(TRIM(status.name)) IN ('active', 'live')
              AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;
        ELSE
            SELECT sub.id
            INTO v_account_subscription_id
            FROM subscriptions sub
            WHERE sub.industry_id = v_industry_id
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST,
                     sub.start_date DESC NULLS LAST,
                     sub.create_date DESC NULLS LAST,
                     sub.id DESC
            LIMIT 1;
        END IF;

        IF v_account_subscription_id IS NOT NULL THEN
            SELECT sub.mobile_user_id
            INTO v_subscription_customer_id
            FROM subscriptions sub
            WHERE sub.id = v_account_subscription_id;
        END IF;

        IF v_subscription_customer_id IS NOT NULL THEN
            SELECT default_payment_account_id
            INTO v_payment_account_id
            FROM mobile_users
            WHERE id = v_subscription_customer_id;
        END IF;
    ELSIF (v_payment_account_id IS NULL OR v_payment_account_id <= 0) AND v_accounting_origin = 'admin' THEN
        SELECT default_payment_account_id
        INTO v_payment_account_id
        FROM settings
        ORDER BY id ASC
        LIMIT 1;
    END IF;

    IF v_payment_account_id IS NOT NULL AND v_payment_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_payment_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment_account_id.');
            RETURN;
        END IF;
    END IF;

    -- Resolve state_id dynamically
    IF v_state_id IS NULL THEN
        SELECT id INTO v_state_id
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = LOWER(v_state) OR LOWER(TRIM(name)) = LOWER(v_state)
        LIMIT 1;
    END IF;

    IF v_name IS NULL THEN
        v_year := TO_CHAR(v_payment_date, 'YYYY');
        v_name := public.get_next_account_payment_sequence(v_industry_id, v_year);
    END IF;

    INSERT INTO account_payment (
        name,
        payment_date,
        amount,
        payment_type_id,
        payment_account_id,
        mobile_user_id,
        industry_id,
        browser_id,
        browser_day_id,
        daily_operation_id,
        shift_id,
        state,
        state_id,
        is_out
    ) VALUES (
        v_name,
        v_payment_date,
        v_amount,
        v_payment_type_id,
        v_payment_account_id,
        v_mobile_user_id,
        v_industry_id,
        v_browser_id,
        v_browser_day_id,
        v_daily_operation_id,
        v_shift_id,
        v_state,
        v_state_id,
        v_is_out
    ) RETURNING id INTO new_id;

    -- If created in posted state, post journal entry and reconcile invoices
    IF LOWER(TRIM(v_state)) = 'posted' THEN
        v_post_res := jsonb_build_object('accounting_origin', v_accounting_origin);
        CALL public.post_payment_journal_entry(new_id, v_post_res);
        IF COALESCE((v_post_res->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
            RAISE EXCEPTION '%', COALESCE(v_post_res->>'message', 'Payment journal entry generation failed.');
        END IF;

        IF v_invoices IS NOT NULL AND jsonb_array_length(v_invoices) > 0 THEN
            FOR inv_elem IN SELECT * FROM jsonb_array_elements(v_invoices)
            LOOP
                inv_move_id := (inv_elem->>'move_id')::INT;
                inv_amt := COALESCE((inv_elem->>'amount')::NUMERIC, 0.0);

                IF inv_move_id IS NOT NULL THEN
                    CALL public.reconcile_invoice_payment(inv_move_id, new_id, inv_amt, v_recon_res);
                END IF;
            END LOOP;
        END IF;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Payment created successfully.',
        'data', jsonb_build_object('id', new_id, 'name', v_name, 'state', v_state)
    );
END;
$BODY$;


-- 1b. Create Posted Account Payment
DROP PROCEDURE IF EXISTS public.create_posted_account_payment;
CREATE OR REPLACE PROCEDURE public.create_posted_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
BEGIN
    local_result := local_result || jsonb_build_object('state', 'posted');
    result := local_result::JSON;
    CALL public.create_account_payment(result);
END;
$BODY$;


-- 2. Get Account Payment List (Admin side: filters industry_id IS NULL when not specified)
DROP PROCEDURE IF EXISTS public.get_account_payment_list;
CREATE OR REPLACE PROCEDURE public.get_account_payment_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::jsonb);
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_date DATE := (local_result->>'date')::DATE;
    v_from_date DATE := COALESCE((local_result->>'from_date')::DATE, v_date);
    v_to_date DATE := COALESCE((local_result->>'to_date')::DATE, v_date);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    v_status_ids INT[];
    v_status_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', local_result->>'state', '')));
BEGIN
    IF local_result::JSONB ? 'status_ids' AND jsonb_typeof(local_result::JSONB->'status_ids') = 'array' AND jsonb_array_length(local_result::JSONB->'status_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_status_ids FROM jsonb_array_elements_text(local_result::JSONB->'status_ids') x;
    ELSIF local_result::JSONB ? 'state_ids' AND jsonb_typeof(local_result::JSONB->'state_ids') = 'array' AND jsonb_array_length(local_result::JSONB->'state_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_status_ids FROM jsonb_array_elements_text(local_result::JSONB->'state_ids') x;
    ELSIF (local_result->>'status_id') IS NOT NULL THEN
        v_status_ids := ARRAY[(local_result->>'status_id')::INT];
    ELSIF (local_result->>'state_id') IS NOT NULL THEN
        v_status_ids := ARRAY[(local_result->>'state_id')::INT];
    ELSIF v_status_str <> '' THEN
        SELECT ARRAY_AGG(id) INTO v_status_ids
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = v_status_str OR LOWER(TRIM(name)) = v_status_str;
    END IF;

    SELECT COUNT(p.id)
    INTO v_total_records
    FROM account_payment p
    LEFT JOIN account_payment_state_master sm ON (
        p.state_id = sm.id OR
        (p.state_id IS NULL AND (LOWER(TRIM(sm.code)) = LOWER(TRIM(p.state)) OR LOWER(TRIM(sm.name)) = LOWER(TRIM(p.state))))
    )
    WHERE (v_id IS NULL OR p.id = v_id)
      AND (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
      AND (v_status_ids IS NULL OR sm.id = ANY(v_status_ids))
      AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
      AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
      AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
      AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
      AND (v_from_date IS NULL OR p.payment_date >= v_from_date)
      AND (v_to_date IS NULL OR p.payment_date <= v_to_date)
      AND (CASE WHEN v_industry_id IS NOT NULL THEN p.industry_id = v_industry_id ELSE p.industry_id IS NULL END)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'payment_no' THEN p.name ILIKE '%' || v_search || '%'
               WHEN 'customer' THEN p.mobile_user_id IN (SELECT id FROM mobile_users WHERE name ILIKE '%' || v_search || '%')
               ELSE p.name ILIKE '%' || v_search || '%'
           END
      );

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            p.id,
            p.name,
            p.payment_date,
            p.amount,
            COALESCE(p.is_out, FALSE) AS is_out,
            pt.name AS payment_type_name,
            mu.name AS mobile_user_name,
            fs.name AS industry_name,
            p.state,
            p.payment_account_id,
            aa_paym.name AS payment_account_name,
            aa_paym.code AS payment_account_code,
            sm.id AS state_id,
            COALESCE(sm.name, INITCAP(p.state)) AS state_name,
            COALESCE(sm.code, LOWER(p.state)) AS state_code,
            COALESCE(alloc_info.allocated_amount, 0.00) AS allocated_amount,
            GREATEST(p.amount - COALESCE(alloc_info.allocated_amount, 0.00), 0.00) AS remaining_amount,
            COALESCE(inv_agg.invoices, '[]'::jsonb) AS invoices
        FROM account_payment p
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN mobile_users mu ON mu.id = p.mobile_user_id
        LEFT JOIN industry fs ON fs.id = p.industry_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = p.payment_account_id
        LEFT JOIN account_payment_state_master sm ON (
            p.state_id = sm.id OR
            (p.state_id IS NULL AND (LOWER(TRIM(sm.code)) = LOWER(TRIM(p.state)) OR LOWER(TRIM(sm.name)) = LOWER(TRIM(p.state))))
        )
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                SUM(pr.amount) AS allocated_amount
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            GROUP BY p_inner.id
        ) alloc_info ON alloc_info.payment_id = p.id
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                jsonb_agg(jsonb_build_object(
                    'move_id', inv_move.id,
                    'move_name', inv_move.name,
                    'move_date', inv_move.move_date,
                    'amount_allocated', pr.amount,
                    'partial_reconcile_id', pr.id
                )) AS invoices
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            JOIN account_move_line inv_line ON (
                (counterpart.credit > 0 AND inv_line.id = pr.debit_move_line_id) OR
                (counterpart.debit > 0 AND inv_line.id = pr.credit_move_line_id)
            )
            JOIN account_move inv_move ON inv_move.id = inv_line.move_id
            GROUP BY p_inner.id
        ) inv_agg ON inv_agg.payment_id = p.id
        WHERE (v_id IS NULL OR p.id = v_id)
          AND (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
          AND (v_status_ids IS NULL OR sm.id = ANY(v_status_ids))
          AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
          AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
          AND (v_from_date IS NULL OR p.payment_date >= v_from_date)
          AND (v_to_date IS NULL OR p.payment_date <= v_to_date)
          AND (CASE WHEN v_industry_id IS NOT NULL THEN p.industry_id = v_industry_id ELSE p.industry_id IS NULL END)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'payment_no' THEN p.name ILIKE '%' || v_search || '%'
                   WHEN 'customer' THEN p.mobile_user_id IN (SELECT id FROM mobile_users WHERE name ILIKE '%' || v_search || '%')
                   ELSE p.name ILIKE '%' || v_search || '%'
               END
          )
        ORDER BY p.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;


-- 2b. Get Client Account Payment List (Client side: filters industry_id)
DROP PROCEDURE IF EXISTS public.get_client_account_payment_list;
CREATE OR REPLACE PROCEDURE public.get_client_account_payment_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::jsonb);
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_date DATE := (local_result->>'date')::DATE;
    v_from_date DATE := COALESCE((local_result->>'from_date')::DATE, v_date);
    v_to_date DATE := COALESCE((local_result->>'to_date')::DATE, v_date);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    v_status_ids INT[];
    v_status_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', local_result->>'state', '')));
BEGIN
    IF local_result ? 'status_ids' AND jsonb_typeof(local_result->'status_ids') = 'array' AND jsonb_array_length(local_result->'status_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_status_ids FROM jsonb_array_elements_text(local_result->'status_ids') x;
    ELSIF local_result ? 'state_ids' AND jsonb_typeof(local_result->'state_ids') = 'array' AND jsonb_array_length(local_result->'state_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_status_ids FROM jsonb_array_elements_text(local_result->'state_ids') x;
    ELSIF (local_result->>'status_id') IS NOT NULL THEN
        v_status_ids := ARRAY[(local_result->>'status_id')::INT];
    ELSIF (local_result->>'state_id') IS NOT NULL THEN
        v_status_ids := ARRAY[(local_result->>'state_id')::INT];
    ELSIF v_status_str <> '' THEN
        SELECT ARRAY_AGG(id) INTO v_status_ids
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = v_status_str OR LOWER(TRIM(name)) = v_status_str;
    END IF;

    SELECT COUNT(p.id)
    INTO v_total_records
    FROM account_payment p
    LEFT JOIN mobile_users mu ON mu.id = p.mobile_user_id
    LEFT JOIN account_payment_state_master sm ON (
        p.state_id = sm.id OR
        (p.state_id IS NULL AND (LOWER(TRIM(sm.code)) = LOWER(TRIM(p.state)) OR LOWER(TRIM(sm.name)) = LOWER(TRIM(p.state))))
    )
    WHERE mu.is_fuel_customer IS TRUE
      AND (v_id IS NULL OR p.id = v_id)
      AND (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
      AND (v_status_ids IS NULL OR sm.id = ANY(v_status_ids))
      AND (v_industry_id IS NULL OR p.industry_id = v_industry_id OR mu.industry_id = v_industry_id)
      AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
      AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
      AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
      AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
      AND (v_from_date IS NULL OR p.payment_date >= v_from_date)
      AND (v_to_date IS NULL OR p.payment_date <= v_to_date)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'payment_no' THEN p.name ILIKE '%' || v_search || '%'
               WHEN 'customer' THEN p.mobile_user_id IN (SELECT id FROM mobile_users WHERE name ILIKE '%' || v_search || '%')
               ELSE p.name ILIKE '%' || v_search || '%'
           END
      );

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            p.id,
            p.name,
            p.payment_date,
            p.amount,
            COALESCE(p.is_out, FALSE) AS is_out,
            pt.name AS payment_type_name,
            mu.name AS mobile_user_name,
            fs.name AS industry_name,
            p.state,
            p.payment_account_id,
            aa_paym.name AS payment_account_name,
            aa_paym.code AS payment_account_code,
            sm.id AS state_id,
            COALESCE(sm.name, INITCAP(p.state)) AS state_name,
            COALESCE(sm.code, LOWER(p.state)) AS state_code,
            COALESCE(alloc_info.allocated_amount, 0.00) AS allocated_amount,
            GREATEST(p.amount - COALESCE(alloc_info.allocated_amount, 0.00), 0.00) AS remaining_amount,
            COALESCE(inv_agg.invoices, '[]'::jsonb) AS invoices
        FROM account_payment p
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN mobile_users mu ON mu.id = p.mobile_user_id
        LEFT JOIN industry fs ON fs.id = p.industry_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = p.payment_account_id
        LEFT JOIN account_payment_state_master sm ON (
            p.state_id = sm.id OR
            (p.state_id IS NULL AND (LOWER(TRIM(sm.code)) = LOWER(TRIM(p.state)) OR LOWER(TRIM(sm.name)) = LOWER(TRIM(p.state))))
        )
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                SUM(pr.amount) AS allocated_amount
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            GROUP BY p_inner.id
        ) alloc_info ON alloc_info.payment_id = p.id
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                jsonb_agg(jsonb_build_object(
                    'move_id', inv_move.id,
                    'move_name', inv_move.name,
                    'move_date', inv_move.move_date,
                    'amount_allocated', pr.amount,
                    'partial_reconcile_id', pr.id
                )) AS invoices
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            JOIN account_move_line inv_line ON (
                (counterpart.credit > 0 AND inv_line.id = pr.debit_move_line_id) OR
                (counterpart.debit > 0 AND inv_line.id = pr.credit_move_line_id)
            )
            JOIN account_move inv_move ON inv_move.id = inv_line.move_id
            GROUP BY p_inner.id
        ) inv_agg ON inv_agg.payment_id = p.id
        WHERE mu.is_fuel_customer IS TRUE
          AND (v_id IS NULL OR p.id = v_id)
          AND (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
          AND (v_status_ids IS NULL OR sm.id = ANY(v_status_ids))
          AND (v_industry_id IS NULL OR p.industry_id = v_industry_id OR mu.industry_id = v_industry_id)
          AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
          AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
          AND (v_from_date IS NULL OR p.payment_date >= v_from_date)
          AND (v_to_date IS NULL OR p.payment_date <= v_to_date)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'payment_no' THEN p.name ILIKE '%' || v_search || '%'
                   WHEN 'customer' THEN p.mobile_user_id IN (SELECT id FROM mobile_users WHERE name ILIKE '%' || v_search || '%')
                   ELSE p.name ILIKE '%' || v_search || '%'
               END
          )
        ORDER BY p.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;


-- 3. Get Account Payment Dropdown List
DROP PROCEDURE IF EXISTS public.get_account_payment_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_account_payment_dropdown_list(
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
            'amount', t.amount
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name, amount
        FROM account_payment
        ORDER BY name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 4. Get Account Payment Form
DROP PROCEDURE IF EXISTS public.get_account_payment_form;
CREATE OR REPLACE PROCEDURE public.get_account_payment_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    v_image_url VARCHAR := NULLIF(TRIM(local_result->>'image_url'), '')::VARCHAR;
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            p.id,
            p.name,
            p.payment_date,
            p.amount,
            p.amount AS payment_amount,
            COALESCE(p.is_out, FALSE) AS is_out,
            COALESCE(alloc_info.allocated_amount, 0.00) AS allocated_amount,
            GREATEST(p.amount - COALESCE(alloc_info.allocated_amount, 0.00), 0.00) AS remaining_amount,
            p.payment_type_id,
            pt.name AS payment_type_name,
            p.mobile_user_id,
            mu.name AS mobile_user_name,
            p.industry_id,
            fs.name AS industry_name,
            p.browser_id,
            p.browser_day_id,
            p.daily_operation_id,
            p.shift_id,
            p.state,
            p.move_id,
            p.payment_account_id,
            aa_paym.name AS payment_account_name,
            aa_paym.code AS payment_account_code,
            COALESCE(inv_agg.invoices, '[]'::jsonb) AS invoices,
            COALESCE(img_agg.images, '[]'::jsonb) AS images
        FROM account_payment p
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN mobile_users mu ON mu.id = p.mobile_user_id
        LEFT JOIN industry fs ON fs.id = p.industry_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = p.payment_account_id
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                SUM(pr.amount) AS allocated_amount
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            GROUP BY p_inner.id
        ) alloc_info ON alloc_info.payment_id = p.id
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                jsonb_agg(jsonb_build_object(
                    'id', pr.id,
                    'move_id', inv_move.id,
                    'move_name', inv_move.name,
                    'move_date', inv_move.move_date,
                    'amount_allocated', pr.amount,
                    'partial_reconcile_id', pr.id
                )) AS invoices
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            JOIN account_move_line inv_line ON (
                (counterpart.credit > 0 AND inv_line.id = pr.debit_move_line_id) OR
                (counterpart.debit > 0 AND inv_line.id = pr.credit_move_line_id)
            )
            JOIN account_move inv_move ON inv_move.id = inv_line.move_id
            GROUP BY p_inner.id
        ) inv_agg ON inv_agg.payment_id = p.id
        LEFT JOIN (
            SELECT
                att.payment_id,
                jsonb_agg(jsonb_build_object(
                    'attachment_id', att.id,
                    'url', CASE
                        WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                        WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                        ELSE v_image_url || '/' || att.file_path
                    END,
                    'filename', att.filename
                ) ORDER BY att.id ASC) AS images
            FROM attachments att
            WHERE att.payment_id = v_id
            GROUP BY att.payment_id
        ) img_agg ON img_agg.payment_id = p.id
        WHERE p.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
    END IF;
END;
$BODY$;


-- Get Journal Entry header details and items for payments and direct entries.
-- Read the allocations created by invoice/bill settlement without following
-- unrelated allocations on either document.
CREATE OR REPLACE FUNCTION public.get_client_net_off_entry_lines(
    p_move_id INT, p_industry_id INT, p_filler_id INT)
RETURNS TABLE(id INT, account_id INT, mobile_user_id INT, debit NUMERIC, credit NUMERIC, leg TEXT)
LANGUAGE sql STABLE
AS $BODY$
    WITH entry_lines AS (
        SELECT line.id, line.account_id, line.mobile_user_id,
               COALESCE(line.debit, 0) AS debit, COALESCE(line.credit, 0) AS credit,
               CASE
                   WHEN line.name = 'Accounts Payable Net-Off' AND account_kind.code = 'liability_payable'
                        AND line.debit > 0 AND COALESCE(line.credit, 0) = 0 THEN 'bill'
                   WHEN line.name = 'Accounts Receivable Net-Off' AND account_kind.code = 'asset_receivable'
                        AND line.credit > 0 AND COALESCE(line.debit, 0) = 0 THEN 'invoice'
               END AS leg
        FROM account_move move
        JOIN account_move_type kind ON kind.id = move.type_id
        JOIN account_move_line line ON line.move_id = move.id
        LEFT JOIN account_account account ON account.id = line.account_id
        LEFT JOIN account_type account_kind ON account_kind.id = account.account_type_id
        WHERE move.id = p_move_id
          AND move.industry_id IS NOT DISTINCT FROM p_industry_id
          AND (p_filler_id IS NULL OR move.filler_id = p_filler_id)
          AND move.ref LIKE 'Net-off: % / %'
          AND (LOWER(TRIM(kind.code)) = 'entry' OR LOWER(TRIM(kind.name)) = 'entry')
          AND move.from_payment_type_id IS NULL AND move.to_payment_type_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM account_payment payment WHERE payment.move_id = move.id)
    )
    SELECT id, account_id, mobile_user_id, debit, credit, leg
    FROM entry_lines
    WHERE (SELECT COUNT(*) = 2 AND COUNT(DISTINCT leg) = 2
               AND COUNT(DISTINCT mobile_user_id) = 1 AND SUM(debit) = SUM(credit) FROM entry_lines);
$BODY$;


CREATE OR REPLACE FUNCTION public.get_client_net_off_allocations(
    p_move_id INT, p_industry_id INT, p_filler_id INT, p_allow_single_leg BOOLEAN)
RETURNS TABLE(allocation_id INT, entry_line_id INT, document_line_id INT, amount NUMERIC, full_reconcile_id INT)
LANGUAGE sql STABLE
AS $BODY$
    WITH allocations AS (
        SELECT partial.id AS allocation_id, entry.id AS entry_line_id,
               document.id AS document_line_id, partial.amount, partial.full_reconcile_id,
               entry.leg, document_move.industry_id, document_move.filler_id
        FROM public.get_client_net_off_entry_lines(p_move_id, p_industry_id, p_filler_id) entry
        JOIN account_partial_reconcile partial
          ON (entry.leg = 'bill' AND partial.debit_move_line_id = entry.id)
          OR (entry.leg = 'invoice' AND partial.credit_move_line_id = entry.id)
        JOIN account_move_line document ON document.id = CASE WHEN entry.leg = 'bill'
            THEN partial.credit_move_line_id ELSE partial.debit_move_line_id END
        JOIN account_move document_move ON document_move.id = document.move_id
        JOIN account_move_type kind ON kind.id = document_move.type_id
        WHERE document.account_id = entry.account_id
          AND COALESCE(document.mobile_user_id, document_move.mobile_user_id) = entry.mobile_user_id
          AND partial.amount > 0
          AND (
              (entry.leg = 'bill' AND LOWER(TRIM(COALESCE(kind.code, kind.name))) IN ('in_invoice', 'bill', 'vendor_bill', 'in_bill'))
              OR (entry.leg = 'invoice' AND LOWER(TRIM(COALESCE(kind.code, kind.name))) IN ('out_invoice', 'invoice'))
          )
    )
    SELECT allocation_id, entry_line_id, document_line_id, amount, full_reconcile_id
    FROM allocations
    WHERE (p_allow_single_leg OR (SELECT COUNT(DISTINCT leg) FROM allocations) = 2)
      AND NOT EXISTS (
          SELECT 1 FROM allocations outside_scope
          WHERE outside_scope.industry_id IS DISTINCT FROM p_industry_id
             OR (p_filler_id IS NOT NULL AND outside_scope.filler_id IS DISTINCT FROM p_filler_id)
      );
$BODY$;


CREATE OR REPLACE FUNCTION public.get_client_net_off_allocations(
    p_move_id INT, p_industry_id INT, p_filler_id INT)
RETURNS TABLE(allocation_id INT, entry_line_id INT, document_line_id INT, amount NUMERIC, full_reconcile_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT *
    FROM public.get_client_net_off_allocations(p_move_id, p_industry_id, p_filler_id, FALSE);
$BODY$;


DROP PROCEDURE IF EXISTS public.get_account_journal_entry_details;
CREATE OR REPLACE PROCEDURE public.get_account_journal_entry_details(
    INOUT result json)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_move_id INT := (local_result->>'move_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_net_off_station_id INT := v_industry_id;
    v_record JSONB;
    v_net_off_count INT := 0;
    v_direct_payment_count INT := 0;
    v_is_netting_off BOOLEAN := FALSE;
BEGIN
    IF v_move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry move_id is required.');
        RETURN;
    END IF;

    IF local_result->>'access_scope' = 'admin' THEN
        SELECT industry_id INTO v_net_off_station_id FROM account_move WHERE id = v_move_id;
    END IF;

    IF local_result->>'access_scope' = 'admin'
       OR (v_industry_id IS NOT NULL
           AND COALESCE((local_result->>'can_view_net_off_items')::BOOLEAN, FALSE)) THEN
        SELECT COUNT(DISTINCT entry_line_id)::INT INTO v_net_off_count
        FROM public.get_client_net_off_allocations(
            v_move_id, v_net_off_station_id, (local_result->>'net_off_filler_id')::INT, TRUE
        );
        v_is_netting_off := v_net_off_count > 0 OR EXISTS (
            SELECT 1 FROM public.get_client_net_off_entry_lines(
                v_move_id, v_net_off_station_id, (local_result->>'net_off_filler_id')::INT
            ) entry
            WHERE NOT EXISTS (
                SELECT 1 FROM account_partial_reconcile partial
                JOIN account_move_line line
                  ON line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
                WHERE line.move_id = v_move_id
            )
        );
    END IF;

    IF local_result->>'access_scope' = 'admin' AND NOT v_is_netting_off THEN
        SELECT COUNT(DISTINCT source_line_id)::INT INTO v_direct_payment_count
        FROM public.get_direct_payment_allocations(v_move_id, NULL, NULL, TRUE)
        WHERE source_line_id IN (SELECT id FROM account_move_line WHERE move_id = v_move_id);
    END IF;

    IF v_industry_id IS NOT NULL AND COALESCE((local_result->>'can_view_net_off_items')::BOOLEAN, FALSE)
       AND EXISTS (SELECT 1 FROM account_payment WHERE move_id = v_move_id AND industry_id = v_industry_id) THEN
        SELECT COUNT(DISTINCT payment_line_id)::INT INTO v_direct_payment_count
        FROM public.get_client_direct_payment_allocations(
            v_move_id, v_industry_id, (local_result->>'net_off_filler_id')::INT
        );
    END IF;

    SELECT jsonb_build_object(
        'journal_entry_id', journal_entry_move.id,
        'journal_entry_name', journal_entry_move.name,
        'journal_entry_status', journal_entry_state.name,
        'journal_entry_date', journal_entry_move.move_date,
        'linked_payments', CASE WHEN local_result->>'access_scope' = 'admin'
            OR COALESCE((local_result->>'can_view_linked_payment')::BOOLEAN, FALSE) THEN (
                SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'id', payment.id, 'name', payment.name, 'is_out', COALESCE(payment.is_out, FALSE),
                    'payment_date', payment.payment_date, 'amount', payment.amount,
                    'amount_allocated', NULLIF((
                        SELECT SUM(allocation.amount)
                        FROM public.get_direct_payment_allocations(
                            v_move_id,
                            v_industry_id,
                            (local_result->>'net_off_filler_id')::INT,
                            COALESCE(local_result->>'access_scope' = 'admin', FALSE)
                        ) allocation
                        JOIN account_move_line allocation_payment_line
                          ON allocation_payment_line.id = allocation.payment_line_id
                        WHERE allocation_payment_line.move_id = payment.move_id
                    ), 0)
                ) ORDER BY payment.payment_date DESC NULLS LAST, payment.id DESC), '[]'::JSONB)
                FROM account_payment payment
                WHERE payment.industry_id IS NOT DISTINCT FROM journal_entry_move.industry_id
                  AND payment.move_id IN (
                      SELECT journal_entry_move.id
                      UNION ALL
                      SELECT counterpart.move_id
                      FROM account_move_line line
                      JOIN account_partial_reconcile partial
                        ON line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
                      JOIN account_move_line counterpart ON counterpart.id = CASE
                          WHEN partial.debit_move_line_id = line.id THEN partial.credit_move_line_id
                          ELSE partial.debit_move_line_id
                      END
                      JOIN account_move counterpart_move ON counterpart_move.id = counterpart.move_id
                        AND counterpart_move.industry_id IS NOT DISTINCT FROM journal_entry_move.industry_id
                      WHERE line.move_id = journal_entry_move.id AND partial.amount > 0
                  )
            ) ELSE '[]'::JSONB END,
        'has_reconciled_items', GREATEST(COALESCE(reconciled_item_summary.reconciled_items_count, 0), v_net_off_count, v_direct_payment_count) > 0,
        'reconciled_items_count', GREATEST(COALESCE(reconciled_item_summary.reconciled_items_count, 0), v_net_off_count, v_direct_payment_count),
        'reconciliation_summary', (
            SELECT jsonb_build_object(
                'total_amount', COALESCE(SUM(eligible_line.total_amount), 0),
                'reconciled_amount', COALESCE(SUM(eligible_line.reconciled_amount), 0),
                'remaining_amount', COALESCE(SUM(eligible_line.remaining_amount), 0)
            )
            FROM (
                SELECT
                    (COALESCE(aml.debit, 0) + COALESCE(aml.credit, 0)) AS total_amount,
                    GREATEST(
                        (COALESCE(aml.debit, 0) + COALESCE(aml.credit, 0))
                        - public.get_account_move_line_residual(aml.id),
                        0
                    ) AS reconciled_amount,
                    public.get_account_move_line_residual(aml.id) AS remaining_amount
                FROM account_move_line aml
                JOIN account_account aa ON aa.id = aml.account_id
                JOIN account_type at ON at.id = aa.account_type_id
                WHERE aml.move_id = journal_entry_move.id
                  AND aml.mobile_user_id IS NOT NULL
                  AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
                  AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
                       OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
            ) eligible_line
        ),
        'journal_items', COALESCE(journal_item_agg.journal_items, '[]'::jsonb)
    ) || CASE WHEN v_is_netting_off THEN jsonb_build_object('is_netting_off', TRUE) ELSE '{}'::JSONB END
    INTO v_record
    FROM account_move journal_entry_move
    LEFT JOIN account_move_state journal_entry_state ON journal_entry_state.id = journal_entry_move.state_id
    LEFT JOIN LATERAL (
        SELECT COUNT(*)::INT AS reconciled_items_count
        FROM account_move_line reconciled_line
        WHERE reconciled_line.move_id = journal_entry_move.id
          AND (
              reconciled_line.full_reconcile_id IS NOT NULL
              OR EXISTS (
                  SELECT 1
                  FROM account_partial_reconcile partial
                  WHERE partial.debit_move_line_id = reconciled_line.id
                     OR partial.credit_move_line_id = reconciled_line.id
              )
          )
          AND EXISTS (
              SELECT 1
              FROM account_move source_move
              JOIN account_move_type source_type ON source_type.id = source_move.type_id
              WHERE source_move.id = journal_entry_move.id
                AND (LOWER(TRIM(COALESCE(source_type.code, ''))) = 'entry'
                     OR LOWER(TRIM(COALESCE(source_type.name, ''))) = 'entry')
                AND NOT EXISTS (SELECT 1 FROM account_payment source_payment WHERE source_payment.move_id = source_move.id)
                AND source_move.from_payment_type_id IS NULL
                AND source_move.to_payment_type_id IS NULL
                AND source_move.tax_statement_id IS NULL
                AND source_move.statement_id IS NULL
                AND source_move.reversed_entry_id IS NULL
                AND NOT EXISTS (
                    SELECT 1 FROM account_move_line tax_line
                    WHERE tax_line.move_id = source_move.id AND tax_line.tax_statement_id IS NOT NULL
                )
                AND source_move.subscription_id IS NULL
                AND source_move.shift_id IS NULL
                AND source_move.payment_history_id IS NULL
                AND source_move.product_payment_history_id IS NULL
                AND source_move.vehicle_id IS NULL
                AND source_move.browser_id IS NULL
                AND source_move.browser_day_id IS NULL
                AND source_move.browser_payment_history_id IS NULL
                AND source_move.daily_operation_id IS NULL
                AND source_move.fuel_invoice_type_id IS NULL
                AND source_move.split_id IS NULL
                AND COALESCE(source_move.is_invoice_split, FALSE) = FALSE
                AND NOT (
                    EXISTS (
                        SELECT 1
                        FROM account_move_line entry_line
                        JOIN account_partial_reconcile pr
                          ON pr.debit_move_line_id = entry_line.id OR pr.credit_move_line_id = entry_line.id
                        JOIN account_move_line peer_line
                          ON peer_line.id = CASE WHEN pr.debit_move_line_id = entry_line.id
                                                 THEN pr.credit_move_line_id ELSE pr.debit_move_line_id END
                        JOIN account_move peer_move ON peer_move.id = peer_line.move_id
                        JOIN account_move_type peer_type ON peer_type.id = peer_move.type_id
                        WHERE entry_line.move_id = source_move.id
                          AND (v_industry_id IS NULL OR NOT EXISTS (
                              SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id
                          ))
                          AND (LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note')
                               OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note', 'customer invoice'))
                    )
                    OR EXISTS (
                        SELECT 1
                        FROM account_move_line entry_line
                        JOIN account_partial_reconcile pr
                          ON pr.debit_move_line_id = entry_line.id OR pr.credit_move_line_id = entry_line.id
                        JOIN account_move_line peer_line
                          ON peer_line.id = CASE WHEN pr.debit_move_line_id = entry_line.id
                                                 THEN pr.credit_move_line_id ELSE pr.debit_move_line_id END
                        JOIN account_move peer_move ON peer_move.id = peer_line.move_id
                        JOIN account_move_type peer_type ON peer_type.id = peer_move.type_id
                        WHERE entry_line.move_id = source_move.id
                          AND (v_industry_id IS NULL OR NOT EXISTS (
                              SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id
                          ))
                          AND (LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund')
                               OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'vendor bill'))
                    )
                )
          )
    ) reconciled_item_summary ON TRUE
    LEFT JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
            'id', aml.id,
            'account_id', aml.account_id,
            'account_name', aa.name,
            'account_code', aa.code,
            'mobile_user_id', aml.mobile_user_id,
            'mobile_user_name', mu.name,
            'name', aml.name,
            'debit', COALESCE(aml.debit, 0.0),
            'credit', COALESCE(aml.credit, 0.0),
            'product_id', aml.product_id,
            'product_name', product.name,
            'quantity', COALESCE(aml.quantity, 0.0),
            'price', COALESCE(aml.price, 0.0),
            'subtotal', COALESCE(aml.subtotal, 0.0),
            'line_type', aml.line_type,
            'tax_line_id', aml.tax_line_id,
            'exclude_from_invoice_tab', COALESCE(aml.exclude_from_invoice_tab, FALSE)
        ) ORDER BY aml.id ASC) AS journal_items
        FROM account_move_line aml
        LEFT JOIN account_account aa ON aa.id = aml.account_id
        LEFT JOIN mobile_users mu ON mu.id = aml.mobile_user_id
        LEFT JOIN product_product product ON product.id = aml.product_id
        WHERE aml.move_id = journal_entry_move.id
    ) journal_item_agg ON TRUE
    WHERE journal_entry_move.id = v_move_id
      AND (v_industry_id IS NULL OR journal_entry_move.industry_id = v_industry_id);

    IF v_record IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry not found.');
        RETURN;
    END IF;

    IF local_result->>'access_scope' = 'admin' THEN
        v_record := v_record || jsonb_build_object('is_manual_direct_entry',
            NOT v_is_netting_off
            AND public.is_admin_manual_reconciliation_entry(v_move_id)
            AND NOT EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(v_move_id, NULL, NULL))
        );
    ELSIF v_industry_id IS NOT NULL THEN
        v_record := v_record || jsonb_build_object('is_manual_direct_entry',
            COALESCE((local_result->>'can_view_net_off_items')::BOOLEAN, FALSE)
            AND public.is_client_manual_reconciliation_entry(
                v_move_id, v_industry_id, (local_result->>'net_off_filler_id')::INT
            )
            AND NOT EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(
                v_move_id, v_industry_id, (local_result->>'net_off_filler_id')::INT
            ))
        );
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
END;
$BODY$;


CREATE OR REPLACE FUNCTION public.is_client_manual_reconciliation_entry(
    p_move_id INT, p_industry_id INT, p_filler_id INT)
RETURNS BOOLEAN
LANGUAGE sql STABLE
AS $BODY$
    SELECT EXISTS (
        SELECT 1
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = p_move_id
          AND m.industry_id = p_industry_id
          AND (p_filler_id IS NULL OR m.filler_id = p_filler_id)
          AND (LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(amt.name, ''))) = 'entry')
          AND NOT EXISTS (SELECT 1 FROM account_payment ap WHERE ap.move_id = m.id)
          AND m.from_payment_type_id IS NULL
          AND m.to_payment_type_id IS NULL
          AND m.tax_statement_id IS NULL
          AND m.statement_id IS NULL
          AND m.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = m.id AND tax_line.tax_statement_id IS NOT NULL
          )
          AND m.subscription_id IS NULL
          AND m.shift_id IS NULL
          AND m.payment_history_id IS NULL
          AND m.product_payment_history_id IS NULL
          AND m.vehicle_id IS NULL
          AND m.browser_id IS NULL
          AND m.browser_day_id IS NULL
          AND m.browser_payment_history_id IS NULL
          AND m.daily_operation_id IS NULL
          AND m.fuel_invoice_type_id IS NULL
          AND m.split_id IS NULL
          AND COALESCE(m.is_invoice_split, FALSE) = FALSE
          -- A payment-backed move can carry Invoice or Bill type metadata in legacy records.
          AND NOT (
              EXISTS (
                  SELECT 1
                  FROM account_move_line entry_line
                  JOIN account_partial_reconcile pr
                    ON pr.debit_move_line_id = entry_line.id OR pr.credit_move_line_id = entry_line.id
                  JOIN account_move_line peer_line
                    ON peer_line.id = CASE WHEN pr.debit_move_line_id = entry_line.id
                                           THEN pr.credit_move_line_id ELSE pr.debit_move_line_id END
                  JOIN account_move peer_move ON peer_move.id = peer_line.move_id
                  JOIN account_move_type peer_type ON peer_type.id = peer_move.type_id
                  WHERE entry_line.move_id = m.id
                    AND NOT EXISTS (SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id)
                    AND (LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note')
                         OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note', 'customer invoice'))
              )
              OR EXISTS (
                  SELECT 1
                  FROM account_move_line entry_line
                  JOIN account_partial_reconcile pr
                    ON pr.debit_move_line_id = entry_line.id OR pr.credit_move_line_id = entry_line.id
                  JOIN account_move_line peer_line
                    ON peer_line.id = CASE WHEN pr.debit_move_line_id = entry_line.id
                                           THEN pr.credit_move_line_id ELSE pr.debit_move_line_id END
                  JOIN account_move peer_move ON peer_move.id = peer_line.move_id
                  JOIN account_move_type peer_type ON peer_type.id = peer_move.type_id
                  WHERE entry_line.move_id = m.id
                    AND NOT EXISTS (SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id)
                    AND (LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund')
                         OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'vendor bill'))
              )
          )
    );
$BODY$;


-- Use the same journal-item pairs for listing, reconciliation, and identifying allocations.
CREATE OR REPLACE FUNCTION public.is_admin_manual_reconciliation_entry(p_move_id INT)
RETURNS BOOLEAN
LANGUAGE sql STABLE
AS $BODY$
    SELECT EXISTS (
        SELECT 1
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = p_move_id
          AND m.industry_id IS NULL
          AND (LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(amt.name, ''))) = 'entry')
          AND NOT EXISTS (SELECT 1 FROM account_payment ap WHERE ap.move_id = m.id)
          AND m.from_payment_type_id IS NULL
          AND m.to_payment_type_id IS NULL
          AND m.tax_statement_id IS NULL
          AND m.statement_id IS NULL
          AND m.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = m.id AND tax_line.tax_statement_id IS NOT NULL
          )
          AND m.subscription_id IS NULL
          AND m.shift_id IS NULL
          AND m.payment_history_id IS NULL
          AND m.product_payment_history_id IS NULL
          AND m.vehicle_id IS NULL
          AND m.browser_id IS NULL
          AND m.browser_day_id IS NULL
          AND m.browser_payment_history_id IS NULL
          AND m.daily_operation_id IS NULL
          AND m.fuel_invoice_type_id IS NULL
          AND m.split_id IS NULL
          AND COALESCE(m.is_invoice_split, FALSE) = FALSE
          AND NOT (
              EXISTS (
                  SELECT 1
                  FROM account_move_line entry_line
                  JOIN account_partial_reconcile pr
                    ON pr.debit_move_line_id = entry_line.id OR pr.credit_move_line_id = entry_line.id
                  JOIN account_move_line peer_line
                    ON peer_line.id = CASE WHEN pr.debit_move_line_id = entry_line.id
                                           THEN pr.credit_move_line_id ELSE pr.debit_move_line_id END
                  JOIN account_move peer_move ON peer_move.id = peer_line.move_id
                  JOIN account_move_type peer_type ON peer_type.id = peer_move.type_id
                  WHERE entry_line.move_id = m.id
                    AND NOT EXISTS (SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id)
                    AND (LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note')
                         OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note', 'customer invoice'))
              )
              OR EXISTS (
                  SELECT 1
                  FROM account_move_line entry_line
                  JOIN account_partial_reconcile pr
                    ON pr.debit_move_line_id = entry_line.id OR pr.credit_move_line_id = entry_line.id
                  JOIN account_move_line peer_line
                    ON peer_line.id = CASE WHEN pr.debit_move_line_id = entry_line.id
                                           THEN pr.credit_move_line_id ELSE pr.debit_move_line_id END
                  JOIN account_move peer_move ON peer_move.id = peer_line.move_id
                  JOIN account_move_type peer_type ON peer_type.id = peer_move.type_id
                  WHERE entry_line.move_id = m.id
                    AND NOT EXISTS (SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id)
                    AND (LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund')
                         OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'vendor bill'))
              )
          )
    );
$BODY$;


CREATE OR REPLACE FUNCTION public.get_direct_payment_pairs(
    p_move_id INT, p_station_id INT, p_filler_id INT, p_payment_id INT, p_is_admin BOOLEAN)
RETURNS TABLE(source_line_id INT, payment_line_id INT, payment_id INT, is_out BOOLEAN)
LANGUAGE sql STABLE
AS $BODY$
    SELECT source_line.id, payment_line.id, payment.id, COALESCE(payment.is_out, FALSE)
    FROM account_move source_move
    JOIN account_move_state source_state ON source_state.id = source_move.state_id
    JOIN account_move_line source_line ON source_line.move_id = source_move.id
    JOIN account_account account ON account.id = source_line.account_id
    JOIN account_type kind ON kind.id = account.account_type_id
    JOIN account_payment payment ON payment.industry_id IS NOT DISTINCT FROM p_station_id
      AND payment.mobile_user_id = COALESCE(source_line.mobile_user_id, source_move.mobile_user_id)
      AND (p_payment_id IS NULL OR payment.id = p_payment_id)
    LEFT JOIN account_payment_state_master payment_status ON payment_status.id = payment.state_id
    JOIN account_move payment_move ON payment_move.id = payment.move_id
      AND payment_move.industry_id IS NOT DISTINCT FROM p_station_id
    JOIN account_move_state payment_move_state ON payment_move_state.id = payment_move.state_id
    JOIN account_move_line payment_line ON payment_line.move_id = payment_move.id
      AND payment_line.account_id = source_line.account_id
      AND COALESCE(payment_line.mobile_user_id, payment_move.mobile_user_id, payment.mobile_user_id) = payment.mobile_user_id
    WHERE source_move.id = p_move_id
      AND CASE WHEN p_is_admin THEN p_station_id IS NULL AND public.is_admin_manual_reconciliation_entry(p_move_id)
               ELSE public.is_client_manual_reconciliation_entry(p_move_id, p_station_id, p_filler_id) END
      AND NOT EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(p_move_id, p_station_id, p_filler_id))
      AND (LOWER(TRIM(COALESCE(source_state.code, ''))) IN ('posted', 'confirmed')
           OR LOWER(TRIM(COALESCE(source_state.name, ''))) IN ('posted', 'confirmed'))
      AND LOWER(TRIM(COALESCE(payment_status.code, payment_status.name, payment.state, ''))) IN ('posted', 'confirmed')
      AND (LOWER(TRIM(COALESCE(payment_move_state.code, ''))) IN ('posted', 'confirmed')
           OR LOWER(TRIM(COALESCE(payment_move_state.name, ''))) IN ('posted', 'confirmed'))
      AND ((kind.code = 'asset_receivable' AND NOT COALESCE(payment.is_out, FALSE)
            AND source_line.debit > 0 AND COALESCE(source_line.credit, 0) = 0
            AND payment_line.credit > 0 AND COALESCE(payment_line.debit, 0) = 0)
           OR (kind.code = 'liability_payable' AND payment.is_out IS TRUE
               AND source_line.credit > 0 AND COALESCE(source_line.debit, 0) = 0
               AND payment_line.debit > 0 AND COALESCE(payment_line.credit, 0) = 0));
$BODY$;


CREATE OR REPLACE FUNCTION public.get_client_direct_payment_pairs(
    p_move_id INT, p_station_id INT, p_filler_id INT, p_payment_id INT)
RETURNS TABLE(source_line_id INT, payment_line_id INT, payment_id INT, is_out BOOLEAN)
LANGUAGE sql STABLE
AS $BODY$
    SELECT * FROM public.get_direct_payment_pairs(p_move_id, p_station_id, p_filler_id, p_payment_id, FALSE);
$BODY$;


CREATE OR REPLACE FUNCTION public.get_direct_payment_allocations(
    p_move_id INT, p_station_id INT, p_filler_id INT, p_is_admin BOOLEAN)
RETURNS TABLE(allocation_id INT, source_line_id INT, payment_line_id INT, amount NUMERIC, full_reconcile_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT DISTINCT partial.id, pair.source_line_id, pair.payment_line_id, partial.amount, partial.full_reconcile_id
    FROM account_move_line current_line
    JOIN account_partial_reconcile partial
      ON current_line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
    JOIN account_move_line peer_line ON peer_line.id = CASE WHEN partial.debit_move_line_id = current_line.id
        THEN partial.credit_move_line_id ELSE partial.debit_move_line_id END
    JOIN account_payment payment ON payment.move_id IN (p_move_id, peer_line.move_id)
      AND payment.industry_id IS NOT DISTINCT FROM p_station_id
    CROSS JOIN LATERAL public.get_direct_payment_pairs(
        CASE WHEN payment.move_id = p_move_id THEN peer_line.move_id ELSE p_move_id END,
        p_station_id, p_filler_id, payment.id, p_is_admin
    ) pair
    WHERE current_line.move_id = p_move_id
      AND partial.amount > 0
      AND partial.debit_move_line_id = CASE WHEN pair.is_out THEN pair.payment_line_id ELSE pair.source_line_id END
      AND partial.credit_move_line_id = CASE WHEN pair.is_out THEN pair.source_line_id ELSE pair.payment_line_id END;
$BODY$;


CREATE OR REPLACE FUNCTION public.get_client_direct_payment_allocations(
    p_move_id INT, p_station_id INT, p_filler_id INT)
RETURNS TABLE(allocation_id INT, source_line_id INT, payment_line_id INT, amount NUMERIC, full_reconcile_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT * FROM public.get_direct_payment_allocations(p_move_id, p_station_id, p_filler_id, FALSE);
$BODY$;


CREATE OR REPLACE PROCEDURE public.reconcile_client_direct_je_payment(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move_id INT := (result->>'move_id')::INT;
    v_payment_id INT := (result->>'payment_id')::INT;
    v_station_id INT := (result->>'industry_id')::INT;
    v_filler_id INT := (result->>'filler_id')::INT;
    v_is_admin BOOLEAN := COALESCE(result->>'access_scope' = 'admin', FALSE);
    v_source_line_ids INT[];
    v_payment_move_id INT;
    v_pair RECORD;
    v_applied JSON;
    v_amount NUMERIC := 0;
    v_source_residual NUMERIC;
    v_payment_residual NUMERIC;
    v_allocation NUMERIC;
BEGIN
    IF COALESCE(v_move_id, 0) <= 0 OR COALESCE(v_payment_id, 0) <= 0 OR (v_is_admin AND v_station_id IS NOT NULL)
       OR (NOT v_is_admin AND COALESCE(v_station_id, 0) <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', CASE WHEN v_is_admin THEN 'A Journal Entry and Payment in Admin accounting are required.'
                 ELSE 'A Journal Entry, Payment and authenticated Industry are required.' END);
        RETURN;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    SELECT move_id INTO v_payment_move_id FROM account_payment
    WHERE id = v_payment_id AND industry_id IS NOT DISTINCT FROM v_station_id
    FOR UPDATE NOWAIT;
    IF v_payment_move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', CASE WHEN v_is_admin THEN 'Posted Payment was not found in Admin accounting.'
                 ELSE 'Posted Payment was not found for this Industry.' END);
        RETURN;
    END IF;

    PERFORM id FROM account_move WHERE id IN (v_move_id, v_payment_move_id) ORDER BY id FOR UPDATE NOWAIT;
    PERFORM id FROM account_move_line WHERE move_id IN (v_move_id, v_payment_move_id) ORDER BY id FOR UPDATE NOWAIT;

    IF NOT v_is_admin AND json_typeof(result->'source_line_ids') = 'array' THEN
        v_source_line_ids := ARRAY(SELECT value::INT FROM json_array_elements_text(result->'source_line_ids'));
    END IF;

    FOR v_pair IN
        SELECT pair.source_line_id, pair.payment_line_id, pair.is_out, NULL::NUMERIC AS available_amount
        FROM public.get_direct_payment_pairs(v_move_id, v_station_id, v_filler_id, v_payment_id, v_is_admin) pair
        WHERE v_source_line_ids IS NULL
        UNION ALL
        SELECT pair.source_line_id, pair.payment_line_id, pair.is_out, pair.available_amount
        FROM public.get_client_payment_direct_je_pairs(v_payment_id, v_station_id, v_filler_id, v_move_id) pair
        WHERE v_source_line_ids IS NOT NULL AND pair.source_line_id = ANY(v_source_line_ids)
        ORDER BY source_line_id, payment_line_id
    LOOP
        v_source_residual := public.get_account_move_line_residual(v_pair.source_line_id);
        v_payment_residual := public.get_account_move_line_residual(v_pair.payment_line_id);
        IF EXISTS (SELECT 1 FROM account_move_line WHERE id IN (v_pair.source_line_id, v_pair.payment_line_id)
                   AND full_reconcile_id IS NOT NULL)
           OR v_source_residual <= 0 OR v_payment_residual <= 0 THEN
            CONTINUE;
        END IF;

        v_allocation := NULL;
        IF v_source_line_ids IS NOT NULL THEN
            v_allocation := LEAST(v_source_residual, v_payment_residual, v_pair.available_amount - v_amount);
            EXIT WHEN v_allocation <= 0;
        END IF;

        IF EXISTS (
            SELECT 1 FROM public.get_direct_journal_reconciliation_lines(ARRAY[v_pair.source_line_id, v_pair.payment_line_id]) linked
            JOIN account_move_line line ON line.id = linked.line_id
            JOIN account_move move ON move.id = line.move_id
            WHERE move.industry_id IS DISTINCT FROM v_station_id
        ) THEN
            RAISE EXCEPTION '%', CASE WHEN v_is_admin THEN 'The matching group must belong to Admin accounting.'
                ELSE 'The matching group must belong to this Industry.' END;
        END IF;

        v_applied := '{}'::JSON;
        CALL public.reconcile_move_lines(
            CASE WHEN v_pair.is_out THEN v_pair.payment_line_id ELSE v_pair.source_line_id END,
            CASE WHEN v_pair.is_out THEN v_pair.source_line_id ELSE v_pair.payment_line_id END,
            v_allocation, v_applied
        );
        IF (v_applied->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
            RAISE EXCEPTION '%', COALESCE(v_applied->>'message', 'Payment could not be reconciled.');
        END IF;
        v_amount := v_amount + (v_applied->'data'->>'amount_reconciled')::NUMERIC;
    END LOOP;

    IF v_amount = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No matching open Payment and Journal Entry items were found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0, 'status', true, 'message', 'Payment reconciled successfully.',
        'data', jsonb_build_object('amount_reconciled', v_amount)
    );
EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
    result := jsonb_build_object('code', 1, 'status', false, 'message', 'The reconciliation is being updated. Refresh and try again.');
END;
$BODY$;


-- Traverse both sides of an allocation and all members of any full group.
CREATE OR REPLACE FUNCTION public.get_direct_journal_reconciliation_lines(p_line_ids INT[])
RETURNS TABLE(line_id INT)
LANGUAGE sql STABLE
AS $BODY$
    WITH RECURSIVE connected_lines(id) AS (
        SELECT aml.id
        FROM account_move_line aml
        WHERE aml.id = ANY(p_line_ids)
          AND (
              aml.full_reconcile_id IS NOT NULL
              OR EXISTS (
                  SELECT 1 FROM account_partial_reconcile partial
                  WHERE partial.debit_move_line_id = aml.id OR partial.credit_move_line_id = aml.id
              )
          )
        UNION
        SELECT neighbor.id
        FROM connected_lines connected
        JOIN account_move_line current_line ON current_line.id = connected.id
        CROSS JOIN LATERAL (
            SELECT CASE WHEN partial.debit_move_line_id = connected.id
                        THEN partial.credit_move_line_id ELSE partial.debit_move_line_id END AS id
            FROM account_partial_reconcile partial
            WHERE partial.debit_move_line_id = connected.id OR partial.credit_move_line_id = connected.id
            UNION ALL
            SELECT group_member.id
            FROM (
                SELECT current_line.full_reconcile_id AS group_id
                WHERE current_line.full_reconcile_id IS NOT NULL
                UNION
                SELECT partial.full_reconcile_id
                FROM account_partial_reconcile partial
                WHERE partial.full_reconcile_id IS NOT NULL
                  AND (partial.debit_move_line_id = connected.id OR partial.credit_move_line_id = connected.id)
            ) full_group
            CROSS JOIN LATERAL (
                SELECT member.id
                FROM account_move_line member
                WHERE member.full_reconcile_id = full_group.group_id
                UNION ALL
                SELECT endpoint.id
                FROM account_partial_reconcile partial
                CROSS JOIN LATERAL (VALUES (partial.debit_move_line_id), (partial.credit_move_line_id)) endpoint(id)
                WHERE partial.full_reconcile_id = full_group.group_id
            ) group_member
        ) neighbor
    )
    SELECT id FROM connected_lines;
$BODY$;


-- Reverse lookup and Apply share the same line-level candidates and Payment balance.
CREATE OR REPLACE FUNCTION public.get_client_payment_direct_je_pairs(
    p_payment_id INT, p_station_id INT, p_filler_id INT, p_move_id INT
)
RETURNS TABLE(
    move_id INT, source_line_id INT, payment_line_id INT, is_out BOOLEAN,
    original_amount NUMERIC, outstanding_amount NUMERIC, available_amount NUMERIC
)
LANGUAGE sql STABLE
AS $BODY$
    WITH scoped_payment AS MATERIALIZED (
        SELECT payment.id, payment.move_id, payment.mobile_user_id,
               ROUND(payment.amount - COALESCE(allocated.total_allocated::NUMERIC, 0), 2) AS available_amount
        FROM account_payment payment
        LEFT JOIN public.v_account_payment_allocated_totals allocated ON allocated.payment_id = payment.id
        WHERE payment.id = p_payment_id AND payment.industry_id = p_station_id
    ), candidate_moves AS (
        SELECT DISTINCT source_move.id
        FROM scoped_payment payment
        JOIN account_move_line payment_line ON payment_line.move_id = payment.move_id
            AND payment_line.mobile_user_id = payment.mobile_user_id
        JOIN account_move_line source_line ON source_line.account_id = payment_line.account_id
            AND source_line.mobile_user_id = payment.mobile_user_id
        JOIN account_move source_move ON source_move.id = source_line.move_id
        WHERE payment.available_amount > 0
          AND source_move.industry_id = p_station_id
          AND source_move.id <> payment.move_id
          AND (p_move_id IS NULL OR source_move.id = p_move_id)
    )
    SELECT candidate.id, pair.source_line_id, pair.payment_line_id, pair.is_out,
           ROUND(CASE WHEN pair.is_out THEN source_line.credit ELSE source_line.debit END::NUMERIC, 2),
           residual.amount, payment.available_amount
    FROM candidate_moves candidate
    CROSS JOIN scoped_payment payment
    CROSS JOIN LATERAL public.get_client_direct_payment_pairs(candidate.id, p_station_id, p_filler_id, payment.id) pair
    JOIN account_move_line source_line ON source_line.id = pair.source_line_id
        AND source_line.mobile_user_id = payment.mobile_user_id
    JOIN account_move_line payment_line ON payment_line.id = pair.payment_line_id
        AND payment_line.mobile_user_id = payment.mobile_user_id
    CROSS JOIN LATERAL (SELECT public.get_account_move_line_residual(source_line.id) AS amount) residual
    WHERE source_line.full_reconcile_id IS NULL AND payment_line.full_reconcile_id IS NULL
      AND residual.amount > 0 AND public.get_account_move_line_residual(payment_line.id) > 0
      AND NOT EXISTS (
          SELECT 1
          FROM public.get_direct_journal_reconciliation_lines(ARRAY[pair.source_line_id, pair.payment_line_id]) linked
          JOIN account_move_line line ON line.id = linked.line_id
          JOIN account_move move ON move.id = line.move_id
          WHERE move.industry_id IS DISTINCT FROM p_station_id
      );
$BODY$;


-- Get all Journal Items connected to a Manual Direct Journal Entry's reconciliation groups.
-- Derive the display number without changing the popup rows or allocation totals.
CREATE OR REPLACE FUNCTION public.get_journal_item_matching_number(
    p_line_id INT, p_full_reconcile_id INT)
RETURNS TEXT
LANGUAGE sql STABLE
AS $BODY$
    SELECT COALESCE(
        p_full_reconcile_id::TEXT,
        (
            WITH connected AS MATERIALIZED (
                SELECT line_id
                FROM public.get_direct_journal_reconciliation_lines(ARRAY[p_line_id])
            )
            SELECT 'P' || MIN(allocation_id)::TEXT
            FROM (
                SELECT partial.id AS allocation_id
                FROM connected
                JOIN account_partial_reconcile partial ON partial.debit_move_line_id = connected.line_id
                UNION ALL
                SELECT partial.id
                FROM connected
                JOIN account_partial_reconcile partial ON partial.credit_move_line_id = connected.line_id
            ) allocations
        )
    );
$BODY$;


-- Both accounting scopes use the same Netting-off rows and matching amounts.
CREATE OR REPLACE FUNCTION public.get_net_off_reconciled_items(
    v_move_id INT, v_industry_id INT, v_filler_id INT)
RETURNS JSONB
LANGUAGE sql STABLE
AS $BODY$
    WITH allocated_items AS (
        SELECT endpoint.line_id, allocation.allocation_id, allocation.amount, allocation.full_reconcile_id
        FROM public.get_client_net_off_allocations(v_move_id, v_industry_id, v_filler_id, TRUE) allocation
        CROSS JOIN LATERAL (VALUES (allocation.entry_line_id), (allocation.document_line_id)) endpoint(line_id)
    ), item_totals AS (
        SELECT line_id, SUM(amount) AS amount_reconciled,
               CASE WHEN COUNT(*) = 1 THEN MIN(allocation_id) END AS partial_reconcile_id,
               jsonb_agg(jsonb_build_object(
                   'partial_reconcile_id', allocation_id,
                   'amount_reconciled', amount
               ) ORDER BY allocation_id) AS partial_reconcile_ids,
               MAX(full_reconcile_id) AS full_reconcile_id
        FROM allocated_items
        GROUP BY line_id
    )
    SELECT jsonb_agg(jsonb_build_object(
        'move_line_id', line.id,
        'move_id', move.id,
        'journal_entry', move.name,
        'journal_entry_date', move.move_date,
        'account_id', line.account_id,
        'account_name', account.name,
        'account_code', account.code,
        'partner_id', partner.id,
        'partner_name', partner.name,
        'description', line.name,
        'debit', COALESCE(line.debit, 0),
        'credit', COALESCE(line.credit, 0),
        'full_reconcile_id', full_group.id,
        'partial_reconcile_id', item_totals.partial_reconcile_id,
        'partial_reconcile_ids', item_totals.partial_reconcile_ids,
        'amount_reconciled', item_totals.amount_reconciled,
        'matching_number', public.get_journal_item_matching_number(
            line.id, COALESCE(line.full_reconcile_id, full_group.id)
        )
    ) ORDER BY move.id <> v_move_id, move.id, line.id)
    FROM item_totals
    JOIN account_move_line line ON line.id = item_totals.line_id
    JOIN account_move move ON move.id = line.move_id
    LEFT JOIN account_account account ON account.id = line.account_id
    LEFT JOIN mobile_users partner ON partner.id = COALESCE(line.mobile_user_id, move.mobile_user_id)
    LEFT JOIN account_full_reconcile full_group ON full_group.id = item_totals.full_reconcile_id;
$BODY$;


-- Direct allocations that a Client Manual Direct JE popup can display and remove.
CREATE OR REPLACE FUNCTION public.get_direct_je_allocations(
    p_move_id INT, p_station_id INT, p_filler_id INT, p_is_admin BOOLEAN
)
RETURNS TABLE(allocation_id INT, source_line_id INT, counterpart_line_id INT)
LANGUAGE sql STABLE
AS $BODY$
    WITH payment_allocations AS MATERIALIZED (
        SELECT allocation_id
        FROM public.get_direct_payment_allocations(p_move_id, p_station_id, p_filler_id, p_is_admin)
    )
    SELECT partial.id, source.id, counterpart.id
    FROM account_move source_move
    JOIN account_move_state source_state ON source_state.id = source_move.state_id
    JOIN account_move_line source ON source.move_id = source_move.id
    JOIN account_partial_reconcile partial
      ON source.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
    JOIN account_move_line counterpart ON counterpart.id = CASE WHEN partial.debit_move_line_id = source.id
        THEN partial.credit_move_line_id ELSE partial.debit_move_line_id END
      AND counterpart.move_id <> source_move.id AND counterpart.account_id = source.account_id
    JOIN account_move counterpart_move ON counterpart_move.id = counterpart.move_id
      AND counterpart_move.industry_id IS NOT DISTINCT FROM p_station_id
    JOIN account_move_state counterpart_state ON counterpart_state.id = counterpart_move.state_id
    JOIN account_account account ON account.id = source.account_id
    JOIN account_type kind ON kind.id = account.account_type_id
    WHERE source_move.id = p_move_id
      AND CASE WHEN p_is_admin THEN p_station_id IS NULL AND public.is_admin_manual_reconciliation_entry(p_move_id)
               ELSE public.is_client_manual_reconciliation_entry(p_move_id, p_station_id, p_filler_id) END
      AND NOT EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(p_move_id, p_station_id, p_filler_id))
      AND (LOWER(TRIM(source_state.code)) IN ('confirmed', 'posted')
           OR LOWER(TRIM(source_state.name)) IN ('confirmed', 'posted'))
      AND (LOWER(TRIM(counterpart_state.code)) IN ('confirmed', 'posted')
           OR LOWER(TRIM(counterpart_state.name)) IN ('confirmed', 'posted'))
      AND partial.amount > 0
      AND LOWER(TRIM(kind.code)) IN ('asset_receivable', 'liability_payable')
      AND ((partial.debit_move_line_id = source.id AND source.debit > 0 AND counterpart.credit > 0)
           OR (partial.credit_move_line_id = source.id AND source.credit > 0 AND counterpart.debit > 0))
      AND (
          EXISTS (SELECT 1 FROM payment_allocations payment WHERE payment.allocation_id = partial.id)
          OR (
              source.mobile_user_id = counterpart.mobile_user_id
              AND CASE WHEN p_is_admin THEN public.is_admin_manual_reconciliation_entry(counterpart.move_id)
                       ELSE public.is_client_manual_reconciliation_entry(counterpart.move_id, p_station_id, p_filler_id) END
              AND NOT EXISTS (
                  SELECT 1 FROM public.get_client_net_off_entry_lines(counterpart.move_id, p_station_id, p_filler_id)
              )
          )
      );
$BODY$;



CREATE OR REPLACE FUNCTION public.get_client_direct_je_allocations(
    p_move_id INT, p_station_id INT, p_filler_id INT
)
RETURNS TABLE(allocation_id INT, source_line_id INT, counterpart_line_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT * FROM public.get_direct_je_allocations(p_move_id, p_station_id, p_filler_id, FALSE);
$BODY$;

DROP PROCEDURE IF EXISTS public.get_direct_journal_entry_reconciled_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_direct_journal_entry_reconciled_items(
    INOUT result json)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_move_id INT := NULLIF(local_result->>'move_id', '')::INT;
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_filler_id INT := NULLIF(local_result->>'filler_id', '')::INT;
    v_can_view_all_documents BOOLEAN := COALESCE((local_result->>'can_view_all_documents')::BOOLEAN, FALSE);
    v_document_filler_id INT := (local_result->>'document_filler_id')::INT;
    v_direct_only BOOLEAN := COALESCE((local_result->>'direct_only')::BOOLEAN, FALSE);
    v_is_payment BOOLEAN;
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid move_id is required.');
        RETURN;
    END IF;
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    IF v_direct_only AND (
        NOT public.is_client_manual_reconciliation_entry(v_move_id, v_industry_id, v_filler_id)
        OR EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(v_move_id, v_industry_id, v_filler_id))
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry is not an accessible Manual Direct Journal Entry.');
        RETURN;
    END IF;

    v_records := public.get_net_off_reconciled_items(v_move_id, v_industry_id, v_filler_id);
    IF v_records IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
        RETURN;
    END IF;

    v_is_payment := EXISTS (SELECT 1 FROM account_payment WHERE move_id = v_move_id AND industry_id = v_industry_id);
    IF NOT v_is_payment AND NOT public.is_client_manual_reconciliation_entry(v_move_id, v_industry_id, v_filler_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry is not an accessible Manual Direct Journal Entry.');
        RETURN;
    END IF;

    WITH direct_allocations AS MATERIALIZED (
        SELECT * FROM public.get_client_direct_je_allocations(v_move_id, v_industry_id, v_filler_id)
        WHERE v_direct_only
    ), payment_allocations AS MATERIALIZED (
        SELECT * FROM public.get_client_direct_payment_allocations(v_move_id, v_industry_id, v_filler_id)
        WHERE NOT v_direct_only
    ), related_documents AS MATERIALIZED (
        SELECT DISTINCT document_line.id AS line_id, partial.id AS allocation_id
        FROM payment_allocations matched
        JOIN account_move_line payment_line ON payment_line.id = matched.payment_line_id
        JOIN account_partial_reconcile partial
          ON payment_line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
        JOIN account_move_line document_line
          ON document_line.id = CASE WHEN partial.debit_move_line_id = payment_line.id
                                     THEN partial.credit_move_line_id ELSE partial.debit_move_line_id END
        JOIN account_move document_move ON document_move.id = document_line.move_id
          AND document_move.industry_id = v_industry_id
          AND (v_can_view_all_documents
               OR COALESCE(document_move.filler_id, document_move.mobile_user_id) = v_document_filler_id)
        JOIN account_move_type document_type ON document_type.id = document_move.type_id
        WHERE NOT v_is_payment
          AND partial.amount > 0
          AND NOT EXISTS (SELECT 1 FROM account_payment WHERE move_id = document_move.id)
          AND (LOWER(TRIM(document_type.code)) IN ('invoice', 'out_invoice', 'client_invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill')
               OR LOWER(TRIM(document_type.name)) IN ('invoice', 'out_invoice', 'client_invoice', 'customer invoice',
                                                     'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'vendor bill'))
    ), connected_lines AS (
        SELECT line_id FROM public.get_direct_journal_reconciliation_lines(
            ARRAY(SELECT id FROM account_move_line WHERE move_id = v_move_id AND NOT v_is_payment)
        )
        WHERE NOT v_direct_only
        UNION
        SELECT source_line_id FROM direct_allocations
        UNION
        SELECT counterpart_line_id FROM direct_allocations
        UNION
        SELECT source_line_id FROM payment_allocations
        UNION
        SELECT payment_line_id FROM payment_allocations
        UNION
        SELECT line_id FROM related_documents
    ), reconciled_lines AS MATERIALIZED (
        SELECT aml.id AS move_line_id,
               aml.move_id,
               move.name AS journal_entry,
               move.move_date AS journal_entry_date,
               aml.account_id,
               account.name AS account_name,
               account.code AS account_code,
               aml.mobile_user_id AS partner_id,
               partner.name AS partner_name,
               COALESCE(aml.debit, 0.0) AS debit,
               COALESCE(aml.credit, 0.0) AS credit,
               aml.full_reconcile_id,
               EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id) AS is_related_document,
               COUNT(DISTINCT partial.id)::INT AS partial_reconcile_count,
               MIN(partial.id) AS single_partial_reconcile_id,
               COALESCE(SUM(partial.amount), 0.0) AS amount_reconciled,
               COALESCE(
                   jsonb_agg(
                       jsonb_build_object(
                           'partial_reconcile_id', partial.id,
                           'amount_reconciled', partial.amount
                       ) ORDER BY partial.id
                   ) FILTER (WHERE partial.id IS NOT NULL),
                   '[]'::JSONB
               ) AS partial_reconciles
        FROM account_move_line aml
        JOIN connected_lines connected ON connected.line_id = aml.id
        JOIN account_move move ON move.id = aml.move_id
          AND move.industry_id = v_industry_id
          AND (v_direct_only OR v_filler_id IS NULL OR move.filler_id = v_filler_id
               OR EXISTS (SELECT 1 FROM payment_allocations matched WHERE matched.payment_line_id = aml.id)
               OR EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id))
        -- Manual Direct Journal Entries are posted by the Confirm action.
        JOIN account_move_state move_state ON move_state.id = move.state_id
          AND (LOWER(TRIM(COALESCE(move_state.code, ''))) IN ('confirmed', 'posted')
               OR LOWER(TRIM(COALESCE(move_state.name, ''))) IN ('confirmed', 'posted'))
        LEFT JOIN account_account account ON account.id = aml.account_id
        LEFT JOIN mobile_users partner ON partner.id = aml.mobile_user_id
        LEFT JOIN account_partial_reconcile partial
          ON (partial.debit_move_line_id = aml.id OR partial.credit_move_line_id = aml.id)
          AND CASE WHEN v_direct_only THEN
              EXISTS (SELECT 1 FROM direct_allocations direct WHERE direct.allocation_id = partial.id)
          ELSE
              (NOT v_is_payment AND NOT EXISTS (SELECT 1 FROM account_payment WHERE move_id = move.id)
               AND NOT EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id))
              OR EXISTS (SELECT 1 FROM payment_allocations matched WHERE matched.allocation_id = partial.id)
              OR EXISTS (SELECT 1 FROM related_documents document
                         WHERE document.line_id = aml.id AND document.allocation_id = partial.id)
          END
        WHERE v_direct_only OR NOT EXISTS (SELECT 1 FROM payment_allocations)
           OR public.is_client_manual_reconciliation_entry(move.id, v_industry_id, v_filler_id)
           OR EXISTS (SELECT 1 FROM payment_allocations matched WHERE matched.payment_line_id = aml.id)
           OR EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id)
        GROUP BY aml.id, aml.move_id, move.name, move.move_date, aml.account_id,
                 account.name, account.code, aml.mobile_user_id, partner.name,
                 aml.debit, aml.credit, aml.full_reconcile_id
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'move_line_id', reconciled_lines.move_line_id,
                'move_id', reconciled_lines.move_id,
                'journal_entry', reconciled_lines.journal_entry,
                'journal_entry_date', reconciled_lines.journal_entry_date,
                'account_id', reconciled_lines.account_id,
                'account_name', reconciled_lines.account_name,
                'account_code', reconciled_lines.account_code,
                'partner_id', reconciled_lines.partner_id,
                'partner_name', reconciled_lines.partner_name,
                'debit', reconciled_lines.debit,
                'credit', reconciled_lines.credit,
                'full_reconcile_id', reconciled_lines.full_reconcile_id,
                'partial_reconcile_id', CASE WHEN reconciled_lines.partial_reconcile_count = 1
                                             THEN reconciled_lines.single_partial_reconcile_id ELSE NULL END,
                'partial_reconcile_ids', reconciled_lines.partial_reconciles,
                'amount_reconciled', reconciled_lines.amount_reconciled,
                'matching_number', public.get_journal_item_matching_number(
                    reconciled_lines.move_line_id, reconciled_lines.full_reconcile_id
                )
            ) || CASE WHEN reconciled_lines.is_related_document THEN jsonb_build_object('is_related_document', TRUE)
                      ELSE '{}'::JSONB END ORDER BY reconciled_lines.full_reconcile_id,
                       reconciled_lines.journal_entry_date,
                       reconciled_lines.move_id,
                       reconciled_lines.move_line_id
        ),
        '[]'::JSONB
    ) INTO v_records
    FROM reconciled_lines;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_direct_journal_entry_reconciled_payments(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move_id INT := (result->>'move_id')::INT;
    v_industry_id INT := (result->>'industry_id')::INT;
    v_filler_id INT := (result->>'filler_id')::INT;
    v_is_admin BOOLEAN := COALESCE(result->>'access_scope' = 'admin', FALSE);
    v_records JSONB;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid move_id is required.');
        RETURN;
    END IF;
    IF v_is_admin AND v_industry_id IS NOT NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid Admin accounting scope is required.');
        RETURN;
    END IF;
    IF NOT v_is_admin AND COALESCE(v_industry_id, 0) <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(v_move_id, v_industry_id, v_filler_id)) THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', '[]'::JSONB);
        RETURN;
    END IF;
    IF NOT (CASE WHEN v_is_admin THEN public.is_admin_manual_reconciliation_entry(v_move_id)
                 ELSE public.is_client_manual_reconciliation_entry(v_move_id, v_industry_id, v_filler_id) END) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry is not an accessible Manual Direct Journal Entry.');
        RETURN;
    END IF;

    WITH matching_payment_lines AS (
        SELECT DISTINCT pair.payment_id, pair.payment_line_id
        FROM public.get_direct_payment_pairs(v_move_id, v_industry_id, v_filler_id, NULL, v_is_admin) pair
        JOIN account_move_line source_line ON source_line.id = pair.source_line_id
        JOIN account_move_line payment_line ON payment_line.id = pair.payment_line_id
        WHERE source_line.full_reconcile_id IS NULL AND payment_line.full_reconcile_id IS NULL
          AND public.get_account_move_line_residual(source_line.id) > 0
    ), available_payments AS (
        SELECT payment_id, SUM(public.get_account_move_line_residual(payment_line_id)) AS amount_residual
        FROM matching_payment_lines
        GROUP BY payment_id
        HAVING SUM(public.get_account_move_line_residual(payment_line_id)) > 0
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'payment_id', payment.id,
        'payment_name', payment.name,
        'payment_date', payment.payment_date,
        'payment_amount', payment.amount,
        'amount_residual', available.amount_residual,
        'payment_type', CASE WHEN payment.is_out THEN 'Vendor Payment' ELSE 'Customer Receipt' END,
        'payment_move_id', payment.move_id
    ) ORDER BY payment.payment_date DESC NULLS LAST, payment.id DESC), '[]'::JSONB)
    INTO v_records
    FROM available_payments available
    JOIN account_payment payment ON payment.id = available.payment_id;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
END;
$BODY$;


CREATE OR REPLACE PROCEDURE public.get_client_payment_reconcilable_direct_journal_entries(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payment_id INT := (result->>'payment_id')::INT;
    v_station_id INT := (result->>'industry_id')::INT;
    v_records JSONB;
BEGIN
    IF COALESCE(v_payment_id, 0) <= 0 OR COALESCE(v_station_id, 0) <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message',
            'A valid Payment and authenticated Industry are required.');
        RETURN;
    END IF;

    WITH matching_lines AS (
        SELECT DISTINCT move_id, source_line_id, original_amount, outstanding_amount
        FROM public.get_client_payment_direct_je_pairs(v_payment_id, v_station_id, NULL, NULL)
    ), available_entries AS (
        SELECT move_id, ARRAY_AGG(source_line_id ORDER BY source_line_id) AS source_line_ids,
               SUM(original_amount) AS original_amount,
               SUM(original_amount - outstanding_amount) AS reconciled_amount,
               SUM(outstanding_amount) AS outstanding_amount
        FROM matching_lines
        GROUP BY move_id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'move_id', move.id,
        'move_name', move.name,
        'move_date', move.move_date,
        'source_line_ids', available.source_line_ids,
        'original_amount', available.original_amount,
        'reconciled_amount', available.reconciled_amount,
        'outstanding_amount', available.outstanding_amount
    ) ORDER BY move.move_date DESC NULLS LAST, move.id DESC), '[]'::JSONB)
    INTO v_records
    FROM available_entries available
    JOIN account_move move ON move.id = available.move_id;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
END;
$BODY$;


-- Remove only the selected Direct JE/Payment allocations. Callers hold the reconciliation lock.
CREATE OR REPLACE PROCEDURE public.unreconcile_direct_payment_allocations(
    v_move_id INT, v_industry_id INT, v_selected_ids INT[], v_is_admin BOOLEAN, INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payment_allocations INT[];
    v_allocation_id INT;
    v_full_ids INT[];
    v_cleanup JSON;
BEGIN
    result := NULL;
    SELECT ARRAY_AGG(allocation_id ORDER BY allocation_id) INTO v_payment_allocations
    FROM public.get_direct_payment_allocations(v_move_id, v_industry_id, NULL, v_is_admin)
    WHERE source_line_id = ANY(v_selected_ids) AND payment_line_id = ANY(v_selected_ids);

    IF v_payment_allocations IS NOT NULL THEN
        -- Unlink the selected Direct JE/Payment pairs and preserve other allocations on the Payment.
        IF EXISTS (
            SELECT id FROM unnest(v_selected_ids) selected(id)
            EXCEPT
            SELECT endpoint.line_id FROM account_partial_reconcile partial
            CROSS JOIN LATERAL (VALUES (partial.debit_move_line_id), (partial.credit_move_line_id)) endpoint(line_id)
            WHERE partial.id = ANY(v_payment_allocations)
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Select both Journal Items for each Payment allocation to unreconcile.');
            RETURN;
        END IF;

        SELECT ARRAY_AGG(DISTINCT full_reconcile_id) INTO v_full_ids FROM account_partial_reconcile
        WHERE id = ANY(v_payment_allocations) AND full_reconcile_id IS NOT NULL;
        IF EXISTS (
            SELECT 1 FROM account_move_line line JOIN account_move move ON move.id = line.move_id
            WHERE move.industry_id IS DISTINCT FROM v_industry_id
              AND (line.full_reconcile_id = ANY(v_full_ids) OR EXISTS (
                  SELECT 1 FROM account_partial_reconcile partial
                  WHERE partial.full_reconcile_id = ANY(v_full_ids)
                    AND line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
              ))
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', CASE WHEN v_is_admin THEN 'The matching group must belong to Admin accounting.'
                     ELSE 'The matching group must belong to this Industry.' END);
            RETURN;
        END IF;

        PERFORM id FROM account_move_line
        WHERE id = ANY(v_selected_ids) OR full_reconcile_id = ANY(v_full_ids)
        ORDER BY id FOR UPDATE NOWAIT;
        PERFORM id FROM account_partial_reconcile
        WHERE id = ANY(v_payment_allocations) OR full_reconcile_id = ANY(v_full_ids)
        ORDER BY id FOR UPDATE NOWAIT;

        FOREACH v_allocation_id IN ARRAY v_payment_allocations LOOP
            CALL public.unreconcile_move_lines(v_allocation_id, v_cleanup);
            IF (v_cleanup->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
                RAISE EXCEPTION '%', COALESCE(v_cleanup->>'message', 'Payment allocation could not be unreconciled.');
            END IF;
        END LOOP;
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment allocations unreconciled successfully.');
        RETURN;
    END IF;

END;
$BODY$;


-- Remove only the allocations between the requested Direct JE and the selected
-- Payment. Other allocations of the same Payment (Invoices, Bills, Journal
-- Entries) stay reconciled and the shared helper clears full-reconcile links
-- when the removal breaks a full reconciliation group.
CREATE OR REPLACE PROCEDURE public.unreconcile_client_direct_je_payment(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move_id INT := (result->>'move_id')::INT;
    v_payment_id INT := (result->>'payment_id')::INT;
    v_station_id INT := (result->>'industry_id')::INT;
    v_filler_id INT := (result->>'filler_id')::INT;
    v_is_admin BOOLEAN := COALESCE(result->>'access_scope' = 'admin', FALSE);
    v_payment_move_id INT;
    v_selected_line_ids INT[];
    v_removed_count INT;
    v_cleanup JSON;
BEGIN
    IF COALESCE(v_move_id, 0) <= 0 OR COALESCE(v_payment_id, 0) <= 0
       OR (v_is_admin AND v_station_id IS NOT NULL)
       OR (NOT v_is_admin AND COALESCE(v_station_id, 0) <= 0) THEN
        result := jsonb_build_object(
            'code', 1, 'status', false,
            'message', CASE WHEN v_is_admin
                THEN 'A Journal Entry and Payment in Admin accounting are required.'
                ELSE 'A Journal Entry, Payment and authenticated Industry are required.' END
        );
        RETURN;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    SELECT move_id INTO v_payment_move_id
    FROM account_payment
    WHERE id = v_payment_id AND industry_id IS NOT DISTINCT FROM v_station_id;

    IF v_payment_move_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1, 'status', false,
            'message', CASE WHEN v_is_admin
                THEN 'Posted Payment was not found in Admin accounting.'
                ELSE 'Posted Payment was not found for this Industry.' END
        );
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(v_move_id, v_station_id, v_filler_id)) THEN
        result := jsonb_build_object(
            'code', 1, 'status', false,
            'message', 'Netting-off allocations must be unreconciled from their settlement entry.'
        );
        RETURN;
    END IF;

    IF (v_is_admin AND NOT public.is_admin_manual_reconciliation_entry(v_move_id))
       OR (NOT v_is_admin AND NOT public.is_client_manual_reconciliation_entry(v_move_id, v_station_id, v_filler_id)) THEN
        result := jsonb_build_object(
            'code', 1, 'status', false,
            'message', 'Journal Entry is not an accessible Manual Direct Journal Entry.'
        );
        RETURN;
    END IF;

    -- Only the allocations that link this Direct JE to the selected Payment.
    WITH payment_allocations AS (
        SELECT allocation.source_line_id, allocation.payment_line_id
        FROM public.get_direct_payment_allocations(v_move_id, v_station_id, v_filler_id, v_is_admin) allocation
        JOIN account_move_line payment_line ON payment_line.id = allocation.payment_line_id
        WHERE payment_line.move_id = v_payment_move_id
    )
    SELECT COUNT(*), ARRAY(
        SELECT DISTINCT line_id
        FROM (
            SELECT source_line_id AS line_id FROM payment_allocations
            UNION
            SELECT payment_line_id AS line_id FROM payment_allocations
        ) endpoints
    )
    INTO v_removed_count, v_selected_line_ids
    FROM payment_allocations;

    IF COALESCE(v_removed_count, 0) = 0 OR COALESCE(cardinality(v_selected_line_ids), 0) = 0 THEN
        result := jsonb_build_object(
            'code', 1, 'status', false,
            'message', 'No reconciled Payment and Journal Entry items were found.'
        );
        RETURN;
    END IF;

    -- The shared helper deletes only the selected Direct JE/Payment pairs,
    -- preserves every other allocation on the Payment, and clears the affected
    -- full-reconcile references.
    CALL public.unreconcile_direct_payment_allocations(
        v_move_id, v_station_id, v_selected_line_ids, v_is_admin, v_cleanup
    );
    IF v_cleanup IS NULL OR (v_cleanup->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
        result := jsonb_build_object(
            'code', 1, 'status', false,
            'message', COALESCE(v_cleanup->>'message', 'Payment allocation could not be unreconciled.')
        );
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0, 'status', true,
        'message', 'Payment and Journal Entry items unreconciled successfully.',
        'data', jsonb_build_object(
            'removed_allocation_count', v_removed_count,
            'affected_move_ids', ARRAY[v_move_id, v_payment_move_id]
        )
    );
EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
    result := jsonb_build_object(
        'code', 1, 'status', false,
        'message', 'The reconciliation is being updated. Refresh and try again.'
    );
END;
$BODY$;


-- Undo the matching groups of selected Manual Direct Journal Items.
CREATE OR REPLACE PROCEDURE public.unreconcile_client_journal_entry(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move_id INT := (result->>'move_id')::INT;
    v_industry_id INT := (result->>'industry_id')::INT;
    v_is_admin BOOLEAN := COALESCE(result->>'access_scope' = 'admin', FALSE);
    v_selected_ids INT[];
    v_partial_ids INT[];
    v_partial_id INT;
    v_line_ids INT[];
    v_move_ids INT[];
    v_full_ids INT[];
    v_removed_count INT;
    v_cleanup JSON;
BEGIN
    IF result->>'partial_reconcile_ids' IS NOT NULL THEN
        IF result->>'move_line_ids' IS NOT NULL THEN
            result := json_build_object('code', 1, 'status', false, 'message', 'Provide one reconciliation selection.');
            RETURN;
        END IF;
        SELECT ARRAY(
            SELECT DISTINCT value::INT FROM json_array_elements_text(result->'partial_reconcile_ids')
            ORDER BY value::INT
        ) INTO v_partial_ids;
    ELSE
        SELECT ARRAY(SELECT DISTINCT value::INT FROM json_array_elements_text(result->'move_line_ids'))
        INTO v_selected_ids;
    END IF;

    IF v_move_id IS NULL OR v_move_id <= 0
       OR (v_is_admin AND (v_industry_id IS NOT NULL OR v_partial_ids IS NULL))
       OR (NOT v_is_admin AND COALESCE(v_industry_id, 0) <= 0)
       OR COALESCE(cardinality(v_partial_ids), cardinality(v_selected_ids), 0) = 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'A Journal Entry and selected Journal Items are required.');
        RETURN;
    END IF;

    -- Serialize against reconciliation. Use NOWAIT below because a reconcile
    -- caller can already hold move or line locks while waiting for this lock.
    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    IF v_partial_ids IS NOT NULL THEN
        WITH authorized_allocations AS MATERIALIZED (
            SELECT partial.*
            FROM public.get_direct_je_allocations(v_move_id, v_industry_id, NULL, v_is_admin) allocation
            JOIN account_partial_reconcile partial ON partial.id = allocation.allocation_id
            WHERE partial.id = ANY(v_partial_ids)
        )
        SELECT (SELECT COUNT(*) FROM authorized_allocations), ARRAY(
            SELECT DISTINCT endpoint.line_id
            FROM authorized_allocations partial
            CROSS JOIN LATERAL (VALUES (partial.debit_move_line_id), (partial.credit_move_line_id)) endpoint(line_id)
        ), ARRAY(
            SELECT DISTINCT full_reconcile_id FROM authorized_allocations WHERE full_reconcile_id IS NOT NULL
        ) INTO v_removed_count, v_line_ids, v_full_ids;
        IF v_removed_count <> cardinality(v_partial_ids) THEN
            result := json_build_object('code', 1, 'status', false, 'message',
                'Select active allocations directly linked to this Manual Direct Journal Entry.');
            RETURN;
        END IF;
        SELECT ARRAY(SELECT DISTINCT move_id FROM account_move_line WHERE id = ANY(v_line_ids))
        INTO v_move_ids;

        PERFORM id FROM account_move WHERE id = ANY(v_move_ids) ORDER BY id FOR UPDATE NOWAIT;
        PERFORM id FROM account_move_line
        WHERE id = ANY(v_line_ids) OR full_reconcile_id = ANY(v_full_ids)
        ORDER BY id FOR UPDATE NOWAIT;
        PERFORM id FROM account_partial_reconcile
        WHERE id = ANY(v_partial_ids) OR full_reconcile_id = ANY(v_full_ids)
        ORDER BY id FOR UPDATE NOWAIT;

        IF EXISTS (
            SELECT id FROM unnest(v_partial_ids) selected(id)
            EXCEPT
            SELECT allocation_id
            FROM public.get_direct_je_allocations(v_move_id, v_industry_id, NULL, v_is_admin)
        ) OR EXISTS (
            SELECT 1
            FROM account_move_line line JOIN account_move move ON move.id = line.move_id
            WHERE move.industry_id IS DISTINCT FROM v_industry_id
              AND (line.full_reconcile_id = ANY(v_full_ids) OR EXISTS (
                  SELECT 1 FROM account_partial_reconcile partial
                  WHERE partial.full_reconcile_id = ANY(v_full_ids)
                    AND line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
              ))
        ) THEN
            result := json_build_object('code', 1, 'status', false, 'message',
                'Select active allocations directly linked to this Manual Direct Journal Entry.');
            RETURN;
        END IF;

        FOREACH v_partial_id IN ARRAY v_partial_ids LOOP
            CALL public.unreconcile_move_lines(v_partial_id, v_cleanup);
            IF (v_cleanup->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
                RAISE EXCEPTION '%', COALESCE(v_cleanup->>'message', 'Journal Items could not be unreconciled.');
            END IF;
        END LOOP;
        result := json_build_object('code', 0, 'status', true, 'message', 'Journal Items unreconciled successfully.',
            'data', json_build_object('removed_allocation_count', v_removed_count, 'affected_move_ids', v_move_ids));
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(v_move_id, v_industry_id, NULL)) THEN
        IF (result->>'can_unreconcile_net_off')::BOOLEAN IS DISTINCT FROM TRUE THEN
            result := json_build_object('code', 1, 'status', false, 'message', 'Access Denied.');
            RETURN;
        END IF;

        result := json_build_object(
            'journal_entry_id', v_move_id,
            'move_line_ids', v_selected_ids,
            'industry_id', v_industry_id
        );
        CALL public.unreconcile_client_net_off_groups(result);
        RETURN;
    END IF;

    IF NOT public.is_client_manual_reconciliation_entry(v_move_id, v_industry_id, NULL)
       OR EXISTS (
           SELECT id FROM unnest(v_selected_ids) selected(id)
           EXCEPT
           SELECT line_id FROM public.get_direct_journal_reconciliation_lines(
               ARRAY(SELECT id FROM account_move_line WHERE move_id = v_move_id)
           )
       ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Select reconciled Journal Items linked to this Manual Direct Journal Entry.');
        RETURN;
    END IF;

    SELECT ARRAY(SELECT line_id FROM public.get_direct_journal_reconciliation_lines(v_selected_ids))
    INTO v_line_ids;
    SELECT ARRAY(SELECT DISTINCT move_id FROM account_move_line WHERE id = ANY(v_line_ids))
    INTO v_move_ids;

    PERFORM id FROM account_move
    WHERE id = v_move_id OR id = ANY(v_move_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    PERFORM id FROM account_move_line
    WHERE id = ANY(v_line_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    PERFORM id FROM account_partial_reconcile
    WHERE debit_move_line_id = ANY(v_line_ids) OR credit_move_line_id = ANY(v_line_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    -- Reject the entire operation if any connected entry belongs to another
    -- station. Connected Payments, Invoices, Bills and Manual Direct Journal
    -- Entries are all valid members of the reconciliation group.
    IF EXISTS (
        SELECT 1 FROM account_move
        WHERE id = ANY(v_move_ids)
          AND industry_id IS DISTINCT FROM v_industry_id
    ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'The entire reconciliation group must belong to this Industry.');
        RETURN;
    END IF;

    SELECT ARRAY(
        SELECT full_reconcile_id FROM account_move_line
        WHERE id = ANY(v_line_ids) AND full_reconcile_id IS NOT NULL
        UNION
        SELECT full_reconcile_id FROM account_partial_reconcile
        WHERE full_reconcile_id IS NOT NULL
          AND (debit_move_line_id = ANY(v_line_ids) OR credit_move_line_id = ANY(v_line_ids))
    ) INTO v_full_ids;

    DELETE FROM account_partial_reconcile
    WHERE debit_move_line_id = ANY(v_line_ids) OR credit_move_line_id = ANY(v_line_ids);
    GET DIAGNOSTICS v_removed_count = ROW_COUNT;

    UPDATE account_move_line SET full_reconcile_id = NULL
    WHERE id = ANY(v_line_ids) AND full_reconcile_id = ANY(v_full_ids);

    DELETE FROM account_full_reconcile WHERE id = ANY(v_full_ids);

    result := json_build_object(
        'code', 0, 'status', true, 'message', 'Journal Items unreconciled successfully.',
        'data', json_build_object('removed_allocation_count', v_removed_count, 'affected_move_ids', v_move_ids)
    );
EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
    result := json_build_object('code', 1, 'status', false, 'message', 'The reconciliation is being updated. Refresh the Journal Items and try again.');
END;
$BODY$;


-- Admin accounting operates on Manual Direct Journal Entries without a Industry.
-- Undo the matching groups of selected Admin Manual Direct Journal Items.
CREATE OR REPLACE PROCEDURE public.unreconcile_admin_journal_entry(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move_id INT := (result->>'move_id')::INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(result->>'access_scope', '')));
    v_net_off_station_id INT;
    v_selected_ids INT[];
    v_line_ids INT[];
    v_move_ids INT[];
    v_full_ids INT[];
    v_removed_count INT;
BEGIN
    IF v_access_scope <> 'admin' THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'A valid Admin accounting scope is required.');
        RETURN;
    END IF;

    IF result->>'partial_reconcile_ids' IS NOT NULL THEN
        -- The allocation path uses the same validation and cleanup in both scopes.
        result := (result::JSONB || jsonb_build_object('access_scope', 'admin'))::JSON;
        CALL public.unreconcile_client_journal_entry(result);
        RETURN;
    END IF;

    SELECT ARRAY(SELECT DISTINCT value::INT FROM json_array_elements_text(result->'move_line_ids'))
    INTO v_selected_ids;

    IF v_move_id IS NULL OR v_move_id <= 0 OR cardinality(v_selected_ids) = 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'A Journal Entry and selected Journal Items are required.');
        RETURN;
    END IF;

    SELECT industry_id INTO v_net_off_station_id FROM account_move WHERE id = v_move_id;
    IF EXISTS (SELECT 1 FROM public.get_client_net_off_entry_lines(v_move_id, v_net_off_station_id, NULL)) THEN
        result := json_build_object(
            'journal_entry_id', v_move_id,
            'move_line_ids', v_selected_ids,
            'industry_id', v_net_off_station_id,
            'access_scope', 'admin'
        );
        CALL public.unreconcile_client_net_off_groups(result);
        RETURN;
    END IF;

    -- Serialize against reconciliation. Use NOWAIT below because a reconcile
    -- caller can already hold move or line locks while waiting for this lock.
    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    -- Standard Reconciliation Popup calls unreconcile the complete connected
    -- group. The payment-allocation helper stays reserved for the dedicated
    -- Direct JE Payment popup APIs.
    IF NOT public.is_admin_manual_reconciliation_entry(v_move_id)
       OR EXISTS (
           SELECT id FROM unnest(v_selected_ids) selected(id)
           EXCEPT
           SELECT line_id FROM public.get_direct_journal_reconciliation_lines(
               ARRAY(SELECT id FROM account_move_line WHERE move_id = v_move_id)
           )
       ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Select reconciled Journal Items linked to this Manual Direct Journal Entry.');
        RETURN;
    END IF;

    SELECT ARRAY(SELECT line_id FROM public.get_direct_journal_reconciliation_lines(v_selected_ids))
    INTO v_line_ids;
    SELECT ARRAY(SELECT DISTINCT move_id FROM account_move_line WHERE id = ANY(v_line_ids))
    INTO v_move_ids;

    PERFORM id FROM account_move
    WHERE id = v_move_id OR id = ANY(v_move_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    PERFORM id FROM account_move_line
    WHERE id = ANY(v_line_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    PERFORM id FROM account_partial_reconcile
    WHERE debit_move_line_id = ANY(v_line_ids) OR credit_move_line_id = ANY(v_line_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    -- Reject the entire operation if a connected entry belongs to another
    -- accounting scope. Connected Payments, Invoices, Bills and Manual Direct
    -- Journal Entries with no Industry are all valid group members.
    IF NOT public.is_admin_manual_reconciliation_entry(v_move_id)
       OR EXISTS (
           SELECT 1 FROM unnest(v_move_ids) affected(move_id)
           JOIN account_move move ON move.id = affected.move_id
           WHERE move.industry_id IS NOT NULL
       ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Unreconcile is only available for reconciliation groups in Admin accounting.');
        RETURN;
    END IF;

    SELECT ARRAY(
        SELECT full_reconcile_id FROM account_move_line
        WHERE id = ANY(v_line_ids) AND full_reconcile_id IS NOT NULL
        UNION
        SELECT full_reconcile_id FROM account_partial_reconcile
        WHERE full_reconcile_id IS NOT NULL
          AND (debit_move_line_id = ANY(v_line_ids) OR credit_move_line_id = ANY(v_line_ids))
    ) INTO v_full_ids;

    DELETE FROM account_partial_reconcile
    WHERE debit_move_line_id = ANY(v_line_ids) OR credit_move_line_id = ANY(v_line_ids);
    GET DIAGNOSTICS v_removed_count = ROW_COUNT;

    UPDATE account_move_line SET full_reconcile_id = NULL
    WHERE id = ANY(v_line_ids) AND full_reconcile_id = ANY(v_full_ids);

    DELETE FROM account_full_reconcile WHERE id = ANY(v_full_ids);

    result := json_build_object(
        'code', 0, 'status', true, 'message', 'Journal Items unreconciled successfully.',
        'data', json_build_object('removed_allocation_count', v_removed_count, 'affected_move_ids', v_move_ids)
    );
EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
    result := json_build_object('code', 1, 'status', false, 'message', 'The reconciliation is being updated. Refresh the Journal Items and try again.');
END;
$BODY$;


-- Get all Journal Items connected to an Admin Manual Direct Journal Entry's reconciliation groups.
DROP PROCEDURE IF EXISTS public.get_admin_direct_journal_entry_reconciled_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_admin_direct_journal_entry_reconciled_items(
    INOUT result json)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_move_id INT := NULLIF(local_result->>'move_id', '')::INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_net_off_station_id INT;
    v_direct_only BOOLEAN := COALESCE((local_result->>'direct_only')::BOOLEAN, FALSE);
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid move_id is required.');
        RETURN;
    END IF;
    IF v_access_scope <> 'admin' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid Admin accounting scope is required.');
        RETURN;
    END IF;

    SELECT industry_id INTO v_net_off_station_id FROM account_move WHERE id = v_move_id;
    v_records := public.get_net_off_reconciled_items(v_move_id, v_net_off_station_id, NULL);
    IF v_records IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
        RETURN;
    END IF;

    IF NOT public.is_admin_manual_reconciliation_entry(v_move_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry is not an accessible Manual Direct Journal Entry.');
        RETURN;
    END IF;

    WITH direct_allocations AS MATERIALIZED (
        SELECT * FROM public.get_direct_je_allocations(v_move_id, NULL, NULL, TRUE)
        WHERE v_direct_only
    ), payment_allocations AS MATERIALIZED (
        SELECT * FROM public.get_direct_payment_allocations(v_move_id, NULL, NULL, TRUE)
        WHERE NOT v_direct_only
    ), related_documents AS MATERIALIZED (
        -- Documents reached through a connected Payment must stay visible so a
        -- single selected item can resolve the full reconciliation group.
        SELECT DISTINCT document_line.id AS line_id, partial.id AS allocation_id
        FROM payment_allocations matched
        JOIN account_move_line payment_line ON payment_line.id = matched.payment_line_id
        JOIN account_partial_reconcile partial
          ON payment_line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
        JOIN account_move_line document_line
          ON document_line.id = CASE WHEN partial.debit_move_line_id = payment_line.id
                                     THEN partial.credit_move_line_id ELSE partial.debit_move_line_id END
        JOIN account_move document_move ON document_move.id = document_line.move_id
          AND document_move.industry_id IS NULL
        JOIN account_move_type document_type ON document_type.id = document_move.type_id
        WHERE partial.amount > 0
          AND NOT EXISTS (SELECT 1 FROM account_payment WHERE move_id = document_move.id)
          AND (LOWER(TRIM(document_type.code)) IN ('invoice', 'out_invoice', 'client_invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill')
               OR LOWER(TRIM(document_type.name)) IN ('invoice', 'out_invoice', 'client_invoice', 'customer invoice',
                                                     'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'vendor bill'))
    ), connected_lines AS (
        SELECT line_id FROM public.get_direct_journal_reconciliation_lines(
            ARRAY(SELECT id FROM account_move_line WHERE move_id = v_move_id)
        )
        WHERE NOT v_direct_only
        UNION
        SELECT source_line_id FROM direct_allocations
        UNION
        SELECT counterpart_line_id FROM direct_allocations
        UNION
        SELECT source_line_id FROM payment_allocations
        UNION
        SELECT payment_line_id FROM payment_allocations
        UNION
        SELECT line_id FROM related_documents
    ), reconciled_lines AS MATERIALIZED (
        SELECT aml.id AS move_line_id,
               aml.move_id,
               move.name AS journal_entry,
               move.move_date AS journal_entry_date,
               aml.account_id,
               account.name AS account_name,
               account.code AS account_code,
               aml.mobile_user_id AS partner_id,
               partner.name AS partner_name,
               COALESCE(aml.debit, 0.0) AS debit,
               COALESCE(aml.credit, 0.0) AS credit,
               aml.full_reconcile_id,
               EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id) AS is_related_document,
               COUNT(DISTINCT partial.id)::INT AS partial_reconcile_count,
               MIN(partial.id) AS single_partial_reconcile_id,
               COALESCE(SUM(partial.amount), 0.0) AS amount_reconciled,
               COALESCE(
                   jsonb_agg(
                       jsonb_build_object(
                           'partial_reconcile_id', partial.id,
                           'amount_reconciled', partial.amount
                       ) ORDER BY partial.id
                   ) FILTER (WHERE partial.id IS NOT NULL),
                   '[]'::JSONB
               ) AS partial_reconciles
        FROM account_move_line aml
        JOIN connected_lines connected ON connected.line_id = aml.id
        JOIN account_move move ON move.id = aml.move_id
          AND move.industry_id IS NULL
        -- Confirm is the posting action for Manual Direct Journal Entries.
        JOIN account_move_state move_state ON move_state.id = move.state_id
          AND (LOWER(TRIM(COALESCE(move_state.code, ''))) IN ('confirmed', 'posted')
               OR LOWER(TRIM(COALESCE(move_state.name, ''))) IN ('confirmed', 'posted'))
        LEFT JOIN account_account account ON account.id = aml.account_id
        LEFT JOIN mobile_users partner ON partner.id = aml.mobile_user_id
        LEFT JOIN account_partial_reconcile partial
          ON (partial.debit_move_line_id = aml.id OR partial.credit_move_line_id = aml.id)
          AND CASE WHEN v_direct_only THEN
              EXISTS (SELECT 1 FROM direct_allocations direct WHERE direct.allocation_id = partial.id)
          ELSE
              (NOT EXISTS (SELECT 1 FROM payment_allocations)
               AND NOT EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id))
              OR EXISTS (SELECT 1 FROM payment_allocations matched WHERE matched.allocation_id = partial.id)
              OR EXISTS (SELECT 1 FROM related_documents document
                         WHERE document.line_id = aml.id AND document.allocation_id = partial.id)
          END
        WHERE v_direct_only OR NOT EXISTS (SELECT 1 FROM payment_allocations)
           OR public.is_admin_manual_reconciliation_entry(move.id)
           OR EXISTS (SELECT 1 FROM payment_allocations matched WHERE matched.payment_line_id = aml.id)
           OR EXISTS (SELECT 1 FROM related_documents document WHERE document.line_id = aml.id)
        GROUP BY aml.id, aml.move_id, move.name, move.move_date, aml.account_id,
                 account.name, account.code, aml.mobile_user_id, partner.name,
                 aml.debit, aml.credit, aml.full_reconcile_id
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'move_line_id', reconciled_lines.move_line_id,
                'move_id', reconciled_lines.move_id,
                'journal_entry', reconciled_lines.journal_entry,
                'journal_entry_date', reconciled_lines.journal_entry_date,
                'account_id', reconciled_lines.account_id,
                'account_name', reconciled_lines.account_name,
                'account_code', reconciled_lines.account_code,
                'partner_id', reconciled_lines.partner_id,
                'partner_name', reconciled_lines.partner_name,
                'debit', reconciled_lines.debit,
                'credit', reconciled_lines.credit,
                'full_reconcile_id', reconciled_lines.full_reconcile_id,
                'partial_reconcile_id', CASE WHEN reconciled_lines.partial_reconcile_count = 1
                                             THEN reconciled_lines.single_partial_reconcile_id ELSE NULL END,
                'partial_reconcile_ids', reconciled_lines.partial_reconciles,
                'amount_reconciled', reconciled_lines.amount_reconciled,
                'matching_number', public.get_journal_item_matching_number(
                    reconciled_lines.move_line_id, reconciled_lines.full_reconcile_id
                )
            ) || CASE WHEN reconciled_lines.is_related_document THEN jsonb_build_object('is_related_document', TRUE)
                      ELSE '{}'::JSONB END
            ORDER BY reconciled_lines.full_reconcile_id,
                     reconciled_lines.journal_entry_date,
                     reconciled_lines.move_id,
                     reconciled_lines.move_line_id
        ),
        '[]'::JSONB
    ) INTO v_records
    FROM reconciled_lines;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
END;
$BODY$;


-- 5. Update Account Payment
DROP PROCEDURE IF EXISTS public.update_account_payment;
CREATE OR REPLACE PROCEDURE public.update_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_payment_date DATE := (local_result->>'payment_date')::DATE;
    v_amount NUMERIC(14, 2) := ROUND((local_result->>'amount')::NUMERIC, 2);
    v_payment_type_id INT := (local_result->>'payment_type_id')::INT;
    v_payment_account_id INT := (local_result->>'payment_account_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_state VARCHAR := (local_result->>'state')::VARCHAR;
    v_state_id INT := (local_result->>'state_id')::INT;
    v_is_out BOOLEAN := (local_result->>'is_out')::BOOLEAN;
    v_invoices JSONB := (local_result->'invoices')::JSONB;
    inv_elem JSONB;
    inv_move_id INT;
    inv_amt NUMERIC(14, 2);
    v_recon_res JSONB;
    v_curr_state VARCHAR;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    SELECT state INTO v_curr_state FROM account_payment WHERE id = v_id;
    IF v_curr_state IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    IF local_result ? 'payment_account_id' AND v_payment_account_id IS NOT NULL AND v_payment_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_payment_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment_account_id.');
            RETURN;
        END IF;
    END IF;

    UPDATE account_payment
    SET name = COALESCE(v_name, name),
        payment_date = COALESCE(v_payment_date, payment_date),
        amount = COALESCE(v_amount, amount),
        payment_type_id = CASE WHEN v_payment_type_id = 0 THEN NULL WHEN v_payment_type_id IS NOT NULL THEN v_payment_type_id ELSE payment_type_id END,
        payment_account_id = CASE
            WHEN local_result ? 'payment_account_id' THEN (CASE WHEN v_payment_account_id <= 0 THEN NULL ELSE v_payment_account_id END)
            WHEN v_payment_type_id IS NOT NULL AND v_payment_type_id > 0 THEN COALESCE((SELECT account_id FROM payment_type WHERE id = v_payment_type_id), payment_account_id)
            ELSE payment_account_id
        END,
        mobile_user_id = CASE WHEN v_mobile_user_id = 0 THEN NULL WHEN v_mobile_user_id IS NOT NULL THEN v_mobile_user_id ELSE mobile_user_id END,
        industry_id = CASE WHEN v_industry_id = 0 THEN NULL WHEN v_industry_id IS NOT NULL THEN v_industry_id ELSE industry_id END,
        browser_id = CASE WHEN v_browser_id = 0 THEN NULL WHEN v_browser_id IS NOT NULL THEN v_browser_id ELSE browser_id END,
        browser_day_id = CASE WHEN v_browser_day_id = 0 THEN NULL WHEN v_browser_day_id IS NOT NULL THEN v_browser_day_id ELSE browser_day_id END,
        daily_operation_id = CASE WHEN v_daily_operation_id = 0 THEN NULL WHEN v_daily_operation_id IS NOT NULL THEN v_daily_operation_id ELSE daily_operation_id END,
        shift_id = CASE WHEN v_shift_id = 0 THEN NULL WHEN v_shift_id IS NOT NULL THEN v_shift_id ELSE shift_id END,
        is_out = CASE WHEN local_result ? 'is_out' THEN v_is_out ELSE is_out END
    WHERE id = v_id;

    -- Update linked vat_ledger entries if this payment is linked to a VAT statement
    UPDATE vat_ledger
    SET debit = COALESCE(v_amount, debit),
        date = COALESCE(v_payment_date, date),
        industry_id = CASE
            WHEN v_industry_id IS NOT NULL AND v_industry_id > 0 THEN v_industry_id
            ELSE industry_id
        END
    WHERE payment_id = v_id;

    -- Update linked invoices if provided and payment is posted
    IF v_invoices IS NOT NULL AND LOWER(TRIM(v_curr_state)) = 'posted' THEN
        CALL public.unreconcile_payment(v_id);

        IF jsonb_array_length(v_invoices) > 0 THEN
            FOR inv_elem IN SELECT * FROM jsonb_array_elements(v_invoices)
            LOOP
                inv_move_id := (inv_elem->>'move_id')::INT;
                inv_amt := COALESCE((inv_elem->>'amount')::NUMERIC, 0.0);

                IF inv_move_id IS NOT NULL THEN
                    CALL public.reconcile_invoice_payment(inv_move_id, v_id, inv_amt, v_recon_res);
                END IF;
            END LOOP;
        END IF;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment updated successfully.');
END;
$BODY$;


-- 6. Delete Account Payment
DROP PROCEDURE IF EXISTS public.delete_account_payment;
CREATE OR REPLACE PROCEDURE public.delete_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    v_move_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    BEGIN
        SELECT move_id INTO v_move_id FROM account_payment WHERE id = v_id;

        -- Unreconcile any reconciled journal items
        CALL public.unreconcile_payment(v_id);

        DELETE FROM attachments WHERE payment_id = v_id;
        DELETE FROM vat_ledger WHERE payment_id = v_id;
        DELETE FROM account_payment WHERE id = v_id;

        IF v_move_id IS NOT NULL THEN
            DELETE FROM account_move_line WHERE move_id = v_move_id;
            DELETE FROM account_move WHERE id = v_move_id;
        END IF;

        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete payment because it is referenced in another table.');
    END;
END;
$BODY$;


-- 7. Get Vendor Account Payment List (Admin side: filters industry_id IS NULL when not specified)
DROP PROCEDURE IF EXISTS public.get_vendor_account_payment_list;
CREATE OR REPLACE PROCEDURE public.get_vendor_account_payment_list(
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
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_date DATE := (local_result->>'date')::DATE;
    v_from_date DATE := COALESCE((local_result->>'from_date')::DATE, v_date);
    v_to_date DATE := COALESCE((local_result->>'to_date')::DATE, v_date);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    v_user_type_str VARCHAR := NULLIF(TRIM((local_result->>'user_type')::VARCHAR), '');
    v_user_type_id INT := (local_result->>'user_type_id')::INT;
    v_status_ids INT[];
    v_status_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', local_result->>'state', '')));
BEGIN
    IF v_user_type_str IS NOT NULL AND v_user_type_id IS NULL THEN
        SELECT id INTO v_user_type_id FROM user_type WHERE LOWER(TRIM(name)) = LOWER(v_user_type_str) LIMIT 1;
    END IF;

    IF local_result::JSONB ? 'status_ids' AND jsonb_typeof((local_result::JSONB->'status_ids')) = 'array' AND jsonb_array_length((local_result::JSONB->'status_ids')) > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_status_ids FROM jsonb_array_elements_text((local_result::JSONB->'status_ids')) x;
    ELSIF local_result::JSONB ? 'state_ids' AND jsonb_typeof((local_result::JSONB->'state_ids')) = 'array' AND jsonb_array_length((local_result::JSONB->'state_ids')) > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_status_ids FROM jsonb_array_elements_text((local_result::JSONB->'state_ids')) x;
    ELSIF (local_result->>'status_id') IS NOT NULL THEN
        v_status_ids := ARRAY[(local_result->>'status_id')::INT];
    ELSIF (local_result->>'state_id') IS NOT NULL THEN
        v_status_ids := ARRAY[(local_result->>'state_id')::INT];
    ELSIF v_status_str <> '' THEN
        SELECT ARRAY_AGG(id) INTO v_status_ids
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = v_status_str OR LOWER(TRIM(name)) = v_status_str;
    END IF;

    SELECT COUNT(p.id)
    INTO v_total_records
    FROM account_payment p
    JOIN mobile_users mu ON mu.id = p.mobile_user_id
    LEFT JOIN user_type ut ON ut.id = mu.type_id
    LEFT JOIN account_payment_state_master sm ON (
        p.state_id = sm.id OR
        (p.state_id IS NULL AND (LOWER(TRIM(sm.code)) = LOWER(TRIM(p.state)) OR LOWER(TRIM(sm.name)) = LOWER(TRIM(p.state))))
    )
    WHERE mu.is_fuel_vendor IS TRUE
      AND (v_user_type_id IS NULL OR mu.type_id = v_user_type_id)
      AND (v_id IS NULL OR p.id = v_id)
      AND (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
      AND (v_status_ids IS NULL OR sm.id = ANY(v_status_ids))
      AND (CASE
        WHEN LOWER(TRIM(COALESCE(local_result->>'accounting_origin', ''))) = 'admin'
            THEN (p.industry_id IS NULL AND mu.industry_id IS NULL)
        WHEN LOWER(TRIM(COALESCE(local_result->>'accounting_origin', ''))) = 'client'
            THEN (v_industry_id IS NOT NULL AND (p.industry_id = v_industry_id OR mu.industry_id = v_industry_id))
        ELSE CASE WHEN v_industry_id IS NOT NULL THEN (p.industry_id = v_industry_id OR mu.industry_id = v_industry_id) ELSE (p.industry_id IS NULL AND mu.industry_id IS NULL) END
    END)
      AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
      AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
      AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
      AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
      AND (v_from_date IS NULL OR p.payment_date >= v_from_date)
      AND (v_to_date IS NULL OR p.payment_date <= v_to_date)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'payment_no' THEN p.name ILIKE '%' || v_search || '%'
               WHEN 'vendor' THEN mu.name ILIKE '%' || v_search || '%'
               ELSE (p.name ILIKE '%' || v_search || '%' OR mu.name ILIKE '%' || v_search || '%')
           END
      );

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            p.id,
            p.name,
            p.payment_date,
            p.amount,
            COALESCE(p.is_out, FALSE) AS is_out,
            p.payment_type_id,
            pt.name AS payment_type_name,
            p.mobile_user_id,
            mu.name AS mobile_user_name,
            COALESCE(p.industry_id, mu.industry_id) AS industry_id,
            fs.name AS industry_name,
            p.browser_id,
            p.browser_day_id,
            p.daily_operation_id,
            p.shift_id,
            p.state,
            p.payment_account_id,
            aa_paym.name AS payment_account_name,
            aa_paym.code AS payment_account_code,
            sm.id AS state_id,
            COALESCE(sm.name, INITCAP(p.state)) AS state_name,
            COALESCE(sm.code, LOWER(p.state)) AS state_code,
            COALESCE(alloc_info.allocated_amount, 0.00) AS allocated_amount,
            GREATEST(p.amount - COALESCE(alloc_info.allocated_amount, 0.00), 0.00) AS remaining_amount,
            COALESCE(inv_agg.invoices, '[]'::jsonb) AS invoices
        FROM account_payment p
        JOIN mobile_users mu ON mu.id = p.mobile_user_id
        LEFT JOIN user_type ut ON ut.id = mu.type_id
        LEFT JOIN industry fs ON fs.id = COALESCE(p.industry_id, mu.industry_id)
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN account_account aa_paym ON aa_paym.id = p.payment_account_id
        LEFT JOIN account_payment_state_master sm ON (
            p.state_id = sm.id OR
            (p.state_id IS NULL AND (LOWER(TRIM(sm.code)) = LOWER(TRIM(p.state)) OR LOWER(TRIM(sm.name)) = LOWER(TRIM(p.state))))
        )
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                SUM(pr.amount) AS allocated_amount
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            GROUP BY p_inner.id
        ) alloc_info ON alloc_info.payment_id = p.id
        LEFT JOIN (
            SELECT
                p_inner.id AS payment_id,
                jsonb_agg(jsonb_build_object(
                    'id', pr.id,
                    'move_id', inv_move.id,
                    'move_name', inv_move.name,
                    'move_date', inv_move.move_date,
                    'amount_allocated', pr.amount,
                    'partial_reconcile_id', pr.id
                )) AS invoices
            FROM account_payment p_inner
            JOIN account_move_line counterpart ON counterpart.move_id = p_inner.move_id
                AND counterpart.exclude_from_invoice_tab IS TRUE
                AND (counterpart.debit > 0 OR counterpart.credit > 0)
            JOIN account_partial_reconcile pr ON (
                (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id) OR
                (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
            )
            JOIN account_move_line inv_line ON (
                (counterpart.credit > 0 AND inv_line.id = pr.debit_move_line_id) OR
                (counterpart.debit > 0 AND inv_line.id = pr.credit_move_line_id)
            )
            JOIN account_move inv_move ON inv_move.id = inv_line.move_id
            GROUP BY p_inner.id
        ) inv_agg ON inv_agg.payment_id = p.id
        WHERE mu.is_fuel_vendor IS TRUE
          AND (v_user_type_id IS NULL OR mu.type_id = v_user_type_id)
          AND (v_id IS NULL OR p.id = v_id)
          AND (v_mobile_user_id IS NULL OR p.mobile_user_id = v_mobile_user_id)
          AND (v_status_ids IS NULL OR sm.id = ANY(v_status_ids))
          AND (CASE
        WHEN LOWER(TRIM(COALESCE(local_result->>'accounting_origin', ''))) = 'admin'
            THEN (p.industry_id IS NULL AND mu.industry_id IS NULL)
        WHEN LOWER(TRIM(COALESCE(local_result->>'accounting_origin', ''))) = 'client'
            THEN (v_industry_id IS NOT NULL AND (p.industry_id = v_industry_id OR mu.industry_id = v_industry_id))
        ELSE CASE WHEN v_industry_id IS NOT NULL THEN (p.industry_id = v_industry_id OR mu.industry_id = v_industry_id) ELSE (p.industry_id IS NULL AND mu.industry_id IS NULL) END
    END)
          AND (v_browser_id IS NULL OR p.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR p.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR p.daily_operation_id = v_daily_operation_id)
          AND (v_shift_id IS NULL OR p.shift_id = v_shift_id)
          AND (v_from_date IS NULL OR p.payment_date >= v_from_date)
          AND (v_to_date IS NULL OR p.payment_date <= v_to_date)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'payment_no' THEN p.name ILIKE '%' || v_search || '%'
                   WHEN 'vendor' THEN mu.name ILIKE '%' || v_search || '%'
                   ELSE (p.name ILIKE '%' || v_search || '%' OR mu.name ILIKE '%' || v_search || '%')
               END
          )
        ORDER BY p.id DESC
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


-- 8. Register Account Move Payment Procedure
DROP PROCEDURE IF EXISTS public.register_account_move_payment;
CREATE OR REPLACE PROCEDURE public.register_account_move_payment(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_move_id INT := (local_result->>'move_id')::INT;
    v_amount NUMERIC(14, 2) := ROUND(COALESCE((local_result->>'amount')::NUMERIC, 0.0), 2);
    v_payment_date DATE := COALESCE((local_result->>'payment_date')::DATE, CURRENT_DATE);
    v_payment_type_id INT := (local_result->>'payment_type_id')::INT;
    v_payment_account_id INT := (local_result->>'payment_account_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_state VARCHAR := 'posted';
    v_state_id INT;

    v_move_rec RECORD;
    v_move_total NUMERIC(14, 2) := 0.00;
    v_paid_amount NUMERIC(14, 2) := 0.00;
    v_due_amount NUMERIC(14, 2) := 0.00;
    v_is_out BOOLEAN := FALSE;

    v_year VARCHAR(4);
    v_next_number INT;
    new_payment_id INT;
    v_post_res JSONB;
    v_recon_res JSONB;
    v_recon_amt NUMERIC(14, 2);
    v_accounting_origin TEXT := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_active_subscription_count INT := 0;
    v_account_subscription_id INT;
    v_subscription_customer_id INT;
BEGIN
    IF v_accounting_origin NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid accounting_origin (admin or client) is required.');
        RETURN;
    END IF;

    -- Validate move_id
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'move_id is required.');
        RETURN;
    END IF;

    -- Validate amount
    IF v_amount <= 0.00 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment amount must be greater than zero.');
        RETURN;
    END IF;

    -- Resolve state_id dynamically
    SELECT id INTO v_state_id FROM account_payment_state_master WHERE LOWER(TRIM(code)) = 'posted' OR LOWER(TRIM(name)) = 'posted' LIMIT 1;

    -- Fetch account move details & lock row
    SELECT m.*, amt.name AS type_name
    INTO v_move_rec
    FROM account_move m
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.id = v_move_id
    FOR UPDATE OF m;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move (invoice/bill) record not found.');
        RETURN;
    END IF;

    -- Check if move is vendor bill
    IF LOWER(TRIM(COALESCE(v_move_rec.type_name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill') THEN
        v_is_out := TRUE;
    END IF;

    -- Calculate total invoice amount from commercial lines
    SELECT ROUND(COALESCE(SUM(subtotal), 0.0)::numeric, 2)
    INTO v_move_total
    FROM account_move_line
    WHERE move_id = v_move_id
      AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE;

    -- Calculate total existing paid amount from account_partial_reconcile
    SELECT ROUND(COALESCE(SUM(pr.amount), 0.0)::numeric, 2)
    INTO v_paid_amount
    FROM account_move_line aml
    JOIN account_partial_reconcile pr ON (
        (aml.debit > 0 AND pr.debit_move_line_id = aml.id) OR
        (aml.credit > 0 AND pr.credit_move_line_id = aml.id)
    )
    WHERE aml.move_id = v_move_id
      AND aml.exclude_from_invoice_tab IS TRUE;

    v_due_amount := GREATEST(v_move_total - v_paid_amount, 0.00);

    -- Validation: Payment amount must not be higher than due amount
    IF ROUND(v_amount::numeric, 2) > ROUND(v_due_amount::numeric, 2) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Payment amount (' || v_amount::TEXT || ') cannot be higher than due amount (' || v_due_amount::TEXT || ').'
        );
        RETURN;
    END IF;

    -- Fallback mobile_user_id & industry_id
    IF v_mobile_user_id IS NULL OR v_mobile_user_id <= 0 THEN
        v_mobile_user_id := v_move_rec.mobile_user_id;
    END IF;
    IF v_accounting_origin = 'admin' THEN
        v_industry_id := v_move_rec.industry_id;
    ELSE
        IF v_industry_id IS NULL THEN
            v_industry_id := v_move_rec.industry_id;
        END IF;
        IF v_industry_id IS NULL AND v_mobile_user_id IS NOT NULL THEN
            SELECT industry_id INTO v_industry_id FROM mobile_users WHERE id = v_mobile_user_id;
        END IF;
    END IF;

    -- Resolve the selected payment item's account before applying an origin-specific default.
    IF v_payment_account_id IS NULL OR v_payment_account_id <= 0 THEN
        IF v_payment_type_id IS NOT NULL AND v_payment_type_id > 0 THEN
            SELECT account_id INTO v_payment_account_id FROM payment_type WHERE id = v_payment_type_id;
        END IF;
    END IF;

    IF (v_payment_account_id IS NULL OR v_payment_account_id <= 0) AND v_accounting_origin = 'client' AND v_industry_id IS NOT NULL THEN
        IF v_move_rec.subscription_id IS NOT NULL THEN
            SELECT sub.id, sub.mobile_user_id
            INTO v_account_subscription_id, v_subscription_customer_id
            FROM subscriptions sub
            WHERE sub.id = v_move_rec.subscription_id
              AND sub.industry_id = v_industry_id;

            IF v_account_subscription_id IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'The move subscription does not belong to its Industry; Client payment account default cannot be resolved.');
                RETURN;
            END IF;
        ELSE
            SELECT COUNT(*)::INT
            INTO v_active_subscription_count
            FROM subscriptions sub
            JOIN subscriptions_status_master status ON status.id = sub.status_id
            WHERE sub.industry_id = v_industry_id
              AND LOWER(TRIM(status.name)) IN ('active', 'live')
              AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;

            IF v_active_subscription_count > 1 THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Multiple active subscriptions found for this Industry; payment account default is ambiguous.');
                RETURN;
            ELSIF v_active_subscription_count = 1 THEN
                SELECT sub.id
                INTO v_account_subscription_id
                FROM subscriptions sub
                JOIN subscriptions_status_master status ON status.id = sub.status_id
                WHERE sub.industry_id = v_industry_id
                  AND LOWER(TRIM(status.name)) IN ('active', 'live')
                  AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;
            ELSE
                SELECT sub.id
                INTO v_account_subscription_id
                FROM subscriptions sub
                WHERE sub.industry_id = v_industry_id
                ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST,
                         sub.start_date DESC NULLS LAST,
                         sub.create_date DESC NULLS LAST,
                         sub.id DESC
                LIMIT 1;
            END IF;

            IF v_account_subscription_id IS NOT NULL THEN
                SELECT sub.mobile_user_id
                INTO v_subscription_customer_id
                FROM subscriptions sub
                WHERE sub.id = v_account_subscription_id;
            END IF;
        END IF;

        IF v_subscription_customer_id IS NOT NULL THEN
            SELECT default_payment_account_id
            INTO v_payment_account_id
            FROM mobile_users
            WHERE id = v_subscription_customer_id;
        END IF;
    ELSIF (v_payment_account_id IS NULL OR v_payment_account_id <= 0) AND v_accounting_origin = 'admin' THEN
        SELECT default_payment_account_id
        INTO v_payment_account_id
        FROM settings
        ORDER BY id ASC
        LIMIT 1;
    END IF;

    IF v_payment_account_id IS NOT NULL AND v_payment_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_payment_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment_account_id.');
            RETURN;
        END IF;
    END IF;

    -- Generate payment name sequence
    IF v_name IS NULL THEN
        v_year := TO_CHAR(v_payment_date, 'YYYY');
        v_name := public.get_next_account_payment_sequence(v_industry_id, v_year);
    END IF;

    -- Insert payment record
    INSERT INTO account_payment (
        name,
        payment_date,
        amount,
        payment_type_id,
        payment_account_id,
        mobile_user_id,
        industry_id,
        browser_id,
        browser_day_id,
        daily_operation_id,
        shift_id,
        state,
        state_id,
        is_out
    ) VALUES (
        v_name,
        v_payment_date,
        v_amount,
        v_payment_type_id,
        v_payment_account_id,
        v_mobile_user_id,
        v_industry_id,
        v_browser_id,
        v_browser_day_id,
        v_daily_operation_id,
        v_shift_id,
        v_state,
        v_state_id,
        v_is_out
    ) RETURNING id INTO new_payment_id;

    -- Post payment balanced accounting move
    v_post_res := jsonb_build_object('accounting_origin', v_accounting_origin);
    CALL public.post_payment_journal_entry(new_payment_id, v_post_res);
    IF COALESCE((v_post_res->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_post_res->>'message', 'Payment journal entry generation failed.');
    END IF;

    -- Reconcile payment against invoice/bill up to available due amount
    v_recon_amt := LEAST(v_amount, v_due_amount);
    IF v_recon_amt > 0.00 THEN
        CALL public.reconcile_invoice_payment(v_move_id, new_payment_id, v_recon_amt, v_recon_res);
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Payment registered successfully.',
        'data', jsonb_build_object(
            'id', new_payment_id,
            'name', v_name,
            'move_id', v_move_id,
            'amount', v_amount,
            'state', v_state,
            'payment_account_id', v_payment_account_id,
            'reconciled_amount', v_recon_amt,
            'remaining_due_amount', GREATEST(v_due_amount - v_amount, 0.00)
        )
    );
END;
$BODY$;


-- 9. Confirm Account Payment
DROP PROCEDURE IF EXISTS public.confirm_account_payment;
CREATE OR REPLACE PROCEDURE public.confirm_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_draft_state_id INT;
    v_posted_state_id INT;
    v_payment_rec RECORD;
    v_post_res JSONB;
    v_accounting_origin TEXT := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
BEGIN
    IF v_accounting_origin NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid accounting_origin (admin or client) is required.');
        RETURN;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id FROM account_payment_state_master WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_posted_state_id FROM account_payment_state_master WHERE LOWER(TRIM(code)) = 'posted' OR LOWER(TRIM(name)) = 'posted' LIMIT 1;

    SELECT id, industry_id, state, state_id, move_id
    INTO v_payment_rec
    FROM account_payment
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_payment_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    IF v_payment_rec.state_id = v_posted_state_id OR LOWER(TRIM(COALESCE(v_payment_rec.state, ''))) = 'posted' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment is already confirmed.');
        RETURN;
    END IF;

    IF v_payment_rec.state_id IS NOT NULL AND v_payment_rec.state_id != v_draft_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only draft payments can be confirmed.');
        RETURN;
    END IF;

    IF v_payment_rec.state_id IS NULL AND LOWER(TRIM(COALESCE(v_payment_rec.state, ''))) != 'draft' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only draft payments can be confirmed.');
        RETURN;
    END IF;

    UPDATE account_payment
    SET state = 'posted',
        state_id = v_posted_state_id
    WHERE id = v_id;

    -- Post the payment accounting entry
    v_post_res := jsonb_build_object('accounting_origin', v_accounting_origin);
    CALL public.post_payment_journal_entry(v_id, v_post_res);
    IF COALESCE((v_post_res->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_post_res->>'message', 'Payment journal entry generation failed.');
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account payment confirmed successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'state', 'posted'
        )
    );
END;
$BODY$;


-- 10. Cancel Account Payment
DROP PROCEDURE IF EXISTS public.cancel_account_payment;
CREATE OR REPLACE PROCEDURE public.cancel_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_cancelled_state_id INT;
    v_move_cancel_state_id INT;
    v_payment_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_cancelled_state_id FROM account_payment_state_master WHERE LOWER(TRIM(COALESCE(code, ''))) IN ('cancel', 'cancelled', 'canceled') OR LOWER(TRIM(COALESCE(name, ''))) IN ('cancel', 'cancelled', 'canceled') LIMIT 1;
    SELECT id INTO v_move_cancel_state_id FROM account_move_state WHERE LOWER(TRIM(COALESCE(code, ''))) IN ('cancel', 'cancelled', 'canceled') OR LOWER(TRIM(COALESCE(name, ''))) IN ('cancel', 'cancelled', 'canceled') LIMIT 1;

    SELECT id, industry_id, state, state_id, move_id
    INTO v_payment_rec
    FROM account_payment
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_payment_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    IF v_payment_rec.state_id = v_cancelled_state_id OR LOWER(TRIM(COALESCE(v_payment_rec.state, ''))) = 'cancelled' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment is already cancelled.');
        RETURN;
    END IF;

    -- Unreconcile any reconciled journal items
    CALL public.unreconcile_payment(v_id);

    UPDATE account_payment
    SET state = 'cancelled',
        state_id = v_cancelled_state_id
    WHERE id = v_id;

    IF v_payment_rec.move_id IS NOT NULL THEN
        UPDATE account_move
        SET state_id = COALESCE(v_move_cancel_state_id, state_id)
        WHERE id = v_payment_rec.move_id;
    END IF;

    -- Remove from vat_ledger if this payment was linked to a VAT statement
    DELETE FROM vat_ledger WHERE payment_id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account payment cancelled successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'state', 'cancelled'
        )
    );
END;
$BODY$;


-- 11. Reset Account Payment to Draft
DROP PROCEDURE IF EXISTS public.reset_to_draft_account_payment;
CREATE OR REPLACE PROCEDURE public.reset_to_draft_account_payment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_draft_state_id INT;
    v_move_draft_state_id INT;
    v_payment_rec RECORD;
    v_accounting_origin TEXT := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
BEGIN
    IF v_accounting_origin NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid accounting_origin (admin or client) is required.');
        RETURN;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id FROM account_payment_state_master WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_move_draft_state_id FROM account_move_state WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft' LIMIT 1;

    SELECT id, industry_id, state, state_id, move_id
    INTO v_payment_rec
    FROM account_payment
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_payment_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment record not found.');
        RETURN;
    END IF;

    IF v_payment_rec.state_id = v_draft_state_id OR LOWER(TRIM(COALESCE(v_payment_rec.state, ''))) = 'draft' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment is already in draft state.');
        RETURN;
    END IF;

    -- Unreconcile any reconciled journal items
    CALL public.unreconcile_payment(v_id);

    UPDATE account_payment
    SET state = 'draft',
        state_id = v_draft_state_id
    WHERE id = v_id;

    IF v_payment_rec.move_id IS NOT NULL THEN
        UPDATE account_move
        SET state_id = COALESCE(v_move_draft_state_id, state_id)
        WHERE id = v_payment_rec.move_id;
    END IF;

    -- Remove from vat_ledger if this payment was linked to a VAT statement
    DELETE FROM vat_ledger WHERE payment_id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account payment reset to draft successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'state', 'draft'
        )
    );
END;
$BODY$;


-- 13. Get Account Payment Status Dropdown
DROP PROCEDURE IF EXISTS public.get_account_payment_status_dropdown;
CREATE OR REPLACE PROCEDURE public.get_account_payment_status_dropdown(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name
        ) ORDER BY t.id ASC
    ), '[]'::jsonb)
    INTO records
    FROM account_payment_state_master t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- Add Image to Account Payment
DROP PROCEDURE IF EXISTS public.add_account_payment_image;
CREATE OR REPLACE PROCEDURE public.add_account_payment_image(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_payment_id INT := NULLIF(local_result->>'payment_id', '')::INT;
    v_attachment_id INT := NULLIF(local_result->>'attachment_id', '')::INT;
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_image_url VARCHAR := NULLIF(TRIM(local_result->>'image_url'), '')::VARCHAR;
    v_payment_fs_id INT;
    v_att RECORD;
BEGIN
    IF v_payment_id IS NULL OR v_attachment_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'payment_id and attachment_id are required.');
        RETURN;
    END IF;

    SELECT industry_id INTO v_payment_fs_id
    FROM account_payment
    WHERE id = v_payment_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment not found.');
        RETURN;
    END IF;

    IF NOT v_is_super_user AND v_industry_id IS NOT NULL AND v_payment_fs_id IS DISTINCT FROM v_industry_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied to this payment.');
        RETURN;
    END IF;

    UPDATE attachments
    SET payment_id = v_payment_id
    WHERE id = v_attachment_id
    RETURNING id, file_path, filename INTO v_att;

    IF v_att.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Attachment not found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'attachment_id', v_att.id,
        'filename', v_att.filename,
        'url', CASE
            WHEN v_image_url IS NULL OR v_image_url = '' THEN v_att.file_path
            WHEN v_image_url LIKE '%/' THEN v_image_url || v_att.file_path
            ELSE v_image_url || '/' || v_att.file_path
        END
    );
END;
$BODY$;


-- Delete Image from Account Payment
DROP PROCEDURE IF EXISTS public.delete_account_payment_image;
CREATE OR REPLACE PROCEDURE public.delete_account_payment_image(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_payment_id INT := NULLIF(local_result->>'payment_id', '')::INT;
    v_attachment_id INT := NULLIF(local_result->>'attachment_id', '')::INT;
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_payment_fs_id INT;
    v_file_path VARCHAR;
BEGIN
    IF v_payment_id IS NULL OR v_attachment_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'payment_id and attachment_id are required.');
        RETURN;
    END IF;

    SELECT industry_id INTO v_payment_fs_id
    FROM account_payment
    WHERE id = v_payment_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment not found.');
        RETURN;
    END IF;

    IF NOT v_is_super_user AND v_industry_id IS NOT NULL AND v_payment_fs_id IS DISTINCT FROM v_industry_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied to this payment.');
        RETURN;
    END IF;

    DELETE FROM attachments
    WHERE id = v_attachment_id AND payment_id = v_payment_id
    RETURNING file_path INTO v_file_path;

    IF v_file_path IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Attachment not found for this payment.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Image deleted from payment successfully.',
        'file_path', v_file_path
    );
END;
$BODY$;
