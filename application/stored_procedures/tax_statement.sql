-- ====================================================================
-- Stored Procedures for Unified Tax Reporting and Statements (VAT & GST)
-- ====================================================================

-- ====================================================================
-- Helper: is a tax line already covered by an existing (non-cancelled)
-- statement for the same station/report type?  Used by the "open period"
-- queries so prior-period lines are not swept into the next period.
-- ====================================================================
CREATE OR REPLACE FUNCTION public.tax_move_is_covered(
    p_move_date DATE,
    p_industry_id INT,
    p_report_type_id INT,
    p_exclude_statement_id INT
) RETURNS BOOLEAN
LANGUAGE SQL
STABLE
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.tax_statement ts
        LEFT JOIN public.tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE ts.report_type_id = p_report_type_id
          AND LOWER(TRIM(COALESCE(sm.code, 'draft'))) <> 'cancelled'
          AND (p_exclude_statement_id IS NULL OR ts.id <> p_exclude_statement_id)
          AND p_move_date BETWEEN ts.from_date AND ts.to_date
          AND (
              ts.industry_id = p_industry_id
              OR (
                  to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                  AND EXISTS (
                      SELECT 1 FROM public.tax_statement_industry_rel rel
                      WHERE rel.tax_statement_id = ts.id
                        AND rel.industry_id = p_industry_id
                  )
              )
          )
    );
$$;

-- ====================================================================
-- Helper: unutilized tax credit carried into a period (opening credit).
--
-- Rebuilds the credit month by month from the tax lines of confirmed
-- documents, manual adjustments, TAX-REFUND moves and the statement
-- closing (settlement) entry dated before p_from_date.
--
-- The closing entry must be part of the reconstruction: when a statement is
-- validated, the output tax that is settled in cash/payable is only recorded
-- on the closing entry. Leaving it out inflates the prior-period net, so the
-- genuinely unused credit is swallowed and never carries into the next
-- period (e.g. December credit refunded + a new bill => January opening
-- credit must be the new bill's input tax).
--
-- Refunds/adjustments/closing entries are attributed to the statement they
-- are linked to, even when their move_date falls after that statement's
-- period, so a late settlement still belongs to the filed period.
-- ====================================================================
DROP FUNCTION IF EXISTS public.get_tax_prior_credit(INT[], INT, BOOLEAN, DATE, INT[]);
CREATE OR REPLACE FUNCTION public.get_tax_prior_credit(
    p_industry_ids INT[],
    p_report_type_id INT,
    p_is_vat BOOLEAN,
    p_from_date DATE,
    p_confirmed_state_ids INT[]
) RETURNS NUMERIC
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_credit NUMERIC(14, 2) := 0.00;
    v_net NUMERIC(14, 2);
    v_closing NUMERIC(14, 2);
    v_rec RECORD;
BEGIN
    IF p_from_date IS NULL
       OR p_industry_ids IS NULL
       OR array_length(p_industry_ids, 1) IS NULL THEN
        RETURN 0.00;
    END IF;

    FOR v_rec IN
        SELECT
            date_trunc('month',
                CASE
                    WHEN m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund'
                      OR m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment'
                      OR m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/%'
                    THEN COALESCE(adj_ts.to_date, m.move_date)
                    ELSE m.move_date
                END
            ) AS month_start,
            COALESCE(SUM(CASE WHEN aml.line_type = 'tax' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00) AS out_tax,
            COALESCE(SUM(CASE WHEN aml.line_type = 'tax' AND LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00) AS in_tax,
            COALESCE(SUM(CASE WHEN aml.line_type = 'tax' AND (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00) AS adj_cr,
            COALESCE(SUM(CASE WHEN aml.line_type = 'tax' AND (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00) AS adj_db,
            COALESCE(SUM(CASE WHEN aml.line_type = 'tax' AND (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund') THEN aml.credit - aml.debit ELSE 0.00 END), 0.00) AS refund_net,
            COALESCE(SUM(CASE WHEN (m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/%') AND aml.line_type = 'tax_closing' THEN aml.credit - aml.debit ELSE 0.00 END), 0.00) AS closing_net
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        -- LEFT JOIN on purpose: closing entries created by older validations have
        -- type_id = NULL and an INNER JOIN would silently drop their settlement lines.
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        WHERE m.industry_id = ANY(p_industry_ids)
          AND CASE
                  WHEN (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund'
                        OR m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment'
                        OR m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/%')
                       AND adj_ts.id IS NOT NULL
                  THEN adj_ts.to_date < p_from_date
                  ELSE m.move_date < p_from_date
              END
          AND (p_confirmed_state_ids IS NULL OR m.state_id = ANY(p_confirmed_state_ids))
          AND (
              (
                  aml.line_type = 'tax'
                  AND (
                      (
                          (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment'
                           OR m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund')
                          AND adj_ts.report_type_id = p_report_type_id
                      )
                      OR (
                          m.name NOT LIKE 'TAX-ADJ/%'
                          AND m.name NOT LIKE 'TAX-REFUND/%'
                          AND m.name NOT LIKE 'TAX/%'
                          AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
                          AND COALESCE(t.is_vat, FALSE) = p_is_vat
                      )
                  )
              )
              OR (
                  (m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/%')
                  AND adj_ts.report_type_id = p_report_type_id
                  AND aml.line_type = 'tax_closing'
              )
          )
        GROUP BY 1
        ORDER BY 1 ASC
    LOOP
        v_net := (v_rec.out_tax - v_rec.in_tax)
                 + (v_rec.adj_cr - v_rec.adj_db)
                 + v_rec.refund_net
                 + v_rec.closing_net;
        v_closing := v_net - v_credit;
        v_credit := GREATEST(-v_closing, 0.00);
    END LOOP;

    RETURN v_credit;
END;
$$;

-- ====================================================================
-- 1. Get Tax Dashboard Report Procedure (Live calculation from account_move_line)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_tax_dashboard_report;
CREATE OR REPLACE PROCEDURE public.get_tax_dashboard_report(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_industry_ids INT[];
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', '')));
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 50);
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_offset INT;

    v_report_type_code VARCHAR;
    v_is_vat BOOLEAN := TRUE;
    v_confirmed_state_id INT;

    v_output_tax NUMERIC(14, 2) := 0.00;
    v_input_tax NUMERIC(14, 2) := 0.00;
    v_adj_credit NUMERIC(14, 2) := 0.00;
    v_adj_debit NUMERIC(14, 2) := 0.00;
    v_total_refund_amount NUMERIC(14, 2) := 0.00;
    v_tax_credit NUMERIC(14, 2) := 0.00;
    v_net_tax NUMERIC(14, 2) := 0.00;
    v_net_payable NUMERIC(14, 2) := 0.00;

    v_tot_fuel_sold NUMERIC(14, 4) := 0.0000;
    v_tot_fuel_purchased NUMERIC(14, 4) := 0.0000;

    v_statement_rec RECORD;
    v_statement_info JSONB := NULL;
    v_prior_rec RECORD;
    v_prior_net NUMERIC(14, 2) := 0.00;
    v_prior_closing NUMERIC(14, 2) := 0.00;

    v_total_records INT := 0;
    v_total_pages INT := 1;
    v_confirmed_state_ids INT[];
    v_records JSONB := '[]'::jsonb;
BEGIN
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;
    -- 1. Multi-Station Resolution: If industry_ids passed, use them; if industry_id > 0, use it;
    -- otherwise fetch all stations accessible by user (owners/members/linked); if none, return all stations
    IF (local_result->'industry_ids') IS NOT NULL AND jsonb_typeof(local_result->'industry_ids') = 'array' AND jsonb_array_length(local_result->'industry_ids') > 0 THEN
        SELECT array_agg(x::INT) INTO v_industry_ids FROM jsonb_array_elements_text(local_result->'industry_ids') x;
    ELSIF v_industry_id IS NOT NULL AND v_industry_id > 0 THEN
        v_industry_ids := ARRAY[v_industry_id];
    ELSIF v_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(fs_id) INTO v_industry_ids
        FROM (
            SELECT DISTINCT fs_id FROM (
                SELECT rel.industry_id AS fs_id FROM mobile_users_industry_rel rel WHERE rel.mobile_user_id = v_user_id AND rel.industry_id IS NOT NULL
                UNION
                SELECT mu.industry_id AS fs_id FROM mobile_users mu WHERE mu.id = v_user_id AND mu.industry_id IS NOT NULL
            ) u
        ) t;
    END IF;

    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_industry_ids FROM industry;
    END IF;

    IF v_industry_id IS NULL AND array_length(v_industry_ids, 1) > 0 THEN
        v_industry_id := v_industry_ids[1];
    END IF;

    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    -- Resolve report_type_id from report_type string ('vat' or 'gst') if string provided
    IF v_report_type_id IS NULL AND v_report_type_str != '' THEN
        SELECT id INTO v_report_type_id FROM tax_report_type WHERE LOWER(TRIM(code)) = v_report_type_str LIMIT 1;
    END IF;

    IF v_report_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'report_type ("vat" or "gst") is required.');
        RETURN;
    END IF;

    IF v_from_date IS NULL OR v_to_date IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date and to_date are required.');
        RETURN;
    END IF;

    -- Resolve report type code (vat vs gst)
    SELECT LOWER(TRIM(code)) INTO v_report_type_code FROM tax_report_type WHERE id = v_report_type_id;
    IF v_report_type_code IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid report_type.');
        RETURN;
    END IF;

    IF v_report_type_code = 'vat' THEN
        v_is_vat := TRUE;
    ELSE
        v_is_vat := FALSE;
    END IF;

    -- Resolve confirmed move state ID (accept both confirmed and posted)
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;

    -- 1. Calculate Output Tax (Sales) directly from confirmed account_move_line
    SELECT COALESCE(SUM(aml.credit), 0.00)
    INTO v_output_tax
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    JOIN account_tax t ON t.id = aml.tax_line_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date BETWEEN v_from_date AND v_to_date
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice')
      AND aml.line_type = 'tax'
      AND COALESCE(t.is_vat, FALSE) = v_is_vat;

    -- 2. Calculate Input Tax (Purchases) directly from confirmed account_move_line
    SELECT COALESCE(SUM(aml.debit), 0.00)
    INTO v_input_tax
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    JOIN account_tax t ON t.id = aml.tax_line_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date BETWEEN v_from_date AND v_to_date
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill')
      AND aml.line_type = 'tax'
      AND COALESCE(t.is_vat, FALSE) = v_is_vat;

    -- 3. Calculate Adjustments (Entries of type 'entry' linked to statements of this report type)
    SELECT
        COALESCE(SUM(aml.credit), 0.00),
        COALESCE(SUM(aml.debit), 0.00)
    INTO v_adj_credit, v_adj_debit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_tax t ON t.id = aml.tax_line_id
    LEFT JOIN tax_statement adj_ts ON adj_ts.id = m.tax_statement_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date BETWEEN v_from_date AND v_to_date
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment')
      AND aml.line_type = 'tax'
      AND (
          (t.id IS NOT NULL AND COALESCE(t.is_vat, FALSE) = v_is_vat)
          OR (t.id IS NULL AND adj_ts.report_type_id = v_report_type_id)
      );

    -- 4. Calculate Total Fuel Litres Sold & Purchased
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.quantity ELSE 0 END), 0.0000),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.quantity ELSE 0 END), 0.0000)
    INTO v_tot_fuel_sold, v_tot_fuel_purchased
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    JOIN product_product p ON p.id = aml.product_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date BETWEEN v_from_date AND v_to_date
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND aml.line_type = 'product'
      AND COALESCE(p.is_fuel, FALSE) = TRUE;

    -- 5. Calculate Rolling Tax Credit brought forward into this period from Prior Closed Statements.
    -- Refunds/adjustments are attributed to the statement they are linked to, even when
    -- their move_date falls after that statement's period.
    v_tax_credit := 0.00;
    FOR v_prior_rec IN (
        SELECT ts.id, ts.to_date
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE (
            ts.industry_id = ANY(v_industry_ids)
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
                )
            )
        )
          AND ts.report_type_id = v_report_type_id
          AND ts.to_date < v_from_date
          AND LOWER(TRIM(sm.code)) NOT IN ('cancelled', 'draft')
        ORDER BY ts.to_date ASC, ts.id ASC
    ) LOOP
        SELECT
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') AND aml.line_type = 'tax' THEN aml.credit ELSE 0 END), 0.00)
            - COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') AND aml.line_type = 'tax' THEN aml.debit ELSE 0 END), 0.00)
            + COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND aml.line_type = 'tax' THEN aml.credit - aml.debit ELSE 0 END), 0.00)
            + COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund') AND aml.line_type = 'tax' THEN aml.credit - aml.debit ELSE 0 END), 0.00)
            + COALESCE(SUM(CASE WHEN (m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/%') AND aml.line_type = 'tax_closing' THEN aml.credit - aml.debit ELSE 0 END), 0.00)
        INTO v_prior_net
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        -- LEFT JOIN so closing entries with type_id = NULL still contribute their settlement
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_prior_rec.id
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids));

        v_prior_closing := COALESCE(v_prior_net, 0.00) - v_tax_credit;
        v_tax_credit := GREATEST(-v_prior_closing, 0.00);
    END LOOP;

    -- Operational Net Tax of this period (Sales Tax - Purchase Tax)
    v_net_tax := (v_output_tax - v_input_tax);

    -- Net Payable to Govt = GREATEST(Net Tax - Tax Credit + Net Adjustment, 0.00)
    v_net_payable := GREATEST(v_net_tax - v_tax_credit + (v_adj_credit - v_adj_debit), 0.00);

    -- 6. Check if an active Statement already exists for this exact period
    SELECT ts.id, ts.name, ts.reference, ts.file_date, sm.code AS status, sm.name AS status_name
    INTO v_statement_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE (
        ts.industry_id = ANY(v_industry_ids)
        OR (
            to_regclass('public.tax_statement_industry_rel') IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.tax_statement_industry_rel rel
                WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
            )
        )
    )
      AND ts.report_type_id = v_report_type_id
      AND (ts.from_date <= v_to_date AND ts.to_date >= v_from_date)
      AND LOWER(TRIM(COALESCE(sm.code, ''))) <> 'cancelled'
    ORDER BY ts.id DESC
    LIMIT 1;

    IF v_statement_rec.id IS NOT NULL THEN
        DECLARE
            v_stmt_closing_move_id INT := NULL;
            v_stmt_closing_move_name VARCHAR := NULL;
        BEGIN
            SELECT id, name INTO v_stmt_closing_move_id, v_stmt_closing_move_name
            FROM account_move
            WHERE tax_statement_id = v_statement_rec.id
              AND (ref = 'Tax Closing Entry' OR name LIKE 'TAX/CLOSING/%' OR name LIKE 'TAX/%')
            ORDER BY id DESC LIMIT 1;

            v_statement_info := jsonb_build_object(
                'is_statement_created', TRUE,
                'statement_id', v_statement_rec.id,
                'statement_name', v_statement_rec.name,
                'reference', v_statement_rec.reference,
                'file_date', v_statement_rec.file_date,
                'status', v_statement_rec.status,
                'status_name', v_statement_rec.status_name,
                'is_locked', (v_statement_rec.status IN ('submitted', 'paid')),
                'closing_move_id', v_stmt_closing_move_id,
                'closing_move_name', v_stmt_closing_move_name
            );
        END;
    ELSE
        v_statement_info := jsonb_build_object(
            'is_statement_created', FALSE,
            'statement_id', NULL,
            'statement_name', NULL,
            'status', 'unfiled',
            'status_name', 'Unfiled',
            'is_locked', FALSE,
            'closing_move_id', NULL,
            'closing_move_name', NULL
        );
    END IF;

    -- 7. Paginated Detailed Transaction Drilldown Table
    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    SELECT COUNT(*) INTO v_total_records
    FROM (
        SELECT DISTINCT m.id
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_line aml ON aml.move_id = m.id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = m.tax_statement_id
        LEFT JOIN mobile_users u ON u.id = m.mobile_user_id
        WHERE m.industry_id = ANY(v_industry_ids)
          AND m.move_date BETWEEN v_from_date AND v_to_date
          AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
          AND aml.line_type = 'tax'
          AND (
              ((m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND adj_ts.report_type_id = v_report_type_id)
              OR (m.name NOT LIKE 'TAX-ADJ/%' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill') AND COALESCE(t.is_vat, FALSE) = v_is_vat)
          )
          AND (v_search_word = '' OR m.name ILIKE '%' || v_search_word || '%' OR u.name ILIKE '%' || v_search_word || '%')
    ) sub;

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 1;
    END IF;

    SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
    INTO v_records
    FROM (
        SELECT
            m.id AS move_id,
            m.name AS invoice_number,
            m.move_date AS date,
            amt.name AS document_type,
            COALESCE(u.name, 'Walk-in Customer') AS partner_name,
            ROUND(COALESCE((
                SELECT SUM(prod_line.untaxed_amount)
                FROM account_move_line prod_line
                WHERE prod_line.move_id = m.id AND prod_line.line_type = 'product'
            ), 0.0)::numeric, 2) AS untaxed_amount,
            ROUND(COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE aml.debit END), 0.0)::numeric, 2) AS tax_amount,
            ROUND(COALESCE((
                SELECT SUM(prod_line.subtotal)
                FROM account_move_line prod_line
                WHERE prod_line.move_id = m.id AND prod_line.line_type = 'product'
            ), 0.0)::numeric, 2) AS total_amount,
            COALESCE(MAX(aml.tax_statement_id), m.tax_statement_id, m.statement_id) AS statement_id
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_line aml ON aml.move_id = m.id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = m.tax_statement_id
        LEFT JOIN mobile_users u ON u.id = m.mobile_user_id
        WHERE m.industry_id = ANY(v_industry_ids)
          AND m.move_date BETWEEN v_from_date AND v_to_date
          AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
          AND aml.line_type = 'tax'
          AND (
              ((m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND adj_ts.report_type_id = v_report_type_id)
              OR (m.name NOT LIKE 'TAX-ADJ/%' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill') AND COALESCE(t.is_vat, FALSE) = v_is_vat)
          )
          AND (v_search_word = '' OR m.name ILIKE '%' || v_search_word || '%' OR u.name ILIKE '%' || v_search_word || '%')
        GROUP BY m.id, m.name, m.move_date, amt.name, u.name, m.tax_statement_id, m.statement_id
        ORDER BY m.move_date DESC, m.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) row_data;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'period', jsonb_build_object(
                'from_date', v_from_date,
                'to_date', v_to_date,
                'report_type_id', v_report_type_id,
                'report_type_code', v_report_type_code
            ),
            'summary', jsonb_build_object(
                'output_tax', v_output_tax,
                'input_tax', v_input_tax,
                'net_tax', v_net_tax,
                'total_tax_credit', (v_tax_credit + GREATEST(-v_net_tax, 0.00)),
                'carried_forward_tax_credit', v_tax_credit,
                'current_tax_credit', GREATEST(-v_net_tax, 0.00),
                'tax_credit', v_tax_credit,
                'net_payable_tax', v_net_payable,
                'adjustment_credit', v_adj_credit,
                'adjustment_debit', v_adj_debit,
                'net_adjustment', (v_adj_credit - v_adj_debit),
                'total_fuel_litres_sold', v_tot_fuel_sold,
                'total_fuel_litres_purchased', v_tot_fuel_purchased
            ),
            'statement_info', v_statement_info,
            'transactions', jsonb_build_object(
                'total_records', v_total_records,
                'total_pages', v_total_pages,
                'page', v_page,
                'page_size', v_limit,
                'data', v_records
            )
        )
    );
END;
$BODY$;


-- ====================================================================
-- 2. Create Tax Statement Procedure (Draft)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.create_tax_statement;
CREATE OR REPLACE PROCEDURE public.create_tax_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_industry_ids INT[];
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', '')));
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_name VARCHAR := TRIM(COALESCE(local_result->>'name', ''));
    v_reference VARCHAR := TRIM(COALESCE(local_result->>'reference', ''));
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', ''));
    v_draft_state_id INT;
    v_cancelled_state_id INT;
    v_overlap_rec RECORD;
    v_new_id INT;
    v_report_type_code VARCHAR;
    v_prefix VARCHAR;
    v_is_vat BOOLEAN := TRUE;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];
BEGIN
    -- Resolve Multi-Station IDs: Always include ALL accessible fuel stations for the user (we do not create statements for partial fuel stations)
    IF v_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(fs_id) INTO v_industry_ids
        FROM (
            SELECT DISTINCT fs_id FROM (
                SELECT rel.industry_id AS fs_id FROM mobile_users_industry_rel rel WHERE rel.mobile_user_id = v_user_id AND rel.industry_id IS NOT NULL
                UNION
                SELECT mu.industry_id AS fs_id FROM mobile_users mu WHERE mu.id = v_user_id AND mu.industry_id IS NOT NULL
            ) u
        ) t;
    END IF;

    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        IF v_industry_id IS NOT NULL AND v_industry_id > 0 THEN
            v_industry_ids := ARRAY[v_industry_id];
        ELSE
            SELECT ARRAY_AGG(id) INTO v_industry_ids FROM industry;
        END IF;
    END IF;

    IF v_industry_id IS NULL AND array_length(v_industry_ids, 1) > 0 THEN
        v_industry_id := v_industry_ids[1];
    END IF;

    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    -- Resolve report_type_id from report_type string ('vat' or 'gst') if string provided
    IF v_report_type_id IS NULL AND v_report_type_str != '' THEN
        SELECT id INTO v_report_type_id FROM tax_report_type WHERE LOWER(TRIM(code)) = v_report_type_str LIMIT 1;
    END IF;

    IF v_report_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'report_type ("vat" or "gst") is required.');
        RETURN;
    END IF;

    IF v_from_date IS NULL OR v_to_date IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date and to_date are required.');
        RETURN;
    END IF;

    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date cannot be greater than to_date.');
        RETURN;
    END IF;

    -- Resolve 'draft' and 'cancelled' state IDs
    SELECT id INTO v_draft_state_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'draft' LIMIT 1;
    SELECT id INTO v_cancelled_state_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' LIMIT 1;

    -- Check for overlapping active periods across all participating stations
    SELECT ts.id, ts.name, ts.reference, ts.from_date, ts.to_date, sm.name AS state_name
    INTO v_overlap_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE (
        ts.industry_id = ANY(v_industry_ids)
        OR (
            to_regclass('public.tax_statement_industry_rel') IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.tax_statement_industry_rel rel
                WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
            )
        )
    )
      AND ts.report_type_id = v_report_type_id
      AND (v_cancelled_state_id IS NULL OR ts.state_id <> v_cancelled_state_id)
      AND (v_from_date <= ts.to_date AND v_to_date >= ts.from_date)
    ORDER BY ts.id DESC
    LIMIT 1;

    IF v_overlap_rec.id IS NOT NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'A Statement (' || COALESCE(v_overlap_rec.name, 'ID: ' || v_overlap_rec.id::TEXT) ||
                       ') already exists covering this period (' ||
                       v_overlap_rec.from_date::TEXT || ' to ' || v_overlap_rec.to_date::TEXT ||
                       ') in ' || COALESCE(v_overlap_rec.state_name, 'active') || ' state. Overlapping periods are not allowed.'
        );
        RETURN;
    END IF;

    -- Determine report prefix and tax flag
    SELECT UPPER(TRIM(code)) INTO v_report_type_code FROM tax_report_type WHERE id = v_report_type_id;
    v_prefix := COALESCE(v_report_type_code, 'TAX');
    v_is_vat := (COALESCE(v_report_type_code, 'VAT') <> 'GST');
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    IF v_name = '' THEN
        IF TO_CHAR(v_from_date, 'YYYY') = TO_CHAR(v_to_date, 'YYYY') THEN
            v_name := v_prefix || '/' || TO_CHAR(v_from_date, 'YYYY') || '/' || TO_CHAR(v_from_date, 'MM') || '/' || TO_CHAR(v_to_date, 'MM');
        ELSE
            v_name := v_prefix || '/' || TO_CHAR(v_from_date, 'YYYY/MM') || '-' || TO_CHAR(v_to_date, 'YYYY/MM');
        END IF;
    END IF;

    -- Insert statement header
    INSERT INTO tax_statement (
        industry_id,
        user_id,
        report_type_id,
        from_date,
        to_date,
        name,
        reference,
        remarks,
        state_id
    ) VALUES (
        v_industry_id,
        v_user_id,
        v_report_type_id,
        v_from_date,
        v_to_date,
        v_name,
        NULLIF(v_reference, ''),
        NULLIF(v_remarks, ''),
        v_draft_state_id
    ) RETURNING id INTO v_new_id;

    -- Stamp multi-station junction table if table exists
    IF to_regclass('public.tax_statement_industry_rel') IS NOT NULL THEN
        EXECUTE 'INSERT INTO public.tax_statement_industry_rel (tax_statement_id, industry_id)
                 SELECT $1, UNNEST($2::INT[])
                 ON CONFLICT DO NOTHING'
        USING v_new_id, v_industry_ids;
    END IF;

    -- Note: tax_statement_id is NOT stamped on account_move_line in Draft or In Review.
    -- Lines are permanently stamped only when the accountant/user Validates the statement.

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax Statement created in Draft state successfully.',
        'data', jsonb_build_object(
            'id', v_new_id,
            'statement_id', v_new_id,
            'name', v_name,
            'from_date', v_from_date,
            'to_date', v_to_date,
            'status', 'draft',
            'industry_ids', v_industry_ids
        )
    );
END;
$BODY$;


-- ====================================================================
-- 3. Get Tax Statement List Procedure (Multi-Station, Report Type, Pagination)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_statement_list;
DROP PROCEDURE IF EXISTS public.get_tax_statement_list;
CREATE OR REPLACE PROCEDURE public.get_statement_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_industry_ids INT[];
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', local_result->>'type', '')));
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_status VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', '')));
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 50);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 1;
    v_confirmed_state_ids INT[];
    v_records JSONB := '[]'::jsonb;
BEGIN
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;
    -- 1. Resolve Multi-Station IDs (Array from payload, or all accessible stations for user)
    IF jsonb_typeof(local_result->'industry_ids') = 'array' AND jsonb_array_length(local_result->'industry_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_industry_ids FROM jsonb_array_elements_text(local_result->'industry_ids') x;
    ELSIF v_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(fs_id) INTO v_industry_ids
        FROM (
            SELECT DISTINCT fs_id FROM (
                SELECT rel.industry_id AS fs_id FROM mobile_users_industry_rel rel WHERE rel.mobile_user_id = v_user_id AND rel.industry_id IS NOT NULL
                UNION
                SELECT mu.industry_id AS fs_id FROM mobile_users mu WHERE mu.id = v_user_id AND mu.industry_id IS NOT NULL
            ) u
        ) t;
    ELSIF (local_result->>'industry_id') IS NOT NULL AND (local_result->>'industry_id')::INT > 0 THEN
        v_industry_ids := ARRAY[(local_result->>'industry_id')::INT];
    END IF;

    -- If still empty/null, return all stations
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_industry_ids FROM industry;
    END IF;

    -- 2. Resolve report_type_id from report_type string ('vat' or 'gst')
    IF v_report_type_id IS NULL AND v_report_type_str IN ('vat', 'gst') THEN
        SELECT id INTO v_report_type_id FROM tax_report_type WHERE LOWER(TRIM(code)) = v_report_type_str LIMIT 1;
    END IF;

    IF v_status = 'all' THEN
        v_status := '';
    END IF;

    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    -- 3. Total records count
    SELECT COUNT(ts.id) INTO v_total_records
    FROM tax_statement ts
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    LEFT JOIN industry fs ON fs.id = ts.industry_id
    WHERE (
        ts.industry_id = ANY(v_industry_ids)
        OR (
            to_regclass('public.tax_statement_industry_rel') IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.tax_statement_industry_rel rel
                WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
            )
        )
    )
      AND (v_report_type_id IS NULL OR ts.report_type_id = v_report_type_id)
      AND (v_status = '' OR LOWER(TRIM(sm.code)) = v_status OR LOWER(TRIM(sm.name)) = v_status)
      AND (v_from_date IS NULL OR ts.from_date >= v_from_date)
      AND (v_to_date IS NULL OR ts.to_date <= v_to_date)
      AND (
          v_search_word = ''
          OR ts.name ILIKE '%' || v_search_word || '%'
          OR COALESCE(ts.reference, '') ILIKE '%' || v_search_word || '%'
          OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
      );

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
    ELSE
        v_total_pages := 1;
    END IF;

    -- 4. Fetch Paginated Records with station names, multi-station IDs & closing move details
    SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
    INTO v_records
    FROM (
        SELECT
            ts.id,
            ts.id AS statement_id,
            ts.name,
            ts.reference,
            ts.industry_id,
            COALESCE(st_info.station_ids, (CASE WHEN ts.industry_id IS NOT NULL THEN ARRAY[ts.industry_id] ELSE ARRAY[]::INT[] END)) AS industry_ids,
            COALESCE(st_info.combined_names, fs.name, '') AS station_name,
            ts.report_type_id,
            COALESCE(rt.code, 'vat') AS report_type,
            COALESCE(rt.name, 'Value Added Tax') AS report_type_name,
            ts.from_date,
            ts.to_date,
            ts.file_date,
            COALESCE(sm.code, 'draft') AS status,
            COALESCE(sm.name, 'Draft') AS status_name,
            ts.remarks,
            m_closing.id AS closing_move_id,
            m_closing.name AS closing_move_name,
            COALESCE(tax_sums.sales_vat, 0.00) AS output_vat,
            COALESCE(tax_sums.purchase_vat, 0.00) AS input_vat,
            COALESCE(tax_sums.sales_vat, 0.00) AS sales_vat,
            COALESCE(tax_sums.purchase_vat, 0.00) AS purchase_vat,
            (COALESCE(tax_sums.sales_vat, 0.00) - COALESCE(tax_sums.purchase_vat, 0.00)) AS net_vat,
            GREATEST((COALESCE(tax_sums.sales_vat, 0.00) - COALESCE(tax_sums.purchase_vat, 0.00) + COALESCE(tax_sums.net_adj, 0.00)), 0.00) AS net_payable_vat
        FROM tax_statement ts
        LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
        LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        LEFT JOIN industry fs ON fs.id = ts.industry_id
        LEFT JOIN LATERAL (
            SELECT
                ARRAY_AGG(rel.industry_id) AS station_ids,
                STRING_AGG(f.name, ', ') AS combined_names
            FROM public.tax_statement_industry_rel rel
            JOIN industry f ON f.id = rel.industry_id
            WHERE rel.tax_statement_id = ts.id
        ) st_info ON (to_regclass('public.tax_statement_industry_rel') IS NOT NULL)
        LEFT JOIN LATERAL (
            SELECT id, name
            FROM account_move
            WHERE tax_statement_id = ts.id
              AND (ref = 'Tax Closing Entry' OR name LIKE 'TAX/CLOSING/%' OR name LIKE 'TAX/%')
            ORDER BY id DESC
            LIMIT 1
        ) m_closing ON TRUE
        LEFT JOIN LATERAL (
            SELECT
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00) AS sales_vat,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00) AS purchase_vat,
                COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit - aml.debit ELSE 0.00 END), 0.00) AS net_adj
            FROM account_move_line aml
            JOIN account_move m ON m.id = aml.move_id
            JOIN account_move_type amt ON amt.id = m.type_id
            LEFT JOIN account_tax t ON t.id = aml.tax_line_id
            LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
            LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
            WHERE (
                CASE
                    WHEN LOWER(TRIM(COALESCE(sm.code, ''))) IN ('reviewed', 'submitted', 'paid') OR m_closing.id IS NOT NULL THEN
                        COALESCE(aml.tax_statement_id, m.tax_statement_id) = ts.id
                    ELSE
                        COALESCE(aml.tax_statement_id, m.tax_statement_id) = ts.id
                        OR (
                            COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                            AND (m.industry_id = ts.industry_id OR (st_info.station_ids IS NOT NULL AND m.industry_id = ANY(st_info.station_ids)))
                            AND m.move_date BETWEEN ts.from_date AND ts.to_date
                        )
                END
            )
            AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
            AND aml.line_type = 'tax'
            AND m.name NOT LIKE 'TAX/%'
            AND m.name NOT LIKE 'TAX/CLOSING/%'
            AND m.name NOT LIKE 'TAX-PAY/%'
            AND m.name NOT LIKE 'TAX-REFUND/%'
            AND (
                ((m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND LOWER(TRIM(COALESCE(adj_rt.code, rt.code, 'vat'))) = LOWER(TRIM(COALESCE(rt.code, 'vat'))))
                OR (m.name NOT LIKE 'TAX-ADJ/%' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill') AND COALESCE(t.is_vat, FALSE) = (LOWER(TRIM(COALESCE(rt.code, 'vat'))) = 'vat'))
            )
        ) tax_sums ON TRUE
        WHERE (
            ts.industry_id = ANY(v_industry_ids)
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
                )
            )
        )
          AND (v_report_type_id IS NULL OR ts.report_type_id = v_report_type_id)
          AND (v_status = '' OR LOWER(TRIM(sm.code)) = v_status OR LOWER(TRIM(sm.name)) = v_status)
          AND (v_from_date IS NULL OR ts.from_date >= v_from_date)
          AND (v_to_date IS NULL OR ts.to_date <= v_to_date)
          AND (
              v_search_word = ''
              OR ts.name ILIKE '%' || v_search_word || '%'
              OR COALESCE(ts.reference, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(st_info.combined_names, fs.name, '') ILIKE '%' || v_search_word || '%'
          )
        ORDER BY ts.to_date DESC, ts.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) row_data;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page', v_page,
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;

