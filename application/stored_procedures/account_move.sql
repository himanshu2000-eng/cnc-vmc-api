-- Ensure Credit Note & Fuel Browser Public Sales types exist
INSERT INTO account_move_type (name)
SELECT 'Credit Note' WHERE NOT EXISTS (
    SELECT 1 FROM account_move_type WHERE LOWER(TRIM(name)) = 'credit note'
);
INSERT INTO account_move_fuel_invoice_type_master (code, name)
SELECT 'browser_public_sales', 'Fuel Browser (Public Sales)'
WHERE NOT EXISTS (
    SELECT 1 FROM account_move_fuel_invoice_type_master
    WHERE LOWER(TRIM(code)) = 'browser_public_sales'
       OR LOWER(TRIM(name)) = 'fuel browser (public sales)'
);

-- 0. Shared Per-Station Sequence Generator for account_move
DROP FUNCTION IF EXISTS public.get_next_account_move_sequence(INT, INT, TEXT, TEXT, INT);
CREATE OR REPLACE FUNCTION public.get_next_account_move_sequence(
    p_industry_id INT,
    p_type_id INT,
    p_prefix TEXT,
    p_year TEXT,
    p_pad_width INT DEFAULT 0
)
RETURNS TEXT
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_next_number INT;
    v_max_move_num INT;
    v_max_split_num INT;
BEGIN
    PERFORM pg_advisory_xact_lock(
        hashtext(
            'account_move_number_'
            || COALESCE(p_industry_id, 0)::TEXT || '_'
            || COALESCE(p_type_id, 0)::TEXT || '_'
            || COALESCE(p_prefix, '') || '_'
            || COALESCE(p_year, '')
        )
    );

    SELECT COALESCE(
        MAX(SUBSTRING(name FROM '/([0-9]+)(?:-[0-9]+)?$')::INT),
        0
    )
    INTO v_max_move_num
    FROM account_move
    WHERE industry_id IS NOT DISTINCT FROM p_industry_id
      AND (
          (p_type_id IS NOT NULL AND type_id = p_type_id)
          OR (p_type_id IS NULL)
      )
      AND name LIKE p_prefix || '/' || p_year || '/%';

    SELECT COALESCE(MAX(s.base_sequence), 0)
    INTO v_max_split_num
    FROM account_move_split s
    INNER JOIN account_move m ON m.id = s.original_move_id
    WHERE m.industry_id IS NOT DISTINCT FROM p_industry_id
      AND (
          (p_type_id IS NOT NULL AND m.type_id = p_type_id)
          OR (p_type_id IS NULL)
      )
      AND m.name LIKE p_prefix || '/' || p_year || '/%';

    v_next_number := GREATEST(v_max_move_num, v_max_split_num) + 1;

    IF COALESCE(p_pad_width, 0) > 0 THEN
        RETURN p_prefix || '/' || p_year || '/' || LPAD(v_next_number::TEXT, p_pad_width, '0');
    END IF;

    RETURN p_prefix || '/' || p_year || '/' || v_next_number::TEXT;
END;
$BODY$;


-- 0a. Generate Draft Invoice & Bill Journal Items Helper (Odoo-Style Double-Entry Reuse)
DROP PROCEDURE IF EXISTS public.generate_draft_invoice_journal_items(INT, JSONB);
DROP PROCEDURE IF EXISTS public.generate_draft_invoice_journal_items(INT);
CREATE OR REPLACE PROCEDURE public.generate_draft_invoice_journal_items(
    p_move_id INT,
    INOUT result JSONB
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move RECORD;
    v_industry_id INT;
    v_mobile_user_id INT;
    v_receivable_account_id INT;
    v_payable_account_id INT;
    v_default_sales_account_id INT;
    v_default_expense_account_id INT;
    v_default_tax_received_id INT;
    v_default_tax_paid_id INT;
    v_settings_sales_account_id INT;
    v_settings_purchase_account_id INT;
    v_settings_receivable_account_id INT;
    v_settings_payable_account_id INT;
    v_settings_tax_received_id INT;
    v_settings_tax_paid_id INT;
    v_settings_inventory_account_id INT;
    v_settings_cogs_account_id INT;
    v_subscription_customer_id INT;
    v_account_subscription_id INT;
    v_active_subscription_count INT := 0;
    v_customer_default_purchase_account_id INT;
    v_customer_default_payable_account_id INT;
    v_customer_default_tax_paid_account_id INT;
    v_customer_default_sales_account_id INT;
    v_customer_default_receivable_account_id INT;
    v_customer_default_tax_received_account_id INT;
    v_customer_inventory_account_id INT;
    v_customer_cogs_account_id INT;
    v_total_receivable_payable NUMERIC(14, 2) := 0.00;
    v_total_untaxed NUMERIC(14, 2) := 0.00;
    v_total_tax NUMERIC(14, 2) := 0.00;
    v_total_debit NUMERIC(14, 2) := 0.00;
    v_total_credit NUMERIC(14, 2) := 0.00;
    v_comm_count INT := 0;
    v_line_rec RECORD;
    v_target_account_id INT;
    v_tax_rec RECORD;
    v_acc_rec RECORD;
    v_is_bill BOOLEAN := FALSE;
    v_is_refund BOOLEAN := FALSE;
    v_accounting_origin TEXT;
BEGIN
    v_accounting_origin := LOWER(TRIM(COALESCE(result->>'accounting_origin', '')));
    IF v_accounting_origin NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Accounting origin must be explicitly set to admin or client before journal generation.');
        RETURN;
    END IF;

    IF p_move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice/Bill ID is required for journal items generation.');
        RETURN;
    END IF;

    -- 1. Fetch move header and associated state/type info
    SELECT m.*, amt.name AS type_name, ams.name AS state_name
    INTO v_move
    FROM account_move m
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    WHERE m.id = p_move_id;

    IF v_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Move not found: ID ' || p_move_id::TEXT);
        RETURN;
    END IF;

    -- Determine if Vendor Bill or Customer Invoice
    IF LOWER(TRIM(COALESCE(v_move.type_name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund') THEN
        v_is_bill := TRUE;
        v_is_refund := LOWER(TRIM(COALESCE(v_move.type_name, ''))) = 'in_refund';
    ELSIF LOWER(TRIM(COALESCE(v_move.type_name, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note') THEN
        v_is_bill := FALSE;
        v_is_refund := LOWER(TRIM(COALESCE(v_move.type_name, ''))) IN ('out_refund', 'credit_note', 'credit note');
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Move type does not require journal item generation. Skipped.');
        RETURN;
    END IF;

    -- 2. Resolve fuel station and mobile_user context
    v_industry_id := v_move.industry_id;
    v_mobile_user_id := v_move.mobile_user_id;

    IF v_industry_id IS NULL AND v_move.subscription_id IS NOT NULL THEN
        SELECT industry_id INTO v_industry_id FROM subscriptions WHERE id = v_move.subscription_id;
    END IF;
    -- fuel_shift / fuel_browser lookups omitted (not applicable in Industry ERP)

    IF v_mobile_user_id IS NULL AND v_move.subscription_id IS NOT NULL THEN
        SELECT mobile_user_id INTO v_mobile_user_id FROM subscriptions WHERE id = v_move.subscription_id;
    END IF;

    -- Global Settings defaults are only available to Admin transactions.
    IF v_accounting_origin = 'admin' THEN
        SELECT default_sales_account_id, default_purchase_account_id, default_account_receivable_id,
               default_account_payable_id, default_account_tax_received_id, default_account_tax_paid_id,
               default_inventory_account_id, default_cogs_account_id
        INTO v_settings_sales_account_id, v_settings_purchase_account_id, v_settings_receivable_account_id,
             v_settings_payable_account_id, v_settings_tax_received_id, v_settings_tax_paid_id,
             v_settings_inventory_account_id, v_settings_cogs_account_id
        FROM settings
        ORDER BY id ASC
        LIMIT 1;
    END IF;

    -- Resolve the Industry's subscription customer for accounting defaults.
    -- Active means Active/Live status with today's date within the subscription term.
    IF v_accounting_origin = 'client' AND v_industry_id IS NOT NULL THEN
        IF v_move.subscription_id IS NOT NULL THEN
            SELECT sub.id, sub.mobile_user_id
            INTO v_account_subscription_id, v_subscription_customer_id
            FROM subscriptions sub
            WHERE sub.id = v_move.subscription_id
              AND sub.industry_id = v_industry_id;

            IF v_account_subscription_id IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'The move subscription does not belong to its Industry; Client accounting defaults cannot be resolved.');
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
            WHERE sub.industry_id = v_industry_id
              AND LOWER(TRIM(status.name)) IN ('active', 'live')
              AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date;
        ELSE
            -- No active subscription: select latest by start/creation date.
            -- ID is a deterministic tie-breaker only.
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
            SELECT default_sales_account_id,
                   default_purchase_account_id,
                   default_account_receivable_id,
                   default_account_payable_id,
                   default_account_tax_received_id,
                   default_account_tax_paid_id,
                   default_inventory_account_id,
                   default_cogs_account_id
            INTO v_customer_default_sales_account_id,
                 v_customer_default_purchase_account_id,
                 v_customer_default_receivable_account_id,
                 v_customer_default_payable_account_id,
                 v_customer_default_tax_received_account_id,
                 v_customer_default_tax_paid_account_id,
                 v_customer_inventory_account_id,
                 v_customer_cogs_account_id
            FROM mobile_users
            WHERE id = v_subscription_customer_id;
        END IF;
    END IF;

    -- 3. Commercial lines check
    SELECT COUNT(*) INTO v_comm_count
    FROM account_move_line
    WHERE move_id = p_move_id
      AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE;

    IF v_comm_count = 0 THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'No commercial lines present on move. Skipped journal generation.');
        RETURN;
    END IF;

    -- 4. Idempotency: Clear ONLY additional accounting-only lines (Receivable/Payable, Tax, etc.)
    DELETE FROM account_move_line
    WHERE move_id = p_move_id
      AND COALESCE(exclude_from_invoice_tab, FALSE) = TRUE;

    -- Calculate total receivable/payable amount based on commercial lines subtotal
    SELECT ROUND(COALESCE(SUM(subtotal), 0.0)::numeric, 2)
    INTO v_total_receivable_payable
    FROM account_move_line
    WHERE move_id = p_move_id
      AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE;

    IF v_total_receivable_payable < 0.0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Total document amount cannot be negative (' || v_total_receivable_payable::TEXT || ').');
        RETURN;
    END IF;

    IF v_is_bill THEN
        -- ====================================================================
        -- VENDOR BILL FLOW
        -- ====================================================================
        -- 5. Accounts Payable Resolution
        IF v_mobile_user_id IS NOT NULL THEN
            SELECT account_payable_id INTO v_payable_account_id FROM mobile_users WHERE id = v_mobile_user_id;
        END IF;
        IF v_payable_account_id IS NULL THEN
            IF v_accounting_origin = 'client' THEN
                v_payable_account_id := v_customer_default_payable_account_id;
            ELSE
                v_payable_account_id := v_settings_payable_account_id;
            END IF;
        END IF;

        IF v_payable_account_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Accounts Payable account is not configured.');
            RETURN;
        END IF;

        -- 6. Commercial Lines as Inventory Valuation / Expense Journal Items in-place (Debit)
        FOR v_line_rec IN
            SELECT aml.id, aml.product_id, p.name AS product_name, p.is_service_product, p.is_fuel, aml.untaxed_amount, aml.tax_amount, aml.subtotal
            FROM account_move_line aml
            LEFT JOIN product_product p ON p.id = aml.product_id
            WHERE aml.move_id = p_move_id
              AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
            ORDER BY aml.id ASC
        LOOP
            v_target_account_id := NULL;
            IF v_line_rec.product_id IS NOT NULL THEN
                IF NOT COALESCE(v_line_rec.is_service_product, FALSE) THEN
                    -- Physical / Inventory Product: Debit Inventory Valuation (Asset) — Category first, fallback to Product
                    SELECT COALESCE(pc.inventory_account_id, p.inventory_account_id)
                    INTO v_target_account_id
                    FROM product_product p
                    LEFT JOIN product_category pc ON pc.id = p.category_id
                    WHERE p.id = v_line_rec.product_id;
                    IF v_target_account_id IS NULL THEN
                        IF v_accounting_origin = 'client' THEN
                            v_target_account_id := v_customer_inventory_account_id;
                        ELSE
                            v_target_account_id := v_settings_inventory_account_id;
                        END IF;
                    END IF;
                    IF v_target_account_id IS NULL THEN
                        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Inventory valuation account is not configured for the physical product, Client owner, or Admin Settings.');
                        RETURN;
                    END IF;
                ELSE
                    -- Service Product: Debit Expense — Category first, fallback to Product
                    SELECT COALESCE(pc.expense_account_id, p.expense_account_id)
                    INTO v_target_account_id
                    FROM product_product p
                    LEFT JOIN product_category pc ON pc.id = p.category_id
                    WHERE p.id = v_line_rec.product_id;
                    IF v_target_account_id IS NULL THEN
                        IF v_accounting_origin = 'client' THEN
                            v_target_account_id := v_customer_default_purchase_account_id;
                        ELSE
                            v_target_account_id := v_settings_purchase_account_id;
                        END IF;
                    END IF;
                END IF;
            ELSE
                IF v_accounting_origin = 'client' THEN
                    v_target_account_id := v_customer_default_purchase_account_id;
                ELSE
                    v_target_account_id := v_settings_purchase_account_id;
                END IF;
            END IF;

            IF v_target_account_id IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', CASE WHEN COALESCE(v_line_rec.is_service_product, FALSE) THEN 'Expense account is not configured for the service product or applicable defaults.' ELSE 'Purchase account is not configured for the vendor, Client owner, or Admin Settings.' END);
                RETURN;
            END IF;

            UPDATE account_move_line
            SET account_id = v_target_account_id,
                debit = CASE WHEN v_is_refund THEN 0.00 ELSE ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) END,
                credit = CASE WHEN v_is_refund THEN ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) ELSE 0.00 END,
                balance = CASE WHEN v_is_refund THEN -ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) ELSE ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) END,
                mobile_user_id = COALESCE(mobile_user_id, v_mobile_user_id),
                line_type = 'product',
                exclude_from_invoice_tab = FALSE
            WHERE id = v_line_rec.id;
        END LOOP;

        -- 7. Additional Input Tax Journal Items (Debit)
        FOR v_tax_rec IN
            WITH line_tax_counts AS (
                SELECT rel.move_line_id, COUNT(*) AS tax_cnt, COALESCE(SUM(at.percentage), 0.0) AS total_pct
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                JOIN account_move_line aml ON aml.id = rel.move_line_id
                WHERE aml.move_id = p_move_id AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE AND COALESCE(aml.tax_amount, 0.0) > 0.0
                GROUP BY rel.move_line_id
            ),
            line_tax_numbered AS (
                SELECT rel.move_line_id, at.id AS tax_id, at.name AS tax_name,
                       CASE WHEN v_accounting_origin = 'client'
                            THEN COALESCE(at.account_id, v_customer_default_tax_paid_account_id)
                            ELSE COALESCE(at.account_id, v_settings_tax_paid_id)
                       END AS resolved_account_id,
                       aml.tax_amount AS total_line_tax, ltc.tax_cnt, ltc.total_pct, at.percentage,
                       ROW_NUMBER() OVER (PARTITION BY rel.move_line_id ORDER BY at.id ASC) AS rn
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                JOIN account_move_line aml ON aml.id = rel.move_line_id
                JOIN line_tax_counts ltc ON ltc.move_line_id = rel.move_line_id
                WHERE aml.move_id = p_move_id AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE AND COALESCE(aml.tax_amount, 0.0) > 0.0
            ),
            line_tax_amounts AS (
                SELECT move_line_id, tax_id, tax_name, resolved_account_id,
                       CASE
                            WHEN tax_cnt = 1 THEN total_line_tax
                            WHEN rn < tax_cnt AND total_pct > 0 THEN ROUND((total_line_tax * (percentage / total_pct))::numeric, 2)::FLOAT
                            WHEN rn = tax_cnt AND total_pct > 0 THEN
                                total_line_tax - COALESCE(SUM(ROUND((total_line_tax * (percentage / total_pct))::numeric, 2)::FLOAT) OVER (
                                    PARTITION BY move_line_id ORDER BY rn ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                                ), 0.0)
                            ELSE ROUND((total_line_tax / tax_cnt)::numeric, 2)::FLOAT
                       END AS tax_amt
                FROM line_tax_numbered
            )
            SELECT tax_id, tax_name, resolved_account_id, ROUND(SUM(tax_amt)::numeric, 2)::FLOAT AS total_tax_amount
            FROM line_tax_amounts
            GROUP BY tax_id, tax_name, resolved_account_id
        LOOP
            IF v_tax_rec.total_tax_amount > 0.0 THEN
                IF v_tax_rec.resolved_account_id IS NULL THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Input tax account is not configured on the tax or applicable accounting defaults.');
                    RETURN;
                END IF;
                INSERT INTO account_move_line (
                    move_id, account_id, mobile_user_id, name, debit, credit, balance,
                    quantity, price, untaxed_amount, tax_amount, subtotal, tax_line_id, line_type, exclude_from_invoice_tab
                ) VALUES (
                    p_move_id, v_tax_rec.resolved_account_id, v_mobile_user_id, COALESCE(v_tax_rec.tax_name, 'Input Tax'),
                    CASE WHEN v_is_refund THEN 0.00 ELSE v_tax_rec.total_tax_amount END,
                    CASE WHEN v_is_refund THEN v_tax_rec.total_tax_amount ELSE 0.00 END,
                    CASE WHEN v_is_refund THEN -v_tax_rec.total_tax_amount ELSE v_tax_rec.total_tax_amount END,
                    0.0, 0.0, 0.0, 0.0, 0.0, v_tax_rec.tax_id, 'tax', TRUE
                );
            END IF;
        END LOOP;

        -- 8. Additional Aggregated Accounts Payable Journal Item (Credit for Bill, Debit for Vendor Refund)
        IF v_total_receivable_payable > 0.0 THEN
            INSERT INTO account_move_line (
                move_id, account_id, mobile_user_id, name, debit, credit, balance,
                quantity, price, untaxed_amount, tax_amount, subtotal, line_type, exclude_from_invoice_tab
            ) VALUES (
                p_move_id, v_payable_account_id, v_mobile_user_id, 'Accounts Payable',
                CASE WHEN v_is_refund THEN v_total_receivable_payable ELSE 0.00 END,
                CASE WHEN v_is_refund THEN 0.00 ELSE v_total_receivable_payable END,
                CASE WHEN v_is_refund THEN v_total_receivable_payable ELSE -v_total_receivable_payable END,
                0.0, 0.0, 0.0, 0.0, 0.0, 'payable', TRUE
            );
        END IF;

    ELSE
        -- ====================================================================
        -- CUSTOMER INVOICE FLOW
        -- ====================================================================
        -- 5. Accounts Receivable Resolution
        IF v_mobile_user_id IS NOT NULL THEN
            SELECT account_receivable_id INTO v_receivable_account_id FROM mobile_users WHERE id = v_mobile_user_id;
        END IF;
        IF v_receivable_account_id IS NULL THEN
            IF v_accounting_origin = 'client' THEN
                v_receivable_account_id := v_customer_default_receivable_account_id;
            ELSE
                v_receivable_account_id := v_settings_receivable_account_id;
            END IF;
        END IF;

        IF v_receivable_account_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Accounts Receivable account is not configured.');
            RETURN;
        END IF;

        -- 6. Commercial Lines as Income Journal Items in-place (Credit)
        FOR v_line_rec IN
            SELECT aml.id, aml.product_id, p.name AS product_name, aml.untaxed_amount, aml.tax_amount, aml.subtotal
            FROM account_move_line aml
            LEFT JOIN product_product p ON p.id = aml.product_id
            WHERE aml.move_id = p_move_id
              AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
            ORDER BY aml.id ASC
        LOOP
            v_target_account_id := NULL;
            IF v_line_rec.product_id IS NOT NULL THEN
                SELECT COALESCE(pc.income_account_id, p.income_account_id)
                INTO v_target_account_id
                FROM product_product p
                LEFT JOIN product_category pc ON pc.id = p.category_id
                WHERE p.id = v_line_rec.product_id;
            END IF;
            IF v_target_account_id IS NULL THEN
                IF v_accounting_origin = 'client' THEN
                    v_target_account_id := v_customer_default_sales_account_id;
                ELSE
                    v_target_account_id := v_settings_sales_account_id;
                END IF;
            END IF;

            IF v_target_account_id IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Sales income account is not configured for product, fuel station, or settings.');
                RETURN;
            END IF;

            UPDATE account_move_line
            SET account_id = v_target_account_id,
                credit = CASE WHEN v_is_refund THEN 0.00 ELSE ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) END,
                debit = CASE WHEN v_is_refund THEN ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) ELSE 0.00 END,
                balance = CASE WHEN v_is_refund THEN ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) ELSE -ROUND(COALESCE(v_line_rec.untaxed_amount, 0.0)::numeric, 2) END,
                mobile_user_id = COALESCE(mobile_user_id, v_mobile_user_id),
                line_type = 'product',
                exclude_from_invoice_tab = FALSE
            WHERE id = v_line_rec.id;
        END LOOP;

        -- 7. Additional Output Tax Journal Items (Credit)
        FOR v_tax_rec IN
            WITH line_tax_counts AS (
                SELECT rel.move_line_id, COUNT(*) AS tax_cnt, COALESCE(SUM(at.percentage), 0.0) AS total_pct
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                JOIN account_move_line aml ON aml.id = rel.move_line_id
                WHERE aml.move_id = p_move_id AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE AND COALESCE(aml.tax_amount, 0.0) > 0.0
                GROUP BY rel.move_line_id
            ),
            line_tax_numbered AS (
                SELECT rel.move_line_id, at.id AS tax_id, at.name AS tax_name,
                       CASE WHEN v_accounting_origin = 'client'
                            THEN COALESCE(at.account_id, v_customer_default_tax_received_account_id)
                            ELSE COALESCE(at.account_id, v_settings_tax_received_id)
                       END AS resolved_account_id,
                       aml.tax_amount AS total_line_tax, ltc.tax_cnt, ltc.total_pct, at.percentage,
                       ROW_NUMBER() OVER (PARTITION BY rel.move_line_id ORDER BY at.id ASC) AS rn
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                JOIN account_move_line aml ON aml.id = rel.move_line_id
                JOIN line_tax_counts ltc ON ltc.move_line_id = rel.move_line_id
                WHERE aml.move_id = p_move_id AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE AND COALESCE(aml.tax_amount, 0.0) > 0.0
            ),
            line_tax_amounts AS (
                SELECT move_line_id, tax_id, tax_name, resolved_account_id,
                       CASE
                            WHEN tax_cnt = 1 THEN total_line_tax
                            WHEN rn < tax_cnt AND total_pct > 0 THEN ROUND((total_line_tax * (percentage / total_pct))::numeric, 2)::FLOAT
                            WHEN rn = tax_cnt AND total_pct > 0 THEN
                                total_line_tax - COALESCE(SUM(ROUND((total_line_tax * (percentage / total_pct))::numeric, 2)::FLOAT) OVER (
                                    PARTITION BY move_line_id ORDER BY rn ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                                ), 0.0)
                            ELSE ROUND((total_line_tax / tax_cnt)::numeric, 2)::FLOAT
                       END AS tax_amt
                FROM line_tax_numbered
            )
            SELECT tax_id, tax_name, resolved_account_id, ROUND(SUM(tax_amt)::numeric, 2)::FLOAT AS total_tax_amount
            FROM line_tax_amounts
            GROUP BY tax_id, tax_name, resolved_account_id
        LOOP
            IF v_tax_rec.total_tax_amount > 0.0 THEN
                IF v_tax_rec.resolved_account_id IS NULL THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Output tax account is not configured on the tax or applicable accounting defaults.');
                    RETURN;
                END IF;
                INSERT INTO account_move_line (
                    move_id, account_id, mobile_user_id, name, debit, credit, balance,
                    quantity, price, untaxed_amount, tax_amount, subtotal, tax_line_id, line_type, exclude_from_invoice_tab
                ) VALUES (
                    p_move_id, v_tax_rec.resolved_account_id, v_mobile_user_id, COALESCE(v_tax_rec.tax_name, 'Output Tax'),
                    CASE WHEN v_is_refund THEN v_tax_rec.total_tax_amount ELSE 0.00 END,
                    CASE WHEN v_is_refund THEN 0.00 ELSE v_tax_rec.total_tax_amount END,
                    CASE WHEN v_is_refund THEN v_tax_rec.total_tax_amount ELSE -v_tax_rec.total_tax_amount END,
                    0.0, 0.0, 0.0, 0.0, 0.0, v_tax_rec.tax_id, 'tax', TRUE
                );
            END IF;
        END LOOP;

        -- 8. Additional Aggregated Accounts Receivable Journal Item (Debit for Invoice, Credit for Credit Note)
        IF v_total_receivable_payable > 0.0 THEN
            INSERT INTO account_move_line (
                move_id, account_id, mobile_user_id, name, debit, credit, balance,
                quantity, price, untaxed_amount, tax_amount, subtotal, line_type, exclude_from_invoice_tab
            ) VALUES (
                p_move_id, v_receivable_account_id, v_mobile_user_id, 'Accounts Receivable',
                CASE WHEN v_is_refund THEN 0.00 ELSE v_total_receivable_payable END,
                CASE WHEN v_is_refund THEN v_total_receivable_payable ELSE 0.00 END,
                CASE WHEN v_is_refund THEN -v_total_receivable_payable ELSE v_total_receivable_payable END,
                0.0, 0.0, 0.0, 0.0, 0.0, 'receivable', TRUE
            );
        END IF;

        -- 8b. Additional Cost of Goods Sold (COGS) and Inventory Valuation Journal Items
        DECLARE
            v_cogs_prod RECORD;
            v_cogs_amount NUMERIC(14, 2);
            v_inventory_account_id INT;
            v_cogs_account_id INT;
            v_is_refund BOOLEAN := LOWER(TRIM(COALESCE(v_move.type_name, ''))) IN ('out_refund', 'credit_note', 'credit note');
        BEGIN
            FOR v_cogs_prod IN
                SELECT
                    aml.product_id,
                    p.name AS product_name,
                    COALESCE(pc.inventory_account_id, p.inventory_account_id) AS prod_inv_account_id,
                    COALESCE(pc.expense_account_id, p.expense_account_id) AS prod_exp_account_id,
                    COALESCE(p.average_cost, 0.0000) AS average_cost,
                    SUM(aml.quantity)::numeric(14, 4) AS total_quantity
                FROM account_move_line aml
                JOIN product_product p ON p.id = aml.product_id
                LEFT JOIN product_category pc ON pc.id = p.category_id
                WHERE aml.move_id = p_move_id
                  AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
                  AND COALESCE(p.is_service_product, FALSE) = FALSE
                  AND aml.quantity > 0
                GROUP BY aml.product_id, p.name, COALESCE(pc.inventory_account_id, p.inventory_account_id), COALESCE(pc.expense_account_id, p.expense_account_id), p.average_cost
                ORDER BY aml.product_id ASC
            LOOP
                -- Explicit validation: product must have a positive established average cost
                IF v_cogs_prod.average_cost <= 0.0000 THEN
                    result := jsonb_build_object(
                        'code', 1,
                        'status', false,
                        'message', 'Product "' || COALESCE(v_cogs_prod.product_name, 'Product #' || v_cogs_prod.product_id::TEXT) ||
                                   '" has missing or invalid average cost (' || v_cogs_prod.average_cost::TEXT ||
                                   '). Cannot generate inventory valuation. Ensure vendor bill is posted first.'
                    );
                    RETURN;
                END IF;

                v_cogs_amount := ROUND((v_cogs_prod.total_quantity * v_cogs_prod.average_cost)::numeric, 2);

                IF v_cogs_amount > 0.00 THEN
                    -- Resolve Inventory Valuation Asset Account
                    v_inventory_account_id := v_cogs_prod.prod_inv_account_id;
                    IF v_inventory_account_id IS NULL THEN
                        IF v_accounting_origin = 'client' THEN
                            v_inventory_account_id := v_customer_inventory_account_id;
                        ELSE
                            v_inventory_account_id := v_settings_inventory_account_id;
                        END IF;
                    END IF;

                    IF v_inventory_account_id IS NULL THEN
                        result := jsonb_build_object(
                            'code', 1,
                            'status', false,
                            'message', 'Inventory valuation asset account is not configured for product, customer, or settings.'
                        );
                        RETURN;
                    END IF;

                    -- Resolve Cost of Goods Sold (COGS) Expense Account
                    v_cogs_account_id := v_cogs_prod.prod_exp_account_id;
                    IF v_cogs_account_id IS NULL THEN
                        IF v_accounting_origin = 'client' THEN
                            v_cogs_account_id := v_customer_cogs_account_id;
                        ELSE
                            v_cogs_account_id := v_settings_cogs_account_id;
                        END IF;
                    END IF;

                    IF v_cogs_account_id IS NULL THEN
                        result := jsonb_build_object(
                            'code', 1,
                            'status', false,
                            'message', 'Cost of Goods Sold (COGS) expense account is not configured for product, customer, or settings.'
                        );
                        RETURN;
                    END IF;

                    -- Insert Balanced Journal Items:
                    IF NOT v_is_refund THEN
                        -- Customer Invoice:
                        -- Debit: Cost of Goods Sold (Expense)
                        INSERT INTO account_move_line (
                            move_id, account_id, mobile_user_id, product_id, name,
                            debit, credit, balance,
                            quantity, price, untaxed_amount, tax_amount, subtotal,
                            line_type, exclude_from_invoice_tab
                        ) VALUES (
                            p_move_id, v_cogs_account_id, v_mobile_user_id, v_cogs_prod.product_id,
                            'Cost of Goods Sold - ' || COALESCE(v_cogs_prod.product_name, 'Product #' || v_cogs_prod.product_id::TEXT),
                            v_cogs_amount, 0.00, v_cogs_amount,
                            v_cogs_prod.total_quantity, v_cogs_prod.average_cost, v_cogs_amount, 0.00, v_cogs_amount,
                            'cogs', TRUE
                        );

                        -- Credit: Inventory Valuation (Asset)
                        INSERT INTO account_move_line (
                            move_id, account_id, mobile_user_id, product_id, name,
                            debit, credit, balance,
                            quantity, price, untaxed_amount, tax_amount, subtotal,
                            line_type, exclude_from_invoice_tab
                        ) VALUES (
                            p_move_id, v_inventory_account_id, v_mobile_user_id, v_cogs_prod.product_id,
                            'Inventory Valuation - ' || COALESCE(v_cogs_prod.product_name, 'Product #' || v_cogs_prod.product_id::TEXT),
                            0.00, v_cogs_amount, -v_cogs_amount,
                            v_cogs_prod.total_quantity, v_cogs_prod.average_cost, v_cogs_amount, 0.00, v_cogs_amount,
                            'inventory', TRUE
                        );
                    ELSE
                        -- Reversal / Credit Note:
                        -- Debit: Inventory Valuation (Asset)
                        INSERT INTO account_move_line (
                            move_id, account_id, mobile_user_id, product_id, name,
                            debit, credit, balance,
                            quantity, price, untaxed_amount, tax_amount, subtotal,
                            line_type, exclude_from_invoice_tab
                        ) VALUES (
                            p_move_id, v_inventory_account_id, v_mobile_user_id, v_cogs_prod.product_id,
                            'Inventory Valuation Reversal - ' || COALESCE(v_cogs_prod.product_name, 'Product #' || v_cogs_prod.product_id::TEXT),
                            v_cogs_amount, 0.00, v_cogs_amount,
                            v_cogs_prod.total_quantity, v_cogs_prod.average_cost, v_cogs_amount, 0.00, v_cogs_amount,
                            'inventory', TRUE
                        );

                        -- Credit: Cost of Goods Sold (Expense)
                        INSERT INTO account_move_line (
                            move_id, account_id, mobile_user_id, product_id, name,
                            debit, credit, balance,
                            quantity, price, untaxed_amount, tax_amount, subtotal,
                            line_type, exclude_from_invoice_tab
                        ) VALUES (
                            p_move_id, v_cogs_account_id, v_mobile_user_id, v_cogs_prod.product_id,
                            'Cost of Goods Sold Reversal - ' || COALESCE(v_cogs_prod.product_name, 'Product #' || v_cogs_prod.product_id::TEXT),
                            0.00, v_cogs_amount, -v_cogs_amount,
                            v_cogs_prod.total_quantity, v_cogs_prod.average_cost, v_cogs_amount, 0.00, v_cogs_amount,
                            'cogs', TRUE
                        );
                    END IF;
                END IF;
            END LOOP;
        END;
    END IF;


    -- 9. Check debit/credit balance
    SELECT ROUND(COALESCE(SUM(debit), 0.0)::numeric, 2), ROUND(COALESCE(SUM(credit), 0.0)::numeric, 2)
    INTO v_total_debit, v_total_credit
    FROM account_move_line
    WHERE move_id = p_move_id;

    IF v_total_debit <> v_total_credit THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Accounting journal entries are unbalanced: total debits (' || v_total_debit::TEXT || ') does not equal total credits (' || v_total_credit::TEXT || ').'
        );
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Draft journal items generated successfully.',
        'data', jsonb_build_object(
            'move_id', p_move_id,
            'total_debit', v_total_debit,
            'total_credit', v_total_credit
        )
    );
END;
$BODY$;


-- Paginated Journal Entries listing. All entry headers are sourced from
-- account_move; line totals are pre-aggregated to avoid duplicate headers.
DROP PROCEDURE IF EXISTS public.get_admin_journal_entry_list;
CREATE OR REPLACE PROCEDURE public.get_admin_journal_entry_list(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_status_arr INT[];
    v_start_date DATE;
    v_end_date DATE;
    v_search TEXT := NULLIF(TRIM(local_result->>'search_word'), '');
    v_column TEXT := NULLIF(TRIM(local_result->>'column'), '');
    v_page INT := GREATEST(COALESCE(NULLIF(local_result->>'page', '')::INT, 1), 1);
    v_limit INT := GREATEST(COALESCE(NULLIF(local_result->>'limit', '')::INT, 80), 1);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 0;
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF local_result->'status_ids' IS NOT NULL AND jsonb_typeof(local_result->'status_ids') = 'array' THEN
        SELECT array_agg(x::INT) INTO v_status_arr
        FROM jsonb_array_elements_text(local_result->'status_ids') x;
    END IF;

    BEGIN
        v_start_date := NULLIF(local_result->>'start_date', '')::DATE;
        v_end_date := NULLIF(local_result->>'end_date', '')::DATE;
    EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'start_date and end_date must be valid dates in YYYY-MM-DD format.');
        RETURN;
    END;

    IF v_start_date IS NOT NULL AND v_end_date IS NOT NULL AND v_start_date > v_end_date THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'start_date cannot be greater than end_date.');
        RETURN;
    END IF;

    v_offset := (v_page - 1) * v_limit;

    SELECT COUNT(*)::INT
    INTO v_total_records
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
    WHERE m.industry_id IS NULL
      AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR m.state_id = ANY(v_status_arr))
      AND (v_start_date IS NULL OR m.move_date >= v_start_date)
      AND (v_end_date IS NULL OR m.move_date <= v_end_date)
      AND (
        v_search IS NULL
        OR TRIM(v_search) = ''
        OR CASE v_column
            WHEN 'number' THEN m.name ILIKE '%' || v_search || '%'
            WHEN 'partner' THEN mu.name ILIKE '%' || v_search || '%'
            ELSE FALSE
        END
    );

    IF v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
    END IF;

    WITH line_totals AS (
        SELECT
            move_id,
            SUM(COALESCE(debit, 0)) AS total_debit,
            SUM(COALESCE(credit, 0)) AS total_credit
        FROM account_move_line
        GROUP BY move_id
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', page_rows.sort_id,
                'entry_date', page_rows.entry_date,
                'entry_number', page_rows.entry_number,
                'partner_name', page_rows.partner_name,
                'reference', page_rows.reference,
                'total_amount', page_rows.total_amount,
                'status', page_rows.status,
                'entry_category', page_rows.entry_category
            ) ORDER BY page_rows.entry_date DESC NULLS LAST, page_rows.sort_id DESC
        ),
        '[]'::JSONB
    )
    INTO v_records
    FROM (
        SELECT
            m.id AS sort_id,
            m.move_date AS entry_date,
            m.name AS entry_number,
            mu.name AS partner_name,
            m.ref AS reference,
            GREATEST(COALESCE(lt.total_debit, 0), COALESCE(lt.total_credit, 0))::NUMERIC(14, 2) AS total_amount,
            ams.name AS status,
            CASE
                WHEN LOWER(TRIM(COALESCE(amt.name, ''))) IN (
                    'invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note',
                    'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund'
                ) THEN 'account_move'
                ELSE 'journal_entry'
            END AS entry_category
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN line_totals lt ON lt.move_id = m.id
        WHERE m.industry_id IS NULL
          AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR m.state_id = ANY(v_status_arr))
          AND (v_start_date IS NULL OR m.move_date >= v_start_date)
          AND (v_end_date IS NULL OR m.move_date <= v_end_date)
          AND (
            v_search IS NULL
            OR TRIM(v_search) = ''
            OR CASE v_column
                WHEN 'number' THEN m.name ILIKE '%' || v_search || '%'
                WHEN 'partner' THEN mu.name ILIKE '%' || v_search || '%'
                ELSE FALSE
            END
        )
        ORDER BY m.move_date DESC NULLS LAST, m.id DESC
        LIMIT v_limit OFFSET v_offset
    ) page_rows;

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

DROP PROCEDURE IF EXISTS public.get_client_journal_entry_list;
CREATE OR REPLACE PROCEDURE public.get_client_journal_entry_list(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_status_arr INT[];
    v_start_date DATE;
    v_end_date DATE;
    v_search TEXT := NULLIF(TRIM(local_result->>'search_word'), '');
    v_column TEXT := NULLIF(TRIM(local_result->>'column'), '');
    v_filler_id INT := NULLIF(local_result->>'filler_id', '')::INT;
    v_page INT := GREATEST(COALESCE(NULLIF(local_result->>'page', '')::INT, 1), 1);
    v_limit INT := GREATEST(COALESCE(NULLIF(local_result->>'limit', '')::INT, 80), 1);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 0;
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid authenticated industry_id is required.');
        RETURN;
    END IF;

    IF local_result->'status_ids' IS NOT NULL AND jsonb_typeof(local_result->'status_ids') = 'array' THEN
        SELECT array_agg(x::INT) INTO v_status_arr
        FROM jsonb_array_elements_text(local_result->'status_ids') x;
    END IF;

    BEGIN
        v_start_date := NULLIF(local_result->>'start_date', '')::DATE;
        v_end_date := NULLIF(local_result->>'end_date', '')::DATE;
    EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'start_date and end_date must be valid dates in YYYY-MM-DD format.');
        RETURN;
    END;

    IF v_start_date IS NOT NULL AND v_end_date IS NOT NULL AND v_start_date > v_end_date THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'start_date cannot be greater than end_date.');
        RETURN;
    END IF;

    v_offset := (v_page - 1) * v_limit;

    SELECT COUNT(*)::INT
    INTO v_total_records
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
    WHERE m.industry_id = v_industry_id
      AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR m.state_id = ANY(v_status_arr))
      AND (v_start_date IS NULL OR m.move_date >= v_start_date)
      AND (v_end_date IS NULL OR m.move_date <= v_end_date)
      AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
      AND (
        v_search IS NULL
        OR TRIM(v_search) = ''
        OR CASE v_column
            WHEN 'number' THEN m.name ILIKE '%' || v_search || '%'
            WHEN 'partner' THEN mu.name ILIKE '%' || v_search || '%'
            ELSE FALSE
        END
      );

    IF v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
    END IF;

    WITH line_totals AS (
        SELECT
            move_id,
            SUM(COALESCE(debit, 0)) AS total_debit,
            SUM(COALESCE(credit, 0)) AS total_credit
        FROM account_move_line
        GROUP BY move_id
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', page_rows.sort_id,
                'entry_date', page_rows.entry_date,
                'entry_number', page_rows.entry_number,
                'partner_name', page_rows.partner_name,
                'reference', page_rows.reference,
                'total_amount', page_rows.total_amount,
                'status', page_rows.status,
                'entry_category', page_rows.entry_category
            ) ORDER BY page_rows.entry_date DESC NULLS LAST, page_rows.sort_id DESC
        ),
        '[]'::JSONB
    )
    INTO v_records
    FROM (
        SELECT
            m.id AS sort_id,
            m.move_date AS entry_date,
            m.name AS entry_number,
            mu.name AS partner_name,
            m.ref AS reference,
            GREATEST(COALESCE(lt.total_debit, 0), COALESCE(lt.total_credit, 0))::NUMERIC(14, 2) AS total_amount,
            ams.name AS status,
            CASE
                WHEN LOWER(TRIM(COALESCE(amt.name, ''))) IN (
                    'invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note',
                    'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund'
                ) THEN 'account_move'
                ELSE 'journal_entry'
            END AS entry_category
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN line_totals lt ON lt.move_id = m.id
        WHERE m.industry_id = v_industry_id
          AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR m.state_id = ANY(v_status_arr))
          AND (v_start_date IS NULL OR m.move_date >= v_start_date)
          AND (v_end_date IS NULL OR m.move_date <= v_end_date)
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
          AND (
            v_search IS NULL
            OR TRIM(v_search) = ''
            OR CASE v_column
                WHEN 'number' THEN m.name ILIKE '%' || v_search || '%'
                WHEN 'partner' THEN mu.name ILIKE '%' || v_search || '%'
                ELSE FALSE
            END
          )
        ORDER BY m.move_date DESC NULLS LAST, m.id DESC
        LIMIT v_limit OFFSET v_offset
    ) page_rows;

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


CREATE OR REPLACE PROCEDURE public.generate_draft_invoice_journal_items(
    p_move_id INT
)
LANGUAGE plpgsql
AS $BODY$
BEGIN
    RAISE EXCEPTION 'Accounting origin must be supplied in the generator JSONB argument; the one-argument form cannot infer it.';
END;
$BODY$;


-- 1. Create Account Move (Invoice / Bill)
DROP PROCEDURE IF EXISTS public.create_account_move;
CREATE OR REPLACE PROCEDURE public.create_account_move(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_accounting_origin VARCHAR := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_type_str VARCHAR := NULLIF(TRIM((local_result->>'type')::VARCHAR), '');
    v_type_id INT := (local_result->>'type_id')::INT;
    v_type_name VARCHAR;
    v_subscription_id INT := (local_result->>'subscription_id')::INT;
    v_payment_term_id INT := (local_result->>'payment_term_id')::INT;
    v_move_date DATE := COALESCE((local_result->>'move_date')::DATE, CURRENT_DATE);
    v_due_date DATE;
    v_draft_state_id INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_payment_history_id INT := (local_result->>'payment_history_id')::INT;
    v_vehicle_id INT := (local_result->>'vehicle_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_invoice_type_str VARCHAR := NULLIF(TRIM((local_result->>'invoice_type')::VARCHAR), '');
    v_fuel_invoice_type_id INT := NULL;
    v_filler_id INT := (local_result->>'filler_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_tax_included BOOLEAN;
    v_is_invoice_split BOOLEAN := COALESCE((local_result->>'is_invoice_split')::BOOLEAN, FALSE);
    v_sub_tax_included BOOLEAN;
    v_lines JSONB := (local_result->'lines')::JSONB;
    v_payments JSONB := (local_result->'payments')::JSONB;
    l_elem JSONB;
    pmt_elem JSONB;
    l_product_id INT;
    l_nozzle_id INT;
    l_quantity FLOAT;
    l_price FLOAT;
    l_tax_pct FLOAT;
    l_untaxed FLOAT;
    l_tax_amt FLOAT;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;
    l_subtotal FLOAT;
    pmt_id INT;
    pmt_amt FLOAT;
    new_id INT;
    new_line_id INT;
    l_account_id INT;
    l_debit FLOAT;
    l_credit FLOAT;
BEGIN
    IF v_accounting_origin = 'admin' THEN
        v_industry_id := NULL;
    END IF;
    IF (local_result->'tax_included') IS NOT NULL AND (local_result->>'tax_included') IS NOT NULL THEN
        v_tax_included := (local_result->>'tax_included')::BOOLEAN;
    ELSIF v_subscription_id IS NOT NULL THEN
        SELECT tax_included INTO v_sub_tax_included FROM subscriptions WHERE id = v_subscription_id;
        v_tax_included := COALESCE(v_sub_tax_included, TRUE);
    ELSE
        v_tax_included := TRUE;
    END IF;
    IF v_invoice_type_str IS NOT NULL THEN
        SELECT id INTO v_fuel_invoice_type_id
        FROM account_move_fuel_invoice_type_master
        WHERE LOWER(TRIM(code)) = LOWER(v_invoice_type_str) LIMIT 1;

        IF v_fuel_invoice_type_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid fuel invoice type: ' || v_invoice_type_str);
            RETURN;
        END IF;
    ELSIF (local_result->>'fuel_invoice_type_id') IS NOT NULL AND (local_result->>'fuel_invoice_type_id')::INT IS NOT NULL THEN
        v_fuel_invoice_type_id := (local_result->>'fuel_invoice_type_id')::INT;
    END IF;
    IF v_type_str IS NOT NULL THEN
        SELECT id, name INTO v_type_id, v_type_name FROM account_move_type WHERE LOWER(TRIM(name)) = LOWER(v_type_str) LIMIT 1;
        IF v_type_id IS NULL AND LOWER(TRIM(v_type_str)) IN ('out_refund', 'credit_note', 'credit note') THEN
            SELECT id, name INTO v_type_id, v_type_name FROM account_move_type WHERE LOWER(TRIM(name)) IN ('credit note', 'out_refund') LIMIT 1;
        END IF;
        IF v_type_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account move type: ' || v_type_str);
            RETURN;
        END IF;
    ELSIF v_type_id IS NOT NULL THEN
        SELECT name INTO v_type_name FROM account_move_type WHERE id = v_type_id LIMIT 1;
        IF v_type_name IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account move type_id: ' || v_type_id::TEXT);
            RETURN;
        END IF;
    ELSE
        SELECT id, name INTO v_type_id, v_type_name FROM account_move_type WHERE LOWER(TRIM(name)) = 'invoice' LIMIT 1;
    END IF;

    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    IF v_draft_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Draft state not found in account_move_state.');
        RETURN;
    END IF;

    IF v_payment_history_id IS NOT NULL THEN
        DECLARE
            v_existing_move_id INT;
            v_existing_split_id INT;
        BEGIN
            SELECT id, split_id INTO v_existing_move_id, v_existing_split_id
            FROM account_move
            WHERE payment_history_id = v_payment_history_id
            ORDER BY id ASC LIMIT 1;

            IF v_existing_move_id IS NOT NULL THEN
                result := jsonb_build_object(
                    'code', 0,
                    'status', true,
                    'message', 'Invoice already exists for this payment history.',
                    'data', jsonb_build_object(
                        'id', v_existing_move_id,
                        'split_id', v_existing_split_id
                    )
                );
                RETURN;
            END IF;
        END;
    END IF;

    -- Block invoice/bill creation ONLY IF statement for this period is currently In Review
    IF v_move_date IS NOT NULL AND v_industry_id IS NOT NULL THEN
        DECLARE
            v_review_stmt RECORD;
        BEGIN
            SELECT ts.id, ts.name, ts.from_date, ts.to_date, sm.code AS status
            INTO v_review_stmt
            FROM tax_statement ts
            JOIN tax_statement_state_master sm ON sm.id = ts.state_id
            WHERE (
                ts.industry_id = v_industry_id
                OR (
                    to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM public.tax_statement_industry_rel rel
                        WHERE rel.tax_statement_id = ts.id AND rel.industry_id = v_industry_id
                    )
                )
            )
              AND v_move_date BETWEEN ts.from_date AND ts.to_date
              AND LOWER(TRIM(sm.code)) = 'in_review'
            LIMIT 1;

            IF v_review_stmt.id IS NOT NULL THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Cannot create invoice/bill because Tax Statement (' || COALESCE(v_review_stmt.name, '#' || v_review_stmt.id::TEXT) ||
                               ') for period (' || v_review_stmt.from_date::TEXT || ' to ' || v_review_stmt.to_date::TEXT ||
                               ') is currently In Review. No new transactions can be created during review.'
                );
                RETURN;
            END IF;
        END;
    END IF;

    IF v_payment_term_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1
            FROM account_payment_term
            WHERE id = v_payment_term_id
              AND is_template IS FALSE
              AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment term for admin invoice.');
            RETURN;
        END IF;

        SELECT v_move_date + days INTO v_due_date
        FROM account_payment_term
        WHERE id = v_payment_term_id;
    END IF;

    DECLARE
        v_abort_result JSONB;
    BEGIN
        INSERT INTO account_move (
            name,
            type_id,
            subscription_id,
            payment_term_id,
            move_date,
            due_date,
            state_id,
            shift_id,
            payment_history_id,
            vehicle_id,
            industry_id,
            browser_id,
            browser_day_id,
            daily_operation_id,
            fuel_invoice_type_id,
            filler_id,
            mobile_user_id,
            tax_included,
            is_invoice_split
        ) VALUES (
            'New',
            v_type_id,
            v_subscription_id,
            v_payment_term_id,
            v_move_date,
            v_due_date,
            v_draft_state_id,
            v_shift_id,
            v_payment_history_id,
            v_vehicle_id,
            v_industry_id,
            v_browser_id,
            v_browser_day_id,
            v_daily_operation_id,
            v_fuel_invoice_type_id,
            v_filler_id,
            v_mobile_user_id,
            v_tax_included,
            v_is_invoice_split
        ) RETURNING id INTO new_id;

        -- Insert lines if provided
        IF v_lines IS NOT NULL AND jsonb_array_length(v_lines) > 0 THEN
            FOR l_elem IN SELECT * FROM jsonb_array_elements(v_lines)
            LOOP
                l_product_id := (l_elem->>'product_id')::INT;
                l_nozzle_id := (l_elem->>'nozzle_id')::INT;
                l_account_id := (l_elem->>'account_id')::INT;
                l_debit := COALESCE((l_elem->>'debit')::FLOAT, 0.0);
                l_credit := COALESCE((l_elem->>'credit')::FLOAT, 0.0);
                l_quantity := COALESCE((l_elem->>'quantity')::FLOAT, 1.0);
                l_price := COALESCE((l_elem->>'price')::FLOAT, 0.0);

                IF l_account_id IS NOT NULL AND l_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = l_account_id) THEN
                    v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id: ' || l_account_id::TEXT);
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;

                l_tax_pct := 0.0;
                l_tax_min_unit := 0.0;

                IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                    SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0)
                    INTO l_tax_pct, l_tax_min_unit
                    FROM account_tax
                    WHERE id IN (
                        SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT
                    );
                ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                    SELECT COALESCE(percentage, 0.0), COALESCE(min_unit_tax, 0.0) INTO l_tax_pct, l_tax_min_unit FROM account_tax WHERE id = (l_elem->>'tax_id')::INT;
                END IF;

                IF v_tax_included THEN
                    l_subtotal := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := l_subtotal - ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
                ELSE
                    l_untaxed := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_subtotal := ROUND((l_untaxed + l_tax_amt)::numeric, 2)::FLOAT;
                END IF;

                INSERT INTO account_move_line (
                    move_id,
                    product_id,
                    nozzle_id,
                    account_id,
                    debit,
                    credit,
                    balance,
                    quantity,
                    price,
                    untaxed_amount,
                    tax_amount,
                    subtotal,
                    line_type,
                    exclude_from_invoice_tab
                ) VALUES (
                    new_id,
                    l_product_id,
                    l_nozzle_id,
                    l_account_id,
                    l_debit,
                    l_credit,
                    ROUND((l_debit - l_credit)::numeric, 2),
                    l_quantity,
                    l_price,
                    l_untaxed,
                    l_tax_amt,
                    l_subtotal,
                    'product',
                    FALSE
                ) RETURNING id INTO new_line_id;

                -- Insert into account_tax_rel
                IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                    INSERT INTO account_tax_rel (tax_id, move_line_id)
                    SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT, new_line_id;
                ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                    INSERT INTO account_tax_rel (tax_id, move_line_id)
                    VALUES ((l_elem->>'tax_id')::INT, new_line_id);
                END IF;
            END LOOP;
        END IF;

        -- Generate draft accounting journal items for invoices and bills
        IF LOWER(TRIM(COALESCE(v_type_name, 'invoice'))) IN ('invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'out_invoice', 'out_refund', 'credit_note', 'credit note') AND v_lines IS NOT NULL AND jsonb_array_length(v_lines) > 0 THEN
            DECLARE
                v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(new_id, v_journal_res);
                IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    -- Abort subtransaction so account_move and all line side effects roll back atomically
                    v_abort_result := v_journal_res;
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;
            END;
        END IF;

        -- Reconcile payments if provided
        IF v_payments IS NOT NULL AND jsonb_array_length(v_payments) > 0 THEN
            DECLARE
                v_recon_res JSONB;
            BEGIN
                FOR pmt_elem IN SELECT * FROM jsonb_array_elements(v_payments)
                LOOP
                    pmt_id := (pmt_elem->>'payment_id')::INT;
                    pmt_amt := COALESCE((pmt_elem->>'amount')::FLOAT, 0.0);

                    IF pmt_id IS NOT NULL THEN
                        CALL public.reconcile_invoice_payment(new_id, pmt_id, pmt_amt, v_recon_res);
                    END IF;
                END LOOP;
            END;
        END IF;
    EXCEPTION
        WHEN SQLSTATE 'P0001' THEN
            IF SQLERRM = '__ABORT_MOVE_TX__' AND v_abort_result IS NOT NULL THEN
                result := v_abort_result;
                RETURN;
            END IF;
            RAISE;
    END;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', CASE WHEN LOWER(TRIM(COALESCE(v_type_name, ''))) = 'bill' THEN 'Bill created successfully.' ELSE 'Invoice created successfully.' END,
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;


-- 1b. Create Client Account Move (Client Invoice / Bill with Nozzle Reading Update)
DROP PROCEDURE IF EXISTS public.create_client_account_move;
CREATE OR REPLACE PROCEDURE public.create_client_account_move(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_accounting_origin VARCHAR := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_type_str VARCHAR := NULLIF(TRIM((local_result->>'type')::VARCHAR), '');
    v_type_id INT := (local_result->>'type_id')::INT;
    v_type_name VARCHAR;
    v_subscription_id INT := (local_result->>'subscription_id')::INT;
    v_payment_term_id INT := (local_result->>'payment_term_id')::INT;
    v_move_date DATE := COALESCE((local_result->>'move_date')::DATE, CURRENT_DATE);
    v_due_date DATE;
    v_draft_state_id INT;
    v_shift_id INT := NULLIF((local_result->>'shift_id')::INT, 0);
    v_payment_history_id INT := (local_result->>'payment_history_id')::INT;
    v_vehicle_id INT := (local_result->>'vehicle_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_invoice_type_str VARCHAR := NULLIF(TRIM((local_result->>'invoice_type')::VARCHAR), '');
    v_fuel_invoice_type_id INT := NULL;
    v_is_debit_invoice BOOLEAN := FALSE;
    v_filler_id INT := (local_result->>'filler_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_tax_included BOOLEAN;
    v_is_invoice_split BOOLEAN := COALESCE((local_result->>'is_invoice_split')::BOOLEAN, FALSE);
    v_sub_tax_included BOOLEAN;
    v_lines JSONB := (local_result->'lines')::JSONB;
    v_payments JSONB := (local_result->'payments')::JSONB;
    l_elem JSONB;
    pmt_elem JSONB;
    l_product_id INT;
    l_nozzle_id INT;
    l_quantity FLOAT;
    l_price FLOAT;
    l_tax_pct FLOAT;
    l_untaxed FLOAT;
    l_tax_amt FLOAT;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;
    l_subtotal FLOAT;
    pmt_id INT;
    pmt_amt FLOAT;
    new_id INT;
    new_line_id INT;
    l_account_id INT;
    l_debit FLOAT;
    l_credit FLOAT;
    v_target_shift_id INT;
    v_acting_user_id INT := COALESCE((local_result->>'acting_user_id')::INT, (local_result->>'user_id')::INT, v_filler_id);
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_must_be_member BOOLEAN;
    v_member_err TEXT;
BEGIN

    -- Admin accounts must not be assigned as invoice fillers.
    IF EXISTS (
        SELECT 1
        FROM mobile_users mu
        JOIN user_type ut ON ut.id = mu.type_id
        WHERE mu.id = v_filler_id
        AND LOWER(ut.name) = 'admin'
    ) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'An admin user cannot be assigned as the filler for a client account invoice.'
        );
        RETURN;
    END IF;

    IF v_shift_id IS NOT NULL AND v_browser_id IS NULL AND v_payment_history_id IS NULL THEN
        DECLARE
            v_err_state_name VARCHAR;
        BEGIN
            SELECT LOWER(TRIM(sm.name)) INTO v_err_state_name
            FROM fuel_shift fs
            JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
            WHERE fs.id = v_shift_id;

            IF v_err_state_name IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Shift not found.');
                RETURN;
            ELSIF v_err_state_name = 'not started' THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be recorded because the shift is not started yet.');
                RETURN;
            ELSIF v_err_state_name = 'cancelled' THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be recorded for a cancelled shift.');
                RETURN;
            ELSIF v_err_state_name <> 'in progress' THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be recorded because the shift is not in progress.');
                RETURN;
            END IF;

            v_must_be_member := COALESCE(
                (local_result->>'must_be_shift_member')::BOOLEAN,
                public._resolve_user_must_be_shift_member(v_acting_user_id, v_industry_id, 'client_debit_invoice_must_be_shift_member')
            );
            v_member_err := public._validate_user_shift_membership(v_acting_user_id, v_shift_id, v_must_be_member, v_is_super_user);
            IF v_member_err IS NOT NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', v_member_err);
                RETURN;
            END IF;
        END;
    END IF;

    IF (local_result->'tax_included') IS NOT NULL AND (local_result->>'tax_included') IS NOT NULL THEN
        v_tax_included := (local_result->>'tax_included')::BOOLEAN;
    ELSIF v_subscription_id IS NOT NULL THEN
        SELECT tax_included INTO v_sub_tax_included FROM subscriptions WHERE id = v_subscription_id;
        v_tax_included := COALESCE(v_sub_tax_included, TRUE);
    ELSE
        v_tax_included := TRUE;
    END IF;
    IF v_invoice_type_str IS NOT NULL THEN
        SELECT id INTO v_fuel_invoice_type_id
        FROM account_move_fuel_invoice_type_master
        WHERE LOWER(TRIM(code)) = LOWER(v_invoice_type_str) LIMIT 1;

        IF v_fuel_invoice_type_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid fuel invoice type: ' || v_invoice_type_str);
            RETURN;
        END IF;
    ELSIF (local_result->>'fuel_invoice_type_id') IS NOT NULL AND (local_result->>'fuel_invoice_type_id')::INT IS NOT NULL THEN
        v_fuel_invoice_type_id := (local_result->>'fuel_invoice_type_id')::INT;
    END IF;
    IF v_type_str IS NOT NULL THEN
        SELECT id, name INTO v_type_id, v_type_name FROM account_move_type WHERE LOWER(TRIM(name)) = LOWER(v_type_str) LIMIT 1;
        IF v_type_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account move type: ' || v_type_str);
            RETURN;
        END IF;
    ELSIF v_type_id IS NOT NULL THEN
        SELECT name INTO v_type_name FROM account_move_type WHERE id = v_type_id LIMIT 1;
        IF v_type_name IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account move type_id: ' || v_type_id::TEXT);
            RETURN;
        END IF;
    ELSE
        SELECT id, name INTO v_type_id, v_type_name FROM account_move_type WHERE LOWER(TRIM(name)) = 'invoice' LIMIT 1;
    END IF;

    IF v_fuel_invoice_type_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1
            FROM account_move_fuel_invoice_type_master fit
            WHERE fit.id = v_fuel_invoice_type_id
              AND (LOWER(TRIM(COALESCE(fit.code, ''))) = 'debit_bill' OR LOWER(TRIM(COALESCE(fit.name, ''))) ILIKE '%debit%')
        )
        INTO v_is_debit_invoice;
    ELSIF v_invoice_type_str IS NOT NULL AND v_invoice_type_str ILIKE '%debit%' THEN
        v_is_debit_invoice := TRUE;
    END IF;

    IF v_is_debit_invoice AND v_browser_id IS NULL AND v_shift_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice requires an in-progress shift.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    IF v_draft_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Draft state not found in account_move_state.');
        RETURN;
    END IF;

    IF v_payment_history_id IS NOT NULL THEN
        DECLARE
            v_existing_move_id INT;
            v_existing_split_id INT;
        BEGIN
            SELECT id, split_id INTO v_existing_move_id, v_existing_split_id
            FROM account_move
            WHERE payment_history_id = v_payment_history_id
            ORDER BY id ASC LIMIT 1;

            IF v_existing_move_id IS NOT NULL THEN
                result := jsonb_build_object(
                    'code', 0,
                    'status', true,
                    'message', 'Invoice already exists for this payment history.',
                    'data', jsonb_build_object(
                        'id', v_existing_move_id,
                        'split_id', v_existing_split_id
                    )
                );
                RETURN;
            END IF;
        END;
    END IF;

    -- Block invoice/bill creation ONLY IF statement for this period is currently In Review
    IF v_move_date IS NOT NULL AND v_industry_id IS NOT NULL THEN
        DECLARE
            v_review_stmt RECORD;
        BEGIN
            SELECT ts.id, ts.name, ts.from_date, ts.to_date, sm.code AS status
            INTO v_review_stmt
            FROM tax_statement ts
            JOIN tax_statement_state_master sm ON sm.id = ts.state_id
            WHERE (
                ts.industry_id = v_industry_id
                OR (
                    to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM public.tax_statement_industry_rel rel
                        WHERE rel.tax_statement_id = ts.id AND rel.industry_id = v_industry_id
                    )
                )
            )
              AND v_move_date BETWEEN ts.from_date AND ts.to_date
              AND LOWER(TRIM(sm.code)) = 'in_review'
            LIMIT 1;

            IF v_review_stmt.id IS NOT NULL THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Cannot create invoice/bill because Tax Statement (' || COALESCE(v_review_stmt.name, '#' || v_review_stmt.id::TEXT) ||
                               ') for period (' || v_review_stmt.from_date::TEXT || ' to ' || v_review_stmt.to_date::TEXT ||
                               ') is currently In Review. No new transactions can be created during review.'
                );
                RETURN;
            END IF;
        END;
    END IF;

    IF v_payment_term_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1
            FROM account_payment_term
            WHERE id = v_payment_term_id
              AND is_template IS FALSE
              AND industry_id = v_industry_id
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment term for client invoice.');
            RETURN;
        END IF;

        SELECT v_move_date + days INTO v_due_date
        FROM account_payment_term
        WHERE id = v_payment_term_id;
    END IF;

    DECLARE
        v_abort_result JSONB;
    BEGIN
        INSERT INTO account_move (
            name,
            type_id,
            subscription_id,
            payment_term_id,
            move_date,
            due_date,
            state_id,
            shift_id,
            payment_history_id,
            vehicle_id,
            industry_id,
            browser_id,
            browser_day_id,
            daily_operation_id,
            fuel_invoice_type_id,
            filler_id,
            mobile_user_id,
            tax_included,
            is_invoice_split
        ) VALUES (
            'New',
            v_type_id,
            v_subscription_id,
            v_payment_term_id,
            v_move_date,
            v_due_date,
            v_draft_state_id,
            v_shift_id,
            v_payment_history_id,
            v_vehicle_id,
            v_industry_id,
            v_browser_id,
            v_browser_day_id,
            v_daily_operation_id,
            v_fuel_invoice_type_id,
            v_filler_id,
            v_mobile_user_id,
            v_tax_included,
            v_is_invoice_split
        ) RETURNING id INTO new_id;

        -- Insert lines if provided
        IF v_lines IS NOT NULL AND jsonb_array_length(v_lines) > 0 THEN
            FOR l_elem IN SELECT * FROM jsonb_array_elements(v_lines)
            LOOP
                l_product_id := (l_elem->>'product_id')::INT;
                l_nozzle_id := (l_elem->>'nozzle_id')::INT;
                l_account_id := (l_elem->>'account_id')::INT;
                l_debit := COALESCE((l_elem->>'debit')::FLOAT, 0.0);
                l_credit := COALESCE((l_elem->>'credit')::FLOAT, 0.0);
                l_quantity := COALESCE((l_elem->>'quantity')::FLOAT, 1.0);
                l_price := COALESCE((l_elem->>'price')::FLOAT, 0.0);

                IF l_account_id IS NOT NULL AND l_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = l_account_id) THEN
                    v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id: ' || l_account_id::TEXT);
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;

                IF l_nozzle_id IS NOT NULL AND v_browser_id IS NULL THEN
                    v_target_shift_id := v_shift_id;
                    IF v_target_shift_id IS NULL THEN
                        SELECT fsn.shift_id INTO v_target_shift_id
                        FROM fuel_shift_nozzle fsn
                        JOIN fuel_shift fs ON fs.id = fsn.shift_id
                        JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                        WHERE fsn.nozzle_id = l_nozzle_id
                          AND LOWER(TRIM(sm.name)) = 'in progress'
                        ORDER BY fsn.id DESC LIMIT 1;

                        IF v_target_shift_id IS NULL THEN
                            v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be recorded because the nozzle shift is not in progress.');
                            RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                        END IF;
                    END IF;

                    IF NOT public.is_nozzle_valid_for_shift(v_target_shift_id, l_nozzle_id) THEN
                        v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid nozzle. The nozzle is either actively locked in another shift or closed in this shift.');
                        RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                    END IF;

                    v_must_be_member := COALESCE(
                        (local_result->>'must_be_shift_member')::BOOLEAN,
                        public._resolve_user_must_be_shift_member(v_acting_user_id, v_industry_id, 'client_debit_invoice_must_be_shift_member')
                    );
                    v_member_err := public._validate_user_shift_membership(v_acting_user_id, v_target_shift_id, v_must_be_member, v_is_super_user);
                    IF v_member_err IS NOT NULL THEN
                        v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', v_member_err);
                        RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                    END IF;
                END IF;

                l_tax_pct := 0.0;
                l_tax_min_unit := 0.0;

                IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                    SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0)
                    INTO l_tax_pct, l_tax_min_unit
                    FROM account_tax
                    WHERE id IN (
                        SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT
                    );
                ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                    SELECT COALESCE(percentage, 0.0), COALESCE(min_unit_tax, 0.0) INTO l_tax_pct, l_tax_min_unit FROM account_tax WHERE id = (l_elem->>'tax_id')::INT;
                END IF;

                IF v_tax_included THEN
                    l_subtotal := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := l_subtotal - ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
                ELSE
                    l_untaxed := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_subtotal := ROUND((l_untaxed + l_tax_amt)::numeric, 2)::FLOAT;
                END IF;

                INSERT INTO account_move_line (
                    move_id,
                    product_id,
                    nozzle_id,
                    account_id,
                    debit,
                    credit,
                    balance,
                    quantity,
                    price,
                    untaxed_amount,
                    tax_amount,
                    subtotal,
                    line_type,
                    exclude_from_invoice_tab
                ) VALUES (
                    new_id,
                    l_product_id,
                    l_nozzle_id,
                    l_account_id,
                    l_debit,
                    l_credit,
                    ROUND((l_debit - l_credit)::numeric, 2),
                    l_quantity,
                    l_price,
                    l_untaxed,
                    l_tax_amt,
                    l_subtotal,
                    'product',
                    FALSE
                ) RETURNING id INTO new_line_id;

                -- Insert into account_tax_rel
                IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                    INSERT INTO account_tax_rel (tax_id, move_line_id)
                    SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT, new_line_id;
                ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                    INSERT INTO account_tax_rel (tax_id, move_line_id)
                    VALUES ((l_elem->>'tax_id')::INT, new_line_id);
                END IF;
            END LOOP;
        END IF;

        -- Generate draft accounting journal items for invoices and bills
        IF LOWER(TRIM(COALESCE(v_type_name, 'invoice'))) IN ('invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'out_invoice', 'out_refund', 'credit_note', 'credit note') AND v_lines IS NOT NULL AND jsonb_array_length(v_lines) > 0 THEN
            DECLARE
                v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(new_id, v_journal_res);
                IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    -- Abort subtransaction so nozzle readings, tank stock, product stock, shift transactions, and invoice rows all roll back atomically
                    v_abort_result := v_journal_res;
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;
            END;
        END IF;

        -- Reconcile payments if provided
        IF v_payments IS NOT NULL AND jsonb_array_length(v_payments) > 0 THEN
            DECLARE
                v_recon_res JSONB;
            BEGIN
                FOR pmt_elem IN SELECT * FROM jsonb_array_elements(v_payments)
                LOOP
                    pmt_id := (pmt_elem->>'payment_id')::INT;
                    pmt_amt := COALESCE((pmt_elem->>'amount')::FLOAT, 0.0);

                    IF pmt_id IS NOT NULL THEN
                        CALL public.reconcile_invoice_payment(new_id, pmt_id, pmt_amt, v_recon_res);
                    END IF;
                END LOOP;
            END;
        END IF;

        -- If register_payment is requested, perform confirmation and payment registration in combined flow
        IF COALESCE((local_result->>'register_payment')::BOOLEAN, FALSE) IS TRUE THEN
            DECLARE
                v_confirm_payload JSON := jsonb_build_object('rec_id', new_id, 'industry_id', v_industry_id, 'accounting_origin', local_result->>'accounting_origin');
                v_payment_payload JSON;
                v_calc_amount FLOAT;
                v_confirmed_data JSONB;
                v_payment_data JSONB;
            BEGIN
                CALL public.confirm_account_move(v_confirm_payload);

                IF COALESCE((v_confirm_payload->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
                    RAISE EXCEPTION '%', COALESCE(v_confirm_payload->>'message', 'Invoice confirmation failed.');
                END IF;

                v_confirmed_data := (v_confirm_payload->'data')::JSONB;

                v_payment_payload := COALESCE((local_result->'payment'), '{}'::json);

                IF (v_payment_payload->>'amount') IS NULL OR (v_payment_payload->>'amount')::FLOAT <= 0 THEN
                    SELECT COALESCE(SUM(subtotal), 0.0) INTO v_calc_amount FROM account_move_line WHERE move_id = new_id AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE;
                    v_payment_payload := jsonb_set(v_payment_payload::jsonb, '{amount}', to_jsonb(v_calc_amount))::json;
                END IF;

                v_payment_payload := jsonb_set(v_payment_payload::jsonb, '{move_id}', to_jsonb(new_id))::json;

                IF (v_payment_payload->>'industry_id') IS NULL AND v_industry_id IS NOT NULL THEN
                    v_payment_payload := jsonb_set(v_payment_payload::jsonb, '{industry_id}', to_jsonb(v_industry_id))::json;
                END IF;
                IF (v_payment_payload->>'mobile_user_id') IS NULL AND v_mobile_user_id IS NOT NULL THEN
                    v_payment_payload := jsonb_set(v_payment_payload::jsonb, '{mobile_user_id}', to_jsonb(v_mobile_user_id))::json;
                END IF;
                IF (v_payment_payload->>'payment_date') IS NULL AND v_move_date IS NOT NULL THEN
                    v_payment_payload := jsonb_set(v_payment_payload::jsonb, '{payment_date}', to_jsonb(v_move_date::TEXT))::json;
                END IF;
                v_payment_payload := jsonb_set(v_payment_payload::jsonb, '{accounting_origin}', to_jsonb(local_result->>'accounting_origin'))::json;

                CALL public.register_account_move_payment(v_payment_payload);

                IF COALESCE((v_payment_payload->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
                    RAISE EXCEPTION '%', COALESCE(v_payment_payload->>'message', 'Payment registration failed.');
                END IF;

                v_payment_data := (v_payment_payload->'data')::JSONB;

                result := jsonb_build_object(
                    'code', 0,
                    'status', true,
                    'message', 'Invoice created, confirmed, and payment registered successfully.',
                    'data', jsonb_build_object(
                        'invoice', v_confirmed_data,
                        'payment', v_payment_data
                    )
                );
                RETURN;
            END;
        END IF;
    EXCEPTION
        WHEN SQLSTATE 'P0001' THEN
            IF SQLERRM = '__ABORT_MOVE_TX__' AND v_abort_result IS NOT NULL THEN
                result := v_abort_result;
                RETURN;
            END IF;
            RAISE;
    END;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', CASE WHEN LOWER(TRIM(COALESCE(v_type_name, ''))) = 'bill' THEN 'Bill created successfully.' ELSE 'Invoice created successfully.' END,
        'data', jsonb_build_object('id', new_id)
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;




-- 2. Get Account Move List
DROP PROCEDURE IF EXISTS public.get_account_move_list;
CREATE OR REPLACE PROCEDURE public.get_account_move_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_accounting_origin VARCHAR := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_type_str VARCHAR := NULLIF(TRIM((local_result->>'type')::VARCHAR), '');
    v_type_id INT := (local_result->>'type_id')::INT;
    v_state_id INT := (local_result->>'state_id')::INT;
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_subscription_id INT := (local_result->>'subscription_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_invoice_type_str VARCHAR := NULLIF(TRIM((local_result->>'invoice_type')::VARCHAR), '');
    v_fuel_invoice_type_id INT := NULL;
    v_filler_id INT := (local_result->>'filler_id')::INT;
    v_status_arr INT[];
    v_payment_status_arr TEXT[];
    v_due_filter TEXT := COALESCE(NULLIF(LOWER(TRIM(local_result->>'due_filter')), ''), 'all');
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
    v_is_split BOOLEAN := FALSE;
BEGIN
    IF local_result->'status_ids' IS NOT NULL AND json_typeof(local_result->'status_ids') = 'array' THEN
        SELECT array_agg(x::INT) INTO v_status_arr FROM json_array_elements_text(local_result->'status_ids') x;
    END IF;

    IF local_result->'payment_status' IS NOT NULL AND json_typeof(local_result->'payment_status') = 'array' THEN
        SELECT array_agg(LOWER(TRIM(x::TEXT))) INTO v_payment_status_arr FROM json_array_elements_text(local_result->'payment_status') x;
    END IF;

    -- Robustly detect split filter requests (from invoice_type, type, or boolean flags)
    IF LOWER(TRIM(COALESCE(v_invoice_type_str, ''))) = 'split'
       OR LOWER(TRIM(COALESCE(v_type_str, ''))) = 'split'
       OR COALESCE((local_result->>'is_split')::BOOLEAN, FALSE)
       OR COALESCE((local_result->>'is_invoice_split')::BOOLEAN, FALSE) THEN
        v_is_split := TRUE;
    END IF;

    -- Reset v_type_str if it was 'split' so it doesn't break v_type_id resolution
    IF LOWER(TRIM(COALESCE(v_type_str, ''))) = 'split' THEN
        v_type_str := NULL;
    END IF;

    IF v_invoice_type_str IS NOT NULL AND LOWER(TRIM(v_invoice_type_str)) <> 'split' THEN
        SELECT id INTO v_fuel_invoice_type_id
        FROM account_move_fuel_invoice_type_master
        WHERE LOWER(TRIM(code)) = LOWER(v_invoice_type_str) LIMIT 1;

        IF v_fuel_invoice_type_id IS NULL THEN
            v_fuel_invoice_type_id := -1;
        END IF;
    ELSIF (local_result->>'fuel_invoice_type_id') IS NOT NULL AND (local_result->>'fuel_invoice_type_id')::INT IS NOT NULL THEN
        v_fuel_invoice_type_id := (local_result->>'fuel_invoice_type_id')::INT;
    END IF;

    IF v_user_type_str IS NOT NULL AND v_user_type_id IS NULL THEN
        SELECT id INTO v_user_type_id FROM user_type WHERE LOWER(TRIM(name)) = LOWER(v_user_type_str) LIMIT 1;
    END IF;

    IF v_type_str IS NOT NULL AND v_type_id IS NULL THEN
        SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = LOWER(v_type_str) LIMIT 1;
    ELSIF v_type_str IS NULL AND v_type_id IS NULL AND v_subscription_id IS NULL THEN
        SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = LOWER('invoice') LIMIT 1;
    END IF;

    WITH filtered_moves AS (
        SELECT
            m.id,
            CASE
                WHEN (COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0)) <= 0 AND COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'Paid'
                WHEN COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'Partial'
                ELSE 'Not Paid'
            END AS payment_status
        FROM account_move m
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN (
            SELECT move_id, SUM(COALESCE(subtotal, 0.0)) AS amount_total FROM account_move_line WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE GROUP BY move_id
        ) sums ON sums.move_id = m.id
        LEFT JOIN public.v_account_move_paid_totals pmt_sums ON pmt_sums.move_id = m.id
        WHERE (v_id IS NULL OR m.id = v_id)
          AND (v_type_id IS NULL OR m.type_id = v_type_id)
          AND (v_state_id IS NULL OR m.state_id = v_state_id)
          AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR m.state_id = ANY(v_status_arr))
          AND (v_from_date IS NULL OR m.move_date >= v_from_date)
          AND (v_to_date IS NULL OR m.move_date <= v_to_date)
          AND (v_subscription_id IS NULL OR m.subscription_id = v_subscription_id)
          AND (CASE WHEN v_industry_id IS NOT NULL THEN m.industry_id = v_industry_id ELSE m.industry_id IS NULL END)
          AND (v_mobile_user_id IS NULL OR m.mobile_user_id = v_mobile_user_id)
          AND (v_shift_id IS NULL OR m.shift_id = v_shift_id)
          AND (v_browser_id IS NULL OR m.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR m.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR m.daily_operation_id = v_daily_operation_id)
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
          AND (v_fuel_invoice_type_id IS NULL OR m.fuel_invoice_type_id = v_fuel_invoice_type_id)
          AND (v_is_split IS FALSE OR (m.split_id IS NOT NULL OR COALESCE(m.is_invoice_split, FALSE) = TRUE))
          AND (v_subscription_id IS NOT NULL OR v_user_type_id IS NULL OR mu.type_id = v_user_type_id)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN m.name ILIKE '%' || v_search || '%'
                   WHEN 'customer' THEN mu.name ILIKE '%' || v_search || '%'
                   WHEN 'vendor' THEN mu.name ILIKE '%' || v_search || '%'
                   WHEN 'subscription' THEN m.subscription_id IN (SELECT id FROM subscriptions WHERE name ILIKE '%' || v_search || '%')
                   WHEN 'status' THEN m.state_id IN (SELECT id FROM account_move_state WHERE name ILIKE '%' || v_search || '%')
                   ELSE m.name ILIKE '%' || v_search || '%'
               END
          )
          AND (
              v_due_filter = 'all'
              OR (v_due_filter = 'due'
                  AND GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) > 0)
              OR (v_due_filter = 'overdue'
                  AND m.due_date < CURRENT_DATE
                  AND GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) > 0)
          )
    )
    SELECT COUNT(id)
    INTO v_total_records
    FROM filtered_moves
    WHERE (v_payment_status_arr IS NULL OR array_length(v_payment_status_arr, 1) IS NULL
           OR LOWER(payment_status) = ANY(v_payment_status_arr)
           OR REPLACE(LOWER(payment_status), ' ', '_') = ANY(v_payment_status_arr));

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t2)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT * FROM (
            SELECT
                m.id,
                m.name,
                amt.name AS type,
                amt.name AS type_name,
                sub.name AS subscription_name,
                m.payment_term_id,
                apt.name AS payment_term_name,
                m.move_date,
                m.due_date,
                ams.name AS state,
                ams.name AS state_name,
                fs.name AS industry_name,
                mu.name AS mobile_user_name,
                m.vehicle_id,
                NULL::VARCHAR AS vehicle_name,
                NULL::VARCHAR AS vehicle_number,
                m.filler_id,
                filler.name AS filler_name,
                COALESCE(sums.amount_untaxed, 0.0) AS amount_untaxed,
                COALESCE(sums.amount_tax, 0.0) AS amount_tax,
                COALESCE(sums.amount_total, 0.0) AS amount_total,
                GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) AS amount_residual,
                GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) AS amount_due,
                CASE
                    WHEN (COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0)) <= 0 AND COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'Paid'
                    WHEN COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'Partial'
                    ELSE 'Not Paid'
                END AS payment_status,
                CASE
                    WHEN (COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0)) <= 0 AND COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'paid'
                    WHEN COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'partial'
                    ELSE 'not_paid'
                END AS payment_state
        FROM account_move m
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN subscriptions sub ON sub.id = m.subscription_id
        LEFT JOIN account_payment_term apt ON apt.id = m.payment_term_id
                LEFT JOIN industry fs ON fs.id = m.industry_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN mobile_users filler ON filler.id = m.filler_id
        LEFT JOIN account_move_fuel_invoice_type_master fit ON fit.id = m.fuel_invoice_type_id
        LEFT JOIN (
            SELECT
                move_id,
                SUM(COALESCE(untaxed_amount, 0.0)) AS amount_untaxed,
                SUM(COALESCE(tax_amount, 0.0)) AS amount_tax,
                SUM(COALESCE(subtotal, 0.0)) AS amount_total
            FROM account_move_line
            WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
            GROUP BY move_id
        ) sums ON sums.move_id = m.id
        LEFT JOIN public.v_account_move_paid_totals pmt_sums ON pmt_sums.move_id = m.id
        LEFT JOIN (
            SELECT
                tb.move_id,
                COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'id', tb.id,
                        'name', tb.name,
                        'percentage', tb.percentage,
                        'is_vat', tb.is_vat,
                        'min_unit_tax', tb.min_unit_tax,
                        'amount', tb.amount
                    ) ORDER BY tb.id ASC
                ), '[]'::jsonb) AS tax_breakdown
            FROM (
                SELECT
                    aml.move_id,
                    at.id,
                    at.name,
                    at.percentage,
                    COALESCE(at.is_vat, false) AS is_vat,
                    COALESCE(at.min_unit_tax, 0.0) AS min_unit_tax,
                    ROUND(SUM(COALESCE(aml.untaxed_amount, 0.0) * (COALESCE(at.percentage, 0.0) / 100.0))::numeric, 2)::FLOAT AS amount
                FROM account_move_line aml
                JOIN account_tax_rel rel ON rel.move_line_id = aml.id
                JOIN account_tax at ON at.id = rel.tax_id
                WHERE COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
                GROUP BY aml.move_id, at.id, at.name, at.percentage, at.is_vat, at.min_unit_tax
            ) tb
            GROUP BY tb.move_id
        ) tb_agg ON tb_agg.move_id = m.id
        LEFT JOIN (
            SELECT
                aml.move_id,
                jsonb_agg(jsonb_build_object(
                    'id', aml.id,
                    'product_id', aml.product_id,
                    'product_name', p.name,
                    'nozzle_id', aml.nozzle_id,
                    'nozzle_name', NULL::VARCHAR,
                    'quantity', aml.quantity,
                    'price', aml.price,
                    'tax_ids', COALESCE(tax_rel.tax_ids, '[]'::jsonb),
                    'taxes', COALESCE(tax_rel.taxes, '[]'::jsonb),
                    'tax_name', tax_rel.tax_names,
                    'tax_percentage', COALESCE(tax_rel.total_pct, 0.0),
                    'untaxed_amount', aml.untaxed_amount,
                    'tax_amount', aml.tax_amount,
                    'subtotal', aml.subtotal
                )) AS lines
            FROM account_move_line aml
            LEFT JOIN product_product p ON p.id = aml.product_id
                        LEFT JOIN (
                SELECT
                    rel.move_line_id,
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
                WHERE rel.move_line_id IS NOT NULL
                GROUP BY rel.move_line_id
            ) tax_rel ON tax_rel.move_line_id = aml.id
            WHERE COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
            GROUP BY aml.move_id
        ) line_agg ON line_agg.move_id = m.id
        WHERE (v_id IS NULL OR m.id = v_id)
          AND (v_type_id IS NULL OR m.type_id = v_type_id)
          AND (v_state_id IS NULL OR m.state_id = v_state_id)
          AND (v_status_arr IS NULL OR array_length(v_status_arr, 1) IS NULL OR m.state_id = ANY(v_status_arr))
          AND (v_from_date IS NULL OR m.move_date >= v_from_date)
          AND (v_to_date IS NULL OR m.move_date <= v_to_date)
          AND (v_subscription_id IS NULL OR m.subscription_id = v_subscription_id)
          AND (CASE WHEN v_industry_id IS NOT NULL THEN m.industry_id = v_industry_id ELSE m.industry_id IS NULL END)
          AND (v_mobile_user_id IS NULL OR m.mobile_user_id = v_mobile_user_id)
          AND (v_shift_id IS NULL OR m.shift_id = v_shift_id)
          AND (v_browser_id IS NULL OR m.browser_id = v_browser_id)
          AND (v_browser_day_id IS NULL OR m.browser_day_id = v_browser_day_id)
          AND (v_daily_operation_id IS NULL OR m.daily_operation_id = v_daily_operation_id)
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
          AND (v_fuel_invoice_type_id IS NULL OR m.fuel_invoice_type_id = v_fuel_invoice_type_id)
          AND (v_is_split IS FALSE OR (m.split_id IS NOT NULL OR COALESCE(m.is_invoice_split, FALSE) = TRUE))
          AND (v_subscription_id IS NOT NULL OR v_user_type_id IS NULL OR mu.type_id = v_user_type_id)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN m.name ILIKE '%' || v_search || '%'
                   WHEN 'customer' THEN mu.name ILIKE '%' || v_search || '%'
                   WHEN 'vendor' THEN mu.name ILIKE '%' || v_search || '%'
                   WHEN 'subscription' THEN m.subscription_id IN (SELECT id FROM subscriptions WHERE name ILIKE '%' || v_search || '%')
                   WHEN 'status' THEN m.state_id IN (SELECT id FROM account_move_state WHERE name ILIKE '%' || v_search || '%')
                   ELSE m.name ILIKE '%' || v_search || '%'
               END
          )
          AND (
              v_due_filter = 'all'
              OR (v_due_filter = 'due'
                  AND GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) > 0)
              OR (v_due_filter = 'overdue'
                  AND m.due_date < CURRENT_DATE
                  AND GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) > 0)
          )
        ) t
        WHERE (v_payment_status_arr IS NULL OR array_length(v_payment_status_arr, 1) IS NULL OR LOWER(t.payment_status) = ANY(v_payment_status_arr))
        ORDER BY t.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t2;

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


-- 3. Get Account Move Dropdown List
DROP PROCEDURE IF EXISTS public.get_account_move_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_account_move_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_type_str VARCHAR := NULLIF(TRIM((local_result->>'type')::VARCHAR), '');
    v_type_id INT := (local_result->>'type_id')::INT;
    v_confirmed_state_id INT;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT m.id, m.name
        FROM account_move m
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        WHERE (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (v_type_id IS NULL OR m.type_id = v_type_id)
          AND (
              m.state_id = v_confirmed_state_id OR
              LOWER(TRIM(COALESCE(ams.name, ''))) = 'confirmed' OR
              (m.name IS NOT NULL AND TRIM(m.name) != '' AND TRIM(m.name) != 'New')
          )
          AND (
              v_type_str IS NULL OR
              LOWER(TRIM(amt.name)) = LOWER(TRIM(v_type_str)) OR
              (LOWER(TRIM(v_type_str)) = 'bill' AND LOWER(TRIM(amt.name)) IN ('bill', 'in_bill', 'vendor_bill', 'in_invoice')) OR
              (LOWER(TRIM(v_type_str)) = 'invoice' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'client_invoice'))
          )
        ORDER BY m.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;

-- 3a. Get Account Move Status Dropdown List
DROP PROCEDURE IF EXISTS public.get_account_move_status_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_account_move_status_dropdown_list(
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
        ) ORDER BY t.id ASC
    ), '[]'::jsonb)
    INTO records
    FROM account_move_state t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 3b. Get Client Vendor Bill Dropdown (Confirmed Bills Only)
DROP PROCEDURE IF EXISTS public.get_client_vendor_bill_dropdown;
CREATE OR REPLACE PROCEDURE public.get_client_vendor_bill_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT m.id, m.name
        FROM account_move m
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        WHERE (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (
              LOWER(TRIM(COALESCE(amt.name, ''))) IN ('in_invoice', 'in_bill', 'bill', 'vendor_bill') OR
              m.type_id IN (SELECT id FROM account_move_type WHERE LOWER(TRIM(name)) IN ('in_invoice', 'in_bill', 'bill', 'vendor_bill'))
          )
          AND m.name IS NOT NULL
          AND TRIM(m.name) NOT IN ('', 'New', 'new', '/')
          AND (v_draft_state_id IS NULL OR m.state_id != v_draft_state_id)
          AND LOWER(TRIM(COALESCE(ams.name, ''))) NOT IN ('draft', 'cancel', 'cancelled')
        ORDER BY m.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 4. Get Account Move Form
DROP PROCEDURE IF EXISTS public.get_account_move_form;
CREATE OR REPLACE PROCEDURE public.get_account_move_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'rec_id')::INT,
        (local_result->>'id')::INT
    );
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_iurl VARCHAR := COALESCE(RTRIM(COALESCE((local_result->>'image_url')::VARCHAR, (local_result->>'filestore_url')::VARCHAR, ''), '/'), '');
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            m.id,
            m.name,
            m.type_id,
            amt.name AS type,
            amt.name AS type_name,
            m.subscription_id,
            sub.name AS subscription_name,
            m.payment_term_id,
            apt.name AS payment_term_name,
            m.move_date,
            m.due_date,
            m.state_id,
            ams.name AS state,
            ams.name AS state_name,
            m.industry_id,
            fs.name AS industry_name,
            m.mobile_user_id,
            mu.name AS mobile_user_name,
            mu.street AS customer_street,
            cm_cust.name AS customer_city_name,
            sm_cust.name AS customer_state_name,
            cn_cust.name AS customer_country_name,
            mu.email AS customer_email,
            mu.mobile_number AS customer_mobile,
            mu.reporting_gst_number AS customer_gst_number,
            mu.reporting_vat_number AS customer_vat_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_company_name, '')
                ELSE COALESCE(owner_info.company_name, '')
            END AS reporting_company_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN
                    CASE
                        WHEN fs.reporting_logo_id IS NOT NULL AND fs_logo.file_path IS NOT NULL THEN
                            CASE
                                WHEN v_iurl = '' THEN fs_logo.file_path
                                WHEN v_iurl LIKE '%/' THEN v_iurl || fs_logo.file_path
                                ELSE v_iurl || '/' || fs_logo.file_path
                            END
                        ELSE NULL
                    END
                ELSE owner_info.logo_url
            END AS reporting_logo_url,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_theme_color, '#063bea')
                ELSE COALESCE(owner_info.theme_color, '#063bea')
            END AS reporting_theme_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_gst_number, '')
                ELSE COALESCE(owner_info.gst_number, '')
            END AS reporting_gst_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_vat_number, '')
                ELSE COALESCE(owner_info.vat_number, '')
            END AS reporting_vat_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_cin_number, '')
                ELSE COALESCE(owner_info.cin_number, '')
            END AS reporting_cin_number,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_street, '')
                ELSE COALESCE(owner_info.street, '')
            END AS reporting_street,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(cm_fs.name, '')
                ELSE COALESCE(owner_info.city_name, '')
            END AS reporting_city_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(sm_fs.name, '')
                ELSE COALESCE(owner_info.state_name, '')
            END AS reporting_state_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(cn_fs.name, '')
                ELSE COALESCE(owner_info.country_name, '')
            END AS reporting_country_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_pincode, '')
                ELSE COALESCE(owner_info.pincode, '')
            END AS reporting_pincode,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_phone, '')
                ELSE COALESCE(owner_info.phone, '')
            END AS reporting_phone,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_email, '')
                ELSE COALESCE(owner_info.email, '')
            END AS reporting_email,
            COALESCE(customer_due.total_due_amount, 0.0) AS customer_amount_due,
            COALESCE(mu.credit_limit, 0.0) AS customer_credit_limit,
            COALESCE(mu.apply_credit, FALSE) AS customer_apply_credit,
            CASE WHEN mu.id IS NOT NULL THEN
                jsonb_build_object(
                    'id', mu.id,
                    'name', mu.name,
                    'amount_due', COALESCE(customer_due.total_due_amount, 0.0),
                    'credit_limit', COALESCE(mu.credit_limit, 0.0),
                    'apply_credit', COALESCE(mu.apply_credit, FALSE)
                )
            ELSE NULL END AS customer,
            m.shift_id,
            m.vehicle_id,
            NULL::VARCHAR AS vehicle_name,
            NULL::VARCHAR AS vehicle_number,
            m.browser_id,
            m.browser_day_id,
            m.daily_operation_id,
            m.fuel_invoice_type_id,
            fit.code AS invoice_type,
            fit.name AS fuel_invoice_type_name,
            m.filler_id,
            filler.name AS filler_name,
            COALESCE(m.tax_included, TRUE) AS tax_included,
            COALESCE(m.is_invoice_split, FALSE) AS is_invoice_split,
            m.split_id,
            m.split_sequence,
            split_info.split_amount,
            split_info.number_of_splits AS split_total,
            COALESCE(sums.amount_untaxed, 0.0) AS amount_untaxed,
            COALESCE(sums.amount_tax, 0.0) AS amount_tax,
            CASE
                WHEN LOWER(TRIM(amt.name)) = 'entry' THEN (SELECT COALESCE(SUM(debit), 0.0) FROM account_move_line WHERE move_id = m.id)
                ELSE COALESCE(sums.amount_total, 0.0)
            END AS amount_total,
            CASE
                WHEN LOWER(TRIM(amt.name)) = 'entry' THEN (SELECT COALESCE(SUM(debit), 0.0) FROM account_move_line WHERE move_id = m.id)
                ELSE COALESCE(sums.amount_total, 0.0)
            END AS invoice_amount,
            COALESCE(pmt_sums.total_paid, 0.0) AS paid_amount,
            GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) AS outstanding_amount,
            GREATEST(COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0), 0.0) AS amount_residual,
            (COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0)) AS amount_due,
            CASE
                WHEN (COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0)) <= 0 AND COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'Paid'
                WHEN COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'Partial'
                ELSE 'Not Paid'
            END AS payment_status,
            CASE
                WHEN (COALESCE(sums.amount_total, 0.0) - COALESCE(pmt_sums.total_paid, 0.0)) <= 0 AND COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'paid'
                WHEN COALESCE(pmt_sums.total_paid, 0.0) > 0 THEN 'partial'
                ELSE 'not_paid'
            END AS payment_state,
            COALESCE(tb_agg.tax_breakdown, '[]'::jsonb) AS tax_breakdown,
            COALESCE(line_agg.lines, '[]'::jsonb) AS lines,
            COALESCE(j_agg.journal_items, '[]'::jsonb) AS journal_items,
            COALESCE(pmt_agg.payments, '[]'::jsonb) AS payments,
            COALESCE(img_agg.images, '[]'::jsonb) AS images
        FROM account_move m
        LEFT JOIN account_move_split split_info ON split_info.id = m.split_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN subscriptions sub ON sub.id = m.subscription_id
        LEFT JOIN account_payment_term apt ON apt.id = m.payment_term_id
                LEFT JOIN industry fs ON fs.id = m.industry_id
        LEFT JOIN attachments fs_logo ON fs_logo.id = fs.reporting_logo_id
        LEFT JOIN city_master cm_fs ON cm_fs.id = fs.reporting_city_id
        LEFT JOIN state_master sm_fs ON sm_fs.id = fs.reporting_state_id
        LEFT JOIN country_master cn_fs ON cn_fs.id = fs.reporting_country_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN city_master cm_cust ON cm_cust.id = mu.city_id
        LEFT JOIN state_master sm_cust ON sm_cust.id = mu.state_id
        LEFT JOIN country_master cn_cust ON cn_cust.id = mu.country_id
        LEFT JOIN LATERAL (
            SELECT
                mu_o.id AS owner_id,
                COALESCE(mu_o.reporting_company_name, '') AS company_name,
                COALESCE(mu_o.reporting_gst_number, '') AS gst_number,
                COALESCE(mu_o.reporting_vat_number, '') AS vat_number,
                COALESCE(mu_o.reporting_cin_number, '') AS cin_number,
                COALESCE(mu_o.reporting_theme_color, '#063bea') AS theme_color,
                COALESCE(mu_o.reporting_street, '') AS street,
                COALESCE(cm_o.name, '') AS city_name,
                COALESCE(sm_o.name, '') AS state_name,
                COALESCE(cn_o.name, '') AS country_name,
                COALESCE(mu_o.reporting_pincode, '') AS pincode,
                COALESCE(mu_o.reporting_phone, mu_o.mobile_number, '') AS phone,
                COALESCE(mu_o.reporting_email, mu_o.email, '') AS email,
                CASE
                    WHEN mu_o.reporting_logo_id IS NOT NULL AND a_o.file_path IS NOT NULL THEN
                        CASE
                            WHEN v_iurl = '' THEN a_o.file_path
                            WHEN v_iurl LIKE '%/' THEN v_iurl || a_o.file_path
                            ELSE v_iurl || '/' || a_o.file_path
                        END
                    ELSE NULL
                END AS logo_url
            FROM public.subscriptions s
            JOIN public.mobile_users mu_o ON mu_o.id = s.mobile_user_id
            LEFT JOIN public.attachments a_o ON a_o.id = mu_o.reporting_logo_id
            LEFT JOIN public.city_master cm_o ON cm_o.id = mu_o.reporting_city_id
            LEFT JOIN public.state_master sm_o ON sm_o.id = mu_o.reporting_state_id
            LEFT JOIN public.country_master cn_o ON cn_o.id = mu_o.reporting_country_id
            WHERE s.industry_id = m.industry_id
            ORDER BY s.id DESC
            LIMIT 1
        ) owner_info ON TRUE
        LEFT JOIN mobile_users filler ON filler.id = m.filler_id
        LEFT JOIN account_move_fuel_invoice_type_master fit ON fit.id = m.fuel_invoice_type_id
        LEFT JOIN (
            SELECT
                mu_sub.id AS mobile_user_id,
                GREATEST(COALESCE(due_agg.total_inv_due, 0.0) - COALESCE(pmt_agg.total_unalloc_pmt, 0.0), 0.0) AS total_due_amount
            FROM mobile_users mu_sub
            LEFT JOIN (
                SELECT
                    m.mobile_user_id,
                    SUM(GREATEST(inv_sums.total_amount - COALESCE(alloc.total_allocated, 0.0), 0.0)) AS total_inv_due
                FROM account_move m
                JOIN account_move_state ams ON ams.id = m.state_id
                JOIN (
                    SELECT move_id, SUM(subtotal) AS total_amount
                    FROM account_move_line
                    WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
                    GROUP BY move_id
                ) inv_sums ON inv_sums.move_id = m.id
                LEFT JOIN public.v_account_move_paid_totals alloc ON alloc.move_id = m.id
                WHERE m.mobile_user_id IS NOT NULL
                  AND LOWER(TRIM(ams.name)) = 'confirmed'
                GROUP BY m.mobile_user_id
            ) due_agg ON due_agg.mobile_user_id = mu_sub.id
            LEFT JOIN (
                SELECT
                    p.mobile_user_id,
                    SUM(GREATEST(p.amount - COALESCE(alloc.total_allocated, 0.0), 0.0)) AS total_unalloc_pmt
                FROM account_payment p
                LEFT JOIN public.v_account_payment_allocated_totals alloc ON alloc.payment_id = p.id
                WHERE p.mobile_user_id IS NOT NULL
                GROUP BY p.mobile_user_id
            ) pmt_agg ON pmt_agg.mobile_user_id = mu_sub.id
        ) customer_due ON customer_due.mobile_user_id = mu.id
        LEFT JOIN (
            SELECT
                move_id,
                SUM(COALESCE(untaxed_amount, 0.0)) AS amount_untaxed,
                SUM(COALESCE(tax_amount, 0.0)) AS amount_tax,
                SUM(COALESCE(subtotal, 0.0)) AS amount_total
            FROM account_move_line
            WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
            GROUP BY move_id
        ) sums ON sums.move_id = m.id
        LEFT JOIN public.v_account_move_paid_totals pmt_sums ON pmt_sums.move_id = m.id
        LEFT JOIN (
            SELECT
                tb.move_id,
                COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'id', tb.id,
                        'name', tb.name,
                        'percentage', tb.percentage,
                        'is_vat', tb.is_vat,
                        'min_unit_tax', tb.min_unit_tax,
                        'amount', tb.amount
                    ) ORDER BY tb.id ASC
                ), '[]'::jsonb) AS tax_breakdown
            FROM (
                SELECT
                    aml.move_id,
                    at.id,
                    at.name,
                    at.percentage,
                    COALESCE(at.is_vat, false) AS is_vat,
                    COALESCE(at.min_unit_tax, 0.0) AS min_unit_tax,
                    ROUND(SUM(COALESCE(aml.untaxed_amount, 0.0) * (COALESCE(at.percentage, 0.0) / 100.0))::numeric, 2)::FLOAT AS amount
                FROM account_move_line aml
                JOIN account_tax_rel rel ON rel.move_line_id = aml.id
                JOIN account_tax at ON at.id = rel.tax_id
                WHERE COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
                GROUP BY aml.move_id, at.id, at.name, at.percentage, at.is_vat, at.min_unit_tax
            ) tb
            GROUP BY tb.move_id
        ) tb_agg ON tb_agg.move_id = m.id
        LEFT JOIN (
            SELECT
                aml.move_id,
                jsonb_agg(jsonb_build_object(
                    'id', aml.id,
                    'product_id', aml.product_id,
                    'product_name', p.name,
                    'nozzle_id', aml.nozzle_id,
                    'nozzle_name', NULL::VARCHAR,
                    'quantity', aml.quantity,
                    'price', aml.price,
                    'tax_ids', COALESCE(tax_rel.tax_ids, '[]'::jsonb),
                    'taxes', COALESCE(tax_rel.taxes, '[]'::jsonb),
                    'tax_name', tax_rel.tax_names,
                    'tax_percentage', COALESCE(tax_rel.total_pct, 0.0),
                    'untaxed_amount', aml.untaxed_amount,
                    'tax_amount', aml.tax_amount,
                    'subtotal', aml.subtotal
                )) AS lines
            FROM account_move_line aml
            LEFT JOIN product_product p ON p.id = aml.product_id
                        LEFT JOIN (
                SELECT
                    rel.move_line_id,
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
                WHERE rel.move_line_id IS NOT NULL
                GROUP BY rel.move_line_id
            ) tax_rel ON tax_rel.move_line_id = aml.id
            WHERE COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
            GROUP BY aml.move_id
        ) line_agg ON line_agg.move_id = m.id
        LEFT JOIN (
            SELECT
                aml.move_id,
                jsonb_agg(jsonb_build_object(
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
                    'product_name', p.name,
                    'quantity', COALESCE(aml.quantity, 0.0),
                    'price', COALESCE(aml.price, 0.0),
                    'subtotal', COALESCE(aml.subtotal, 0.0),
                    'line_type', aml.line_type,
                    'tax_line_id', aml.tax_line_id,
                    'exclude_from_invoice_tab', COALESCE(aml.exclude_from_invoice_tab, false)
                ) ORDER BY aml.id ASC) AS journal_items
            FROM account_move_line aml
            LEFT JOIN account_account aa ON aa.id = aml.account_id
            LEFT JOIN mobile_users mu ON mu.id = aml.mobile_user_id
            LEFT JOIN product_product p ON p.id = aml.product_id
            GROUP BY aml.move_id
        ) j_agg ON j_agg.move_id = m.id
        LEFT JOIN (
            SELECT
                inv_line.move_id,
                jsonb_agg(jsonb_build_object(
                    'id', pr.id,
                    'payment_id', pmt.id,
                    'journal_entry_id', CASE WHEN pmt.id IS NULL THEN pmt_move.id ELSE NULL END,
                    'payment_name', COALESCE(pmt.name, pmt_move.name),
                    'payment_date', COALESCE(pmt.payment_date, pmt_move.move_date),
                    'amount_allocated', pr.amount,
                    'partial_reconcile_id', pr.id
                )) AS payments
            FROM account_move_line inv_line
            JOIN account_partial_reconcile pr ON (
                (inv_line.debit > 0 AND pr.debit_move_line_id = inv_line.id) OR
                (inv_line.credit > 0 AND pr.credit_move_line_id = inv_line.id)
            )
            JOIN account_move_line counterpart ON (
                (inv_line.debit > 0 AND counterpart.id = pr.credit_move_line_id) OR
                (inv_line.credit > 0 AND counterpart.id = pr.debit_move_line_id)
            )
            JOIN account_move pmt_move ON pmt_move.id = counterpart.move_id
            LEFT JOIN account_payment pmt ON pmt.move_id = pmt_move.id
            WHERE inv_line.exclude_from_invoice_tab IS TRUE
            GROUP BY inv_line.move_id
        ) pmt_agg ON pmt_agg.move_id = m.id
        LEFT JOIN (
            SELECT
                a.move_id,
                COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'attachment_id', a.id,
                        'url', CASE
                            WHEN v_iurl != '' THEN v_iurl || '/' || TRIM(LEADING '/' FROM a.file_path)
                            ELSE a.file_path
                        END
                    ) ORDER BY a.id ASC
                ) FILTER (WHERE a.file_path IS NOT NULL AND TRIM(a.file_path) != ''), '[]'::jsonb) AS images
            FROM attachments a
            WHERE a.move_id = v_id
            GROUP BY a.move_id
        ) img_agg ON img_agg.move_id = m.id
        WHERE m.id = v_id
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
    END IF;
END;
$BODY$;


-- 5. Update Account Move
DROP PROCEDURE IF EXISTS public.update_account_move;
CREATE OR REPLACE PROCEDURE public.update_account_move(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_accounting_origin VARCHAR := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_type_str VARCHAR := NULLIF(TRIM((local_result->>'type')::VARCHAR), '');
    v_type_id INT := (local_result->>'type_id')::INT;
    v_id INT := (local_result->>'id')::INT;
    v_subscription_id INT := (local_result->>'subscription_id')::INT;
    v_payment_term_id INT := (local_result->>'payment_term_id')::INT;
    v_move_date DATE := (local_result->>'move_date')::DATE;
    v_due_date DATE;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_payment_history_id INT := (local_result->>'payment_history_id')::INT;
    v_vehicle_id INT := (local_result->>'vehicle_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_invoice_type_str VARCHAR := NULLIF(TRIM((local_result->>'invoice_type')::VARCHAR), '');
    v_fuel_invoice_type_id INT := (local_result->>'fuel_invoice_type_id')::INT;
    v_filler_id INT := (local_result->>'filler_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_lines JSONB := (local_result->'lines')::JSONB;
    l_elem JSONB;
    l_product_id INT;
    l_nozzle_id INT;
    l_quantity FLOAT;
    l_price FLOAT;
    l_tax_pct FLOAT;
    l_untaxed FLOAT;
    l_tax_amt FLOAT;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;
    l_subtotal FLOAT;
    new_line_id INT;
    l_account_id INT;
    l_debit FLOAT;
    l_credit FLOAT;
    v_cur_state_name VARCHAR;
    v_type_name VARCHAR;
    v_cur_tax_included BOOLEAN;
    v_new_tax_included BOOLEAN;
    v_tax_included_changed BOOLEAN := FALSE;
    rec_line RECORD;
    v_statement_id INT;
    v_cur_shift_id INT;
    v_cur_browser_id INT;
    v_cur_fuel_invoice_type_id INT;
    v_eff_shift_id INT;
    v_eff_browser_id INT;
    v_eff_fuel_invoice_type_id INT;
    v_is_debit_invoice BOOLEAN := FALSE;
    v_has_nozzle_line BOOLEAN := FALSE;
    v_acting_user_id INT := COALESCE((local_result->>'acting_user_id')::INT, (local_result->>'user_id')::INT, v_filler_id);
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_must_be_member BOOLEAN;
    v_member_err TEXT;
BEGIN
    IF v_accounting_origin = 'admin' THEN
        v_industry_id := NULL;
    END IF;
    IF v_invoice_type_str IS NOT NULL THEN
        SELECT id INTO v_fuel_invoice_type_id
        FROM account_move_fuel_invoice_type_master
        WHERE LOWER(TRIM(code)) = LOWER(v_invoice_type_str) LIMIT 1;

        IF v_fuel_invoice_type_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid fuel invoice type: ' || v_invoice_type_str);
            RETURN;
        END IF;
    ELSIF (local_result->>'fuel_invoice_type_id') IS NOT NULL AND (local_result->>'fuel_invoice_type_id')::INT IS NOT NULL THEN
        v_fuel_invoice_type_id := (local_result->>'fuel_invoice_type_id')::INT;
    END IF;
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    IF v_payment_term_id IS NOT NULL THEN
        IF v_accounting_origin = 'admin' AND NOT EXISTS (
            SELECT 1
            FROM account_payment_term
            WHERE id = v_payment_term_id
              AND is_template IS FALSE
              AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment term for admin invoice.');
            RETURN;
        ELSIF v_accounting_origin = 'client' AND NOT EXISTS (
            SELECT 1
            FROM account_payment_term
            WHERE id = v_payment_term_id
              AND is_template IS FALSE
              AND industry_id = v_industry_id
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment term for client invoice.');
            RETURN;
        END IF;
    END IF;

    IF (local_result ? 'payment_term_id') OR (local_result ? 'move_date') THEN
        SELECT COALESCE(v_move_date, m.move_date) + apt.days
        INTO v_due_date
        FROM account_move m
        JOIN account_payment_term apt
          ON apt.id = CASE
                        WHEN local_result ? 'payment_term_id' THEN v_payment_term_id
                        ELSE m.payment_term_id
                     END
        WHERE m.id = v_id;
    END IF;

    SELECT ams.name, amt.name, m.tax_included, m.statement_id, m.shift_id, m.browser_id, m.fuel_invoice_type_id
    INTO v_cur_state_name, v_type_name, v_cur_tax_included, v_statement_id, v_cur_shift_id, v_cur_browser_id, v_cur_fuel_invoice_type_id
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.id = v_id;

    IF v_cur_tax_included IS NULL AND NOT EXISTS (SELECT 1 FROM account_move WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Statement lock check (allow in draft; block if linked to in_review/reviewed/submitted/paid, or if period is in_review)
    DECLARE
        v_locked_stmt RECORD;
    BEGIN
        -- 1. Check if invoice or any of its lines are linked to a statement in in_review, reviewed, submitted, or paid
        SELECT ts.id, ts.name, sm.code AS status, sm.name AS status_name
        INTO v_locked_stmt
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE ts.id IN (
            SELECT COALESCE(aml.tax_statement_id, m.tax_statement_id, m.statement_id)
            FROM account_move m
            LEFT JOIN account_move_line aml ON aml.move_id = m.id
            WHERE m.id = v_id
        )
        AND LOWER(TRIM(sm.code)) IN ('in_review', 'reviewed', 'submitted', 'paid')
        LIMIT 1;

        IF v_locked_stmt.id IS NOT NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot update invoice because it is locked in ' ||
                           COALESCE(v_locked_stmt.status_name, v_locked_stmt.status) ||
                           ' Tax Statement (' || COALESCE(v_locked_stmt.name, '#' || v_locked_stmt.id::TEXT) || ').'
            );
            RETURN;
        END IF;

        -- 2. Even if not yet stamped, check if the invoice falls into an active Tax Statement that is currently In Review
        SELECT ts.id, ts.name, ts.from_date, ts.to_date, sm.code AS status
        INTO v_locked_stmt
        FROM account_move m
        JOIN tax_statement ts ON (
            ts.industry_id = m.industry_id
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = m.industry_id
                )
            )
        )
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE m.id = v_id
          AND m.move_date BETWEEN ts.from_date AND ts.to_date
          AND LOWER(TRIM(sm.code)) = 'in_review'
        LIMIT 1;

        IF v_locked_stmt.id IS NOT NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot update invoice because Tax Statement (' ||
                           COALESCE(v_locked_stmt.name, '#' || v_locked_stmt.id::TEXT) ||
                           ') for period (' || v_locked_stmt.from_date::TEXT || ' to ' || v_locked_stmt.to_date::TEXT ||
                           ') is currently In Review. No edits allowed during review.'
            );
            RETURN;
        END IF;
    END;

    IF (local_result->'tax_included') IS NOT NULL THEN
        v_new_tax_included := (local_result->>'tax_included')::BOOLEAN;
        IF v_new_tax_included IS DISTINCT FROM v_cur_tax_included THEN
            v_tax_included_changed := TRUE;
            IF LOWER(TRIM(COALESCE(v_cur_state_name, ''))) != 'draft' THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax mode can only be modified in draft state.');
                RETURN;
            END IF;
        END IF;
    ELSE
        v_new_tax_included := COALESCE(v_cur_tax_included, TRUE);
    END IF;

    IF v_type_str IS NOT NULL THEN
        SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = LOWER(v_type_str) LIMIT 1;
        IF v_type_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account move type: ' || v_type_str);
            RETURN;
        END IF;
    END IF;

    v_eff_shift_id := CASE WHEN v_shift_id = 0 THEN NULL WHEN v_shift_id IS NOT NULL THEN v_shift_id ELSE v_cur_shift_id END;
    v_eff_browser_id := CASE WHEN v_browser_id = 0 THEN NULL WHEN v_browser_id IS NOT NULL THEN v_browser_id ELSE v_cur_browser_id END;
    v_eff_fuel_invoice_type_id := CASE WHEN v_fuel_invoice_type_id = 0 THEN NULL WHEN v_fuel_invoice_type_id IS NOT NULL THEN v_fuel_invoice_type_id ELSE v_cur_fuel_invoice_type_id END;

    IF v_eff_fuel_invoice_type_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1
            FROM account_move_fuel_invoice_type_master fit
            WHERE fit.id = v_eff_fuel_invoice_type_id
              AND (LOWER(TRIM(COALESCE(fit.code, ''))) = 'debit_bill' OR LOWER(TRIM(COALESCE(fit.name, ''))) ILIKE '%debit%')
        )
        INTO v_is_debit_invoice;
    ELSIF v_invoice_type_str IS NOT NULL AND v_invoice_type_str ILIKE '%debit%' THEN
        v_is_debit_invoice := TRUE;
    END IF;

    IF v_lines IS NOT NULL AND jsonb_typeof(v_lines) = 'array' THEN
        SELECT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_lines) el
            WHERE NULLIF((el->>'nozzle_id')::INT, 0) IS NOT NULL
        )
        INTO v_has_nozzle_line;
    ELSE
        SELECT EXISTS (
            SELECT 1
            FROM account_move_line aml
            WHERE aml.move_id = v_id
              AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
              AND aml.nozzle_id IS NOT NULL
        )
        INTO v_has_nozzle_line;
    END IF;

    -- shift validation block omitted (not applicable in Industry ERP)

    DECLARE
        v_abort_result JSONB;
    BEGIN
        UPDATE account_move
        SET type_id = COALESCE(v_type_id, type_id),
            subscription_id = CASE WHEN v_subscription_id = 0 THEN NULL WHEN v_subscription_id IS NOT NULL THEN v_subscription_id ELSE subscription_id END,
            payment_term_id = CASE WHEN local_result ? 'payment_term_id' THEN v_payment_term_id ELSE payment_term_id END,
            due_date = CASE WHEN (local_result ? 'payment_term_id') OR (local_result ? 'move_date') THEN v_due_date ELSE due_date END,
            move_date = COALESCE(v_move_date, move_date),
            shift_id = CASE WHEN v_shift_id = 0 THEN NULL WHEN v_shift_id IS NOT NULL THEN v_shift_id ELSE shift_id END,
            payment_history_id = CASE WHEN v_payment_history_id = 0 THEN NULL WHEN v_payment_history_id IS NOT NULL THEN v_payment_history_id ELSE payment_history_id END,
            vehicle_id = CASE WHEN v_vehicle_id = 0 THEN NULL WHEN v_vehicle_id IS NOT NULL THEN v_vehicle_id ELSE vehicle_id END,
            industry_id = CASE WHEN v_industry_id = 0 THEN NULL WHEN v_industry_id IS NOT NULL THEN v_industry_id ELSE industry_id END,
            browser_id = CASE WHEN v_browser_id = 0 THEN NULL WHEN v_browser_id IS NOT NULL THEN v_browser_id ELSE browser_id END,
            browser_day_id = CASE WHEN v_browser_day_id = 0 THEN NULL WHEN v_browser_day_id IS NOT NULL THEN v_browser_day_id ELSE browser_day_id END,
            daily_operation_id = CASE WHEN v_daily_operation_id = 0 THEN NULL WHEN v_daily_operation_id IS NOT NULL THEN v_daily_operation_id ELSE daily_operation_id END,
            fuel_invoice_type_id = CASE WHEN v_fuel_invoice_type_id = 0 THEN NULL WHEN ((local_result->'invoice_type') IS NOT NULL OR (local_result->'fuel_invoice_type_id') IS NOT NULL) THEN v_fuel_invoice_type_id ELSE fuel_invoice_type_id END,
            filler_id = CASE WHEN v_filler_id = 0 THEN NULL WHEN v_filler_id IS NOT NULL THEN v_filler_id ELSE filler_id END,
            mobile_user_id = CASE WHEN v_mobile_user_id = 0 THEN NULL WHEN v_mobile_user_id IS NOT NULL THEN v_mobile_user_id ELSE mobile_user_id END,
            tax_included = v_new_tax_included
        WHERE id = v_id;

        -- Update lines if provided
        IF v_lines IS NOT NULL THEN
            DELETE FROM account_tax_rel WHERE move_line_id IN (SELECT id FROM account_move_line WHERE move_id = v_id);
            DELETE FROM account_move_line WHERE move_id = v_id;

            IF jsonb_array_length(v_lines) > 0 THEN
                FOR l_elem IN SELECT * FROM jsonb_array_elements(v_lines)
                LOOP
                    l_product_id := (l_elem->>'product_id')::INT;
                    l_nozzle_id := (l_elem->>'nozzle_id')::INT;
                    l_account_id := (l_elem->>'account_id')::INT;
                    l_debit := COALESCE((l_elem->>'debit')::FLOAT, 0.0);
                    l_credit := COALESCE((l_elem->>'credit')::FLOAT, 0.0);
                    l_quantity := COALESCE((l_elem->>'quantity')::FLOAT, 1.0);
                    l_price := COALESCE((l_elem->>'price')::FLOAT, 0.0);

                    IF l_account_id IS NOT NULL AND l_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = l_account_id) THEN
                        v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id: ' || l_account_id::TEXT);
                        RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                    END IF;

                    l_tax_pct := 0.0;
                    l_tax_min_unit := 0.0;

                    IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                        SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0)
                        INTO l_tax_pct, l_tax_min_unit
                        FROM account_tax
                        WHERE id IN (
                            SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT
                        );
                    ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                        SELECT COALESCE(percentage, 0.0), COALESCE(min_unit_tax, 0.0) INTO l_tax_pct, l_tax_min_unit FROM account_tax WHERE id = (l_elem->>'tax_id')::INT;
                    END IF;

                    IF v_new_tax_included THEN
                        l_subtotal := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                        t_p_tax := l_subtotal - ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                        t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                        IF t_p_tax > t_m_tax THEN
                            l_tax_amt := t_p_tax;
                        ELSE
                            l_tax_amt := t_m_tax;
                        END IF;
                        l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
                    ELSE
                        l_untaxed := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                        t_p_tax := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                        t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                        IF t_p_tax > t_m_tax THEN
                            l_tax_amt := t_p_tax;
                        ELSE
                            l_tax_amt := t_m_tax;
                        END IF;
                        l_subtotal := ROUND((l_untaxed + l_tax_amt)::numeric, 2)::FLOAT;
                    END IF;

                    INSERT INTO account_move_line (
                        move_id,
                        product_id,
                        nozzle_id,
                        account_id,
                        debit,
                        credit,
                        balance,
                        quantity,
                        price,
                        untaxed_amount,
                        tax_amount,
                        subtotal,
                        line_type,
                        exclude_from_invoice_tab
                    ) VALUES (
                        v_id,
                        l_product_id,
                        l_nozzle_id,
                        l_account_id,
                        l_debit,
                        l_credit,
                        ROUND((l_debit - l_credit)::numeric, 2),
                        l_quantity,
                        l_price,
                        l_untaxed,
                        l_tax_amt,
                        l_subtotal,
                        'product',
                        FALSE
                    ) RETURNING id INTO new_line_id;

                    -- Insert into account_tax_rel
                    IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                        INSERT INTO account_tax_rel (tax_id, move_line_id)
                        SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT, new_line_id;
                    ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                        INSERT INTO account_tax_rel (tax_id, move_line_id)
                        VALUES ((l_elem->>'tax_id')::INT, new_line_id);
                    END IF;
                END LOOP;
            END IF;
        ELSIF v_tax_included_changed THEN
            FOR rec_line IN SELECT id, quantity, price FROM account_move_line WHERE move_id = v_id AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
            LOOP
                l_tax_pct := 0.0;
                l_tax_min_unit := 0.0;
                SELECT COALESCE(SUM(at.percentage), 0.0), COALESCE(SUM(at.min_unit_tax), 0.0)
                INTO l_tax_pct, l_tax_min_unit
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                WHERE rel.move_line_id = rec_line.id;

                l_quantity := COALESCE(rec_line.quantity, 1.0);
                l_price := COALESCE(rec_line.price, 0.0);

                IF v_new_tax_included THEN
                    l_subtotal := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := l_subtotal - ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
                ELSE
                    l_untaxed := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_subtotal := ROUND((l_untaxed + l_tax_amt)::numeric, 2)::FLOAT;
                END IF;

                UPDATE account_move_line
                SET untaxed_amount = l_untaxed,
                    tax_amount = l_tax_amt,
                    subtotal = l_subtotal
                WHERE id = rec_line.id;
            END LOOP;
        END IF;

        -- Re-generate draft accounting journal items if invoice/bill/refund is draft
        IF LOWER(TRIM(COALESCE(v_type_name, 'invoice'))) IN ('invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'out_invoice', 'out_refund', 'credit_note', 'credit note') AND EXISTS (
            SELECT 1 FROM account_move m
            JOIN account_move_state ams ON ams.id = m.state_id
            WHERE m.id = v_id AND LOWER(TRIM(ams.name)) = 'draft'
        ) THEN
            DECLARE
                v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(v_id, v_journal_res);
                IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    -- Roll back header/line edits cleanly if journal regeneration fails
                    v_abort_result := v_journal_res;
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;
            END;
        END IF;

        -- Re-sync VAT Ledger if the move is confirmed
        IF EXISTS (
            SELECT 1 FROM account_move m
            JOIN account_move_state ams ON ams.id = m.state_id
            WHERE m.id = v_id AND LOWER(TRIM(ams.name)) = 'confirmed'
        ) THEN
            IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_vat_ledger_for_move') THEN
                CALL public.post_vat_ledger_for_move(v_id);
            END IF;
        END IF;
    EXCEPTION
        WHEN SQLSTATE 'P0001' THEN
            IF SQLERRM = '__ABORT_MOVE_TX__' AND v_abort_result IS NOT NULL THEN
                result := v_abort_result;
                RETURN;
            END IF;
            RAISE;
    END;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Invoice updated successfully.');
END;
$BODY$;


----------------------------- 5b. Update Account Move V2 (UPSERT with Line ID & Debit Transaction Sync) ----------------------------
DROP PROCEDURE IF EXISTS public.update_account_move_v2;
CREATE OR REPLACE PROCEDURE public.update_account_move_v2(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_accounting_origin VARCHAR := LOWER(TRIM(COALESCE(local_result->>'accounting_origin', '')));
    v_type_str VARCHAR := NULLIF(TRIM((local_result->>'type')::VARCHAR), '');
    v_type_id INT := (local_result->>'type_id')::INT;
    v_id INT := COALESCE((local_result->>'id')::INT, (local_result->>'rec_id')::INT);
    v_subscription_id INT := (local_result->>'subscription_id')::INT;
    v_move_date DATE := (local_result->>'move_date')::DATE;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_payment_history_id INT := (local_result->>'payment_history_id')::INT;
    v_vehicle_id INT := (local_result->>'vehicle_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_browser_id INT := (local_result->>'browser_id')::INT;
    v_browser_day_id INT := (local_result->>'browser_day_id')::INT;
    v_daily_operation_id INT := (local_result->>'daily_operation_id')::INT;
    v_invoice_type_str VARCHAR := NULLIF(TRIM((local_result->>'invoice_type')::VARCHAR), '');
    v_fuel_invoice_type_id INT := (local_result->>'fuel_invoice_type_id')::INT;
    v_filler_id INT := (local_result->>'filler_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_lines JSONB := (local_result->'lines')::JSONB;
    v_payments JSONB := (local_result->'payments')::JSONB;

    l_elem JSONB;
    l_line_id INT;
    l_product_id INT;
    l_nozzle_id INT;
    l_quantity FLOAT;
    l_price FLOAT;
    l_tax_pct FLOAT;
    l_untaxed FLOAT;
    l_tax_amt FLOAT;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;
    l_subtotal FLOAT;
    l_account_id INT;
    l_debit FLOAT;
    l_credit FLOAT;

    old_nozzle_id INT;
    old_product_id INT;
    old_quantity FLOAT;
    old_subtotal FLOAT;
    quantity_diff FLOAT;
    v_eff_nozzle_id INT;
    v_temp_sale_id INT;

    new_line_id INT;
    payload_line_ids INT[];
    removed_line RECORD;
    v_debit_type_id INT;
    v_target_shift_id INT;
    v_old_target_shift_id INT;
    v_eff_shift_id INT;
    v_eff_browser_id INT;
    v_out_type_id INT;
    v_pp_is_fuel BOOLEAN;
    v_pp_is_service BOOLEAN;

    v_cur_state_name VARCHAR;
    v_type_name VARCHAR;
    v_cur_tax_included BOOLEAN;
    v_new_tax_included BOOLEAN;
    v_statement_id INT;
    v_cur_shift_id INT;
    v_cur_browser_id INT;
    v_cur_fuel_invoice_type_id INT;
    v_eff_fuel_invoice_type_id INT;
    v_is_draft BOOLEAN := TRUE;
    v_is_debit_invoice BOOLEAN := FALSE;
    v_has_nozzle_line BOOLEAN := FALSE;
    v_legacy_tx RECORD;
    v_acting_user_id INT := COALESCE((local_result->>'acting_user_id')::INT, (local_result->>'user_id')::INT, v_filler_id);
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_must_be_member BOOLEAN;
    v_member_err TEXT;
BEGIN

    IF v_accounting_origin = 'admin' THEN
        v_industry_id := NULL;
    END IF;

    -- Admin accounts must not be assigned as fillers for invoice updates.
    IF EXISTS (
        SELECT 1
        FROM mobile_users mu
        JOIN user_type ut ON ut.id = mu.type_id
        WHERE mu.id = v_filler_id
        AND LOWER(ut.name) = 'admin'
    ) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'An admin user cannot be assigned as the filler for an invoice.'
        );
        RETURN;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID (id) is required.');
        RETURN;
    END IF;

    -- Resolve debit type id
    SELECT id INTO v_debit_type_id
    FROM fuel_shift_transaction_type_master
    WHERE LOWER(code) = 'debit' LIMIT 1;

    SELECT ams.name, amt.name, m.tax_included, m.statement_id, m.shift_id, m.browser_id, m.fuel_invoice_type_id
    INTO v_cur_state_name, v_type_name, v_cur_tax_included, v_statement_id, v_cur_shift_id, v_cur_browser_id, v_cur_fuel_invoice_type_id
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.id = v_id;

    IF v_cur_tax_included IS NULL AND NOT EXISTS (SELECT 1 FROM account_move WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Statement lock check (allow in draft; block if linked to in_review/reviewed/submitted/paid, or if period is in_review)
    DECLARE
        v_locked_stmt RECORD;
    BEGIN
        -- 1. Check if invoice or any of its lines are linked to a statement in in_review, reviewed, submitted, or paid
        SELECT ts.id, ts.name, sm.code AS status, sm.name AS status_name
        INTO v_locked_stmt
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE ts.id IN (
            SELECT COALESCE(aml.tax_statement_id, m.tax_statement_id, m.statement_id)
            FROM account_move m
            LEFT JOIN account_move_line aml ON aml.move_id = m.id
            WHERE m.id = v_id
        )
        AND LOWER(TRIM(sm.code)) IN ('in_review', 'reviewed', 'submitted', 'paid')
        LIMIT 1;

        IF v_locked_stmt.id IS NOT NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot update invoice because it is locked in ' ||
                           COALESCE(v_locked_stmt.status_name, v_locked_stmt.status) ||
                           ' Tax Statement (' || COALESCE(v_locked_stmt.name, '#' || v_locked_stmt.id::TEXT) || ').'
            );
            RETURN;
        END IF;

        -- 2. Even if not yet stamped, check if the invoice falls into an active Tax Statement that is currently In Review
        SELECT ts.id, ts.name, ts.from_date, ts.to_date, sm.code AS status
        INTO v_locked_stmt
        FROM account_move m
        JOIN tax_statement ts ON (
            ts.industry_id = m.industry_id
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = m.industry_id
                )
            )
        )
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE m.id = v_id
          AND m.move_date BETWEEN ts.from_date AND ts.to_date
          AND LOWER(TRIM(sm.code)) = 'in_review'
        LIMIT 1;

        IF v_locked_stmt.id IS NOT NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot update invoice because Tax Statement (' ||
                           COALESCE(v_locked_stmt.name, '#' || v_locked_stmt.id::TEXT) ||
                           ') for period (' || v_locked_stmt.from_date::TEXT || ' to ' || v_locked_stmt.to_date::TEXT ||
                           ') is currently In Review. No edits allowed during review.'
            );
            RETURN;
        END IF;
    END;

    IF (local_result->'tax_included') IS NOT NULL THEN
        v_new_tax_included := (local_result->>'tax_included')::BOOLEAN;
    ELSE
        v_new_tax_included := COALESCE(v_cur_tax_included, TRUE);
    END IF;

    IF v_type_str IS NOT NULL THEN
        SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = LOWER(v_type_str) LIMIT 1;
    END IF;

    SELECT id INTO v_out_type_id FROM industry_product_stock_transaction_type_master WHERE LOWER(code) = 'out' LIMIT 1;

    IF v_invoice_type_str IS NOT NULL AND v_fuel_invoice_type_id IS NULL THEN
        SELECT id INTO v_fuel_invoice_type_id
        FROM account_move_fuel_invoice_type_master
        WHERE LOWER(TRIM(code)) = LOWER(v_invoice_type_str)
        LIMIT 1;
    END IF;

    v_eff_shift_id := CASE WHEN v_shift_id = 0 THEN NULL WHEN v_shift_id IS NOT NULL THEN v_shift_id ELSE v_cur_shift_id END;
    v_eff_browser_id := CASE WHEN v_browser_id = 0 THEN NULL WHEN v_browser_id IS NOT NULL THEN v_browser_id ELSE v_cur_browser_id END;
    v_eff_fuel_invoice_type_id := CASE WHEN v_fuel_invoice_type_id = 0 THEN NULL WHEN v_fuel_invoice_type_id IS NOT NULL THEN v_fuel_invoice_type_id ELSE v_cur_fuel_invoice_type_id END;
    v_is_draft := (LOWER(TRIM(COALESCE(v_cur_state_name, 'draft'))) = 'draft');

    IF v_eff_fuel_invoice_type_id IS NOT NULL THEN
        SELECT EXISTS (
            SELECT 1
            FROM account_move_fuel_invoice_type_master fit
            WHERE fit.id = v_eff_fuel_invoice_type_id
              AND (LOWER(TRIM(COALESCE(fit.code, ''))) = 'debit_bill' OR LOWER(TRIM(COALESCE(fit.name, ''))) ILIKE '%debit%')
        )
        INTO v_is_debit_invoice;
    ELSIF v_invoice_type_str IS NOT NULL AND v_invoice_type_str ILIKE '%debit%' THEN
        v_is_debit_invoice := TRUE;
    END IF;

    IF v_lines IS NOT NULL AND jsonb_typeof(v_lines) = 'array' THEN
        SELECT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_lines) el
            WHERE NULLIF((el->>'nozzle_id')::INT, 0) IS NOT NULL
        )
        INTO v_has_nozzle_line;
    ELSE
        SELECT EXISTS (
            SELECT 1
            FROM account_move_line aml
            WHERE aml.move_id = v_id
              AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
              AND aml.nozzle_id IS NOT NULL
        )
        INTO v_has_nozzle_line;
    END IF;

    IF v_eff_browser_id IS NULL
       AND NOT EXISTS (
           SELECT 1
           FROM fuel_shift_transaction fst
           JOIN account_move_line aml ON aml.id = fst.account_move_line_id
           LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
           WHERE aml.move_id = v_id
             AND LOWER(TRIM(COALESCE(tm.code, ''))) <> 'debit'
       )
       AND (v_has_nozzle_line OR (v_eff_shift_id IS NOT NULL AND v_is_debit_invoice))
    THEN
        IF v_eff_shift_id IS NOT NULL THEN
            DECLARE
                v_err_state_name VARCHAR;
            BEGIN
                SELECT LOWER(TRIM(sm.name)) INTO v_err_state_name
                FROM fuel_shift fs
                JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                WHERE fs.id = v_eff_shift_id;

                IF v_err_state_name IS NULL OR v_err_state_name <> 'in progress' THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be updated because the shift is not in progress.');
                    RETURN;
                END IF;

                v_must_be_member := COALESCE(
                    (local_result->>'must_be_shift_member')::BOOLEAN,
                    public._resolve_user_must_be_shift_member(v_acting_user_id, COALESCE(v_industry_id, (SELECT industry_id FROM account_move WHERE id = v_id)), 'client_debit_invoice_must_be_shift_member')
                );
                v_member_err := public._validate_user_shift_membership(v_acting_user_id, v_eff_shift_id, v_must_be_member, v_is_super_user);
                IF v_member_err IS NOT NULL THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', v_member_err);
                    RETURN;
                END IF;
            END;
        END IF;
    END IF;

    DECLARE
        v_abort_result JSONB;
    BEGIN
        -- 1. Update Header
        UPDATE account_move
        SET type_id = COALESCE(v_type_id, type_id),
            subscription_id = CASE WHEN v_subscription_id = 0 THEN NULL WHEN v_subscription_id IS NOT NULL THEN v_subscription_id ELSE subscription_id END,
            move_date = COALESCE(v_move_date, move_date),
            shift_id = CASE WHEN v_shift_id = 0 THEN NULL WHEN v_shift_id IS NOT NULL THEN v_shift_id ELSE shift_id END,
            payment_history_id = CASE WHEN v_payment_history_id = 0 THEN NULL WHEN v_payment_history_id IS NOT NULL THEN v_payment_history_id ELSE payment_history_id END,
            vehicle_id = CASE WHEN v_vehicle_id = 0 THEN NULL WHEN v_vehicle_id IS NOT NULL THEN v_vehicle_id ELSE vehicle_id END,
            industry_id = CASE WHEN v_industry_id = 0 THEN NULL WHEN v_industry_id IS NOT NULL THEN v_industry_id ELSE industry_id END,
            browser_id = CASE WHEN v_browser_id = 0 THEN NULL WHEN v_browser_id IS NOT NULL THEN v_browser_id ELSE browser_id END,
            browser_day_id = CASE WHEN v_browser_day_id = 0 THEN NULL WHEN v_browser_day_id IS NOT NULL THEN v_browser_day_id ELSE browser_day_id END,
            daily_operation_id = CASE WHEN v_daily_operation_id = 0 THEN NULL WHEN v_daily_operation_id IS NOT NULL THEN v_daily_operation_id ELSE daily_operation_id END,
            fuel_invoice_type_id = CASE WHEN v_fuel_invoice_type_id = 0 THEN NULL WHEN v_fuel_invoice_type_id IS NOT NULL THEN v_fuel_invoice_type_id ELSE fuel_invoice_type_id END,
            filler_id = CASE WHEN v_filler_id = 0 THEN NULL WHEN v_filler_id IS NOT NULL THEN v_filler_id ELSE filler_id END,
            mobile_user_id = CASE WHEN v_mobile_user_id = 0 THEN NULL WHEN v_mobile_user_id IS NOT NULL THEN v_mobile_user_id ELSE mobile_user_id END,
            tax_included = v_new_tax_included
        WHERE id = v_id;

        -- 2. Line UPSERT Processing
        IF v_lines IS NOT NULL AND jsonb_array_length(v_lines) > 0 THEN
            payload_line_ids := ARRAY[]::INT[];

            FOR l_elem IN SELECT * FROM jsonb_array_elements(v_lines)
            LOOP
                l_line_id := (l_elem->>'id')::INT;
                l_product_id := (l_elem->>'product_id')::INT;
                l_nozzle_id := NULLIF((l_elem->>'nozzle_id')::INT, 0);
                l_account_id := (l_elem->>'account_id')::INT;
                l_debit := COALESCE((l_elem->>'debit')::FLOAT, 0.0);
                l_credit := COALESCE((l_elem->>'credit')::FLOAT, 0.0);
                l_quantity := COALESCE((l_elem->>'quantity')::FLOAT, 1.0);
                l_price := COALESCE((l_elem->>'price')::FLOAT, 0.0);

                IF l_account_id IS NOT NULL AND l_account_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = l_account_id) THEN
                    v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id: ' || l_account_id::TEXT);
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;

                l_tax_pct := 0.0;
                l_tax_min_unit := 0.0;
                IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                    SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0) INTO l_tax_pct, l_tax_min_unit FROM account_tax
                    WHERE id IN (SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT);
                ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                    SELECT COALESCE(percentage, 0.0), COALESCE(min_unit_tax, 0.0) INTO l_tax_pct, l_tax_min_unit FROM account_tax WHERE id = (l_elem->>'tax_id')::INT;
                END IF;

                IF v_new_tax_included THEN
                    l_subtotal := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := l_subtotal - ROUND((l_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
                ELSE
                    l_untaxed := ROUND((l_quantity * l_price)::numeric, 2)::FLOAT;
                    t_p_tax := ROUND((l_untaxed * (l_tax_pct / 100.0))::numeric, 2)::FLOAT;
                    t_m_tax := ROUND((l_quantity * l_tax_min_unit)::numeric, 2)::FLOAT;

                    IF t_p_tax > t_m_tax THEN
                        l_tax_amt := t_p_tax;
                    ELSE
                        l_tax_amt := t_m_tax;
                    END IF;
                    l_subtotal := ROUND((l_untaxed + l_tax_amt)::numeric, 2)::FLOAT;
                END IF;

                IF l_line_id IS NOT NULL AND EXISTS (SELECT 1 FROM account_move_line WHERE id = l_line_id AND move_id = v_id) THEN
                    -- UPDATE existing line
                    payload_line_ids := ARRAY_APPEND(payload_line_ids, l_line_id);

                    SELECT nozzle_id, product_id, quantity, subtotal
                    INTO old_nozzle_id, old_product_id, old_quantity, old_subtotal
                    FROM account_move_line WHERE id = l_line_id;

                    v_eff_nozzle_id := CASE WHEN (l_elem ? 'nozzle_id') THEN l_nozzle_id ELSE old_nozzle_id END;
                    l_product_id := COALESCE(l_product_id, old_product_id);

                    IF v_eff_nozzle_id IS NOT NULL AND v_eff_shift_id IS NOT NULL AND v_eff_nozzle_id IS DISTINCT FROM old_nozzle_id THEN
                        IF NOT public.is_nozzle_valid_for_shift(v_eff_shift_id, v_eff_nozzle_id) THEN
                            v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid nozzle. The nozzle is either actively locked in another shift or closed in this shift.');
                            RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                        END IF;
                    END IF;

                    UPDATE account_move_line
                    SET product_id = COALESCE(l_product_id, product_id),
                        nozzle_id = v_eff_nozzle_id,
                        account_id = CASE WHEN l_elem ? 'account_id' THEN (CASE WHEN l_account_id <= 0 THEN NULL ELSE l_account_id END) ELSE account_id END,
                        debit = CASE WHEN l_elem ? 'debit' THEN l_debit ELSE debit END,
                        credit = CASE WHEN l_elem ? 'credit' THEN l_credit ELSE credit END,
                        quantity = COALESCE(l_quantity, quantity),
                        price = COALESCE(l_price, price),
                        untaxed_amount = l_untaxed,
                        tax_amount = l_tax_amt,
                        subtotal = l_subtotal
                    WHERE id = l_line_id;

                    -- Update taxes
                    DELETE FROM account_tax_rel WHERE move_line_id = l_line_id;
                    IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                        INSERT INTO account_tax_rel (tax_id, move_line_id)
                        SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT, l_line_id;
                    ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                        INSERT INTO account_tax_rel (tax_id, move_line_id)
                        VALUES ((l_elem->>'tax_id')::INT, l_line_id);
                    END IF;

                    quantity_diff := l_quantity - COALESCE(old_quantity, 0.0);

                    IF v_is_draft THEN
                        -- Draft invoices do not mutate nozzle readings, tank/product stock, or shift transactions.
                        -- If any legacy draft line still carries pre-confirm shift rows, revert and remove them cleanly.
                        SELECT fst.id, fst.shift_id, fst.nozzle_id, fst.litres, LOWER(TRIM(COALESCE(tm.code, ''))) AS tx_type
                        INTO v_legacy_tx
                        FROM fuel_shift_transaction fst
                        LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
                        WHERE fst.account_move_line_id = l_line_id
                        LIMIT 1;

                        IF v_legacy_tx.id IS NOT NULL AND v_legacy_tx.tx_type = 'debit' THEN
                            IF v_eff_browser_id IS NULL AND v_legacy_tx.nozzle_id IS NOT NULL AND COALESCE(v_legacy_tx.litres, old_quantity, 0.0) > 0 THEN
                                v_old_target_shift_id := COALESCE(v_legacy_tx.shift_id, v_eff_shift_id);
                                IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                                    CALL public.update_nozzle_reading_helper(v_old_target_shift_id, v_legacy_tx.nozzle_id, 0.0, -COALESCE(v_legacy_tx.litres, old_quantity)::FLOAT, 0.0, 0.0);
                                END IF;
                                UPDATE industry_tank SET stock = stock + COALESCE(v_legacy_tx.litres, old_quantity) WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = v_legacy_tx.nozzle_id LIMIT 1);
                            END IF;
                            DELETE FROM fuel_shift_transaction WHERE id = v_legacy_tx.id;
                        END IF;

                        IF EXISTS (SELECT 1 FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id) THEN
                            PERFORM set_config('app.audit_skip', 'true', true);
                            UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + COALESCE(old_quantity, 0.0) WHERE id = old_product_id;
                            PERFORM set_config('app.audit_skip', 'false', true);
                            DELETE FROM industry_product_stock WHERE sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id);
                            DELETE FROM fuel_shift_product_sale_payment_history WHERE product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id);
                            DELETE FROM fuel_shift_product_sale_tax_rel WHERE fuel_shift_product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id);
                            DELETE FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id;
                        END IF;
                    ELSE
                    -- Sync nozzle readings, tank stock, and linked shift records only for non-browser invoices
                    IF v_eff_browser_id IS NULL THEN
                        IF old_nozzle_id IS DISTINCT FROM v_eff_nozzle_id THEN
                            IF old_nozzle_id IS NOT NULL AND COALESCE(old_quantity, 0.0) > 0 THEN
                                v_old_target_shift_id := v_eff_shift_id;
                                IF v_old_target_shift_id IS NULL THEN
                                    SELECT shift_id INTO v_old_target_shift_id FROM fuel_shift_transaction WHERE account_move_line_id = l_line_id LIMIT 1;
                                END IF;
                                IF v_old_target_shift_id IS NULL THEN
                                    SELECT shift_id INTO v_old_target_shift_id FROM fuel_shift_nozzle WHERE nozzle_id = old_nozzle_id ORDER BY id DESC LIMIT 1;
                                END IF;
                                IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                                    CALL public.update_nozzle_reading_helper(v_old_target_shift_id, old_nozzle_id, 0.0, -old_quantity::FLOAT, 0.0, 0.0);
                                END IF;
                                UPDATE industry_tank SET stock = stock + old_quantity WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = old_nozzle_id LIMIT 1);
                            END IF;

                            IF v_eff_nozzle_id IS NOT NULL AND l_quantity > 0 THEN
                                v_target_shift_id := v_eff_shift_id;
                                IF v_target_shift_id IS NULL THEN
                                    SELECT shift_id INTO v_target_shift_id FROM fuel_shift_nozzle WHERE nozzle_id = v_eff_nozzle_id ORDER BY id DESC LIMIT 1;
                                END IF;
                                IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                                    CALL public.update_nozzle_reading_helper(v_target_shift_id, v_eff_nozzle_id, 0.0, l_quantity::FLOAT, 0.0, 0.0);
                                END IF;
                                UPDATE industry_tank SET stock = stock - l_quantity WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = v_eff_nozzle_id LIMIT 1);
                            END IF;
                        ELSIF v_eff_nozzle_id IS NOT NULL AND quantity_diff != 0 THEN
                            v_target_shift_id := v_eff_shift_id;
                            IF v_target_shift_id IS NULL THEN
                                SELECT shift_id INTO v_target_shift_id FROM fuel_shift_transaction WHERE account_move_line_id = l_line_id LIMIT 1;
                            END IF;
                            IF v_target_shift_id IS NULL THEN
                                SELECT shift_id INTO v_target_shift_id FROM fuel_shift_nozzle WHERE nozzle_id = v_eff_nozzle_id ORDER BY id DESC LIMIT 1;
                            END IF;
                            IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                                CALL public.update_nozzle_reading_helper(v_target_shift_id, v_eff_nozzle_id, 0.0, quantity_diff::FLOAT, 0.0, 0.0);
                            END IF;
                            UPDATE industry_tank SET stock = stock - quantity_diff WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = v_eff_nozzle_id LIMIT 1);
                        END IF;

                    -- Sync linked debit fuel_shift_transaction ONLY for nozzle fuel lines
                    IF v_eff_nozzle_id IS NOT NULL AND l_quantity > 0 THEN
                        v_target_shift_id := COALESCE(
                            v_eff_shift_id,
                            (SELECT shift_id FROM fuel_shift_transaction WHERE account_move_line_id = l_line_id LIMIT 1),
                            (SELECT shift_id FROM fuel_shift_nozzle WHERE nozzle_id = v_eff_nozzle_id ORDER BY id DESC LIMIT 1)
                        );
                        IF EXISTS (SELECT 1 FROM fuel_shift_transaction WHERE account_move_line_id = l_line_id) THEN
                            UPDATE fuel_shift_transaction
                            SET shift_id = COALESCE(v_target_shift_id, shift_id),
                                nozzle_id = v_eff_nozzle_id,
                                fs_machine_point_id = (SELECT fs_machine_point_id FROM machine_nozzle WHERE id = v_eff_nozzle_id LIMIT 1),
                                fuel_type_id = COALESCE(l_product_id, fuel_type_id),
                                litres = l_quantity,
                                amount = l_subtotal,
                                customer_id = COALESCE(v_mobile_user_id, customer_id),
                                filler_id = COALESCE(v_filler_id, filler_id)
                            WHERE account_move_line_id = l_line_id;
                        ELSE
                            INSERT INTO fuel_shift_transaction (
                                shift_id,
                                type_id,
                                nozzle_id,
                                fs_machine_point_id,
                                fuel_type_id,
                                litres,
                                amount,
                                filler_id,
                                customer_id,
                                account_move_line_id,
                                transaction_time
                            ) VALUES (
                                v_target_shift_id,
                                v_debit_type_id,
                                v_eff_nozzle_id,
                                (SELECT fs_machine_point_id FROM machine_nozzle WHERE id = v_eff_nozzle_id LIMIT 1),
                                l_product_id,
                                l_quantity,
                                l_subtotal,
                                v_filler_id,
                                v_mobile_user_id,
                                l_line_id,
                                CURRENT_TIMESTAMP AT TIME ZONE 'UTC'
                            );
                        END IF;

                        -- If switched from non-fuel product sale to nozzle line, remove any ghost product sale and restore product stock
                        IF EXISTS (SELECT 1 FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id) THEN
                            PERFORM set_config('app.audit_skip', 'true', true);
                            UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + COALESCE(old_quantity, 0.0) WHERE id = old_product_id;
                            PERFORM set_config('app.audit_skip', 'false', true);
                            DELETE FROM industry_product_stock WHERE sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id);
                            DELETE FROM fuel_shift_product_sale_payment_history WHERE product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id);
                            DELETE FROM fuel_shift_product_sale_tax_rel WHERE fuel_shift_product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id);
                            DELETE FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id;
                        END IF;
                    ELSE
                        DELETE FROM fuel_shift_transaction WHERE account_move_line_id = l_line_id;

                        SELECT COALESCE(is_fuel, false), COALESCE(is_service_product, false) INTO v_pp_is_fuel, v_pp_is_service FROM product_product WHERE id = l_product_id LIMIT 1;
                        IF v_pp_is_fuel = false AND v_pp_is_service = false AND (v_invoice_type_str ILIKE '%debit%' OR (SELECT LOWER(name) FROM account_move_fuel_invoice_type_master WHERE id = v_eff_fuel_invoice_type_id) ILIKE '%debit%') THEN
                            IF EXISTS (SELECT 1 FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id) THEN
                                UPDATE fuel_shift_product_sale SET product_id = l_product_id, quantity = l_quantity, price_unit = l_price, type_id = v_debit_type_id WHERE account_move_line_id = l_line_id;
                                UPDATE industry_product_stock SET product_id = l_product_id, quantity = l_quantity, date = NOW() AT TIME ZONE 'UTC' WHERE sale_id = (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = l_line_id LIMIT 1);
                                IF old_product_id IS DISTINCT FROM l_product_id THEN
                                    PERFORM set_config('app.audit_skip', 'true', true);
                                    UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + COALESCE(old_quantity, 0.0) WHERE id = old_product_id;
                                    UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) - l_quantity WHERE id = l_product_id;
                                    PERFORM set_config('app.audit_skip', 'false', true);
                                ELSIF quantity_diff != 0 THEN
                                    PERFORM set_config('app.audit_skip', 'true', true);
                                    UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) - quantity_diff WHERE id = l_product_id;
                                    PERFORM set_config('app.audit_skip', 'false', true);
                                END IF;
                            ELSE
                                INSERT INTO fuel_shift_product_sale (shift_id, product_id, quantity, price_unit, filler_id, type_id, account_move_line_id)
                                VALUES (v_eff_shift_id, l_product_id, l_quantity, l_price, COALESCE(v_filler_id, v_mobile_user_id), v_debit_type_id, l_line_id) RETURNING id INTO v_temp_sale_id;
                                INSERT INTO industry_product_stock (sale_id, product_id, industry_id, date, transaction_type_id, quantity, reference)
                                VALUES (v_temp_sale_id, l_product_id, v_industry_id, NOW() AT TIME ZONE 'UTC', v_out_type_id, l_quantity, 'Debit Sale');
                                PERFORM set_config('app.audit_skip', 'true', true);
                                UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) - l_quantity WHERE id = l_product_id;
                                PERFORM set_config('app.audit_skip', 'false', true);
                            END IF;
                        END IF;
                    END IF;
                    END IF;
                    END IF;

                ELSE
                    -- INSERT new line
                    IF l_nozzle_id IS NOT NULL AND v_eff_browser_id IS NULL THEN
                        v_target_shift_id := v_eff_shift_id;
                        IF v_target_shift_id IS NULL THEN
                            SELECT fsn.shift_id INTO v_target_shift_id
                            FROM fuel_shift_nozzle fsn
                            JOIN fuel_shift fs ON fs.id = fsn.shift_id
                            JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                            WHERE fsn.nozzle_id = l_nozzle_id
                              AND LOWER(TRIM(sm.name)) = 'in progress'
                            ORDER BY fsn.id DESC LIMIT 1;

                            IF v_target_shift_id IS NULL THEN
                                v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be updated because the nozzle shift is not in progress.');
                                RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                            END IF;
                        END IF;

                        IF NOT public.is_nozzle_valid_for_shift(v_target_shift_id, l_nozzle_id) THEN
                            v_abort_result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid nozzle. The nozzle is either actively locked in another shift or closed in this shift.');
                            RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                        END IF;
                    END IF;

                    INSERT INTO account_move_line (
                        move_id, product_id, nozzle_id, account_id, debit, credit, balance, quantity, price, untaxed_amount, tax_amount, subtotal, line_type, exclude_from_invoice_tab
                    ) VALUES (
                        v_id, l_product_id, l_nozzle_id, l_account_id, l_debit, l_credit, ROUND((l_debit - l_credit)::numeric, 2), l_quantity, l_price, l_untaxed, l_tax_amt, l_subtotal, 'product', FALSE
                    ) RETURNING id INTO new_line_id;

                    payload_line_ids := ARRAY_APPEND(payload_line_ids, new_line_id);

                    IF (l_elem->'tax_ids') IS NOT NULL AND jsonb_typeof(l_elem->'tax_ids') = 'array' AND jsonb_array_length(l_elem->'tax_ids') > 0 THEN
                        INSERT INTO account_tax_rel (tax_id, move_line_id)
                        SELECT (jsonb_array_elements_text(l_elem->'tax_ids'))::INT, new_line_id;
                    ELSIF (l_elem->>'tax_id') IS NOT NULL AND (l_elem->>'tax_id')::INT IS NOT NULL THEN
                        INSERT INTO account_tax_rel (tax_id, move_line_id)
                        VALUES ((l_elem->>'tax_id')::INT, new_line_id);
                    END IF;

                    IF NOT v_is_draft AND v_eff_browser_id IS NULL THEN
                        IF l_nozzle_id IS NOT NULL AND l_quantity > 0 THEN
                            v_target_shift_id := v_eff_shift_id;
                            IF v_target_shift_id IS NULL THEN
                                SELECT shift_id INTO v_target_shift_id FROM fuel_shift_nozzle WHERE nozzle_id = l_nozzle_id ORDER BY id DESC LIMIT 1;
                            END IF;

                            INSERT INTO fuel_shift_transaction (
                                shift_id, type_id, nozzle_id, fs_machine_point_id, fuel_type_id, litres, amount, filler_id, customer_id, account_move_line_id, transaction_time
                            ) VALUES (
                                v_target_shift_id, v_debit_type_id, l_nozzle_id, (SELECT fs_machine_point_id FROM machine_nozzle WHERE id = l_nozzle_id LIMIT 1), l_product_id, l_quantity, l_subtotal, v_filler_id, v_mobile_user_id, new_line_id, CURRENT_TIMESTAMP AT TIME ZONE 'UTC'
                            );

                            IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                                CALL public.update_nozzle_reading_helper(v_target_shift_id, l_nozzle_id, 0.0, l_quantity::FLOAT, 0.0, 0.0);
                            END IF;

                            UPDATE industry_tank SET stock = stock - l_quantity WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = l_nozzle_id LIMIT 1);
                        ELSIF l_nozzle_id IS NULL AND l_quantity > 0 THEN
                            SELECT COALESCE(is_fuel, false), COALESCE(is_service_product, false) INTO v_pp_is_fuel, v_pp_is_service FROM product_product WHERE id = l_product_id LIMIT 1;
                            IF v_pp_is_fuel = false AND v_pp_is_service = false AND (v_invoice_type_str ILIKE '%debit%' OR (SELECT LOWER(name) FROM account_move_fuel_invoice_type_master WHERE id = v_eff_fuel_invoice_type_id) ILIKE '%debit%') THEN
                                INSERT INTO fuel_shift_product_sale (shift_id, product_id, quantity, price_unit, filler_id, type_id, account_move_line_id)
                                VALUES (v_eff_shift_id, l_product_id, l_quantity, l_price, COALESCE(v_filler_id, v_mobile_user_id), v_debit_type_id, new_line_id) RETURNING id INTO v_temp_sale_id;
                                INSERT INTO industry_product_stock (sale_id, product_id, industry_id, date, transaction_type_id, quantity, reference)
                                VALUES (v_temp_sale_id, l_product_id, v_industry_id, NOW() AT TIME ZONE 'UTC', v_out_type_id, l_quantity, 'Debit Sale');
                                PERFORM set_config('app.audit_skip', 'true', true);
                                UPDATE product_product SET industry_available_quantity = industry_available_quantity - l_quantity WHERE id = l_product_id;
                                PERFORM set_config('app.audit_skip', 'false', true);
                            END IF;
                        END IF;
                    END IF;
                END IF;
            END LOOP;

            -- 3. Delete omitted lines (commercial lines only)
            FOR removed_line IN SELECT id, nozzle_id, quantity FROM account_move_line WHERE move_id = v_id AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE AND NOT (id = ANY(payload_line_ids))
            LOOP
                IF v_eff_browser_id IS NULL AND removed_line.nozzle_id IS NOT NULL AND removed_line.quantity > 0 THEN
                    SELECT fst.id, fst.shift_id, fst.litres, LOWER(TRIM(COALESCE(tm.code, ''))) AS tx_type
                    INTO v_legacy_tx
                    FROM fuel_shift_transaction fst
                    LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
                    WHERE fst.account_move_line_id = removed_line.id
                    LIMIT 1;

                    IF (NOT v_is_draft) OR (v_legacy_tx.id IS NOT NULL AND v_legacy_tx.tx_type = 'debit') THEN
                        v_target_shift_id := COALESCE(v_legacy_tx.shift_id, v_eff_shift_id);
                        IF v_target_shift_id IS NULL THEN
                            SELECT shift_id INTO v_target_shift_id FROM fuel_shift_nozzle WHERE nozzle_id = removed_line.nozzle_id ORDER BY id DESC LIMIT 1;
                        END IF;
                        IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                            CALL public.update_nozzle_reading_helper(v_target_shift_id, removed_line.nozzle_id, 0.0, -COALESCE(v_legacy_tx.litres, removed_line.quantity)::FLOAT, 0.0, 0.0);
                        END IF;

                        UPDATE industry_tank SET stock = stock + COALESCE(v_legacy_tx.litres, removed_line.quantity) WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = removed_line.nozzle_id LIMIT 1);
                    END IF;
                ELSIF removed_line.nozzle_id IS NULL AND removed_line.quantity > 0 THEN
                    IF EXISTS (SELECT 1 FROM fuel_shift_product_sale WHERE account_move_line_id = removed_line.id) THEN
                        PERFORM set_config('app.audit_skip', 'true', true);
                        UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + removed_line.quantity WHERE id = (SELECT product_id FROM fuel_shift_product_sale WHERE account_move_line_id = removed_line.id LIMIT 1);
                        PERFORM set_config('app.audit_skip', 'false', true);
                        DELETE FROM industry_product_stock WHERE sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = removed_line.id);
                        DELETE FROM fuel_shift_product_sale_payment_history WHERE product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = removed_line.id);
                        DELETE FROM fuel_shift_product_sale_tax_rel WHERE fuel_shift_product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = removed_line.id);
                        DELETE FROM fuel_shift_product_sale WHERE account_move_line_id = removed_line.id;
                    END IF;
                END IF;

                DELETE FROM fuel_shift_transaction WHERE account_move_line_id = removed_line.id;
                DELETE FROM account_tax_rel WHERE move_line_id = removed_line.id;
                DELETE FROM account_move_line WHERE id = removed_line.id;
            END LOOP;
        END IF;

        -- 4. Re-calculate totals
        IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_account_move_totals_helper') THEN
            CALL public.update_account_move_totals_helper(v_id);
        END IF;

        -- Re-generate draft accounting journal items if invoice/bill/refund is draft
        IF LOWER(TRIM(COALESCE(v_type_name, 'invoice'))) IN ('invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'out_invoice', 'out_refund', 'credit_note', 'credit note') AND EXISTS (
            SELECT 1 FROM account_move m
            JOIN account_move_state ams ON ams.id = m.state_id
            WHERE m.id = v_id AND LOWER(TRIM(ams.name)) = 'draft'
        ) THEN
            DECLARE
                v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(v_id, v_journal_res);
                IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    -- Abort subtransaction so line/nozzle/tank/stock mutations roll back atomically
                    v_abort_result := v_journal_res;
                    RAISE EXCEPTION '__ABORT_MOVE_TX__' USING ERRCODE = 'P0001';
                END IF;
            END;
        END IF;

        -- Re-sync VAT Ledger if the move is confirmed
        IF EXISTS (
            SELECT 1 FROM account_move m
            JOIN account_move_state ams ON ams.id = m.state_id
            WHERE m.id = v_id AND LOWER(TRIM(ams.name)) = 'confirmed'
        ) THEN
            IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_vat_ledger_for_move') THEN
                CALL public.post_vat_ledger_for_move(v_id);
            END IF;
        END IF;
    EXCEPTION
        WHEN SQLSTATE 'P0001' THEN
            IF SQLERRM = '__ABORT_MOVE_TX__' AND v_abort_result IS NOT NULL THEN
                result := v_abort_result;
                RETURN;
            END IF;
            RAISE;
    END;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Invoice updated successfully (v2).');
END;
$BODY$;


-- 6. Delete Account Move
DROP PROCEDURE IF EXISTS public.delete_account_move;
CREATE OR REPLACE PROCEDURE public.delete_account_move(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_state_id INT;
    v_confirmed_state_id INT;
    v_state_name VARCHAR;
    v_name VARCHAR;
    v_statement_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    SELECT m.state_id, ams.name, m.name, m.statement_id
    INTO v_state_id, v_state_name, v_name, v_statement_id
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    WHERE m.id = v_id
      AND (v_industry_id IS NULL OR m.industry_id = v_industry_id);

    IF v_state_id IS NULL AND v_name IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Statement lock check (allow in draft; block if linked to in_review/reviewed/submitted/paid, or if period is in_review)
    DECLARE
        v_locked_stmt RECORD;
    BEGIN
        -- 1. Check if invoice or any of its lines are linked to a statement in in_review, reviewed, submitted, or paid
        SELECT ts.id, ts.name, sm.code AS status, sm.name AS status_name
        INTO v_locked_stmt
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE ts.id IN (
            SELECT COALESCE(aml.tax_statement_id, m.tax_statement_id, m.statement_id)
            FROM account_move m
            LEFT JOIN account_move_line aml ON aml.move_id = m.id
            WHERE m.id = v_id
        )
        AND LOWER(TRIM(sm.code)) IN ('in_review', 'reviewed', 'submitted', 'paid')
        LIMIT 1;

        IF v_locked_stmt.id IS NOT NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot delete account move because it is locked in ' ||
                           COALESCE(v_locked_stmt.status_name, v_locked_stmt.status) ||
                           ' Tax Statement (' || COALESCE(v_locked_stmt.name, '#' || v_locked_stmt.id::TEXT) || ').'
            );
            RETURN;
        END IF;

        -- 2. Even if not yet stamped, check if the invoice falls into an active Tax Statement that is currently In Review
        SELECT ts.id, ts.name, ts.from_date, ts.to_date, sm.code AS status
        INTO v_locked_stmt
        FROM account_move m
        JOIN tax_statement ts ON (
            ts.industry_id = m.industry_id
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = m.industry_id
                )
            )
        )
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE m.id = v_id
          AND m.move_date BETWEEN ts.from_date AND ts.to_date
          AND LOWER(TRIM(sm.code)) = 'in_review'
        LIMIT 1;

        IF v_locked_stmt.id IS NOT NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Cannot delete account move because Tax Statement (' ||
                           COALESCE(v_locked_stmt.name, '#' || v_locked_stmt.id::TEXT) ||
                           ') for period (' || v_locked_stmt.from_date::TEXT || ' to ' || v_locked_stmt.to_date::TEXT ||
                           ') is currently In Review. No deletions allowed during review.'
            );
            RETURN;
        END IF;
    END;

    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    IF v_state_id = v_confirmed_state_id OR LOWER(TRIM(COALESCE(v_state_name, ''))) = 'confirmed' OR (v_name IS NOT NULL AND TRIM(v_name) != '' AND TRIM(v_name) != 'New') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Confirmed account moves cannot be deleted.');
        RETURN;
    END IF;

    DECLARE
        line_rec RECORD;
        v_shift_id INT;
        v_browser_id INT;
        v_target_shift_id INT;
        v_linked_tx RECORD;
        v_acting_user_id INT := COALESCE((local_result->>'acting_user_id')::INT, (local_result->>'user_id')::INT);
        v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
        v_must_be_member BOOLEAN;
        v_member_err TEXT;
    BEGIN
        SELECT shift_id, browser_id INTO v_shift_id, v_browser_id FROM account_move WHERE id = v_id;

        IF v_browser_id IS NULL AND v_shift_id IS NOT NULL THEN
            v_must_be_member := COALESCE(
                (local_result->>'must_be_shift_member')::BOOLEAN,
                public._resolve_user_must_be_shift_member(v_acting_user_id, COALESCE(v_industry_id, (SELECT industry_id FROM account_move WHERE id = v_id)), 'client_debit_invoice_must_be_shift_member')
            );
            v_member_err := public._validate_user_shift_membership(v_acting_user_id, v_shift_id, v_must_be_member, v_is_super_user);
            IF v_member_err IS NOT NULL THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', v_member_err);
                RETURN;
            END IF;
        END IF;

        -- fuel_shift / tank revert block omitted (not applicable in Industry ERP)

        -- Unreconcile any reconciled payments
        CALL public.unreconcile_invoice(v_id);

        -- Delete move lines, tax relations, vat ledger, and move header
        DELETE FROM account_tax_rel WHERE move_line_id IN (SELECT id FROM account_move_line WHERE move_id = v_id);
        DELETE FROM account_move_line WHERE move_id = v_id;
        DELETE FROM vat_ledger WHERE move_id = v_id;
        DELETE FROM account_move WHERE id = v_id;

        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Invoice deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete invoice because it is referenced in another table.');
    END;
END;
$BODY$;


-- 7. Confirm Account Move
DROP PROCEDURE IF EXISTS public.confirm_account_move;
CREATE OR REPLACE PROCEDURE public.confirm_account_move(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_move_rec RECORD;
    v_type_name VARCHAR;
    v_year VARCHAR(4);
    v_prefix VARCHAR;
    v_next_number INT;
    v_name VARCHAR;
    v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
    v_is_customer_invoice BOOLEAN := FALSE;
    v_is_debit_invoice BOOLEAN := FALSE;
    v_has_unlinked_nozzle_line BOOLEAN := FALSE;
    v_shift_state_name VARCHAR;
    v_debit_type_id INT;
    v_out_type_id INT;
    v_target_shift_id INT;
    v_pp_is_fuel BOOLEAN;
    v_pp_is_service BOOLEAN;
    v_temp_sale_id INT;
    v_confirm_line RECORD;
    v_acting_user_id INT := COALESCE((local_result->>'acting_user_id')::INT, (local_result->>'user_id')::INT);
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_must_be_member BOOLEAN;
    v_member_err TEXT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    -- Dynamically resolve Draft and Confirmed state IDs from account_move_state
    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    IF v_draft_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Draft state is not configured for Payment and Journal Entry.');
        RETURN;
    END IF;

    -- Lock the row and check current state
    SELECT id, type_id, move_date, industry_id, fuel_invoice_type_id, state_id, name,
           from_payment_type_id, to_payment_type_id,
           shift_id, browser_id, filler_id, mobile_user_id, payment_history_id, product_payment_history_id
    INTO v_move_rec
    FROM account_move
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Check if it is already confirmed or not in Draft state
    IF v_move_rec.state_id = v_confirmed_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move is already confirmed.');
        RETURN;
    END IF;

    IF v_move_rec.state_id != v_draft_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only draft account moves can be confirmed.');
        RETURN;
    END IF;

    -- Block confirmation ONLY IF statement for this period is currently In Review
    IF v_move_rec.move_date IS NOT NULL AND v_move_rec.industry_id IS NOT NULL THEN
        DECLARE
            v_review_stmt RECORD;
        BEGIN
            SELECT ts.id, ts.name, ts.from_date, ts.to_date, sm.code AS status
            INTO v_review_stmt
            FROM tax_statement ts
            JOIN tax_statement_state_master sm ON sm.id = ts.state_id
            WHERE (
                ts.industry_id = v_move_rec.industry_id
                OR (
                    to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM public.tax_statement_industry_rel rel
                        WHERE rel.tax_statement_id = ts.id AND rel.industry_id = v_move_rec.industry_id
                    )
                )
            )
              AND v_move_rec.move_date BETWEEN ts.from_date AND ts.to_date
              AND LOWER(TRIM(sm.code)) = 'in_review'
            LIMIT 1;

            IF v_review_stmt.id IS NOT NULL THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Cannot confirm invoice/bill because Tax Statement (' || COALESCE(v_review_stmt.name, '#' || v_review_stmt.id::TEXT) ||
                               ') for period (' || v_review_stmt.from_date::TEXT || ' to ' || v_review_stmt.to_date::TEXT ||
                               ') is currently In Review. No transactions can be confirmed during review.'
                );
                RETURN;
            END IF;
        END;
    END IF;

    SELECT name INTO v_type_name FROM account_move_type WHERE id = v_move_rec.type_id LIMIT 1;

    v_is_customer_invoice := LOWER(TRIM(COALESCE(v_type_name, ''))) IN ('invoice', 'out_invoice');

    IF v_is_customer_invoice
       AND v_move_rec.browser_id IS NULL
       AND v_move_rec.payment_history_id IS NULL
       AND v_move_rec.product_payment_history_id IS NULL
    THEN
        IF v_move_rec.fuel_invoice_type_id IS NOT NULL THEN
            SELECT EXISTS (
                SELECT 1
                FROM account_move_fuel_invoice_type_master fit
                WHERE fit.id = v_move_rec.fuel_invoice_type_id
                  AND (LOWER(TRIM(COALESCE(fit.code, ''))) = 'debit_bill' OR LOWER(TRIM(COALESCE(fit.name, ''))) ILIKE '%debit%')
            )
            INTO v_is_debit_invoice;
        END IF;

        -- shift/nozzle validation omitted (not applicable in Industry ERP)
    END IF;

    -- Special Validation for Internal Transfer Moves
    IF v_move_rec.from_payment_type_id IS NOT NULL AND v_move_rec.to_payment_type_id IS NOT NULL THEN
        DECLARE
            v_trf_amt NUMERIC(14, 2) := 0.00;
            v_from_bal NUMERIC(14, 2) := 0.00;
            v_from_pt_name VARCHAR;
        BEGIN
            SELECT COALESCE(SUM(debit), 0.00) INTO v_trf_amt
            FROM account_move_line
            WHERE move_id = v_id AND line_type = 'liquidity' AND debit > 0;

            SELECT name INTO v_from_pt_name FROM payment_type WHERE id = v_move_rec.from_payment_type_id;

            SELECT COALESCE(SUM(ROUND((aml.debit - aml.credit)::numeric, 2)), 0.00)
            INTO v_from_bal
            FROM account_move_line aml
            JOIN account_move m ON m.id = aml.move_id
            LEFT JOIN account_move_state ams ON ams.id = m.state_id
            LEFT JOIN account_payment p ON p.move_id = m.id
            WHERE (
                (p.payment_type_id = v_move_rec.from_payment_type_id AND aml.line_type = 'liquidity')
                OR (p.id IS NULL AND m.from_payment_type_id = v_move_rec.from_payment_type_id AND aml.credit > 0 AND aml.line_type = 'liquidity')
                OR (p.id IS NULL AND m.to_payment_type_id = v_move_rec.from_payment_type_id AND aml.debit > 0 AND aml.line_type = 'liquidity')
            )
              AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
              AND LOWER(TRIM(COALESCE(ams.name, ''))) IN ('posted', 'confirmed')
              AND m.id <> v_id;

            IF v_from_bal < v_trf_amt THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Insufficient balance in source payment method (' || COALESCE(v_from_pt_name, '') || '). Available balance: ' || v_from_bal::TEXT || ', required: ' || v_trf_amt::TEXT || '.'
                );
                RETURN;
            END IF;
        END;
    END IF;

    -- Ensure balanced accounting journal items are generated before confirmation
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) IN ('invoice', 'bill', 'in_invoice', 'in_bill', 'vendor_bill', 'out_invoice', 'out_refund', 'credit_note', 'credit note') THEN
        CALL public.generate_draft_invoice_journal_items(v_id, v_journal_res);
        IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
            result := v_journal_res;
            RETURN;
        END IF;
    END IF;

    -- Reuse existing sequence name if already assigned, otherwise generate next sequence number
    IF v_move_rec.name IS NOT NULL
       AND TRIM(v_move_rec.name) <> ''
       AND LOWER(TRIM(v_move_rec.name)) NOT IN ('draft', 'new', '/') THEN
        v_name := TRIM(v_move_rec.name);
    ELSE
        -- Generate sequence number
        v_year := TO_CHAR(COALESCE(v_move_rec.move_date, CURRENT_DATE), 'YYYY');

        IF v_move_rec.from_payment_type_id IS NOT NULL AND v_move_rec.to_payment_type_id IS NOT NULL THEN
            v_prefix := 'TRF';
        ELSIF v_move_rec.fuel_invoice_type_id IS NOT NULL THEN
            SELECT
                CASE
                    WHEN LOWER(TRIM(t.name)) IN ('daily transaction fuel', 'test fuel') THEN NULLIF(TRIM(fs.daily_invoice_code), '')
                    WHEN LOWER(TRIM(t.name)) = 'debit bill' THEN NULLIF(TRIM(fs.debit_invoice_code), '')
                    WHEN LOWER(TRIM(t.code)) = 'fuel_browser' OR LOWER(TRIM(t.name)) = 'fuel browser (gantry outlet)' THEN NULLIF(TRIM(fs.browser_debit_invoice_code), '')
                    WHEN LOWER(TRIM(t.code)) = 'browser_public_sales' OR LOWER(TRIM(t.name)) = 'fuel browser (public sales)' THEN NULLIF(TRIM(fs.browser_public_sales_invoice_code), '')
                    ELSE NULL
                END
            INTO v_prefix
            FROM account_move_fuel_invoice_type_master t
            LEFT JOIN industry fs ON fs.id = v_move_rec.industry_id
            WHERE t.id = v_move_rec.fuel_invoice_type_id;
        END IF;

        IF v_prefix IS NULL THEN
            IF LOWER(TRIM(COALESCE(v_type_name, ''))) = 'bill' THEN
                v_prefix := 'BILL';
            ELSE
                v_prefix := 'INV';
            END IF;
        END IF;

        -- Generate isolated per-station sequence number
        v_name := public.get_next_account_move_sequence(
            v_move_rec.industry_id,
            v_move_rec.type_id,
            v_prefix,
            v_year,
            CASE WHEN v_prefix = 'TRF' THEN 5 ELSE 0 END
        );
    END IF;

    -- Atomically update state_id and name
    UPDATE account_move
    SET name = v_name,
        state_id = v_confirmed_state_id
    WHERE id = v_id;

    -- Process AVCO Cost Calculation for Vendor Bill
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill') THEN
        DECLARE
            bill_prod RECORD;
            v_prod_rec RECORD;
            v_curr_qty NUMERIC(14, 4);
            v_curr_cost NUMERIC(14, 4);
            v_new_avg_cost NUMERIC(14, 4);
            v_tank_qty NUMERIC(14, 4);
        BEGIN
            FOR bill_prod IN
                SELECT
                    aml.product_id,
                    SUM(aml.quantity)::numeric(14, 4) AS total_bill_qty,
                    SUM(COALESCE(aml.untaxed_amount, aml.subtotal))::numeric(14, 4) AS total_bill_cost
                FROM account_move_line aml
                JOIN product_product pp ON pp.id = aml.product_id
                WHERE aml.move_id = v_id
                  AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
                  AND COALESCE(pp.is_service_product, FALSE) = FALSE
                  AND aml.quantity > 0
                GROUP BY aml.product_id
            LOOP
                -- Lock the product row for update
                SELECT pp.id, pp.is_fuel, pp.industry_available_quantity, pp.average_cost
                INTO v_prod_rec
                FROM product_product pp
                WHERE pp.id = bill_prod.product_id
                FOR UPDATE;

                IF v_prod_rec.id IS NOT NULL THEN
                    v_curr_cost := COALESCE(v_prod_rec.average_cost, 0.0000);

                    v_curr_qty := COALESCE(v_prod_rec.industry_available_quantity, 0.0)::numeric(14, 4);

                    -- AVCO Formula:
                    -- If existing stock is zero or negative and incoming quantity is positive,
                    -- initialize average cost from incoming acquisition cost.
                    IF v_curr_qty <= 0 THEN
                        IF bill_prod.total_bill_qty > 0 THEN
                            v_new_avg_cost := ROUND((bill_prod.total_bill_cost / bill_prod.total_bill_qty)::numeric, 4);
                        ELSE
                            v_new_avg_cost := v_curr_cost;
                        END IF;
                    ELSE
                        -- ( (Existing Stock * Existing AVCO) + Bill Total Cost ) / (Existing Stock + Bill Qty)
                        IF (v_curr_qty + bill_prod.total_bill_qty) > 0 THEN
                            v_new_avg_cost := ROUND(
                                (((v_curr_qty * v_curr_cost) + bill_prod.total_bill_cost) / (v_curr_qty + bill_prod.total_bill_qty))::numeric,
                                4
                            );
                        ELSE
                            v_new_avg_cost := v_curr_cost;
                        END IF;
                    END IF;

                    -- Update product average_cost and inventory_value
                    PERFORM set_config('app.audit_skip', 'true', true);
                    UPDATE product_product
                    SET average_cost = v_new_avg_cost,
                        inventory_value = ROUND((v_new_avg_cost * (GREATEST(v_curr_qty, 0.0000) + bill_prod.total_bill_qty))::numeric, 2)
                    WHERE id = v_prod_rec.id;
                    PERFORM set_config('app.audit_skip', 'false', true);
                END IF;
            END LOOP;
        END;
    END IF;

    -- Process Stock Increase for 'Bill'
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) = 'bill' THEN
        DECLARE
            line_rec RECORD;
            v_in_type_id INT;
        BEGIN
            SELECT id INTO v_in_type_id
            FROM industry_product_stock_transaction_type_master
            WHERE LOWER(code) = 'in' LIMIT 1;

            FOR line_rec IN
                SELECT aml.quantity, pp.id AS product_id
                FROM account_move_line aml
                JOIN product_product pp ON pp.id = aml.product_id
                WHERE aml.move_id = v_id
                  AND COALESCE(pp.is_fuel, false) = false
                  AND COALESCE(pp.is_service_product, false) = false
                  AND aml.quantity > 0
            LOOP
                -- 1. Increase Stock Level
                PERFORM set_config('app.audit_skip', 'true', true);
                UPDATE product_product
                SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + line_rec.quantity
                WHERE id = line_rec.product_id;
                PERFORM set_config('app.audit_skip', 'false', true);

                -- 2. Insert Stock Move History (only for industry-scoped bills; admin bills have NULL industry_id)
                IF v_move_rec.industry_id IS NOT NULL THEN
                    INSERT INTO industry_product_stock (
                        product_id,
                        industry_id,
                        date,
                        transaction_type_id,
                        quantity,
                        reference
                    ) VALUES (
                        line_rec.product_id,
                        v_move_rec.industry_id,
                        CURRENT_TIMESTAMP AT TIME ZONE 'UTC',
                        v_in_type_id,
                        line_rec.quantity,
                        v_name
                    );
                END IF;
            END LOOP;
        END;
    END IF;

    -- Process Stock Decrease for 'Invoice' (Retail/Industry sales)
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) IN ('invoice', 'out_invoice') THEN
        DECLARE
            line_rec RECORD;
            v_out_type_id INT;
        BEGIN
            SELECT id INTO v_out_type_id
            FROM industry_product_stock_transaction_type_master
            WHERE LOWER(code) = 'out' LIMIT 1;

            FOR line_rec IN
                SELECT aml.quantity, pp.id AS product_id
                FROM account_move_line aml
                JOIN product_product pp ON pp.id = aml.product_id
                WHERE aml.move_id = v_id
                  AND COALESCE(pp.is_fuel, false) = false
                  AND COALESCE(pp.is_service_product, false) = false
                  AND aml.quantity > 0
                  AND COALESCE(aml.exclude_from_invoice_tab, false) = false
            LOOP
                PERFORM set_config('app.audit_skip', 'true', true);
                UPDATE product_product
                SET industry_available_quantity = COALESCE(industry_available_quantity, 0) - line_rec.quantity
                WHERE id = line_rec.product_id;
                PERFORM set_config('app.audit_skip', 'false', true);

                IF v_move_rec.industry_id IS NOT NULL THEN
                    INSERT INTO industry_product_stock (
                        product_id,
                        industry_id,
                        date,
                        transaction_type_id,
                        quantity,
                        reference
                    ) VALUES (
                        line_rec.product_id,
                        v_move_rec.industry_id,
                        CURRENT_TIMESTAMP AT TIME ZONE 'UTC',
                        v_out_type_id,
                        line_rec.quantity,
                        v_name
                    );
                END IF;
            END LOOP;
        END;
    END IF;

    -- shift/nozzle/tank post-confirm sync omitted (not applicable in Industry ERP)

    -- Post VAT Ledger entries
    IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_vat_ledger_for_move') THEN
        CALL public.post_vat_ledger_for_move(v_id);
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account move confirmed successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'name', v_name,
            'state_id', v_confirmed_state_id
        )
    );
END;
$BODY$;


-- Direct Journal Entries use a separate confirmation path so that the generic
-- account move workflow retains its Invoice, Bill, Payment and Transfer rules.
DROP PROCEDURE IF EXISTS public.confirm_journal_entry;
CREATE OR REPLACE PROCEDURE public.confirm_journal_entry(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_id INT := COALESCE(NULLIF(local_result->>'move_id', '')::INT,
                         NULLIF(local_result->>'rec_id', '')::INT,
                         NULLIF(local_result->>'id', '')::INT);
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_scope_station_id INT;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_move_rec RECORD;
    v_payment RECORD;
    v_payment_count INT := 0;
    v_scoped_payment_count INT := 0;
    v_move_posted_state_id INT;
    v_payment_draft_state_id INT;
    v_payment_posted_state_id INT;
    v_type_name TEXT;
    v_type_code TEXT;
    v_customer_id INT;
    v_line_count INT := 0;
    v_invalid_line_count INT := 0;
    v_total_debit NUMERIC(14, 2) := 0.00;
    v_total_credit NUMERIC(14, 2) := 0.00;
    v_year VARCHAR(4);
    v_next_number INT;
    v_name TEXT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry ID is required.');
        RETURN;
    END IF;

    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;

    IF v_access_scope = 'client' AND (v_industry_id IS NULL OR v_industry_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id
    FROM account_move_state
    WHERE LOWER(TRIM(name)) = 'draft'
    LIMIT 1;
    SELECT id INTO v_confirmed_state_id
    FROM account_move_state
    WHERE LOWER(TRIM(name)) = 'confirmed'
    LIMIT 1;
    SELECT id, type_id, state_id, name, move_date, industry_id,
           from_payment_type_id, to_payment_type_id
    INTO v_move_rec
    FROM account_move
    WHERE id = v_id
      AND (v_access_scope = 'admin' OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry not found for this access scope.');
        RETURN;
    END IF;

    PERFORM p.id
    FROM account_payment p
    WHERE p.move_id = v_id
    ORDER BY p.id
    FOR UPDATE OF p;

    SELECT COUNT(*)::INT,
           COUNT(*) FILTER (
               WHERE v_access_scope = 'admin' OR p.industry_id = v_industry_id
           )::INT
    INTO v_payment_count, v_scoped_payment_count
    FROM account_payment p
    WHERE p.move_id = v_id;

    IF v_access_scope = 'client' AND v_scoped_payment_count <> v_payment_count THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry not found for this access scope.');
        RETURN;
    END IF;
    IF v_payment_count > 1 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Multiple Payments are linked to this Journal Entry.');
        RETURN;
    END IF;

    IF v_payment_count = 1 THEN
        SELECT p.id, p.state, p.state_id,
               LOWER(TRIM(COALESCE(payment_state.code, payment_state.name, p.state, ''))) AS resolved_state
        INTO v_payment
        FROM account_payment p
        LEFT JOIN account_payment_state_master payment_state ON payment_state.id = p.state_id
        WHERE p.move_id = v_id
          AND (v_access_scope = 'admin' OR p.industry_id = v_industry_id)
        FOR UPDATE OF p;

        SELECT id INTO v_payment_draft_state_id
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft'
        LIMIT 1;
        SELECT id INTO v_payment_posted_state_id
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = 'posted' OR LOWER(TRIM(name)) = 'posted'
        LIMIT 1;

        SELECT id INTO v_move_posted_state_id
        FROM account_move_state
        WHERE LOWER(TRIM(name)) = 'posted' OR LOWER(TRIM(code)) = 'posted'
        LIMIT 1;
        IF v_move_posted_state_id IS NULL THEN
            SELECT id INTO v_move_posted_state_id
            FROM account_move_state
            WHERE LOWER(TRIM(name)) = 'confirmed'
            LIMIT 1;
        END IF;

        IF v_draft_state_id IS NULL OR v_move_rec.state_id IS DISTINCT FROM v_draft_state_id THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only a Draft Journal Entry can be posted.');
            RETURN;
        END IF;
        IF v_payment.resolved_state <> 'draft'
           OR (v_payment.state_id IS NOT NULL AND v_payment.state_id IS DISTINCT FROM v_payment_draft_state_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only a draft Payment can be confirmed.');
            RETURN;
        END IF;
        IF NOT EXISTS (SELECT 1 FROM account_move_line WHERE move_id = v_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'The Draft Journal Entry has no journal items.');
            RETURN;
        END IF;

        SELECT ROUND(COALESCE(SUM(debit), 0.0)::NUMERIC, 2),
               ROUND(COALESCE(SUM(credit), 0.0)::NUMERIC, 2)
        INTO v_total_debit, v_total_credit
        FROM account_move_line
        WHERE move_id = v_id;
        IF v_total_debit <> v_total_credit THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Journal Entry is unbalanced: total debits (' || v_total_debit::TEXT || ') do not equal total credits (' || v_total_credit::TEXT || ').'
            );
            RETURN;
        END IF;
        IF v_move_posted_state_id IS NULL OR v_payment_posted_state_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Posted state is not configured for Payment and Journal Entry.');
            RETURN;
        END IF;

        UPDATE account_move
        SET state_id = v_move_posted_state_id
        WHERE id = v_id;
        UPDATE account_payment
        SET state = 'posted', state_id = v_payment_posted_state_id
        WHERE id = v_payment.id;

        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'message', 'Payment Journal Entry posted and Payment confirmed successfully.',
            'data', jsonb_build_object(
                'payment_id', v_payment.id,
                'move_id', v_id,
                'state', 'posted'
            )
        );
        RETURN;
    END IF;

    IF v_draft_state_id IS NULL OR v_confirmed_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move states not configured properly in database.');
        RETURN;
    END IF;

    IF v_move_rec.state_id <> v_draft_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only draft Journal Entries can be confirmed.');
        RETURN;
    END IF;

    SELECT name, code INTO v_type_name, v_type_code
    FROM account_move_type
    WHERE id = v_move_rec.type_id
    LIMIT 1;
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) <> 'entry'
       AND LOWER(TRIM(COALESCE(v_type_code, ''))) <> 'entry' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The account move is not a Journal Entry.');
        RETURN;
    END IF;

    IF v_move_rec.from_payment_type_id IS NOT NULL
       OR v_move_rec.to_payment_type_id IS NOT NULL
       OR EXISTS (SELECT 1 FROM account_payment p WHERE p.move_id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment and transfer entries cannot be confirmed through the Direct Journal Entry workflow.');
        RETURN;
    END IF;

    v_scope_station_id := v_move_rec.industry_id;
    IF v_scope_station_id IS NOT NULL THEN
        SELECT sub.mobile_user_id INTO v_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_scope_station_id
          AND LOWER(TRIM(status.name)) = 'active'
          AND sub.mobile_user_id IS NOT NULL
        ORDER BY sub.id DESC
        LIMIT 1;
    END IF;

    SELECT
        COUNT(*)::INT,
        COUNT(*) FILTER (
            WHERE aml.account_id IS NULL
               OR aa.id IS NULL
               OR COALESCE(aa.is_template, FALSE) IS TRUE
               OR COALESCE(aml.debit, 0) < 0
               OR COALESCE(aml.credit, 0) < 0
               OR (COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) > 0)
               OR (COALESCE(aml.debit, 0) = 0 AND COALESCE(aml.credit, 0) = 0)
               OR COALESCE(
                    CASE
                        WHEN v_access_scope = 'client' THEN aa.customer_id = v_customer_id
                        WHEN v_scope_station_id IS NULL THEN aa.industry_id IS NULL AND aa.customer_id IS NULL
                        ELSE (
                            (aa.industry_id IS NULL AND aa.customer_id IS NULL)
                            OR aa.industry_id = v_scope_station_id
                            OR (v_customer_id IS NOT NULL AND aa.customer_id = v_customer_id)
                        )
                    END,
                    FALSE
               ) IS FALSE
        )::INT,
        ROUND(COALESCE(SUM(aml.debit), 0)::NUMERIC, 2),
        ROUND(COALESCE(SUM(aml.credit), 0)::NUMERIC, 2)
    INTO v_line_count, v_invalid_line_count, v_total_debit, v_total_credit
    FROM account_move_line aml
    LEFT JOIN account_account aa ON aa.id = aml.account_id
    WHERE aml.move_id = v_id;

    IF v_line_count < 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A Journal Entry requires at least two Journal Items.');
        RETURN;
    END IF;
    IF v_invalid_line_count > 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Every Journal Item must use an active, non-template account that allows manual entries, have valid amounts, and belong to this accounting scope.');
        RETURN;
    END IF;
    IF v_total_debit <> v_total_credit THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Total Debit must equal Total Credit before a Journal Entry can be confirmed.');
        RETURN;
    END IF;

    v_year := TO_CHAR(COALESCE(v_move_rec.move_date, CURRENT_DATE), 'YYYY');
    v_name := public.get_next_account_move_sequence(
        v_move_rec.industry_id,
        v_move_rec.type_id,
        'JE',
        v_year,
        0
    );

    UPDATE account_move
    SET name = v_name,
        state_id = v_confirmed_state_id
    WHERE id = v_id
      AND state_id = v_draft_state_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry is no longer in Draft state.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Journal Entry confirmed successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'name', v_name,
            'state_id', v_confirmed_state_id,
            'state', 'Confirmed'
        )
    );
END;
$BODY$;

-- Draft Journal Entry
DROP PROCEDURE IF EXISTS public.draft_journal_entry;
CREATE OR REPLACE PROCEDURE public.draft_journal_entry(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_id INT := NULLIF(local_result->>'move_id', '')::INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_move_rec RECORD;
    v_payment_rec RECORD;
    v_payment_draft_state_id INT;
    v_payment_count INT := 0;
    v_scoped_payment_count INT := 0;
    v_type_name TEXT;
    v_type_code TEXT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry ID is required.');
        RETURN;
    END IF;

    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;

    IF v_access_scope = 'client'
       AND (v_industry_id IS NULL OR v_industry_id <= 0)
       AND NOT v_is_super_user THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id
    FROM account_move_state
    WHERE LOWER(TRIM(name)) = 'draft'
    LIMIT 1;
    SELECT id INTO v_confirmed_state_id
    FROM account_move_state
    WHERE LOWER(TRIM(name)) = 'confirmed'
    LIMIT 1;
    IF v_draft_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Draft state is not configured for Payment and Journal Entry.');
        RETURN;
    END IF;

    SELECT id, type_id, state_id, name, move_date, industry_id,
           from_payment_type_id, to_payment_type_id
    INTO v_move_rec
    FROM account_move
    WHERE id = v_id
      AND (v_access_scope = 'admin'
           OR industry_id = v_industry_id
           OR (v_access_scope = 'client' AND v_is_super_user AND v_industry_id IS NULL))
    FOR UPDATE;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry not found for this access scope.');
        RETURN;
    END IF;

    PERFORM p.id
    FROM account_payment p
    WHERE p.move_id = v_id
    ORDER BY p.id
    FOR UPDATE OF p;

    SELECT COUNT(*)::INT,
           COUNT(*) FILTER (
               WHERE v_access_scope = 'admin'
                  OR p.industry_id = v_industry_id
                  OR (v_access_scope = 'client' AND v_is_super_user AND v_industry_id IS NULL)
           )::INT
    INTO v_payment_count, v_scoped_payment_count
    FROM account_payment p
    WHERE p.move_id = v_id;

    IF v_access_scope = 'client' AND v_scoped_payment_count <> v_payment_count THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry not found for this access scope.');
        RETURN;
    END IF;
    IF v_payment_count > 1 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Multiple Payments are linked to this Journal Entry.');
        RETURN;
    END IF;

    IF v_payment_count = 1 THEN
        SELECT p.id, p.industry_id
        INTO v_payment_rec
        FROM account_payment p
        WHERE p.move_id = v_id
          AND (v_access_scope = 'admin'
               OR p.industry_id = v_industry_id
               OR (v_access_scope = 'client' AND v_is_super_user AND v_industry_id IS NULL))
        FOR UPDATE OF p;

        SELECT name, code INTO v_type_name, v_type_code
        FROM account_move_type
        WHERE id = v_move_rec.type_id
        LIMIT 1;
        IF LOWER(TRIM(COALESCE(v_type_name, ''))) <> 'entry'
           AND LOWER(TRIM(COALESCE(v_type_code, ''))) <> 'entry' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'The account move is not a Journal Entry.');
            RETURN;
        END IF;

        SELECT id INTO v_payment_draft_state_id
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft'
        LIMIT 1;
        IF v_draft_state_id IS NULL OR v_payment_draft_state_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Draft state is not configured for Payment and Journal Entry.');
            RETURN;
        END IF;

        UPDATE account_move
        SET state_id = v_draft_state_id
        WHERE id = v_id;
        UPDATE account_payment
        SET state = 'draft', state_id = v_payment_draft_state_id
        WHERE id = v_payment_rec.id;

        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'message', 'Payment Journal Entry and Payment set to draft successfully.',
            'data', jsonb_build_object(
                'payment_id', v_payment_rec.id,
                'move_id', v_id,
                'state', 'draft'
            )
        );
        RETURN;
    END IF;

    IF v_access_scope = 'client' AND v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry context is required for Direct Journal Entries.');
        RETURN;
    END IF;

    IF v_confirmed_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move states not configured properly in database.');
        RETURN;
    END IF;

    IF v_move_rec.state_id <> v_confirmed_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only confirmed Journal Entries can be drafted.');
        RETURN;
    END IF;

    SELECT name, code INTO v_type_name, v_type_code
    FROM account_move_type
    WHERE id = v_move_rec.type_id
    LIMIT 1;
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) <> 'entry'
       AND LOWER(TRIM(COALESCE(v_type_code, ''))) <> 'entry' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The account move is not a Journal Entry.');
        RETURN;
    END IF;

    IF v_move_rec.from_payment_type_id IS NOT NULL
       OR v_move_rec.to_payment_type_id IS NOT NULL
       OR EXISTS (SELECT 1 FROM account_payment p WHERE p.move_id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment and transfer entries cannot be draft through the Direct Journal Entry workflow.');
        RETURN;
    END IF;

    UPDATE account_move
    SET state_id = v_draft_state_id
    WHERE id = v_id
      AND state_id = v_confirmed_state_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry is no longer in Confirm state.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Journal Entry drafted successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'state_id', v_draft_state_id,
            'state', 'Draft'
        )
    );
END;
$BODY$;


-- 7b. Reset Account Move to Draft
DROP PROCEDURE IF EXISTS public.reset_account_move_to_draft;
CREATE OR REPLACE PROCEDURE public.reset_account_move_to_draft(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_move_rec RECORD;
    v_type_name VARCHAR;
    v_is_debit_invoice BOOLEAN := FALSE;
    v_has_debit_tx BOOLEAN := FALSE;
    v_has_debit_prod_sale BOOLEAN := FALSE;
    v_shift_id_to_check INT;
    v_shift_state_name VARCHAR;
    v_tx_rec RECORD;
    v_ps_rec RECORD;
    v_acting_user_id INT := COALESCE((local_result->>'acting_user_id')::INT, (local_result->>'user_id')::INT);
    v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_must_be_member BOOLEAN;
    v_member_err TEXT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    -- Dynamically resolve Draft and Confirmed state IDs from account_move_state
    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    IF v_draft_state_id IS NULL OR v_confirmed_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move states not configured properly in database.');
        RETURN;
    END IF;

    -- Lock row and get current state
    SELECT id, type_id, move_date, industry_id, fuel_invoice_type_id, state_id, name, statement_id, tax_statement_id, ref,
           shift_id, browser_id, payment_history_id, product_payment_history_id
    INTO v_move_rec
    FROM account_move
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Check if it is already in draft state
    IF v_move_rec.state_id = v_draft_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move is already in draft state.');
        RETURN;
    END IF;

    -- Statement lock check (vat_statement)
    IF v_move_rec.statement_id IS NOT NULL THEN
        DECLARE
            v_stmt_state VARCHAR;
        BEGIN
            SELECT LOWER(TRIM(sm.code)) INTO v_stmt_state
            FROM vat_statement vs
            LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
            WHERE vs.id = v_move_rec.statement_id;

            IF v_stmt_state IN ('reviewed', 'submitted', 'paid') THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message',
                    'Cannot reset account move to draft because it is locked in ' || INITCAP(COALESCE(v_stmt_state, 'active')) || ' VAT Statement.');
                RETURN;
            END IF;
        END;
    END IF;

    -- Tax statement lock check (tax_statement)
    IF v_move_rec.tax_statement_id IS NOT NULL THEN
        DECLARE
            v_tax_stmt_status VARCHAR;
            v_is_closing_entry BOOLEAN := FALSE;
        BEGIN
            SELECT LOWER(TRIM(status)) INTO v_tax_stmt_status
            FROM tax_statement
            WHERE id = v_move_rec.tax_statement_id;

            IF v_move_rec.ref = 'Tax Closing Entry' OR v_move_rec.name LIKE 'TAX/%' THEN
                v_is_closing_entry := TRUE;
            END IF;

            IF v_is_closing_entry THEN
                IF v_tax_stmt_status IN ('submitted', 'paid') THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message',
                        'Cannot reset closing entry to draft because Tax Statement is already ' || INITCAP(COALESCE(v_tax_stmt_status, 'closed')) || '.');
                    RETURN;
                END IF;
            ELSE
                IF v_tax_stmt_status IN ('reviewed', 'submitted', 'paid') THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message',
                        'Cannot reset account move to draft because it is locked in ' || INITCAP(COALESCE(v_tax_stmt_status, 'active')) || ' Tax Statement.');
                    RETURN;
                END IF;
            END IF;
        END;
    END IF;

    SELECT name INTO v_type_name FROM account_move_type WHERE id = v_move_rec.type_id LIMIT 1;

    -- Process Stock Reversal for 'Bill'
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) = 'bill' THEN
        DECLARE
            line_rec RECORD;
        BEGIN
            FOR line_rec IN
                SELECT aml.quantity, pp.id AS product_id
                FROM account_move_line aml
                JOIN product_product pp ON pp.id = aml.product_id
                WHERE aml.move_id = v_id
                  AND COALESCE(pp.is_fuel, false) = false
                  AND COALESCE(pp.is_service_product, false) = false
                  AND aml.quantity > 0
            LOOP
                -- 1. Deduct Stock Level
                PERFORM set_config('app.audit_skip', 'true', true);
                UPDATE product_product
                SET industry_available_quantity = GREATEST(COALESCE(industry_available_quantity, 0) - line_rec.quantity, 0)
                WHERE id = line_rec.product_id;
                PERFORM set_config('app.audit_skip', 'false', true);
            END LOOP;

            -- 2. Delete Stock History records by matching reference to bill name
            IF v_move_rec.name IS NOT NULL AND TRIM(v_move_rec.name) <> '' THEN
                DELETE FROM industry_product_stock
                WHERE reference = v_move_rec.name
                  AND (v_move_rec.industry_id IS NULL OR industry_id = v_move_rec.industry_id);
            END IF;
        END;
    END IF;

    -- Process Reversal of Official Debit Invoice Shift Transactions, Nozzle Readings, Tank Stock, and Debit Product Stock
    IF LOWER(TRIM(COALESCE(v_type_name, ''))) IN ('invoice', 'out_invoice')
       AND v_move_rec.browser_id IS NULL
       AND v_move_rec.payment_history_id IS NULL
       AND v_move_rec.product_payment_history_id IS NULL
    THEN
        IF v_move_rec.fuel_invoice_type_id IS NOT NULL THEN
            SELECT EXISTS (
                SELECT 1
                FROM account_move_fuel_invoice_type_master fit
                WHERE fit.id = v_move_rec.fuel_invoice_type_id
                  AND (LOWER(TRIM(COALESCE(fit.code, ''))) = 'debit_bill' OR LOWER(TRIM(COALESCE(fit.name, ''))) ILIKE '%debit%')
            )
            INTO v_is_debit_invoice;
        END IF;

        -- Restore product stock & delete stock history on Invoice reset to draft
        DECLARE
            line_rec RECORD;
        BEGIN
            FOR line_rec IN
                SELECT aml.quantity, pp.id AS product_id
                FROM account_move_line aml
                JOIN product_product pp ON pp.id = aml.product_id
                WHERE aml.move_id = v_id
                  AND COALESCE(pp.is_fuel, false) = false
                  AND COALESCE(pp.is_service_product, false) = false
                  AND aml.quantity > 0
                  AND COALESCE(aml.exclude_from_invoice_tab, false) = false
            LOOP
                PERFORM set_config('app.audit_skip', 'true', true);
                UPDATE product_product
                SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + line_rec.quantity
                WHERE id = line_rec.product_id;
                PERFORM set_config('app.audit_skip', 'false', true);
            END LOOP;

            IF v_move_rec.name IS NOT NULL AND TRIM(v_move_rec.name) <> '' THEN
                DELETE FROM industry_product_stock
                WHERE reference = v_move_rec.name
                  AND (v_move_rec.industry_id IS NULL OR industry_id = v_move_rec.industry_id);
            END IF;
        END;
    END IF;

    -- Delete vat_ledger entries and reset state_id to Draft while keeping name intact
    DELETE FROM vat_ledger WHERE move_id = v_id;

    -- Remove COGS and Inventory valuation journal items if resetting an invoice
    DELETE FROM account_move_line
    WHERE move_id = v_id
      AND line_type IN ('cogs', 'inventory');

    -- Unreconcile any reconciled journal items on this move
    CALL public.unreconcile_invoice(v_id);

    UPDATE account_move
    SET state_id = v_draft_state_id
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account move reset to draft successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'name', v_move_rec.name,
            'state_id', v_draft_state_id
        )
    );
END;
$BODY$;


-- 8. Get Invoice Nozzle Dropdown
DROP PROCEDURE IF EXISTS public.get_invoice_nozzle_dropdown;
CREATE OR REPLACE PROCEDURE public.get_invoice_nozzle_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_fuel_type_id INT := (local_result->>'fuel_type_id')::INT;
    v_shift_id INT := (local_result->>'shift_id')::INT;
    v_dummy_shift_id INT;
    v_dummy_op_id INT;
    v_unavailable_nozzles INT[];
    records JSONB := '[]'::jsonb;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    IF v_shift_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Shift ID is required.');
        RETURN;
    END IF;

    -- Sweep scheduled shifts that have started so cross-shift nozzle locks are up to date.
    CALL public.sync_and_resolve_active_shift(NULL, v_industry_id, v_dummy_shift_id, v_dummy_op_id);

    -- Match get_shift_nozzle_data / is_nozzle_valid_for_shift availability rules.
    SELECT array_agg(DISTINCT sn.nozzle_id)
    INTO v_unavailable_nozzles
    FROM fuel_shift_nozzle sn
    JOIN fuel_shift s ON s.id = sn.shift_id
    LEFT JOIN fuel_shift_state_master sm ON sm.id = s.state_id
    LEFT JOIN fuel_shift_nozzle_state_master fnsm ON fnsm.id = sn.state_id
    WHERE sn.nozzle_id IS NOT NULL
      AND (
        COALESCE(sn.total_dispensed, GREATEST(COALESCE(sn.end_reading, 0.0) - COALESCE(sn.start_reading, 0.0), 0.0)) > 0.0
        OR COALESCE(sn.customer_litres, 0.0) > 0.0
        OR COALESCE(sn.invoice_litres, 0.0) > 0.0
        OR COALESCE(sn.non_revenue_litres, 0.0) > 0.0
        OR COALESCE(sn.browser_dispensed, 0.0) > 0.0
      )
      AND (
        (sn.shift_id = v_shift_id AND LOWER(TRIM(COALESCE(fnsm.name, ''))) IN ('in progress', 'closed'))
        OR
        (LOWER(TRIM(COALESCE(sm.name, ''))) = 'in progress' AND sn.shift_id <> v_shift_id AND LOWER(TRIM(COALESCE(fnsm.name, ''))) IN ('active', 'in progress'))
      );

    v_unavailable_nozzles := COALESCE(v_unavailable_nozzles, '{}'::INT[]);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', nz.id,
            'name', nz.name
        ) ORDER BY nz.name ASC
    ), '[]'::jsonb)
    INTO records
    FROM machine_nozzle nz
    LEFT JOIN industry_machine_point mp ON mp.id = nz.fs_machine_point_id
    LEFT JOIN industry_tank fst ON fst.id = nz.fuel_tank_id
    LEFT JOIN product_product pp ON pp.id = COALESCE(nz.fuel_type_id, fst.fuel_type_id)
    WHERE COALESCE(nz.is_active, true) = true
      AND nz.industry_id = v_industry_id
      AND mp.industry_id = v_industry_id
      AND COALESCE(mp.is_active, true) = true
      AND (v_fuel_type_id IS NULL OR v_fuel_type_id <= 0 OR pp.id = v_fuel_type_id)
      AND NOT (nz.id = ANY(v_unavailable_nozzles));

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- 9. Add / Link Image to Account Move
DROP PROCEDURE IF EXISTS public.add_account_move_image;
CREATE OR REPLACE PROCEDURE public.add_account_move_image(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_move_id INT := COALESCE((local_result->>'move_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_attachment_id INT := (local_result->>'attachment_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_is_super BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_move_fs_id INT;
BEGIN
    IF v_move_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'move_id is required.');
        RETURN;
    END IF;

    SELECT industry_id
    INTO v_move_fs_id
    FROM account_move
    WHERE id = v_move_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move record not found.');
        RETURN;
    END IF;

    IF v_industry_id IS NOT NULL AND NOT v_is_super THEN
        IF v_move_fs_id IS DISTINCT FROM v_industry_id THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied. You cannot attach images to another station''s invoice.');
            RETURN;
        END IF;
    END IF;

    IF v_attachment_id IS NOT NULL THEN
        UPDATE attachments
        SET move_id = v_move_id
        WHERE id = v_attachment_id;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Image added to account move successfully!'
    );
END;
$BODY$;


-- 9b. Delete Image from Account Move
DROP PROCEDURE IF EXISTS public.delete_account_move_image;
CREATE OR REPLACE PROCEDURE public.delete_account_move_image(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_attachment_id INT := (local_result->>'attachment_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_is_super BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, FALSE);
    v_move_fs_id INT;
    v_att_move_id INT;
    v_deleted_file_path VARCHAR;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'move_id is required.');
        RETURN;
    END IF;

    IF v_attachment_id IS NULL OR v_attachment_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'attachment_id is required.');
        RETURN;
    END IF;

    SELECT industry_id
    INTO v_move_fs_id
    FROM account_move
    WHERE id = v_move_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account move record not found.');
        RETURN;
    END IF;

    IF NOT v_is_super THEN
        IF v_industry_id IS NULL OR v_move_fs_id IS DISTINCT FROM v_industry_id THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied. You cannot delete images from another station''s invoice.');
            RETURN;
        END IF;
    END IF;

    SELECT move_id
    INTO v_att_move_id
    FROM attachments
    WHERE id = v_attachment_id;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Attachment record not found.');
        RETURN;
    END IF;

    IF v_att_move_id IS NULL OR v_att_move_id IS DISTINCT FROM v_move_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied. This attachment does not belong to the specified invoice.');
        RETURN;
    END IF;

    DELETE FROM attachments
    WHERE id = v_attachment_id
      AND move_id = v_move_id
    RETURNING file_path INTO v_deleted_file_path;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Attachment record not found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Image deleted from account move successfully!',
        'file_path', v_deleted_file_path
    );
EXCEPTION WHEN foreign_key_violation THEN
    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete attachment because it is referenced by another record.');
END;
$BODY$;


-- 10. Get Account Move Split Form
DROP PROCEDURE IF EXISTS public.get_account_move_split_form;
CREATE OR REPLACE PROCEDURE public.get_account_move_split_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'rec_id')::INT,
        (local_result->>'move_id')::INT,
        (local_result->>'id')::INT
    );
    v_move_rec RECORD;
    v_split_rec RECORD;
    v_split_id INT;
    v_is_allowed BOOLEAN := TRUE;
    v_invoices JSONB := '[]'::jsonb;
    v_payment_status VARCHAR;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    SELECT
        m.id,
        m.name,
        m.state_id,
        ams.name AS state_name,
        m.split_id,
        m.shift_id,
        m.payment_history_id,
        m.browser_id,
        m.browser_payment_history_id,
        COALESCE(m.is_invoice_split, FALSE) AS is_invoice_split,
        mu.name AS customer_name,
        COALESCE(sums.amount_total, 0.0) AS amount_total,
        COALESCE(pmt_sums.total_paid, 0.0) AS total_paid
    INTO v_move_rec
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
    LEFT JOIN (
        SELECT move_id, SUM(COALESCE(subtotal, 0.0)) AS amount_total
        FROM account_move_line
        WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
        GROUP BY move_id
    ) sums ON sums.move_id = m.id
    LEFT JOIN public.v_account_move_paid_totals pmt_sums ON pmt_sums.move_id = m.id
    WHERE m.id = v_id;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    IF (v_move_rec.amount_total - v_move_rec.total_paid) <= 0 THEN
        v_payment_status := 'Paid';
    ELSIF v_move_rec.total_paid > 0 THEN
        v_payment_status := 'Partial';
    ELSE
        v_payment_status := 'Not Paid';
    END IF;

    v_split_id := v_move_rec.split_id;
    IF v_split_id IS NULL THEN
        SELECT id INTO v_split_id FROM account_move_split WHERE original_move_id = v_id LIMIT 1;
    END IF;

    IF v_split_id IS NOT NULL THEN
        SELECT * INTO v_split_rec FROM account_move_split WHERE id = v_split_id;

        -- Check if re-splitting is allowed (no cloned invoices have payment registered)
        IF EXISTS (
            SELECT 1
            FROM public.account_partial_reconcile pr
            JOIN public.account_move_line aml ON (aml.id = pr.debit_move_line_id OR aml.id = pr.credit_move_line_id)
            JOIN public.account_move m ON m.id = aml.move_id
            WHERE m.split_id = v_split_id
              AND m.split_sequence > 1
        ) THEN
            v_is_allowed := FALSE;
        END IF;

        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', m.id,
                'name', m.name,
                'amount_total', COALESCE(sums.amount_total, 0.0),
                'split_sequence', m.split_sequence
            ) ORDER BY COALESCE(m.split_sequence, m.id) ASC
        ), '[]'::jsonb)
        INTO v_invoices
        FROM account_move m
        LEFT JOIN (
            SELECT move_id, SUM(COALESCE(subtotal, 0.0)) AS amount_total
            FROM account_move_line
            WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
            GROUP BY move_id
        ) sums ON sums.move_id = m.id
        WHERE m.split_id = v_split_id OR m.id = v_split_rec.original_move_id;
    ELSE
        v_is_allowed := TRUE;
        v_invoices := jsonb_build_array(
            jsonb_build_object(
                'id', v_move_rec.id,
                'name', v_move_rec.name,
                'amount_total', v_move_rec.amount_total,
                'split_sequence', 1
            )
        );
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'move', jsonb_build_object(
                'id', v_move_rec.id,
                'name', v_move_rec.name,
                'amount_total', v_move_rec.amount_total,
                'payment_status', v_payment_status,
                'is_invoice_split', v_move_rec.is_invoice_split,
                'customer_name', v_move_rec.customer_name,
                'browser_id', v_move_rec.browser_id,
                'state', v_move_rec.state_name
            ),
            'split', CASE WHEN v_split_id IS NOT NULL THEN
                jsonb_build_object(
                    'split_id', v_split_rec.id,
                    'shift_id', COALESCE(v_split_rec.shift_id, v_move_rec.shift_id),
                    'payment_history_id', COALESCE(v_split_rec.payment_history_id, v_move_rec.payment_history_id),
                    'browser_id', COALESCE(v_split_rec.browser_id, v_move_rec.browser_id),
                    'browser_payment_history_id', COALESCE(v_split_rec.browser_payment_history_id, v_move_rec.browser_payment_history_id),
                    'split_amount', v_split_rec.split_amount,
                    'total_amount', v_split_rec.total_amount,
                    'number_of_splits', v_split_rec.number_of_splits,
                    'base_sequence', v_split_rec.base_sequence,
                    'is_allowed', v_is_allowed
                )
            ELSE
                jsonb_build_object(
                    'split_id', NULL,
                    'shift_id', v_move_rec.shift_id,
                    'payment_history_id', v_move_rec.payment_history_id,
                    'browser_id', v_move_rec.browser_id,
                    'browser_payment_history_id', v_move_rec.browser_payment_history_id,
                    'split_amount', NULL,
                    'total_amount', v_move_rec.amount_total,
                    'number_of_splits', 0,
                    'base_sequence', NULL,
                    'is_allowed', v_is_allowed
                )
            END,
            'invoices', v_invoices
        )
    );
END;
$BODY$;


-- 11. Split Account Move
DROP PROCEDURE IF EXISTS public.split_account_move;
CREATE OR REPLACE PROCEDURE public.split_account_move(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'rec_id')::INT,
        (local_result->>'move_id')::INT,
        (local_result->>'id')::INT
    );
    v_split_amount NUMERIC := (local_result->>'split_amount')::NUMERIC;
    v_input_shift_id INT := (local_result->>'shift_id')::INT;
    v_input_payment_history_id INT := (local_result->>'payment_history_id')::INT;
    v_target_shift_id INT;
    v_target_payment_history_id INT;
    v_target_browser_id INT;
    v_target_browser_payment_history_id INT;

    v_move_rec RECORD;
    v_orig_move_rec RECORD;
    v_orig_move_id INT;
    v_split_id INT;
    v_split_move_rec RECORD;
    v_reconcile_res JSON;
    v_total_amount NUMERIC := 0.0;
    v_full_splits INT;
    v_remainder NUMERIC;
    v_num_splits INT;
    v_base_name VARCHAR;
    v_base_sequence INT;

    v_confirmed_state_id INT;
    v_type_name VARCHAR;
    v_year VARCHAR(4);
    v_prefix VARCHAR;
    v_next_number INT;

    line_rec RECORD;

    v_split_idx INT;
    v_target_amt NUMERIC;
    v_ratio NUMERIC;
    v_new_move_id INT;
    v_new_line_id INT;

    l_target_qty NUMERIC;
    l_target_subtotal NUMERIC;
    l_untaxed NUMERIC;
    l_tax_amt NUMERIC;
    l_tax_pct NUMERIC;

    t_total_lines INT;
    v_out_invoices JSONB := '[]'::jsonb;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice ID is required.');
        RETURN;
    END IF;

    IF v_split_amount IS NULL OR v_split_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Split amount must be greater than zero.');
        RETURN;
    END IF;

    -- Lock target invoice
    SELECT m.id, m.name, m.state_id, ams.name AS state_name, m.split_id, m.type_id, m.industry_id, m.fuel_invoice_type_id, m.move_date
    INTO v_move_rec
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    WHERE m.id = v_id
    FOR UPDATE OF m;

    IF v_move_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice record not found.');
        RETURN;
    END IF;

    -- Determine original move ID
    IF v_move_rec.split_id IS NOT NULL THEN
        SELECT original_move_id INTO v_orig_move_id FROM account_move_split WHERE id = v_move_rec.split_id;
    ELSE
        SELECT id INTO v_orig_move_id FROM account_move_split WHERE original_move_id = v_id LIMIT 1;
        IF v_orig_move_id IS NULL THEN
            v_orig_move_id := v_id;
        END IF;
    END IF;

    -- Transactional advisory lock on original move
    PERFORM pg_advisory_xact_lock(
        hashtext('split_account_move_' || v_orig_move_id::TEXT)
    );

    -- Lock original move header
    SELECT m.id, m.name, m.type_id, amt.name AS type_name, m.subscription_id, m.move_date, m.state_id, m.shift_id, m.payment_history_id, m.product_payment_history_id, m.vehicle_id, m.industry_id, m.browser_id, m.browser_day_id, m.browser_payment_history_id, m.daily_operation_id, m.fuel_invoice_type_id, m.filler_id, m.mobile_user_id, COALESCE(m.tax_included, true) as tax_included
    INTO v_orig_move_rec
    FROM account_move m
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.id = v_orig_move_id
    FOR UPDATE OF m;

    v_target_shift_id := COALESCE(v_input_shift_id, v_orig_move_rec.shift_id);
    v_target_payment_history_id := COALESCE(v_input_payment_history_id, v_orig_move_rec.payment_history_id);
    v_target_browser_id := v_orig_move_rec.browser_id;
    v_target_browser_payment_history_id := v_orig_move_rec.browser_payment_history_id;

    -- Determine original total amount
    IF v_move_rec.split_id IS NOT NULL THEN
        SELECT COALESCE(SUM(aml.subtotal), 0.0)::NUMERIC
        INTO v_total_amount
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        WHERE m.split_id = v_move_rec.split_id
          AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE;
    ELSE
        SELECT COALESCE(SUM(subtotal), 0.0)::NUMERIC
        INTO v_total_amount
        FROM account_move_line
        WHERE move_id = v_orig_move_id
          AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE;
    END IF;

    IF v_total_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice total amount must be greater than zero to split.');
        RETURN;
    END IF;

    IF v_split_amount > v_total_amount THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Split amount cannot be greater than invoice total amount (' || v_total_amount::TEXT || ').');
        RETURN;
    END IF;

    -- Ensure original move has sequence number assigned
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    IF v_orig_move_rec.name IS NULL OR TRIM(v_orig_move_rec.name) IN ('', 'New', 'new', '/') THEN
        v_year := TO_CHAR(COALESCE(v_orig_move_rec.move_date, CURRENT_DATE), 'YYYY');

        IF v_orig_move_rec.fuel_invoice_type_id IS NOT NULL THEN
            SELECT
                CASE
                    WHEN LOWER(TRIM(t.name)) IN ('daily transaction fuel', 'test fuel') THEN NULLIF(TRIM(fs.daily_invoice_code), '')
                    WHEN LOWER(TRIM(t.name)) = 'debit bill' THEN NULLIF(TRIM(fs.debit_invoice_code), '')
                    WHEN LOWER(TRIM(t.code)) = 'fuel_browser' OR LOWER(TRIM(t.name)) = 'fuel browser (gantry outlet)' THEN NULLIF(TRIM(fs.browser_debit_invoice_code), '')
                    WHEN LOWER(TRIM(t.code)) = 'browser_public_sales' OR LOWER(TRIM(t.name)) = 'fuel browser (public sales)' THEN NULLIF(TRIM(fs.browser_public_sales_invoice_code), '')
                    ELSE NULL
                END
            INTO v_prefix
            FROM account_move_fuel_invoice_type_master t
            LEFT JOIN industry fs ON fs.id = v_orig_move_rec.industry_id
            WHERE t.id = v_orig_move_rec.fuel_invoice_type_id;
        END IF;

        IF v_prefix IS NULL THEN
            SELECT name INTO v_type_name FROM account_move_type WHERE id = v_orig_move_rec.type_id LIMIT 1;
            IF LOWER(TRIM(COALESCE(v_type_name, ''))) = 'bill' THEN
                v_prefix := 'BILL';
            ELSE
                v_prefix := 'INV';
            END IF;
        END IF;

        v_base_name := public.get_next_account_move_sequence(
            v_orig_move_rec.industry_id,
            v_orig_move_rec.type_id,
            v_prefix,
            v_year,
            0
        );
        v_base_sequence := COALESCE(SUBSTRING(v_base_name FROM '/([0-9]+)$')::INT, 0);

        UPDATE account_move
        SET name = v_base_name,
            state_id = v_confirmed_state_id
        WHERE id = v_orig_move_id;
    ELSE
        v_base_name := REGEXP_REPLACE(v_orig_move_rec.name, '-[0-9]+$', '');
        v_base_sequence := SUBSTRING(v_base_name FROM '/([0-9]+)$')::INT;
        IF v_base_sequence IS NULL THEN
            v_base_sequence := 0;
        END IF;
    END IF;

    -- Calculate split counts
    v_full_splits := FLOOR(v_total_amount / v_split_amount)::INT;
    v_remainder := v_total_amount - (v_full_splits * v_split_amount);
    IF v_remainder > 0 THEN
        v_num_splits := v_full_splits + 1;
    ELSE
        v_num_splits := v_full_splits;
    END IF;

    -- Collect original line details (summing across split moves if re-splitting)
    CREATE TEMP TABLE temp_orig_lines ON COMMIT DROP AS
    SELECT
        ROW_NUMBER() OVER (ORDER BY MIN(aml.id)) AS line_idx,
        aml.account_id,
        aml.product_id,
        aml.nozzle_id,
        aml.price,
        SUM(aml.quantity)::NUMERIC AS orig_qty,
        SUM(aml.subtotal)::NUMERIC AS orig_subtotal,
        (
            SELECT jsonb_agg(rel.tax_id)
            FROM account_tax_rel rel
            WHERE rel.move_line_id = MIN(aml.id)
        ) AS tax_ids,
        (
            SELECT COALESCE(SUM(at.percentage), 0.0)::NUMERIC
            FROM account_tax_rel rel
            JOIN account_tax at ON at.id = rel.tax_id
            WHERE rel.move_line_id = MIN(aml.id)
        ) AS tax_pct
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    WHERE ((m.split_id IS NOT NULL AND m.split_id = v_move_rec.split_id)
       OR (m.id = v_orig_move_id))
      AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
    GROUP BY aml.account_id, aml.product_id, aml.nozzle_id, aml.price;

    SELECT COUNT(*) INTO t_total_lines FROM temp_orig_lines;

    IF v_move_rec.split_id IS NOT NULL THEN
        v_split_id := v_move_rec.split_id;
    ELSE
        SELECT id INTO v_split_id FROM account_move_split WHERE original_move_id = v_orig_move_id LIMIT 1;
    END IF;

    -- Collect associated payments for original move/split set before rebuilding allocations
    CREATE TEMP TABLE temp_assoc_payments (
        payment_id INT,
        payment_amount NUMERIC,
        rem_amount NUMERIC
    ) ON COMMIT DROP;

    INSERT INTO temp_assoc_payments (payment_id, payment_amount, rem_amount)
    SELECT
        pr_pmt.payment_id,
        SUM(pr_pmt.amount)::NUMERIC,
        SUM(pr_pmt.amount)::NUMERIC
    FROM (
        SELECT ap.id AS payment_id, pr.amount
        FROM public.account_partial_reconcile pr
        JOIN public.account_move_line aml_inv ON (aml_inv.id = pr.debit_move_line_id OR aml_inv.id = pr.credit_move_line_id)
        JOIN public.account_move_line aml_pmt ON (aml_pmt.id = pr.debit_move_line_id OR aml_pmt.id = pr.credit_move_line_id)
        JOIN public.account_payment ap ON ap.move_id = aml_pmt.move_id
        WHERE aml_inv.move_id IN (
            SELECT id FROM account_move WHERE (v_split_id IS NOT NULL AND split_id = v_split_id) OR id = v_orig_move_id
        )
        AND aml_inv.id <> aml_pmt.id
    ) pr_pmt
    GROUP BY pr_pmt.payment_id;

    IF NOT EXISTS (SELECT 1 FROM temp_assoc_payments) THEN
        INSERT INTO temp_assoc_payments (payment_id, payment_amount, rem_amount)
        SELECT p.id, p.amount::NUMERIC, p.amount::NUMERIC
        FROM account_payment p
        WHERE (v_orig_move_rec.payment_history_id IS NOT NULL AND p.shift_id = v_orig_move_rec.shift_id AND p.mobile_user_id = v_orig_move_rec.mobile_user_id)
           OR (v_orig_move_rec.product_payment_history_id IS NOT NULL AND p.shift_id = v_orig_move_rec.shift_id AND p.mobile_user_id = v_orig_move_rec.mobile_user_id)
           OR (v_orig_move_rec.browser_payment_history_id IS NOT NULL AND p.browser_id = v_orig_move_rec.browser_id AND p.mobile_user_id = v_orig_move_rec.mobile_user_id)
        LIMIT 1;
    END IF;

    -- Clean up previous payment allocations for the split set by unreconciling
    FOR v_split_move_rec IN
        SELECT id FROM account_move WHERE (v_split_id IS NOT NULL AND split_id = v_split_id) OR id = v_orig_move_id
    LOOP
        CALL public.unreconcile_invoice(v_split_move_rec.id);
    END LOOP;

    -- Create/Update account_move_split
    IF v_move_rec.split_id IS NOT NULL THEN
        v_split_id := v_move_rec.split_id;
        UPDATE account_move_split
        SET shift_id = v_target_shift_id,
            payment_history_id = v_target_payment_history_id,
            browser_id = COALESCE(v_target_browser_id, browser_id),
            browser_payment_history_id = COALESCE(v_target_browser_payment_history_id, browser_payment_history_id),
            split_amount = v_split_amount,
            total_amount = v_total_amount,
            number_of_splits = v_num_splits,
            updated_at = NOW() AT TIME ZONE 'UTC'
        WHERE id = v_split_id;

        -- Clean up previous cloned moves (split_sequence > 1)
        DELETE FROM account_tax_rel WHERE move_line_id IN (SELECT id FROM account_move_line WHERE move_id IN (SELECT id FROM account_move WHERE split_id = v_split_id AND id != v_orig_move_id));
        DELETE FROM account_move_line WHERE move_id IN (SELECT id FROM account_move WHERE split_id = v_split_id AND id != v_orig_move_id);
        DELETE FROM account_move WHERE split_id = v_split_id AND id != v_orig_move_id;

        -- Clean lines of original move
        DELETE FROM account_tax_rel WHERE move_line_id IN (SELECT id FROM account_move_line WHERE move_id = v_orig_move_id);
        DELETE FROM account_move_line WHERE move_id = v_orig_move_id;
    ELSE
        INSERT INTO account_move_split (
            original_move_id, shift_id, payment_history_id, browser_id, browser_payment_history_id, split_amount, total_amount, number_of_splits, base_sequence, created_at, updated_at
        ) VALUES (
            v_orig_move_id, v_target_shift_id, v_target_payment_history_id, v_target_browser_id, v_target_browser_payment_history_id, v_split_amount, v_total_amount, v_num_splits, v_base_sequence, NOW() AT TIME ZONE 'UTC', NOW() AT TIME ZONE 'UTC'
        ) RETURNING id INTO v_split_id;

        DELETE FROM account_tax_rel WHERE move_line_id IN (SELECT id FROM account_move_line WHERE move_id = v_orig_move_id);
        DELETE FROM account_move_line WHERE move_id = v_orig_move_id;
    END IF;

    CREATE TEMP TABLE temp_running_totals (
        line_idx INT PRIMARY KEY,
        running_qty NUMERIC DEFAULT 0.0,
        running_subtotal NUMERIC DEFAULT 0.0
    ) ON COMMIT DROP;

    INSERT INTO temp_running_totals (line_idx, running_qty, running_subtotal)
    SELECT line_idx, 0.0, 0.0 FROM temp_orig_lines;

    -- Generate split invoices 1 .. N
    FOR v_split_idx IN 1..v_num_splits
    LOOP
        IF v_split_idx < v_num_splits THEN
            v_target_amt := v_split_amount;
        ELSE
            IF v_remainder > 0 THEN
                v_target_amt := v_remainder;
            ELSE
                v_target_amt := v_split_amount;
            END IF;
        END IF;

        v_ratio := v_target_amt / v_total_amount;

        IF v_split_idx = 1 THEN
            v_new_move_id := v_orig_move_id;
            UPDATE account_move
            SET name = v_base_name || '-1',
                split_id = v_split_id,
                is_invoice_split = true,
                split_sequence = 1,
                shift_id = COALESCE(v_target_shift_id, shift_id),
                payment_history_id = COALESCE(v_target_payment_history_id, payment_history_id),
                browser_id = COALESCE(v_target_browser_id, browser_id),
                browser_payment_history_id = COALESCE(v_target_browser_payment_history_id, browser_payment_history_id)
            WHERE id = v_orig_move_id;
        ELSE
            INSERT INTO account_move (
                name,
                type_id,
                subscription_id,
                move_date,
                state_id,
                shift_id,
                payment_history_id,
                vehicle_id,
                industry_id,
                browser_id,
                browser_day_id,
                browser_payment_history_id,
                daily_operation_id,
                fuel_invoice_type_id,
                filler_id,
                mobile_user_id,
                tax_included,
                split_id,
                is_invoice_split,
                split_sequence
            ) VALUES (
                v_base_name || '-' || v_split_idx::TEXT,
                v_orig_move_rec.type_id,
                v_orig_move_rec.subscription_id,
                v_orig_move_rec.move_date,
                v_orig_move_rec.state_id,
                v_target_shift_id,
                v_target_payment_history_id,
                v_orig_move_rec.vehicle_id,
                v_orig_move_rec.industry_id,
                v_orig_move_rec.browser_id,
                v_orig_move_rec.browser_day_id,
                v_target_browser_payment_history_id,
                v_orig_move_rec.daily_operation_id,
                v_orig_move_rec.fuel_invoice_type_id,
                v_orig_move_rec.filler_id,
                v_orig_move_rec.mobile_user_id,
                v_orig_move_rec.tax_included,
                v_split_id,
                true,
                v_split_idx
            ) RETURNING id INTO v_new_move_id;
        END IF;

        -- Process lines for split invoice v_split_idx
        FOR line_rec IN SELECT * FROM temp_orig_lines ORDER BY line_idx ASC
        LOOP
            IF v_split_idx < v_num_splits THEN
                l_target_qty := ROUND((line_rec.orig_qty * v_ratio)::numeric, 4);
                l_target_subtotal := ROUND((line_rec.orig_subtotal * v_ratio)::numeric, 2);

                UPDATE temp_running_totals
                SET running_qty = running_qty + l_target_qty,
                    running_subtotal = running_subtotal + l_target_subtotal
                WHERE line_idx = line_rec.line_idx;
            ELSE
                SELECT (line_rec.orig_qty - running_qty), (line_rec.orig_subtotal - running_subtotal)
                INTO l_target_qty, l_target_subtotal
                FROM temp_running_totals
                WHERE line_idx = line_rec.line_idx;
            END IF;

            l_tax_pct := line_rec.tax_pct;

            IF l_tax_pct > 0.0 THEN
                l_untaxed := ROUND((l_target_subtotal / (1.0 + (l_tax_pct / 100.0)))::numeric, 2);
                l_tax_amt := l_target_subtotal - l_untaxed;
            ELSE
                l_untaxed := l_target_subtotal;
                l_tax_amt := 0.0;
            END IF;

            INSERT INTO account_move_line (
                move_id,
                product_id,
                nozzle_id,
                account_id,
                quantity,
                price,
                untaxed_amount,
                tax_amount,
                subtotal
            ) VALUES (
                v_new_move_id,
                line_rec.product_id,
                line_rec.nozzle_id,
                line_rec.account_id,
                l_target_qty,
                line_rec.price,
                l_untaxed,
                l_tax_amt,
                l_target_subtotal
            ) RETURNING id INTO v_new_line_id;

            IF line_rec.tax_ids IS NOT NULL AND jsonb_array_length(line_rec.tax_ids) > 0 THEN
                INSERT INTO account_tax_rel (tax_id, move_line_id)
                SELECT (jsonb_array_elements_text(line_rec.tax_ids))::INT, v_new_line_id;
            END IF;
        END LOOP;

        -- Generate draft accounting journal items for split invoice
        IF LOWER(TRIM(COALESCE(v_orig_move_rec.type_name, ''))) = 'invoice' THEN
            DECLARE
                v_split_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(v_new_move_id, v_split_journal_res);
                IF COALESCE((v_split_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    RAISE EXCEPTION '%', COALESCE(v_split_journal_res->>'message', 'Split invoice journal generation failed.');
                END IF;
            END;
        END IF;

        -- Automatically allocate available payments to v_new_move_id up to v_target_amt
        DECLARE
            v_rem_to_allocate NUMERIC := v_target_amt;
            v_pmt_alloc NUMERIC;
            pmt_rec RECORD;
        BEGIN
            FOR pmt_rec IN SELECT * FROM temp_assoc_payments WHERE rem_amount > 0 ORDER BY payment_id ASC
            LOOP
                EXIT WHEN v_rem_to_allocate <= 0;

                v_pmt_alloc := LEAST(v_rem_to_allocate, pmt_rec.rem_amount);

                CALL public.reconcile_invoice_payment(v_new_move_id, pmt_rec.payment_id, v_pmt_alloc, v_reconcile_res);

                UPDATE temp_assoc_payments
                SET rem_amount = rem_amount - v_pmt_alloc
                WHERE payment_id = pmt_rec.payment_id;

                v_rem_to_allocate := v_rem_to_allocate - v_pmt_alloc;
            END LOOP;
        END;

        v_out_invoices := v_out_invoices || jsonb_build_object(
            'id', v_new_move_id,
            'name', v_base_name || '-' || v_split_idx::TEXT,
            'amount_total', v_target_amt,
            'split_sequence', v_split_idx
        );
    END LOOP;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Invoice split completed successfully.',
        'data', jsonb_build_object(
            'split_id', v_split_id,
            'original_move_id', v_orig_move_id,
            'shift_id', v_target_shift_id,
            'payment_history_id', v_target_payment_history_id,
            'browser_id', v_target_browser_id,
            'browser_payment_history_id', v_target_browser_payment_history_id,
            'base_sequence', v_base_sequence,
            'split_amount', v_split_amount,
            'total_amount', v_total_amount,
            'number_of_splits', v_num_splits,
            'invoices', v_out_invoices
        )
    );
END;
$BODY$;


-- 1-- 15. Create Fuel Shift Payment Invoice (Backend-Driven Payload & Creation)
DROP PROCEDURE IF EXISTS public.create_fuel_shift_payment_invoice;
CREATE OR REPLACE PROCEDURE public.create_fuel_shift_payment_invoice(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSON := result;
    v_shift_id INT := (local_input->>'shift_id')::INT;
    v_payment_type_id INT := (local_input->>'payment_type_id')::INT;
    v_session_fs_id INT := (local_input->>'industry_id')::INT;

    v_industry_id INT;
    v_pt_id INT;
    v_pt_name VARCHAR;
    v_is_cash BOOLEAN := FALSE;
    v_pt_fs_id INT;

    v_payment_history_id INT;
    v_payment_collection_amount FLOAT := 0.0;
    v_total_return FLOAT := 0.0;
    v_existing_move_id INT;
    v_default_customer_id INT;

    v_total_shift_sales FLOAT := 0.0;
    v_allocation_ratio FLOAT := 0.0;
    v_is_invoice_split BOOLEAN := FALSE;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_type_id INT;
    v_fuel_invoice_type_id INT;

    v_year VARCHAR(4);
    v_prefix VARCHAR;
    v_next_number INT;
    v_name VARCHAR;

    new_id INT;
    new_line_id INT;
    v_split_id INT := NULL;
    v_payment_id INT := NULL;

    v_line_rec RECORD;
    v_line_count INT := 0;
    v_running_subtotal FLOAT := 0.0;
    v_diff FLOAT := 0.0;

    l_product_id INT;
    l_qty FLOAT;
    l_price FLOAT;
    l_subtotal FLOAT;
    l_tax_ids JSONB;
    l_tax_pct FLOAT := 0.0;
    l_untaxed FLOAT := 0.0;
    l_tax_amt FLOAT := 0.0;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;

    v_payment_payload JSON;
BEGIN
    -- 1. Input Validation
    IF v_shift_id IS NULL OR v_payment_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'shift_id and payment_type_id are required.');
        RETURN;
    END IF;

    -- 2. Validate Shift, Station & Shift State
    DECLARE
        v_shift_state_name VARCHAR;
    BEGIN
        SELECT fs.industry_id, LOWER(TRIM(sm.name))
        INTO v_industry_id, v_shift_state_name
        FROM fuel_shift fs
        JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
        WHERE fs.id = v_shift_id;

        IF v_industry_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel shift not found.');
            RETURN;
        END IF;

        IF v_shift_state_name <> 'closed' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice can only be created when the shift state is closed.');
            RETURN;
        END IF;

        IF v_session_fs_id IS NOT NULL AND v_session_fs_id > 0 AND v_session_fs_id <> v_industry_id THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Shift does not belong to the active fuel station.');
            RETURN;
        END IF;
    END;

    -- 3. Validate Payment Type
    SELECT pt.id, pt.name, (LOWER(TRIM(COALESCE(ptm.code, ''))) = 'cash'), pt.industry_id
    INTO v_pt_id, v_pt_name, v_is_cash, v_pt_fs_id
    FROM payment_type pt
    LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
    WHERE pt.id = v_payment_type_id;

    IF v_pt_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment_type_id.');
        RETURN;
    END IF;

    IF v_pt_fs_id IS NOT NULL AND v_pt_fs_id <> v_industry_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type does not belong to this fuel station.');
        RETURN;
    END IF;

    SELECT
        MIN(ph.id),
        COALESCE(SUM(ph.amount), 0.0)
    INTO v_payment_history_id, v_payment_collection_amount
    FROM fuel_shift_payment_history ph
    JOIN fuel_shift_transaction t ON t.id = ph.transaction_id
    WHERE t.shift_id = v_shift_id
      AND ph.payment_type_id = v_payment_type_id;

    IF v_is_cash THEN
        v_payment_collection_amount := GREATEST(v_payment_collection_amount, 0.0);
    END IF;

    IF v_payment_history_id IS NULL OR v_payment_collection_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No payment collection amount found for this payment type in the selected shift.');
        RETURN;
    END IF;

    -- 5. Duplicate Invoice Protection
    SELECT id INTO v_existing_move_id
    FROM account_move
    WHERE payment_history_id = v_payment_history_id
    ORDER BY id ASC LIMIT 1;

    IF v_existing_move_id IS NOT NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'An invoice has already been created for this payment collection.');
        RETURN;
    END IF;

    -- 6. Resolve Default Customer
    SELECT id INTO v_default_customer_id
    FROM mobile_users
    WHERE industry_id = v_industry_id
      AND is_default_customer IS TRUE
      AND COALESCE(is_fuel_customer, FALSE) IS TRUE
    ORDER BY id ASC
    LIMIT 1;

    IF v_default_customer_id IS NULL THEN
        SELECT id INTO v_default_customer_id
        FROM mobile_users
        WHERE industry_id = v_industry_id
          AND is_default_customer IS TRUE
        ORDER BY id ASC
        LIMIT 1;
    END IF;

    IF v_default_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No default customer found for this fuel station.');
        RETURN;
    END IF;

    -- 7. Fetch Fuel Sales for Shift & Calculate Total Sales
    SELECT COALESCE(SUM(sub.total_amount), 0.0) INTO v_total_shift_sales
    FROM (
        SELECT
            p.id AS product_id,
            COALESCE(SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.amount ELSE 0 END), 0) AS total_amount
        FROM fuel_shift_transaction fst
        LEFT JOIN machine_nozzle mn ON mn.id = fst.nozzle_id
        LEFT JOIN industry_tank fstan ON fstan.id = mn.fuel_tank_id
        JOIN product_product p ON p.id = COALESCE(fst.fuel_type_id, mn.fuel_type_id, fstan.fuel_type_id)
        LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
        WHERE fst.shift_id = v_shift_id AND COALESCE(p.is_fuel, false) = true
        GROUP BY p.id
    ) sub;

    IF v_total_shift_sales <= 0 THEN
        SELECT COALESCE(SUM(amount), 0.0) INTO v_total_shift_sales
        FROM fuel_shift_overview
        WHERE shift_id = v_shift_id;
    END IF;

    IF v_total_shift_sales <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No fuel sales recorded for this shift.');
        RETURN;
    END IF;

    -- 8. Allocation Ratio
    v_allocation_ratio := v_payment_collection_amount / v_total_shift_sales;

    -- 9. Determine is_invoice_split
    v_is_invoice_split := v_is_cash;

    -- 10. Build Lines Temp Table
    CREATE TEMP TABLE IF NOT EXISTS temp_inv_lines (
        idx INT PRIMARY KEY,
        product_id INT,
        product_name TEXT,
        quantity FLOAT,
        price_unit FLOAT,
        subtotal FLOAT,
        tax_ids JSONB
    ) ON COMMIT DROP;
    DELETE FROM temp_inv_lines;

    INSERT INTO temp_inv_lines (idx, product_id, product_name, quantity, price_unit, subtotal, tax_ids)
    SELECT
        ROW_NUMBER() OVER(ORDER BY p.id ASC)::INT AS idx,
        p.id AS product_id,
        p.name AS product_name,
        ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END) * v_allocation_ratio)::numeric, 4)::FLOAT AS quantity,
        CASE
            WHEN SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END) > 0 THEN
                ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.amount ELSE 0 END) / SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END))::numeric, 2)::FLOAT
            ELSE 0.0
        END AS price_unit,
        ROUND((ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END) * v_allocation_ratio)::numeric, 4) *
               CASE
                   WHEN SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END) > 0 THEN
                       ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.amount ELSE 0 END) / SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END))::numeric, 2)
                   ELSE 0.0
               END)::numeric, 2)::FLOAT AS subtotal,
        COALESCE(
            (
                SELECT jsonb_agg(ptr.tax_id)
                FROM product_tax_rel ptr
                JOIN account_tax at ON at.id = ptr.tax_id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE ptr.product_id = p.id
                  AND COALESCE(at.is_active, true) = true
                  AND LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%sale%'
            ),
            '[]'::jsonb
        ) AS tax_ids
    FROM fuel_shift_transaction fst
    LEFT JOIN machine_nozzle mn ON mn.id = fst.nozzle_id
    LEFT JOIN industry_tank fstan ON fstan.id = mn.fuel_tank_id
    JOIN product_product p ON p.id = COALESCE(fst.fuel_type_id, mn.fuel_type_id, fstan.fuel_type_id)
    LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
    WHERE fst.shift_id = v_shift_id AND COALESCE(p.is_fuel, false) = true
    GROUP BY p.id, p.name
    HAVING SUM(CASE WHEN tm.code IS NULL OR LOWER(tm.code) = 'regular' THEN fst.litres ELSE 0 END) > 0;

    IF NOT EXISTS (SELECT 1 FROM temp_inv_lines) THEN
        INSERT INTO temp_inv_lines (idx, product_id, product_name, quantity, price_unit, subtotal, tax_ids)
        SELECT
            ROW_NUMBER() OVER(ORDER BY p.id ASC)::INT AS idx,
            p.id AS product_id,
            p.name AS product_name,
            ROUND((SUM(fso.litres) * v_allocation_ratio)::numeric, 4)::FLOAT AS quantity,
            CASE
                WHEN SUM(fso.litres) > 0 THEN
                    ROUND((SUM(fso.amount) / SUM(fso.litres))::numeric, 2)::FLOAT
                ELSE 0.0
            END AS price_unit,
            ROUND((ROUND((SUM(fso.litres) * v_allocation_ratio)::numeric, 4) *
                   CASE
                       WHEN SUM(fso.litres) > 0 THEN
                           ROUND((SUM(fso.amount) / SUM(fso.litres))::numeric, 2)
                       ELSE 0.0
                   END)::numeric, 2)::FLOAT AS subtotal,
            COALESCE(
                (
                    SELECT jsonb_agg(ptr.tax_id)
                    FROM product_tax_rel ptr
                    JOIN account_tax at ON at.id = ptr.tax_id
                    LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                    WHERE ptr.product_id = p.id
                      AND COALESCE(at.is_active, true) = true
                      AND LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%sale%'
                ),
                '[]'::jsonb
            ) AS tax_ids
        FROM fuel_shift_overview fso
        JOIN product_product p ON p.id = fso.fuel_type_id
        WHERE fso.shift_id = v_shift_id
        GROUP BY p.id, p.name
        HAVING SUM(fso.litres) > 0;
    END IF;

    DELETE FROM temp_inv_lines WHERE quantity <= 0 OR subtotal <= 0;

    SELECT COUNT(*) INTO v_line_count FROM temp_inv_lines;
    IF v_line_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No valid invoice lines could be generated for this shift.');
        RETURN;
    END IF;

    SELECT COALESCE(SUM(subtotal), 0.0) INTO v_running_subtotal FROM temp_inv_lines;
    v_diff := ROUND((v_payment_collection_amount - v_running_subtotal)::numeric, 2)::FLOAT;
    IF v_diff <> 0 THEN
        UPDATE temp_inv_lines
        SET subtotal = subtotal + v_diff,
            quantity = CASE WHEN price_unit > 0 THEN ROUND(((subtotal + v_diff) / price_unit)::numeric, 4)::FLOAT ELSE quantity END
        WHERE idx = v_line_count;
        v_running_subtotal := v_payment_collection_amount;
    END IF;

    -- 11. Fetch Helper IDs & Fuel Invoice Type ID for Invoice Creation
    SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'invoice' LIMIT 1;
    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    SELECT id INTO v_fuel_invoice_type_id
    FROM account_move_fuel_invoice_type_master
    WHERE LOWER(TRIM(code)) = 'daily_transaction_fuel' OR LOWER(TRIM(name)) = 'daily transaction fuel'
    LIMIT 1;

    IF v_type_id IS NULL OR v_confirmed_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice configuration missing.');
        RETURN;
    END IF;

    -- 12. Generate Sequence Name & Prefix according to type
    v_year := TO_CHAR(CURRENT_DATE, 'YYYY');
    v_prefix := NULL;

    IF v_fuel_invoice_type_id IS NOT NULL THEN
        SELECT
            CASE
                WHEN LOWER(TRIM(t.code)) IN ('daily_transaction_fuel', 'test_fuel') OR LOWER(TRIM(t.name)) IN ('daily transaction fuel', 'test fuel') THEN NULLIF(TRIM(fs.daily_invoice_code), '')
                WHEN LOWER(TRIM(t.code)) = 'debit_bill' OR LOWER(TRIM(t.name)) = 'debit bill' THEN NULLIF(TRIM(fs.debit_invoice_code), '')
                WHEN LOWER(TRIM(t.code)) = 'fuel_browser' OR LOWER(TRIM(t.name)) = 'fuel browser (gantry outlet)' THEN NULLIF(TRIM(fs.browser_debit_invoice_code), '')
                WHEN LOWER(TRIM(t.code)) = 'browser_public_sales' OR LOWER(TRIM(t.name)) = 'fuel browser (public sales)' THEN NULLIF(TRIM(fs.browser_public_sales_invoice_code), '')
                ELSE NULL
            END
        INTO v_prefix
        FROM account_move_fuel_invoice_type_master t
        LEFT JOIN industry fs ON fs.id = v_industry_id
        WHERE t.id = v_fuel_invoice_type_id;
    END IF;

    IF v_prefix IS NULL THEN
        v_prefix := 'INV';
    END IF;

    v_name := public.get_next_account_move_sequence(
        v_industry_id,
        v_type_id,
        v_prefix,
        v_year,
        0
    );
    v_next_number := COALESCE(SUBSTRING(v_name FROM '/([0-9]+)$')::INT, 1);
    IF v_is_cash THEN
        v_name := v_name || '-1';
    END IF;

    -- 13. Insert account_move Record in Confirmed State
    INSERT INTO account_move (
        name,
        type_id,
        fuel_invoice_type_id,
        move_date,
        state_id,
        shift_id,
        payment_history_id,
        industry_id,
        mobile_user_id,
        tax_included,
        is_invoice_split,
        split_sequence
    ) VALUES (
        v_name,
        v_type_id,
        v_fuel_invoice_type_id,
        CURRENT_DATE,
        v_confirmed_state_id,
        v_shift_id,
        v_payment_history_id,
        v_industry_id,
        v_default_customer_id,
        TRUE,
        v_is_invoice_split,
        CASE WHEN v_is_invoice_split THEN 1 ELSE NULL END
    ) RETURNING id INTO new_id;

    -- 14. Insert Lines & Taxes
    FOR v_line_rec IN SELECT * FROM temp_inv_lines ORDER BY idx ASC
    LOOP
        l_product_id := v_line_rec.product_id;
        l_qty := v_line_rec.quantity;
        l_price := v_line_rec.price_unit;
        l_subtotal := v_line_rec.subtotal;
        l_tax_ids := v_line_rec.tax_ids;

        l_tax_pct := 0.0;
        l_tax_min_unit := 0.0;
        IF jsonb_array_length(l_tax_ids) > 0 THEN
            SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0)
            INTO l_tax_pct, l_tax_min_unit
            FROM account_tax
            WHERE id IN (SELECT (jsonb_array_elements_text(l_tax_ids))::INT);
        END IF;

        IF l_tax_pct > 0.0 OR l_tax_min_unit > 0.0 THEN
            t_p_tax := ROUND((l_subtotal - (l_subtotal / (1.0 + (l_tax_pct / 100.0))))::numeric, 2)::FLOAT;
            t_m_tax := ROUND((l_qty * l_tax_min_unit)::numeric, 2)::FLOAT;

            IF t_p_tax > t_m_tax THEN
                l_tax_amt := t_p_tax;
            ELSE
                l_tax_amt := t_m_tax;
            END IF;

            l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
        ELSE
            l_untaxed := l_subtotal;
            l_tax_amt := 0.0;
        END IF;

        INSERT INTO account_move_line (
            move_id,
            product_id,
            account_id,
            quantity,
            price,
            untaxed_amount,
            tax_amount,
            subtotal
        ) VALUES (
            new_id,
            l_product_id,
            (SELECT default_sales_account_id FROM industry WHERE id = v_industry_id),
            l_qty,
            l_price,
            l_untaxed,
            l_tax_amt,
            l_subtotal
        ) RETURNING id INTO new_line_id;

        IF jsonb_array_length(l_tax_ids) > 0 THEN
            INSERT INTO account_tax_rel (tax_id, move_line_id)
            SELECT (jsonb_array_elements_text(l_tax_ids))::INT, new_line_id;
        END IF;
    END LOOP;

    -- 15. Complete process of is_invoice_split (Create account_move_split record if cash flow)
    IF v_is_invoice_split THEN
        INSERT INTO account_move_split (
            original_move_id,
            shift_id,
            payment_history_id,
            split_amount,
            total_amount,
            number_of_splits,
            base_sequence,
            created_at,
            updated_at
        ) VALUES (
            new_id,
            v_shift_id,
            v_payment_history_id,
            v_running_subtotal,
            v_running_subtotal,
            1,
            v_next_number,
            NOW() AT TIME ZONE 'UTC',
            NOW() AT TIME ZONE 'UTC'
        ) RETURNING id INTO v_split_id;

        UPDATE account_move
        SET split_id = v_split_id
        WHERE id = new_id;
    END IF;

    -- 16. Generate draft accounting journal items before payment registration
    DECLARE
        v_shift_inv_res JSONB := jsonb_build_object(
            'accounting_origin', COALESCE(NULLIF(TRIM(local_input->>'accounting_origin'), ''), 'client')
        );
    BEGIN
        CALL public.generate_draft_invoice_journal_items(new_id, v_shift_inv_res);
        IF COALESCE((v_shift_inv_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
            RAISE EXCEPTION '%', COALESCE(v_shift_inv_res->>'message', 'Fuel shift invoice journal generation failed.');
        END IF;
    END;

    -- Perform Always register_payment
    v_payment_payload := jsonb_build_object(
        'move_id', new_id,
        'amount', v_running_subtotal,
        'payment_type_id', v_payment_type_id,
        'industry_id', v_industry_id,
        'mobile_user_id', v_default_customer_id,
        'shift_id', v_shift_id,
        'payment_date', CURRENT_DATE::TEXT,
        'accounting_origin', COALESCE(NULLIF(TRIM(local_input->>'accounting_origin'), ''), 'client')
    );

    CALL public.register_account_move_payment(v_payment_payload);

    IF COALESCE((v_payment_payload->>'status')::BOOLEAN, FALSE) IS TRUE THEN
        v_payment_id := (v_payment_payload->'data'->>'id')::INT;
    END IF;

    -- Post VAT Ledger entries
    IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_vat_ledger_for_move') THEN
        CALL public.post_vat_ledger_for_move(new_id);
    END IF;

    -- 17. Return Final Success Result
    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Fuel shift payment invoice created and payment registered successfully.',
        'data', jsonb_build_object(
            'invoice_id', new_id,
            'invoice_name', v_name,
            'split_id', v_split_id,
            'payment_id', v_payment_id,
            'payment_type_id', v_payment_type_id,
            'payment_type_name', v_pt_name,
            'payment_collection_amount', v_running_subtotal,
            'is_invoice_split', v_is_invoice_split
        )
    );
END;
$BODY$;


-- 16. Create Product Shift Payment Invoice (Backend-Driven Payload & Creation for Product Sales)
DROP PROCEDURE IF EXISTS public.create_product_shift_payment_invoice;
CREATE OR REPLACE PROCEDURE public.create_product_shift_payment_invoice(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSON := result;
    v_shift_id INT := (local_input->>'shift_id')::INT;
    v_payment_type_id INT := (local_input->>'payment_type_id')::INT;
    v_session_fs_id INT := (local_input->>'industry_id')::INT;

    v_industry_id INT;
    v_pt_id INT;
    v_pt_name VARCHAR;
    v_is_cash BOOLEAN := FALSE;
    v_pt_fs_id INT;

    v_product_payment_history_id INT;
    v_payment_collection_amount FLOAT := 0.0;
    v_existing_move_id INT;
    v_default_customer_id INT;

    v_total_shift_sales FLOAT := 0.0;
    v_allocation_ratio FLOAT := 0.0;
    v_is_invoice_split BOOLEAN := FALSE;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_type_id INT;
    v_fuel_invoice_type_id INT;

    v_year VARCHAR(4);
    v_prefix VARCHAR;
    v_next_number INT;
    v_name VARCHAR;

    new_id INT;
    new_line_id INT;
    v_split_id INT := NULL;
    v_payment_id INT := NULL;

    v_line_rec RECORD;
    v_line_count INT := 0;
    v_running_subtotal FLOAT := 0.0;
    v_diff FLOAT := 0.0;

    l_product_id INT;
    l_qty FLOAT;
    l_price FLOAT;
    l_subtotal FLOAT;
    l_tax_ids JSONB;
    l_tax_pct FLOAT := 0.0;
    l_untaxed FLOAT := 0.0;
    l_tax_amt FLOAT := 0.0;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;

    v_payment_payload JSON;
BEGIN
    -- 1. Input Validation
    IF v_shift_id IS NULL OR v_payment_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'shift_id and payment_type_id are required.');
        RETURN;
    END IF;

    -- 2. Validate Shift, Station & Shift State
    DECLARE
        v_shift_state_name VARCHAR;
    BEGIN
        SELECT fs.industry_id, LOWER(TRIM(sm.name))
        INTO v_industry_id, v_shift_state_name
        FROM fuel_shift fs
        JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
        WHERE fs.id = v_shift_id;

        IF v_industry_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel shift not found.');
            RETURN;
        END IF;

        IF v_shift_state_name <> 'closed' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice can only be created when the shift state is closed.');
            RETURN;
        END IF;

        IF v_session_fs_id IS NOT NULL AND v_session_fs_id > 0 AND v_session_fs_id <> v_industry_id THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Shift does not belong to the active fuel station.');
            RETURN;
        END IF;
    END;

    -- 3. Validate Payment Type
    SELECT pt.id, pt.name, (LOWER(TRIM(COALESCE(ptm.code, ''))) = 'cash'), pt.industry_id
    INTO v_pt_id, v_pt_name, v_is_cash, v_pt_fs_id
    FROM payment_type pt
    LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
    WHERE pt.id = v_payment_type_id;

    IF v_pt_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment_type_id.');
        RETURN;
    END IF;

    IF v_pt_fs_id IS NOT NULL AND v_pt_fs_id <> v_industry_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type does not belong to this fuel station.');
        RETURN;
    END IF;

    -- 4. Calculate Product Payment Collection Amount & Retrieve product_payment_history_id
    SELECT
        MIN(ph.id),
        COALESCE(SUM(ph.amount), 0.0)
    INTO v_product_payment_history_id, v_payment_collection_amount
    FROM fuel_shift_product_sale_payment_history ph
    JOIN fuel_shift_product_sale s ON s.id = ph.product_sale_id
    WHERE s.shift_id = v_shift_id
      AND ph.payment_type_id = v_payment_type_id;

    IF v_product_payment_history_id IS NULL OR v_payment_collection_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No payment collection amount found for this payment type in the selected shift.');
        RETURN;
    END IF;

    -- 5. Duplicate Invoice Protection based on product_payment_history_id
    SELECT id INTO v_existing_move_id
    FROM account_move
    WHERE product_payment_history_id = v_product_payment_history_id
    ORDER BY id ASC LIMIT 1;

    IF v_existing_move_id IS NOT NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'An invoice has already been created for this payment collection.');
        RETURN;
    END IF;

    -- 6. Resolve Default Customer
    SELECT id INTO v_default_customer_id
    FROM mobile_users
    WHERE industry_id = v_industry_id
      AND is_default_customer IS TRUE
      AND COALESCE(is_fuel_customer, FALSE) IS TRUE
    ORDER BY id ASC
    LIMIT 1;

    IF v_default_customer_id IS NULL THEN
        SELECT id INTO v_default_customer_id
        FROM mobile_users
        WHERE industry_id = v_industry_id
          AND is_default_customer IS TRUE
        ORDER BY id ASC
        LIMIT 1;
    END IF;

    IF v_default_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No default customer found for this fuel station.');
        RETURN;
    END IF;

    -- 7. Fetch Product Sales for Shift & Calculate Total Product Sales
    SELECT COALESCE(SUM(s.price_unit * s.quantity), 0.0) INTO v_total_shift_sales
    FROM fuel_shift_product_sale s
    LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = s.type_id
    WHERE s.shift_id = v_shift_id
      AND (tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular');

    IF v_total_shift_sales <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No product sales recorded for this shift.');
        RETURN;
    END IF;

    -- 8. Allocation Ratio
    v_allocation_ratio := v_payment_collection_amount / v_total_shift_sales;

    -- 9. Determine is_invoice_split
    v_is_invoice_split := v_is_cash;

    -- 10. Build Lines Temp Table
    CREATE TEMP TABLE IF NOT EXISTS temp_prod_inv_lines (
        idx INT PRIMARY KEY,
        product_id INT,
        product_name TEXT,
        quantity FLOAT,
        price_unit FLOAT,
        subtotal FLOAT,
        tax_ids JSONB
    ) ON COMMIT DROP;
    DELETE FROM temp_prod_inv_lines;

    INSERT INTO temp_prod_inv_lines (idx, product_id, product_name, quantity, price_unit, subtotal, tax_ids)
    SELECT
        ROW_NUMBER() OVER(ORDER BY p.id ASC)::INT AS idx,
        p.id AS product_id,
        p.name AS product_name,
        ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END) * v_allocation_ratio)::numeric, 4)::FLOAT AS quantity,
        CASE
            WHEN SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END) > 0 THEN
                ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN (s.price_unit * s.quantity) ELSE 0 END) / SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END))::numeric, 2)::FLOAT
            ELSE 0.0
        END AS price_unit,
        ROUND((ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END) * v_allocation_ratio)::numeric, 4) *
               CASE
                   WHEN SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END) > 0 THEN
                       ROUND((SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN (s.price_unit * s.quantity) ELSE 0 END) / SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END))::numeric, 2)
                   ELSE 0.0
               END)::numeric, 2)::FLOAT AS subtotal,
        COALESCE(
            (
                SELECT jsonb_agg(ptr.tax_id)
                FROM product_tax_rel ptr
                JOIN account_tax at ON at.id = ptr.tax_id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE ptr.product_id = p.id
                  AND COALESCE(at.is_active, true) = true
                  AND LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%sale%'
            ),
            '[]'::jsonb
        ) AS tax_ids
    FROM fuel_shift_product_sale s
    JOIN product_product p ON p.id = s.product_id
    LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = s.type_id
    WHERE s.shift_id = v_shift_id
    GROUP BY p.id, p.name
    HAVING SUM(CASE WHEN tm.code IS NULL OR LOWER(TRIM(tm.code)) = 'regular' THEN s.quantity ELSE 0 END) > 0;

    DELETE FROM temp_prod_inv_lines WHERE quantity <= 0 OR subtotal <= 0;

    SELECT COUNT(*) INTO v_line_count FROM temp_prod_inv_lines;
    IF v_line_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No valid invoice lines could be generated for this shift.');
        RETURN;
    END IF;

    SELECT COALESCE(SUM(subtotal), 0.0) INTO v_running_subtotal FROM temp_prod_inv_lines;
    v_diff := ROUND((v_payment_collection_amount - v_running_subtotal)::numeric, 2)::FLOAT;
    IF v_diff <> 0 THEN
        UPDATE temp_prod_inv_lines
        SET subtotal = subtotal + v_diff,
            quantity = CASE WHEN price_unit > 0 THEN ROUND(((subtotal + v_diff) / price_unit)::numeric, 4)::FLOAT ELSE quantity END
        WHERE idx = v_line_count;
        v_running_subtotal := v_payment_collection_amount;
    END IF;

    -- 11. Fetch Helper IDs & Fuel Invoice Type ID for Invoice Creation
    SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'invoice' LIMIT 1;
    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    SELECT id INTO v_fuel_invoice_type_id
    FROM account_move_fuel_invoice_type_master
    WHERE LOWER(TRIM(code)) = 'daily_transaction_fuel' OR LOWER(TRIM(name)) = 'daily transaction fuel'
    LIMIT 1;

    IF v_type_id IS NULL OR v_confirmed_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice configuration missing.');
        RETURN;
    END IF;

    -- 12. Generate Sequence Name & Prefix according to type
    v_year := TO_CHAR(CURRENT_DATE, 'YYYY');
    v_prefix := NULL;

    IF v_fuel_invoice_type_id IS NOT NULL THEN
        SELECT
            CASE
                WHEN LOWER(TRIM(t.code)) IN ('daily_transaction_fuel', 'test_fuel') OR LOWER(TRIM(t.name)) IN ('daily transaction fuel', 'test fuel') THEN NULLIF(TRIM(fs.daily_invoice_code), '')
                WHEN LOWER(TRIM(t.code)) = 'debit_bill' OR LOWER(TRIM(t.name)) = 'debit bill' THEN NULLIF(TRIM(fs.debit_invoice_code), '')
                WHEN LOWER(TRIM(t.code)) = 'fuel_browser' OR LOWER(TRIM(t.name)) = 'fuel browser (gantry outlet)' THEN NULLIF(TRIM(fs.browser_debit_invoice_code), '')
                WHEN LOWER(TRIM(t.code)) = 'browser_public_sales' OR LOWER(TRIM(t.name)) = 'fuel browser (public sales)' THEN NULLIF(TRIM(fs.browser_public_sales_invoice_code), '')
                ELSE NULL
            END
        INTO v_prefix
        FROM account_move_fuel_invoice_type_master t
        LEFT JOIN industry fs ON fs.id = v_industry_id
        WHERE t.id = v_fuel_invoice_type_id;
    END IF;

    IF v_prefix IS NULL THEN
        v_prefix := 'INV';
    END IF;

    v_name := public.get_next_account_move_sequence(
        v_industry_id,
        v_type_id,
        v_prefix,
        v_year,
        0
    );
    v_next_number := COALESCE(SUBSTRING(v_name FROM '/([0-9]+)$')::INT, 1);
    IF v_is_cash THEN
        v_name := v_name || '-1';
    END IF;

    -- 13. Insert account_move Record with product_payment_history_id in Confirmed State
    INSERT INTO account_move (
        name,
        type_id,
        fuel_invoice_type_id,
        move_date,
        state_id,
        shift_id,
        product_payment_history_id,
        industry_id,
        mobile_user_id,
        tax_included,
        is_invoice_split,
        split_sequence
    ) VALUES (
        v_name,
        v_type_id,
        v_fuel_invoice_type_id,
        CURRENT_DATE,
        v_confirmed_state_id,
        v_shift_id,
        v_product_payment_history_id,
        v_industry_id,
        v_default_customer_id,
        TRUE,
        v_is_invoice_split,
        CASE WHEN v_is_invoice_split THEN 1 ELSE NULL END
    ) RETURNING id INTO new_id;

    -- 14. Insert Lines & Taxes
    FOR v_line_rec IN SELECT * FROM temp_prod_inv_lines ORDER BY idx ASC
    LOOP
        l_product_id := v_line_rec.product_id;
        l_qty := v_line_rec.quantity;
        l_price := v_line_rec.price_unit;
        l_subtotal := v_line_rec.subtotal;
        l_tax_ids := v_line_rec.tax_ids;

        l_tax_pct := 0.0;
        l_tax_min_unit := 0.0;
        IF jsonb_array_length(l_tax_ids) > 0 THEN
            SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0)
            INTO l_tax_pct, l_tax_min_unit
            FROM account_tax
            WHERE id IN (SELECT (jsonb_array_elements_text(l_tax_ids))::INT);
        END IF;

        IF l_tax_pct > 0.0 OR l_tax_min_unit > 0.0 THEN
            t_p_tax := ROUND((l_subtotal - (l_subtotal / (1.0 + (l_tax_pct / 100.0))))::numeric, 2)::FLOAT;
            t_m_tax := ROUND((l_qty * l_tax_min_unit)::numeric, 2)::FLOAT;

            IF t_p_tax > t_m_tax THEN
                l_tax_amt := t_p_tax;
            ELSE
                l_tax_amt := t_m_tax;
            END IF;

            l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
        ELSE
            l_untaxed := l_subtotal;
            l_tax_amt := 0.0;
        END IF;

        INSERT INTO account_move_line (
            move_id,
            product_id,
            account_id,
            quantity,
            price,
            untaxed_amount,
            tax_amount,
            subtotal
        ) VALUES (
            new_id,
            l_product_id,
            (SELECT default_sales_account_id FROM industry WHERE id = v_industry_id),
            l_qty,
            l_price,
            l_untaxed,
            l_tax_amt,
            l_subtotal
        ) RETURNING id INTO new_line_id;

        IF jsonb_array_length(l_tax_ids) > 0 THEN
            INSERT INTO account_tax_rel (tax_id, move_line_id)
            SELECT (jsonb_array_elements_text(l_tax_ids))::INT, new_line_id;
        END IF;
    END LOOP;

    -- 15. Complete process of is_invoice_split (Create account_move_split record if cash flow)
    IF v_is_invoice_split THEN
        INSERT INTO account_move_split (
            original_move_id,
            shift_id,
            product_payment_history_id,
            split_amount,
            total_amount,
            number_of_splits,
            base_sequence,
            created_at,
            updated_at
        ) VALUES (
            new_id,
            v_shift_id,
            v_product_payment_history_id,
            v_running_subtotal,
            v_running_subtotal,
            1,
            v_next_number,
            NOW() AT TIME ZONE 'UTC',
            NOW() AT TIME ZONE 'UTC'
        ) RETURNING id INTO v_split_id;

        UPDATE account_move
        SET split_id = v_split_id
        WHERE id = new_id;
    END IF;

    -- 16. Generate draft accounting journal items before payment registration
    DECLARE
        v_shift_inv_res JSONB := jsonb_build_object(
            'accounting_origin', COALESCE(NULLIF(TRIM(local_input->>'accounting_origin'), ''), 'client')
        );
    BEGIN
        CALL public.generate_draft_invoice_journal_items(new_id, v_shift_inv_res);
        IF COALESCE((v_shift_inv_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
            RAISE EXCEPTION '%', COALESCE(v_shift_inv_res->>'message', 'Product shift invoice journal generation failed.');
        END IF;
    END;

    -- Perform Always register_payment
    v_payment_payload := jsonb_build_object(
        'move_id', new_id,
        'amount', v_running_subtotal,
        'payment_type_id', v_payment_type_id,
        'industry_id', v_industry_id,
        'mobile_user_id', v_default_customer_id,
        'shift_id', v_shift_id,
        'payment_date', CURRENT_DATE::TEXT,
        'accounting_origin', COALESCE(NULLIF(TRIM(local_input->>'accounting_origin'), ''), 'client')
    );

    CALL public.register_account_move_payment(v_payment_payload);

    IF COALESCE((v_payment_payload->>'status')::BOOLEAN, FALSE) IS TRUE THEN
        v_payment_id := (v_payment_payload->'data'->>'id')::INT;
    END IF;

    -- Post VAT Ledger entries
    IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_vat_ledger_for_move') THEN
        CALL public.post_vat_ledger_for_move(new_id);
    END IF;

    -- 17. Return Final Success Result
    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Product shift payment invoice created and payment registered successfully.',
        'data', jsonb_build_object(
            'invoice_id', new_id,
            'invoice_name', v_name,
            'split_id', v_split_id,
            'payment_id', v_payment_id,
            'payment_type_id', v_payment_type_id,
            'payment_type_name', v_pt_name,
            'payment_collection_amount', v_running_subtotal,
            'is_invoice_split', v_is_invoice_split
        )
    );
END;
$BODY$;


-- -- 16. Create Browser Public Sales Payment Invoice (Backend-Driven Payload & Creation)
DROP PROCEDURE IF EXISTS public.create_browser_public_payment_invoice;
CREATE OR REPLACE PROCEDURE public.create_browser_public_payment_invoice(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSON := result;
    v_browser_id INT := (local_input->>'browser_id')::INT;
    v_payment_type_id INT := (local_input->>'payment_type_id')::INT;
    v_session_fs_id INT := (local_input->>'industry_id')::INT;

    v_industry_id INT;
    v_shift_id INT;
    v_trip_fuel_type_id INT;
    v_raw_filler_id INT;
    v_invoice_filler_id INT := NULL;
    v_browser_state_name VARCHAR;

    v_pt_id INT;
    v_pt_name VARCHAR;
    v_is_cash BOOLEAN := FALSE;
    v_pt_fs_id INT;

    v_payment_history_id INT;
    v_payment_history_ids INT[];
    v_payment_collection_amount FLOAT := 0.0;
    v_existing_move_id INT;
    v_default_customer_id INT;

    v_total_public_sales FLOAT := 0.0;
    v_total_public_qty FLOAT := 0.0;
    v_allocation_ratio FLOAT := 0.0;
    v_is_invoice_split BOOLEAN := FALSE;
    v_confirmed_state_id INT;
    v_type_id INT;
    v_fuel_invoice_type_id INT;

    v_year VARCHAR(4);
    v_prefix VARCHAR;
    v_next_number INT := 1;
    v_name VARCHAR;

    new_id INT;
    new_line_id INT;
    v_split_id INT := NULL;
    v_payment_id INT := NULL;

    v_line_rec RECORD;
    v_line_count INT := 0;
    v_running_subtotal FLOAT := 0.0;
    v_diff FLOAT := 0.0;

    l_product_id INT;
    l_qty FLOAT;
    l_price FLOAT;
    l_subtotal FLOAT;
    l_tax_ids JSONB;
    l_tax_pct FLOAT := 0.0;
    l_tax_min_unit FLOAT := 0.0;
    t_p_tax FLOAT := 0.0;
    t_m_tax FLOAT := 0.0;
    l_untaxed FLOAT := 0.0;
    l_tax_amt FLOAT := 0.0;

    v_payment_payload JSON;
BEGIN
    -- 1. Input Validation
    IF v_browser_id IS NULL OR v_browser_id <= 0 OR v_payment_type_id IS NULL OR v_payment_type_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'browser_id and payment_type_id are required.');
        RETURN;
    END IF;

    -- 2. Validate Browser Trip, Station & Trip Completion State (no shift open/close check)
    SELECT
        fb.industry_id,
        fb.shift_id,
        COALESCE(fb.fuel_type_id, fst.fuel_type_id, mn.fuel_type_id),
        COALESCE(fb.driver_id, fb.filler_id),
        LOWER(TRIM(COALESCE(fbsm.name, '')))
    INTO
        v_industry_id,
        v_shift_id,
        v_trip_fuel_type_id,
        v_raw_filler_id,
        v_browser_state_name
    FROM fuel_browser fb
    LEFT JOIN industry_tank fst ON fst.id = fb.tank_id
    LEFT JOIN machine_nozzle mn ON mn.id = fb.nozzle_id
    LEFT JOIN fuel_browser_state_master fbsm ON fbsm.id = fb.state_id
    WHERE fb.id = v_browser_id
    FOR UPDATE OF fb;

    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel browser trip not found.');
        RETURN;
    END IF;

    IF v_session_fs_id IS NOT NULL AND v_session_fs_id > 0 AND v_session_fs_id <> v_industry_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Browser trip does not belong to the active fuel station.');
        RETURN;
    END IF;

    v_browser_state_name := CASE v_browser_state_name
        WHEN 'available' THEN 'draft'
        WHEN 'occupied' THEN 'active'
        ELSE v_browser_state_name
    END;

    IF v_browser_state_name <> 'completed' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice can only be created when the browser trip is completed.');
        RETURN;
    END IF;

    IF v_raw_filler_id IS NOT NULL THEN
        SELECT mu.id
        INTO v_invoice_filler_id
        FROM mobile_users mu
        LEFT JOIN user_type ut ON ut.id = mu.type_id
        WHERE mu.id = v_raw_filler_id
          AND LOWER(TRIM(COALESCE(ut.name, ''))) <> 'admin'
        LIMIT 1;
    END IF;

    -- 3. Validate Payment Type
    SELECT pt.id, pt.name, (LOWER(TRIM(COALESCE(ptm.code, ''))) = 'cash'), pt.industry_id
    INTO v_pt_id, v_pt_name, v_is_cash, v_pt_fs_id
    FROM payment_type pt
    LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
    WHERE pt.id = v_payment_type_id;

    IF v_pt_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payment_type_id.');
        RETURN;
    END IF;

    IF v_pt_fs_id IS NOT NULL AND v_pt_fs_id <> v_industry_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type does not belong to this fuel station.');
        RETURN;
    END IF;

    -- 4. Aggregate Public Sales Payment Collection for this Payment Type
    SELECT
        MIN(fbph.id),
        ARRAY_AGG(fbph.id ORDER BY fbph.id),
        COALESCE(SUM(fbph.amount), 0.0)
    INTO v_payment_history_id, v_payment_history_ids, v_payment_collection_amount
    FROM fuel_browser_payment_history fbph
    JOIN fuel_browser_sale fbs ON fbs.id = fbph.browser_sale_id
    LEFT JOIN fuel_browser_day fbd ON fbd.id = fbs.browser_day_id
    WHERE (fbs.browser_id = v_browser_id OR fbd.browser_id = v_browser_id)
      AND LOWER(TRIM(COALESCE(fbs.sale_type, ''))) = 'public'
      AND fbph.payment_type_id = v_payment_type_id
      AND COALESCE(fbph.amount, 0.0) > 0.0;

    IF v_is_cash THEN
        v_payment_collection_amount := GREATEST(v_payment_collection_amount, 0.0);
    END IF;

    IF v_payment_history_id IS NULL OR v_payment_collection_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No public sales payment collection amount found for this payment type in the selected browser trip.');
        RETURN;
    END IF;

    -- 5. Duplicate Invoice Protection
    SELECT id INTO v_existing_move_id
    FROM account_move
    WHERE browser_payment_history_id = ANY(v_payment_history_ids)
    ORDER BY id ASC
    LIMIT 1;

    IF v_existing_move_id IS NOT NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'An invoice has already been created for this payment collection.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM fuel_browser_payment_history fbph2
        WHERE fbph2.id = ANY(v_payment_history_ids)
          AND fbph2.account_payment_id IS NOT NULL
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment collection for this payment type has already been invoiced.');
        RETURN;
    END IF;

    -- 6. Resolve Default Customer
    SELECT id INTO v_default_customer_id
    FROM mobile_users
    WHERE industry_id = v_industry_id
      AND is_default_customer IS TRUE
      AND COALESCE(is_fuel_customer, FALSE) IS TRUE
    ORDER BY id ASC
    LIMIT 1;

    IF v_default_customer_id IS NULL THEN
        SELECT id INTO v_default_customer_id
        FROM mobile_users
        WHERE industry_id = v_industry_id
          AND is_default_customer IS TRUE
        ORDER BY id ASC
        LIMIT 1;
    END IF;

    IF v_default_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No default customer found for this fuel station.');
        RETURN;
    END IF;

    -- 7. Fetch Public Fuel Sales for Browser Trip & Compute Totals
    SELECT
        COALESCE(SUM(fbs.amount), 0.0),
        COALESCE(SUM(fbs.qty), 0.0)
    INTO v_total_public_sales, v_total_public_qty
    FROM fuel_browser_sale fbs
    LEFT JOIN fuel_browser_day fbd ON fbd.id = fbs.browser_day_id
    WHERE (fbs.browser_id = v_browser_id OR fbd.browser_id = v_browser_id)
      AND LOWER(TRIM(COALESCE(fbs.sale_type, ''))) = 'public';

    IF v_total_public_sales <= 0 OR v_total_public_qty <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No public fuel sales recorded for this browser trip.');
        RETURN;
    END IF;

    IF v_trip_fuel_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel type could not be determined for this browser trip.');
        RETURN;
    END IF;

    -- 8. Allocation Ratio
    v_allocation_ratio := v_payment_collection_amount / v_total_public_sales;

    -- 9. Determine is_invoice_split
    v_is_invoice_split := v_is_cash;

    -- 10. Build Lines Temp Table
    CREATE TEMP TABLE IF NOT EXISTS temp_browser_pub_inv_lines (
        idx INT PRIMARY KEY,
        product_id INT,
        product_name TEXT,
        quantity FLOAT,
        price_unit FLOAT,
        subtotal FLOAT,
        tax_ids JSONB
    ) ON COMMIT DROP;
    DELETE FROM temp_browser_pub_inv_lines;

    INSERT INTO temp_browser_pub_inv_lines (idx, product_id, product_name, quantity, price_unit, subtotal, tax_ids)
    SELECT
        1 AS idx,
        p.id AS product_id,
        p.name AS product_name,
        ROUND((v_total_public_qty * v_allocation_ratio)::numeric, 4)::FLOAT AS quantity,
        ROUND((v_total_public_sales / v_total_public_qty)::numeric, 2)::FLOAT AS price_unit,
        ROUND((
            ROUND((v_total_public_qty * v_allocation_ratio)::numeric, 4) *
            ROUND((v_total_public_sales / v_total_public_qty)::numeric, 2)
        )::numeric, 2)::FLOAT AS subtotal,
        COALESCE(
            (
                SELECT jsonb_agg(ptr.tax_id)
                FROM product_tax_rel ptr
                JOIN account_tax at ON at.id = ptr.tax_id
                LEFT JOIN account_tax_type tt ON tt.id = at.type_id
                WHERE ptr.product_id = p.id
                  AND COALESCE(at.is_active, true) = true
                  AND LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%sale%'
            ),
            '[]'::jsonb
        ) AS tax_ids
    FROM product_product p
    WHERE p.id = v_trip_fuel_type_id;

    DELETE FROM temp_browser_pub_inv_lines WHERE quantity <= 0 OR subtotal <= 0;

    SELECT COUNT(*) INTO v_line_count FROM temp_browser_pub_inv_lines;
    IF v_line_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No valid invoice lines could be generated for this browser trip.');
        RETURN;
    END IF;

    SELECT COALESCE(SUM(subtotal), 0.0) INTO v_running_subtotal FROM temp_browser_pub_inv_lines;
    v_diff := ROUND((v_payment_collection_amount - v_running_subtotal)::numeric, 2)::FLOAT;
    IF v_diff <> 0 THEN
        UPDATE temp_browser_pub_inv_lines
        SET subtotal = subtotal + v_diff,
            quantity = CASE WHEN price_unit > 0 THEN ROUND(((subtotal + v_diff) / price_unit)::numeric, 4)::FLOAT ELSE quantity END
        WHERE idx = v_line_count;
        v_running_subtotal := ROUND(v_payment_collection_amount::numeric, 2)::FLOAT;
    END IF;

    -- 11. Fetch Helper IDs & Fuel Invoice Type ID for Browser Public Sales
    SELECT id INTO v_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'invoice' LIMIT 1;
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    SELECT id INTO v_fuel_invoice_type_id
    FROM account_move_fuel_invoice_type_master
    WHERE LOWER(TRIM(code)) = 'browser_public_sales'
       OR LOWER(TRIM(name)) = 'fuel browser (public sales)'
    LIMIT 1;

    IF v_fuel_invoice_type_id IS NULL THEN
        INSERT INTO account_move_fuel_invoice_type_master (code, name)
        VALUES ('browser_public_sales', 'Fuel Browser (Public Sales)')
        RETURNING id INTO v_fuel_invoice_type_id;
    END IF;

    IF v_type_id IS NULL OR v_confirmed_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice configuration missing.');
        RETURN;
    END IF;

    -- 12. Generate Sequence Name & Prefix according to Browser Public Sales type
    v_year := TO_CHAR(CURRENT_DATE, 'YYYY');
    v_prefix := NULL;

    IF v_fuel_invoice_type_id IS NOT NULL THEN
        SELECT NULLIF(TRIM(fs.browser_public_sales_invoice_code), '')
        INTO v_prefix
        FROM industry fs
        WHERE fs.id = v_industry_id;
    END IF;

    IF v_prefix IS NULL THEN
        v_prefix := 'INV';
    END IF;

    BEGIN
        v_name := public.get_next_account_move_sequence(
            v_industry_id,
            v_type_id,
            v_prefix,
            v_year,
            0
        );
        v_next_number := COALESCE(SUBSTRING(v_name FROM '/([0-9]+)$')::INT, 1);

        IF v_is_cash THEN
            v_name := v_name || '-1';
        END IF;

        -- 13. Insert account_move Record in Confirmed State
        INSERT INTO account_move (
            name,
            type_id,
            fuel_invoice_type_id,
            move_date,
            state_id,
            shift_id,
            browser_id,
            browser_payment_history_id,
            industry_id,
            filler_id,
            mobile_user_id,
            tax_included,
            is_invoice_split,
            split_sequence
        ) VALUES (
            v_name,
            v_type_id,
            v_fuel_invoice_type_id,
            CURRENT_DATE,
            v_confirmed_state_id,
            v_shift_id,
            v_browser_id,
            v_payment_history_id,
            v_industry_id,
            v_invoice_filler_id,
            v_default_customer_id,
            TRUE,
            v_is_invoice_split,
            CASE WHEN v_is_invoice_split THEN 1 ELSE NULL END
        ) RETURNING id INTO new_id;

        -- 14. Insert Lines & Taxes
        FOR v_line_rec IN SELECT * FROM temp_browser_pub_inv_lines ORDER BY idx ASC
        LOOP
            l_product_id := v_line_rec.product_id;
            l_qty := v_line_rec.quantity;
            l_price := v_line_rec.price_unit;
            l_subtotal := v_line_rec.subtotal;
            l_tax_ids := v_line_rec.tax_ids;

            l_tax_pct := 0.0;
            l_tax_min_unit := 0.0;
            IF jsonb_array_length(l_tax_ids) > 0 THEN
                SELECT COALESCE(SUM(percentage), 0.0), COALESCE(SUM(min_unit_tax), 0.0)
                INTO l_tax_pct, l_tax_min_unit
                FROM account_tax
                WHERE id IN (SELECT (jsonb_array_elements_text(l_tax_ids))::INT);
            END IF;

            IF l_tax_pct > 0.0 OR l_tax_min_unit > 0.0 THEN
                t_p_tax := ROUND((l_subtotal - (l_subtotal / (1.0 + (l_tax_pct / 100.0))))::numeric, 2)::FLOAT;
                t_m_tax := ROUND((l_qty * l_tax_min_unit)::numeric, 2)::FLOAT;

                IF t_p_tax > t_m_tax THEN
                    l_tax_amt := t_p_tax;
                ELSE
                    l_tax_amt := t_m_tax;
                END IF;

                l_untaxed := ROUND((l_subtotal - l_tax_amt)::numeric, 2)::FLOAT;
            ELSE
                l_untaxed := l_subtotal;
                l_tax_amt := 0.0;
            END IF;

            INSERT INTO account_move_line (
                move_id,
                product_id,
                account_id,
                name,
                quantity,
                price,
                untaxed_amount,
                tax_amount,
                subtotal,
                line_type,
                exclude_from_invoice_tab
            ) VALUES (
                new_id,
                l_product_id,
                (SELECT default_sales_account_id FROM industry WHERE id = v_industry_id),
                'Fuel Browser Public Sales',
                l_qty,
                l_price,
                l_untaxed,
                l_tax_amt,
                l_subtotal,
                'product',
                FALSE
            ) RETURNING id INTO new_line_id;

            IF jsonb_array_length(l_tax_ids) > 0 THEN
                INSERT INTO account_tax_rel (tax_id, move_line_id)
                SELECT (jsonb_array_elements_text(l_tax_ids))::INT, new_line_id;
            END IF;
        END LOOP;

        -- 15. Complete process of is_invoice_split (Create account_move_split record if cash flow)
        IF v_is_invoice_split THEN
            INSERT INTO account_move_split (
                original_move_id,
                shift_id,
                browser_id,
                browser_payment_history_id,
                split_amount,
                total_amount,
                number_of_splits,
                base_sequence,
                created_at,
                updated_at
            ) VALUES (
                new_id,
                v_shift_id,
                v_browser_id,
                v_payment_history_id,
                v_running_subtotal,
                v_running_subtotal,
                1,
                v_next_number,
                NOW() AT TIME ZONE 'UTC',
                NOW() AT TIME ZONE 'UTC'
            ) RETURNING id INTO v_split_id;

            UPDATE account_move
            SET split_id = v_split_id
            WHERE id = new_id;
        END IF;

        -- 16. Generate draft accounting journal items before payment registration
        DECLARE
            v_browser_inv_res JSONB := jsonb_build_object('accounting_origin', local_input->>'accounting_origin');
        BEGIN
            CALL public.generate_draft_invoice_journal_items(new_id, v_browser_inv_res);
            IF COALESCE((v_browser_inv_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                RAISE EXCEPTION '%', COALESCE(v_browser_inv_res->>'message', 'Browser public sales invoice journal generation failed.');
            END IF;
        END;

        -- Register Payment
        v_payment_payload := jsonb_build_object(
            'move_id', new_id,
            'amount', v_running_subtotal,
            'payment_type_id', v_payment_type_id,
            'industry_id', v_industry_id,
            'mobile_user_id', v_default_customer_id,
            'browser_id', v_browser_id,
            'shift_id', v_shift_id,
            'payment_date', CURRENT_DATE::TEXT,
            'accounting_origin', local_input->>'accounting_origin'
        );

        CALL public.register_account_move_payment(v_payment_payload);

        IF COALESCE((v_payment_payload->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
            RAISE EXCEPTION '%', COALESCE(v_payment_payload->>'message', 'Failed to register payment on browser public invoice.');
        END IF;

        v_payment_id := (v_payment_payload->'data'->>'id')::INT;

        IF v_payment_id IS NOT NULL THEN
            UPDATE fuel_browser_payment_history
            SET account_payment_id = v_payment_id
            WHERE id = ANY(v_payment_history_ids)
              AND account_payment_id IS NULL;

            UPDATE attachments
            SET payment_id = v_payment_id
            WHERE browser_payment_history_id = ANY(v_payment_history_ids)
              AND payment_id IS NULL;
        END IF;

        -- Post VAT Ledger entries
        IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_vat_ledger_for_move') THEN
            CALL public.post_vat_ledger_for_move(new_id);
        END IF;

    EXCEPTION WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', SQLERRM);
        RETURN;
    END;

    -- 17. Return Final Success Result
    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Browser public payment invoice created and payment registered successfully.',
        'data', jsonb_build_object(
            'invoice_id', new_id,
            'invoice_name', v_name,
            'split_id', v_split_id,
            'payment_id', v_payment_id,
            'payment_type_id', v_payment_type_id,
            'payment_type_name', v_pt_name,
            'is_cash', v_is_cash,
            'payment_collection_amount', v_running_subtotal,
            'is_invoice_split', v_is_invoice_split
        )
    );
END;
$BODY$;



-- ============================================================================
-- Direct Journal Entry Draft Creation
-- ============================================================================

DROP PROCEDURE IF EXISTS public.create_journal_entry;
CREATE OR REPLACE PROCEDURE public.create_journal_entry(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_filler_id INT := NULLIF(local_result->>'filler_id', '')::INT;
    v_move_date DATE;
    v_ref TEXT := NULLIF(TRIM(local_result->>'ref'), '');
    v_lines JSONB := local_result->'lines';
    v_entry_type_id INT;
    v_draft_state_id INT;
    v_customer_id INT;
    v_move_id INT;
    v_line JSONB;
    v_account_id INT;
    v_mobile_user_id INT;
    v_line_type TEXT;
    v_debit NUMERIC(14, 2);
    v_credit NUMERIC(14, 2);
    v_line_count INT := 0;
BEGIN
    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;

    IF v_access_scope = 'client' AND (v_industry_id IS NULL OR v_industry_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    IF v_industry_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry not found.');
        RETURN;
    END IF;

    BEGIN
        v_move_date := NULLIF(TRIM(local_result->>'move_date'), '')::DATE;
    EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'move_date must be a valid date in YYYY-MM-DD format.');
        RETURN;
    END;
    IF v_move_date IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'move_date is required.');
        RETURN;
    END IF;

    IF jsonb_typeof(v_lines) IS DISTINCT FROM 'array' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Items must be provided as an array.');
        RETURN;
    END IF;
    IF jsonb_array_length(v_lines) < 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'At least two Journal Items are required.');
        RETURN;
    END IF;

    SELECT id INTO v_entry_type_id
    FROM account_move_type
    WHERE LOWER(TRIM(COALESCE(name, ''))) = 'entry'
       OR LOWER(TRIM(COALESCE(code, ''))) = 'entry'
    ORDER BY id
    LIMIT 1;
    IF v_entry_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The account move type "entry" is not configured.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id
    FROM account_move_state
    WHERE LOWER(TRIM(COALESCE(name, ''))) = 'draft'
       OR LOWER(TRIM(COALESCE(code, ''))) = 'draft'
    ORDER BY id
    LIMIT 1;
    IF v_draft_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'The Draft account move state is not configured.');
        RETURN;
    END IF;

    IF v_industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id INTO v_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_industry_id
          AND LOWER(TRIM(status.name)) = 'active'
          AND sub.mobile_user_id IS NOT NULL
        ORDER BY sub.id DESC
        LIMIT 1;
    END IF;

    FOR v_line IN SELECT value FROM jsonb_array_elements(v_lines)
    LOOP
        BEGIN
            v_account_id := NULLIF(TRIM(v_line->>'account_id'), '')::INT;
            v_mobile_user_id := NULLIF(TRIM(v_line->>'mobile_user_id'), '')::INT;
            v_debit := ROUND(COALESCE(NULLIF(TRIM(v_line->>'debit'), '')::NUMERIC, 0), 2);
            v_credit := ROUND(COALESCE(NULLIF(TRIM(v_line->>'credit'), '')::NUMERIC, 0), 2);
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Item account and amounts must be valid numeric values.');
            RETURN;
        END;

        IF v_account_id IS NULL OR v_account_id <= 0 THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Every Journal Item requires a valid account.');
            RETURN;
        END IF;
        IF v_debit < 0 OR v_credit < 0 OR (v_debit > 0 AND v_credit > 0) OR (v_debit = 0 AND v_credit = 0) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Each Journal Item must have one positive debit or credit amount, not both.');
            RETURN;
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM account_account a
            WHERE a.id = v_account_id
              AND COALESCE(a.is_template, FALSE) = FALSE
              AND COALESCE(a.is_active, TRUE) = TRUE
              AND COALESCE(a.allow_manual_entries, TRUE) = TRUE
              AND CASE
                    WHEN v_access_scope = 'client' THEN a.customer_id = v_customer_id
                    WHEN v_industry_id IS NULL THEN a.industry_id IS NULL AND a.customer_id IS NULL
                    ELSE (
                        (a.industry_id IS NULL AND a.customer_id IS NULL)
                        OR a.industry_id = v_industry_id
                        OR (v_customer_id IS NOT NULL AND a.customer_id = v_customer_id)
                    )
                  END
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Item account is unavailable for this accounting scope or does not allow manual entries.');
            RETURN;
        END IF;

        IF v_mobile_user_id IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM mobile_users WHERE id = v_mobile_user_id
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Item partner not found.');
            RETURN;
        END IF;
        IF v_access_scope = 'client' AND v_mobile_user_id IS NOT NULL AND NOT EXISTS (
            SELECT 1
            FROM mobile_users mu
            WHERE mu.id = v_mobile_user_id
              AND (
                  mu.industry_id = v_industry_id
                  OR EXISTS (
                      SELECT 1 FROM mobile_users_industry_rel rel
                      WHERE rel.mobile_user_id = mu.id AND rel.industry_id = v_industry_id
                  )
              )
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Item partner is not associated with this Industry.');
            RETURN;
        END IF;

        v_line_count := v_line_count + 1;
    END LOOP;

    IF v_line_count < 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'At least two valid Journal Items are required.');
        RETURN;
    END IF;
    INSERT INTO account_move (
        name, type_id, move_date, state_id, industry_id, filler_id, ref
    ) VALUES (
        'New', v_entry_type_id, v_move_date, v_draft_state_id, v_industry_id, v_filler_id, v_ref
    ) RETURNING id INTO v_move_id;

    FOR v_line IN SELECT value FROM jsonb_array_elements(v_lines)
    LOOP
        v_account_id := (v_line->>'account_id')::INT;
        v_mobile_user_id := NULLIF(v_line->>'mobile_user_id', '')::INT;
        v_debit := ROUND(COALESCE(NULLIF(v_line->>'debit', '')::NUMERIC, 0), 2);
        v_credit := ROUND(COALESCE(NULLIF(v_line->>'credit', '')::NUMERIC, 0), 2);
        SELECT CASE LOWER(TRIM(COALESCE(at.code, '')))
            WHEN 'asset_receivable' THEN 'receivable'
            WHEN 'liability_payable' THEN 'payable'
            ELSE 'product'
        END
        INTO v_line_type
        FROM account_account aa
        LEFT JOIN account_type at ON at.id = aa.account_type_id
        WHERE aa.id = v_account_id;
        v_line_type := COALESCE(v_line_type, 'product');

        INSERT INTO account_move_line (
            move_id, account_id, mobile_user_id, name, debit, credit, balance, line_type, exclude_from_invoice_tab
        ) VALUES (
            v_move_id,
            v_account_id,
            v_mobile_user_id,
            NULLIF(TRIM(v_line->>'name'), ''),
            v_debit,
            v_credit,
            v_debit - v_credit,
            v_line_type,
            TRUE
        );
    END LOOP;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Direct Journal Entry created in Draft.',
        'data', jsonb_build_object(
            'id', v_move_id,
            'entry_number', 'New',
            'state_id', v_draft_state_id,
            'state', 'Draft'
        )
    );
END;
$BODY$;


-- Update an existing Direct Journal Entry while it remains in Draft.
DROP PROCEDURE IF EXISTS public.update_journal_entry(JSON);
CREATE OR REPLACE PROCEDURE public.update_journal_entry(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_id INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_industry_id INT;
    v_move_date DATE;
    v_move_date_supplied BOOLEAN := local_result ? 'move_date';
    v_lines JSONB := local_result->'lines';
    v_line JSONB;
    v_line_id INT;
    v_account_id INT;
    v_mobile_user_id INT;
    v_line_type TEXT;
    v_debit NUMERIC(14, 2);
    v_credit NUMERIC(14, 2);
    v_line_count INT := 0;
    v_kept_line_ids INT[] := ARRAY[]::INT[];
    v_move RECORD;
    v_customer_id INT;
BEGIN
    BEGIN
        v_id := NULLIF(TRIM(local_result->>'move_id'), '')::INT;
        v_industry_id := NULLIF(TRIM(local_result->>'industry_id'), '')::INT;
        IF v_move_date_supplied THEN
            v_move_date := NULLIF(TRIM(local_result->>'move_date'), '')::DATE;
        END IF;
    EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow OR numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Entry ID, Industry ID, or move_date is invalid.');
        RETURN;
    END;

    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Entry ID is required.');
        RETURN;
    END IF;
    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;
    IF v_access_scope = 'client' AND (v_industry_id IS NULL OR v_industry_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Authenticated Industry context is required.');
        RETURN;
    END IF;
    IF jsonb_typeof(v_lines) IS DISTINCT FROM 'array' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'At least two Journal Items are required.');
        RETURN;
    END IF;
    IF jsonb_array_length(v_lines) < 2 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'At least two Journal Items are required.');
        RETURN;
    END IF;

    IF v_access_scope = 'client' THEN
        SELECT m.*, ams.name AS state_name, ams.code AS state_code, amt.name AS type_name, amt.code AS type_code
        INTO v_move
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_id AND m.industry_id = v_industry_id
        FOR UPDATE OF m;
    ELSE
        SELECT m.*, ams.name AS state_name, ams.code AS state_code, amt.name AS type_name, amt.code AS type_code
        INTO v_move
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_id
        FOR UPDATE OF m;
    END IF;

    IF v_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', CASE WHEN v_access_scope = 'client' THEN 'Journal Entry not found for this Industry.' ELSE 'Journal Entry not found.' END);
        RETURN;
    END IF;
    IF LOWER(TRIM(COALESCE(v_move.state_name, ''))) <> 'draft'
       AND LOWER(TRIM(COALESCE(v_move.state_code, ''))) <> 'draft' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Only Draft Journal Entries can be updated.');
        RETURN;
    END IF;
    IF LOWER(TRIM(COALESCE(v_move.type_name, ''))) <> 'entry'
       AND LOWER(TRIM(COALESCE(v_move.type_code, ''))) <> 'entry' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'The account move is not a Direct Journal Entry.');
        RETURN;
    END IF;
    IF v_move.from_payment_type_id IS NOT NULL OR v_move.to_payment_type_id IS NOT NULL
       OR v_move.payment_history_id IS NOT NULL OR v_move.product_payment_history_id IS NOT NULL
       OR v_move.vehicle_id IS NOT NULL OR v_move.shift_id IS NOT NULL OR v_move.browser_id IS NOT NULL
       OR v_move.browser_day_id IS NOT NULL OR v_move.daily_operation_id IS NOT NULL
       OR v_move.fuel_invoice_type_id IS NOT NULL OR v_move.subscription_id IS NOT NULL
       OR v_move.split_id IS NOT NULL OR COALESCE(v_move.is_invoice_split, FALSE)
       OR v_move.statement_id IS NOT NULL OR v_move.tax_statement_id IS NOT NULL
       OR v_move.reversed_entry_id IS NOT NULL OR v_move.mobile_user_id IS NOT NULL
       OR EXISTS (SELECT 1 FROM account_payment p WHERE p.move_id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Only Direct Journal Entries can be updated through this workflow.');
        RETURN;
    END IF;

    IF v_access_scope = 'client' OR v_move.industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id INTO v_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = CASE WHEN v_access_scope = 'client' THEN v_industry_id ELSE v_move.industry_id END
          AND LOWER(TRIM(status.name)) = 'active'
          AND sub.mobile_user_id IS NOT NULL
        ORDER BY sub.id DESC
        LIMIT 1;
    END IF;

    PERFORM id FROM account_move_line WHERE move_id = v_id FOR UPDATE;

    FOR v_line IN SELECT value FROM jsonb_array_elements(v_lines)
    LOOP
        BEGIN
            v_line_id := NULLIF(TRIM(v_line->>'id'), '')::INT;
            v_account_id := NULLIF(TRIM(v_line->>'account_id'), '')::INT;
            v_mobile_user_id := NULLIF(TRIM(v_line->>'mobile_user_id'), '')::INT;
            v_debit := ROUND(COALESCE(NULLIF(TRIM(v_line->>'debit'), '')::NUMERIC, 0), 2);
            v_credit := ROUND(COALESCE(NULLIF(TRIM(v_line->>'credit'), '')::NUMERIC, 0), 2);
        EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Item ID, account, and amounts must be valid numeric values.');
            RETURN;
        END;

        IF v_line_id IS NOT NULL THEN
            IF v_line_id <= 0 OR NOT EXISTS (SELECT 1 FROM account_move_line WHERE id = v_line_id AND move_id = v_id) THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Item does not belong to this Journal Entry.');
                RETURN;
            END IF;
            IF v_line_id = ANY(v_kept_line_ids) THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Item IDs must be unique.');
                RETURN;
            END IF;
            v_kept_line_ids := array_append(v_kept_line_ids, v_line_id);
        END IF;
        IF v_account_id IS NULL OR v_account_id <= 0 THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Every Journal Item requires a valid account.');
            RETURN;
        END IF;
        IF v_debit < 0 OR v_credit < 0 OR (v_debit > 0 AND v_credit > 0) OR (v_debit = 0 AND v_credit = 0) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Each Journal Item must have one positive debit or credit amount, not both.');
            RETURN;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM account_account a
            WHERE a.id = v_account_id
              AND COALESCE(a.is_template, FALSE) = FALSE
              AND COALESCE(a.is_active, TRUE) = TRUE
              AND COALESCE(a.allow_manual_entries, TRUE) = TRUE
              AND CASE
                    WHEN v_access_scope = 'client' THEN a.customer_id = v_customer_id
                    WHEN v_move.industry_id IS NULL THEN a.industry_id IS NULL AND a.customer_id IS NULL
                    ELSE (a.industry_id IS NULL AND a.customer_id IS NULL)
                      OR a.industry_id = v_move.industry_id
                      OR (v_customer_id IS NOT NULL AND a.customer_id = v_customer_id)
                  END
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Item account is unavailable for this accounting scope or does not allow manual entries.');
            RETURN;
        END IF;
        IF v_mobile_user_id IS NOT NULL AND (
            (v_access_scope = 'admin' AND NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_mobile_user_id))
            OR (v_access_scope = 'client' AND NOT EXISTS (
                SELECT 1 FROM mobile_users mu
                WHERE mu.id = v_mobile_user_id
                  AND (mu.industry_id = v_industry_id OR EXISTS (
                      SELECT 1 FROM mobile_users_industry_rel rel
                      WHERE rel.mobile_user_id = mu.id AND rel.industry_id = v_industry_id
                  ))
            ))
        ) THEN
            result := jsonb_build_object(
                'code', 1,
                'status', FALSE,
                'message', CASE WHEN v_access_scope = 'client'
                    THEN 'Journal Item partner is not associated with this Industry.'
                    ELSE 'Journal Item partner not found.'
                END
            );
            RETURN;
        END IF;
        v_line_count := v_line_count + 1;
    END LOOP;

    IF v_line_count < 2 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'At least two valid Journal Items are required.');
        RETURN;
    END IF;

    IF v_access_scope = 'client' THEN
        UPDATE account_move
        SET move_date = CASE WHEN v_move_date_supplied THEN v_move_date ELSE move_date END,
            ref = CASE WHEN local_result ? 'ref' THEN NULLIF(TRIM(local_result->>'ref'), '') ELSE ref END
        WHERE id = v_id AND industry_id = v_industry_id;
    ELSE
        UPDATE account_move
    SET move_date = CASE WHEN v_move_date_supplied THEN v_move_date ELSE move_date END,
        ref = CASE WHEN local_result ? 'ref' THEN NULLIF(TRIM(local_result->>'ref'), '') ELSE ref END
    WHERE id = v_id;
    END IF;

    FOR v_line IN SELECT value FROM jsonb_array_elements(v_lines)
    LOOP
        v_line_id := NULLIF(TRIM(v_line->>'id'), '')::INT;
        v_account_id := (v_line->>'account_id')::INT;
        v_mobile_user_id := NULLIF(TRIM(v_line->>'mobile_user_id'), '')::INT;
        v_debit := ROUND(COALESCE(NULLIF(TRIM(v_line->>'debit'), '')::NUMERIC, 0), 2);
        v_credit := ROUND(COALESCE(NULLIF(TRIM(v_line->>'credit'), '')::NUMERIC, 0), 2);
        SELECT CASE LOWER(TRIM(COALESCE(at.code, '')))
            WHEN 'asset_receivable' THEN 'receivable'
            WHEN 'liability_payable' THEN 'payable'
            ELSE 'product'
        END
        INTO v_line_type
        FROM account_account aa
        LEFT JOIN account_type at ON at.id = aa.account_type_id
        WHERE aa.id = v_account_id;
        v_line_type := COALESCE(v_line_type, 'product');

        IF v_line_id IS NULL THEN
            INSERT INTO account_move_line (
                move_id, account_id, mobile_user_id, name, debit, credit, balance, line_type, exclude_from_invoice_tab
            ) VALUES (
                v_id, v_account_id, v_mobile_user_id, NULLIF(TRIM(v_line->>'name'), ''),
                v_debit, v_credit, v_debit - v_credit, v_line_type, TRUE
            ) RETURNING id INTO v_line_id;
            v_kept_line_ids := array_append(v_kept_line_ids, v_line_id);
        ELSE
            UPDATE account_move_line
            SET account_id = v_account_id,
                mobile_user_id = v_mobile_user_id,
                name = NULLIF(TRIM(v_line->>'name'), ''),
                debit = v_debit,
                credit = v_credit,
                balance = v_debit - v_credit,
                line_type = v_line_type,
                exclude_from_invoice_tab = TRUE
            WHERE id = v_line_id AND move_id = v_id;
        END IF;
    END LOOP;

    DELETE FROM account_move_line
    WHERE move_id = v_id AND NOT (id = ANY(v_kept_line_ids));

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'message', 'Direct Journal Entry updated successfully.',
        'data', jsonb_build_object('id', v_id, 'name', v_move.name, 'state', 'Draft')
    );
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to update Journal Entry.');
END;
$BODY$;


-- Delete an existing Draft Direct Journal Entry and only its Journal Items.
DROP PROCEDURE IF EXISTS public.delete_journal_entry(JSON);
CREATE OR REPLACE PROCEDURE public.delete_journal_entry(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_id INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_industry_id INT;
    v_move RECORD;
BEGIN
    BEGIN
        v_id := NULLIF(TRIM(local_result->>'move_id'), '')::INT;
        v_industry_id := NULLIF(TRIM(local_result->>'industry_id'), '')::INT;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Entry ID or Industry ID is invalid.');
        RETURN;
    END;

    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Journal Entry ID must be a positive integer.');
        RETURN;
    END IF;
    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;
    IF v_access_scope = 'client' AND (v_industry_id IS NULL OR v_industry_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Authenticated Industry context is required.');
        RETURN;
    END IF;

    IF v_access_scope = 'client' THEN
        SELECT m.*, ams.name AS state_name, ams.code AS state_code, amt.name AS type_name, amt.code AS type_code
        INTO v_move
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_id AND m.industry_id = v_industry_id
        FOR UPDATE OF m;
    ELSE
        SELECT m.*, ams.name AS state_name, ams.code AS state_code, amt.name AS type_name, amt.code AS type_code
        INTO v_move
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_id
        FOR UPDATE OF m;
    END IF;

    IF v_move.id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', FALSE,
            'message', CASE WHEN v_access_scope = 'client'
                THEN 'Journal Entry not found for this Industry.'
                ELSE 'Journal Entry not found.'
            END
        );
        RETURN;
    END IF;
    IF NOT (
        LOWER(TRIM(COALESCE(v_move.state_name, ''))) = 'draft'
        OR LOWER(TRIM(COALESCE(v_move.state_code, ''))) = 'draft'
    ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Only Draft Journal Entries can be deleted.');
        RETURN;
    END IF;
    IF NOT (
        LOWER(TRIM(COALESCE(v_move.type_name, ''))) = 'entry'
        OR LOWER(TRIM(COALESCE(v_move.type_code, ''))) = 'entry'
    ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'The account move is not a Direct Journal Entry.');
        RETURN;
    END IF;
    IF v_move.from_payment_type_id IS NOT NULL OR v_move.to_payment_type_id IS NOT NULL
       OR v_move.payment_history_id IS NOT NULL OR v_move.product_payment_history_id IS NOT NULL
       OR v_move.vehicle_id IS NOT NULL OR v_move.shift_id IS NOT NULL OR v_move.browser_id IS NOT NULL
       OR v_move.browser_day_id IS NOT NULL OR v_move.daily_operation_id IS NOT NULL
       OR v_move.fuel_invoice_type_id IS NOT NULL OR v_move.subscription_id IS NOT NULL
       OR v_move.split_id IS NOT NULL OR COALESCE(v_move.is_invoice_split, FALSE)
       OR v_move.statement_id IS NOT NULL OR v_move.tax_statement_id IS NOT NULL
       OR v_move.reversed_entry_id IS NOT NULL OR v_move.mobile_user_id IS NOT NULL
       OR EXISTS (SELECT 1 FROM account_payment p WHERE p.move_id = v_id)
       OR EXISTS (
           SELECT 1 FROM account_move_line aml
           WHERE aml.move_id = v_id AND aml.tax_statement_id IS NOT NULL
       ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Only unlinked Direct Journal Entries can be deleted through this workflow.');
        RETURN;
    END IF;

    PERFORM id FROM account_move_line WHERE move_id = v_id FOR UPDATE;

    BEGIN
        DELETE FROM account_move_line WHERE move_id = v_id;
        DELETE FROM account_move WHERE id = v_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Journal Entry was not deleted.';
        END IF;
    EXCEPTION WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to delete Journal Entry because it is referenced by another record.');
        RETURN;
    END;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'message', 'Direct Journal Entry deleted successfully.',
        'move_id', v_id
    );
END;
$BODY$;


-- ============================================================================
-- Internal Transfer Move Stored Procedures
-- ============================================================================

DROP PROCEDURE IF EXISTS public.create_internal_transfer_move;
CREATE OR REPLACE PROCEDURE public.create_internal_transfer_move(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_from_pt_id INT := (local_result ->> 'from_payment_type_id')::INT;
    v_to_pt_id INT := (local_result ->> 'to_payment_type_id')::INT;
    v_amount NUMERIC(14, 2) := ROUND((local_result ->> 'amount')::NUMERIC, 2);
    v_date DATE := COALESCE((local_result ->> 'date')::DATE, CURRENT_DATE);
    v_narration TEXT := NULLIF(TRIM(local_result ->> 'narration'), '');

    v_from_pt RECORD;
    v_to_pt RECORD;
    v_entry_type_id INT;
    v_draft_state_id INT;
    v_confirmed_state_id INT;
    v_new_move_id INT;
    v_is_confirm BOOLEAN := COALESCE((local_result ->> 'confirm')::BOOLEAN, FALSE);
    v_year VARCHAR(4);
    v_prefix VARCHAR := 'TRF';
    v_next_number INT;
    v_name VARCHAR := 'New';
BEGIN
    -- 1. Basic Parameter Validations
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    IF v_from_pt_id IS NULL OR v_from_pt_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_payment_type_id is required.');
        RETURN;
    END IF;

    IF v_to_pt_id IS NULL OR v_to_pt_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'to_payment_type_id is required.');
        RETURN;
    END IF;

    IF v_from_pt_id = v_to_pt_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Source payment method and Destination payment method cannot be the same.');
        RETURN;
    END IF;

    IF v_amount IS NULL OR v_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Transfer amount must be greater than zero.');
        RETURN;
    END IF;

    -- 2. Verify Source & Destination Payment Methods and Accounts
    SELECT id, name, account_id INTO v_from_pt FROM payment_type WHERE id = v_from_pt_id;
    IF v_from_pt.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Source payment method not found.');
        RETURN;
    END IF;

    IF v_from_pt.account_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account is not configured for source payment method: ' || v_from_pt.name);
        RETURN;
    END IF;

    SELECT id, name, account_id INTO v_to_pt FROM payment_type WHERE id = v_to_pt_id;
    IF v_to_pt.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Destination payment method not found.');
        RETURN;
    END IF;

    IF v_to_pt.account_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account is not configured for destination payment method: ' || v_to_pt.name);
        RETURN;
    END IF;

    -- 3. Resolve Move Type and State
    SELECT id INTO v_entry_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'entry' OR LOWER(TRIM(code)) = 'entry' LIMIT 1;
    IF v_entry_type_id IS NULL THEN
        SELECT id INTO v_entry_type_id FROM account_move_type ORDER BY id ASC LIMIT 1;
    END IF;

    SELECT id INTO v_draft_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'draft' LIMIT 1;
    IF v_draft_state_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Draft state not found in account_move_state.');
        RETURN;
    END IF;

    IF v_is_confirm IS TRUE THEN
        SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;
        IF v_confirmed_state_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Confirmed state not found in account_move_state.');
            RETURN;
        END IF;

        v_year := TO_CHAR(COALESCE(v_date, CURRENT_DATE), 'YYYY');

        -- Generate isolated per-station sequence number
        v_name := public.get_next_account_move_sequence(
            v_industry_id,
            v_entry_type_id,
            v_prefix,
            v_year,
            5
        );
    END IF;

    -- 4. Insert account_move Header (Draft or Confirmed)
    INSERT INTO account_move (
        name,
        type_id,
        move_date,
        state_id,
        industry_id,
        from_payment_type_id,
        to_payment_type_id,
        narration,
        ref
    ) VALUES (
        v_name,
        v_entry_type_id,
        v_date,
        CASE WHEN v_is_confirm THEN v_confirmed_state_id ELSE v_draft_state_id END,
        v_industry_id,
        v_from_pt_id,
        v_to_pt_id,
        COALESCE(v_narration, 'Internal Transfer from ' || v_from_pt.name || ' to ' || v_to_pt.name),
        CASE WHEN v_is_confirm THEN v_name ELSE 'Draft Transfer' END
    ) RETURNING id INTO v_new_move_id;

    -- 5. Insert Source Move Line (CREDIT / Outflow)
    INSERT INTO account_move_line (
        move_id,
        account_id,
        name,
        debit,
        credit,
        balance,
        line_type,
        exclude_from_invoice_tab
    ) VALUES (
        v_new_move_id,
        v_from_pt.account_id,
        'Transfer to ' || v_to_pt.name,
        0.00,
        v_amount,
        -v_amount,
        'liquidity',
        TRUE
    );

    -- 6. Insert Destination Move Line (DEBIT / Inflow)
    INSERT INTO account_move_line (
        move_id,
        account_id,
        name,
        debit,
        credit,
        balance,
        line_type,
        exclude_from_invoice_tab
    ) VALUES (
        v_new_move_id,
        v_to_pt.account_id,
        'Transfer from ' || v_from_pt.name,
        v_amount,
        0.00,
        v_amount,
        'liquidity',
        TRUE
    );

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', v_new_move_id,
        'name', v_name,
        'state_id', CASE WHEN v_is_confirm THEN v_confirmed_state_id ELSE v_draft_state_id END,
        'message', CASE WHEN v_is_confirm THEN 'Internal transfer confirmed successfully.' ELSE 'Internal transfer created in draft successfully.' END
    );
END;
$BODY$;


-- ============================================================================
-- Get Internal Transfer Form
-- ============================================================================

DROP PROCEDURE IF EXISTS public.get_internal_transfer_form;
CREATE OR REPLACE PROCEDURE public.get_internal_transfer_form(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_record JSONB;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Transfer ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            m.id,
            m.name,
            m.move_date AS date,
            m.industry_id,
            m.from_payment_type_id,
            pt_from.name AS from_payment_type_name,
            m.to_payment_type_id,
            pt_to.name AS to_payment_type_name,
            ams.name AS state,
            COALESCE(
                (SELECT SUM(debit) FROM account_move_line WHERE move_id = m.id AND line_type = 'liquidity'),
                0.00
            ) AS amount,
            m.narration,
            COALESCE(
                (
                    SELECT jsonb_agg(
                        jsonb_build_object(
                            'id', aml.id,
                            'account_id', aml.account_id,
                            'account_name', aa.name,
                            'account_code', aa.code,
                            'name', aml.name,
                            'debit', aml.debit,
                            'credit', aml.credit,
                            'line_type', aml.line_type
                        ) ORDER BY aml.credit DESC, aml.debit DESC
                    )
                    FROM account_move_line aml
                    LEFT JOIN account_account aa ON aa.id = aml.account_id
                    WHERE aml.move_id = m.id
                ),
                '[]'::jsonb
            ) AS journal_items
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN payment_type pt_from ON pt_from.id = m.from_payment_type_id
        LEFT JOIN payment_type pt_to ON pt_to.id = m.to_payment_type_id
        WHERE m.id = v_id
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
    ) t;

    IF v_record IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal transfer record not found.');
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    END IF;
END;
$BODY$;



-- ============================================================================
-- Get Internal Transfer Move List
-- ============================================================================

DROP PROCEDURE IF EXISTS public.get_internal_transfer_list;
CREATE OR REPLACE PROCEDURE public.get_internal_transfer_list(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_from_pt_id INT := (local_result ->> 'from_payment_type_id')::INT;
    v_to_pt_id INT := (local_result ->> 'to_payment_type_id')::INT;
    v_pt_id INT := (local_result ->> 'payment_type_id')::INT;
    v_search TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    v_date DATE := (local_result ->> 'date')::DATE;
    v_from_date DATE := (local_result ->> 'from_date')::DATE;
    v_to_date DATE := (local_result ->> 'to_date')::DATE;
    v_page INT := COALESCE(NULLIF((local_result ->> 'page')::INT, 0), 1);
    v_limit INT := COALESCE((local_result ->> 'limit')::INT, 80);
    v_offset INT;
    v_total_records INT := 0;
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    SELECT COUNT(m.id)
    INTO v_total_records
    FROM account_move m
    LEFT JOIN payment_type pt_from ON pt_from.id = m.from_payment_type_id
    LEFT JOIN payment_type pt_to ON pt_to.id = m.to_payment_type_id
    WHERE m.from_payment_type_id IS NOT NULL
      AND m.to_payment_type_id IS NOT NULL
      AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
      AND (v_from_pt_id IS NULL OR m.from_payment_type_id = v_from_pt_id)
      AND (v_to_pt_id IS NULL OR m.to_payment_type_id = v_to_pt_id)
      AND (v_pt_id IS NULL OR m.from_payment_type_id = v_pt_id OR m.to_payment_type_id = v_pt_id)
      AND (v_date IS NULL OR m.move_date = v_date)
      AND (v_from_date IS NULL OR m.move_date >= v_from_date)
      AND (v_to_date IS NULL OR m.move_date <= v_to_date)
      AND (
          v_search IS NULL
          OR m.name ILIKE '%' || v_search || '%'
          OR pt_from.name ILIKE '%' || v_search || '%'
          OR pt_to.name ILIKE '%' || v_search || '%'
      );

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', t.id,
                'name', t.name,
                'date', t.move_date,
                'amount', t.amount,
                'from_payment_type_id', t.from_payment_type_id,
                'source_payment', t.source_payment,
                'to_payment_type_id', t.to_payment_type_id,
                'to_payment', t.to_payment,
                'state', t.state
            )
        ),
        '[]'::jsonb
    )
    INTO v_records
    FROM (
        SELECT
            m.id,
            m.name,
            m.move_date,
            ams.name AS state,
            m.from_payment_type_id,
            pt_from.name AS source_payment,
            m.to_payment_type_id,
            pt_to.name AS to_payment,
            COALESCE(
                (SELECT SUM(aml.debit) FROM account_move_line aml WHERE aml.move_id = m.id AND aml.line_type = 'liquidity'),
                0.00
            ) AS amount
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN payment_type pt_from ON pt_from.id = m.from_payment_type_id
        LEFT JOIN payment_type pt_to ON pt_to.id = m.to_payment_type_id
        WHERE m.from_payment_type_id IS NOT NULL
          AND m.to_payment_type_id IS NOT NULL
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (v_from_pt_id IS NULL OR m.from_payment_type_id = v_from_pt_id)
          AND (v_to_pt_id IS NULL OR m.to_payment_type_id = v_to_pt_id)
          AND (v_pt_id IS NULL OR m.from_payment_type_id = v_pt_id OR m.to_payment_type_id = v_pt_id)
          AND (v_date IS NULL OR m.move_date = v_date)
          AND (v_from_date IS NULL OR m.move_date >= v_from_date)
          AND (v_to_date IS NULL OR m.move_date <= v_to_date)
          AND (
              v_search IS NULL
              OR m.name ILIKE '%' || v_search || '%'
              OR pt_from.name ILIKE '%' || v_search || '%'
              OR pt_to.name ILIKE '%' || v_search || '%'
          )
        ORDER BY m.move_date DESC, m.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'records', v_records,
            'total_records', v_total_records,
            'page', v_page,
            'limit', v_limit
        )
    );
END;
$BODY$;



-- ============================================================================
-- Update Internal Transfer Move
-- ============================================================================

DROP PROCEDURE IF EXISTS public.update_internal_transfer_move;
CREATE OR REPLACE PROCEDURE public.update_internal_transfer_move(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_from_pt_id INT;
    v_to_pt_id INT;
    v_amount NUMERIC(14, 2);
    v_date DATE;
    v_narration TEXT;

    v_existing_move RECORD;
    v_from_pt RECORD;
    v_to_pt RECORD;
    v_from_balance NUMERIC(14, 2) := 0.00;
BEGIN
    -- Check if ID is provided
    IF (local_result ->> 'id') IS NULL AND (local_result ->> 'rec_id') IS NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'No ID provided, no action taken.');
        RETURN;
    END IF;

    v_id := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);

    -- If ID is null, don't update at all
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'No action taken.');
        RETURN;
    END IF;

    -- If ID is 0, delete the record from table
    IF v_id = 0 THEN
        DELETE FROM account_move_line WHERE move_id = v_id;
        DELETE FROM account_move WHERE id = v_id;
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Internal transfer deleted successfully.');
        RETURN;
    END IF;

    -- 2. Verify Existing Record
    SELECT id, name, move_date, industry_id, from_payment_type_id, to_payment_type_id, state_id, narration
    INTO v_existing_move
    FROM account_move
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    IF v_existing_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal transfer record not found.');
        RETURN;
    END IF;

    -- 3. Resolve Fields (Update only what came, keep existing otherwise)
    v_from_pt_id := COALESCE((local_result ->> 'from_payment_type_id')::INT, v_existing_move.from_payment_type_id);
    v_to_pt_id := COALESCE((local_result ->> 'to_payment_type_id')::INT, v_existing_move.to_payment_type_id);

    IF (local_result ->> 'amount') IS NOT NULL THEN
        v_amount := ROUND((local_result ->> 'amount')::NUMERIC, 2);
    ELSE
        SELECT COALESCE(SUM(debit), 0.00) INTO v_amount
        FROM account_move_line
        WHERE move_id = v_id AND line_type = 'liquidity' AND debit > 0;
    END IF;

    IF (local_result ->> 'date') IS NOT NULL THEN
        v_date := (local_result ->> 'date')::DATE;
    ELSE
        v_date := v_existing_move.move_date;
    END IF;

    IF (local_result::jsonb ? 'narration') THEN
        v_narration := NULLIF(TRIM(local_result ->> 'narration'), '');
    ELSE
        v_narration := v_existing_move.narration;
    END IF;

    -- Validation on resolved values
    IF v_from_pt_id = v_to_pt_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Source payment method and Destination payment method cannot be the same.');
        RETURN;
    END IF;

    IF v_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Transfer amount must be greater than zero.');
        RETURN;
    END IF;

    -- 4. Verify Payment Methods and Chart of Accounts
    SELECT id, name, account_id INTO v_from_pt FROM payment_type WHERE id = v_from_pt_id;
    IF v_from_pt.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Source payment method not found.');
        RETURN;
    END IF;

    IF v_from_pt.account_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account is not configured for source payment method: ' || v_from_pt.name);
        RETURN;
    END IF;

    SELECT id, name, account_id INTO v_to_pt FROM payment_type WHERE id = v_to_pt_id;
    IF v_to_pt.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Destination payment method not found.');
        RETURN;
    END IF;

    IF v_to_pt.account_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account is not configured for destination payment method: ' || v_to_pt.name);
        RETURN;
    END IF;

    -- 5. Calculate Source Balance Excluding Current Move
    SELECT COALESCE(SUM(ROUND((aml.debit - aml.credit)::numeric, 2)), 0.00)
    INTO v_from_balance
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_payment p ON p.move_id = m.id
    WHERE (
        (p.payment_type_id = v_from_pt_id AND aml.line_type = 'liquidity')
        OR (p.id IS NULL AND m.from_payment_type_id = v_from_pt_id AND aml.credit > 0 AND aml.line_type = 'liquidity')
        OR (p.id IS NULL AND m.to_payment_type_id = v_from_pt_id AND aml.debit > 0 AND aml.line_type = 'liquidity')
    )
      AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
      AND LOWER(TRIM(COALESCE(ams.name, ''))) IN ('posted', 'confirmed')
      AND m.id <> v_id;

    IF v_from_balance < v_amount THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Insufficient balance in source payment method (' || v_from_pt.name || '). Available balance: ' || v_from_balance::TEXT || ', requested transfer: ' || v_amount::TEXT || '.'
        );
        RETURN;
    END IF;

    -- 6. Update account_move Header
    UPDATE account_move
    SET
        from_payment_type_id = v_from_pt_id,
        to_payment_type_id = v_to_pt_id,
        move_date = v_date,
        narration = v_narration
    WHERE id = v_id;

    -- 7. Replace account_move_lines with updated values
    DELETE FROM account_move_line WHERE move_id = v_id;

    -- Source Move Line (CREDIT / Outflow)
    INSERT INTO account_move_line (
        move_id,
        account_id,
        name,
        debit,
        credit,
        balance,
        line_type,
        exclude_from_invoice_tab
    ) VALUES (
        v_id,
        v_from_pt.account_id,
        'Transfer to ' || v_to_pt.name,
        0.00,
        v_amount,
        -v_amount,
        'liquidity',
        TRUE
    );

    -- Destination Move Line (DEBIT / Inflow)
    INSERT INTO account_move_line (
        move_id,
        account_id,
        name,
        debit,
        credit,
        balance,
        line_type,
        exclude_from_invoice_tab
    ) VALUES (
        v_id,
        v_to_pt.account_id,
        'Transfer from ' || v_from_pt.name,
        v_amount,
        0.00,
        v_amount,
        'liquidity',
        TRUE
    );

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Internal transfer updated successfully.'
    );
END;
$BODY$;



-- ============================================================================
-- Delete Internal Transfer Move
-- ============================================================================

DROP PROCEDURE IF EXISTS public.delete_internal_transfer_move;
CREATE OR REPLACE PROCEDURE public.delete_internal_transfer_move(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_exists INT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Transfer ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_exists
    FROM account_move
    WHERE id = v_id
      AND from_payment_type_id IS NOT NULL
      AND to_payment_type_id IS NOT NULL
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    IF v_exists IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal transfer record not found.');
        RETURN;
    END IF;

    -- Delete move lines then the move header
    DELETE FROM account_move_line WHERE move_id = v_id;
    DELETE FROM account_move WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Internal transfer deleted successfully.'
    );
END;
$BODY$;


-- Fetch a Partner Ledger preview move while enforcing the caller's scope.
DROP PROCEDURE IF EXISTS public.get_partner_ledger_preview_move(JSONB);
DROP PROCEDURE IF EXISTS public.get_partner_ledger_preview_move(JSON);
CREATE OR REPLACE PROCEDURE public.get_partner_ledger_preview_move(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_move_id INT;
    v_industry_id INT;
    v_user_id INT;
    v_is_admin BOOLEAN := FALSE;
    v_record JSONB;
    v_exists BOOLEAN := FALSE;
BEGIN
    BEGIN
        v_move_id := NULLIF(local_result->>'move_id', '')::INT;
        v_industry_id := NULLIF(local_result->>'industry_id', '')::INT;
        v_user_id := NULLIF(local_result->>'user_id', '')::INT;
        v_is_admin := COALESCE((local_result->>'is_admin')::BOOLEAN, FALSE);
    EXCEPTION
        WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            result := jsonb_build_object(
                'code', 1,
                'status', FALSE,
                'access_status', 400,
                'message', 'A valid move_id is required.'
            );
            RETURN;
    END;

    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object(
            'code', 1,
            'status', FALSE,
            'access_status', 400,
            'message', 'A valid move_id is required.'
        );
        RETURN;
    END IF;

    IF v_is_admin THEN
        SELECT jsonb_build_object(
            'id', m.id,
            'industry_id', m.industry_id,
            'transaction_type', CASE WHEN payment_record.id IS NOT NULL THEN 'Payment' ELSE amt.name END,
            'payment_id', payment_record.id
        )
        INTO v_record
        FROM public.account_move m
        LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
        LEFT JOIN LATERAL (
            SELECT ap.id
            FROM public.account_payment ap
            WHERE ap.move_id = m.id
            ORDER BY ap.id
            LIMIT 1
        ) payment_record ON TRUE
        WHERE m.id = v_move_id
        LIMIT 1;
    ELSE
        IF v_industry_id IS NULL AND v_user_id IS NULL THEN
            result := jsonb_build_object(
                'code', 1,
                'status', FALSE,
                'access_status', 403,
                'message', 'Authenticated fuel station or user is required.'
            );
            RETURN;
        END IF;

        SELECT jsonb_build_object(
            'id', m.id,
            'industry_id', m.industry_id,
            'transaction_type', CASE WHEN payment_record.id IS NOT NULL THEN 'Payment' ELSE amt.name END,
            'payment_id', payment_record.id
        )
        INTO v_record
        FROM public.account_move m
        LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
        LEFT JOIN LATERAL (
            SELECT ap.id
            FROM public.account_payment ap
            WHERE ap.move_id = m.id
            ORDER BY ap.id
            LIMIT 1
        ) payment_record ON TRUE
        WHERE m.id = v_move_id
          AND (
              (v_industry_id IS NOT NULL AND m.industry_id = v_industry_id)
              OR
              (v_user_id IS NOT NULL AND EXISTS (
                  SELECT 1
                  FROM public.mobile_users_industry_rel rel
                  WHERE rel.mobile_user_id = v_user_id
                    AND rel.industry_id = m.industry_id
              ))
          )
        LIMIT 1;
    END IF;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object(
            'code', 0,
            'status', TRUE,
            'access_status', 200,
            'data', v_record
        );
        RETURN;
    END IF;

    SELECT EXISTS(
        SELECT 1 FROM public.account_move WHERE id = v_move_id
    ) INTO v_exists;

    IF v_exists THEN
        result := jsonb_build_object(
            'code', 1,
            'status', FALSE,
            'access_status', 403,
            'message', 'Access denied for this transaction.'
        );
    ELSE
        result := jsonb_build_object(
            'code', 1,
            'status', FALSE,
            'access_status', 404,
            'message', 'Transaction not found.'
        );
    END IF;
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object(
            'code', 1,
            'status', FALSE,
            'access_status', 500,
            'message', 'Unable to validate transaction access.'
        );
END;
$BODY$;


--- Get Aged Receivable Report
DROP PROCEDURE IF EXISTS public.get_aged_receivable_report;
CREATE OR REPLACE PROCEDURE public.get_aged_receivable_report(
    INOUT result json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_industry_id INT := NULLIF(v_payload->>'industry_id', '')::INT;
    v_filler_id INT := NULLIF(v_payload->>'filler_id', '')::INT;
    v_search TEXT := NULLIF(TRIM(v_payload->>'search_word'), '');
    v_page INT := GREATEST(COALESCE(NULLIF(v_payload->>'page', '')::INT, 1), 1);
    v_limit INT := LEAST(GREATEST(COALESCE(NULLIF(v_payload->>'limit', '')::INT, 80), 1), 500);
    v_total_records INT := 0;
    v_total_pages INT := 0;
    v_records JSONB := '[]'::jsonb;
BEGIN
    WITH partials_by_invoice_line AS (
        SELECT pr.debit_move_line_id AS move_line_id,
               SUM(pr.amount)::NUMERIC AS allocated_amount
        FROM account_partial_reconcile pr
        GROUP BY pr.debit_move_line_id
    ),
    invoice_balances AS (
        SELECT
            m.id AS move_id,
            m.mobile_user_id AS customer_id,
            m.industry_id,
            m.filler_id,
            m.due_date,
            SUM(GREATEST(COALESCE(aml.debit, 0) - COALESCE(aml.credit, 0), 0))::NUMERIC AS invoice_amount,
            SUM(GREATEST(
                COALESCE(aml.debit, 0) - COALESCE(aml.credit, 0)
                - COALESCE(pr.allocated_amount, 0),
                0
            ))::NUMERIC AS outstanding_amount
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN account_move_line aml ON aml.move_id = m.id
        LEFT JOIN partials_by_invoice_line pr ON pr.move_line_id = aml.id
        WHERE LOWER(TRIM(COALESCE(amt.name, ''))) IN ('invoice', 'out_invoice', 'client_invoice')
          AND LOWER(TRIM(COALESCE(ams.name, ams.code, ''))) IN ('posted', 'confirmed')
          AND LOWER(TRIM(COALESCE(aml.line_type, ''))) = 'receivable'
          AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = TRUE
          AND COALESCE(aml.debit, 0) > COALESCE(aml.credit, 0)
          AND m.mobile_user_id IS NOT NULL
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
        GROUP BY m.id, m.mobile_user_id, m.industry_id, m.filler_id, m.due_date
    ),
    customer_totals AS (
        SELECT
            mu.id AS customer_id,
            mu.name AS customer_name,
            mu.email,
            mu.mobile_number,
            mu.street,
            mu.city_id,
            mu.state_id,
            COUNT(ib.move_id)::INT AS invoice_count,
            SUM(ib.invoice_amount)::NUMERIC AS total_invoice_amount,
            SUM(ib.invoice_amount - ib.outstanding_amount)::NUMERIC AS total_paid_amount,
            SUM(ib.outstanding_amount)::NUMERIC AS total_outstanding_amount,
            SUM(CASE WHEN ib.due_date >= CURRENT_DATE THEN ib.outstanding_amount ELSE 0 END)::NUMERIC AS due_amount,
            SUM(CASE WHEN ib.due_date < CURRENT_DATE THEN ib.outstanding_amount ELSE 0 END)::NUMERIC AS overdue_amount
        FROM invoice_balances ib
        JOIN mobile_users mu ON mu.id = ib.customer_id
        WHERE ib.outstanding_amount > 0
          AND (v_search IS NULL OR mu.name ILIKE '%' || v_search || '%'
               OR COALESCE(mu.email, '') ILIKE '%' || v_search || '%'
               OR COALESCE(mu.mobile_number, '') ILIKE '%' || v_search || '%')
        GROUP BY mu.id, mu.name, mu.email, mu.mobile_number, mu.street, mu.city_id, mu.state_id
    )
    SELECT COUNT(*)::INT INTO v_total_records FROM customer_totals;

    v_total_pages := CASE WHEN v_total_records = 0 THEN 0 ELSE CEIL(v_total_records::NUMERIC / v_limit)::INT END;

    WITH partials_by_invoice_line AS (
        SELECT pr.debit_move_line_id AS move_line_id,
               SUM(pr.amount)::NUMERIC AS allocated_amount
        FROM account_partial_reconcile pr
        GROUP BY pr.debit_move_line_id
    ),
    invoice_balances AS (
        SELECT
            m.id AS move_id,
            m.mobile_user_id AS customer_id,
            m.industry_id,
            m.filler_id,
            m.due_date,
            SUM(GREATEST(COALESCE(aml.debit, 0) - COALESCE(aml.credit, 0), 0))::NUMERIC AS invoice_amount,
            SUM(GREATEST(
                COALESCE(aml.debit, 0) - COALESCE(aml.credit, 0)
                - COALESCE(pr.allocated_amount, 0),
                0
            ))::NUMERIC AS outstanding_amount
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN account_move_line aml ON aml.move_id = m.id
        LEFT JOIN partials_by_invoice_line pr ON pr.move_line_id = aml.id
        WHERE LOWER(TRIM(COALESCE(amt.name, ''))) IN ('invoice', 'out_invoice', 'client_invoice')
          AND LOWER(TRIM(COALESCE(ams.name, ams.code, ''))) IN ('posted', 'confirmed')
          AND LOWER(TRIM(COALESCE(aml.line_type, ''))) = 'receivable'
          AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = TRUE
          AND COALESCE(aml.debit, 0) > COALESCE(aml.credit, 0)
          AND m.mobile_user_id IS NOT NULL
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
        GROUP BY m.id, m.mobile_user_id, m.industry_id, m.filler_id, m.due_date
    ),
    customer_totals AS (
        SELECT
            mu.id AS customer_id,
            mu.name AS customer_name,
            mu.email,
            mu.mobile_number,
            mu.street,
            mu.city_id,
            mu.state_id,
            COUNT(ib.move_id)::INT AS invoice_count,
            SUM(ib.invoice_amount)::NUMERIC AS total_invoice_amount,
            SUM(ib.invoice_amount - ib.outstanding_amount)::NUMERIC AS total_paid_amount,
            SUM(ib.outstanding_amount)::NUMERIC AS total_outstanding_amount,
            SUM(CASE WHEN ib.due_date >= CURRENT_DATE THEN ib.outstanding_amount ELSE 0 END)::NUMERIC AS due_amount,
            SUM(CASE WHEN ib.due_date < CURRENT_DATE THEN ib.outstanding_amount ELSE 0 END)::NUMERIC AS overdue_amount
        FROM invoice_balances ib
        JOIN mobile_users mu ON mu.id = ib.customer_id
        WHERE ib.outstanding_amount > 0
          AND (v_search IS NULL OR mu.name ILIKE '%' || v_search || '%'
               OR COALESCE(mu.email, '') ILIKE '%' || v_search || '%'
               OR COALESCE(mu.mobile_number, '') ILIKE '%' || v_search || '%')
        GROUP BY mu.id, mu.name, mu.email, mu.mobile_number, mu.street, mu.city_id, mu.state_id
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'customer_id', customer_id,
        'customer_name', customer_name,
        'email', email,
        'mobile_number', mobile_number,
        'street', street,
        'city_id', city_id,
        'state_id', state_id,
        'invoice_count', invoice_count,
        'total_invoice_amount', ROUND(total_invoice_amount, 2),
        'total_paid_amount', ROUND(total_paid_amount, 2),
        'total_outstanding_amount', ROUND(total_outstanding_amount, 2),
        'due_amount', ROUND(due_amount, 2),
        'overdue_amount', ROUND(overdue_amount, 2)
    ) ORDER BY customer_name, customer_id), '[]'::jsonb)
    INTO v_records
    FROM (
        SELECT * FROM customer_totals
        ORDER BY customer_name, customer_id
        LIMIT v_limit OFFSET ((v_page - 1) * v_limit)
    ) paged;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', v_records
    )::json;
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error')::json;
END;
$BODY$;


-- Return all candidate Manual Direct Journal Entry lines for a selected client entry.
-- Origin checks use existing move/payment/statement/transfer/reconciliation links.
DROP PROCEDURE IF EXISTS public.get_client_journal_entry_reconciliation_list;
CREATE OR REPLACE PROCEDURE public.get_client_journal_entry_reconciliation_list(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_move_id INT := NULLIF(local_result->>'move_id', '')::INT;
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_filler_id INT := NULLIF(local_result->>'filler_id', '')::INT;
    v_selected_count INT := 0;
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid selected move_id is required.');
        RETURN;
    END IF;
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid authenticated industry_id is required.');
        RETURN;
    END IF;

    WITH eligible_manual_moves AS MATERIALIZED (
        SELECT m.id AS move_id, m.name AS move_name, m.move_date, m.ref,
               ams.name AS state, m.industry_id, m.filler_id
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        WHERE m.industry_id = v_industry_id
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
          AND (LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(amt.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(ams.code, ''))) IN ('confirmed', 'posted')
               OR LOWER(TRIM(COALESCE(ams.name, ''))) IN ('confirmed', 'posted'))

          -- Exclude payment and internal-transfer origins.
          AND NOT EXISTS (SELECT 1 FROM account_payment ap WHERE ap.move_id = m.id)
          AND m.from_payment_type_id IS NULL
          AND m.to_payment_type_id IS NULL

          -- Exclude tax/VAT statement origins and reversals.
          AND m.tax_statement_id IS NULL
          AND m.statement_id IS NULL
          AND m.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = m.id AND tax_line.tax_statement_id IS NOT NULL
          )

          -- Exclude known operational/document source relationships.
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

          -- Net-off has partial-reconcile links from this move to both an Invoice and a Bill.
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
                    AND (
                        LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note')
                        OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('invoice', 'out_invoice', 'out_refund', 'credit_note', 'credit note', 'customer invoice')
                    )
              )
              AND EXISTS (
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
                    AND (
                        LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund')
                        OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'vendor bill')
                    )
              )
          )
    ),
    selected_move AS MATERIALIZED (
        SELECT * FROM eligible_manual_moves WHERE move_id = v_move_id
    ),
    selected_lines AS MATERIALIZED (
        SELECT aml.id AS selected_move_line_id, aml.account_id,
               aml.mobile_user_id AS partner_id, aml.debit, aml.credit,
               LOWER(TRIM(COALESCE(at.code, ''))) AS account_type
        FROM selected_move sm
        JOIN account_move_line aml ON aml.move_id = sm.move_id
        -- JOIN account_account aa ON aa.id = aml.account_id AND aa.reconcile IS TRUE
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        WHERE aml.mobile_user_id IS NOT NULL
          AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
          AND public.get_account_move_line_residual(aml.id) > 0
          AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
               OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
    ),
    candidate_pairs AS MATERIALIZED (
        SELECT DISTINCT
            cm.move_id,
            cm.move_name,
            cm.move_date,
            cm.ref,
            cm.state,
            candidate_line.id AS move_line_id,
            candidate_line.account_id,
            aa.name AS account_name,
            candidate_line.mobile_user_id AS partner_id,
            partner.name AS partner_name,
            candidate_line.debit,
            candidate_line.credit,
            public.get_account_move_line_residual(candidate_line.id) AS residual_amount,
            candidate_line.line_type,
            selected_line.selected_move_line_id
        FROM selected_move selected_move_header
        JOIN selected_lines selected_line ON TRUE
        JOIN eligible_manual_moves cm ON cm.move_id <> selected_move_header.move_id
        JOIN account_move_line candidate_line ON candidate_line.move_id = cm.move_id
        JOIN account_account aa ON aa.id = candidate_line.account_id
            -- AND aa.reconcile IS TRUE
            AND aa.id = selected_line.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        JOIN mobile_users partner ON partner.id = candidate_line.mobile_user_id
        WHERE candidate_line.mobile_user_id = selected_line.partner_id
          AND LOWER(TRIM(COALESCE(at.code, ''))) = selected_line.account_type
          AND public.get_account_move_line_residual(candidate_line.id) > 0
          AND ((selected_line.debit > 0 AND selected_line.credit = 0
                AND COALESCE(candidate_line.credit, 0) > 0 AND COALESCE(candidate_line.debit, 0) = 0)
               OR (selected_line.credit > 0 AND selected_line.debit = 0
                   AND COALESCE(candidate_line.debit, 0) > 0 AND COALESCE(candidate_line.credit, 0) = 0))
    )
    SELECT
        (SELECT COUNT(*)::INT FROM selected_move),
        COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'move_id', pairs.move_id,
                    'move_name', pairs.move_name,
                    'move_date', pairs.move_date,
                    'ref', pairs.ref,
                    'state', pairs.state,
                    'move_line_id', pairs.move_line_id,
                    'account_id', pairs.account_id,
                    'account_name', pairs.account_name,
                    'partner_id', pairs.partner_id,
                    'partner_name', pairs.partner_name,
                    'debit', pairs.debit,
                    'credit', pairs.credit,
                    'residual_amount', pairs.residual_amount,
                    'line_type', pairs.line_type,
                    'selected_move_line_id', pairs.selected_move_line_id
                ) ORDER BY pairs.move_date DESC NULLS LAST,
                           pairs.move_id DESC,
                           pairs.move_line_id,
                           pairs.selected_move_line_id
            )
            FROM candidate_pairs pairs
        ), '[]'::JSONB)
    INTO v_selected_count, v_records;

    IF v_selected_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected Journal Entry was not found, is not confirmed, or is not an accessible Manual Direct Journal Entry.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
END;
$BODY$;


-- Reconcile matching Receivable/Payable items between two Manual Direct Journal Entries.
DROP PROCEDURE IF EXISTS public.reconcile_client_journal_entry(JSON);
CREATE OR REPLACE PROCEDURE public.reconcile_client_journal_entry(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_selected_move_id INT;
    v_candidate_move_id INT;
    v_industry_id INT := NULLIF(local_result->>'industry_id', '')::INT;
    v_filler_id INT := NULLIF(local_result->>'filler_id', '')::INT;
    v_parent_count INT := 0;
    v_eligible_parent_count INT := 0;
    v_pair RECORD;
    v_selected_residual NUMERIC(14, 2);
    v_candidate_residual NUMERIC(14, 2);
    v_reconcile_result JSON := '{}'::JSON;
    v_reconciled_items JSONB := '[]'::JSONB;
    v_pair_count INT := 0;
    v_pair_data JSONB;
BEGIN
    BEGIN
        v_selected_move_id := NULLIF(local_result->>'selected_move_id', '')::INT;
        v_candidate_move_id := NULLIF(local_result->>'candidate_move_id', '')::INT;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry IDs must be valid positive integers.');
        RETURN;
    END;

    IF v_selected_move_id IS NULL OR v_selected_move_id <= 0
       OR v_candidate_move_id IS NULL OR v_candidate_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected and candidate Journal Entry IDs are required.');
        RETURN;
    END IF;
    IF v_selected_move_id = v_candidate_move_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Two different Journal Entries must be selected.');
        RETURN;
    END IF;
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    -- Lock both parent Journal Entries in a stable order before checking scope.
    PERFORM m.id
    FROM account_move m
    WHERE m.id IN (v_selected_move_id, v_candidate_move_id)
    ORDER BY m.id
    FOR UPDATE;
    SELECT COUNT(*)::INT INTO v_parent_count
    FROM account_move
    WHERE id IN (v_selected_move_id, v_candidate_move_id);
    IF v_parent_count <> 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected or candidate Journal Entry was not found.');
        RETURN;
    END IF;

    -- Use the same Manual Direct Journal Entry origin exclusions as the GET list.
    WITH eligible_manual_moves AS MATERIALIZED (
        SELECT m.id AS move_id
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        WHERE m.id IN (v_selected_move_id, v_candidate_move_id)
          AND m.industry_id = v_industry_id
          AND (v_filler_id IS NULL OR m.filler_id = v_filler_id)
          AND (LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(amt.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(ams.code, ''))) IN ('confirmed', 'posted')
               OR LOWER(TRIM(COALESCE(ams.name, ''))) IN ('confirmed', 'posted'))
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
              AND EXISTS (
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
    )
    SELECT COUNT(*)::INT INTO v_eligible_parent_count
    FROM eligible_manual_moves;

    IF v_eligible_parent_count <> 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Both Journal Entries must be confirmed, accessible Manual Direct Journal Entries for this Industry.');
        RETURN;
    END IF;

    -- Lock all potentially eligible journal items in a stable order, then
    -- recalculate each residual immediately before calling the shared helper.
    PERFORM aml.id
    FROM account_move_line aml
    JOIN account_account aa ON aa.id = aml.account_id
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE aml.move_id IN (v_selected_move_id, v_candidate_move_id)
      AND aml.mobile_user_id IS NOT NULL
      AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
      AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
           OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
    ORDER BY aml.id
    FOR UPDATE OF aml;

    FOR v_pair IN
        WITH eligible_lines AS MATERIALIZED (
            SELECT aml.id, aml.move_id, aml.account_id, aml.mobile_user_id,
                   COALESCE(aml.debit, 0) AS debit,
                   COALESCE(aml.credit, 0) AS credit,
                   LOWER(TRIM(COALESCE(at.code, ''))) AS account_type
            FROM account_move_line aml
            JOIN account_account aa ON aa.id = aml.account_id
            JOIN account_type at ON at.id = aa.account_type_id
            WHERE aml.move_id IN (v_selected_move_id, v_candidate_move_id)
              AND aml.mobile_user_id IS NOT NULL
              AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
              AND public.get_account_move_line_residual(aml.id) > 0
              AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
                   OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
        )
        SELECT debit_line.id AS debit_line_id,
               debit_line.move_id AS debit_move_id,
               credit_line.id AS credit_line_id,
               credit_line.move_id AS credit_move_id,
               debit_line.account_id,
               debit_line.mobile_user_id AS partner_id,
               debit_line.account_type
        FROM eligible_lines debit_line
        JOIN eligible_lines credit_line
          ON credit_line.account_id = debit_line.account_id
         AND credit_line.mobile_user_id = debit_line.mobile_user_id
         AND credit_line.account_type = debit_line.account_type
         AND credit_line.move_id <> debit_line.move_id
        WHERE debit_line.debit > 0 AND debit_line.credit = 0
          AND credit_line.credit > 0 AND credit_line.debit = 0
        ORDER BY debit_line.account_id, debit_line.mobile_user_id,
                 debit_line.id, credit_line.id
    LOOP
        -- Residuals may have changed after earlier pairs were reconciled.
        SELECT public.get_account_move_line_residual(v_pair.debit_line_id),
               public.get_account_move_line_residual(v_pair.credit_line_id)
        INTO v_selected_residual, v_candidate_residual;
        IF v_selected_residual <= 0 OR v_candidate_residual <= 0 THEN
            CONTINUE;
        END IF;

        v_reconcile_result := '{}'::JSON;
        CALL public.reconcile_move_lines(
            v_pair.debit_line_id,
            v_pair.credit_line_id,
            NULL,
            v_reconcile_result
        );
        IF COALESCE((v_reconcile_result::JSONB->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
            RAISE EXCEPTION '%', COALESCE(v_reconcile_result::JSONB->>'message', 'A matching Journal Item pair could not be reconciled.');
        END IF;

        v_pair_data := v_reconcile_result::JSONB->'data';
        v_reconciled_items := v_reconciled_items || jsonb_build_array(
            jsonb_build_object(
                'selected_move_id', v_selected_move_id,
                'candidate_move_id', v_candidate_move_id,
                'selected_move_line_id', CASE WHEN v_pair.debit_move_id = v_selected_move_id THEN v_pair.debit_line_id ELSE v_pair.credit_line_id END,
                'candidate_move_line_id', CASE WHEN v_pair.debit_move_id = v_selected_move_id THEN v_pair.credit_line_id ELSE v_pair.debit_line_id END,
                'account_id', v_pair.account_id,
                'partner_id', v_pair.partner_id,
                'account_type', v_pair.account_type,
                'amount_reconciled', v_pair_data->'amount_reconciled',
                'debit_residual_remaining', v_pair_data->'debit_residual_remaining',
                'credit_residual_remaining', v_pair_data->'credit_residual_remaining',
                'partial_reconcile_id', v_pair_data->'partial_reconcile_id',
                'full_reconcile_id', v_pair_data->'full_reconcile_id'
            )
        );
        v_pair_count := v_pair_count + 1;
    END LOOP;

    IF v_pair_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No matching Receivable or Payable Journal Items were found between the selected Journal Entries.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Journal Entries reconciled successfully.',
        'data', jsonb_build_object(
            'selected_move_id', v_selected_move_id,
            'candidate_move_id', v_candidate_move_id,
            'reconciled_items', v_reconciled_items
        )
    );
EXCEPTION WHEN OTHERS THEN
    -- The exception block rolls back every pair processed in this call before
    -- returning a failure, so partial success is never reported as total failure.
    result := jsonb_build_object(
        'code', 1,
        'status', false,
        'message', SQLERRM
    );
END;
$BODY$;


-- Return candidate Manual Direct Journal Entry lines in the Admin accounting scope.
DROP PROCEDURE IF EXISTS public.get_admin_journal_entry_reconciliation_list(JSON);
CREATE OR REPLACE PROCEDURE public.get_admin_journal_entry_reconciliation_list(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_move_id INT := NULLIF(local_result->>'move_id', '')::INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_selected_count INT := 0;
    v_records JSONB := '[]'::JSONB;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid selected move_id is required.');
        RETURN;
    END IF;
    IF v_access_scope <> 'admin' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid Admin accounting scope is required.');
        RETURN;
    END IF;

    WITH eligible_manual_moves AS MATERIALIZED (
        SELECT m.id AS move_id, m.name AS move_name, m.move_date, m.ref,
               ams.name AS state
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        WHERE m.industry_id IS NULL
          AND (LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(amt.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(ams.code, ''))) IN ('confirmed', 'posted')
               OR LOWER(TRIM(COALESCE(ams.name, ''))) IN ('confirmed', 'posted'))

          -- Exclude payment and internal-transfer origins.
          AND NOT EXISTS (SELECT 1 FROM account_payment ap WHERE ap.move_id = m.id)
          AND m.from_payment_type_id IS NULL
          AND m.to_payment_type_id IS NULL

          -- Exclude tax/VAT statement origins and reversals.
          AND m.tax_statement_id IS NULL
          AND m.statement_id IS NULL
          AND m.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = m.id AND tax_line.tax_statement_id IS NOT NULL
          )

          -- Exclude known operational/document source relationships.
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

          -- The two Netting-off entries link separately to an Invoice or a Bill.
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
    ),
    selected_move AS MATERIALIZED (
        SELECT * FROM eligible_manual_moves WHERE move_id = v_move_id
    ),
    selected_lines AS MATERIALIZED (
        SELECT aml.id AS selected_move_line_id, aml.account_id,
               aml.mobile_user_id AS partner_id, aml.debit, aml.credit,
               LOWER(TRIM(COALESCE(at.code, ''))) AS account_type
        FROM selected_move sm
        JOIN account_move_line aml ON aml.move_id = sm.move_id
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        WHERE aml.mobile_user_id IS NOT NULL
          AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
          AND public.get_account_move_line_residual(aml.id) > 0
          AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
               OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
    ),
    candidate_pairs AS MATERIALIZED (
        SELECT DISTINCT
            candidate_move.move_id,
            candidate_move.move_name,
            candidate_move.move_date,
            candidate_move.ref,
            candidate_move.state,
            candidate_line.id AS move_line_id,
            candidate_line.account_id,
            account.name AS account_name,
            candidate_line.mobile_user_id AS partner_id,
            partner.name AS partner_name,
            candidate_line.debit,
            candidate_line.credit,
            public.get_account_move_line_residual(candidate_line.id) AS residual_amount,
            candidate_line.line_type,
            selected_line.selected_move_line_id
        FROM selected_move selected_header
        JOIN selected_lines selected_line ON TRUE
        JOIN eligible_manual_moves candidate_move ON candidate_move.move_id <> selected_header.move_id
        JOIN account_move_line candidate_line ON candidate_line.move_id = candidate_move.move_id
        JOIN account_account account
          ON account.id = candidate_line.account_id
         AND account.id = selected_line.account_id
        JOIN account_type account_type ON account_type.id = account.account_type_id
        JOIN mobile_users partner ON partner.id = candidate_line.mobile_user_id
        WHERE candidate_line.mobile_user_id = selected_line.partner_id
          AND LOWER(TRIM(COALESCE(account_type.code, ''))) = selected_line.account_type
          AND public.get_account_move_line_residual(candidate_line.id) > 0
          AND ((selected_line.debit > 0 AND selected_line.credit = 0
                AND COALESCE(candidate_line.credit, 0) > 0 AND COALESCE(candidate_line.debit, 0) = 0)
               OR (selected_line.credit > 0 AND selected_line.debit = 0
                   AND COALESCE(candidate_line.debit, 0) > 0 AND COALESCE(candidate_line.credit, 0) = 0))
    )
    SELECT
        (SELECT COUNT(*)::INT FROM selected_move),
        COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'move_id', pairs.move_id,
                    'move_name', pairs.move_name,
                    'move_date', pairs.move_date,
                    'ref', pairs.ref,
                    'state', pairs.state,
                    'move_line_id', pairs.move_line_id,
                    'account_id', pairs.account_id,
                    'account_name', pairs.account_name,
                    'partner_id', pairs.partner_id,
                    'partner_name', pairs.partner_name,
                    'debit', pairs.debit,
                    'credit', pairs.credit,
                    'residual_amount', pairs.residual_amount,
                    'line_type', pairs.line_type,
                    'selected_move_line_id', pairs.selected_move_line_id
                ) ORDER BY pairs.move_date DESC NULLS LAST,
                           pairs.move_id DESC,
                           pairs.move_line_id,
                           pairs.selected_move_line_id
            )
            FROM candidate_pairs pairs
        ), '[]'::JSONB)
    INTO v_selected_count, v_records;

    IF v_selected_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected Journal Entry was not found, is not confirmed, or is not an accessible Admin Manual Direct Journal Entry.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_records);
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- Reconcile matching Receivable/Payable items between two Admin Manual Direct Journal Entries.
DROP PROCEDURE IF EXISTS public.reconcile_admin_journal_entry(JSON);
CREATE OR REPLACE PROCEDURE public.reconcile_admin_journal_entry(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_selected_move_id INT;
    v_candidate_move_id INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(local_result->>'access_scope', '')));
    v_parent_count INT := 0;
    v_eligible_parent_count INT := 0;
    v_pair RECORD;
    v_selected_residual NUMERIC(14, 2);
    v_candidate_residual NUMERIC(14, 2);
    v_reconcile_result JSON := '{}'::JSON;
    v_reconciled_items JSONB := '[]'::JSONB;
    v_pair_count INT := 0;
    v_pair_data JSONB;
BEGIN
    BEGIN
        v_selected_move_id := NULLIF(local_result->>'selected_move_id', '')::INT;
        v_candidate_move_id := NULLIF(local_result->>'candidate_move_id', '')::INT;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Journal Entry IDs must be valid positive integers.');
        RETURN;
    END;

    IF v_selected_move_id IS NULL OR v_selected_move_id <= 0
       OR v_candidate_move_id IS NULL OR v_candidate_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected and candidate Journal Entry IDs are required.');
        RETURN;
    END IF;
    IF v_selected_move_id = v_candidate_move_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Two different Journal Entries must be selected.');
        RETURN;
    END IF;
    IF v_access_scope <> 'admin' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid Admin accounting scope is required.');
        RETURN;
    END IF;

    -- Lock both parent Journal Entries in a stable order before checking scope.
    PERFORM m.id
    FROM account_move m
    WHERE m.id IN (v_selected_move_id, v_candidate_move_id)
      AND m.industry_id IS NULL
    ORDER BY m.id
    FOR UPDATE;
    SELECT COUNT(*)::INT INTO v_parent_count
    FROM account_move
    WHERE id IN (v_selected_move_id, v_candidate_move_id)
      AND industry_id IS NULL;
    IF v_parent_count <> 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected or candidate Journal Entry was not found.');
        RETURN;
    END IF;

    -- Use the same Manual Direct Journal Entry origin exclusions as the GET list.
    WITH eligible_manual_moves AS MATERIALIZED (
        SELECT m.id AS move_id
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        WHERE m.id IN (v_selected_move_id, v_candidate_move_id)
          AND m.industry_id IS NULL
          AND (LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(amt.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(ams.code, ''))) IN ('confirmed', 'posted')
               OR LOWER(TRIM(COALESCE(ams.name, ''))) IN ('confirmed', 'posted'))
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
    )
    SELECT COUNT(*)::INT INTO v_eligible_parent_count
    FROM eligible_manual_moves;

    IF v_eligible_parent_count <> 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Both Journal Entries must be confirmed, accessible Admin Manual Direct Journal Entries.');
        RETURN;
    END IF;

    -- Lock all potentially eligible journal items in a stable order, then
    -- recalculate each residual immediately before calling the shared helper.
    PERFORM aml.id
    FROM account_move_line aml
    JOIN account_account aa ON aa.id = aml.account_id
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE aml.move_id IN (v_selected_move_id, v_candidate_move_id)
      AND aml.mobile_user_id IS NOT NULL
      AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
      AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
           OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
    ORDER BY aml.id
    FOR UPDATE OF aml;

    FOR v_pair IN
        WITH eligible_lines AS MATERIALIZED (
            SELECT aml.id, aml.move_id, aml.account_id, aml.mobile_user_id,
                   COALESCE(aml.debit, 0) AS debit,
                   COALESCE(aml.credit, 0) AS credit,
                   LOWER(TRIM(COALESCE(at.code, ''))) AS account_type
            FROM account_move_line aml
            JOIN account_account aa ON aa.id = aml.account_id
            JOIN account_type at ON at.id = aa.account_type_id
            WHERE aml.move_id IN (v_selected_move_id, v_candidate_move_id)
              AND aml.mobile_user_id IS NOT NULL
              AND LOWER(TRIM(COALESCE(at.code, ''))) IN ('asset_receivable', 'liability_payable')
              AND public.get_account_move_line_residual(aml.id) > 0
              AND ((COALESCE(aml.debit, 0) > 0 AND COALESCE(aml.credit, 0) = 0)
                   OR (COALESCE(aml.credit, 0) > 0 AND COALESCE(aml.debit, 0) = 0))
        )
        SELECT debit_line.id AS debit_line_id,
               debit_line.move_id AS debit_move_id,
               credit_line.id AS credit_line_id,
               credit_line.move_id AS credit_move_id,
               debit_line.account_id,
               debit_line.mobile_user_id AS partner_id,
               debit_line.account_type
        FROM eligible_lines debit_line
        JOIN eligible_lines credit_line
          ON credit_line.account_id = debit_line.account_id
         AND credit_line.mobile_user_id = debit_line.mobile_user_id
         AND credit_line.account_type = debit_line.account_type
         AND credit_line.move_id <> debit_line.move_id
        WHERE debit_line.debit > 0 AND debit_line.credit = 0
          AND credit_line.credit > 0 AND credit_line.debit = 0
        ORDER BY debit_line.account_id, debit_line.mobile_user_id,
                 debit_line.id, credit_line.id
    LOOP
        -- Residuals may have changed after earlier pairs were reconciled.
        SELECT public.get_account_move_line_residual(v_pair.debit_line_id),
               public.get_account_move_line_residual(v_pair.credit_line_id)
        INTO v_selected_residual, v_candidate_residual;
        IF v_selected_residual <= 0 OR v_candidate_residual <= 0 THEN
            CONTINUE;
        END IF;

        v_reconcile_result := '{}'::JSON;
        CALL public.reconcile_move_lines(
            v_pair.debit_line_id,
            v_pair.credit_line_id,
            NULL,
            v_reconcile_result
        );
        IF COALESCE((v_reconcile_result::JSONB->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
            RAISE EXCEPTION '%', COALESCE(v_reconcile_result::JSONB->>'message', 'A matching Journal Item pair could not be reconciled.');
        END IF;

        v_pair_data := v_reconcile_result::JSONB->'data';
        v_reconciled_items := v_reconciled_items || jsonb_build_array(
            jsonb_build_object(
                'selected_move_id', v_selected_move_id,
                'candidate_move_id', v_candidate_move_id,
                'selected_move_line_id', CASE WHEN v_pair.debit_move_id = v_selected_move_id THEN v_pair.debit_line_id ELSE v_pair.credit_line_id END,
                'candidate_move_line_id', CASE WHEN v_pair.debit_move_id = v_selected_move_id THEN v_pair.credit_line_id ELSE v_pair.debit_line_id END,
                'account_id', v_pair.account_id,
                'partner_id', v_pair.partner_id,
                'account_type', v_pair.account_type,
                'amount_reconciled', v_pair_data->'amount_reconciled',
                'debit_residual_remaining', v_pair_data->'debit_residual_remaining',
                'credit_residual_remaining', v_pair_data->'credit_residual_remaining',
                'partial_reconcile_id', v_pair_data->'partial_reconcile_id',
                'full_reconcile_id', v_pair_data->'full_reconcile_id'
            )
        );
        v_pair_count := v_pair_count + 1;
    END LOOP;

    IF v_pair_count = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No matching Receivable or Payable Journal Items were found between the selected Journal Entries.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Journal Entries reconciled successfully.',
        'data', jsonb_build_object(
            'selected_move_id', v_selected_move_id,
            'candidate_move_id', v_candidate_move_id,
            'reconciled_items', v_reconciled_items
        )
    );
EXCEPTION WHEN OTHERS THEN
    -- The exception block rolls back every pair processed in this call before
    -- returning a failure, so partial success is never reported as total failure.
    result := jsonb_build_object(
        'code', 1,
        'status', false,
        'message', SQLERRM
    );
END;
$BODY$;
-- ----------------------------------------------------------
-- Invoice / Bill line CSV export (admin + client)
-- ----------------------------------------------------------
-- Tax relation rows are looked up per invoice line. codetopg applies this file on
-- deploy, so the index below reaches existing databases (create_all only indexes
-- brand new tables).
CREATE INDEX IF NOT EXISTS idx_account_tax_rel_move_line_id ON public.account_tax_rel (move_line_id);

DROP PROCEDURE IF EXISTS public.get_account_move_line_export;
CREATE OR REPLACE PROCEDURE public.get_account_move_line_export(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_list_in JSON;
    v_list_out JSON;
    v_ids INT[];
BEGIN
    -- Resolve the whole filtered document set through the same list procedure the UI uses.
    v_list_in := (
        (local_result - 'ids' - 'document_type')
        || jsonb_build_object('page', 1, 'limit', 2147483647)
    )::json;

    v_list_out := v_list_in;
    CALL public.get_account_move_list(v_list_out);

    IF v_list_out IS NULL OR (v_list_out->>'status')::BOOLEAN IS NOT TRUE THEN
        result := COALESCE(
            v_list_out,
            jsonb_build_object('code', 1, 'status', false, 'message', 'Unable to load documents for export.')
        );
        RETURN;
    END IF;

    v_ids := ARRAY(
        SELECT (elem->>'id')::INT
        FROM jsonb_array_elements(COALESCE(v_list_out::jsonb->'data', '[]'::jsonb)) elem
        WHERE elem->>'id' IS NOT NULL
    );

    IF v_ids IS NULL OR array_length(v_ids, 1) IS NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', '[]'::jsonb);
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', COALESCE((
            WITH target_lines AS (
                SELECT
                    l.id,
                    l.move_id,
                    l.quantity,
                    l.price,
                    l.untaxed_amount,
                    l.tax_amount,
                    l.subtotal,
                    l.product_id,
                    l.name
                FROM account_move_line l
                WHERE l.move_id = ANY(v_ids)
                  AND COALESCE(l.exclude_from_invoice_tab, FALSE) = FALSE
            ),
            tax_agg AS (
                SELECT
                    rel.move_line_id,
                    STRING_AGG(
                        at.name || ' ' || TRIM(TO_CHAR(at.percentage::numeric, 'FM999999990.##')) || '%',
                        '; ' ORDER BY at.id
                    ) AS tax_names
                FROM account_tax_rel rel
                JOIN account_tax at ON at.id = rel.tax_id
                WHERE rel.move_line_id IN (SELECT id FROM target_lines)
                GROUP BY rel.move_line_id
            ),
            move_total AS (
                SELECT
                    l.move_id,
                    SUM(COALESCE(l.subtotal, 0.0)) AS amount_total
                FROM account_move_line l
                WHERE l.move_id = ANY(v_ids)
                  AND COALESCE(l.exclude_from_invoice_tab, FALSE) = FALSE
                GROUP BY l.move_id
            ),
            move_paid AS (
                SELECT
                    p.move_id,
                    SUM(COALESCE(p.total_paid, 0.0)) AS total_paid
                FROM public.v_account_move_paid_totals p
                WHERE p.move_id = ANY(v_ids)
                GROUP BY p.move_id
            )
            SELECT jsonb_agg(exported_rows.row_obj ORDER BY exported_rows.doc_date, exported_rows.doc_no, exported_rows.line_seq)
            FROM (
                SELECT
                    m.move_date AS doc_date,
                    m.name AS doc_no,
                    COALESCE(tl.id, 0) AS line_seq,
                    jsonb_build_object(
                        'doc_no', COALESCE(m.name, ''),
                        'doc_date', COALESCE(TO_CHAR(m.move_date, 'YYYY-MM-DD'), ''),
                        'due_date', COALESCE(TO_CHAR(m.due_date, 'YYYY-MM-DD'), ''),
                        'party', COALESCE(mu.name, ''),
                        'product', COALESCE(pp.name, COALESCE(tl.name, '')),
                        'quantity', COALESCE(tl.quantity, 0),
                        'unit_price', COALESCE(tl.price, 0),
                        'untaxed', COALESCE(tl.untaxed_amount, 0),
                        'taxes', COALESCE(tx.tax_names, ''),
                        'tax_amount', COALESCE(tl.tax_amount, 0),
                        'line_total', COALESCE(tl.subtotal, 0),
                        'state', COALESCE(st.name, ''),
                        'payment_status', CASE
                            WHEN (COALESCE(mt.amount_total, 0.0) - COALESCE(mp.total_paid, 0.0)) <= 0
                                 AND COALESCE(mp.total_paid, 0.0) > 0 THEN 'Paid'
                            WHEN COALESCE(mp.total_paid, 0.0) > 0 THEN 'Partial'
                            ELSE 'Not Paid'
                        END
                    ) AS row_obj
                FROM account_move m
                LEFT JOIN target_lines tl ON tl.move_id = m.id
                LEFT JOIN product_product pp ON pp.id = tl.product_id
                LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
                LEFT JOIN account_move_state st ON st.id = m.state_id
                LEFT JOIN tax_agg tx ON tx.move_line_id = tl.id
                LEFT JOIN move_total mt ON mt.move_id = m.id
                LEFT JOIN move_paid mp ON mp.move_id = m.id
                WHERE m.id = ANY(v_ids)
            ) exported_rows
        ), '[]'::jsonb)
    );
END;
$BODY$;
