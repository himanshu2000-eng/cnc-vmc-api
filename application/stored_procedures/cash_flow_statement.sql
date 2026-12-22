-- ============================================================================
-- Client Cash Flow Statement Stored Procedures (Indirect Method, Odoo 20)
-- Starts from Profit Before Tax, semantic (type/name based) equity exclusion,
-- actual income tax paid, transaction-level investing/financing, reconciled
-- cash & cash equivalents. No hardcoded account codes for classification.
-- ============================================================================

DROP PROCEDURE IF EXISTS public._compute_cash_flow_statement(JSONB);
DROP PROCEDURE IF EXISTS public._compute_cash_flow_statement(JSON);
CREATE OR REPLACE PROCEDURE public._compute_cash_flow_statement(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(TRIM(local_result->>'industry_id'), '')::INT;
    v_industry_ids INT[];
    v_from_date DATE;
    v_to_date DATE;
    v_max_to DATE;
    v_include_unposted BOOLEAN := COALESCE((local_result->>'include_unposted')::BOOLEAN, FALSE);
    v_num_periods INT := 0;
    v_i INT;
    v_p_from DATE;
    v_p_to DATE;
    v_columns JSONB := '[]'::JSONB;
    v_rows JSONB := '[]'::JSONB;
    v_recon JSONB := '[]'::JSONB;
    v_unposted_count INT := 0;
    v_has_unposted BOOLEAN := FALSE;
    v_total_unclassified NUMERIC(20,4);

    v_pbt NUMERIC(20,4);
    v_tax_expense NUMERIC(20,4);
    v_net_income NUMERIC(20,4);
    v_dep NUMERIC(20,4);
    v_impair NUMERIC(20,4);
    v_unreal NUMERIC(20,4);
    v_disposal NUMERIC(20,4);
    v_other_adj NUMERIC(20,4);
    v_inv_open NUMERIC(20,4); v_inv_close NUMERIC(20,4);
    v_ar_open NUMERIC(20,4);  v_ar_close NUMERIC(20,4);
    v_oca_open NUMERIC(20,4); v_oca_close NUMERIC(20,4);
    v_ap_open NUMERIC(20,4);  v_ap_close NUMERIC(20,4);
    v_ocl_open NUMERIC(20,4); v_ocl_close NUMERIC(20,4);
    v_chg_inv NUMERIC(20,4); v_chg_ar NUMERIC(20,4); v_chg_oca NUMERIC(20,4);
    v_chg_ap NUMERIC(20,4);  v_chg_ocl NUMERIC(20,4); v_wc_total NUMERIC(20,4);
    v_cash_gen_ops NUMERIC(20,4);
    v_tax_paid NUMERIC(20,4);
    v_cfo NUMERIC(20,4);
    v_purchase_fixed NUMERIC(20,4); v_sale_fixed NUMERIC(20,4);
    v_purchase_intang NUMERIC(20,4);
    v_lt_invest NUMERIC(20,4);
    v_loans_given NUMERIC(20,4); v_loans_recovered NUMERIC(20,4);
    v_other_investing NUMERIC(20,4);
    v_cfi NUMERIC(20,4);
    v_proceeds_borrow NUMERIC(20,4); v_repay_borrow NUMERIC(20,4);
    v_capital NUMERIC(20,4); v_drawings NUMERIC(20,4); v_distributions NUMERIC(20,4);
    v_other_financing NUMERIC(20,4);
    v_cff NUMERIC(20,4);
    v_net_cash NUMERIC(20,4);
    v_cash_open NUMERIC(20,4); v_cash_close NUMERIC(20,4);
    v_fx NUMERIC(20,4) := 0;
    v_expected NUMERIC(20,4);
    v_diff NUMERIC(20,4);
    v_status TEXT;
    rec RECORD;
    l RECORD;
    v_amt NUMERIC(20,4);
    v_reason TEXT;
BEGIN
    IF jsonb_typeof(local_result->'industry_ids') = 'array' THEN
        SELECT ARRAY_AGG(DISTINCT elem::INT) INTO v_industry_ids
        FROM jsonb_array_elements_text(local_result->'industry_ids') AS elem
        WHERE NULLIF(TRIM(elem), '') ~ '^[0-9]+$';
    END IF;
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        IF v_industry_id IS NOT NULL THEN
            v_industry_ids := ARRAY[v_industry_id];
        END IF;
    END IF;
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(DISTINCT sub.industry_id) INTO v_industry_ids
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE LOWER(TRIM(status.name)) = 'active'
          AND sub.mobile_user_id IS NOT NULL;
    END IF;
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'No Industry selected.');
        RETURN;
    END IF;

    BEGIN
        v_from_date := COALESCE(NULLIF(TRIM(local_result->>'from_date'), '')::DATE, DATE_TRUNC('month', CURRENT_DATE)::DATE);
        v_to_date := COALESCE(NULLIF(TRIM(local_result->>'to_date'), '')::DATE, CURRENT_DATE);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'from_date/to_date must be valid YYYY-MM-DD dates.');
        RETURN;
    END;
    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'from_date must be on or before to_date.');
        RETURN;
    END IF;

    DROP TABLE IF EXISTS tmp_cf_periods;
    CREATE TEMP TABLE tmp_cf_periods ON COMMIT DROP AS
    SELECT 1 AS idx, v_from_date AS from_date, v_to_date AS to_date,
           COALESCE(NULLIF(TRIM(local_result->>'label'), ''), 'Current Period')::TEXT AS label;
    INSERT INTO tmp_cf_periods (idx, from_date, to_date, label)
    SELECT 2 + (ord - 1),
           NULLIF(TRIM(elem->>'from_date'), '')::DATE,
           NULLIF(TRIM(elem->>'to_date'), '')::DATE,
           COALESCE(NULLIF(TRIM(elem->>'label'), ''), 'Comparison ' || ord)
    FROM jsonb_array_elements(
            CASE WHEN jsonb_typeof(COALESCE(local_result->'comparison_periods', local_result->'periods')) = 'array'
                 THEN COALESCE(local_result->'comparison_periods', local_result->'periods') ELSE '[]'::JSONB END
         ) WITH ORDINALITY AS t(elem, ord)
    WHERE ord <= 4
      AND NULLIF(TRIM(elem->>'from_date'), '') IS NOT NULL
      AND NULLIF(TRIM(elem->>'to_date'), '') IS NOT NULL;
    SELECT COUNT(*), MAX(to_date) INTO v_num_periods, v_max_to FROM tmp_cf_periods;

    DROP TABLE IF EXISTS tmp_cf_lines;
    CREATE TEMP TABLE tmp_cf_lines ON COMMIT DROP AS
    SELECT
        aml.id AS move_line_id,
        aml.move_id,
        aml.account_id,
        aa.code AS account_code,
        aa.name AS account_name,
        COALESCE(at.code, '') AS type_code,
        COALESCE(at.classification, '') AS classification,
        m.move_date,
        LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) AS state,
        COALESCE(aml.debit, 0)::NUMERIC(20,4) AS debit,
        COALESCE(aml.credit, 0)::NUMERIC(20,4) AS credit,
        -- cash / bank / cash equivalent eligibility
        ( (COALESCE(at.code,'') IN ('asset_cash','asset_bank','asset_cash_equivalent','asset_liquidity')
           OR (COALESCE(at.code,'') = 'asset_current'
               AND (COALESCE(aa.name,'') ILIKE '%cash%' OR COALESCE(aa.name,'') ILIKE '%bank%' OR COALESCE(aa.name,'') ILIKE '%overdraft%'))
          )
          AND COALESCE(aa.name,'') NOT ILIKE '%restricted%'
          AND COALESCE(aa.name,'') NOT ILIKE '%fixed deposit%'
          AND COALESCE(aa.name,'') NOT ILIKE '%investment%'
          AND COALESCE(aa.name,'') NOT ILIKE '%fd %'
        ) AS is_cash,
        ( (COALESCE(at.code,'') = 'expense_income_tax'
           OR COALESCE(aa.name,'') ILIKE '%income tax%'
           OR COALESCE(aa.name,'') ILIKE '%corporate tax%')
          AND COALESCE(aa.name,'') NOT ILIKE '%deferred%'
          AND COALESCE(aa.name,'') NOT ILIKE '%vat%'
          AND COALESCE(aa.name,'') NOT ILIKE '%gst%'
        ) AS is_income_tax,
        ( COALESCE(aa.name,'') ILIKE '%vat%' OR COALESCE(aa.name,'') ILIKE '%gst%'
          OR COALESCE(aa.name,'') ILIKE '%sales tax%' OR COALESCE(aa.name,'') ILIKE '%service tax%' ) AS is_vat,
        ( COALESCE(at.code,'') = 'expense_depreciation'
          OR COALESCE(aa.name,'') ILIKE '%depreciation%'
          OR COALESCE(aa.name,'') ILIKE '%amortization%'
          OR COALESCE(aa.name,'') ILIKE '%amortisation%' ) AS is_depreciation,
        ( COALESCE(aa.name,'') ILIKE '%impairment%' ) AS is_impairment,
        ( COALESCE(aa.name,'') ILIKE '%unrealiz%' OR COALESCE(aa.name,'') ILIKE '%unrealis%' ) AS is_unrealized,
        ( COALESCE(aa.name,'') ILIKE '%disposal%' OR COALESCE(aa.name,'') ILIKE '%gain on sale%'
          OR COALESCE(aa.name,'') ILIKE '%loss on sale%' ) AS is_disposal,
        ( COALESCE(at.code,'') IN ('asset_fixed','asset_non_current','asset_intangible')
          OR COALESCE(aa.name,'') ILIKE '%fixed asset%' ) AS is_fixed,
        ( COALESCE(at.code,'') IN ('equity','equity_unaffected')
          OR COALESCE(at.classification,'') = 'equity' ) AS is_equity,
        ( COALESCE(at.code,'') = 'equity_unaffected'
          OR COALESCE(aa.name,'') ILIKE '%current year%'
          OR COALESCE(aa.name,'') ILIKE '%retained earning%'
          OR COALESCE(aa.name,'') ILIKE '%profit and loss%'
          OR COALESCE(aa.name,'') ILIKE '%p&l%'
          OR COALESCE(aa.name,'') ILIKE '%closing%'
          OR COALESCE(aa.name,'') ILIKE '%reclass%' ) AS is_unaffected,
        ( COALESCE(aa.name,'') ILIKE '%loan%' OR COALESCE(aa.name,'') ILIKE '%borrow%'
          OR COALESCE(aa.name,'') ILIKE '%overdraft%' OR COALESCE(aa.name,'') ILIKE '%credit line%' ) AS is_loan,
        ( COALESCE(at.code,'') IN ('income','income_other') OR COALESCE(at.classification,'') IN ('income','revenue') ) AS is_pnl_income
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_account aa ON aa.id = aml.account_id
    LEFT JOIN account_type at ON at.id = aa.account_type_id
    JOIN account_move_state ams ON ams.id = m.state_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date <= v_max_to
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
      AND (v_include_unposted OR LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted'));

    DROP TABLE IF EXISTS tmp_cf_unclassified;
    CREATE TEMP TABLE tmp_cf_unclassified(
        period_idx INT, move_id INT, move_line_id INT, account_id INT,
        account TEXT, amount NUMERIC(20,4), reason TEXT
    ) ON COMMIT DROP;
    DROP TABLE IF EXISTS tmp_cf_account_flows;
    CREATE TEMP TABLE tmp_cf_account_flows(
        period_idx INT, row_key TEXT, account_id INT, code TEXT, name TEXT, amount NUMERIC(20,4)
    ) ON COMMIT DROP;
    DROP TABLE IF EXISTS tmp_cf_rowvals;
    CREATE TEMP TABLE tmp_cf_rowvals(
        period_idx INT, row_key TEXT, amount NUMERIC(20,4), accounts JSONB DEFAULT '[]'::JSONB
    ) ON COMMIT DROP;
    DROP TABLE IF EXISTS tmp_cf_recon;
    CREATE TEMP TABLE tmp_cf_recon(
        idx INT, from_date DATE, to_date DATE, opening_cash NUMERIC(20,4),
        net_cash NUMERIC(20,4), closing_cash NUMERIC(20,4), expected NUMERIC(20,4),
        difference NUMERIC(20,4), unclassified NUMERIC(20,4), status TEXT
    ) ON COMMIT DROP;

    FOR v_i IN 1..v_num_periods LOOP
        SELECT from_date, to_date INTO v_p_from, v_p_to FROM tmp_cf_periods WHERE idx = v_i;

        -- Profit Before Tax: P&L credits less P&L debits (income +, expense -),
        -- excluding income-tax expense. Do NOT add expenses back.
        SELECT COALESCE(SUM(credit - debit), 0)::NUMERIC(20,4)
        INTO v_pbt
        FROM tmp_cf_lines
        WHERE move_date BETWEEN v_p_from AND v_p_to
          AND (is_pnl_income OR type_code LIKE 'expense%' OR classification IN ('expense','cost'))
          AND NOT is_income_tax
          AND type_code <> 'expense_income_tax';

        SELECT COALESCE(SUM(debit - credit), 0)::NUMERIC(20,4)
        INTO v_tax_expense
        FROM tmp_cf_lines
        WHERE move_date BETWEEN v_p_from AND v_p_to AND is_income_tax
          AND (type_code LIKE 'expense%' OR classification = 'expense');
        v_net_income := ROUND(v_pbt - v_tax_expense, 4);

        -- Non-cash adjustments: only amounts included in PBT.
        SELECT COALESCE(SUM(debit - credit), 0)::NUMERIC(20,4)
        INTO v_dep
        FROM tmp_cf_lines
        WHERE move_date BETWEEN v_p_from AND v_p_to AND is_depreciation
          AND (type_code LIKE 'expense%' OR classification IN ('expense','cost'));

        SELECT COALESCE(SUM(debit - credit), 0)::NUMERIC(20,4)
        INTO v_impair
        FROM tmp_cf_lines
        WHERE move_date BETWEEN v_p_from AND v_p_to AND is_impairment
          AND (type_code LIKE 'expense%' OR classification IN ('expense','cost'));

        SELECT COALESCE(SUM(debit - credit), 0)::NUMERIC(20,4)
        INTO v_unreal
        FROM tmp_cf_lines
        WHERE move_date BETWEEN v_p_from AND v_p_to AND is_unrealized
          AND (is_pnl_income OR type_code LIKE 'expense%' OR classification IN ('expense','income','revenue'));

        SELECT COALESCE(SUM(debit - credit), 0)::NUMERIC(20,4)
        INTO v_disposal
        FROM tmp_cf_lines
        WHERE move_date BETWEEN v_p_from AND v_p_to AND is_disposal
          AND (is_pnl_income OR type_code LIKE 'expense%' OR classification IN ('expense','income','revenue'));

        v_other_adj := ROUND(v_impair + v_unreal + v_disposal, 4);

        -- Working capital: opening strictly before from_date, closing through to_date.
        WITH b AS (
            SELECT
                CASE
                    WHEN is_cash THEN NULL
                    WHEN type_code = 'asset_receivable' OR account_name ILIKE '%receivable%' OR account_name ILIKE '%debtor%' THEN 'receivable'
                    WHEN type_code = 'asset_current' AND (account_name ILIKE '%inventory%' OR account_name ILIKE '%stock%') THEN 'inventory'
                    WHEN type_code = 'asset_current' OR type_code IN ('asset_prepayment','asset_prepaid') OR classification = 'asset_current' THEN 'oca'
                    WHEN (type_code = 'liability_payable' OR account_name ILIKE '%payable%' OR account_name ILIKE '%creditor%')
                         AND NOT is_income_tax THEN 'payable'
                    WHEN type_code IN ('liability_current','liability_other') AND NOT is_income_tax AND NOT is_loan THEN 'ocl'
                    ELSE NULL
                END AS bucket,
                move_date, debit, credit, move_id
            FROM tmp_cf_lines
        )
        SELECT
            COALESCE(SUM(debit - credit) FILTER (WHERE bucket = 'inventory' AND move_date < v_p_from), 0),
            COALESCE(SUM(debit - credit) FILTER (WHERE bucket = 'inventory' AND move_date <= v_p_to), 0),
            COALESCE(SUM(debit - credit) FILTER (WHERE bucket = 'receivable' AND move_date < v_p_from), 0),
            COALESCE(SUM(debit - credit) FILTER (WHERE bucket = 'receivable' AND move_date <= v_p_to), 0),
            COALESCE(SUM(debit - credit) FILTER (WHERE bucket = 'oca' AND move_date < v_p_from), 0),
            COALESCE(SUM(debit - credit) FILTER (WHERE bucket = 'oca' AND move_date <= v_p_to), 0),
            COALESCE(SUM(credit - debit) FILTER (WHERE bucket = 'payable' AND move_date < v_p_from
                     AND NOT EXISTS (SELECT 1 FROM tmp_cf_lines f WHERE f.move_id = b.move_id AND f.is_fixed)), 0),
            COALESCE(SUM(credit - debit) FILTER (WHERE bucket = 'payable' AND move_date <= v_p_to
                     AND NOT EXISTS (SELECT 1 FROM tmp_cf_lines f WHERE f.move_id = b.move_id AND f.is_fixed)), 0),
            COALESCE(SUM(credit - debit) FILTER (WHERE bucket = 'ocl' AND move_date < v_p_from), 0),
            COALESCE(SUM(credit - debit) FILTER (WHERE bucket = 'ocl' AND move_date <= v_p_to), 0)
        INTO v_inv_open, v_inv_close, v_ar_open, v_ar_close, v_oca_open, v_oca_close,
             v_ap_open, v_ap_close, v_ocl_open, v_ocl_close
        FROM b;

        v_chg_inv := ROUND(v_inv_open - v_inv_close, 4);
        v_chg_ar := ROUND(v_ar_open - v_ar_close, 4);
        v_chg_oca := ROUND(v_oca_open - v_oca_close, 4);
        v_chg_ap := ROUND(v_ap_close - v_ap_open, 4);
        v_chg_ocl := ROUND(v_ocl_close - v_ocl_open, 4);
        v_wc_total := ROUND(v_chg_inv + v_chg_ar + v_chg_oca + v_chg_ap + v_chg_ocl, 4);

        -- Transaction-level investing / financing / tax-paid engine.
        v_tax_paid := 0; v_purchase_fixed := 0; v_sale_fixed := 0; v_purchase_intang := 0;
        v_lt_invest := 0; v_loans_given := 0; v_loans_recovered := 0; v_other_investing := 0;
        v_proceeds_borrow := 0; v_repay_borrow := 0; v_capital := 0; v_drawings := 0;
        v_distributions := 0; v_other_financing := 0;

        FOR rec IN
            SELECT x.move_id,
                   SUM(CASE WHEN x.is_cash THEN x.debit - x.credit ELSE 0 END)::NUMERIC(20,4) AS cash_delta,
                   SUM(CASE WHEN NOT x.is_cash THEN ABS(x.debit - x.credit) ELSE 0 END)::NUMERIC(20,4) AS noncash_abs,
                   COUNT(*) FILTER (WHERE NOT x.is_cash) AS noncash_lines
            FROM tmp_cf_lines x
            WHERE x.move_date BETWEEN v_p_from AND v_p_to
            GROUP BY x.move_id
            HAVING COUNT(*) FILTER (WHERE x.is_cash) > 0
        LOOP
            CONTINUE WHEN rec.noncash_lines = 0 OR rec.noncash_abs = 0;
            FOR l IN
                SELECT * FROM tmp_cf_lines
                WHERE move_id = rec.move_id AND NOT is_cash AND move_date BETWEEN v_p_from AND v_p_to
            LOOP
                v_amt := ROUND(rec.cash_delta * ABS(l.debit - l.credit) / rec.noncash_abs, 4);
                CONTINUE WHEN v_amt = 0;
                v_reason := NULL;

                IF l.is_income_tax THEN
                    v_tax_paid := v_tax_paid - v_amt;   -- cash out increases tax paid; refund reduces it
                ELSIF l.is_vat THEN
                    NULL;  -- VAT/GST working capital, never corporate income tax
                ELSIF l.is_fixed THEN
                    IF l.type_code = 'asset_intangible' OR l.account_name ILIKE '%intangible%' THEN
                        v_purchase_intang := v_purchase_intang + v_amt;
                        INSERT INTO tmp_cf_account_flows VALUES (v_i,'purchase_intangibles',l.account_id,l.account_code,l.account_name,v_amt);
                    ELSIF v_amt < 0 THEN
                        v_purchase_fixed := v_purchase_fixed + v_amt;
                        INSERT INTO tmp_cf_account_flows VALUES (v_i,'purchase_fixed_assets',l.account_id,l.account_code,l.account_name,v_amt);
                    ELSE
                        v_sale_fixed := v_sale_fixed + v_amt;
                        INSERT INTO tmp_cf_account_flows VALUES (v_i,'sale_fixed_assets',l.account_id,l.account_code,l.account_name,v_amt);
                    END IF;
                ELSIF l.account_name ILIKE '%investment%' THEN
                    v_lt_invest := v_lt_invest + v_amt;
                    INSERT INTO tmp_cf_account_flows VALUES (v_i,'purchase_lt_investments',l.account_id,l.account_code,l.account_name,v_amt);
                ELSIF l.is_loan AND NOT l.is_equity
                      AND (l.type_code LIKE 'asset%' OR l.type_code LIKE 'loan%') THEN
                    IF v_amt < 0 THEN v_loans_given := v_loans_given + v_amt;
                    ELSE v_loans_recovered := v_loans_recovered + v_amt; END IF;
                ELSIF l.type_code = 'liability_non_current' OR (l.is_loan AND l.type_code LIKE 'liability%') THEN
                    IF v_amt >= 0 THEN v_proceeds_borrow := v_proceeds_borrow + v_amt;
                    ELSE v_repay_borrow := v_repay_borrow + v_amt; END IF;
                    INSERT INTO tmp_cf_account_flows VALUES (v_i,'proceeds_from_borrowings',l.account_id,l.account_code,l.account_name,v_amt);
                ELSIF l.is_equity THEN
                    IF l.is_unaffected THEN
                        v_reason := 'Equity movement excluded: retained earnings / P&L closing / reclassification is non-cash financing.';
                    ELSIF v_amt >= 0 THEN
                        v_capital := v_capital + v_amt;
                    ELSIF l.account_name ILIKE '%dividend%' OR l.account_name ILIKE '%distribution%' THEN
                        v_distributions := v_distributions + v_amt;
                    ELSE
                        v_drawings := v_drawings + v_amt;
                    END IF;
                ELSIF l.is_disposal THEN
                    v_sale_fixed := v_sale_fixed + v_amt;
                    INSERT INTO tmp_cf_account_flows VALUES (v_i,'sale_fixed_assets',l.account_id,l.account_code,l.account_name,v_amt);
                ELSIF l.is_pnl_income OR l.type_code LIKE 'expense%' OR l.classification IN ('expense','income','revenue') THEN
                    NULL;  -- already reflected in Profit Before Tax
                ELSIF l.type_code IN ('asset_receivable','asset_current','asset_prepayment','asset_prepaid',
                                      'liability_payable','liability_current','liability_other','liability_credit_card') THEN
                    NULL;  -- operating working capital, covered by balance-delta section
                ELSE
                    v_reason := 'Ambiguous cash movement: counter-account has no reliable investing/financing semantics.';
                END IF;

                IF v_reason IS NOT NULL THEN
                    INSERT INTO tmp_cf_unclassified
                    VALUES (v_i, rec.move_id, l.move_line_id, l.account_id,
                            COALESCE(l.account_code,'') || ' ' || COALESCE(l.account_name,''), v_amt, v_reason);
                END IF;
            END LOOP;
        END LOOP;

        v_loans_given := ROUND(v_loans_given,4);
        v_loans_recovered := ROUND(v_loans_recovered,4);
        v_purchase_fixed := ROUND(v_purchase_fixed,4); v_sale_fixed := ROUND(v_sale_fixed,4);
        v_purchase_intang := ROUND(v_purchase_intang,4); v_lt_invest := ROUND(v_lt_invest,4);
        v_other_investing := ROUND(v_other_investing,4);
        v_proceeds_borrow := ROUND(v_proceeds_borrow,4); v_repay_borrow := ROUND(v_repay_borrow,4);
        v_capital := ROUND(v_capital,4); v_drawings := ROUND(v_drawings,4);
        v_distributions := ROUND(v_distributions,4); v_other_financing := ROUND(v_other_financing,4);

        v_cfi := ROUND(v_purchase_fixed + v_sale_fixed + v_purchase_intang + v_lt_invest
                       + v_loans_given + v_loans_recovered + v_other_investing, 4);
        v_cff := ROUND(v_proceeds_borrow + v_repay_borrow + v_capital + v_drawings
                       + v_distributions + v_other_financing, 4);
        v_cash_gen_ops := ROUND(v_pbt + v_dep + v_other_adj + v_wc_total, 4);
        v_cfo := ROUND(v_cash_gen_ops - v_tax_paid, 4);
        v_net_cash := ROUND(v_cfo + v_cfi + v_cff, 4);

        SELECT COALESCE(SUM(debit - credit) FILTER (WHERE move_date < v_p_from), 0),
               COALESCE(SUM(debit - credit) FILTER (WHERE move_date <= v_p_to), 0)
        INTO v_cash_open, v_cash_close
        FROM tmp_cf_lines WHERE is_cash;

        v_expected := ROUND(v_cash_open + v_net_cash + v_fx, 4);
        v_diff := ROUND(v_cash_close - v_expected, 4);
        SELECT COALESCE(SUM(ABS(amount)), 0), COALESCE(SUM(amount), 0)
        INTO v_total_unclassified, v_other_investing
        FROM tmp_cf_unclassified WHERE period_idx = v_i;
        -- v_other_investing is recomputed below from account flows only; restore
        v_other_investing := 0;

        IF v_total_unclassified > 0.0049 THEN
            v_status := 'Classification Review Required';
        ELSIF ABS(v_diff) < 0.01 THEN
            v_status := 'Reconciled';
        ELSE
            v_status := 'Not Reconciled';
        END IF;

        INSERT INTO tmp_cf_rowvals (period_idx, row_key, amount, accounts) VALUES
            (v_i, 'profit_before_tax', ROUND(v_pbt,4), '[]'),
            (v_i, 'net_income', ROUND(v_net_income,4), '[]'),
            (v_i, 'depreciation_amortization', ROUND(v_dep,4), '[]'),
            (v_i, 'impairment_loss', ROUND(v_impair,4), '[]'),
            (v_i, 'unrealized_gains_losses', ROUND(v_unreal,4), '[]'),
            (v_i, 'gains_losses_on_disposal', ROUND(v_disposal,4), '[]'),
            (v_i, 'non_cash_adjustments', ROUND(v_dep + v_other_adj,4), '[]'),
            (v_i, 'change_inventory', ROUND(v_chg_inv,4), '[]'),
            (v_i, 'change_receivables', ROUND(v_chg_ar,4), '[]'),
            (v_i, 'change_other_current_assets', ROUND(v_chg_oca,4), '[]'),
            (v_i, 'change_payables', ROUND(v_chg_ap,4), '[]'),
            (v_i, 'change_other_current_liabilities', ROUND(v_chg_ocl,4), '[]'),
            (v_i, 'total_working_capital_changes', ROUND(v_wc_total,4), '[]'),
            (v_i, 'cash_generated_from_operations', ROUND(v_cash_gen_ops,4), '[]'),
            (v_i, 'income_tax_paid', ROUND(v_tax_paid,4), '[]'),
            (v_i, 'total_operating_activities', ROUND(v_cfo,4), '[]'),
            (v_i, 'purchase_fixed_assets', ROUND(v_purchase_fixed,4), '[]'),
            (v_i, 'sale_fixed_assets', ROUND(v_sale_fixed,4), '[]'),
            (v_i, 'fixed_assets_investments', ROUND(v_purchase_fixed + v_sale_fixed,4), '[]'),
            (v_i, 'purchase_intangibles', ROUND(v_purchase_intang,4), '[]'),
            (v_i, 'purchase_lt_investments', ROUND(v_lt_invest,4), '[]'),
            (v_i, 'loans_given', ROUND(v_loans_given,4), '[]'),
            (v_i, 'loans_recovered', ROUND(v_loans_recovered,4), '[]'),
            (v_i, 'total_investing_activities', ROUND(v_cfi,4), '[]'),
            (v_i, 'proceeds_from_borrowings', ROUND(v_proceeds_borrow,4), '[]'),
            (v_i, 'repayment_of_borrowings', ROUND(v_repay_borrow,4), '[]'),
            (v_i, 'capital_introduced', ROUND(v_capital,4), '[]'),
            (v_i, 'drawings', ROUND(v_drawings,4), '[]'),
            (v_i, 'distributions', ROUND(v_distributions,4), '[]'),
            (v_i, 'total_financing_activities', ROUND(v_cff,4), '[]'),
            (v_i, 'net_cash_flow', ROUND(v_net_cash,4), '[]'),
            (v_i, 'opening_cash', ROUND(v_cash_open,4), '[]'),
            (v_i, 'fx_effect', ROUND(v_fx,4), '[]'),
            (v_i, 'closing_cash', ROUND(v_cash_close,4), '[]'),
            (v_i, 'reconciliation_difference', ROUND(v_diff,4), '[]'),
            (v_i, 'unclassified_items', ROUND(v_total_unclassified,4), '[]');

        -- Account-level detail for cash rows (drill-down + reconciliation).
        UPDATE tmp_cf_rowvals r SET accounts = s.acc
        FROM (
            SELECT jsonb_agg(jsonb_build_object('account_id', c.account_id, 'code', c.account_code,
                                                'name', c.account_name, 'amount', c.amt)) AS acc
            FROM (
                SELECT account_id, MIN(account_code) AS account_code, MIN(account_name) AS account_name,
                       ROUND(SUM(debit - credit),4) AS amt
                FROM tmp_cf_lines
                WHERE is_cash AND move_date < v_p_from
                GROUP BY account_id HAVING ABS(SUM(debit - credit)) > 0.0001
            ) c
        ) s
        WHERE r.period_idx = v_i AND r.row_key = 'opening_cash';

        UPDATE tmp_cf_rowvals r SET accounts = s.acc
        FROM (
            SELECT jsonb_agg(jsonb_build_object('account_id', c.account_id, 'code', c.account_code,
                                                'name', c.account_name, 'amount', c.amt)) AS acc
            FROM (
                SELECT account_id, MIN(account_code) AS account_code, MIN(account_name) AS account_name,
                       ROUND(SUM(debit - credit),4) AS amt
                FROM tmp_cf_lines
                WHERE is_cash AND move_date <= v_p_to
                GROUP BY account_id HAVING ABS(SUM(debit - credit)) > 0.0001
            ) c
        ) s
        WHERE r.period_idx = v_i AND r.row_key = 'closing_cash';

        UPDATE tmp_cf_rowvals r SET accounts = s.acc
        FROM (
            SELECT jsonb_agg(jsonb_build_object('account_id', c.account_id, 'code', c.code,
                                                'name', c.name, 'amount', c.amt)) AS acc
            FROM (
                SELECT account_id, MIN(code) AS code, MIN(name) AS name, ROUND(SUM(amount),4) AS amt
                FROM tmp_cf_account_flows
                WHERE period_idx = v_i AND row_key IN ('purchase_fixed_assets','sale_fixed_assets')
                GROUP BY account_id
            ) c
        ) s
        WHERE r.period_idx = v_i AND r.row_key = 'fixed_assets_investments';

        INSERT INTO tmp_cf_recon VALUES
            (v_i, v_p_from, v_p_to, ROUND(v_cash_open,4), ROUND(v_net_cash,4), ROUND(v_cash_close,4),
             ROUND(v_expected,4), ROUND(v_diff,4), ROUND(v_total_unclassified,4), v_status);
    END LOOP;

    SELECT jsonb_agg(jsonb_build_object(
                'key', 'period_' || idx, 'label', label,
                'from_date', from_date, 'to_date', to_date,
                'period_index', idx) ORDER BY idx)
    INTO v_columns FROM tmp_cf_periods;

    SELECT jsonb_agg(jsonb_build_object(
                'period_index', idx, 'from_date', from_date, 'to_date', to_date,
                'opening_cash', opening_cash, 'net_cash_flow', net_cash,
                'closing_cash', closing_cash, 'expected_closing_cash', expected,
                'reconciliation_difference', difference, 'unclassified_amount', unclassified,
                'status', status, 'is_reconciled', (ABS(difference) < 0.01 AND unclassified < 0.005))
                ORDER BY idx)
    INTO v_recon FROM tmp_cf_recon;

    SELECT COUNT(*) FILTER (WHERE state <> 'posted'), COUNT(*) > 0
    INTO v_unposted_count, v_has_unposted
    FROM (
        SELECT LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) AS state
        FROM account_move m
        JOIN account_move_state ams ON ams.id = m.state_id
        WHERE m.industry_id = ANY(v_industry_ids)
          AND m.move_date <= v_max_to
          AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel','cancelled','canceled')
    ) s
    WHERE state <> 'posted';

    -- Section/row layout (A Operating, B Investing, C Financing, D Cash).
    DROP TABLE IF EXISTS tmp_cf_rowdefs;
    CREATE TEMP TABLE tmp_cf_rowdefs(row_key TEXT, label TEXT, row_type TEXT, level INT, ord INT) ON COMMIT DROP;
    INSERT INTO tmp_cf_rowdefs VALUES
        ('section_operating','A. Cash Flow from Operating Activities','section',0,1),
        ('profit_before_tax','Profit Before Tax','subtotal',1,2),
        ('net_income','Net Profit After Tax (memo)','subtotal',2,3),
        ('depreciation_amortization','Depreciation & Amortization','account_group',2,4),
        ('impairment_loss','Impairment Loss','account_group',2,5),
        ('unrealized_gains_losses','Unrealized (Gains) / Losses','account_group',2,6),
        ('gains_losses_on_disposal','(Gain) / Loss on Disposal','account_group',2,7),
        ('non_cash_adjustments','Total Non-Cash & Other Adjustments','subtotal',1,8),
        ('change_inventory','Change in Inventory','account_group',2,9),
        ('change_receivables','Change in Trade Receivables','account_group',2,10),
        ('change_other_current_assets','Change in Other Current Assets','account_group',2,11),
        ('change_payables','Change in Trade Payables','account_group',2,12),
        ('change_other_current_liabilities','Change in Other Current Liabilities','account_group',2,13),
        ('total_working_capital_changes','Total Changes in Working Capital','subtotal',1,14),
        ('cash_generated_from_operations','Cash Generated from Operations','subtotal',1,15),
        ('income_tax_paid','Income Tax Paid','account_group',1,16),
        ('total_operating_activities','Net Cash from Operating Activities','subtotal',0,17),
        ('section_investing','B. Cash Flow from Investing Activities','section',0,18),
        ('purchase_fixed_assets','Purchase of Fixed Assets','account_group',1,19),
        ('sale_fixed_assets','Proceeds from Sale of Fixed Assets','account_group',1,20),
        ('fixed_assets_investments','Fixed Assets (Net)','subtotal',1,21),
        ('purchase_intangibles','Purchase of Intangible Assets','account_group',1,22),
        ('purchase_lt_investments','Purchase / (Sale) of Long-Term Investments','account_group',1,23),
        ('loans_given','Long-Term Loans Given','account_group',1,24),
        ('loans_recovered','Long-Term Loans Recovered','account_group',1,25),
        ('total_investing_activities','Net Cash used in Investing Activities','subtotal',0,26),
        ('section_financing','C. Cash Flow from Financing Activities','section',0,27),
        ('proceeds_from_borrowings','Proceeds from Borrowings','account_group',1,28),
        ('repayment_of_borrowings','Repayment of Borrowings','account_group',1,29),
        ('capital_introduced','Capital Introduced','account_group',1,30),
        ('drawings','Owner Drawings','account_group',1,31),
        ('distributions','Dividends / Distributions','account_group',1,32),
        ('total_financing_activities','Net Cash from Financing Activities','subtotal',0,33),
        ('section_cash','D. Cash & Cash Equivalents Summary','section',0,34),
        ('net_cash_flow','Net Increase / (Decrease) in Cash','subtotal',0,35),
        ('opening_cash','Cash & Cash Equivalents at Beginning','account_group',1,36),
        ('fx_effect','Effect of Exchange Rate Changes','account_group',1,37),
        ('closing_cash','Cash & Cash Equivalents at End','subtotal',1,38),
        ('reconciliation_difference','Reconciliation Difference','check',1,39),
        ('unclassified_items','Unclassified / Ambiguous Cash Movements','check',1,40);

    SELECT jsonb_agg(jsonb_build_object(
                'key', d.row_key, 'label', d.label, 'row_type', d.row_type, 'level', d.level,
                'values', COALESCE((SELECT jsonb_agg(r.amount ORDER BY r.period_idx)
                                    FROM tmp_cf_rowvals r WHERE r.row_key = d.row_key), '[]'::JSONB),
                'accounts', COALESCE((
                    SELECT jsonb_agg(jsonb_build_object('account_id', a.account_id, 'code', a.code,
                                                        'name', a.name, 'values', a.vals))
                    FROM (
                        SELECT x.account_id, x.code, x.name, jsonb_agg(x.amount ORDER BY r.period_idx) AS vals
                        FROM tmp_cf_rowvals r
                        CROSS JOIN LATERAL jsonb_to_recordset(r.accounts)
                              AS x(account_id INT, code TEXT, name TEXT, amount NUMERIC)
                        WHERE r.row_key = d.row_key
                        GROUP BY x.account_id, x.code, x.name
                    ) a), '[]'::JSONB)
             ) ORDER BY d.ord)
    INTO v_rows FROM tmp_cf_rowdefs d;

    result := jsonb_build_object(
        'code', 0, 'status', TRUE, 'message', 'Success',
        'data', jsonb_build_object(
            'report_type', 'cash_flow_statement',
            'method', 'indirect',
            'panel_scope', 'client',
            'from_date', v_from_date,
            'to_date', v_to_date,
            'industry_ids', to_jsonb(v_industry_ids),
            'columns', COALESCE(v_columns, '[]'::JSONB),
            'rows', COALESCE(v_rows, '[]'::JSONB),
            'reconciliation_check', COALESCE(v_recon, '[]'::JSONB),
            'has_unposted_entries', v_has_unposted,
            'unposted_entries_count', v_unposted_count
        )
    )::JSON;