-- Alias procedure for backward compatibility
CREATE OR REPLACE PROCEDURE public.get_tax_statement_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    CALL public.get_statement_list(result);
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_vat_statement_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    CALL public.get_statement_list(result);
END;
$BODY$;


-- ====================================================================
-- 4. Get Tax Statement Form Procedure
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_tax_statement_form;
CREATE OR REPLACE PROCEDURE public.get_tax_statement_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_rec RECORD;
    v_output_tax NUMERIC(14, 2) := 0.00;
    v_input_tax NUMERIC(14, 2) := 0.00;
    v_adj_credit NUMERIC(14, 2) := 0.00;
    v_adj_debit NUMERIC(14, 2) := 0.00;
    v_tot_paid NUMERIC(14, 2) := 0.00;
    v_net_tax NUMERIC(14, 2) := 0.00;
    v_net_payable NUMERIC(14, 2) := 0.00;
    v_confirmed_state_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    SELECT
        ts.id,
        ts.name,
        ts.reference,
        ts.industry_id,
        ts.report_type_id,
        rt.code AS report_type_code,
        rt.name AS report_type_name,
        ts.from_date,
        ts.to_date,
        ts.file_date,
        ts.remarks,
        sm.code AS status,
        sm.name AS status_name
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id
      AND (v_industry_id IS NULL OR ts.industry_id = v_industry_id);

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax statement not found.');
        RETURN;
    END IF;

    -- Calculate Output, Input, and Adjustments directly from confirmed account_move_line linked to this statement
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') AND aml.line_type = 'tax' THEN aml.credit ELSE 0 END), 0.00),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') AND aml.line_type = 'tax' THEN aml.debit ELSE 0 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND aml.line_type = 'tax' THEN aml.credit ELSE 0 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND aml.line_type = 'tax' THEN aml.debit ELSE 0 END), 0.00)
    INTO v_output_tax, v_input_tax, v_adj_credit, v_adj_debit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
      AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id);

    v_net_tax := (v_output_tax - v_input_tax);
    v_net_payable := GREATEST(v_net_tax + (v_adj_credit - v_adj_debit), 0.00);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'id', v_rec.id,
            'name', v_rec.name,
            'reference', v_rec.reference,
            'industry_id', v_rec.industry_id,
            'report_type_id', v_rec.report_type_id,
            'report_type_code', v_rec.report_type_code,
            'report_type_name', v_rec.report_type_name,
            'from_date', v_rec.from_date,
            'to_date', v_rec.to_date,
            'file_date', v_rec.file_date,
            'remarks', v_rec.remarks,
            'status', v_rec.status,
            'status_name', v_rec.status_name,
            'summary', jsonb_build_object(
                'output_tax', v_output_tax,
                'input_tax', v_input_tax,
                'adjustment_credit', v_adj_credit,
                'adjustment_debit', v_adj_debit,
                'net_tax', v_net_tax,
                'net_payable', v_net_payable
            )
        )
    );
END;
$BODY$;


-- ====================================================================
-- 5. State Transition Procedures (In Review, Reviewed, Submitted)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.mark_tax_statement_in_review;
CREATE OR REPLACE PROCEDURE public.mark_tax_statement_in_review(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_in_review_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    SELECT ts.id, sm.code AS status
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) IN ('submitted', 'paid') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot mark statement in review because it is already ' || v_rec.status || '.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'cancelled' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot mark a cancelled statement in review.');
        RETURN;
    END IF;

    SELECT id INTO v_in_review_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'in_review' LIMIT 1;
    UPDATE tax_statement SET state_id = v_in_review_id WHERE id = v_id;
    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Statement marked In Review.',
        'data', jsonb_build_object('id', v_id, 'statement_id', v_id, 'status', 'in_review')
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.validate_tax_statement;
CREATE OR REPLACE PROCEDURE public.validate_tax_statement(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', ''));
    v_reviewed_id INT;
    v_rec RECORD;
    v_is_vat BOOLEAN := TRUE;
    v_existing_closing_id INT;
    v_stmt_station_ids INT[];

    v_sales_vat NUMERIC(14, 2) := 0.00;
    v_purchase_vat NUMERIC(14, 2) := 0.00;
    v_adj_credit NUMERIC(14, 2) := 0.00;
    v_adj_debit NUMERIC(14, 2) := 0.00;
    v_total_refund_amount NUMERIC(14, 2) := 0.00;
    v_net_vat NUMERIC(14, 2) := 0.00;
    v_prev_tax_credit NUMERIC(14, 2) := 0.00;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];
    v_credit_utilized NUMERIC(14, 2) := 0.00;
    v_net_with_adj NUMERIC(14, 2) := 0.00;
    v_output_closing_amt NUMERIC(14, 2) := 0.00;
    v_purchase_closing_amt NUMERIC(14, 2) := 0.00;
    v_refund_rec_debited NUMERIC(14, 2) := 0.00;
    v_refund_paid_credited NUMERIC(14, 2) := 0.00;
    v_net_payable_vat NUMERIC(14, 2) := 0.00;

    v_payment_type_id INT := NULLIF((local_result->>'payment_type_id')::INT, 0);
    v_payment_acc_id INT := NULLIF((local_result->>'payment_account_id')::INT, 0);
    v_payment_method_name VARCHAR := TRIM(COALESCE(local_result->>'payment_method_name', ''));
    v_payment_date DATE := NULL;
    v_closing_move_date DATE := NULL;
    v_paid_amount NUMERIC(14, 2) := 0.00;

    v_entry_type_id INT;
    v_tax_received_acc_id INT;
    v_tax_paid_acc_id INT;
    v_payable_acc_id INT;
    v_partner_payable_acc_id INT;
    v_partner_id INT;
    v_owner_user_id INT;
    v_owner_tax_received_id INT;
    v_owner_tax_paid_id INT;
    v_owner_payable_id INT;
    v_closing_move_id INT;
    v_closing_move_name VARCHAR;
    v_tax_label VARCHAR := 'VAT';
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    -- Payment date (when the tax is paid at validation time). Invalid/empty values fall back to today.
    BEGIN
        v_payment_date := NULLIF(TRIM(COALESCE(local_result->>'payment_date', '')), '')::DATE;
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        v_payment_date := NULL;
    END;
    IF v_payment_date IS NULL THEN
        v_payment_date := CURRENT_DATE;
    END IF;

    -- 1. Fetch statement header and validate status
    SELECT
        ts.id,
        ts.industry_id,
        ts.user_id,
        ts.from_date,
        ts.to_date,
        ts.name,
        ts.report_type_id,
        COALESCE(rt.code, 'vat') AS report_type,
        COALESCE(sm.code, 'draft') AS status
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    v_user_id := COALESCE(v_user_id, v_rec.user_id);

    IF v_user_id IS NULL AND v_rec.industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id
        INTO v_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_rec.industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = v_rec.industry_id
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF LOWER(TRIM(v_rec.status)) IN ('submitted', 'paid') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot validate statement because it is already ' || v_rec.status || '.');
        RETURN;
    END IF;

    IF LOWER(TRIM(v_rec.status)) = 'cancelled' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot validate a cancelled statement.');
        RETURN;
    END IF;

    IF LOWER(TRIM(v_rec.report_type)) = 'gst' THEN
        v_is_vat := FALSE;
        v_tax_label := 'GST';
    ELSE
        v_is_vat := TRUE;
        v_tax_label := 'VAT';
    END IF;

    -- Confirmed move state and Entry move type
    -- NOTE: the entry type is normally named 'Journal Entry' with code='entry' (never 'entry'
    -- by name), so resolve it by code as well; otherwise the closing move is created with
    -- type_id = NULL and disappears from every query that joins account_move_type.
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted') ORDER BY CASE WHEN LOWER(TRIM(name)) = 'confirmed' THEN 0 ELSE 1 END LIMIT 1;
    SELECT id INTO v_entry_type_id
    FROM account_move_type
    WHERE LOWER(TRIM(name)) = 'entry'
       OR LOWER(TRIM(COALESCE(code, ''))) = 'entry'
       OR LOWER(TRIM(name)) IN ('journal entry', 'journal')
    ORDER BY CASE
                 WHEN LOWER(TRIM(name)) = 'entry' THEN 0
                 WHEN LOWER(TRIM(COALESCE(code, ''))) = 'entry' THEN 1
                 ELSE 2
             END, id
    LIMIT 1;

    -- 2. If a closing entry already exists for this statement, delete it first to recreate cleanly.
    -- Clear the FK reference before deleting the move, otherwise the delete violates
    -- tax_statement_closing_move_id_fkey on re-validation.
    UPDATE tax_statement SET closing_move_id = NULL WHERE id = v_id;
    FOR v_existing_closing_id IN
        SELECT id FROM account_move
        WHERE tax_statement_id = v_id
          AND (ref = 'Tax Closing Entry' OR name LIKE 'TAX/CLOSING/%' OR name LIKE 'TAX/%')
    LOOP
        DELETE FROM account_move_line WHERE move_id = v_existing_closing_id;
        DELETE FROM account_move WHERE id = v_existing_closing_id;
    END LOOP;

    -- 2b. Resolve participating stations and stamp tax_statement_id on all eligible period tax lines upon Validation
    IF to_regclass('public.tax_statement_industry_rel') IS NOT NULL THEN
        SELECT ARRAY_AGG(rel.industry_id)
        INTO v_stmt_station_ids
        FROM public.tax_statement_industry_rel rel
        WHERE rel.tax_statement_id = v_id;
    END IF;

    IF v_stmt_station_ids IS NULL OR array_length(v_stmt_station_ids, 1) IS NULL THEN
        IF v_rec.industry_id IS NOT NULL THEN
            v_stmt_station_ids := ARRAY[v_rec.industry_id];
        ELSE
            SELECT ARRAY_AGG(id) INTO v_stmt_station_ids FROM industry;
        END IF;
    END IF;

    -- Stamp ONLY tax lines matching this statement's regime (VAT or GST) up to this period end
    UPDATE account_move_line aml
    SET tax_statement_id = v_id
    FROM account_move m
    JOIN account_move_type amt ON amt.id = m.type_id
    WHERE aml.move_id = m.id
      AND m.industry_id = ANY(v_stmt_station_ids)
      AND m.move_date <= v_rec.to_date
      AND (
          m.move_date >= v_rec.from_date
          OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_rec.report_type_id, v_id)
      )
      AND (aml.tax_statement_id IS NULL OR aml.tax_statement_id = v_id)
      AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
      AND aml.line_type = 'tax'
      AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
      AND EXISTS (
          SELECT 1 FROM account_tax t
          WHERE t.id = aml.tax_line_id
            AND COALESCE(t.is_vat, FALSE) = v_is_vat
      );

    -- 3. Calculate period tax figures from lines connected to this statement
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00)
    INTO v_sales_vat, v_purchase_vat, v_adj_credit, v_adj_debit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_tax t ON t.id = aml.tax_line_id
    LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
    WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
      AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
      AND aml.line_type = 'tax'
      AND (
          ((m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND adj_ts.report_type_id = v_rec.report_type_id)
          OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
      );

    v_net_vat := (v_sales_vat - v_purchase_vat);
    v_net_with_adj := v_net_vat + (v_adj_credit - v_adj_debit);

    -- 4. Calculate Rolling Prior Tax Credit before from_date.
    -- The shared helper rebuilds the credit month by month (documents, manual
    -- adjustments, TAX-REFUND moves and the statement closing/settlement entry),
    -- attributing refunds/adjustments/closing entries to the statement they are
    -- linked to even when their move_date falls after that statement's period.
    v_prev_tax_credit := public.get_tax_prior_credit(
        v_stmt_station_ids,
        v_rec.report_type_id,
        v_is_vat,
        v_rec.from_date,
        CASE WHEN v_confirmed_state_id IS NULL THEN NULL ELSE ARRAY[v_confirmed_state_id] END
    );

    -- Refunds already paid on this statement are cash received.  If they exceed
    -- the credit available in this period, the excess is tax payable and must be
    -- carried into the closing entry / payment flow.
    SELECT COALESCE(SUM(COALESCE(p.amount, aml_bank.bank_debit, 0.00)), 0.00)
    INTO v_total_refund_amount
    FROM account_move m
    LEFT JOIN account_payment p
           ON p.move_id = m.id AND COALESCE(p.is_out, FALSE) = FALSE
    LEFT JOIN LATERAL (
        SELECT COALESCE(SUM(aml.debit), 0.00) AS bank_debit
        FROM account_move_line aml
        WHERE aml.move_id = m.id AND aml.line_type = 'liquidity'
    ) aml_bank ON TRUE
    WHERE m.tax_statement_id = v_id
      AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
      AND (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund');

    IF v_net_with_adj > 0 THEN
        v_credit_utilized := LEAST(v_prev_tax_credit, v_net_with_adj);
    ELSE
        v_credit_utilized := 0.00;
    END IF;

    v_net_payable_vat := GREATEST(
        v_net_with_adj - v_prev_tax_credit + v_total_refund_amount,
        0.00
    );

    -- 5. Resolve Accounts & Partner from Statement Lines (for GST) / Station FK Configuration (with fallback to Settings / mobile_users)
    IF NOT v_is_vat THEN
        SELECT aml.account_id INTO v_tax_received_acc_id
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
          AND aml.line_type = 'tax'
          AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice')
          AND COALESCE(t.is_vat, FALSE) = FALSE
          AND aml.account_id IS NOT NULL
        LIMIT 1;

        SELECT aml.account_id INTO v_tax_paid_acc_id
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
          AND aml.line_type = 'tax'
          AND LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill')
          AND COALESCE(t.is_vat, FALSE) = FALSE
          AND aml.account_id IS NOT NULL
        LIMIT 1;
    END IF;

    -- 5. Resolve Owner User from Active/Live Subscription of the Industry (NEVER from industry)
    IF v_rec.industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id
        INTO v_owner_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_rec.industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_owner_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_owner_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = v_rec.industry_id
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    ELSIF v_stmt_station_ids IS NOT NULL AND array_length(v_stmt_station_ids, 1) > 0 THEN
        SELECT sub.mobile_user_id
        INTO v_owner_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = ANY(v_stmt_station_ids)
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_owner_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_owner_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = ANY(v_stmt_station_ids)
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_owner_user_id IS NULL THEN
        v_owner_user_id := v_user_id;
    END IF;

    -- Fetch default accounts from the Owner mobile_users record (NEVER from industry)
    IF v_owner_user_id IS NOT NULL THEN
        SELECT
            default_account_tax_received_id,
            default_account_tax_paid_id,
            default_account_payable_id
        INTO
            v_owner_tax_received_id,
            v_owner_tax_paid_id,
            v_owner_payable_id
        FROM mobile_users
        WHERE id = v_owner_user_id;
    END IF;

    v_tax_received_acc_id := COALESCE(v_tax_received_acc_id, v_owner_tax_received_id);
    v_tax_paid_acc_id := COALESCE(v_tax_paid_acc_id, v_owner_tax_paid_id);
    v_payable_acc_id := COALESCE(v_payable_acc_id, v_owner_payable_id);

    IF v_tax_received_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_tax_received_id INTO v_tax_received_acc_id FROM settings LIMIT 1;
    END IF;
    IF v_tax_received_acc_id IS NULL THEN
        SELECT aml.account_id INTO v_tax_received_acc_id
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
          AND aml.line_type = 'tax'
          AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice')
        LIMIT 1;
    END IF;

    IF v_tax_paid_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_tax_paid_id INTO v_tax_paid_acc_id FROM settings LIMIT 1;
    END IF;
    IF v_tax_paid_acc_id IS NULL THEN
        SELECT aml.account_id INTO v_tax_paid_acc_id
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
          AND aml.line_type = 'tax'
          AND LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill')
        LIMIT 1;
    END IF;

    IF v_payable_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_payable_id INTO v_payable_acc_id FROM settings LIMIT 1;
    END IF;
    IF v_payable_acc_id IS NULL THEN
        v_payable_acc_id := v_tax_received_acc_id;
    END IF;

    -- Resolve Tax Authority payment partner based on report type (VAT vs GST) strictly from mobile_users
    IF v_is_vat THEN
        IF v_owner_user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_owner_user_id;
        END IF;
        IF v_partner_id IS NULL AND v_user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_user_id;
        END IF;
        IF v_partner_id IS NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE vat_payment_partner_id IS NOT NULL LIMIT 1;
        END IF;
    ELSE
        IF v_owner_user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_owner_user_id;
        END IF;
        IF v_partner_id IS NULL AND v_user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_user_id;
        END IF;
        IF v_partner_id IS NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE gst_payment_partner_id IS NOT NULL LIMIT 1;
        END IF;
    END IF;

    -- Dynamic Partner Payable: Check if the Tax Authority partner has a specific account_payable_id configured;
    -- If found, use it; if not found, keep the default one resolved from owner mobile_users.
    IF v_partner_id IS NOT NULL THEN
        SELECT account_payable_id INTO v_partner_payable_acc_id
        FROM mobile_users
        WHERE id = v_partner_id AND account_payable_id IS NOT NULL;

        IF v_partner_payable_acc_id IS NOT NULL THEN
            v_payable_acc_id := v_partner_payable_acc_id;
        END IF;
    END IF;

    -- Payment made at validation time: resolve the selected payment method's Cash/Bank account.
    -- When resolved, the closing entry credits this account directly instead of the Tax Payable
    -- (Accounts Payable) account, so the liability is settled in the same journal entry.
    IF v_payment_acc_id IS NULL AND v_payment_type_id IS NOT NULL THEN
        SELECT pt.account_id, pt.name
        INTO v_payment_acc_id, v_payment_method_name
        FROM payment_type pt
        WHERE pt.id = v_payment_type_id;
    END IF;

    IF v_payment_acc_id IS NOT NULL AND v_payment_method_name = '' THEN
        SELECT pt.name INTO v_payment_method_name
        FROM payment_type pt
        WHERE pt.account_id = v_payment_acc_id
        ORDER BY CASE WHEN COALESCE(pt.is_cash, FALSE) THEN 0 ELSE 1 END, pt.id ASC
        LIMIT 1;
    END IF;

    -- Subtract Tax Received / Tax Paid already closed by confirmed TAX-REFUND moves on this statement
    SELECT
        COALESCE(SUM(CASE WHEN aml.account_id = v_tax_received_acc_id THEN aml.debit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN aml.account_id = v_tax_paid_acc_id THEN aml.credit ELSE 0.00 END), 0.00)
    INTO v_refund_rec_debited, v_refund_paid_credited
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    WHERE m.tax_statement_id = v_id
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund')
      AND aml.line_type = 'tax';

    -- Format Closing Move Name
    v_closing_move_name := 'TAX/' || TO_CHAR(v_rec.to_date, 'YYYY') || '/' || TO_CHAR(v_rec.to_date, 'MM');

    -- When the tax is paid at validation time the closing entry is also the payment entry,
    -- so it is dated with the actual payment date (keeps Cash/Bank movements in the right period).
    IF v_payment_acc_id IS NOT NULL AND v_net_payable_vat > 0 THEN
        v_closing_move_date := v_payment_date;
    ELSE
        v_closing_move_date := v_rec.to_date;
    END IF;
    v_output_closing_amt := GREATEST(v_sales_vat + (v_adj_credit - v_adj_debit) - v_refund_rec_debited, 0.00);
    v_purchase_closing_amt := GREATEST(v_purchase_vat - v_refund_paid_credited, 0.00);

    -- Only generate Closing account_move if there is actual netting to perform (Output Tax > 0) or liability to settle (Net Payable > 0)
    IF v_net_payable_vat > 0 OR v_output_closing_amt > 0 THEN
        -- 6. Insert Closing account_move
        INSERT INTO account_move (
            name,
            type_id,
            move_date,
            state_id,
            industry_id,
            tax_statement_id,
            ref,
            narration,
            mobile_user_id
        ) VALUES (
            v_closing_move_name,
            v_entry_type_id,
            v_closing_move_date,
            v_confirmed_state_id,
            v_rec.industry_id,
            v_id,
            'Tax Closing Entry',
            'Tax Closing Entry for statement ' || COALESCE(v_rec.name, '#' || v_id::TEXT),
            v_partner_id
        ) RETURNING id INTO v_closing_move_id;

        -- 7. Insert balanced journal lines into account_move_line (Net Offset Presentation)
        IF v_net_payable_vat > 0 THEN
            -- Case A: Net Payable to Tax Authority (Output Tax + Net Adjustments exceeds Input Tax + Prior Credits)
            -- Line 1: Debit remaining Output Tax (Sales Tax + Net Adjustments) to close it out
            IF v_output_closing_amt > 0 THEN
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_tax_received_acc_id, v_output_closing_amt, 0.00, v_output_closing_amt, v_tax_label || ' on Sales (Output Tax Closing)', 'tax_closing', TRUE);
            END IF;

            -- Line 2: Credit remaining Input Tax for current period purchases utilized as offset
            IF v_purchase_closing_amt > 0 THEN
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_tax_paid_acc_id, 0.00, v_purchase_closing_amt, -v_purchase_closing_amt, v_tax_label || ' on Purchases (Input Tax Closing)', 'tax_closing', TRUE);
            END IF;

            -- Line 3: Credit Input Tax for previous tax credit utilized
            IF v_credit_utilized > 0 THEN
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_tax_paid_acc_id, 0.00, v_credit_utilized, -v_credit_utilized, 'Previous Tax Credit Utilized', 'tax_closing', TRUE);
            END IF;

            -- Line 4: Credit the selected payment method's Cash/Bank account when the tax is paid
            -- at validation time; otherwise credit the Tax Payable account for the remaining liability.
            IF v_payment_acc_id IS NOT NULL THEN
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_payment_acc_id, 0.00, v_net_payable_vat, -v_net_payable_vat,
                        'Tax Paid via ' || COALESCE(NULLIF(v_payment_method_name, ''), 'Selected Payment Method'),
                        'liquidity', TRUE);
                v_paid_amount := v_net_payable_vat;
            ELSE
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_payable_acc_id, 0.00, v_net_payable_vat, -v_net_payable_vat, 'Payable Tax Amount', 'tax_closing', TRUE);
            END IF;

        ELSE
            -- Case B: Excess Credit / Zero Payable with Sales VAT offset
            -- Line 1: Debit remaining Output Tax (Sales Tax + Net Adjustments) to close it out
            INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
            VALUES (v_closing_move_id, v_tax_received_acc_id, v_output_closing_amt, 0.00, v_output_closing_amt, v_tax_label || ' on Sales (Output Tax Closing)', 'tax_closing', TRUE);

            -- Line 2: Credit Input Tax only by the amount of purchases utilized to offset Output Tax
            IF v_purchase_closing_amt > 0 THEN
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_tax_paid_acc_id, 0.00, LEAST(v_purchase_closing_amt, v_output_closing_amt), -LEAST(v_purchase_closing_amt, v_output_closing_amt), v_tax_label || ' on Purchases (Offset against Output Tax)', 'tax_closing', TRUE);
            END IF;

            -- Line 3: If purchases were less than output tax, offset the remainder against previous tax credit
            IF v_credit_utilized > 0 THEN
                INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
                VALUES (v_closing_move_id, v_tax_paid_acc_id, 0.00, v_credit_utilized, -v_credit_utilized, 'Previous Tax Credit Utilized', 'tax_closing', TRUE);
            END IF;
        END IF;
    ELSE
        -- No Output Tax to offset and zero payable liability; unutilized input tax rolls forward naturally on Input Tax account
        v_closing_move_id := NULL;
        v_closing_move_name := NULL;
    END IF;

    -- 8. Update statement state to reviewed and store closing_move_id
    SELECT id INTO v_reviewed_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'reviewed' LIMIT 1;
    UPDATE tax_statement
    SET state_id = v_reviewed_id,
        closing_move_id = v_closing_move_id,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Statement validated and closing journal entry created successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'statement_id', v_id,
            'status', 'reviewed',
            'closing_move_id', v_closing_move_id,
            'closing_move_name', v_closing_move_name,
            'sales_vat', v_sales_vat,
            'purchase_vat', v_purchase_vat,
            'credit_utilized', v_credit_utilized,
            'net_payable_vat', v_net_payable_vat,
            'paid_amount', v_paid_amount,
            'payment_type_id', v_payment_type_id,
            'payment_account_id', v_payment_acc_id,
            'payment_method_name', v_payment_method_name,
            'payment_date', v_closing_move_date
        )
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.submit_tax_statement;
CREATE OR REPLACE PROCEDURE public.submit_tax_statement(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_submitted_id INT;
    v_paid_id INT;
    v_target_state_id INT;
    v_target_status VARCHAR;
    v_payable_amount NUMERIC(14, 2) := 0.00;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    SELECT ts.id, sm.code AS status
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'submitted' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Statement is already submitted.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'paid' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Statement is already paid.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'cancelled' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot submit a cancelled statement.');
        RETURN;
    END IF;

    -- Check if there is any payable tax amount recorded in the closing entry
    SELECT COALESCE(SUM(aml.credit), 0.00)
    INTO v_payable_amount
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    WHERE m.tax_statement_id = v_id
      AND aml.line_type = 'tax_closing'
      AND (aml.name = 'Payable Tax Amount' OR aml.name LIKE '%Payable%');

    IF v_payable_amount <= 0.00 THEN
        SELECT COALESCE(SUM(aml.credit), 0.00)
        INTO v_payable_amount
        FROM account_move_line aml
        WHERE aml.move_id = (SELECT closing_move_id FROM tax_statement WHERE id = v_id)
          AND aml.line_type = 'tax_closing'
          AND (aml.name = 'Payable Tax Amount' OR aml.name LIKE '%Payable%');
    END IF;

    SELECT id INTO v_submitted_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'submitted' LIMIT 1;
    SELECT id INTO v_paid_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'paid' LIMIT 1;

    -- If net payable amount is zero or negative, mark directly as Paid
    IF v_payable_amount <= 0.00 THEN
        v_target_state_id := COALESCE(v_paid_id, v_submitted_id);
        v_target_status := 'paid';
    ELSE
        v_target_state_id := v_submitted_id;
        v_target_status := 'submitted';
    END IF;

    UPDATE tax_statement
    SET state_id = v_target_state_id,
        file_date = COALESCE(file_date, CURRENT_DATE)
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', CASE
            WHEN v_target_status = 'paid' THEN 'Statement submitted and marked as Paid directly (zero payable amount).'
            ELSE 'Statement submitted and period locked.'
        END,
        'data', jsonb_build_object(
            'id', v_id,
            'statement_id', v_id,
            'status', v_target_status,
            'file_date', CURRENT_DATE
        )
    );
