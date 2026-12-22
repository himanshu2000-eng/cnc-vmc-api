-- ============================================================================
-- Shared Profit and Loss (Income Statement) Stored Procedures (Odoo 20 Hierarchy)
-- ============================================================================

DROP PROCEDURE IF EXISTS public._compute_profit_and_loss_report(JSONB);
DROP PROCEDURE IF EXISTS public._compute_profit_and_loss_report(JSON);
CREATE OR REPLACE PROCEDURE public._compute_profit_and_loss_report(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(TRIM(local_result->>'industry_id'), '')::INT;
    v_industry_ids INT[] := COALESCE((
        SELECT ARRAY_AGG(DISTINCT elem::INT)
        FROM jsonb_array_elements_text(
            CASE WHEN jsonb_typeof(local_result->'industry_ids') = 'array'
                 THEN local_result->'industry_ids' ELSE '[]'::JSONB END
        ) AS elem
        WHERE NULLIF(TRIM(elem), '') ~ '^[0-9]+$' AND elem::INT > 0
    ), ARRAY[]::INT[]);
    v_panel_scope TEXT := LOWER(TRIM(COALESCE(
        NULLIF(local_result->>'panel_scope', ''),
        CASE WHEN v_industry_id IS NOT NULL OR COALESCE(array_length(v_industry_ids, 1), 0) > 0 THEN 'client' ELSE 'admin' END
    )));
    v_customer_id INT := NULL;
    v_from_date DATE;
    v_to_date DATE;
    v_default_fy_start DATE;
    v_include_unposted BOOLEAN := FALSE;
    v_hide_zero_lines BOOLEAN := FALSE;
    v_comp_json JSONB;
    v_comp_elem JSONB;
    v_froms DATE[] := ARRAY[]::DATE[];
    v_tos DATE[] := ARRAY[]::DATE[];
    v_labels TEXT[] := ARRAY[]::TEXT[];
    v_c_from DATE;
    v_c_to DATE;
    v_c_label TEXT;
    v_num_periods INT := 0;
    v_min_from DATE;
    v_max_to DATE;
    v_unposted_count INT := 0;
    v_unbalanced_count INT := 0;
    v_columns JSONB := '[]'::JSONB;
    v_rows JSONB := '[]'::JSONB;
    v_idx INT;

    -- Period value arrays indexed 1..N
    v_revenue NUMERIC[] := ARRAY[]::NUMERIC[];
    v_cost_of_sales NUMERIC[] := ARRAY[]::NUMERIC[];
    v_gross_profit NUMERIC[] := ARRAY[]::NUMERIC[];
    v_expense NUMERIC[] := ARRAY[]::NUMERIC[];
    v_depreciation NUMERIC[] := ARRAY[]::NUMERIC[];
    v_ebitda NUMERIC[] := ARRAY[]::NUMERIC[];
    v_operating_profit NUMERIC[] := ARRAY[]::NUMERIC[];
    v_finance_cost NUMERIC[] := ARRAY[]::NUMERIC[];
    v_other_income NUMERIC[] := ARRAY[]::NUMERIC[];
    v_other_expense NUMERIC[] := ARRAY[]::NUMERIC[];
    v_net_other_income NUMERIC[] := ARRAY[]::NUMERIC[];
    v_net_income NUMERIC[] := ARRAY[]::NUMERIC[];
    v_income_tax NUMERIC[] := ARRAY[]::NUMERIC[];
    v_pbt NUMERIC[] := ARRAY[]::NUMERIC[];
    v_pat NUMERIC[] := ARRAY[]::NUMERIC[];

    -- Account breakdown JSONB arrays
    v_revenue_accts JSONB := '[]'::JSONB;
    v_cos_accts JSONB := '[]'::JSONB;
    v_expense_accts JSONB := '[]'::JSONB;
    v_dep_accts JSONB := '[]'::JSONB;
    v_finance_accts JSONB := '[]'::JSONB;
    v_other_inc_accts JSONB := '[]'::JSONB;
    v_other_exp_accts JSONB := '[]'::JSONB;
    v_income_tax_accts JSONB := '[]'::JSONB;
BEGIN

    -- Normalise the industry selection: accept industry_ids array or legacy singular id.
    IF COALESCE(array_length(v_industry_ids, 1), 0) = 0 AND v_industry_id IS NOT NULL AND v_industry_id > 0 THEN
        v_industry_ids := ARRAY[v_industry_id];
    ELSIF COALESCE(array_length(v_industry_ids, 1), 0) > 0 THEN
        v_industry_id := v_industry_ids[1];
    END IF;
    IF v_panel_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Invalid panel_scope.');
        RETURN;
    END IF;

    IF v_panel_scope = 'client' THEN
        IF COALESCE(array_length(v_industry_ids, 1), 0) = 0 THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Fuel station ID is required.');
            RETURN;
        END IF;

        SELECT sub.mobile_user_id
        INTO v_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = ANY(v_industry_ids)
          AND LOWER(TRIM(status.name)) = 'active'
          AND sub.mobile_user_id IS NOT NULL
        ORDER BY sub.id DESC
        LIMIT 1;
    ELSE
        v_industry_id := NULL;
        v_industry_ids := ARRAY[]::INT[];
    END IF;

    IF local_result ? 'include_unposted' AND jsonb_typeof(local_result->'include_unposted') <> 'boolean' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'include_unposted must be a boolean.');
        RETURN;
    END IF;
    v_include_unposted := COALESCE((local_result->>'include_unposted')::BOOLEAN, FALSE);

    IF local_result ? 'hide_zero_lines' AND jsonb_typeof(local_result->'hide_zero_lines') <> 'boolean' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'hide_zero_lines must be a boolean.');
        RETURN;
    END IF;
    v_hide_zero_lines := COALESCE((local_result->>'hide_zero_lines')::BOOLEAN, FALSE);

    -- 1. Parse primary from_date & to_date (default: current Indian FY Apr 1 -> today)
    BEGIN
        v_to_date := COALESCE(NULLIF(TRIM(local_result->>'to_date'), '')::DATE, CURRENT_DATE);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'to_date must be a valid YYYY-MM-DD date.');
        RETURN;
    END;

    IF EXTRACT(MONTH FROM v_to_date)::INT >= 4 THEN
        v_default_fy_start := MAKE_DATE(EXTRACT(YEAR FROM v_to_date)::INT, 4, 1);
    ELSE
        v_default_fy_start := MAKE_DATE(EXTRACT(YEAR FROM v_to_date)::INT - 1, 4, 1);
    END IF;

    BEGIN
        v_from_date := COALESCE(NULLIF(TRIM(local_result->>'from_date'), '')::DATE, v_default_fy_start);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'from_date must be a valid YYYY-MM-DD date.');
        RETURN;
    END;

    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'from_date cannot be after to_date.');
        RETURN;
    END IF;

    v_froms := ARRAY[v_from_date];
    v_tos := ARRAY[v_to_date];
    v_labels := ARRAY[TO_CHAR(v_from_date, 'DD/MM/YYYY') || ' – ' || TO_CHAR(v_to_date, 'DD/MM/YYYY')];

    -- Parse up to 5 optional comparison date ranges
    v_comp_json := NULLIF(local_result->'comparison_periods', 'null'::JSONB);
    IF v_comp_json IS NOT NULL THEN
        IF jsonb_typeof(v_comp_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'comparison_periods must be an array.');
            RETURN;
        END IF;
        IF jsonb_array_length(v_comp_json) > 5 THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A maximum of 5 comparison periods is supported.');
            RETURN;
        END IF;

        FOR v_comp_elem IN SELECT jsonb_array_elements(v_comp_json)
        LOOP
            IF jsonb_typeof(v_comp_elem) <> 'object' THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Each comparison period must be an object with from_date and to_date.');
                RETURN;
            END IF;

            BEGIN
                v_c_from := NULLIF(TRIM(v_comp_elem->>'from_date'), '')::DATE;
                v_c_to := NULLIF(TRIM(v_comp_elem->>'to_date'), '')::DATE;
            EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Comparison period dates must use YYYY-MM-DD format.');
                RETURN;
            END;

            IF v_c_from IS NULL OR v_c_to IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Each comparison period requires both from_date and to_date.');
                RETURN;
            END IF;

            IF v_c_from > v_c_to THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Comparison period from_date cannot be after to_date.');
                RETURN;
            END IF;

            v_c_label := COALESCE(
                NULLIF(TRIM(v_comp_elem->>'label'), ''),
                TO_CHAR(v_c_from, 'DD/MM/YYYY') || ' – ' || TO_CHAR(v_c_to, 'DD/MM/YYYY')
            );

            v_froms := array_append(v_froms, v_c_from);
            v_tos := array_append(v_tos, v_c_to);
            v_labels := array_append(v_labels, v_c_label);
        END LOOP;
    END IF;

    v_num_periods := array_length(v_froms, 1);
    SELECT MIN(d) INTO v_min_from FROM unnest(v_froms) AS d;
    SELECT MAX(d) INTO v_max_to FROM unnest(v_tos) AS d;

    FOR v_idx IN 1..v_num_periods
    LOOP
        v_columns := v_columns || jsonb_build_object(
            'key', 'p' || (v_idx - 1)::TEXT,
            'from_date', TO_CHAR(v_froms[v_idx], 'YYYY-MM-DD'),
            'to_date', TO_CHAR(v_tos[v_idx], 'YYYY-MM-DD'),
            'label', v_labels[v_idx],
            'is_primary', (v_idx = 1)
        );
    END LOOP;

    -- 2. Count draft (unposted) entries within any displayed period and unbalanced posted moves in range
    SELECT COUNT(DISTINCT m.id)::INT
    INTO v_unposted_count
    FROM account_move m
    JOIN account_move_state ams ON ams.id = m.state_id
    WHERE (
          (v_panel_scope = 'admin' AND m.industry_id IS NULL)
          OR (v_panel_scope = 'client' AND m.industry_id = ANY(v_industry_ids))
      )
      AND m.move_date IS NOT NULL
      AND EXISTS (
          SELECT 1
          FROM generate_subscripts(v_froms, 1) idx
          WHERE m.move_date >= v_froms[idx] AND m.move_date <= v_tos[idx]
      )
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) = 'draft'
      AND EXISTS (
          SELECT 1 FROM account_move_line aml
          WHERE aml.move_id = m.id
            AND (COALESCE(aml.debit, 0) <> 0 OR COALESCE(aml.credit, 0) <> 0)
      )
      AND NOT EXISTS (
          SELECT 1
          FROM account_payment ap
          LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
          WHERE ap.move_id = m.id
            AND (
                LOWER(TRIM(COALESCE(ap.state, ''))) IN ('cancel', 'cancelled', 'canceled')
                OR LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) IN ('cancel', 'cancelled', 'canceled')
            )
      );

    SELECT COUNT(*)::INT
    INTO v_unbalanced_count
    FROM (
        SELECT m.id
        FROM account_move m
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN account_move_line aml ON aml.move_id = m.id
        WHERE (
              (v_panel_scope = 'admin' AND m.industry_id IS NULL)
              OR (v_panel_scope = 'client' AND m.industry_id = ANY(v_industry_ids))
          )
          AND m.move_date IS NOT NULL
          AND EXISTS (
              SELECT 1
              FROM generate_subscripts(v_froms, 1) idx
              WHERE m.move_date >= v_froms[idx] AND m.move_date <= v_tos[idx]
          )
          AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted')
          AND NOT EXISTS (
              SELECT 1
              FROM account_payment ap
              LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
              WHERE ap.move_id = m.id
                AND (
                    LOWER(TRIM(COALESCE(ap.state, ''))) IN ('cancel', 'cancelled', 'canceled')
                    OR LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) IN ('cancel', 'cancelled', 'canceled')
                )
          )
        GROUP BY m.id
        HAVING ABS(SUM(COALESCE(aml.debit, 0)) - SUM(COALESCE(aml.credit, 0))) > 0.01
            OR COUNT(*) FILTER (WHERE aml.account_id IS NULL AND (COALESCE(aml.debit, 0) <> 0 OR COALESCE(aml.credit, 0) <> 0)) > 0
    ) unbalanced_moves;

    -- 3. Materialize eligible P&L journal lines across [v_min_from, v_max_to]
    DROP TABLE IF EXISTS tmp_pnl_lines;
    CREATE TEMP TABLE tmp_pnl_lines ON COMMIT DROP AS
    SELECT
        aml.account_id,
        aa.code AS account_code,
        aa.name AS account_name,
        at.code AS type_code,
        at.classification,
        m.move_date,
        COALESCE(aml.debit, 0)::NUMERIC(16, 4) AS debit,
        COALESCE(aml.credit, 0)::NUMERIC(16, 4) AS credit
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    JOIN account_move_state ams ON ams.id = m.state_id
    JOIN account_account aa ON aa.id = aml.account_id
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE (
          (v_panel_scope = 'admin' AND m.industry_id IS NULL)
          OR (v_panel_scope = 'client' AND m.industry_id = ANY(v_industry_ids))
      )
      AND m.move_date IS NOT NULL
      AND m.move_date >= v_min_from
      AND m.move_date <= v_max_to
      AND at.code IN ('income', 'income_other', 'expense_direct_cost', 'expense', 'expense_depreciation', 'expense_other', 'expense_income_tax', 'expense_finance_cost')
      AND (COALESCE(aml.debit, 0) <> 0 OR COALESCE(aml.credit, 0) <> 0)
      AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
      AND (
          LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted')
          OR (v_include_unposted AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) = 'draft')
      )
      AND NOT EXISTS (
          SELECT 1
          FROM account_payment ap
          LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
          WHERE ap.move_id = m.id
            AND (
                LOWER(TRIM(COALESCE(ap.state, ''))) IN ('cancel', 'cancelled', 'canceled')
                OR LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) IN ('cancel', 'cancelled', 'canceled')
            )
      );

    -- Build active P&L accounts + any P&L account referenced in tmp_pnl_lines
    DROP TABLE IF EXISTS tmp_pnl_accounts;
    CREATE TEMP TABLE tmp_pnl_accounts ON COMMIT DROP AS
    SELECT DISTINCT
        aa.id AS account_id,
        aa.code AS account_code,
        aa.name AS account_name,
        at.code AS type_code,
        at.classification
    FROM account_account aa
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE (
        COALESCE(aa.is_template, FALSE) = FALSE
        AND COALESCE(aa.is_active, TRUE) = TRUE
        AND at.code IN ('income', 'income_other', 'expense_direct_cost', 'expense', 'expense_depreciation', 'expense_other', 'expense_income_tax', 'expense_finance_cost')
        AND (
            (v_panel_scope = 'admin' AND aa.industry_id IS NULL AND aa.customer_id IS NULL)
            OR (
                v_panel_scope = 'client'
                AND (
                    (v_customer_id IS NOT NULL AND aa.customer_id = v_customer_id)
                    OR aa.industry_id = ANY(v_industry_ids)
                )
            )
        )
    ) OR aa.id IN (SELECT DISTINCT account_id FROM tmp_pnl_lines);

    -- 4. Compute per-period account balances
    DROP TABLE IF EXISTS tmp_pnl_acct_vals;
    CREATE TEMP TABLE tmp_pnl_acct_vals (
        account_id INT,
        account_code VARCHAR,
        account_name VARCHAR,
        type_code VARCHAR,
        classification VARCHAR,
        col_idx INT,
        balance NUMERIC(14, 2)
    ) ON COMMIT DROP;

    FOR v_idx IN 1..v_num_periods
    LOOP
        v_c_from := v_froms[v_idx];
        v_c_to := v_tos[v_idx];

        INSERT INTO tmp_pnl_acct_vals (account_id, account_code, account_name, type_code, classification, col_idx, balance)
        SELECT
            a.account_id,
            a.account_code,
            a.account_name,
            a.type_code,
            a.classification,
            v_idx,
            ROUND(COALESCE(SUM(
                CASE
                    WHEN a.classification = 'income' THEN l.credit - l.debit
                    ELSE l.debit - l.credit
                END
            ), 0)::NUMERIC, 2) AS balance
        FROM tmp_pnl_accounts a
        LEFT JOIN tmp_pnl_lines l
          ON l.account_id = a.account_id
         AND l.move_date >= v_c_from
         AND l.move_date <= v_c_to
        GROUP BY a.account_id, a.account_code, a.account_name, a.type_code, a.classification;
    END LOOP;

    -- 5. Compute group totals & Odoo 20 subtotals per period
    FOR v_idx IN 1..v_num_periods
    LOOP
        DECLARE
            v_rev NUMERIC(14, 2) := 0;
            v_cos NUMERIC(14, 2) := 0;
            v_gp NUMERIC(14, 2) := 0;
            v_exp NUMERIC(14, 2) := 0;
            v_dep NUMERIC(14, 2) := 0;
            v_ebitda_val NUMERIC(14, 2) := 0;
            v_op NUMERIC(14, 2) := 0;
            v_oinc NUMERIC(14, 2) := 0;
            v_oexp NUMERIC(14, 2) := 0;
            v_noinc NUMERIC(14, 2) := 0;
            v_fin NUMERIC(14, 2) := 0;
            v_tax NUMERIC(14, 2) := 0;
            v_pbt_val NUMERIC(14, 2) := 0;
            v_pat_val NUMERIC(14, 2) := 0;
        BEGIN
            SELECT
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'income'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'expense_direct_cost'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'expense'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'expense_depreciation'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'income_other'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'expense_other'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'expense_income_tax'), 0),
                COALESCE(SUM(balance) FILTER (WHERE type_code = 'expense_finance_cost'), 0)
            INTO v_rev, v_cos, v_exp, v_dep, v_oinc, v_oexp, v_tax, v_fin
            FROM tmp_pnl_acct_vals
            WHERE col_idx = v_idx;

            -- EBITDA is before depreciation & amortization; finance costs and tax are
            -- never part of the operating result. Each balance is deducted exactly once.
            v_gp := v_rev - v_cos;
            v_ebitda_val := v_gp - v_exp;
            v_op := v_ebitda_val - v_dep;
            v_noinc := v_oinc - v_oexp;
            v_pbt_val := v_op + v_noinc - v_fin;
            v_pat_val := v_pbt_val - v_tax;

            v_revenue := array_append(v_revenue, v_rev);
            v_cost_of_sales := array_append(v_cost_of_sales, v_cos);
            v_gross_profit := array_append(v_gross_profit, v_gp);
            v_expense := array_append(v_expense, v_exp);
            v_depreciation := array_append(v_depreciation, v_dep);
            v_ebitda := array_append(v_ebitda, v_ebitda_val);
            v_operating_profit := array_append(v_operating_profit, v_op);
            v_finance_cost := array_append(v_finance_cost, v_fin);
            v_other_income := array_append(v_other_income, v_oinc);
            v_other_expense := array_append(v_other_expense, v_oexp);
            v_net_other_income := array_append(v_net_other_income, v_noinc);
            v_net_income := array_append(v_net_income, v_pbt_val);
            v_income_tax := array_append(v_income_tax, v_tax);
            v_pbt := array_append(v_pbt, v_pbt_val);
            v_pat := array_append(v_pat, v_pat_val);
        END;
    END LOOP;

    -- 6. Build expandable per-account child arrays
    DROP TABLE IF EXISTS tmp_pnl_acct_json;
    CREATE TEMP TABLE tmp_pnl_acct_json ON COMMIT DROP AS
    SELECT
        account_id,
        account_code,
        account_name,
        type_code,
        jsonb_agg(balance ORDER BY col_idx) AS vals,
        BOOL_OR(ABS(balance) > 0.001) AS has_nonzero
    FROM tmp_pnl_acct_vals
    GROUP BY account_id, account_code, account_name, type_code;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_revenue_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'income' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_cos_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'expense_direct_cost' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_expense_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'expense' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_dep_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'expense_depreciation' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_finance_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'expense_finance_cost' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_other_inc_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'income_other' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_other_exp_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'expense_other' AND (NOT v_hide_zero_lines OR has_nonzero);

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'account_id', account_id,
            'code', account_code,
            'name', account_name,
            'values', vals
        ) ORDER BY account_code, account_id
    ), '[]'::JSONB)
    INTO v_income_tax_accts
    FROM tmp_pnl_acct_json
    WHERE type_code = 'expense_income_tax' AND (NOT v_hide_zero_lines OR has_nonzero);

    -- 7. Assemble the Profit & Loss hierarchy in accounting order.
    v_rows := jsonb_build_array(
        jsonb_build_object('key', 'revenue', 'label', 'Revenue', 'row_type', 'account_group', 'level', 0, 'values', to_jsonb(v_revenue), 'accounts', v_revenue_accts),
        jsonb_build_object('key', 'cost_of_sales', 'label', 'Cost of Sales', 'row_type', 'account_group', 'level', 1, 'values', to_jsonb(v_cost_of_sales), 'accounts', v_cos_accts),
        jsonb_build_object('key', 'gross_profit', 'label', 'Gross Profit', 'row_type', 'subtotal', 'level', 0, 'values', to_jsonb(v_gross_profit), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'operating_expenses', 'label', 'Operating Expenses', 'row_type', 'account_group', 'level', 0, 'values', to_jsonb(v_expense), 'accounts', v_expense_accts),
        jsonb_build_object('key', 'ebitda', 'label', 'EBITDA', 'row_type', 'subtotal', 'level', 0, 'values', to_jsonb(v_ebitda), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'depreciation_amortization', 'label', 'Depreciation & Amortization', 'row_type', 'account_group', 'level', 1, 'values', to_jsonb(v_depreciation), 'accounts', v_dep_accts),
        jsonb_build_object('key', 'operating_profit', 'label', 'Operating Profit', 'row_type', 'subtotal', 'level', 0, 'values', to_jsonb(v_operating_profit), 'accounts', '[]'::JSONB)
    );

    -- Finance costs are only rendered when the chart of accounts actually defines
    -- finance cost accounts; they are excluded from EBITDA and operating profit.
    IF jsonb_array_length(v_finance_accts) > 0 THEN
        v_rows := v_rows || jsonb_build_array(
            jsonb_build_object('key', 'finance_costs', 'label', 'Finance Costs', 'row_type', 'account_group', 'level', 1, 'values', to_jsonb(v_finance_cost), 'accounts', v_finance_accts)
        );
    END IF;

    v_rows := v_rows || jsonb_build_array(
        jsonb_build_object('key', 'other_income', 'label', 'Other Income', 'row_type', 'account_group', 'level', 1, 'values', to_jsonb(v_other_income), 'accounts', v_other_inc_accts),
        jsonb_build_object('key', 'other_expense', 'label', 'Other Expenses', 'row_type', 'account_group', 'level', 1, 'values', to_jsonb(v_other_expense), 'accounts', v_other_exp_accts),
        jsonb_build_object('key', 'net_other_income', 'label', 'Net Other Income / (Expense)', 'row_type', 'subtotal', 'level', 0, 'values', to_jsonb(v_net_other_income), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'profit_before_tax', 'label', 'Profit Before Tax (PBT)', 'row_type', 'subtotal', 'level', 0, 'values', to_jsonb(v_pbt), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'income_tax', 'label', 'Income Tax Expense', 'row_type', 'account_group', 'level', 1, 'values', to_jsonb(v_income_tax), 'accounts', v_income_tax_accts),
        jsonb_build_object('key', 'profit_after_tax', 'label', 'Profit After Tax (PAT)', 'row_type', 'grand_total', 'level', 0, 'values', to_jsonb(v_pat), 'accounts', '[]'::JSONB)
    );

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'data', jsonb_build_object(
            'from_date', TO_CHAR(v_from_date, 'YYYY-MM-DD'),
            'to_date', TO_CHAR(v_to_date, 'YYYY-MM-DD'),
            'include_unposted', v_include_unposted,
            'hide_zero_lines', v_hide_zero_lines,
            'has_unposted_entries', (v_unposted_count > 0),
            'unposted_entries_count', v_unposted_count,
            'unbalanced_moves_count', v_unbalanced_count,
            'columns', v_columns,
            'rows', v_rows
        )
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_client_profit_and_loss(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_profit_and_loss(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_profit_and_loss(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := v_payload || jsonb_build_object('panel_scope', 'client');
    result := v_payload::JSON;
    CALL public._compute_profit_and_loss_report(result);
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_admin_profit_and_loss(JSONB);
DROP PROCEDURE IF EXISTS public.get_admin_profit_and_loss(JSON);
CREATE OR REPLACE PROCEDURE public.get_admin_profit_and_loss(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := (v_payload - 'industry_id' - 'industry_ids') || jsonb_build_object('panel_scope', 'admin');
    result := v_payload::JSON;
    CALL public._compute_profit_and_loss_report(result);
END;
$BODY$;


-- ============================================================================
-- Drill-down: P&L Account Journal Items within [from_date, to_date]
-- ============================================================================
DROP PROCEDURE IF EXISTS public._compute_profit_and_loss_account_items(JSONB);
DROP PROCEDURE IF EXISTS public._compute_profit_and_loss_account_items(JSON);
CREATE OR REPLACE PROCEDURE public._compute_profit_and_loss_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_industry_id INT := NULLIF(TRIM(local_result->>'industry_id'), '')::INT;
    v_industry_ids INT[] := COALESCE((
        SELECT ARRAY_AGG(DISTINCT elem::INT)
        FROM jsonb_array_elements_text(
            CASE WHEN jsonb_typeof(local_result->'industry_ids') = 'array'
                 THEN local_result->'industry_ids' ELSE '[]'::JSONB END
        ) AS elem
        WHERE NULLIF(TRIM(elem), '') ~ '^[0-9]+$' AND elem::INT > 0
    ), ARRAY[]::INT[]);
    v_panel_scope TEXT := LOWER(TRIM(COALESCE(
        NULLIF(local_result->>'panel_scope', ''),
        CASE WHEN v_industry_id IS NOT NULL OR COALESCE(array_length(v_industry_ids, 1), 0) > 0 THEN 'client' ELSE 'admin' END
    )));
    v_account_id INT := NULLIF(TRIM(local_result->>'account_id'), '')::INT;
    v_from_date DATE;
    v_to_date DATE;
    v_default_fy_start DATE;
    v_include_unposted BOOLEAN := COALESCE((local_result->>'include_unposted')::BOOLEAN, FALSE);
    v_limit INT := LEAST(GREATEST(COALESCE(NULLIF(TRIM(local_result->>'limit'), '')::INT, 200), 1), 1000);
    v_offset INT := GREATEST(COALESCE(NULLIF(TRIM(local_result->>'offset'), '')::INT, 0), 0);
    v_acct_info JSONB := NULL;
    v_items JSONB := '[]'::JSONB;
    v_total_records INT := 0;
    v_total_debit NUMERIC(14, 2) := 0;
    v_total_credit NUMERIC(14, 2) := 0;
    v_total_balance NUMERIC(14, 2) := 0;
BEGIN

    -- Normalise the industry selection: accept industry_ids array or legacy singular id.
    IF COALESCE(array_length(v_industry_ids, 1), 0) = 0 AND v_industry_id IS NOT NULL AND v_industry_id > 0 THEN
        v_industry_ids := ARRAY[v_industry_id];
    ELSIF COALESCE(array_length(v_industry_ids, 1), 0) > 0 THEN
        v_industry_id := v_industry_ids[1];
    END IF;
    IF v_panel_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Invalid panel_scope.');
        RETURN;
    END IF;

    IF v_panel_scope = 'client' AND (COALESCE(array_length(v_industry_ids, 1), 0) = 0) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    IF v_panel_scope = 'admin' THEN
        v_industry_id := NULL;
        v_industry_ids := ARRAY[]::INT[];
    END IF;

    IF v_account_id IS NULL OR v_account_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_id is required.');
        RETURN;
    END IF;

    BEGIN
        v_to_date := COALESCE(NULLIF(TRIM(local_result->>'to_date'), '')::DATE, CURRENT_DATE);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'to_date must be a valid YYYY-MM-DD date.');
        RETURN;
    END;

    IF EXTRACT(MONTH FROM v_to_date)::INT >= 4 THEN
        v_default_fy_start := MAKE_DATE(EXTRACT(YEAR FROM v_to_date)::INT, 4, 1);
    ELSE
        v_default_fy_start := MAKE_DATE(EXTRACT(YEAR FROM v_to_date)::INT - 1, 4, 1);
    END IF;

    BEGIN
        v_from_date := COALESCE(NULLIF(TRIM(local_result->>'from_date'), '')::DATE, v_default_fy_start);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'from_date must be a valid YYYY-MM-DD date.');
        RETURN;
    END;

    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'from_date cannot be after to_date.');
        RETURN;
    END IF;

    SELECT jsonb_build_object(
        'account_id', aa.id,
        'code', aa.code,
        'name', aa.name,
        'type_code', at.code,
        'type_name', at.name,
        'classification', at.classification
    )
    INTO v_acct_info
    FROM account_account aa
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE aa.id = v_account_id;

    IF v_acct_info IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Account not found.');
        RETURN;
    END IF;

    WITH scoped_lines AS (
        SELECT
            aml.id AS line_id,
            m.id AS move_id,
            m.name AS move_name,
            m.ref AS move_ref,
            m.move_date,
            COALESCE(amt.name, 'Entry') AS move_type,
            COALESCE(ams.name, 'Draft') AS move_state,
            aml.mobile_user_id AS partner_id,
            mu.name AS partner_name,
            aa.code AS account_code,
            aa.name AS account_name,
            COALESCE(NULLIF(TRIM(aml.name), ''), NULLIF(TRIM(m.ref), ''), amt.name, 'Journal Item') AS label,
            ROUND(COALESCE(aml.debit, 0)::NUMERIC, 2) AS debit,
            ROUND(COALESCE(aml.credit, 0)::NUMERIC, 2) AS credit,
            CASE
                WHEN at.classification = 'income' THEN ROUND((COALESCE(aml.credit, 0) - COALESCE(aml.debit, 0))::NUMERIC, 2)
                ELSE ROUND((COALESCE(aml.debit, 0) - COALESCE(aml.credit, 0))::NUMERIC, 2)
            END AS signed_amount
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        LEFT JOIN mobile_users mu ON mu.id = COALESCE(aml.mobile_user_id, m.mobile_user_id)
        WHERE (
              (v_panel_scope = 'admin' AND m.industry_id IS NULL)
              OR (v_panel_scope = 'client' AND m.industry_id = ANY(v_industry_ids))
          )
          AND aml.account_id = v_account_id
          AND m.move_date IS NOT NULL
          AND m.move_date >= v_from_date
          AND m.move_date <= v_to_date
          AND (COALESCE(aml.debit, 0) <> 0 OR COALESCE(aml.credit, 0) <> 0)
          AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
          AND (
              LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted')
              OR (v_include_unposted AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) = 'draft')
          )
          AND NOT EXISTS (
              SELECT 1
              FROM account_payment ap
              LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
              WHERE ap.move_id = m.id
                AND (
                    LOWER(TRIM(COALESCE(ap.state, ''))) IN ('cancel', 'cancelled', 'canceled')
                    OR LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) IN ('cancel', 'cancelled', 'canceled')
                )
          )
    ),
    numbered AS (
        SELECT
            *,
            SUM(signed_amount) OVER (ORDER BY move_date ASC, move_id ASC, line_id ASC) AS running_balance
        FROM scoped_lines
    )
    SELECT
        COUNT(*)::INT,
        ROUND(COALESCE(SUM(debit), 0)::NUMERIC, 2),
        ROUND(COALESCE(SUM(credit), 0)::NUMERIC, 2),
        ROUND(COALESCE(SUM(signed_amount), 0)::NUMERIC, 2)
    INTO v_total_records, v_total_debit, v_total_credit, v_total_balance
    FROM numbered;

    WITH scoped_lines AS (
        SELECT
            aml.id AS line_id,
            m.id AS move_id,
            m.name AS move_name,
            m.ref AS move_ref,
            m.move_date,
            COALESCE(amt.name, 'Entry') AS move_type,
            COALESCE(ams.name, 'Draft') AS move_state,
            aml.mobile_user_id AS partner_id,
            mu.name AS partner_name,
            aa.code AS account_code,
            aa.name AS account_name,
            COALESCE(NULLIF(TRIM(aml.name), ''), NULLIF(TRIM(m.ref), ''), amt.name, 'Journal Item') AS label,
            ROUND(COALESCE(aml.debit, 0)::NUMERIC, 2) AS debit,
            ROUND(COALESCE(aml.credit, 0)::NUMERIC, 2) AS credit,
            CASE
                WHEN at.classification = 'income' THEN ROUND((COALESCE(aml.credit, 0) - COALESCE(aml.debit, 0))::NUMERIC, 2)
                ELSE ROUND((COALESCE(aml.debit, 0) - COALESCE(aml.credit, 0))::NUMERIC, 2)
            END AS signed_amount
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        LEFT JOIN mobile_users mu ON mu.id = COALESCE(aml.mobile_user_id, m.mobile_user_id)
        WHERE (
              (v_panel_scope = 'admin' AND m.industry_id IS NULL)
              OR (v_panel_scope = 'client' AND m.industry_id = ANY(v_industry_ids))
          )
          AND aml.account_id = v_account_id
          AND m.move_date IS NOT NULL
          AND m.move_date >= v_from_date
          AND m.move_date <= v_to_date
          AND (COALESCE(aml.debit, 0) <> 0 OR COALESCE(aml.credit, 0) <> 0)
          AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) NOT IN ('cancel', 'cancelled', 'canceled')
          AND (
              LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) IN ('confirmed', 'posted')
              OR (v_include_unposted AND LOWER(TRIM(COALESCE(ams.code, ams.name, ''))) = 'draft')
          )
          AND NOT EXISTS (
              SELECT 1
              FROM account_payment ap
              LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
              WHERE ap.move_id = m.id
                AND (
                    LOWER(TRIM(COALESCE(ap.state, ''))) IN ('cancel', 'cancelled', 'canceled')
                    OR LOWER(TRIM(COALESCE(aps.code, aps.name, ''))) IN ('cancel', 'cancelled', 'canceled')
                )
          )
    ),
    numbered AS (
        SELECT
            *,
            SUM(signed_amount) OVER (ORDER BY move_date ASC, move_id ASC, line_id ASC) AS running_balance
        FROM scoped_lines
    ),
    paged AS (
        SELECT *
        FROM numbered
        ORDER BY move_date DESC, move_id DESC, line_id DESC
        LIMIT v_limit OFFSET v_offset
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'line_id', line_id,
            'move_id', move_id,
            'move_name', move_name,
            'move_ref', move_ref,
            'move_date', TO_CHAR(move_date, 'YYYY-MM-DD'),
            'move_type', move_type,
            'move_state', move_state,
            'partner_id', partner_id,
            'partner_name', partner_name,
            'account_code', account_code,
            'account_name', account_name,
            'label', label,
            'debit', debit,
            'credit', credit,
            'signed_amount', signed_amount,
            'running_balance', running_balance
        )
    ), '[]'::JSONB)
    INTO v_items
    FROM paged;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'data', jsonb_build_object(
            'from_date', TO_CHAR(v_from_date, 'YYYY-MM-DD'),
            'to_date', TO_CHAR(v_to_date, 'YYYY-MM-DD'),
            'include_unposted', v_include_unposted,
            'account', v_acct_info,
            'total_records', v_total_records,
            'total_debit', v_total_debit,
            'total_credit', v_total_credit,
            'total_balance', v_total_balance,
            'items', v_items
        )
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_client_profit_and_loss_account_items(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_profit_and_loss_account_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_profit_and_loss_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := v_payload || jsonb_build_object('panel_scope', 'client');
    result := v_payload::JSON;
    CALL public._compute_profit_and_loss_account_items(result);
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_admin_profit_and_loss_account_items(JSONB);
DROP PROCEDURE IF EXISTS public.get_admin_profit_and_loss_account_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_admin_profit_and_loss_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := (v_payload - 'industry_id' - 'industry_ids') || jsonb_build_object('panel_scope', 'admin');
    result := v_payload::JSON;
    CALL public._compute_profit_and_loss_account_items(result);
END;
$BODY$;