END;
$BODY$;


-- ============================================================================
-- Wrapper: client cash flow statement
-- ============================================================================
DROP PROCEDURE IF EXISTS public.get_client_cash_flow_statement(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_cash_flow_statement(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_cash_flow_statement(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := v_payload || jsonb_build_object('panel_scope', 'client');
    result := v_payload::JSON;
    CALL public._compute_cash_flow_statement(result);
END;
$BODY$;


-- ============================================================================
-- Drill-down: Cash Flow Statement account journal items
-- ============================================================================
DROP PROCEDURE IF EXISTS public._compute_cash_flow_statement_account_items(JSONB);
DROP PROCEDURE IF EXISTS public._compute_cash_flow_statement_account_items(JSON);
CREATE OR REPLACE PROCEDURE public._compute_cash_flow_statement_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(TRIM(local_result->>'industry_id'), '')::INT;
    v_industry_ids INT[];
    v_from_date DATE;
    v_to_date DATE;
    v_row_key TEXT := COALESCE(NULLIF(TRIM(local_result->>'row_key'), ''),
                               NULLIF(TRIM(local_result->>'drilldown_scope'), ''), 'closing_cash');
    v_account_id INT := NULLIF(TRIM(local_result->>'account_id'), '')::INT;
    v_include_unposted BOOLEAN := COALESCE((local_result->>'include_unposted')::BOOLEAN, FALSE);
    v_items JSONB := '[]'::JSONB;
    v_total NUMERIC(20,4) := 0;
    rec RECORD;
    l RECORD;
    v_amt NUMERIC(20,4);
BEGIN
    IF jsonb_typeof(local_result->'industry_ids') = 'array' THEN
        SELECT ARRAY_AGG(DISTINCT elem::INT) INTO v_industry_ids
        FROM jsonb_array_elements_text(local_result->'industry_ids') AS elem
        WHERE NULLIF(TRIM(elem), '') ~ '^[0-9]+$';
    END IF;
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        IF v_industry_id IS NOT NULL THEN v_industry_ids := ARRAY[v_industry_id]; END IF;
    END IF;
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        SELECT ARRAY_AGG(DISTINCT sub.industry_id) INTO v_industry_ids
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE LOWER(TRIM(status.name)) = 'active' AND sub.mobile_user_id IS NOT NULL;
    END IF;
    IF v_industry_ids IS NULL OR array_length(v_industry_ids, 1) IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'No Industry selected.');
        RETURN;
    END IF;

    BEGIN
        v_from_date := COALESCE(NULLIF(TRIM(local_result->>'from_date'), '')::DATE, DATE_TRUNC('month', CURRENT_DATE)::DATE);
        v_to_date := COALESCE(NULLIF(TRIM(local_result->>'to_date'), '')::DATE, CURRENT_DATE);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Invalid date filter.');
        RETURN;
    END;

    DROP TABLE IF EXISTS tmp_cf_dl_lines;
    CREATE TEMP TABLE tmp_cf_dl_lines ON COMMIT DROP AS
    SELECT aml.id AS move_line_id, aml.move_id, aml.account_id, aa.code AS account_code, aa.name AS account_name,
           COALESCE(at.code,'') AS type_code, COALESCE(at.classification,'') AS classification,
           m.move_date, COALESCE(aml.debit,0)::NUMERIC(20,4) AS debit, COALESCE(aml.credit,0)::NUMERIC(20,4) AS credit,
           ((COALESCE(at.code,'') IN ('asset_cash','asset_bank','asset_cash_equivalent','asset_liquidity')
             OR (COALESCE(at.code,'') = 'asset_current'
                 AND (COALESCE(aa.name,'') ILIKE '%cash%' OR COALESCE(aa.name,'') ILIKE '%bank%' OR COALESCE(aa.name,'') ILIKE '%overdraft%')))
            AND COALESCE(aa.name,'') NOT ILIKE '%restricted%'
            AND COALESCE(aa.name,'') NOT ILIKE '%fixed deposit%'
            AND COALESCE(aa.name,'') NOT ILIKE '%investment%') AS is_cash,
           (COALESCE(at.code,'') IN ('asset_fixed','asset_non_current','asset_intangible')
            OR COALESCE(aa.name,'') ILIKE '%fixed asset%') AS is_fixed
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_account aa ON aa.id = aml.account_id
    LEFT JOIN account_type at ON at.id = aa.account_type_id
    JOIN account_move_state ams ON ams.id = m.state_id
    WHERE m.industry_id = ANY(v_industry_ids)
      AND m.move_date <= v_to_date
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel','cancelled','canceled')
      AND (v_include_unposted OR LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted'));

    IF v_row_key IN ('opening_cash','closing_cash','cash_and_cash_equivalents') THEN
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'move_id', move_id, 'move_line_id', move_line_id, 'account_id', account_id,
                    'account', COALESCE(account_code,'') || ' ' || COALESCE(account_name,''),
                    'date', move_date, 'debit', debit, 'credit', credit,
                    'amount', debit - credit, 'reason', v_row_key) ORDER BY move_date, move_line_id), '[]'::JSONB),
               COALESCE(SUM(debit - credit), 0)
        INTO v_items, v_total
        FROM tmp_cf_dl_lines
        WHERE is_cash
          AND ((v_row_key = 'opening_cash' AND move_date < v_from_date)
               OR (v_row_key <> 'opening_cash' AND move_date <= v_to_date))
          AND (v_account_id IS NULL OR account_id = v_account_id);
    ELSIF v_row_key IN ('change_inventory','change_receivables','change_other_current_assets',
                        'change_payables','change_other_current_liabilities','total_working_capital_changes') THEN
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'move_id', move_id, 'move_line_id', move_line_id, 'account_id', account_id,
                    'account', COALESCE(account_code,'') || ' ' || COALESCE(account_name,''),
                    'date', move_date, 'debit', debit, 'credit', credit,
                    'amount', debit - credit, 'reason', v_row_key) ORDER BY move_date, move_line_id), '[]'::JSONB),
               COALESCE(SUM(debit - credit), 0)
        INTO v_items, v_total
        FROM tmp_cf_dl_lines
        WHERE move_date BETWEEN v_from_date AND v_to_date
          AND (v_account_id IS NULL OR account_id = v_account_id)
          AND ( (v_row_key = 'change_inventory' AND type_code = 'asset_current' AND account_name ILIKE '%inventory%')
             OR (v_row_key = 'change_receivables' AND (type_code = 'asset_receivable' OR account_name ILIKE '%receivable%'))
             OR (v_row_key = 'change_payables' AND (type_code = 'liability_payable' OR account_name ILIKE '%payable%'))
             OR (v_row_key = 'total_working_capital_changes'
                 AND type_code IN ('asset_current','asset_receivable','liability_payable','liability_current')) );
    ELSIF v_row_key LIKE '%fixed%' OR v_row_key IN ('purchase_fixed_assets','sale_fixed_assets',
                                                    'total_investing_activities','purchase_intangibles') THEN
        FOR rec IN
            SELECT x.move_id,
                   SUM(CASE WHEN x.is_cash THEN x.debit - x.credit ELSE 0 END)::NUMERIC(20,4) AS cash_delta,
                   SUM(CASE WHEN NOT x.is_cash THEN ABS(x.debit - x.credit) ELSE 0 END)::NUMERIC(20,4) AS noncash_abs
            FROM tmp_cf_dl_lines x
            WHERE x.move_date BETWEEN v_from_date AND v_to_date
            GROUP BY x.move_id
            HAVING COUNT(*) FILTER (WHERE x.is_cash) > 0
        LOOP
            CONTINUE WHEN rec.noncash_abs = 0;
            FOR l IN SELECT * FROM tmp_cf_dl_lines
                     WHERE move_id = rec.move_id AND NOT is_cash
                       AND move_date BETWEEN v_from_date AND v_to_date AND is_fixed
            LOOP
                v_amt := ROUND(rec.cash_delta * ABS(l.debit - l.credit) / rec.noncash_abs, 4);
                CONTINUE WHEN v_amt = 0;
                CONTINUE WHEN v_account_id IS NOT NULL AND l.account_id <> v_account_id;
                IF (v_row_key = 'sale_fixed_assets' AND v_amt < 0)
                   OR (v_row_key = 'purchase_fixed_assets' AND v_amt > 0)
                   OR (v_row_key = 'purchase_intangibles' AND l.type_code <> 'asset_intangible') THEN
                    CONTINUE;
                END IF;
                v_total := v_total + v_amt;
                v_items := v_items || jsonb_build_array(jsonb_build_object(
                    'move_id', l.move_id, 'move_line_id', l.move_line_id, 'account_id', l.account_id,
                    'account', COALESCE(l.account_code,'') || ' ' || COALESCE(l.account_name,''),
                    'date', l.move_date, 'amount', v_amt,
                    'reason', 'Cash allocated to fixed-asset movement from source document'));
            END LOOP;
        END LOOP;
    ELSE
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'move_id', move_id, 'move_line_id', move_line_id, 'account_id', account_id,
                    'account', COALESCE(account_code,'') || ' ' || COALESCE(account_name,''),
                    'date', move_date, 'debit', debit, 'credit', credit,
                    'amount', debit - credit, 'reason', v_row_key) ORDER BY move_date, move_line_id), '[]'::JSONB),
               COALESCE(SUM(debit - credit), 0)
        INTO v_items, v_total
        FROM tmp_cf_dl_lines
        WHERE move_date BETWEEN v_from_date AND v_to_date
          AND (v_account_id IS NULL OR account_id = v_account_id);
    END IF;

    result := jsonb_build_object(
        'code', 0, 'status', TRUE, 'message', 'Success',
        'data', jsonb_build_object(
            'panel_scope', 'client',
            'row_key', v_row_key,
            'account_id', v_account_id,
            'from_date', v_from_date,
            'to_date', v_to_date,
            'total_balance', ROUND(v_total,4),
            'items', COALESCE(v_items, '[]'::JSONB)
        )
    )::JSON;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_client_cash_flow_statement_account_items(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_cash_flow_statement_account_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_cash_flow_statement_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := v_payload || jsonb_build_object('panel_scope', 'client');
    result := v_payload::JSON;
    CALL public._compute_cash_flow_statement_account_items(result);
END;
$BODY$;