END;
$BODY$;


-- ====================================================================
-- 6. Pay Tax Statement Procedure (Debits Tax Payable, Credits Bank, Records account_payment)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.pay_tax_statement;
CREATE OR REPLACE PROCEDURE public.pay_tax_statement(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_amount NUMERIC(14, 2) := ABS((local_result->>'amount')::NUMERIC(14, 2));
    v_payment_date DATE := COALESCE((local_result->>'payment_date')::DATE, CURRENT_DATE);
    v_bank_acc_id INT := NULLIF((local_result->>'payment_account_id')::INT, 0);
    v_payment_type_id INT := NULLIF((local_result->>'payment_type_id')::INT, 0);
    v_reference TEXT := TRIM(COALESCE(local_result->>'reference', ''));
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', ''));

    v_paid_id INT;
    v_rec RECORD;
    v_payable_acc_id INT;
    v_partner_id INT := NULL;
    v_partner_payable_acc_id INT := NULL;
    v_entry_type_id INT;
    v_confirmed_state_id INT;
    v_payment_move_id INT;
    v_payment_state_id INT;
    new_payment_id INT;
    v_owner_user_id INT;
    v_owner_payable_id INT;
    v_owner_tax_received_id INT;
    v_owner_payment_acc_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid statement_id is required.');
        RETURN;
    END IF;

    SELECT ts.id, ts.name, ts.industry_id, ts.user_id, ts.report_type_id, sm.code AS status, LOWER(TRIM(COALESCE(rt.code, 'vat'))) AS report_type
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'cancelled' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot record payment for a cancelled statement.');
        RETURN;
    END IF;

    -- Idempotency: a statement must never have more than one Tax Authority Payment entry.
    IF EXISTS (
        SELECT 1
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        WHERE m.tax_statement_id = v_id
          AND (m.name LIKE 'TAX-PAY/%' OR m.ref = 'Tax Authority Payment')
          AND LOWER(TRIM(COALESCE(ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment is already recorded for this statement.');
        RETURN;
    END IF;

    -- 1. Auto-resolve payable amount from closing entry if not explicitly provided
    IF v_amount IS NULL OR v_amount <= 0 THEN
        SELECT aml.credit, aml.account_id
        INTO v_amount, v_payable_acc_id
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        WHERE m.tax_statement_id = v_id
          AND aml.line_type = 'tax_closing'
          AND aml.credit > 0
        LIMIT 1;
    END IF;

    IF v_amount IS NULL OR v_amount < 0 THEN
        v_amount := 0.00;
    END IF;

    -- 2. Resolve Owner User from Active/Live Subscription of the Industry (NEVER from industry)
    IF v_rec.industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id
        INTO v_owner_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_rec.industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_owner_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_owner_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = v_rec.industry_id
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_owner_user_id IS NOT NULL THEN
        SELECT
            default_account_payable_id,
            default_account_tax_received_id,
            default_payment_account_id
        INTO
            v_owner_payable_id,
            v_owner_tax_received_id,
            v_owner_payment_acc_id
        FROM mobile_users
        WHERE id = v_owner_user_id;
    END IF;

    -- Resolve Tax Authority partner based on report type (VAT vs GST) strictly from mobile_users
    IF v_rec.report_type = 'gst' THEN
        IF v_owner_user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_owner_user_id;
        END IF;
        IF v_partner_id IS NULL AND v_rec.user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_rec.user_id;
        END IF;
        IF v_partner_id IS NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE gst_payment_partner_id IS NOT NULL LIMIT 1;
        END IF;
        -- NOTE: the GST partner lives on mobile_users (report settings writes it there).
        -- The previous industry.gst_payment_partner_id fallback referenced a column
        -- that is not part of the schema model and is never written, so it only made
        -- this statement fail with "column does not exist" on databases created from
        -- the models (VAT keeps its industry.vat_payment_partner_id column, which
        -- is a real, configured field).
    ELSE
        IF v_owner_user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_owner_user_id;
        END IF;
        IF v_partner_id IS NULL AND v_rec.user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_rec.user_id;
        END IF;
        IF v_partner_id IS NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE vat_payment_partner_id IS NOT NULL LIMIT 1;
        END IF;
        IF v_partner_id IS NULL AND v_rec.industry_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM industry WHERE id = v_rec.industry_id;
        END IF;
    END IF;

    -- Dynamic Partner Payable: Check if the Tax Authority partner has a specific account_payable_id configured
    IF v_partner_id IS NOT NULL THEN
        SELECT account_payable_id INTO v_partner_payable_acc_id
        FROM mobile_users
        WHERE id = v_partner_id AND account_payable_id IS NOT NULL;

        IF v_partner_payable_acc_id IS NOT NULL THEN
            v_payable_acc_id := v_partner_payable_acc_id;
        END IF;
    END IF;

    -- Resolve Accounts strictly via Owner mobile_users (settings fallback ONLY if no fuel station/owner)
    IF v_payable_acc_id IS NULL THEN
        v_payable_acc_id := v_owner_payable_id;
    END IF;
    IF v_payable_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_payable_id INTO v_payable_acc_id FROM settings LIMIT 1;
    END IF;
    IF v_payable_acc_id IS NULL THEN
        v_payable_acc_id := v_owner_tax_received_id;
    END IF;
    IF v_payable_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_tax_received_id INTO v_payable_acc_id FROM settings LIMIT 1;
    END IF;

    -- Bank / Payment Account (Request -> Payment Type -> Owner mobile_users; settings ONLY if no fuel station/owner)
    IF v_bank_acc_id IS NULL AND v_payment_type_id IS NOT NULL THEN
        SELECT account_id INTO v_bank_acc_id FROM payment_type WHERE id = v_payment_type_id;
    END IF;
    IF v_bank_acc_id IS NULL THEN
        v_bank_acc_id := v_owner_payment_acc_id;
    END IF;
    IF v_bank_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_payment_account_id INTO v_bank_acc_id FROM settings LIMIT 1;
    END IF;

    IF v_amount > 0 AND v_bank_acc_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment account could not be found. Please configure default_payment_account_id on Owner account configuration or provide payment_account_id / payment_type_id.');
        RETURN;
    END IF;

    -- Resolve Move Type & State
    SELECT id INTO v_entry_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'entry' OR LOWER(TRIM(code)) = 'entry' LIMIT 1;
    IF v_entry_type_id IS NULL THEN
        SELECT id INTO v_entry_type_id FROM account_move_type ORDER BY id ASC LIMIT 1;
    END IF;

    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;
    IF v_confirmed_state_id IS NULL THEN
        SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'posted' LIMIT 1;
    END IF;
    SELECT id INTO v_payment_state_id FROM account_payment_state_master WHERE LOWER(TRIM(name)) IN ('posted', 'confirmed') LIMIT 1;

    -- 3. Create 1 account_move for the Tax Settlement (only if amount > 0)
    IF v_amount > 0 THEN
        INSERT INTO account_move (
            name,
            type_id,
            move_date,
            state_id,
            industry_id,
            tax_statement_id,
            ref,
            narration,
            mobile_user_id
        ) VALUES (
            'TAX-PAY/' || TO_CHAR(v_payment_date, 'YYYYMMDD') || '/' || v_id::TEXT,
            v_entry_type_id,
            v_payment_date,
            v_confirmed_state_id,
            v_rec.industry_id,
            v_id,
            'Tax Authority Payment',
            COALESCE(NULLIF(v_remarks, ''), 'Payment for Tax Statement ' || COALESCE(v_rec.name, '#' || v_id::TEXT)),
            v_partner_id
        ) RETURNING id INTO v_payment_move_id;

        -- 4. Create 2 Balanced Journal Lines
        -- Line 1: Counterpart -> DEBIT Tax Payable (Clears the liability to 0.00!)
        INSERT INTO account_move_line (
            move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, mobile_user_id
        ) VALUES (
            v_payment_move_id,
            v_payable_acc_id,
            v_amount,
            0.00,
            v_amount,
            COALESCE(NULLIF(v_reference, ''), 'Tax Liability Settlement - ' || COALESCE(v_rec.name, '#' || v_id::TEXT)),
            'payable',
            TRUE,
            v_partner_id
        );

        -- Line 2: Liquidity -> CREDIT Bank / Cash (Records money exiting the bank account!)
        INSERT INTO account_move_line (
            move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, mobile_user_id
        ) VALUES (
            v_payment_move_id,
            v_bank_acc_id,
            0.00,
            v_amount,
            -v_amount,
            COALESCE(NULLIF(v_remarks, ''), 'Bank Settlement - Tax Statement ' || COALESCE(v_rec.name, '#' || v_id::TEXT)),
            'liquidity',
            TRUE,
            v_partner_id
        );

        -- 5. Create Outbound account_payment Record for Audit Ledger & Reconciliation
        INSERT INTO account_payment (
            name,
            payment_date,
            amount,
            payment_account_id,
            payment_type_id,
            industry_id,
            mobile_user_id,
            state,
            state_id,
            move_id,
            is_out
        ) VALUES (
            'TAX-PAY/' || TO_CHAR(v_payment_date, 'YYYYMMDD') || '/' || v_id::TEXT,
            v_payment_date,
            v_amount,
            v_bank_acc_id,
            v_payment_type_id,
            v_rec.industry_id,
            v_partner_id,
            'posted',
            v_payment_state_id,
            v_payment_move_id,
            TRUE
        ) RETURNING id INTO new_payment_id;
    END IF;

    -- 6. Update Tax Statement state to Paid
    SELECT id INTO v_paid_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'paid' LIMIT 1;
    UPDATE tax_statement
    SET state_id = v_paid_id,
        remarks = COALESCE(remarks, '') || CASE WHEN v_remarks <> '' THEN ' [' || v_remarks || ' - Paid: ' || v_amount::TEXT || ']' ELSE ' [Paid: ' || v_amount::TEXT || ']' END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax Statement paid successfully. Liability cleared and bank entry recorded.',
        'data', jsonb_build_object(
            'statement_id', v_id,
            'payment_id', new_payment_id,
            'payment_move_id', v_payment_move_id,
            'payment_move_name', ('TAX-PAY/' || TO_CHAR(v_payment_date, 'YYYYMMDD') || '/' || v_id::TEXT),
            'amount', v_amount,
            'payment_date', v_payment_date,
            'status', 'paid'
        )
    );
END;
$BODY$;


-- ====================================================================
-- 7. Create Tax Adjustment Procedure (1 account_move + 2 lines)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.create_tax_adjustment;
CREATE OR REPLACE PROCEDURE public.create_tax_adjustment(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_amount NUMERIC(14, 2) := ABS((local_result->>'amount')::NUMERIC(14, 2));
    v_type VARCHAR := LOWER(TRIM(COALESCE(local_result->>'adjustment_type', 'credit')));
    v_reference TEXT := NULLIF(TRIM(COALESCE(local_result->>'reference', '')), '');
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', ''));
    v_line_label TEXT;
    v_date DATE := COALESCE((local_result->>'date')::DATE, CURRENT_DATE);
    v_industry_id INT;
    v_stmt_user_id INT;
    v_report_type VARCHAR := 'vat';
    v_is_vat BOOLEAN := TRUE;
    v_stmt_station_ids INT[];
    v_entry_type_id INT;
    v_confirmed_state_id INT;
    v_tax_account_ids INT[];
    v_tax_cnt INT := 0;
    v_idx INT := 0;
    v_share_amt NUMERIC(14, 2) := 0.00;
    v_running_amt NUMERIC(14, 2) := 0.00;
    v_line_amt NUMERIC(14, 2) := 0.00;
    v_payment_type_id INT := NULLIF(COALESCE((local_result->>'payment_type_id')::INT, (local_result->>'payment_method_id')::INT), 0);
    v_asset_account_id INT;
    v_owner_user_id INT;
    v_owner_tax_received_id INT;
    v_owner_payment_acc_id INT;
    v_move_name VARCHAR;
    v_existing_count INT := 0;
    new_move_id INT;
BEGIN
    IF v_id IS NULL OR v_amount IS NULL OR v_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid statement_id and positive amount are required.');
        RETURN;
    END IF;

    SELECT ts.industry_id, ts.user_id, LOWER(TRIM(COALESCE(rt.code, 'vat')))
    INTO v_industry_id, v_stmt_user_id, v_report_type
    FROM tax_statement ts
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    WHERE ts.id = v_id;

    IF v_industry_id IS NULL AND v_stmt_user_id IS NULL AND NOT EXISTS (SELECT 1 FROM tax_statement WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    v_is_vat := (COALESCE(v_report_type, 'vat') <> 'gst');

    IF to_regclass('public.tax_statement_industry_rel') IS NOT NULL THEN
        SELECT ARRAY_AGG(DISTINCT rel.industry_id)
        INTO v_stmt_station_ids
        FROM public.tax_statement_industry_rel rel
        WHERE rel.tax_statement_id = v_id
          AND rel.industry_id IS NOT NULL;
    END IF;
    IF (v_stmt_station_ids IS NULL OR array_length(v_stmt_station_ids, 1) IS NULL) AND v_industry_id IS NOT NULL THEN
        v_stmt_station_ids := ARRAY[v_industry_id];
    END IF;

    SELECT id INTO v_entry_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'entry' OR LOWER(TRIM(code)) = 'entry' LIMIT 1;
    IF v_entry_type_id IS NULL THEN
        SELECT id INTO v_entry_type_id FROM account_move_type ORDER BY id ASC LIMIT 1;
    END IF;

    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;
    IF v_confirmed_state_id IS NULL THEN
        SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'posted' LIMIT 1;
    END IF;

    -- Resolve Owner User from Active/Live Subscription of the applied Industry(s)
    IF v_stmt_station_ids IS NOT NULL AND array_length(v_stmt_station_ids, 1) > 0 THEN
        SELECT sub.mobile_user_id
        INTO v_owner_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = ANY(v_stmt_station_ids)
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_owner_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_owner_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = ANY(v_stmt_station_ids)
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_owner_user_id IS NULL AND v_stmt_user_id IS NOT NULL THEN
        v_owner_user_id := v_stmt_user_id;
    END IF;

    IF (v_stmt_station_ids IS NULL OR array_length(v_stmt_station_ids, 1) IS NULL) AND v_owner_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(DISTINCT sub.industry_id)
        INTO v_stmt_station_ids
        FROM subscriptions sub
        WHERE sub.mobile_user_id = v_owner_user_id
          AND sub.industry_id IS NOT NULL;
    END IF;

    IF v_owner_user_id IS NOT NULL THEN
        SELECT
            default_account_tax_received_id,
            default_payment_account_id
        INTO
            v_owner_tax_received_id,
            v_owner_payment_acc_id
        FROM mobile_users
        WHERE id = v_owner_user_id;
    END IF;

    -- Asset Account: Selected Payment Method's account_id -> fallback Owner's Default Payment Account (settings ONLY if no station/owner)
    IF v_payment_type_id IS NOT NULL THEN
        SELECT account_id INTO v_asset_account_id FROM payment_type WHERE id = v_payment_type_id;
        IF v_asset_account_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected payment method does not have an account configured.');
            RETURN;
        END IF;
    END IF;

    IF v_asset_account_id IS NULL THEN
        v_asset_account_id := v_owner_payment_acc_id;
    END IF;
    IF v_asset_account_id IS NULL AND v_owner_user_id IS NULL AND v_industry_id IS NULL THEN
        SELECT default_payment_account_id INTO v_asset_account_id FROM settings LIMIT 1;
    END IF;

    IF v_asset_account_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Default payment account is not configured on Owner account configuration.');
        RETURN;
    END IF;

    -- Tax Account(s): Applied/Owner Industry(s) active Sales Taxes -> fallback strictly to Owner.default_account_tax_received_id
    IF v_stmt_station_ids IS NOT NULL AND array_length(v_stmt_station_ids, 1) > 0 THEN
        SELECT ARRAY_AGG(DISTINCT t.account_id ORDER BY t.account_id)
        INTO v_tax_account_ids
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        WHERE t.industry_id = ANY(v_stmt_station_ids)
          AND COALESCE(t.is_active, TRUE) = TRUE
          AND COALESCE(t.is_template, FALSE) = FALSE
          AND COALESCE(t.is_system_tax, FALSE) = FALSE
          AND COALESCE(t.is_vat, FALSE) = v_is_vat
          AND t.account_id IS NOT NULL
          AND (
              LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%sale%'
              OR LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%invoice%'
              OR t.type_id = 1
          );
    END IF;

    IF v_tax_account_ids IS NULL OR array_length(v_tax_account_ids, 1) IS NULL THEN
        IF v_owner_tax_received_id IS NOT NULL THEN
            v_tax_account_ids := ARRAY[v_owner_tax_received_id];
        ELSIF v_owner_user_id IS NULL AND v_industry_id IS NULL THEN
            SELECT ARRAY[default_account_tax_received_id]
            INTO v_tax_account_ids
            FROM settings
            WHERE default_account_tax_received_id IS NOT NULL
            LIMIT 1;
        END IF;
    END IF;

    IF v_tax_account_ids IS NULL OR array_length(v_tax_account_ids, 1) IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Received account is not configured on Taxes or Owner account configuration.');
        RETURN;
    END IF;

    v_line_label := COALESCE(
        CASE
            WHEN v_reference IS NOT NULL AND v_remarks <> '' THEN v_reference || ' - ' || v_remarks
            WHEN v_reference IS NOT NULL THEN v_reference
            WHEN v_remarks <> '' THEN v_remarks
            ELSE NULL
        END,
        'Tax Adjustment'
    );

    v_move_name := 'TAX-ADJ/' || TO_CHAR(v_date, 'YYYYMMDD') || '/' || v_id::TEXT;
    SELECT COUNT(id) INTO v_existing_count FROM account_move WHERE name LIKE v_move_name || '%';
    IF v_existing_count > 0 THEN
        v_move_name := v_move_name || '-' || (v_existing_count + 1)::TEXT;
    END IF;

    -- Create 1 account_move
    INSERT INTO account_move (
        name,
        type_id,
        move_date,
        state_id,
        industry_id,
        tax_statement_id,
        ref,
        narration
    ) VALUES (
        v_move_name,
        v_entry_type_id,
        v_date,
        v_confirmed_state_id,
        v_industry_id,
        v_id,
        'Tax Adjustment',
        v_line_label
    ) RETURNING id INTO new_move_id;

    -- Create balanced journal lines: Tax Account(s) vs Owner Default Payment Account
    v_tax_cnt := array_length(v_tax_account_ids, 1);
    v_share_amt := ROUND(v_amount / v_tax_cnt, 2);

    IF v_type IN ('credit', 'increase_tax') THEN
        -- Debit Asset/Payment Account, Credit Tax Received Account(s)
        INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
        VALUES (new_move_id, v_asset_account_id, v_amount, 0.00, v_amount, v_line_label, 'liquidity', TRUE);

        FOR v_idx IN 1..v_tax_cnt LOOP
            IF v_idx = v_tax_cnt THEN
                v_line_amt := v_amount - v_running_amt;
            ELSE
                v_line_amt := v_share_amt;
                v_running_amt := v_running_amt + v_line_amt;
            END IF;
            INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, tax_statement_id)
            VALUES (new_move_id, v_tax_account_ids[v_idx], 0.00, v_line_amt, -v_line_amt, v_line_label, 'tax', TRUE, v_id);
        END LOOP;
    ELSE
        -- Tax Paid / Settlement: Debit Tax Received Liability (decreases), Credit Asset/Payment Account (decreases)
        FOR v_idx IN 1..v_tax_cnt LOOP
            IF v_idx = v_tax_cnt THEN
                v_line_amt := v_amount - v_running_amt;
            ELSE
                v_line_amt := v_share_amt;
                v_running_amt := v_running_amt + v_line_amt;
            END IF;
            INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, tax_statement_id)
            VALUES (new_move_id, v_tax_account_ids[v_idx], v_line_amt, 0.00, v_line_amt, v_line_label, 'tax', TRUE, v_id);
        END LOOP;

        INSERT INTO account_move_line (move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab)
        VALUES (new_move_id, v_asset_account_id, 0.00, v_amount, -v_amount, v_line_label, 'liquidity', TRUE);
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax Adjustment journal entry created successfully.',
        'data', jsonb_build_object('move_id', new_move_id, 'move_name', v_move_name, 'amount', v_amount)
    );
END;
$BODY$;


-- ====================================================================
-- 7.1 Create Tax Refund Procedure (1 TAX-REFUND move: zeroes Tax Received, increases Bank/Cash, decreases Tax Paid + 1 inbound account_payment)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.create_vat_refund;
CREATE OR REPLACE PROCEDURE public.create_vat_refund(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'id')::INT, (local_result->>'rec_id')::INT);
    v_refund_amount NUMERIC(14, 2) := ABS(COALESCE((local_result->>'refund_amount')::NUMERIC(14, 2), (local_result->>'amount')::NUMERIC(14, 2), 0.00));
    v_credit_amount NUMERIC(14, 2) := ABS(COALESCE((local_result->>'credit_amount')::NUMERIC(14, 2), (local_result->>'adjustment_amount')::NUMERIC(14, 2), v_refund_amount));
    v_deduction_amount NUMERIC(14, 2) := 0.00;
    v_payment_type_id INT := COALESCE((local_result->>'payment_type_id')::INT, (local_result->>'payment_method_id')::INT);
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', 'Tax Refund'));
    v_date DATE := COALESCE((local_result->>'date')::DATE, (local_result->>'payment_date')::DATE, CURRENT_DATE);
    v_rec RECORD;
    v_is_vat BOOLEAN := TRUE;
    v_stmt_station_ids INT[];
    v_confirmed_state_ids INT[];
    v_entry_type_id INT;
    v_confirmed_state_id INT;
    v_payment_state_id INT;
    v_tax_received_acc_id INT;
    v_tax_paid_acc_id INT;
    v_bank_acc_id INT;
    v_exp_account_id INT;
    v_owner_user_id INT;
    v_partner_id INT := NULL;
    v_owner_tax_received_id INT;
    v_owner_tax_paid_id INT;
    v_owner_purchase_acc_id INT;
    v_owner_payment_acc_id INT;
    v_sales_vat NUMERIC(14, 2) := 0.00;
    v_adj_rec_net NUMERIC(14, 2) := 0.00;
    v_prev_refund_rec_debited NUMERIC(14, 2) := 0.00;
    v_unclosed_sales_vat NUMERIC(14, 2) := 0.00;
    v_total_tax_paid_credit NUMERIC(14, 2) := 0.00;
    v_refund_move_name VARCHAR;
    v_existing_refund_count INT := 0;
    new_refund_move_id INT;
    new_payment_id INT;
BEGIN
    -- Fallback: if refund_amount is zero but credit_amount was passed
    IF v_refund_amount <= 0 AND v_credit_amount > 0 THEN
        v_refund_amount := v_credit_amount;
    END IF;

    IF v_credit_amount < v_refund_amount THEN
        v_credit_amount := v_refund_amount;
    END IF;

    v_deduction_amount := v_credit_amount - v_refund_amount;

    IF v_id IS NULL OR v_credit_amount IS NULL OR v_credit_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Valid statement_id and positive refund/credit amount are required.');
        RETURN;
    END IF;

    -- Fetch Statement Header
    SELECT ts.id, ts.name, ts.industry_id, ts.user_id, ts.report_type_id, ts.from_date, ts.to_date,
           LOWER(TRIM(COALESCE(sm.code, 'draft'))) AS status,
           LOWER(TRIM(COALESCE(rt.code, 'vat'))) AS report_type
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    IF v_rec.status = 'cancelled' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot create refund for a cancelled statement.');
        RETURN;
    END IF;

    v_is_vat := (COALESCE(v_rec.report_type, 'vat') <> 'gst');

    IF to_regclass('public.tax_statement_industry_rel') IS NOT NULL THEN
        SELECT ARRAY_AGG(DISTINCT rel.industry_id)
        INTO v_stmt_station_ids
        FROM public.tax_statement_industry_rel rel
        WHERE rel.tax_statement_id = v_id
          AND rel.industry_id IS NOT NULL;
    END IF;
    IF (v_stmt_station_ids IS NULL OR array_length(v_stmt_station_ids, 1) IS NULL) AND v_rec.industry_id IS NOT NULL THEN
        v_stmt_station_ids := ARRAY[v_rec.industry_id];
    END IF;

    SELECT id INTO v_entry_type_id FROM account_move_type WHERE LOWER(TRIM(name)) = 'entry' OR LOWER(TRIM(code)) = 'entry' LIMIT 1;
    IF v_entry_type_id IS NULL THEN
        SELECT id INTO v_entry_type_id FROM account_move_type ORDER BY id ASC LIMIT 1;
    END IF;

    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;
    IF v_confirmed_state_ids IS NOT NULL AND array_length(v_confirmed_state_ids, 1) > 0 THEN
        v_confirmed_state_id := v_confirmed_state_ids[1];
    END IF;

    SELECT id INTO v_payment_state_id FROM account_payment_state_master WHERE LOWER(TRIM(name)) IN ('posted', 'confirmed') LIMIT 1;
    IF v_payment_state_id IS NULL THEN
        SELECT id INTO v_payment_state_id FROM account_payment_state_master ORDER BY id ASC LIMIT 1;
    END IF;

    -- Resolve Owner User from Active/Live Subscription of the applied Industry(s)
    IF v_stmt_station_ids IS NOT NULL AND array_length(v_stmt_station_ids, 1) > 0 THEN
        SELECT sub.mobile_user_id
        INTO v_owner_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = ANY(v_stmt_station_ids)
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_owner_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_owner_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = ANY(v_stmt_station_ids)
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_owner_user_id IS NULL AND v_rec.user_id IS NOT NULL THEN
        v_owner_user_id := v_rec.user_id;
    END IF;

    IF (v_stmt_station_ids IS NULL OR array_length(v_stmt_station_ids, 1) IS NULL) AND v_owner_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(DISTINCT sub.industry_id)
        INTO v_stmt_station_ids
        FROM subscriptions sub
        WHERE sub.mobile_user_id = v_owner_user_id
          AND sub.industry_id IS NOT NULL;
    END IF;

    IF v_owner_user_id IS NOT NULL THEN
        SELECT
            default_account_tax_received_id,
            default_account_tax_paid_id,
            default_purchase_account_id,
            default_payment_account_id
        INTO
            v_owner_tax_received_id,
            v_owner_tax_paid_id,
            v_owner_purchase_acc_id,
            v_owner_payment_acc_id
        FROM mobile_users
        WHERE id = v_owner_user_id;
    END IF;

    -- Resolve Tax Authority partner based on report type (VAT vs GST)
    IF v_rec.report_type = 'gst' THEN
        IF v_owner_user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_owner_user_id;
        END IF;
        IF v_partner_id IS NULL AND v_rec.user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_rec.user_id;
        END IF;
    ELSE
        IF v_owner_user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_owner_user_id;
        END IF;
        IF v_partner_id IS NULL AND v_rec.user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_rec.user_id;
        END IF;
    END IF;

    -- Resolve Tax Received Account (Sales Tax account -> Owner.default_account_tax_received_id; settings ONLY if no station/owner)
    IF v_stmt_station_ids IS NOT NULL AND array_length(v_stmt_station_ids, 1) > 0 THEN
        SELECT t.account_id
        INTO v_tax_received_acc_id
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        WHERE t.industry_id = ANY(v_stmt_station_ids)
          AND COALESCE(t.is_active, TRUE) = TRUE
          AND COALESCE(t.is_template, FALSE) = FALSE
          AND COALESCE(t.is_system_tax, FALSE) = FALSE
          AND COALESCE(t.is_vat, FALSE) = v_is_vat
          AND t.account_id IS NOT NULL
          AND (LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%sale%' OR LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%invoice%' OR t.type_id = 1)
        ORDER BY t.id ASC
        LIMIT 1;
    END IF;
    IF v_tax_received_acc_id IS NULL THEN
        v_tax_received_acc_id := v_owner_tax_received_id;
    END IF;
    IF v_tax_received_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_tax_received_id INTO v_tax_received_acc_id FROM settings LIMIT 1;
    END IF;

    -- Resolve Tax Paid Account (Purchase Tax account -> Owner.default_account_tax_paid_id; settings ONLY if no station/owner)
    IF v_stmt_station_ids IS NOT NULL AND array_length(v_stmt_station_ids, 1) > 0 THEN
        SELECT t.account_id
        INTO v_tax_paid_acc_id
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        WHERE t.industry_id = ANY(v_stmt_station_ids)
          AND COALESCE(t.is_active, TRUE) = TRUE
          AND COALESCE(t.is_template, FALSE) = FALSE
          AND COALESCE(t.is_system_tax, FALSE) = FALSE
          AND COALESCE(t.is_vat, FALSE) = v_is_vat
          AND t.account_id IS NOT NULL
          AND (LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%purchase%' OR LOWER(TRIM(COALESCE(tt.name, ''))) ILIKE '%bill%' OR t.type_id = 2)
        ORDER BY t.id ASC
        LIMIT 1;
    END IF;
    IF v_tax_paid_acc_id IS NULL THEN
        v_tax_paid_acc_id := v_owner_tax_paid_id;
    END IF;
    IF v_tax_paid_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_account_tax_paid_id INTO v_tax_paid_acc_id FROM settings LIMIT 1;
    END IF;

    IF v_tax_paid_acc_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Paid account is not configured on Taxes or Owner account configuration.');
        RETURN;
    END IF;

    -- Expense Account for fee/cutting deductions (only used when v_deduction_amount > 0)
    v_exp_account_id := (local_result->>'expense_account_id')::INT;
    IF v_exp_account_id IS NULL THEN
        v_exp_account_id := v_owner_purchase_acc_id;
    END IF;
    IF v_exp_account_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_purchase_account_id INTO v_exp_account_id FROM settings LIMIT 1;
    END IF;

    -- Bank / Payment Account (Selected Payment Method -> Owner.default_payment_account_id; settings ONLY if no station/owner)
    IF v_payment_type_id IS NOT NULL THEN
        SELECT account_id INTO v_bank_acc_id FROM payment_type WHERE id = v_payment_type_id;
        IF v_bank_acc_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected payment method does not have an account configured.');
            RETURN;
        END IF;
    END IF;
    IF v_bank_acc_id IS NULL THEN
        v_bank_acc_id := v_owner_payment_acc_id;
    END IF;
    IF v_bank_acc_id IS NULL AND v_owner_user_id IS NULL AND v_rec.industry_id IS NULL THEN
        SELECT default_payment_account_id INTO v_bank_acc_id FROM settings LIMIT 1;
    END IF;

    IF v_bank_acc_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment account could not be found for the selected payment method.');
        RETURN;
    END IF;

    -- Compute remaining unclosed Sales VAT (Tax Received liability) on this statement so Tax Received closes to 0.00 first
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND aml.account_id = v_tax_received_acc_id THEN aml.credit - aml.debit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund') AND aml.account_id = v_tax_received_acc_id THEN aml.debit ELSE 0.00 END), 0.00)
    INTO v_sales_vat, v_adj_rec_net, v_prev_refund_rec_debited
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_tax t ON t.id = aml.tax_line_id
    WHERE (
        COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
        OR (
            v_rec.status IN ('draft', 'in_review')
            AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
            AND v_stmt_station_ids IS NOT NULL
            AND m.industry_id = ANY(v_stmt_station_ids)
            AND m.move_date <= v_rec.to_date
            AND (
                m.move_date >= v_rec.from_date
                OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_rec.report_type_id, v_id)
            )
            AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice')
            AND COALESCE(t.is_vat, FALSE) = v_is_vat
        )
    )
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND aml.line_type = 'tax';

    v_unclosed_sales_vat := GREATEST(v_sales_vat + v_adj_rec_net - v_prev_refund_rec_debited, 0.00);
    IF v_unclosed_sales_vat > 0 AND v_tax_received_acc_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Received account is not configured on Taxes or Owner account configuration.');
        RETURN;
    END IF;

    v_total_tax_paid_credit := v_unclosed_sales_vat + v_credit_amount;

    -- ====================================================================
    -- Single Balanced Move: TAX-REFUND (Zeroes Tax Received, Increases Cash/Bank, Decreases Tax Paid)
    -- ====================================================================
    v_refund_move_name := 'TAX-REFUND/' || TO_CHAR(v_date, 'YYYYMMDD') || '/' || v_id::TEXT;
    SELECT COUNT(id) INTO v_existing_refund_count FROM account_move WHERE name LIKE v_refund_move_name || '%';
    IF v_existing_refund_count > 0 THEN
        v_refund_move_name := v_refund_move_name || '-' || (v_existing_refund_count + 1)::TEXT;
    END IF;

    INSERT INTO account_move (
        name,
        type_id,
        move_date,
        state_id,
        industry_id,
        tax_statement_id,
        ref,
        narration,
        mobile_user_id
    ) VALUES (
        v_refund_move_name,
        v_entry_type_id,
        v_date,
        v_confirmed_state_id,
        v_rec.industry_id,
        v_id,
        'Tax Authority Refund',
        COALESCE(NULLIF(v_remarks, ''), 'Tax Refund received for Statement ' || COALESCE(v_rec.name, '#' || v_id::TEXT)),
        v_partner_id
    ) RETURNING id INTO new_refund_move_id;

    -- Line 1: DEBIT Tax Received Liability (closes remaining Sales VAT liability to 0.00)
    IF v_unclosed_sales_vat > 0 THEN
        INSERT INTO account_move_line (
            move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, tax_statement_id, mobile_user_id
        ) VALUES (
            new_refund_move_id, v_tax_received_acc_id, v_unclosed_sales_vat, 0.00, v_unclosed_sales_vat,
            'Output Tax Settled via Refund - ' || COALESCE(v_rec.name, '#' || v_id::TEXT),
            'tax', TRUE, v_id, v_partner_id
        );
    END IF;

    -- Line 2: DEBIT Payment Method Cash / Bank Account (increases Cash/Bank Asset)
    IF v_refund_amount > 0 THEN
        INSERT INTO account_move_line (
            move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, mobile_user_id
        ) VALUES (
            new_refund_move_id, v_bank_acc_id, v_refund_amount, 0.00, v_refund_amount,
            COALESCE(NULLIF(v_remarks, ''), 'Tax Refund Bank Deposit - ' || COALESCE(v_rec.name, '#' || v_id::TEXT)),
            'liquidity', TRUE, v_partner_id
        );
    END IF;

    -- Line 3: DEBIT Expense/Fee Account for any cutting/deduction
    IF v_deduction_amount > 0 AND v_exp_account_id IS NOT NULL THEN
        INSERT INTO account_move_line (
            move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, mobile_user_id
        ) VALUES (
            new_refund_move_id, v_exp_account_id, v_deduction_amount, 0.00, v_deduction_amount,
            'Tax Refund Deduction / Fee - ' || COALESCE(v_rec.name, '#' || v_id::TEXT),
            'product', TRUE, v_partner_id
        );
    END IF;

    -- Line 4: CREDIT Tax Paid Asset (decreases Tax Paid / Input VAT Asset by unclosed Sales VAT + claimed credit)
    INSERT INTO account_move_line (
        move_id, account_id, debit, credit, balance, name, line_type, exclude_from_invoice_tab, tax_statement_id, mobile_user_id
    ) VALUES (
        new_refund_move_id, v_tax_paid_acc_id, 0.00, v_total_tax_paid_credit, -v_total_tax_paid_credit,
        COALESCE(NULLIF(v_remarks, ''), 'Tax Paid Credit Refunded - ' || COALESCE(v_rec.name, '#' || v_id::TEXT)),
        'tax', TRUE, v_id, v_partner_id
    );

    -- Inbound account_payment for audit & bank reconciliation matching actual cash received
    IF v_refund_amount > 0 THEN
        INSERT INTO account_payment (
            name,
            payment_date,
            amount,
            payment_account_id,
            payment_type_id,
            industry_id,
            mobile_user_id,
            state,
            state_id,
            move_id,
            is_out
        ) VALUES (
            v_refund_move_name,
            v_date,
            v_refund_amount,
            v_bank_acc_id,
            v_payment_type_id,
            v_rec.industry_id,
            v_partner_id,
            'posted',
            v_payment_state_id,
            new_refund_move_id,
            FALSE
        ) RETURNING id INTO new_payment_id;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax Refund recorded successfully.',
        'data', jsonb_build_object(
            'statement_id', v_id,
            'move_id', new_refund_move_id,
            'refund_move_id', new_refund_move_id,
            'payment_id', new_payment_id,
            'refund_amount', v_refund_amount,
            'credit_amount', v_credit_amount,
            'deduction_amount', v_deduction_amount,
            'output_tax_closed', v_unclosed_sales_vat,
            'tax_paid_credited', v_total_tax_paid_credit,
            'date', v_date
        )
    );
END;
$BODY$;


-- ====================================================================
-- 8. Reset to Draft & Cancel Procedures
-- ====================================================================
DROP PROCEDURE IF EXISTS public.reset_tax_statement_to_draft;
CREATE OR REPLACE PROCEDURE public.reset_tax_statement_to_draft(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_draft_id INT;
    v_closing_move_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    SELECT ts.id, sm.code AS status
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'submitted' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot reset a submitted statement to draft.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) = 'paid' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot reset a paid statement to draft.');
        RETURN;
    END IF;

    -- 1. If closing or payment entry exists, delete its journal lines, payment records, and the move.
    -- Clear the FK reference first so the related account_move can be deleted.
    UPDATE tax_statement SET closing_move_id = NULL WHERE id = v_id;
    FOR v_closing_move_id IN
        SELECT id FROM account_move
        WHERE tax_statement_id = v_id
          AND (ref IN ('Tax Closing Entry', 'Tax Authority Payment') OR name LIKE 'TAX/CLOSING/%' OR name LIKE 'TAX/%' OR name LIKE 'TAX-PAY/%')
    LOOP
        DELETE FROM account_payment WHERE move_id = v_closing_move_id;
        DELETE FROM account_move_line WHERE move_id = v_closing_move_id;
        DELETE FROM account_move WHERE id = v_closing_move_id;
    END LOOP;

    -- 2. Transition statement back to Draft
    SELECT id INTO v_draft_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'draft' LIMIT 1;
    UPDATE tax_statement SET state_id = v_draft_id, file_date = NULL WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Statement reset to Draft and closing entry deleted successfully.',
        'data', jsonb_build_object('id', v_id, 'statement_id', v_id, 'status', 'draft')
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.cancel_tax_statement;
CREATE OR REPLACE PROCEDURE public.cancel_tax_statement(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := (local_result->>'statement_id')::INT;
    v_cancelled_id INT;
    v_closing_move_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    SELECT ts.id, sm.code AS status
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE ts.id = v_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax Statement not found.');
        RETURN;
    END IF;

    IF LOWER(TRIM(COALESCE(v_rec.status, ''))) IN ('submitted', 'paid') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot cancel an officially submitted or paid statement. Filed statements must be amended, not cancelled.');
        RETURN;
    END IF;

    SELECT id INTO v_cancelled_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' LIMIT 1;
    UPDATE tax_statement SET state_id = v_cancelled_id WHERE id = v_id;

    -- 1. Delete closing or payment entry if exists.
    -- Clear the FK reference first so the related account_move can be deleted.
    UPDATE tax_statement SET closing_move_id = NULL WHERE id = v_id;
    FOR v_closing_move_id IN
        SELECT id FROM account_move
        WHERE tax_statement_id = v_id
          AND (ref IN ('Tax Closing Entry', 'Tax Authority Payment') OR name LIKE 'TAX/CLOSING/%' OR name LIKE 'TAX/%' OR name LIKE 'TAX-PAY/%')
    LOOP
        DELETE FROM account_payment WHERE move_id = v_closing_move_id;
        DELETE FROM account_move_line WHERE move_id = v_closing_move_id;
        DELETE FROM account_move WHERE id = v_closing_move_id;
    END LOOP;

    -- 2. Unlock regular invoice/bill tax lines & moves
    UPDATE account_move_line SET tax_statement_id = NULL WHERE tax_statement_id = v_id;
    UPDATE account_move SET tax_statement_id = NULL WHERE tax_statement_id = v_id;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Statement cancelled, closing entry deleted, and moves unlocked.');
END;
$BODY$;


-- ====================================================================
-- 9. Get Reports Ledger Entries (Detailed Lines forming Tax Summary for VAT & GST)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_reports_ledger_entries;
CREATE OR REPLACE PROCEDURE public.get_reports_ledger_entries(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', local_result->>'type', '')));
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_statement_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'tax_statement_id')::INT);
    v_status VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', '')));
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_offset INT;

    v_report_type_code VARCHAR;
    v_is_vat BOOLEAN := TRUE;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];

    v_total_records INT := 0;
    v_total_pages INT := 1;
    v_total_debit NUMERIC(14, 2) := 0.00;
    v_total_credit NUMERIC(14, 2) := 0.00;
    v_net_balance NUMERIC(14, 2) := 0.00;
    v_records JSONB := '[]'::jsonb;
BEGIN
    -- If statement_id passed, retrieve statement dates and fuel station ID if missing
    IF v_statement_id IS NOT NULL THEN
        SELECT
            COALESCE(v_industry_id, ts.industry_id),
            COALESCE(v_report_type_id, ts.report_type_id),
            COALESCE(v_from_date, ts.from_date),
            COALESCE(v_to_date, ts.to_date)
        INTO v_industry_id, v_report_type_id, v_from_date, v_to_date
        FROM tax_statement ts
        WHERE ts.id = v_statement_id;
    END IF;

    -- Resolve report_type_id from text ('vat' or 'gst') if string provided
    IF v_report_type_id IS NULL AND v_report_type_str != '' THEN
        SELECT id, LOWER(TRIM(code)) INTO v_report_type_id, v_report_type_code
        FROM tax_report_type
        WHERE LOWER(TRIM(code)) = v_report_type_str
        LIMIT 1;
    ELSIF v_report_type_id IS NOT NULL THEN
        SELECT LOWER(TRIM(code)) INTO v_report_type_code
        FROM tax_report_type
        WHERE id = v_report_type_id;
    ELSE
        -- Default to vat if unspecified
        SELECT id, 'vat' INTO v_report_type_id, v_report_type_code
        FROM tax_report_type
        WHERE LOWER(TRIM(code)) = 'vat'
        LIMIT 1;
    END IF;

    IF v_report_type_code = 'vat' THEN
        v_is_vat := TRUE;
    ELSE
        v_is_vat := FALSE;
    END IF;

    -- Default status: if statement_id passed -> 'filed', else -> 'all'
    IF v_status = '' THEN
        IF v_statement_id IS NOT NULL THEN
            v_status := 'filed';
        ELSE
            v_status := 'all';
        END IF;
    END IF;

    -- Resolve confirmed move state ID (accept both confirmed and posted)
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;

    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    -- 1. Calculate overall counts & totals for filtered entries
    SELECT
        COUNT(aml.id),
        COALESCE(SUM(aml.debit), 0.00),
        COALESCE(SUM(aml.credit), 0.00)
    INTO v_total_records, v_total_debit, v_total_credit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_tax t ON t.id = aml.tax_line_id
    LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
    LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
    LEFT JOIN account_account acc ON acc.id = aml.account_id
    WHERE (v_industry_id IS NULL OR m.industry_id = v_industry_id)
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND aml.line_type = 'tax'
      AND m.name NOT LIKE 'TAX/%'
      AND m.name NOT LIKE 'TAX/CLOSING/%'
      AND m.name NOT LIKE 'TAX-PAY/%'
      AND m.name NOT LIKE 'TAX-REFUND/%'
      AND COALESCE(m.ref, '') NOT IN ('Tax Authority Refund', 'Tax Closing Entry', 'Tax Authority Payment')
      AND (
          ((m.name LIKE 'TAX-ADJ/%' OR m.ref LIKE 'Tax%Adjustment') AND LOWER(TRIM(COALESCE(adj_rt.code, ''))) = COALESCE(v_report_type_code, 'vat'))
          OR (m.name NOT LIKE 'TAX-ADJ/%' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill') AND COALESCE(t.is_vat, FALSE) = v_is_vat)
      )
      AND (
          CASE
              WHEN v_status = 'pending' THEN
                  COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                  AND (v_to_date IS NULL OR m.move_date <= v_to_date)
              WHEN v_status = 'filed' THEN
                  (
                      CASE
                          WHEN v_statement_id IS NOT NULL THEN
                              COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                          ELSE
                              COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NOT NULL
                              AND (v_from_date IS NULL OR m.move_date >= v_from_date)
                              AND (v_to_date IS NULL OR m.move_date <= v_to_date)
                      END
                  )
              ELSE -- 'all'
                  (
                      (COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL AND (v_to_date IS NULL OR m.move_date <= v_to_date))
                      OR
                      (
                          CASE
                              WHEN v_statement_id IS NOT NULL THEN
                                  COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                              ELSE
                                  COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NOT NULL
                                  AND (v_from_date IS NULL OR m.move_date >= v_from_date)
                                  AND (v_to_date IS NULL OR m.move_date <= v_to_date)
                          END
                      )
                  )
          END
      )
      AND (
          v_search_word = ''
          OR m.name ILIKE '%' || v_search_word || '%'
          OR COALESCE(m.ref, '') ILIKE '%' || v_search_word || '%'
          OR COALESCE(acc.name, '') ILIKE '%' || v_search_word || '%'
          OR COALESCE(acc.code, '') ILIKE '%' || v_search_word || '%'
      );

    v_net_balance := v_total_credit - v_total_debit;

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
    ELSE
        v_total_pages := 1;
    END IF;

    -- 2. Fetch paginated ledger rows with account details & references (without customer/vendor)
    SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
    INTO v_records
    FROM (
        SELECT
            aml.id,
            m.id AS move_id,
            COALESCE(aml.tax_statement_id, m.tax_statement_id) AS statement_id,
            ts.name AS statement_name,
            COALESCE(NULLIF(TRIM(m.ref), ''), m.name) AS reference,
            m.name AS reference_name,
            CASE
                WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN 'sale'
                WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN 'purchase'
                WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN 'adjustment'
                WHEN (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund') THEN 'refund'
                ELSE LOWER(TRIM(amt.name))
            END AS reference_type,
            m.move_date AS date,
            aml.account_id,
            acc.code AS account_code,
            acc.name AS account_name,
            aml.tax_line_id AS tax_id,
            t.name AS tax_name,
            t.percentage AS tax_percentage,
            COALESCE(aml.price_subtotal, 0.00) AS base_amount,
            COALESCE(aml.debit, 0.00) AS debit,
            COALESCE(aml.credit, 0.00) AS credit,
            (CASE WHEN LOWER(TRIM(COALESCE(tsm.code, ''))) IN ('submitted', 'paid') THEN TRUE ELSE FALSE END) AS is_statement_locked,
            COALESCE(NULLIF(TRIM(m.narration), ''), NULLIF(TRIM(aml.name), ''), m.ref) AS remarks
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
        LEFT JOIN account_account acc ON acc.id = aml.account_id
        LEFT JOIN tax_statement ts ON ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN tax_statement_state_master tsm ON tsm.id = ts.state_id
        WHERE (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND aml.line_type = 'tax'
          AND m.name NOT LIKE 'TAX/%'
          AND m.name NOT LIKE 'TAX/CLOSING/%'
          AND m.name NOT LIKE 'TAX-PAY/%'
          AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
          AND (
              ((m.name LIKE 'TAX-ADJ/%' OR m.ref LIKE 'Tax%Adjustment') AND LOWER(TRIM(COALESCE(adj_rt.code, ''))) = COALESCE(v_report_type_code, 'vat'))
              OR (m.name NOT LIKE 'TAX-ADJ/%' AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill') AND COALESCE(t.is_vat, FALSE) = v_is_vat)
          )
          AND (
              CASE
                  WHEN v_status = 'pending' THEN
                      COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                      AND (v_to_date IS NULL OR m.move_date <= v_to_date)
                  WHEN v_status = 'filed' THEN
                      (
                          CASE
                              WHEN v_statement_id IS NOT NULL THEN
                                  COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                              ELSE
                                  COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NOT NULL
                                  AND (v_from_date IS NULL OR m.move_date >= v_from_date)
                                  AND (v_to_date IS NULL OR m.move_date <= v_to_date)
                          END
                      )
                  ELSE -- 'all'
                      (
                          (COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL AND (v_to_date IS NULL OR m.move_date <= v_to_date))
                          OR
                          (
                              CASE
                                  WHEN v_statement_id IS NOT NULL THEN
                                      COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                                  ELSE
                                      COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NOT NULL
                                      AND (v_from_date IS NULL OR m.move_date >= v_from_date)
                                      AND (v_to_date IS NULL OR m.move_date <= v_to_date)
                              END
                          )
                      )
              END
          )
          AND (
              v_search_word = ''
              OR m.name ILIKE '%' || v_search_word || '%'
              OR COALESCE(m.ref, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(acc.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(acc.code, '') ILIKE '%' || v_search_word || '%'
          )
        ORDER BY m.move_date DESC, aml.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) row_data;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'filter_status', v_status,
        'report_type', v_report_type_code,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page', v_page,
        'page_size', v_limit,
        'total_debit', v_total_debit,
        'total_credit', v_total_credit,
        'net_balance', v_net_balance,
        'data', v_records
    );
END;
$BODY$;




-- ====================================================================
-- 13. Get Report Summary Procedure (Unified VAT & GST, Multi-station)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_report_summary;
CREATE OR REPLACE PROCEDURE public.get_report_summary(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', 'vat')));
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_industry_ids INT[];
    v_is_vat BOOLEAN := TRUE;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];

    v_period_type VARCHAR := 'monthly';
    v_deadline_days INT := 20;
    v_tax_start_date DATE := NULL;
    v_last_to_date DATE := NULL;
    v_deadline_date DATE := NULL;
    v_days_diff INT := NULL;
    v_deadline_message TEXT := '';
    v_message_color VARCHAR := 'orange';

    v_statement_id INT := (local_result->>'statement_id')::INT;
    v_statement_name VARCHAR := NULL;
    v_state_code VARCHAR := NULL;

    v_sales_taxable NUMERIC(14, 2) := 0.00;
    v_purchase_taxable NUMERIC(14, 2) := 0.00;
    v_sales_vat NUMERIC(14, 2) := 0.00;
    v_purchase_vat NUMERIC(14, 2) := 0.00;
    v_adj_credit NUMERIC(14, 2) := 0.00;
    v_adj_debit NUMERIC(14, 2) := 0.00;
    v_total_refund_amount NUMERIC(14, 2) := 0.00;
    v_net_vat NUMERIC(14, 2) := 0.00;
    v_prev_tax_credit NUMERIC(14, 2) := 0.00;
    v_tax_credit NUMERIC(14, 2) := 0.00;
    v_net_payable_vat NUMERIC(14, 2) := 0.00;
    v_fuel_summary JSONB := '[]'::jsonb;
BEGIN
    -- 1. Resolve Report Type ('vat' vs 'gst')
    IF v_report_type_str = 'gst' THEN
        v_is_vat := FALSE;
    ELSE
        v_is_vat := TRUE;
        v_report_type_str := 'vat';
    END IF;

    IF v_report_type_id IS NULL THEN
        SELECT id INTO v_report_type_id FROM tax_report_type WHERE LOWER(TRIM(code)) = v_report_type_str LIMIT 1;
    END IF;

    -- 2. Resolve Multi-station IDs (Array from payload, or all accessible stations for user)
    IF jsonb_typeof(local_result->'industry_ids') = 'array' AND jsonb_array_length(local_result->'industry_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_industry_ids FROM jsonb_array_elements_text(local_result->'industry_ids') x;
    ELSIF v_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(fs_id) INTO v_industry_ids
        FROM (
            SELECT DISTINCT fs_id FROM (
                SELECT rel.industry_id AS fs_id FROM mobile_users_industry_rel rel WHERE rel.mobile_user_id = v_user_id AND rel.industry_id IS NOT NULL
                UNION
                SELECT mu.industry_id AS fs_id FROM mobile_users mu WHERE mu.id = v_user_id AND mu.industry_id IS NOT NULL
            ) u
        ) t;
    ELSIF (local_result->>'industry_id') IS NOT NULL AND (local_result->>'industry_id')::INT > 0 THEN
        v_industry_ids := ARRAY[(local_result->>'industry_id')::INT];
    END IF;

    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_industry_ids FROM industry;
    END IF;

    -- 3. Resolve Period Configuration (Start date, period type, deadline days)
    IF v_is_vat THEN
        SELECT
            COALESCE(mu.vat_period_type, fs.vat_period_type, 'monthly'),
            COALESCE(mu.vat_filing_deadline_days, fs.vat_filing_deadline_days, 20),
            COALESCE(mu.vat_start_date, fs.vat_start_date)
        INTO v_period_type, v_deadline_days, v_tax_start_date
        FROM mobile_users mu
        LEFT JOIN industry fs ON fs.id = v_industry_ids[1]
        WHERE mu.id = v_user_id;
    ELSE
        SELECT
            COALESCE(mu.gst_period_type, 'monthly'),
            COALESCE(mu.gst_filing_deadline_days, 20),
            mu.gst_start_date
        INTO v_period_type, v_deadline_days, v_tax_start_date
        FROM mobile_users mu
        WHERE mu.id = v_user_id;
    END IF;

    v_period_type := COALESCE(v_period_type, 'monthly');
    v_deadline_days := COALESCE(v_deadline_days, 20);

    -- 4. Automatically determine active filing period if from_date or to_date are omitted
    IF v_statement_id IS NULL AND (v_from_date IS NULL OR v_to_date IS NULL) THEN
        -- First priority (when no dates provided): latest open / unsubmitted statement (draft, in_review, reviewed)
        IF v_from_date IS NULL AND v_to_date IS NULL THEN
            SELECT ts.id, ts.name, sm.code, ts.from_date, ts.to_date
            INTO v_statement_id, v_statement_name, v_state_code, v_from_date, v_to_date
            FROM tax_statement ts
            JOIN tax_statement_state_master sm ON sm.id = ts.state_id
            LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
            WHERE (
                ts.industry_id = ANY(v_industry_ids)
                OR (
                    to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM public.tax_statement_industry_rel rel
                        WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
                    )
                )
            )
              AND LOWER(TRIM(COALESCE(rt.code, 'vat'))) = v_report_type_str
              AND LOWER(TRIM(COALESCE(sm.code, 'draft'))) NOT IN ('submitted', 'paid', 'cancelled')
            ORDER BY ts.to_date DESC, ts.id DESC
            LIMIT 1;
        END IF;

        -- Second priority: no unsubmitted statement exists -> next period after last submitted/paid statement, or system start date
        IF v_statement_id IS NULL THEN
            IF v_from_date IS NULL THEN
                SELECT MAX(ts.to_date) INTO v_last_to_date
                FROM tax_statement ts
                JOIN tax_statement_state_master sm ON sm.id = ts.state_id
                LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
                WHERE (
                    ts.industry_id = ANY(v_industry_ids)
                    OR (
                        to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                        AND EXISTS (
                            SELECT 1 FROM public.tax_statement_industry_rel rel
                            WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
                        )
                    )
                )
                  AND LOWER(TRIM(COALESCE(rt.code, 'vat'))) = v_report_type_str
                  AND LOWER(TRIM(sm.code)) IN ('submitted', 'paid');

                IF v_last_to_date IS NOT NULL THEN
                    v_from_date := v_last_to_date + INTERVAL '1 day';
                ELSE
                    v_from_date := COALESCE(v_tax_start_date, date_trunc('month', CURRENT_DATE)::DATE);
                END IF;
            END IF;

            IF v_to_date IS NULL THEN
                IF v_period_type = 'quarterly' THEN
                    v_to_date := (date_trunc('quarter', v_from_date) + INTERVAL '3 months - 1 day')::DATE;
                ELSE
                    v_to_date := (date_trunc('month', v_from_date) + INTERVAL '1 month - 1 day')::DATE;
                END IF;
            END IF;
        END IF;
    END IF;

    -- 5. Check if a statement already covers this period
    IF v_statement_id IS NOT NULL THEN
        SELECT ts.name, sm.code, ts.from_date, ts.to_date
        INTO v_statement_name, v_state_code, v_from_date, v_to_date
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE ts.id = v_statement_id;
    ELSE
        SELECT ts.id, ts.name, sm.code INTO v_statement_id, v_statement_name, v_state_code
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
        WHERE (
            ts.industry_id = ANY(v_industry_ids)
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
                )
            )
        )
          AND LOWER(TRIM(COALESCE(rt.code, 'vat'))) = v_report_type_str
          AND ts.from_date <= v_to_date AND ts.to_date >= v_from_date
          AND LOWER(TRIM(sm.code)) != 'cancelled'
        ORDER BY ts.id DESC LIMIT 1;
    END IF;

    -- 6. Calculate deadline message & message color
    v_deadline_date := v_to_date + v_deadline_days;
    v_days_diff := v_deadline_date - CURRENT_DATE;

    IF LOWER(TRIM(COALESCE(v_state_code, ''))) IN ('submitted', 'paid') THEN
        v_deadline_message := 'Statement was successfully submitted.';
        v_message_color := 'green';
    ELSIF v_days_diff < 0 THEN
        v_deadline_message := 'Overdue by ' || ABS(v_days_diff)::TEXT || ' days. Please submit your statement immediately.';
        v_message_color := 'red';
    ELSIF v_days_diff = 0 THEN
        v_deadline_message := 'Today is the filing deadline! Please submit your statement today.';
        v_message_color := 'orange';
    ELSE
        v_deadline_message := 'Filing deadline is ' || TO_CHAR(v_deadline_date, 'DD Mon, YYYY') || ' (' || v_days_diff::TEXT || ' days remaining).';
        v_message_color := 'orange';
    END IF;

    -- 7. Confirmed move state (accept both confirmed and posted)
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;
    IF v_confirmed_state_ids IS NOT NULL AND array_length(v_confirmed_state_ids, 1) > 0 THEN
        v_confirmed_state_id := v_confirmed_state_ids[1];
    END IF;

    -- 8. Compute Sales Tax, Purchase Tax & Taxable Turnover
    IF v_statement_id IS NOT NULL AND LOWER(TRIM(COALESCE(v_state_code, ''))) IN ('submitted', 'paid') THEN
        -- FROZEN HISTORICAL SNAPSHOT: When reviewing a filed or paid statement, query strictly the moves locked to that statement,
        -- still scoped to the stations selected in the report filter (a combined statement may cover several stations).
        SELECT
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00)
        INTO v_sales_vat, v_purchase_vat, v_adj_credit, v_adj_debit
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND m.industry_id = ANY(v_industry_ids)
          AND aml.line_type = 'tax'
          AND (
              ((m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') AND LOWER(TRIM(COALESCE(adj_rt.code, ''))) = v_report_type_str)
              OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
          );

        -- Taxable Turnover from product lines of matching moves (counted once per product line)
        SELECT
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00)
        INTO v_sales_taxable, v_purchase_taxable
        FROM account_move_line prod
        JOIN account_move m ON m.id = prod.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND m.industry_id = ANY(v_industry_ids)
          AND prod.line_type = 'product'
          AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
          AND EXISTS (
              SELECT 1
              FROM account_move_line tax_aml
              LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id
              WHERE tax_aml.move_id = m.id
                AND tax_aml.line_type = 'tax'
                AND COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                AND COALESCE(pt.is_vat, FALSE) = v_is_vat
                AND (
                    NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id)
                    OR EXISTS (
                        SELECT 1 FROM account_tax_rel atr
                        WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id
                    )
                )
          );
    ELSE
        -- LIVE OPEN PERIOD: Include unfiled tax lines up to period end plus any tax lines already linked to this open statement
        SELECT
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00)
        INTO v_sales_vat, v_purchase_vat, v_adj_credit, v_adj_debit
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
        WHERE (
            (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
            OR (
                m.industry_id = ANY(v_industry_ids)
                AND m.move_date <= v_to_date
                AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                AND (
                    m.move_date >= v_from_date
                    OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_report_type_id, v_statement_id)
                )
                AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
            )
        )
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND m.industry_id = ANY(v_industry_ids)
          AND aml.line_type = 'tax'
          AND m.name NOT LIKE 'TAX/%'
          AND m.name NOT LIKE 'TAX/CLOSING/%'
          AND m.name NOT LIKE 'TAX-PAY/%'
          AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
          AND (
              (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
              OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
          );

        -- Taxable Turnover from product lines of matching moves (counted once per product line)
        SELECT
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00)
        INTO v_sales_taxable, v_purchase_taxable
        FROM account_move_line prod
        JOIN account_move m ON m.id = prod.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.industry_id = ANY(v_industry_ids)
          AND m.move_date <= v_to_date
          AND (
              m.move_date >= v_from_date
              OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_report_type_id, v_statement_id)
          )
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND prod.line_type = 'product'
          AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
          AND EXISTS (
              SELECT 1
              FROM account_move_line tax_aml
              LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id
              WHERE tax_aml.move_id = m.id
                AND tax_aml.line_type = 'tax'
                AND (
                    COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) IS NULL
                    OR (v_statement_id IS NOT NULL AND COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                )
                AND COALESCE(pt.is_vat, FALSE) = v_is_vat
                AND (
                    NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id)
                    OR EXISTS (
                        SELECT 1 FROM account_tax_rel atr
                        WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id
                    )
                )
          );
    END IF;

    v_net_vat := (v_sales_vat - v_purchase_vat);

    -- 9. Rolling unutilized previous tax credit (opening credit for this period).
    -- The shared helper rebuilds it month by month from documents, manual adjustments,
    -- TAX-REFUND moves and the statement closing/settlement entry, so a filed period's
    -- cash/payable settlement is not left out of the carry-forward.
    v_prev_tax_credit := public.get_tax_prior_credit(
        v_industry_ids,
        v_report_type_id,
        v_is_vat,
        v_from_date,
        v_confirmed_state_ids
    );

    v_total_refund_amount := 0.00;
    IF v_statement_id IS NOT NULL THEN
        SELECT COALESCE(SUM(
            CASE
                WHEN (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
                 AND (
                     p.id IS NULL
                     OR (
                         LOWER(TRIM(COALESCE(NULLIF(aps.code, ''), NULLIF(aps.name, ''), p.state, ''))) IN ('posted', 'confirmed')
                         AND LOWER(TRIM(COALESCE(p.state, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                     )
                 )
                THEN COALESCE(p.amount, aml_bank.bank_debit, 0.00)
                ELSE 0.00
            END
        ), 0.00)
        INTO v_total_refund_amount
        FROM account_move m
        LEFT JOIN account_payment p ON p.move_id = m.id AND COALESCE(p.is_out, FALSE) = FALSE
        LEFT JOIN account_payment_state_master aps ON aps.id = p.state_id
        LEFT JOIN LATERAL (
            SELECT COALESCE(SUM(aml.debit), 0.00) AS bank_debit
            FROM account_move_line aml
            WHERE aml.move_id = m.id AND aml.line_type = 'liquidity'
        ) aml_bank ON TRUE
        WHERE m.tax_statement_id = v_statement_id
          AND m.industry_id = ANY(v_industry_ids)
          AND (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund');
    END IF;

    -- Total Tax Credit = Carried Forward Credit - (Operational Net VAT + Pure Manual Adjustments) - Refunded, floored at 0
    v_tax_credit := GREATEST(
        v_prev_tax_credit - (
            v_net_vat + (
                GREATEST(
                    v_adj_credit - COALESCE((
                        SELECT SUM(aml.credit)
                        FROM account_move_line aml
                        JOIN account_move m ON m.id = aml.move_id
                        WHERE v_statement_id IS NOT NULL
                          AND m.tax_statement_id = v_statement_id
                          AND m.industry_id = ANY(v_industry_ids)
                          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
                          AND (m.name LIKE 'TAX-ADJ/%' OR m.ref LIKE 'Tax%Adjustment')
                          AND (m.ref = 'Tax Refund Adjustment' OR m.narration LIKE '%Refund%' OR aml.name LIKE '%Refund%')
                          AND aml.line_type = 'tax'
                    ), 0.00),
                    0.00
                ) - v_adj_debit
            )
        ) - v_total_refund_amount,
        0.00
    );

    -- Net Payable VAT = Net VAT + Adjustments - Prior Credit + Refunds already paid.
    -- The refund term must be added back (not floored against prior credit only), otherwise
    -- an over-refund created after later sales is silently lost and payable shows 0.
    v_net_payable_vat := GREATEST(v_net_vat + (v_adj_credit - v_adj_debit) - v_prev_tax_credit + v_total_refund_amount, 0.00);

    -- 10. Compute Commodity / Fuel Breakdown
    IF v_statement_id IS NOT NULL AND LOWER(TRIM(COALESCE(v_state_code, ''))) IN ('submitted', 'paid') THEN
        SELECT COALESCE(jsonb_agg(item_row), '[]'::jsonb) INTO v_fuel_summary
        FROM (
            SELECT
                p.id AS product_id,
                p.name AS product_name,
                COALESCE(p.is_fuel, FALSE) AS is_fuel,
                COALESCE(u.name, 'Litres') AS unit_name,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN prod.quantity ELSE 0 END), 0.00) AS sales_qty,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0 END), 0.00) AS sales_taxable,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.credit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS sales_tax,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN prod.quantity ELSE 0 END), 0.00) AS purchase_qty,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0 END), 0.00) AS purchase_taxable,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.debit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS purchase_tax,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.credit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00)
                - COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.debit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS net_tax
            FROM account_move_line prod
            JOIN account_move m ON m.id = prod.move_id
            JOIN account_move_type amt ON amt.id = m.type_id
            JOIN product_product p ON p.id = prod.product_id
            LEFT JOIN fuel_units u ON u.id = p.unit_id
            WHERE (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
              AND m.industry_id = ANY(v_industry_ids)
              AND prod.line_type = 'product'
              AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
              AND EXISTS (
                  SELECT 1
                  FROM account_move_line tax_aml
                  LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id
                  WHERE tax_aml.move_id = m.id
                    AND tax_aml.line_type = 'tax'
                    AND COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                    AND COALESCE(pt.is_vat, FALSE) = v_is_vat
                    AND (
                        NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id)
                        OR EXISTS (
                            SELECT 1 FROM account_tax_rel atr
                            WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id
                        )
                    )
              )
            GROUP BY p.id, p.name, p.is_fuel, u.name
            ORDER BY COALESCE(p.is_fuel, FALSE) DESC, p.name ASC
        ) item_row;
    ELSE
        SELECT COALESCE(jsonb_agg(item_row), '[]'::jsonb) INTO v_fuel_summary
        FROM (
            SELECT
                p.id AS product_id,
                p.name AS product_name,
                COALESCE(p.is_fuel, FALSE) AS is_fuel,
                COALESCE(u.name, 'Litres') AS unit_name,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN prod.quantity ELSE 0 END), 0.00) AS sales_qty,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0 END), 0.00) AS sales_taxable,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.credit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS sales_tax,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN prod.quantity ELSE 0 END), 0.00) AS purchase_qty,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00) AS purchase_taxable,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.debit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS purchase_tax,
                COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.credit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00)
                - COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.debit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS net_tax
            FROM account_move_line prod
            JOIN account_move m ON m.id = prod.move_id
            JOIN account_move_type amt ON amt.id = m.type_id
            JOIN product_product p ON p.id = prod.product_id
            LEFT JOIN fuel_units u ON u.id = p.unit_id
            WHERE (
                (v_statement_id IS NOT NULL AND COALESCE(prod.tax_statement_id, m.tax_statement_id) = v_statement_id)
                OR (
                    m.industry_id = ANY(v_industry_ids)
                    AND m.move_date <= v_to_date
                    AND COALESCE(prod.tax_statement_id, m.tax_statement_id) IS NULL
                    AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
                )
            )
              AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
              AND m.industry_id = ANY(v_industry_ids)
              AND prod.line_type = 'product'
              AND EXISTS (
                  SELECT 1
                  FROM account_move_line tax_aml
                  LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id
                  WHERE tax_aml.move_id = m.id
                    AND tax_aml.line_type = 'tax'
                    AND (
                        COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) IS NULL
                        OR (v_statement_id IS NOT NULL AND COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                    )
                    AND COALESCE(pt.is_vat, FALSE) = v_is_vat
                    AND (
                        NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id)
                        OR EXISTS (
                            SELECT 1 FROM account_tax_rel atr
                            WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id
                        )
                    )
              )
            GROUP BY p.id, p.name, p.is_fuel, u.name
            ORDER BY COALESCE(p.is_fuel, FALSE) DESC, p.name ASC
        ) item_row;
    END IF;

    -- 11. Construct Final Clean Response
    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Report summary retrieved successfully.',
        'data', jsonb_build_object(
            'report_type', v_report_type_str,
            'period_type', v_period_type,
            'from_date', v_from_date,
            'to_date', v_to_date,
            'statement_id', v_statement_id,
            'statement_name', v_statement_name,
            'status', COALESCE(v_state_code, 'unfiled'),
            'sales_taxable_amount', v_sales_taxable,
            'purchase_taxable_amount', v_purchase_taxable,
            'sales_vat', v_sales_vat,
            'purchase_vat', v_purchase_vat,
            'net_adjustment', (v_adj_credit - v_adj_debit),
            'net_vat', v_net_vat,
            'total_tax_credit', v_tax_credit,
            'carried_forward_tax_credit', v_prev_tax_credit,
            'current_tax_credit', GREATEST(-v_net_vat, 0.00),
            'previous_tax_credit', v_prev_tax_credit,
            'available_refund_credit', v_tax_credit,
            'net_payable_vat', v_net_payable_vat,
            'deadline_message', v_deadline_message,
            'message_color', v_message_color,
            'fuel_summary', COALESCE(v_fuel_summary, '[]'::jsonb)
        )
    );
END;
$BODY$;


-- ====================================================================
-- 14. Get Report Entries Procedure (Unified VAT & GST, Direct account_move_line)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_report_entries;
CREATE OR REPLACE PROCEDURE public.get_report_entries(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', 'vat')));
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_statement_id INT := (local_result->>'statement_id')::INT;
    v_state_code VARCHAR := NULL;
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_offset INT;

    v_industry_ids INT[];
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_is_vat BOOLEAN := TRUE;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];

    v_total_records INT := 0;
    v_total_pages INT := 1;
    v_total_sales_tax NUMERIC(14, 2) := 0.00;
    v_total_purchase_tax NUMERIC(14, 2) := 0.00;
    v_adj_credit NUMERIC(14, 2) := 0.00;
    v_adj_debit NUMERIC(14, 2) := 0.00;
    v_total_refund_amount NUMERIC(14, 2) := 0.00;
    v_net_tax NUMERIC(14, 2) := 0.00;
    v_records JSONB := '[]'::jsonb;
    v_is_frozen BOOLEAN := FALSE;
BEGIN
    -- 1. Resolve Report Type ('vat' vs 'gst')
    IF v_report_type_str = 'gst' THEN
        v_is_vat := FALSE;
    ELSE
        v_is_vat := TRUE;
        v_report_type_str := 'vat';
    END IF;

    IF v_report_type_id IS NULL THEN
        SELECT id INTO v_report_type_id FROM tax_report_type WHERE LOWER(TRIM(code)) = v_report_type_str LIMIT 1;
    END IF;

    -- 2. Resolve Multi-station IDs (Array from payload, or all accessible stations for user)
    IF jsonb_typeof(local_result->'industry_ids') = 'array' AND jsonb_array_length(local_result->'industry_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_industry_ids FROM jsonb_array_elements_text(local_result->'industry_ids') x;
    ELSIF v_user_id IS NOT NULL THEN
        SELECT ARRAY_AGG(fs_id) INTO v_industry_ids
        FROM (
            SELECT DISTINCT fs_id FROM (
                SELECT rel.industry_id AS fs_id FROM mobile_users_industry_rel rel WHERE rel.mobile_user_id = v_user_id AND rel.industry_id IS NOT NULL
                UNION
                SELECT mu.industry_id AS fs_id FROM mobile_users mu WHERE mu.id = v_user_id AND mu.industry_id IS NOT NULL
            ) u
        ) t;
    ELSIF (local_result->>'industry_id') IS NOT NULL AND (local_result->>'industry_id')::INT > 0 THEN
        v_industry_ids := ARRAY[(local_result->>'industry_id')::INT];
    END IF;

    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_industry_ids FROM industry;
    END IF;

    -- 3. Dates validation / fallback (if not provided, default to current month)
    IF v_from_date IS NULL THEN
        v_from_date := date_trunc('month', CURRENT_DATE)::DATE;
    END IF;
    IF v_to_date IS NULL THEN
        v_to_date := (date_trunc('month', v_from_date) + INTERVAL '1 month - 1 day')::DATE;
    END IF;

    -- 4. Check if a statement covers this period or statement_id passed
    IF v_statement_id IS NOT NULL THEN
        SELECT sm.code, ts.from_date, ts.to_date
        INTO v_state_code, v_from_date, v_to_date
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        WHERE ts.id = v_statement_id;
    ELSE
        SELECT ts.id, sm.code INTO v_statement_id, v_state_code
        FROM tax_statement ts
        JOIN tax_statement_state_master sm ON sm.id = ts.state_id
        LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
        WHERE (
            ts.industry_id = ANY(v_industry_ids)
            OR (
                to_regclass('public.tax_statement_industry_rel') IS NOT NULL
                AND EXISTS (
                    SELECT 1 FROM public.tax_statement_industry_rel rel
                    WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
                )
            )
        )
          AND LOWER(TRIM(COALESCE(rt.code, 'vat'))) = v_report_type_str
          AND ts.from_date <= v_to_date AND ts.to_date >= v_from_date
          AND LOWER(TRIM(sm.code)) != 'cancelled'
        ORDER BY ts.id DESC LIMIT 1;
    END IF;

    IF v_statement_id IS NOT NULL AND LOWER(TRIM(COALESCE(v_state_code, ''))) IN ('submitted', 'paid') THEN
        v_is_frozen := TRUE;
    END IF;

    -- Confirmed move state (accept both confirmed and posted)
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;

    -- 5. Calculate Aggregate Totals for the matching entries (matching summary exactly)
    IF v_is_frozen THEN
        SELECT
            COUNT(aml.id),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00)
        INTO v_total_records, v_total_sales_tax, v_total_purchase_tax, v_adj_credit, v_adj_debit
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
        LEFT JOIN account_account acc ON acc.id = aml.account_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN industry fs ON fs.id = m.industry_id
        WHERE COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND m.industry_id = ANY(v_industry_ids)
          AND (
              (
                  -- Regular tax lines of the documents that make up the statement / open period
                  aml.line_type = 'tax'
                  AND m.name NOT LIKE 'TAX/%'
                  AND m.name NOT LIKE 'TAX/CLOSING/%'
                  AND m.name NOT LIKE 'TAX-PAY/%'
                  AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
                  AND (
                      (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                      OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
                  )
              )
              OR (
                  -- Closing / payment / refund Cash-Bank and netting lines of this statement
                  v_statement_id IS NOT NULL
                  AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                  AND (
                      aml.line_type IN ('liquidity', 'tax_closing', 'payable')
                      OR LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment', 'tax authority refund')
                  )
              )
          )
          AND (
              v_search_word = ''
              OR m.name ILIKE '%' || v_search_word || '%'
              OR COALESCE(mu.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(aml.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(acc.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
          );
    ELSE
        SELECT
            COUNT(aml.id),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00),
            COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00)
        INTO v_total_records, v_total_sales_tax, v_total_purchase_tax, v_adj_credit, v_adj_debit
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
        LEFT JOIN account_account acc ON acc.id = aml.account_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN industry fs ON fs.id = m.industry_id
        WHERE (
            (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
            OR (
                m.industry_id = ANY(v_industry_ids)
                AND m.move_date <= v_to_date
                AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                AND (
                    m.move_date >= v_from_date
                    OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_report_type_id, v_statement_id)
                )
                AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
            )
        )
          AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND m.industry_id = ANY(v_industry_ids)
          AND (
              (
                  -- Regular tax lines of the documents that make up the statement / open period
                  aml.line_type = 'tax'
                  AND m.name NOT LIKE 'TAX/%'
                  AND m.name NOT LIKE 'TAX/CLOSING/%'
                  AND m.name NOT LIKE 'TAX-PAY/%'
                  AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
                  AND (
                      (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                      OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
                  )
              )
              OR (
                  -- Closing / payment / refund Cash-Bank and netting lines of this statement
                  v_statement_id IS NOT NULL
                  AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                  AND (
                      aml.line_type IN ('liquidity', 'tax_closing', 'payable')
                      OR LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment', 'tax authority refund')
                  )
              )
          )
          AND (
              v_search_word = ''
              OR m.name ILIKE '%' || v_search_word || '%'
              OR COALESCE(mu.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(aml.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(acc.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
          );
    END IF;

    v_net_tax := (v_total_sales_tax - v_total_purchase_tax);

    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_total_pages := 1;
        v_offset := 0;
    END IF;

    -- 6. Fetch paginated entries
    IF v_is_frozen THEN
        SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
        INTO v_records
        FROM (
            SELECT
                aml.id,
                m.id AS move_id,
                m.name AS move_name,
                m.move_date AS date,
                COALESCE(mu.name, '') AS partner_name,
                COALESCE(aml.name, t.name, 'Tax') AS name,
                acc.name AS account_name,
                acc.code AS account_code,
                COALESCE(
                NULLIF(aml.untaxed_amount, 0.00),
                CASE
                    WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment' OR m.name LIKE 'TAX-REFUND/%') THEN 0.00
                    ELSE (
                        SELECT COALESCE(SUM(COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00)), 0.00)
                        FROM account_move_line prod
                        WHERE prod.move_id = m.id
                          AND prod.line_type = 'product'
                          AND (
                              aml.tax_line_id IS NULL
                              OR EXISTS (
                                  SELECT 1 FROM account_tax_rel atr
                                  WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                              )
                              OR NOT EXISTS (
                                  SELECT 1 FROM account_tax_rel atr
                                  JOIN account_move_line p2 ON p2.id = atr.move_line_id
                                  WHERE p2.move_id = m.id
                              )
                          )
                    )
                END,
                0.00
            ) AS untaxed_amount,
                (
                    SELECT COALESCE(SUM(prod.quantity), 0.00)
                    FROM account_move_line prod
                    WHERE prod.move_id = m.id
                      AND prod.line_type = 'product'
                      AND (
                          aml.tax_line_id IS NULL
                          OR EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                          )
                          OR NOT EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              JOIN account_move_line p2 ON p2.id = atr.move_line_id
                              WHERE p2.move_id = m.id
                          )
                      )
                ) AS quantity,
                (
                    SELECT COALESCE(u.name, 'Litres')
                    FROM account_move_line prod
                    JOIN product_product p ON p.id = prod.product_id
                    LEFT JOIN fuel_units u ON u.id = p.unit_id
                    WHERE prod.move_id = m.id
                      AND prod.line_type = 'product'
                      AND (
                          aml.tax_line_id IS NULL
                          OR EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                          )
                          OR NOT EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              JOIN account_move_line p2 ON p2.id = atr.move_line_id
                              WHERE p2.move_id = m.id
                          )
                      )
                    LIMIT 1
                ) AS unit_name,
                (
                    SELECT p.name
                    FROM account_move_line prod
                    JOIN product_product p ON p.id = prod.product_id
                    WHERE prod.move_id = m.id
                      AND prod.line_type = 'product'
                      AND (
                          aml.tax_line_id IS NULL
                          OR EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                          )
                          OR NOT EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              JOIN account_move_line p2 ON p2.id = atr.move_line_id
                              WHERE p2.move_id = m.id
                          )
                      )
                    LIMIT 1
                ) AS product_name,
                COALESCE(aml.debit, 0.00) AS debit,
                COALESCE(aml.credit, 0.00) AS credit,
                COALESCE(fs.name, '') AS station_name,
                -- Record link metadata: lets the UI redirect a ledger row to the
                -- document that produced it (invoice, bill, journal entry, ...).
                LOWER(TRIM(COALESCE(amt.name, ''))) AS move_type,
                COALESCE(aml.tax_statement_id, m.tax_statement_id) AS tax_statement_id,
                (aml.line_type = 'liquidity') AS is_payment,
                (aml.line_type IN ('tax_closing', 'payable')) AS is_closing,
                (LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment')) AS is_entry,
                (LOWER(TRIM(COALESCE(m.ref, ''))) = 'tax authority refund') AS is_refund
            FROM account_move_line aml
            JOIN account_move m ON m.id = aml.move_id
            LEFT JOIN account_move_type amt ON amt.id = m.type_id
            LEFT JOIN account_tax t ON t.id = aml.tax_line_id
            LEFT JOIN tax_statement adj_ts ON adj_ts.id = m.tax_statement_id
            LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
            LEFT JOIN account_account acc ON acc.id = aml.account_id
            LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
            LEFT JOIN industry fs ON fs.id = m.industry_id
            WHERE (
                (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                OR m.tax_statement_id = v_statement_id
            )
              AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
              AND m.industry_id = ANY(v_industry_ids)
              AND (
                  (
                      -- Regular tax lines of the documents that make up the statement / open period
                      aml.line_type = 'tax'
                      AND m.name NOT LIKE 'TAX/%'
                      AND m.name NOT LIKE 'TAX/CLOSING/%'
                      AND m.name NOT LIKE 'TAX-PAY/%'
                      AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
                      AND (
                          (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                          OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
                      )
                  )
                  OR (
                      -- Closing / payment / refund Cash-Bank and netting lines of this statement
                      v_statement_id IS NOT NULL
                      AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                      AND (
                          aml.line_type IN ('liquidity', 'tax_closing', 'payable')
                          OR LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment', 'tax authority refund')
                      )
                  )
              )
              AND (
                  v_search_word = ''
                  OR m.name ILIKE '%' || v_search_word || '%'
                  OR COALESCE(mu.name, '') ILIKE '%' || v_search_word || '%'
                  OR COALESCE(aml.name, '') ILIKE '%' || v_search_word || '%'
                  OR COALESCE(acc.name, '') ILIKE '%' || v_search_word || '%'
                  OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
              )
            ORDER BY m.move_date DESC, aml.id DESC
            LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
            OFFSET v_offset
        ) row_data;
    ELSE
        SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
        INTO v_records
        FROM (
            SELECT
                aml.id,
                m.id AS move_id,
                m.name AS move_name,
                m.move_date AS date,
                COALESCE(mu.name, '') AS partner_name,
                COALESCE(aml.name, t.name, 'Tax') AS name,
                acc.name AS account_name,
                acc.code AS account_code,
                COALESCE(
                NULLIF(aml.untaxed_amount, 0.00),
                CASE
                    WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment' OR m.name LIKE 'TAX-REFUND/%') THEN 0.00
                    ELSE (
                        SELECT COALESCE(SUM(COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00)), 0.00)
                        FROM account_move_line prod
                        WHERE prod.move_id = m.id
                          AND prod.line_type = 'product'
                          AND (
                              aml.tax_line_id IS NULL
                              OR EXISTS (
                                  SELECT 1 FROM account_tax_rel atr
                                  WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                              )
                              OR NOT EXISTS (
                                  SELECT 1 FROM account_tax_rel atr
                                  JOIN account_move_line p2 ON p2.id = atr.move_line_id
                                  WHERE p2.move_id = m.id
                              )
                          )
                    )
                END,
                0.00
            ) AS untaxed_amount,
                (
                    SELECT COALESCE(SUM(prod.quantity), 0.00)
                    FROM account_move_line prod
                    WHERE prod.move_id = m.id
                      AND prod.line_type = 'product'
                      AND (
                          aml.tax_line_id IS NULL
                          OR EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                          )
                          OR NOT EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              JOIN account_move_line p2 ON p2.id = atr.move_line_id
                              WHERE p2.move_id = m.id
                          )
                      )
                ) AS quantity,
                (
                    SELECT COALESCE(u.name, 'Litres')
                    FROM account_move_line prod
                    JOIN product_product p ON p.id = prod.product_id
                    LEFT JOIN fuel_units u ON u.id = p.unit_id
                    WHERE prod.move_id = m.id
                      AND prod.line_type = 'product'
                      AND (
                          aml.tax_line_id IS NULL
                          OR EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                          )
                          OR NOT EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              JOIN account_move_line p2 ON p2.id = atr.move_line_id
                              WHERE p2.move_id = m.id
                          )
                      )
                    LIMIT 1
                ) AS unit_name,
                (
                    SELECT p.name
                    FROM account_move_line prod
                    JOIN product_product p ON p.id = prod.product_id
                    WHERE prod.move_id = m.id
                      AND prod.line_type = 'product'
                      AND (
                          aml.tax_line_id IS NULL
                          OR EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                          )
                          OR NOT EXISTS (
                              SELECT 1 FROM account_tax_rel atr
                              JOIN account_move_line p2 ON p2.id = atr.move_line_id
                              WHERE p2.move_id = m.id
                          )
                      )
                    LIMIT 1
                ) AS product_name,
                COALESCE(aml.debit, 0.00) AS debit,
                COALESCE(aml.credit, 0.00) AS credit,
                COALESCE(fs.name, '') AS station_name,
                -- Record link metadata: lets the UI redirect a ledger row to the
                -- document that produced it (invoice, bill, journal entry, ...).
                LOWER(TRIM(COALESCE(amt.name, ''))) AS move_type,
                COALESCE(aml.tax_statement_id, m.tax_statement_id) AS tax_statement_id,
                (aml.line_type = 'liquidity') AS is_payment,
                (aml.line_type IN ('tax_closing', 'payable')) AS is_closing,
                (LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment')) AS is_entry,
                (LOWER(TRIM(COALESCE(m.ref, ''))) = 'tax authority refund') AS is_refund
            FROM account_move_line aml
            JOIN account_move m ON m.id = aml.move_id
            LEFT JOIN account_move_type amt ON amt.id = m.type_id
            LEFT JOIN account_tax t ON t.id = aml.tax_line_id
            LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
            LEFT JOIN tax_report_type adj_rt ON adj_rt.id = adj_ts.report_type_id
            LEFT JOIN account_account acc ON acc.id = aml.account_id
            LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
            LEFT JOIN industry fs ON fs.id = m.industry_id
            WHERE (
                (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                OR (
                    m.industry_id = ANY(v_industry_ids)
                    AND m.move_date <= v_to_date
                    AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                    AND (
                        m.move_date >= v_from_date
                        OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_report_type_id, v_statement_id)
                    )
                    AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
                )
            )
              AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
              AND m.industry_id = ANY(v_industry_ids)
              AND (
                  (
                      -- Regular tax lines of the documents that make up the statement / open period
                      aml.line_type = 'tax'
                      AND m.name NOT LIKE 'TAX/%'
                      AND m.name NOT LIKE 'TAX/CLOSING/%'
                      AND m.name NOT LIKE 'TAX-PAY/%'
                      AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
                      AND (
                          (v_statement_id IS NOT NULL AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id)
                          OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
                      )
                  )
                  OR (
                      -- Closing / payment / refund Cash-Bank and netting lines of this statement
                      v_statement_id IS NOT NULL
                      AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_statement_id
                      AND (
                          aml.line_type IN ('liquidity', 'tax_closing', 'payable')
                          OR LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment', 'tax authority refund')
                      )
                  )
              )
              AND (
                  v_search_word = ''
                  OR m.name ILIKE '%' || v_search_word || '%'
                  OR COALESCE(mu.name, '') ILIKE '%' || v_search_word || '%'
                  OR COALESCE(aml.name, '') ILIKE '%' || v_search_word || '%'
                  OR COALESCE(acc.name, '') ILIKE '%' || v_search_word || '%'
                  OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
              )
            ORDER BY m.move_date DESC, aml.id DESC
            LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
            OFFSET v_offset
        ) row_data;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page', v_page,
        'page_size', v_limit,
        'total_sales_tax', v_total_sales_tax,
        'total_purchase_tax', v_total_purchase_tax,
        'net_tax', v_net_tax,
        'data', v_records
    );
END;
$BODY$;



-- ====================================================================
-- 15. Create Report Statement Procedure (Unified VAT & GST, Draft State)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.create_report_statement;
CREATE OR REPLACE PROCEDURE public.create_report_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_industry_ids INT[];
    v_primary_station_id INT := (local_result->>'industry_id')::INT;
    v_report_type_id INT := (local_result->>'report_type_id')::INT;
    v_report_type_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'report_type', 'vat')));
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_name VARCHAR := TRIM(COALESCE(local_result->>'name', ''));
    v_reference VARCHAR := TRIM(COALESCE(local_result->>'reference', ''));
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', ''));
    v_draft_state_id INT;
    v_cancelled_state_id INT;
    v_overlap_rec RECORD;
    v_new_id INT;
    v_report_type_code VARCHAR;
    v_prefix VARCHAR;
    v_is_vat BOOLEAN := TRUE;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];
    v_linked_moves_count INT := 0;
BEGIN
    -- 1. Resolve the statement's fuel station: a report statement always belongs to
    --    the user's currently selected (active) fuel station. The report filter may
    --    span multiple stations for display, but it must never widen the statement.
    IF v_primary_station_id IS NULL OR v_primary_station_id <= 0 THEN
        v_primary_station_id := NULL;
    END IF;

    IF v_primary_station_id IS NULL
        AND jsonb_typeof(local_result->'industry_ids') = 'array'
        AND jsonb_array_length(local_result->'industry_ids') > 0 THEN
        SELECT MIN(x::INT) INTO v_primary_station_id
        FROM jsonb_array_elements_text(local_result->'industry_ids') x
        WHERE x ~ '^[0-9]+$';
    END IF;

    IF v_primary_station_id IS NULL AND v_user_id IS NOT NULL THEN
        SELECT mu.industry_id INTO v_primary_station_id
        FROM mobile_users mu
        WHERE mu.id = v_user_id AND mu.industry_id IS NOT NULL;
    END IF;

    IF v_primary_station_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'industry_id is required.');
        RETURN;
    END IF;

    -- Validate access: either the user's active station or an explicitly mapped station.
    IF v_user_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM mobile_users mu
            WHERE mu.id = v_user_id AND mu.industry_id = v_primary_station_id
        ) AND NOT EXISTS (
            SELECT 1 FROM mobile_users_industry_rel rel
            WHERE rel.mobile_user_id = v_user_id AND rel.industry_id = v_primary_station_id
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'You do not have access to the selected fuel station.');
            RETURN;
        END IF;
    END IF;

    v_industry_ids := ARRAY[v_primary_station_id];

    -- 2. Resolve report_type_id from report_type string ('vat' or 'gst')
    IF v_report_type_id IS NULL AND v_report_type_str != '' THEN
        SELECT id INTO v_report_type_id FROM tax_report_type WHERE LOWER(TRIM(code)) = v_report_type_str LIMIT 1;
    END IF;

    IF v_report_type_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'report_type ("vat" or "gst") is required.');
        RETURN;
    END IF;

    IF v_from_date IS NULL OR v_to_date IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date and to_date are required.');
        RETURN;
    END IF;

    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date cannot be greater than to_date.');
        RETURN;
    END IF;

    -- Resolve 'draft' and 'cancelled' state IDs
    SELECT id INTO v_draft_state_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'draft' LIMIT 1;
    SELECT id INTO v_cancelled_state_id FROM tax_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' LIMIT 1;

    -- 3. Overlap Check: Ensure no active (non-cancelled) statement exists covering this period for any participating station
    SELECT ts.id, ts.name, ts.reference, ts.from_date, ts.to_date, sm.name AS state_name
    INTO v_overlap_rec
    FROM tax_statement ts
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    WHERE (
        ts.industry_id = ANY(v_industry_ids)
        OR (
            to_regclass('public.tax_statement_industry_rel') IS NOT NULL
            AND EXISTS (
                SELECT 1 FROM public.tax_statement_industry_rel rel
                WHERE rel.tax_statement_id = ts.id AND rel.industry_id = ANY(v_industry_ids)
            )
        )
    )
      AND ts.report_type_id = v_report_type_id
      AND (v_cancelled_state_id IS NULL OR ts.state_id <> v_cancelled_state_id)
      AND (v_from_date <= ts.to_date AND v_to_date >= ts.from_date)
    ORDER BY ts.id DESC
    LIMIT 1;

    IF v_overlap_rec.id IS NOT NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'A Statement (' || COALESCE(v_overlap_rec.name, 'ID: ' || v_overlap_rec.id::TEXT) ||
                       ') already exists covering this period (' ||
                       v_overlap_rec.from_date::TEXT || ' to ' || v_overlap_rec.to_date::TEXT ||
                       ') in ' || COALESCE(v_overlap_rec.state_name, 'active') || ' state. Overlapping periods are not allowed.'
        );
        RETURN;
    END IF;

    -- Determine report prefix and tax flag
    SELECT UPPER(TRIM(code)) INTO v_report_type_code FROM tax_report_type WHERE id = v_report_type_id;
    v_prefix := COALESCE(v_report_type_code, 'TAX');
    v_is_vat := (COALESCE(v_report_type_code, 'VAT') <> 'GST');
    SELECT id INTO v_confirmed_state_id FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed' LIMIT 1;

    IF v_name = '' THEN
        IF TO_CHAR(v_from_date, 'YYYY') = TO_CHAR(v_to_date, 'YYYY') THEN
            v_name := v_prefix || '/' || TO_CHAR(v_from_date, 'YYYY') || '/' || TO_CHAR(v_from_date, 'MM') || '/' || TO_CHAR(v_to_date, 'MM');
        ELSE
            v_name := v_prefix || '/' || TO_CHAR(v_from_date, 'YYYY/MM') || '-' || TO_CHAR(v_to_date, 'YYYY/MM');
        END IF;
    END IF;

    -- 4. Insert Draft Statement Header
    INSERT INTO tax_statement (
        industry_id,
        user_id,
        report_type_id,
        from_date,
        to_date,
        name,
        reference,
        remarks,
        state_id
    ) VALUES (
        v_primary_station_id,
        v_user_id,
        v_report_type_id,
        v_from_date,
        v_to_date,
        v_name,
        NULLIF(v_reference, ''),
        NULLIF(v_remarks, ''),
        v_draft_state_id
    ) RETURNING id INTO v_new_id;

    -- 5. Stamp multi-station junction table if table exists
    IF to_regclass('public.tax_statement_industry_rel') IS NOT NULL THEN
        EXECUTE 'INSERT INTO public.tax_statement_industry_rel (tax_statement_id, industry_id)
                 SELECT $1, UNNEST($2::INT[])
                 ON CONFLICT DO NOTHING'
        USING v_new_id, v_industry_ids;
    END IF;

    -- 6. Count unfiled confirmed moves matching this report type across all participating stations up to this period end
    -- (Lines are permanently stamped only when the statement is Validated)
    SELECT COUNT(DISTINCT aml.move_id) INTO v_linked_moves_count
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_tax t ON t.id = aml.tax_line_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date <= v_to_date
      AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
      AND (
          m.move_date >= v_from_date
          OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_report_type_id, v_new_id)
      )
      AND (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
      AND aml.line_type = 'tax'
      AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
      AND COALESCE(t.is_vat, FALSE) = v_is_vat;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Report Statement created in Draft state successfully.',
        'data', jsonb_build_object(
            'id', v_new_id,
            'statement_id', v_new_id,
            'name', v_name,
            'report_type', v_report_type_str,
            'from_date', v_from_date,
            'to_date', v_to_date,
            'status', 'draft',
            'industry_ids', v_industry_ids,
            'linked_invoices_count', v_linked_moves_count
        )
    );
END;
$BODY$;



-- ====================================================================
-- 16. Get Report Statement Form Procedure (Summary + Connected Lines)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_report_form;
CREATE OR REPLACE PROCEDURE public.get_report_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'id')::INT, (local_result->>'rec_id')::INT);
    v_user_id INT := (local_result->>'user_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_rec RECORD;
    v_is_vat BOOLEAN := TRUE;
    v_sales_taxable NUMERIC(14, 2) := 0.00;
    v_purchase_taxable NUMERIC(14, 2) := 0.00;
    v_sales_vat NUMERIC(14, 2) := 0.00;
    v_purchase_vat NUMERIC(14, 2) := 0.00;
    v_adj_credit NUMERIC(14, 2) := 0.00;
    v_adj_debit NUMERIC(14, 2) := 0.00;
    v_tot_paid NUMERIC(14, 2) := 0.00;
    v_net_vat NUMERIC(14, 2) := 0.00;
    v_prev_tax_credit NUMERIC(14, 2) := 0.00;
    v_refunded_credit NUMERIC(14, 2) := 0.00;
    v_refund_adj_credit NUMERIC(14, 2) := 0.00;
    v_pure_adj_credit NUMERIC(14, 2) := 0.00;
    v_pure_adj_debit NUMERIC(14, 2) := 0.00;
    v_gross_tax_credit NUMERIC(14, 2) := 0.00;
    v_net_tax_credit NUMERIC(14, 2) := 0.00;
    v_remaining_tax_credit NUMERIC(14, 2) := 0.00;
    v_available_refund_credit NUMERIC(14, 2) := 0.00;
    v_net_payable_vat NUMERIC(14, 2) := 0.00;
    v_remaining_balance NUMERIC(14, 2) := 0.00;
    v_confirmed_state_id INT;
    v_confirmed_state_ids INT[];

    v_period_type VARCHAR := 'monthly';
    v_deadline_days INT := 20;
    v_deadline_date DATE := NULL;
    v_days_diff INT := NULL;
    v_deadline_message TEXT := '';
    v_message_color VARCHAR := 'orange';

    v_lines JSONB := '[]'::jsonb;
    v_total_lines INT := 0;
    v_closing_move_id INT := NULL;
    v_closing_move_name VARCHAR := NULL;
    v_refund_count INT := 0;
    v_total_refund_amount NUMERIC(14, 2) := 0.00;
    v_single_refund_move_id INT := NULL;
    v_single_refund_move_name VARCHAR := NULL;
    v_single_refund_payment_id INT := NULL;
    v_payment_count INT := 0;
    v_payment_move_id INT := NULL;
    v_payment_move_name VARCHAR := NULL;
    v_payment_id INT := NULL;
    v_closing_paid NUMERIC(14, 2) := 0.00;
    v_partner_id INT := NULL;
    v_stmt_station_ids INT[];
    v_stations_json JSONB := '[]'::jsonb;
    v_fuel_summary JSONB := '[]'::jsonb;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'statement_id is required.');
        RETURN;
    END IF;

    -- 1. Fetch Statement Header
    SELECT
        ts.id,
        ts.name,
        ts.reference,
        ts.industry_id,
        ts.user_id,
        fs.name AS station_name,
        ts.report_type_id,
        COALESCE(rt.code, 'vat') AS report_type,
        rt.name AS report_type_name,
        ts.from_date,
        ts.to_date,
        ts.file_date,
        ts.remarks,
        COALESCE(sm.code, 'draft') AS status,
        COALESCE(sm.name, 'Draft') AS status_name
    INTO v_rec
    FROM tax_statement ts
    LEFT JOIN tax_report_type rt ON rt.id = ts.report_type_id
    LEFT JOIN tax_statement_state_master sm ON sm.id = ts.state_id
    LEFT JOIN industry fs ON fs.id = ts.industry_id
    WHERE ts.id = v_id
      AND (
          v_industry_id IS NULL
          OR ts.industry_id = v_industry_id
          OR (
              to_regclass('public.tax_statement_industry_rel') IS NOT NULL
              AND EXISTS (
                  SELECT 1 FROM public.tax_statement_industry_rel rel
                  WHERE rel.tax_statement_id = ts.id AND rel.industry_id = v_industry_id
              )
          )
          OR (v_user_id IS NOT NULL AND ts.user_id = v_user_id)
      );

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Report statement not found.');
        RETURN;
    END IF;

    v_user_id := COALESCE(v_user_id, v_rec.user_id);

    IF v_user_id IS NULL AND v_rec.industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id
        INTO v_user_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_rec.industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        LIMIT 1;

        IF v_user_id IS NULL THEN
            SELECT sub.mobile_user_id
            INTO v_user_id
            FROM subscriptions sub
            WHERE sub.industry_id = v_rec.industry_id
            ORDER BY COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST, sub.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF LOWER(TRIM(v_rec.report_type)) = 'gst' THEN
        v_is_vat := FALSE;
    ELSE
        v_is_vat := TRUE;
    END IF;

    -- Resolve Tax Authority partner based on report type (VAT vs GST)
    IF v_is_vat THEN
        IF v_user_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_user_id;
        END IF;
        IF v_partner_id IS NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM mobile_users WHERE vat_payment_partner_id IS NOT NULL LIMIT 1;
        END IF;
        IF v_partner_id IS NULL AND v_rec.industry_id IS NOT NULL THEN
            SELECT vat_payment_partner_id INTO v_partner_id FROM industry WHERE id = v_rec.industry_id;
        END IF;
    ELSE
        IF v_user_id IS NOT NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE id = v_user_id;
        END IF;
        IF v_partner_id IS NULL THEN
            SELECT gst_payment_partner_id INTO v_partner_id FROM mobile_users WHERE gst_payment_partner_id IS NOT NULL LIMIT 1;
        END IF;
        -- NOTE: GST partner comes from mobile_users (see pay_tax_statement); the old
        -- industry.gst_payment_partner_id fallback column is not part of the model.
    END IF;

    -- Sync any existing moves/payments for this statement that were missing mobile_user_id
    IF v_partner_id IS NOT NULL THEN
        UPDATE account_move SET mobile_user_id = v_partner_id WHERE tax_statement_id = v_id AND mobile_user_id IS NULL;
        UPDATE account_move_line SET mobile_user_id = v_partner_id WHERE move_id IN (SELECT id FROM account_move WHERE tax_statement_id = v_id) AND mobile_user_id IS NULL;
        UPDATE account_payment SET mobile_user_id = v_partner_id WHERE move_id IN (SELECT id FROM account_move WHERE tax_statement_id = v_id) AND mobile_user_id IS NULL;
    END IF;

    -- 2. Resolve Multi-Station IDs participating in this statement
    IF to_regclass('public.tax_statement_industry_rel') IS NOT NULL THEN
        SELECT ARRAY_AGG(rel.industry_id)
        INTO v_stmt_station_ids
        FROM public.tax_statement_industry_rel rel
        WHERE rel.tax_statement_id = v_id;
    END IF;

    IF v_stmt_station_ids IS NULL OR array_length(v_stmt_station_ids, 1) IS NULL THEN
        IF v_rec.industry_id IS NOT NULL THEN
            v_stmt_station_ids := ARRAY[v_rec.industry_id];
        ELSE
            SELECT ARRAY_AGG(id) INTO v_stmt_station_ids FROM industry;
        END IF;
    END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name)), '[]'::jsonb)
    INTO v_stations_json
    FROM industry f
    WHERE f.id = ANY(v_stmt_station_ids);

    -- Confirmed move state (accept both confirmed and posted)
    SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) IN ('confirmed', 'posted');
    IF v_confirmed_state_ids IS NULL OR array_length(v_confirmed_state_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(id) INTO v_confirmed_state_ids FROM account_move_state WHERE LOWER(TRIM(name)) = 'confirmed';
    END IF;

    -- 4. Compute Summary from confirmed lines connected to this statement (or unfiled period moves if Draft/In Review)
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN aml.credit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN aml.debit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.credit ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment') THEN aml.debit ELSE 0.00 END), 0.00)
    INTO v_sales_vat, v_purchase_vat, v_adj_credit, v_adj_debit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN account_tax t ON t.id = aml.tax_line_id
    LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
    WHERE (
        COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
        OR (
            LOWER(TRIM(v_rec.status)) IN ('draft', 'in_review')
            AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
            AND m.industry_id = ANY(v_stmt_station_ids)
            AND m.move_date <= v_rec.to_date
            AND (
                m.move_date >= v_rec.from_date
                OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_rec.report_type_id, v_id)
            )
            AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
        )
    )
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND aml.line_type = 'tax'
      AND (
          COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
          OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
      );

    -- Taxable Turnover from product lines of confirmed moves linked to this statement
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0.00 END), 0.00)
    INTO v_sales_taxable, v_purchase_taxable
    FROM account_move_line prod
    JOIN account_move m ON m.id = prod.move_id
    JOIN account_move_type amt ON amt.id = m.type_id
    WHERE (v_confirmed_state_id IS NULL OR m.state_id = v_confirmed_state_id)
      AND prod.line_type = 'product'
      AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
      AND EXISTS (
          SELECT 1
          FROM account_move_line tax_aml
          LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id
          WHERE tax_aml.move_id = m.id
            AND tax_aml.line_type = 'tax'
            AND (
                COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) = v_id
                OR (
                    LOWER(TRIM(v_rec.status)) IN ('draft', 'in_review')
                    AND COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) IS NULL
                    AND m.industry_id = ANY(v_stmt_station_ids)
                    AND m.move_date <= v_rec.to_date
                    AND (
                        m.move_date >= v_rec.from_date
                        OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_rec.report_type_id, v_id)
                    )
                )
            )
            AND COALESCE(pt.is_vat, FALSE) = v_is_vat
            AND (
                NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id)
                OR EXISTS (
                    SELECT 1 FROM account_tax_rel atr
                    WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id
                )
            )
      );

    v_net_vat := (v_sales_vat - v_purchase_vat);

    -- 5. Rolling unutilized previous tax credit (opening credit for this statement).
    -- The shared helper rebuilds it month by month from documents, manual adjustments,
    -- TAX-REFUND moves and the statement closing/settlement entry, so a filed period's
    -- cash/payable settlement is not left out of the carry-forward.
    v_prev_tax_credit := public.get_tax_prior_credit(
        v_stmt_station_ids,
        v_rec.report_type_id,
        v_is_vat,
        v_rec.from_date,
        v_confirmed_state_ids
    );

    -- 5.1 Fetch confirmed refunds already recorded against this statement (from TAX-REFUND moves and confirmed payments)
    SELECT
        COUNT(DISTINCT m.id),
        COALESCE(SUM(
            CASE
                WHEN (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
                 AND (
                     p.id IS NULL
                     OR (
                         LOWER(TRIM(COALESCE(NULLIF(aps.code, ''), NULLIF(aps.name, ''), p.state, ''))) IN ('posted', 'confirmed')
                         AND LOWER(TRIM(COALESCE(p.state, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                     )
                 )
                THEN COALESCE(p.amount, aml_bank.bank_debit, 0.00)
                ELSE 0.00
            END
        ), 0.00),
        MAX(m.id),
        MAX(m.name)
    INTO
        v_refund_count,
        v_total_refund_amount,
        v_single_refund_move_id,
        v_single_refund_move_name
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_payment p ON p.move_id = m.id AND COALESCE(p.is_out, FALSE) = FALSE
    LEFT JOIN account_payment_state_master aps ON aps.id = p.state_id
    LEFT JOIN LATERAL (
        SELECT COALESCE(SUM(aml.debit), 0.00) AS bank_debit
        FROM account_move_line aml
        WHERE aml.move_id = m.id AND aml.line_type = 'liquidity'
    ) aml_bank ON TRUE
    WHERE m.tax_statement_id = v_id
      AND (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund')
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
      AND (
          p.id IS NULL
          OR (
              LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
              AND LOWER(TRIM(COALESCE(p.state, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
          )
      );

    IF v_refund_count != 1 THEN
        v_single_refund_move_id := NULL;
        v_single_refund_move_name := NULL;
    END IF;

    -- Adjustments specifically linked to confirmed refunds
    SELECT COALESCE(SUM(aml.credit), 0.00) INTO v_refund_adj_credit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    WHERE m.tax_statement_id = v_id
      AND (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
      AND (m.name LIKE 'TAX-ADJ/%' OR m.ref LIKE 'Tax%Adjustment')
      AND (m.ref = 'Tax Refund Adjustment' OR m.narration LIKE '%Refund%' OR aml.name LIKE '%Refund%')
      AND aml.line_type = 'tax';

    -- Total credit reduced by refunds (handles both new 2-move and existing refund moves)
    v_refunded_credit := GREATEST(v_total_refund_amount, v_refund_adj_credit);

    -- Manual adjustments (excluding refund-generated adjustments to avoid double counting)
    v_pure_adj_credit := GREATEST(v_adj_credit - v_refund_adj_credit, 0.00);
    v_pure_adj_debit := v_adj_debit;

    -- 5.2 Calculate Total Tax Credit and available refundable credit
    -- Total Tax Credit = Carried Forward Credit - (Operational Net VAT + Manual Adjustments) - Refunded, floored at 0
    v_gross_tax_credit := GREATEST(v_prev_tax_credit - (v_net_vat + (v_pure_adj_credit - v_pure_adj_debit)) - v_refunded_credit, 0.00);
    v_net_tax_credit := v_gross_tax_credit;
    v_remaining_tax_credit := v_gross_tax_credit;
    v_available_refund_credit := v_gross_tax_credit;

    -- 5.3 Calculate Net Payable VAT (considering remaining credit and manual adjustments).
    -- Refunds are added back; if they exceed the available credit the excess is payable.
    v_net_payable_vat := GREATEST(
        v_net_vat + (v_pure_adj_credit - v_pure_adj_debit) - v_prev_tax_credit + v_refunded_credit,
        0.00
    );

    -- 6. Calculate total_paid, payment_move_id, and remaining_balance
    SELECT
        COUNT(DISTINCT m.id),
        MAX(m.id),
        MAX(m.name),
        COALESCE(SUM(COALESCE(p.amount, aml_pay.pay_debit, 0.00)), 0.00),
        COALESCE(MAX(p.id), (SELECT id FROM account_payment WHERE move_id = MAX(m.id) OR name = MAX(m.name) LIMIT 1))
    INTO
        v_payment_count,
        v_payment_move_id,
        v_payment_move_name,
        v_tot_paid,
        v_payment_id
    FROM account_move m
    LEFT JOIN account_payment p ON (p.move_id = m.id OR p.name = m.name)
    LEFT JOIN LATERAL (
        SELECT COALESCE(SUM(aml.debit), 0.00) AS pay_debit
        FROM account_move_line aml
        WHERE aml.move_id = m.id AND aml.line_type = 'payable'
    ) aml_pay ON TRUE
    WHERE m.tax_statement_id = v_id
      AND (m.name LIKE 'TAX-PAY/%' OR m.ref = 'Tax Authority Payment');

    -- 6.1 Payment recorded at validation time is posted directly on the closing entry:
    -- the closing move credits the selected payment method (Cash/Bank) account with line_type 'liquidity'.
    SELECT COALESCE(SUM(aml.credit), 0.00)
    INTO v_closing_paid
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    WHERE m.tax_statement_id = v_id
      AND (m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/CLOSING/%' OR m.name LIKE 'TAX/%')
      AND aml.line_type = 'liquidity';

    v_tot_paid := v_tot_paid + COALESCE(v_closing_paid, 0.00);

    IF v_payment_count != 1 THEN
        v_payment_move_id := NULL;
        v_payment_move_name := NULL;
        v_payment_id := NULL;
    END IF;

    -- Ensure v_payment_id is populated from account_payment
    IF v_payment_move_id IS NOT NULL AND v_payment_id IS NULL THEN
        SELECT id INTO v_payment_id
        FROM account_payment
        WHERE move_id = v_payment_move_id OR name = v_payment_move_name
        ORDER BY id DESC LIMIT 1;

        IF v_payment_id IS NULL THEN
            INSERT INTO account_payment (
                name,
                payment_date,
                amount,
                payment_account_id,
                payment_type_id,
                industry_id,
                mobile_user_id,
                state,
                state_id,
                move_id,
                is_out
            )
            SELECT
                COALESCE(m.name, 'TAX-PAY/' || TO_CHAR(m.move_date, 'YYYYMMDD') || '/' || v_id::TEXT),
                m.move_date,
                COALESCE(v_tot_paid, 0.00),
                (SELECT aml.account_id FROM account_move_line aml WHERE aml.move_id = m.id AND aml.line_type = 'liquidity' LIMIT 1),
                (SELECT pt.id FROM payment_type pt WHERE LOWER(TRIM(pt.name)) IN ('bank', 'cash') ORDER BY pt.id ASC LIMIT 1),
                m.industry_id,
                v_partner_id,
                'posted',
                (SELECT id FROM account_payment_state_master WHERE LOWER(TRIM(code)) = 'posted' LIMIT 1),
                m.id,
                TRUE
            FROM account_move m
            WHERE m.id = v_payment_move_id
            RETURNING id INTO v_payment_id;
        END IF;
    END IF;

    IF v_tot_paid = 0.00 AND LOWER(TRIM(v_rec.status)) = 'paid' THEN
        v_tot_paid := v_net_payable_vat;
    END IF;

    v_remaining_balance := GREATEST(v_net_payable_vat - v_tot_paid, 0.00);
    v_tot_paid := v_tot_paid + v_pure_adj_debit;

    -- 7. Calculate deadline message & message color from Owner mobile_users (NEVER from industry)
    IF v_is_vat THEN
        IF v_user_id IS NOT NULL THEN
            SELECT
                COALESCE(mu.vat_period_type, 'monthly'),
                COALESCE(mu.vat_filing_deadline_days, 20)
            INTO v_period_type, v_deadline_days
            FROM mobile_users mu
            WHERE mu.id = v_user_id;
        END IF;
    ELSE
        IF v_user_id IS NOT NULL THEN
            SELECT
                COALESCE(mu.gst_period_type, 'monthly'),
                COALESCE(mu.gst_filing_deadline_days, 20)
            INTO v_period_type, v_deadline_days
            FROM mobile_users mu
            WHERE mu.id = v_user_id;
        END IF;
    END IF;

    v_period_type := COALESCE(v_period_type, 'monthly');
    v_deadline_days := COALESCE(v_deadline_days, 20);

    IF v_rec.to_date IS NOT NULL THEN
        v_deadline_date := v_rec.to_date + v_deadline_days;
        v_days_diff := v_deadline_date - CURRENT_DATE;

        IF LOWER(TRIM(v_rec.status)) IN ('submitted', 'paid') THEN
            v_deadline_message := 'Statement was successfully submitted on ' || TO_CHAR(COALESCE(v_rec.file_date, CURRENT_DATE), 'DD Mon, YYYY') || '.';
            v_message_color := 'green';
        ELSIF v_days_diff < 0 THEN
            v_deadline_message := 'Overdue by ' || ABS(v_days_diff)::TEXT || ' days. Statement is in ' || v_rec.status_name || '. Please submit immediately.';
            v_message_color := 'red';
        ELSIF v_days_diff = 0 THEN
            v_deadline_message := 'Today is the filing deadline! Please submit your statement today.';
            v_message_color := 'orange';
        ELSE
            v_deadline_message := 'Filing deadline is ' || TO_CHAR(v_deadline_date, 'DD Mon, YYYY') || ' (' || v_days_diff::TEXT || ' days remaining).';
            v_message_color := 'orange';
        END IF;
    END IF;

    -- 8. Fetch lines connected ONLY to this statement in the same exact format as get-report-entries
    SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb), COUNT(*)
    INTO v_lines, v_total_lines
    FROM (
        SELECT
            aml.id,
            m.id AS move_id,
            m.name AS move_name,
            m.move_date AS date,
            COALESCE(mu.name, '') AS partner_name,
            COALESCE(aml.name, t.name, 'Tax') AS name,
            acc.name AS account_name,
            acc.code AS account_code,
            COALESCE(
                NULLIF(aml.untaxed_amount, 0.00),
                CASE
                    WHEN (m.name LIKE 'TAX-ADJ/%' OR m.ref = 'Tax Adjustment' OR m.name LIKE 'TAX-REFUND/%') THEN 0.00
                    ELSE (
                        SELECT COALESCE(SUM(COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00)), 0.00)
                        FROM account_move_line prod
                        WHERE prod.move_id = m.id
                          AND prod.line_type = 'product'
                          AND (
                              aml.tax_line_id IS NULL
                              OR EXISTS (
                                  SELECT 1 FROM account_tax_rel atr
                                  WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                              )
                              OR NOT EXISTS (
                                  SELECT 1 FROM account_tax_rel atr
                                  JOIN account_move_line p2 ON p2.id = atr.move_line_id
                                  WHERE p2.move_id = m.id
                              )
                          )
                    )
                END,
                0.00
            ) AS untaxed_amount,
            (
                SELECT COALESCE(SUM(prod.quantity), 0.00)
                FROM account_move_line prod
                WHERE prod.move_id = m.id
                  AND prod.line_type = 'product'
                  AND (
                      aml.tax_line_id IS NULL
                      OR EXISTS (
                          SELECT 1 FROM account_tax_rel atr
                          WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                      )
                      OR NOT EXISTS (
                          SELECT 1 FROM account_tax_rel atr
                          JOIN account_move_line p2 ON p2.id = atr.move_line_id
                          WHERE p2.move_id = m.id
                      )
                  )
            ) AS quantity,
            (
                SELECT COALESCE(u.name, 'Litres')
                FROM account_move_line prod
                JOIN product_product p ON p.id = prod.product_id
                LEFT JOIN fuel_units u ON u.id = p.unit_id
                WHERE prod.move_id = m.id
                  AND prod.line_type = 'product'
                  AND (
                      aml.tax_line_id IS NULL
                      OR EXISTS (
                          SELECT 1 FROM account_tax_rel atr
                          WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                      )
                      OR NOT EXISTS (
                          SELECT 1 FROM account_tax_rel atr
                          JOIN account_move_line p2 ON p2.id = atr.move_line_id
                          WHERE p2.move_id = m.id
                      )
                  )
                LIMIT 1
            ) AS unit_name,
            (
                SELECT p.name
                FROM account_move_line prod
                JOIN product_product p ON p.id = prod.product_id
                WHERE prod.move_id = m.id
                  AND prod.line_type = 'product'
                  AND (
                      aml.tax_line_id IS NULL
                      OR EXISTS (
                          SELECT 1 FROM account_tax_rel atr
                          WHERE atr.move_line_id = prod.id AND atr.tax_id = aml.tax_line_id
                      )
                      OR NOT EXISTS (
                          SELECT 1 FROM account_tax_rel atr
                          JOIN account_move_line p2 ON p2.id = atr.move_line_id
                          WHERE p2.move_id = m.id
                      )
                  )
                LIMIT 1
            ) AS product_name,
            COALESCE(aml.debit, 0.00) AS debit,
            COALESCE(aml.credit, 0.00) AS credit,
            COALESCE(fs.name, '') AS station_name,
            -- Record link metadata: lets the UI redirect a ledger row to the
            -- document that produced it (invoice, bill, journal entry, ...).
            LOWER(TRIM(COALESCE(amt.name, ''))) AS move_type,
            COALESCE(aml.tax_statement_id, m.tax_statement_id) AS tax_statement_id,
            (aml.line_type = 'liquidity') AS is_payment,
            (aml.line_type IN ('tax_closing', 'payable')) AS is_closing,
            (LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment')) AS is_entry,
            (LOWER(TRIM(COALESCE(m.ref, ''))) = 'tax authority refund') AS is_refund
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        -- LEFT JOIN on purpose: a closing entry created by an older build can have
        -- type_id = NULL, and an INNER JOIN silently dropped all of its ledger lines.
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        LEFT JOIN account_tax t ON t.id = aml.tax_line_id
        LEFT JOIN tax_statement adj_ts ON adj_ts.id = COALESCE(aml.tax_statement_id, m.tax_statement_id)
        LEFT JOIN account_account acc ON acc.id = aml.account_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN industry fs ON fs.id = m.industry_id
        WHERE (
            COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
            OR (
                LOWER(TRIM(v_rec.status)) IN ('draft', 'in_review')
                AND COALESCE(aml.tax_statement_id, m.tax_statement_id) IS NULL
                AND m.industry_id = ANY(v_stmt_station_ids)
                AND m.move_date <= v_rec.to_date
                AND (
                    m.move_date >= v_rec.from_date
                    OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_rec.report_type_id, v_id)
                )
                AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
            )
        )
          AND (
              v_confirmed_state_ids IS NULL
              OR m.state_id = ANY(v_confirmed_state_ids)
              -- The closing entry / payment entry belong to the statement itself. Keep their
              -- lines visible even when the entry was reset to draft for a correction, which
              -- is exactly the state where the accountant needs to see them in the ledger.
              OR (
                  LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment')
                  AND m.tax_statement_id = v_id
              )
          )
          AND (
              (
                  -- Regular tax lines of the documents that make up the statement
                  aml.line_type = 'tax'
                  AND m.name NOT LIKE 'TAX/%'
                  AND m.name NOT LIKE 'TAX/CLOSING/%'
                  AND m.name NOT LIKE 'TAX-PAY/%'
                  AND COALESCE(m.ref, '') NOT IN ('Tax Closing Entry', 'Tax Authority Payment')
                  AND (
                      COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
                      OR (m.name NOT LIKE 'TAX-ADJ/%' AND COALESCE(t.is_vat, FALSE) = v_is_vat)
                  )
              )
              OR (
                  -- Closing entry (tax settled at validation) and TAX-PAY entry (payment added
                  -- later) belong to the statement: expose every journal line they contain -
                  -- the Tax Received/Tax Paid netting, the Tax Payable clearing and the
                  -- Cash/Bank payment - so the whole settlement is visible in the ledger.
                  LOWER(TRIM(COALESCE(m.ref, ''))) IN ('tax closing entry', 'tax authority payment')
                  AND m.tax_statement_id = v_id
              )
              OR (
                  -- Cash/Bank side of the statement entries (refund received, adjustment
                  -- settled, ...). These 'liquidity' lines carry the actual money movement,
                  -- e.g. 101000 - Cash on Hand debit of a TAX-REFUND move, and were missing
                  -- from the ledger because only 'tax' lines were selected.
                  aml.line_type = 'liquidity'
                  AND COALESCE(aml.tax_statement_id, m.tax_statement_id) = v_id
              )
          )
        ORDER BY m.move_date DESC, aml.id DESC
    ) row_data;

    -- 9. Fetch linked closing move if exists and contains actual journal lines
    SELECT m.id, m.name INTO v_closing_move_id, v_closing_move_name
    FROM account_move m
    WHERE m.tax_statement_id = v_id
      AND (m.ref = 'Tax Closing Entry' OR m.name LIKE 'TAX/CLOSING/%' OR m.name LIKE 'TAX/%')
      AND EXISTS (SELECT 1 FROM account_move_line aml WHERE aml.move_id = m.id)
    LIMIT 1;

    -- 9.1 Fetch refund smart button stats (amount sums ONLY confirmed/posted payments)
    SELECT
        COUNT(DISTINCT m.id),
        COALESCE(SUM(
            CASE
                WHEN (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
                 AND (
                     p.id IS NULL
                     OR (
                         LOWER(TRIM(COALESCE(NULLIF(aps.code, ''), NULLIF(aps.name, ''), p.state, ''))) IN ('posted', 'confirmed')
                         AND LOWER(TRIM(COALESCE(p.state, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                     )
                 )
                THEN COALESCE(p.amount, aml_bank.bank_debit, 0.00)
                ELSE 0.00
            END
        ), 0.00),
        MAX(m.id),
        MAX(m.name),
        MAX(p.id)
    INTO
        v_refund_count,
        v_total_refund_amount,
        v_single_refund_move_id,
        v_single_refund_move_name,
        v_single_refund_payment_id
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_payment p ON p.move_id = m.id AND COALESCE(p.is_out, FALSE) = FALSE
    LEFT JOIN account_payment_state_master aps ON aps.id = p.state_id
    LEFT JOIN LATERAL (
        SELECT COALESCE(SUM(aml.debit), 0.00) AS bank_debit
        FROM account_move_line aml
        WHERE aml.move_id = m.id AND aml.line_type = 'liquidity'
    ) aml_bank ON TRUE
    WHERE m.tax_statement_id = v_id
      AND (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund')
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
      AND (
          p.id IS NULL
          OR (
              LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
              AND LOWER(TRIM(COALESCE(p.state, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
          )
      );

    IF v_refund_count != 1 THEN
        v_single_refund_move_id := NULL;
        v_single_refund_move_name := NULL;
        v_single_refund_payment_id := NULL;
    END IF;

    -- 9.2 Compute Commodity / Fuel Breakdown for this statement
    SELECT COALESCE(jsonb_agg(item_row), '[]'::jsonb) INTO v_fuel_summary
    FROM (
        SELECT
            p.id AS product_id,
            p.name AS product_name,
            COALESCE(p.is_fuel, FALSE) AS is_fuel,
            COALESCE(u.name, 'Litres') AS unit_name,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN prod.quantity ELSE 0 END), 0.00) AS sales_qty,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0 END), 0.00) AS sales_taxable,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.credit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS sales_tax,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN prod.quantity ELSE 0 END), 0.00) AS purchase_qty,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.untaxed_amount, 0.00), prod.subtotal, 0.00) ELSE 0 END), 0.00) AS purchase_taxable,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.debit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS purchase_tax,
            COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.credit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00)
            - COALESCE(SUM(CASE WHEN LOWER(TRIM(amt.name)) IN ('bill', 'in_invoice', 'vendor_bill', 'in_bill') THEN COALESCE(NULLIF(prod.tax_amount, 0.00), (SELECT COALESCE(SUM(tax_aml.debit), 0.00) FROM account_move_line tax_aml LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id WHERE tax_aml.move_id = m.id AND tax_aml.line_type = 'tax' AND COALESCE(pt.is_vat, FALSE) = v_is_vat AND (NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id) OR EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id))), 0.00) ELSE 0 END), 0.00) AS net_tax
        FROM account_move_line prod
        JOIN account_move m ON m.id = prod.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN product_product p ON p.id = prod.product_id
        LEFT JOIN fuel_units u ON u.id = p.unit_id
        WHERE (v_confirmed_state_ids IS NULL OR m.state_id = ANY(v_confirmed_state_ids))
          AND prod.line_type = 'product'
          AND LOWER(TRIM(amt.name)) IN ('invoice', 'out_invoice', 'bill', 'in_invoice', 'vendor_bill', 'in_bill')
          AND EXISTS (
              SELECT 1
              FROM account_move_line tax_aml
              LEFT JOIN account_tax pt ON pt.id = tax_aml.tax_line_id
              WHERE tax_aml.move_id = m.id
                AND tax_aml.line_type = 'tax'
                AND (
                    COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) = v_id
                    OR (
                        LOWER(TRIM(v_rec.status)) IN ('draft', 'in_review')
                        AND COALESCE(tax_aml.tax_statement_id, m.tax_statement_id) IS NULL
                        AND m.industry_id = ANY(v_stmt_station_ids)
                        AND m.move_date <= v_rec.to_date
                        AND (
                            m.move_date >= v_rec.from_date
                            OR NOT public.tax_move_is_covered(m.move_date, m.industry_id, v_rec.report_type_id, v_id)
                        )
                    )
                )
                AND COALESCE(pt.is_vat, FALSE) = v_is_vat
                AND (
                    NOT EXISTS (SELECT 1 FROM account_tax_rel atr WHERE atr.move_line_id = prod.id)
                    OR EXISTS (
                        SELECT 1 FROM account_tax_rel atr
                        WHERE atr.move_line_id = prod.id AND atr.tax_id = tax_aml.tax_line_id
                    )
                )
          )
        GROUP BY p.id, p.name, p.is_fuel, u.name
        ORDER BY COALESCE(p.is_fuel, FALSE) DESC, p.name ASC
    ) item_row;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Report statement form retrieved successfully.',
        'data', jsonb_build_object(
            'statement_id', v_rec.id,
            'name', v_rec.name,
            'report_type', v_rec.report_type,
            'from_date', v_rec.from_date,
            'to_date', v_rec.to_date,
            'file_date', v_rec.file_date,
            'status', v_rec.status,
            'remarks', v_rec.remarks,
            'closing_move_id', v_closing_move_id,
            'closing_move_name', v_closing_move_name,
            'refund_count', v_refund_count,
            'total_refund_amount', v_total_refund_amount,
            'refund_move_id', v_single_refund_move_id,
            'refund_move_name', v_single_refund_move_name,
            'refund_payment_id', v_single_refund_payment_id,
            'payment_count', v_payment_count,
            'payment_move_id', v_payment_move_id,
            'payment_move_name', v_payment_move_name,
            'payment_id', v_payment_id,
            'total_paid', v_tot_paid,
            'remaining_balance', v_remaining_balance,
            'stations', v_stations_json,
            'fuel_summary', COALESCE(v_fuel_summary, '[]'::jsonb),
            'summary', jsonb_build_object(
                'sales_taxable_amount', v_sales_taxable,
                'purchase_taxable_amount', v_purchase_taxable,
                'sales_vat', v_sales_vat,
                'purchase_vat', v_purchase_vat,
                'net_adjustment', (v_pure_adj_credit - v_pure_adj_debit),
                'net_vat', v_net_vat,
                'total_tax_credit', v_net_tax_credit,
                'carried_forward_tax_credit', v_prev_tax_credit,
                'current_tax_credit', GREATEST(-v_net_vat, 0.00),
                'previous_tax_credit', v_prev_tax_credit,
                'tax_credit', v_net_tax_credit,
                'available_refund_credit', v_available_refund_credit,
                'net_payable_vat', v_net_payable_vat,
                'deadline_message', v_deadline_message,
                'message_color', v_message_color,
                'fuel_summary', COALESCE(v_fuel_summary, '[]'::jsonb)
            ),
            'total_lines', v_total_lines,
            'lines', v_lines
        )
    );
END;
$BODY$;


-- ====================================================================
-- 18. Get Report Settings (User-level VAT & GST Config on mobile_users)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_report_settings;
CREATE OR REPLACE PROCEDURE public.get_report_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_rec RECORD;
BEGIN
    IF v_user_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'user_id is required.');
        RETURN;
    END IF;

    SELECT
        mu.id,
        mu.vat_start_date,
        mu.vat_payment_partner_id,
        vp.name AS vat_payment_partner_name,
        COALESCE(mu.vat_period_type, 'monthly') AS vat_period_type,
        COALESCE(mu.vat_filing_deadline_days, 20) AS vat_filing_deadline_days,
        mu.gst_start_date,
        mu.gst_payment_partner_id,
        gp.name AS gst_payment_partner_name,
        COALESCE(mu.gst_period_type, 'monthly') AS gst_period_type,
        COALESCE(mu.gst_filing_deadline_days, 20) AS gst_filing_deadline_days
    INTO v_rec
    FROM mobile_users mu
    LEFT JOIN mobile_users vp ON vp.id = mu.vat_payment_partner_id
    LEFT JOIN mobile_users gp ON gp.id = mu.gst_payment_partner_id
    WHERE mu.id = v_user_id;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User not found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Report settings retrieved successfully.',
        'data', jsonb_build_object(
            'vat_start_date', v_rec.vat_start_date,
            'vat_payment_partner_id', v_rec.vat_payment_partner_id,
            'vat_payment_partner_name', v_rec.vat_payment_partner_name,
            'vat_period_type', v_rec.vat_period_type,
            'vat_filing_deadline_days', v_rec.vat_filing_deadline_days,
            'gst_start_date', v_rec.gst_start_date,
            'gst_payment_partner_id', v_rec.gst_payment_partner_id,
            'gst_payment_partner_name', v_rec.gst_payment_partner_name,
            'gst_period_type', v_rec.gst_period_type,
            'gst_filing_deadline_days', v_rec.gst_filing_deadline_days
        )
    );
END;
$BODY$;


-- ====================================================================
-- 19. Update Report Settings (User-level VAT & GST Config on mobile_users)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.update_report_settings;
CREATE OR REPLACE PROCEDURE public.update_report_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := (local_result->>'user_id')::INT;
    v_curr RECORD;
    v_vat_start_date DATE;
    v_vat_partner_id INT;
    v_vat_period_type VARCHAR;
    v_vat_deadline_days INT;
    v_gst_start_date DATE;
    v_gst_partner_id INT;
    v_gst_period_type VARCHAR;
    v_gst_deadline_days INT;
    v_partner_exists BOOLEAN := FALSE;
    v_updated RECORD;
BEGIN
    IF v_user_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'user_id is required.');
        RETURN;
    END IF;

    SELECT
        id,
        vat_start_date,
        vat_payment_partner_id,
        vat_period_type,
        vat_filing_deadline_days,
        gst_start_date,
        gst_payment_partner_id,
        gst_period_type,
        gst_filing_deadline_days
    INTO v_curr
    FROM mobile_users
    WHERE id = v_user_id;

    IF v_curr.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User not found.');
        RETURN;
    END IF;

    v_vat_start_date := v_curr.vat_start_date;
    v_vat_partner_id := v_curr.vat_payment_partner_id;
    v_vat_period_type := COALESCE(v_curr.vat_period_type, 'monthly');
    v_vat_deadline_days := COALESCE(v_curr.vat_filing_deadline_days, 20);
    v_gst_start_date := v_curr.gst_start_date;
    v_gst_partner_id := v_curr.gst_payment_partner_id;
    v_gst_period_type := COALESCE(v_curr.gst_period_type, 'monthly');
    v_gst_deadline_days := COALESCE(v_curr.gst_filing_deadline_days, 20);

    -- VAT settings partial updates
    IF local_result ? 'vat_start_date' THEN
        IF NULLIF(TRIM(COALESCE(local_result->>'vat_start_date', '')), '') IS NULL THEN
            v_vat_start_date := NULL;
        ELSE
            BEGIN
                v_vat_start_date := TRIM(local_result->>'vat_start_date')::DATE;
            EXCEPTION WHEN others THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid vat_start_date format. Expected YYYY-MM-DD.');
                RETURN;
            END;
        END IF;
    END IF;

    IF local_result ? 'vat_payment_partner_id' THEN
        IF NULLIF(TRIM(COALESCE(local_result->>'vat_payment_partner_id', '')), '') IS NULL OR (local_result->>'vat_payment_partner_id')::INT = 0 THEN
            v_vat_partner_id := NULL;
        ELSE
            v_vat_partner_id := (local_result->>'vat_payment_partner_id')::INT;
            SELECT EXISTS(SELECT 1 FROM mobile_users WHERE id = v_vat_partner_id) INTO v_partner_exists;
            IF NOT v_partner_exists THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid vat_payment_partner_id: Partner user not found.');
                RETURN;
            END IF;
        END IF;
    END IF;

    IF local_result ? 'vat_period_type' AND NULLIF(TRIM(COALESCE(local_result->>'vat_period_type', '')), '') IS NOT NULL THEN
        v_vat_period_type := LOWER(TRIM(local_result->>'vat_period_type'));
        IF v_vat_period_type NOT IN ('monthly', 'quarterly') THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'vat_period_type must be monthly or quarterly.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'vat_filing_deadline_days' AND NULLIF(TRIM(COALESCE(local_result->>'vat_filing_deadline_days', '')), '') IS NOT NULL THEN
        v_vat_deadline_days := (local_result->>'vat_filing_deadline_days')::INT;
        IF v_vat_deadline_days < 1 THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'vat_filing_deadline_days must be greater than or equal to 1.');
            RETURN;
        END IF;
    END IF;

    -- GST settings partial updates
    IF local_result ? 'gst_start_date' THEN
        IF NULLIF(TRIM(COALESCE(local_result->>'gst_start_date', '')), '') IS NULL THEN
            v_gst_start_date := NULL;
        ELSE
            BEGIN
                v_gst_start_date := TRIM(local_result->>'gst_start_date')::DATE;
            EXCEPTION WHEN others THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid gst_start_date format. Expected YYYY-MM-DD.');
                RETURN;
            END;
        END IF;
    END IF;

    IF local_result ? 'gst_payment_partner_id' THEN
        IF NULLIF(TRIM(COALESCE(local_result->>'gst_payment_partner_id', '')), '') IS NULL OR (local_result->>'gst_payment_partner_id')::INT = 0 THEN
            v_gst_partner_id := NULL;
        ELSE
            v_gst_partner_id := (local_result->>'gst_payment_partner_id')::INT;
            SELECT EXISTS(SELECT 1 FROM mobile_users WHERE id = v_gst_partner_id) INTO v_partner_exists;
            IF NOT v_partner_exists THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid gst_payment_partner_id: Partner user not found.');
                RETURN;
            END IF;
        END IF;
    END IF;

    IF local_result ? 'gst_period_type' AND NULLIF(TRIM(COALESCE(local_result->>'gst_period_type', '')), '') IS NOT NULL THEN
        v_gst_period_type := LOWER(TRIM(local_result->>'gst_period_type'));
        IF v_gst_period_type NOT IN ('monthly', 'quarterly') THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'gst_period_type must be monthly or quarterly.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'gst_filing_deadline_days' AND NULLIF(TRIM(COALESCE(local_result->>'gst_filing_deadline_days', '')), '') IS NOT NULL THEN
        v_gst_deadline_days := (local_result->>'gst_filing_deadline_days')::INT;
        IF v_gst_deadline_days < 1 THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'gst_filing_deadline_days must be greater than or equal to 1.');
            RETURN;
        END IF;
    END IF;

    UPDATE mobile_users
    SET vat_start_date = v_vat_start_date,
        vat_payment_partner_id = v_vat_partner_id,
        vat_period_type = v_vat_period_type,
        vat_filing_deadline_days = v_vat_deadline_days,
        gst_start_date = v_gst_start_date,
        gst_payment_partner_id = v_gst_partner_id,
        gst_period_type = v_gst_period_type,
        gst_filing_deadline_days = v_gst_deadline_days
    WHERE id = v_user_id;

    SELECT
        mu.vat_start_date,
        mu.vat_payment_partner_id,
        vp.name AS vat_payment_partner_name,
        COALESCE(mu.vat_period_type, 'monthly') AS vat_period_type,
        COALESCE(mu.vat_filing_deadline_days, 20) AS vat_filing_deadline_days,
        mu.gst_start_date,
        mu.gst_payment_partner_id,
        gp.name AS gst_payment_partner_name,
        COALESCE(mu.gst_period_type, 'monthly') AS gst_period_type,
        COALESCE(mu.gst_filing_deadline_days, 20) AS gst_filing_deadline_days
    INTO v_updated
    FROM mobile_users mu
    LEFT JOIN mobile_users vp ON vp.id = mu.vat_payment_partner_id
    LEFT JOIN mobile_users gp ON gp.id = mu.gst_payment_partner_id
    WHERE mu.id = v_user_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Report settings updated successfully.',
        'data', jsonb_build_object(
            'vat_start_date', v_updated.vat_start_date,
            'vat_payment_partner_id', v_updated.vat_payment_partner_id,
            'vat_payment_partner_name', v_updated.vat_payment_partner_name,
            'vat_period_type', v_updated.vat_period_type,
            'vat_filing_deadline_days', v_updated.vat_filing_deadline_days,
            'gst_start_date', v_updated.gst_start_date,
            'gst_payment_partner_id', v_updated.gst_payment_partner_id,
            'gst_payment_partner_name', v_updated.gst_payment_partner_name,
            'gst_period_type', v_updated.gst_period_type,
            'gst_filing_deadline_days', v_updated.gst_filing_deadline_days
        )
    );
END;
$BODY$;


-- ====================================================================
-- 20. Get Closing Entry Form
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_closing_entry_form;
CREATE OR REPLACE PROCEDURE public.get_closing_entry_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := COALESCE(
        (local_result->>'closing_move_id')::INT,
        (local_result->>'id')::INT,
        (local_result->>'rec_id')::INT
    );
    v_statement_id INT := (local_result->>'statement_id')::INT;
    v_move RECORD;
    v_payment RECORD;
    v_clearing_amount NUMERIC(14, 2) := 0.00;
    v_deduction_amount NUMERIC(14, 2) := 0.00;
    v_journal_items JSONB := '[]'::jsonb;
    v_total_debit NUMERIC(14, 2) := 0.00;
    v_total_credit NUMERIC(14, 2) := 0.00;
BEGIN
    -- If closing move ID is not passed directly, look it up by statement_id
    IF v_id IS NULL AND v_statement_id IS NOT NULL THEN
        SELECT id INTO v_id
        FROM account_move
        WHERE tax_statement_id = v_statement_id
          AND (ref = 'Tax Closing Entry' OR name LIKE 'TAX/CLOSING/%' OR name LIKE 'TAX/%')
          AND EXISTS (SELECT 1 FROM account_move_line aml WHERE aml.move_id = account_move.id)
        ORDER BY id DESC
        LIMIT 1;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Closing move ID or statement ID is required.');
        RETURN;
    END IF;

    -- Fetch closing entry record
    SELECT
        m.id,
        m.name,
        m.move_date,
        m.state_id,
        ams.name AS state,
        ams.name AS state_name,
        m.type_id,
        amt.name AS type,
        amt.name AS type_name,
        m.industry_id,
        fs.name AS industry_name,
        m.mobile_user_id,
        mu.name AS mobile_user_name,
        mu.name AS partner_name,
        m.ref,
        m.narration,
        m.tax_statement_id,
        ts.name AS tax_statement_name,
        COALESCE(tsm.code, 'draft') AS tax_statement_status
    INTO v_move
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN industry fs ON fs.id = m.industry_id
    LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
    LEFT JOIN tax_statement ts ON ts.id = m.tax_statement_id
    LEFT JOIN tax_statement_state_master tsm ON tsm.id = ts.state_id
    WHERE m.id = v_id;

    IF v_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Closing entry not found.');
        RETURN;
    END IF;

    -- Fetch associated payment voucher if present
    SELECT
        p.id,
        p.name,
        p.payment_date,
        p.amount,
        p.payment_type_id,
        pt.name AS payment_type_name,
        p.payment_account_id,
        pa.name AS payment_account_name,
        pa.code AS payment_account_code,
        p.state,
        COALESCE(p.is_out, TRUE) AS is_out
    INTO v_payment
    FROM account_payment p
    LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
    LEFT JOIN account_account pa ON pa.id = p.payment_account_id
    WHERE p.move_id = v_move.id
    LIMIT 1;

    -- Fetch journal items
    SELECT
        COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', aml.id,
                'account_id', aml.account_id,
                'account_code', aa.code,
                'account_name', aa.name,
                'mobile_user_id', aml.mobile_user_id,
                'partner_id', aml.mobile_user_id,
                'partner_name', pmu.name,
                'name', aml.name,
                'label', aml.name,
                'debit', ROUND(COALESCE(aml.debit, 0.0)::numeric, 2)::FLOAT,
                'credit', ROUND(COALESCE(aml.credit, 0.0)::numeric, 2)::FLOAT,
                'line_type', aml.line_type,
                'tax_line_id', aml.tax_line_id,
                'tax_name', at.name,
                'exclude_from_invoice_tab', COALESCE(aml.exclude_from_invoice_tab, FALSE)
            ) ORDER BY aml.id ASC
        ), '[]'::jsonb),
        COALESCE(SUM(ROUND(COALESCE(aml.debit, 0.0)::numeric, 2)), 0.00),
        COALESCE(SUM(ROUND(COALESCE(aml.credit, 0.0)::numeric, 2)), 0.00)
    INTO v_journal_items, v_total_debit, v_total_credit
    FROM account_move_line aml
    LEFT JOIN account_account aa ON aa.id = aml.account_id
    LEFT JOIN mobile_users pmu ON pmu.id = aml.mobile_user_id
    LEFT JOIN account_tax at ON at.id = aml.tax_line_id
    WHERE aml.move_id = v_move.id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Closing entry form retrieved successfully.',
        'data', jsonb_build_object(
            'id', v_move.id,
            'rec_id', v_move.id,
            'name', v_move.name,
            'move_date', v_move.move_date,
            'state_id', v_move.state_id,
            'state', v_move.state,
            'state_name', v_move.state_name,
            'type_id', v_move.type_id,
            'type', v_move.type,
            'type_name', v_move.type_name,
            'industry_id', v_move.industry_id,
            'industry_name', v_move.industry_name,
            'mobile_user_id', v_move.mobile_user_id,
            'mobile_user_name', v_move.mobile_user_name,
            'partner_id', v_move.mobile_user_id,
            'partner_name', v_move.partner_name,
            'customer', CASE WHEN v_move.mobile_user_id IS NOT NULL THEN
                jsonb_build_object(
                    'id', v_move.mobile_user_id,
                    'name', v_move.mobile_user_name
                )
            ELSE NULL END,
            'ref', v_move.ref,
            'narration', v_move.narration,
            'tax_statement_id', v_move.tax_statement_id,
            'tax_statement_name', v_move.tax_statement_name,
            'tax_statement_status', v_move.tax_statement_status,
            'amount_total', v_total_debit::FLOAT,
            'total_debit', v_total_debit::FLOAT,
            'total_credit', v_total_credit::FLOAT,
            'is_balanced', (v_total_debit = v_total_credit),
            'has_payment', (v_payment.id IS NOT NULL),
            'payment', CASE WHEN v_payment.id IS NOT NULL THEN
                jsonb_build_object(
                    'id', v_payment.id,
                    'name', v_payment.name,
                    'payment_date', v_payment.payment_date,
                    'amount', v_payment.amount,
                    'payment_type_id', v_payment.payment_type_id,
                    'payment_type_name', v_payment.payment_type_name,
                    'payment_account_id', v_payment.payment_account_id,
                    'payment_account_name', v_payment.payment_account_name,
                    'payment_account_code', v_payment.payment_account_code,
                    'state', v_payment.state,
                    'is_out', v_payment.is_out
                )
            ELSE NULL END,
            'lines', '[]'::jsonb,
            'journal_items', v_journal_items
        )
    );
END;
$BODY$;


-- ====================================================================
-- 21. Get Tax Refund List Procedure (Paginated List of Refund Moves)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_tax_refund_list;
CREATE OR REPLACE PROCEDURE public.get_tax_refund_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_statement_id INT := (local_result->>'statement_id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_industry_ids INT[];
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 50);
    v_offset INT := (v_page - 1) * v_limit;
    v_search_word VARCHAR := TRIM(COALESCE(local_result->>'search_word', ''));
    v_records JSONB := '[]'::jsonb;
    v_total_records INT := 0;
    v_total_pages INT := 0;
BEGIN
    IF jsonb_typeof(local_result->'industry_ids') = 'array' AND jsonb_array_length(local_result->'industry_ids') > 0 THEN
        SELECT ARRAY_AGG(x::INT) INTO v_industry_ids FROM jsonb_array_elements_text(local_result->'industry_ids') x;
    ELSIF v_industry_id IS NOT NULL THEN
        v_industry_ids := ARRAY[v_industry_id];
    END IF;

    -- Count total records
    SELECT COUNT(m.id)
    INTO v_total_records
    FROM account_move m
    LEFT JOIN tax_statement ts ON ts.id = m.tax_statement_id
    LEFT JOIN industry fs ON fs.id = m.industry_id
    WHERE (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund')
      AND (v_statement_id IS NULL OR m.tax_statement_id = v_statement_id)
      AND (v_industry_ids IS NULL OR m.industry_id = ANY(v_industry_ids))
      AND (v_from_date IS NULL OR m.move_date >= v_from_date)
      AND (v_to_date IS NULL OR m.move_date <= v_to_date)
      AND (
          v_search_word = ''
          OR m.name ILIKE '%' || v_search_word || '%'
          OR COALESCE(m.ref, '') ILIKE '%' || v_search_word || '%'
          OR COALESCE(m.narration, '') ILIKE '%' || v_search_word || '%'
          OR COALESCE(ts.name, '') ILIKE '%' || v_search_word || '%'
          OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
      );

    v_total_pages := CASE WHEN v_limit > 0 THEN CEIL(v_total_records::FLOAT / v_limit::FLOAT)::INT ELSE 1 END;

    -- Fetch paginated records
    SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
    INTO v_records
    FROM (
        SELECT
            m.id,
            m.id AS rec_id,
            m.name,
            m.move_date AS date,
            m.move_date,
            m.state_id,
            ams.name AS state,
            ams.name AS state_name,
            m.industry_id,
            fs.name AS industry_name,
            m.tax_statement_id,
            ts.name AS tax_statement_name,
            COALESCE(p.amount, (
                SELECT COALESCE(SUM(aml.debit), 0.00)
                FROM account_move_line aml
                WHERE aml.move_id = m.id AND aml.line_type = 'liquidity'
            )) AS refund_amount,
            COALESCE(
                NULLIF((
                    SELECT COALESCE(SUM(aml.credit), 0.00)
                    FROM account_move_line aml
                    WHERE aml.move_id = m.id
                ), 0.00),
                p.amount,
                0.00
            ) AS credit_amount,
            GREATEST(
                COALESCE(
                    NULLIF((
                        SELECT COALESCE(SUM(aml.credit), 0.00)
                        FROM account_move_line aml
                        WHERE aml.move_id = m.id
                    ), 0.00),
                    p.amount,
                    0.00
                ) - COALESCE(p.amount, 0.00),
                0.00
            ) AS deduction_amount,
            p.id AS payment_id,
            pt.name AS payment_type_name,
            pa.name AS payment_account_name,
            m.ref,
            m.narration
        FROM account_move m
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN tax_statement ts ON ts.id = m.tax_statement_id
        LEFT JOIN industry fs ON fs.id = m.industry_id
        LEFT JOIN account_payment p ON p.move_id = m.id AND p.is_out = FALSE
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN account_account pa ON pa.id = p.payment_account_id
        WHERE (m.name LIKE 'TAX-REFUND/%' OR m.ref = 'Tax Authority Refund')
          AND (v_statement_id IS NULL OR m.tax_statement_id = v_statement_id)
          AND (v_industry_ids IS NULL OR m.industry_id = ANY(v_industry_ids))
          AND (v_from_date IS NULL OR m.move_date >= v_from_date)
          AND (v_to_date IS NULL OR m.move_date <= v_to_date)
          AND (
              v_search_word = ''
              OR m.name ILIKE '%' || v_search_word || '%'
              OR COALESCE(m.ref, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(m.narration, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(ts.name, '') ILIKE '%' || v_search_word || '%'
              OR COALESCE(fs.name, '') ILIKE '%' || v_search_word || '%'
          )
        ORDER BY m.move_date DESC, m.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) row_data;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax refund list retrieved successfully.',
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page', v_page,
        'limit', v_limit,
        'data', v_records
    );
END;
$BODY$;


-- ====================================================================
-- 22. Get Tax Refund Form Procedure (Full Detail View of Refund Move)
-- ====================================================================
DROP PROCEDURE IF EXISTS public.get_tax_refund_form;
CREATE OR REPLACE PROCEDURE public.get_tax_refund_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_id INT := COALESCE(
        (local_result->>'move_id')::INT,
        (local_result->>'id')::INT,
        (local_result->>'rec_id')::INT
    );
    v_statement_id INT := (local_result->>'statement_id')::INT;
    v_move RECORD;
    v_payment RECORD;
    v_clearing_amount NUMERIC(14, 2) := 0.00;
    v_deduction_amount NUMERIC(14, 2) := 0.00;
    v_journal_items JSONB := '[]'::jsonb;
    v_total_debit NUMERIC(14, 2) := 0.00;
    v_total_credit NUMERIC(14, 2) := 0.00;
BEGIN
    IF v_id IS NULL AND v_statement_id IS NOT NULL THEN
        SELECT id INTO v_id
        FROM account_move
        WHERE tax_statement_id = v_statement_id
          AND (name LIKE 'TAX-REFUND/%' OR ref = 'Tax Authority Refund')
        ORDER BY id DESC
        LIMIT 1;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Refund move ID or statement ID is required.');
        RETURN;
    END IF;

    SELECT
        m.id,
        m.name,
        m.move_date,
        m.state_id,
        ams.name AS state,
        ams.name AS state_name,
        m.type_id,
        amt.name AS type,
        amt.name AS type_name,
        m.industry_id,
        fs.name AS industry_name,
        m.mobile_user_id,
        mu.name AS mobile_user_name,
        mu.name AS partner_name,
        m.ref,
        m.narration,
        m.tax_statement_id,
        ts.name AS tax_statement_name,
        COALESCE(tsm.code, 'draft') AS tax_statement_status
    INTO v_move
    FROM account_move m
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    LEFT JOIN industry fs ON fs.id = m.industry_id
    LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
    LEFT JOIN tax_statement ts ON ts.id = m.tax_statement_id
    LEFT JOIN tax_statement_state_master tsm ON tsm.id = ts.state_id
    WHERE m.id = v_id;

    IF v_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax refund move not found.');
        RETURN;
    END IF;

    -- Fetch associated payment voucher if present
    SELECT
        p.id,
        p.name,
        p.payment_date,
        p.amount,
        p.payment_type_id,
        pt.name AS payment_type_name,
        p.payment_account_id,
        pa.name AS payment_account_name,
        pa.code AS payment_account_code,
        p.state,
        COALESCE(p.is_out, FALSE) AS is_out
    INTO v_payment
    FROM account_payment p
    LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
    LEFT JOIN account_account pa ON pa.id = p.payment_account_id
    WHERE p.move_id = v_move.id
    LIMIT 1;

    -- Fetch journal items
    SELECT
        COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', aml.id,
                'account_id', aml.account_id,
                'account_code', aa.code,
                'account_name', aa.name,
                'mobile_user_id', aml.mobile_user_id,
                'partner_id', aml.mobile_user_id,
                'partner_name', pmu.name,
                'name', aml.name,
                'label', aml.name,
                'debit', ROUND(COALESCE(aml.debit, 0.0)::numeric, 2)::FLOAT,
                'credit', ROUND(COALESCE(aml.credit, 0.0)::numeric, 2)::FLOAT,
                'line_type', aml.line_type,
                'tax_line_id', aml.tax_line_id,
                'tax_name', at.name,
                'exclude_from_invoice_tab', COALESCE(aml.exclude_from_invoice_tab, FALSE)
            ) ORDER BY aml.id ASC
        ), '[]'::jsonb),
        COALESCE(SUM(ROUND(COALESCE(aml.debit, 0.0)::numeric, 2)), 0.00),
        COALESCE(SUM(ROUND(COALESCE(aml.credit, 0.0)::numeric, 2)), 0.00)
    INTO v_journal_items, v_total_debit, v_total_credit
    FROM account_move_line aml
    LEFT JOIN account_account aa ON aa.id = aml.account_id
    LEFT JOIN mobile_users pmu ON pmu.id = aml.mobile_user_id
    LEFT JOIN account_tax at ON at.id = aml.tax_line_id
    WHERE aml.move_id = v_move.id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax refund form retrieved successfully.',
        'data', jsonb_build_object(
            'id', v_move.id,
            'rec_id', v_move.id,
            'name', v_move.name,
            'move_date', v_move.move_date,
            'state_id', v_move.state_id,
            'state', v_move.state,
            'state_name', v_move.state_name,
            'type_id', v_move.type_id,
            'type', v_move.type,
            'type_name', v_move.type_name,
            'industry_id', v_move.industry_id,
            'industry_name', v_move.industry_name,
            'mobile_user_id', v_move.mobile_user_id,
            'mobile_user_name', v_move.mobile_user_name,
            'partner_id', v_move.mobile_user_id,
            'partner_name', v_move.partner_name,
            'ref', v_move.ref,
            'narration', v_move.narration,
            'tax_statement_id', v_move.tax_statement_id,
            'tax_statement_name', v_move.tax_statement_name,
            'tax_statement_status', v_move.tax_statement_status,
            'amount_total', v_total_debit::FLOAT,
            'total_debit', v_total_debit::FLOAT,
            'total_credit', v_total_credit::FLOAT,
            'is_balanced', (v_total_debit = v_total_credit),
            'has_payment', (v_payment.id IS NOT NULL),
            'payment', CASE WHEN v_payment.id IS NOT NULL THEN
                jsonb_build_object(
                    'id', v_payment.id,
                    'name', v_payment.name,
                    'payment_date', v_payment.payment_date,
                    'amount', v_payment.amount,
                    'payment_type_id', v_payment.payment_type_id,
                    'payment_type_name', v_payment.payment_type_name,
                    'payment_account_id', v_payment.payment_account_id,
                    'payment_account_name', v_payment.payment_account_name,
                    'payment_account_code', v_payment.payment_account_code,
                    'state', v_payment.state,
                    'is_out', v_payment.is_out
                )
            ELSE NULL END,
            'lines', '[]'::jsonb,
            'journal_items', v_journal_items
        )
    );
END;
$BODY$;
