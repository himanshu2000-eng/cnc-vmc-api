-- ============================================================================
-- Shared Balance Sheet Report Engine (Admin & Client)
-- ----------------------------------------------------------------------------
-- Classification is 100% metadata driven:
--     account_type.code  +  account_account.report_group
--         ->  account_report_group.report_key / report_side
-- No account code or account name is ever matched inside report logic.
-- Accounts that cannot be mapped are returned in `unmapped_accounts[]`
-- (with `has_unmapped_accounts` + `warnings[]`) instead of being dropped.
-- Signs: report_side 'asset' = SUM(debit-credit), 'liability'/'equity' =
-- SUM(credit-debit). Negatives (negative cash, contra-asset depreciation)
-- are preserved - there is no ABS() anywhere in this file.
-- ============================================================================

DROP PROCEDURE IF EXISTS public._compute_balance_sheet_report(JSONB);
DROP PROCEDURE IF EXISTS public._compute_balance_sheet_report(JSON);
CREATE OR REPLACE PROCEDURE public._compute_balance_sheet_report(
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
        CASE WHEN v_industry_id IS NOT NULL OR COALESCE(array_length(v_industry_ids, 1), 0) > 0
             THEN 'client' ELSE 'admin' END
    )));
    v_customer_id INT := NULL;
    v_include_unposted BOOLEAN := FALSE;
    v_hide_zero_lines BOOLEAN := FALSE;
    v_fy_start_month INT := 1;
    v_as_of_date DATE;
    v_dates DATE[] := ARRAY[]::DATE[];
    v_fy_starts DATE[] := ARRAY[]::DATE[];
    v_d DATE;
    v_d_str TEXT;
    v_idx INT;
    v_num_dates INT := 0;
    v_max_date DATE;
    v_comp_dates_json JSONB;

    v_unposted_count INT := 0;
    v_unbalanced_count INT := 0;

    v_columns JSONB := '[]'::JSONB;
    v_balances_check JSONB := '[]'::JSONB;
    v_warnings JSONB := '[]'::JSONB;
    v_rows JSONB := '[]'::JSONB;
    v_zeros JSONB := '[]'::JSONB;

    v_group_vals JSONB := '{}'::JSONB;
    v_group_accts JSONB := '{}'::JSONB;
    v_unmapped_accts JSONB := '[]'::JSONB;
    v_unmapped_count INT := 0;

    v_py_profit JSONB := '[]'::JSONB;
    v_cy_profit JSONB := '[]'::JSONB;
    v_cy_ledger JSONB := '[]'::JSONB;
    v_cy_total JSONB := '[]'::JSONB;
    v_re_ledger JSONB := '[]'::JSONB;
    v_re_unaff JSONB := '[]'::JSONB;

    v_py NUMERIC(16, 2);
    v_cy NUMERIC(16, 2);
    v_cy_led NUMERIC(16, 2);
    v_led NUMERIC(16, 2);
    v_unaff NUMERIC(16, 2);
    v_prior NUMERIC(16, 2);
    v_re_total NUMERIC(16, 2);
    v_py_accts JSONB := '[]'::JSONB;
    v_cy_accts JSONB := '[]'::JSONB;

    v_totals JSONB := '{}'::JSONB;
    v_totals_by_period JSONB := '[]'::JSONB;
    v_ta NUMERIC(16, 2);
    v_tl NUMERIC(16, 2);
    v_te NUMERIC(16, 2);
    v_tle NUMERIC(16, 2);
    v_diff NUMERIC(16, 2);
BEGIN

    -- ------------------------------------------------------------------
    -- 1. Validate & parse inputs
    -- ------------------------------------------------------------------
    IF COALESCE(array_length(v_industry_ids, 1), 0) = 0 AND v_industry_id IS NOT NULL AND v_industry_id > 0 THEN
        v_industry_ids := ARRAY[v_industry_id];
    ELSIF COALESCE(array_length(v_industry_ids, 1), 0) > 0 THEN
        v_industry_id := v_industry_ids[1];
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

    IF local_result ? 'fiscal_year_start_month' AND NULLIF(TRIM(local_result->>'fiscal_year_start_month'), '') IS NOT NULL THEN
        BEGIN
            v_fy_start_month := (local_result->>'fiscal_year_start_month')::INT;
        EXCEPTION WHEN OTHERS THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'fiscal_year_start_month must be an integer between 1 and 12.');
            RETURN;
        END;
        IF v_fy_start_month < 1 OR v_fy_start_month > 12 THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'fiscal_year_start_month must be between 1 and 12.');
            RETURN;
        END IF;
    END IF;

    BEGIN
        v_as_of_date := COALESCE(NULLIF(TRIM(local_result->>'as_of_date'), '')::DATE, CURRENT_DATE);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'as_of_date must be a valid YYYY-MM-DD date.');
        RETURN;
    END;

    v_dates := ARRAY[v_as_of_date];

    v_comp_dates_json := NULLIF(local_result->'comparison_dates', 'null'::JSONB);
    IF v_comp_dates_json IS NOT NULL THEN
        IF jsonb_typeof(v_comp_dates_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'comparison_dates must be an array of YYYY-MM-DD dates.');
            RETURN;
        END IF;
        IF jsonb_array_length(v_comp_dates_json) > 5 THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A maximum of 5 comparison dates is supported.');
            RETURN;
        END IF;
        FOR v_d_str IN SELECT jsonb_array_elements_text(v_comp_dates_json) LOOP
            BEGIN
                v_d := NULLIF(TRIM(v_d_str), '')::DATE;
            EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'All comparison_dates must be valid YYYY-MM-DD dates.');
                RETURN;
            END;
            IF v_d IS NULL THEN
                result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'comparison_dates cannot contain empty values.');
                RETURN;
            END IF;
            v_dates := array_append(v_dates, v_d);
        END LOOP;
    END IF;

    v_num_dates := array_length(v_dates, 1);
    SELECT MAX(d) INTO v_max_date FROM unnest(v_dates) AS d;

    FOR v_idx IN 1..v_num_dates LOOP
        v_d := v_dates[v_idx];
        IF EXTRACT(MONTH FROM v_d)::INT >= v_fy_start_month THEN
            v_fy_starts := array_append(v_fy_starts, MAKE_DATE(EXTRACT(YEAR FROM v_d)::INT, v_fy_start_month, 1));
        ELSE
            v_fy_starts := array_append(v_fy_starts, MAKE_DATE(EXTRACT(YEAR FROM v_d)::INT - 1, v_fy_start_month, 1));
        END IF;

        v_columns := v_columns || jsonb_build_object(
            'key', 'p' || (v_idx - 1)::TEXT,
            'date', TO_CHAR(v_d, 'YYYY-MM-DD'),
            'label', 'As of ' || TO_CHAR(v_d, 'DD/MM/YYYY'),
            'fy_start', TO_CHAR(v_fy_starts[v_idx], 'YYYY-MM-DD'),
            'is_primary', (v_idx = 1)
        );
    END LOOP;

    v_zeros := to_jsonb(array_fill(0::NUMERIC, ARRAY[v_num_dates]));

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

    -- ------------------------------------------------------------------
    -- 2. Unposted / unbalanced move counters (unchanged behaviour)
    -- ------------------------------------------------------------------
    SELECT COUNT(DISTINCT m.id)::INT
    INTO v_unposted_count
    FROM account_move m
    JOIN account_move_state ams ON ams.id = m.state_id
    WHERE (
          (v_panel_scope = 'admin' AND m.industry_id IS NULL)
          OR (v_panel_scope = 'client' AND m.industry_id = ANY(v_industry_ids))
      )
      AND m.move_date IS NOT NULL
      AND m.move_date <= v_max_date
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
          AND m.move_date <= v_max_date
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

    -- ------------------------------------------------------------------
    -- 3. Materialize eligible move lines (cumulative through v_max_date)
    -- ------------------------------------------------------------------
    DROP TABLE IF EXISTS tmp_bs_lines;
    CREATE TEMP TABLE tmp_bs_lines ON COMMIT DROP AS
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
      AND m.move_date <= v_max_date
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

    -- ------------------------------------------------------------------
    -- 4. Eligible accounts + metadata-driven classification
    -- ------------------------------------------------------------------
    DROP TABLE IF EXISTS tmp_bs_accounts;
    CREATE TEMP TABLE tmp_bs_accounts ON COMMIT DROP AS
    SELECT DISTINCT
        aa.id AS account_id,
        aa.code AS account_code,
        aa.name AS account_name,
        at.code AS type_code,
        at.classification,
        aa.report_group AS report_group,
        arg.report_key AS report_key,
        arg.report_side AS report_side
    FROM account_account aa
    JOIN account_type at ON at.id = aa.account_type_id
    LEFT JOIN account_report_group arg
           ON arg.type_code = at.code
          AND arg.group_code = COALESCE(NULLIF(TRIM(aa.report_group), ''), '')
    WHERE (
        COALESCE(aa.is_template, FALSE) = FALSE
        AND COALESCE(aa.is_active, TRUE) = TRUE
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
    ) OR aa.id IN (SELECT DISTINCT account_id FROM tmp_bs_lines WHERE account_id IS NOT NULL);

    -- ------------------------------------------------------------------
    -- 5. Per-column, per-account signed balances
    -- ------------------------------------------------------------------
    DROP TABLE IF EXISTS tmp_bs_acct_vals;
    CREATE TEMP TABLE tmp_bs_acct_vals (
        account_id INT,
        account_code VARCHAR,
        account_name VARCHAR,
        type_code VARCHAR,
        classification VARCHAR,
        report_group VARCHAR,
        report_key VARCHAR,
        report_side VARCHAR,
        col_idx INT,
        balance NUMERIC(16, 2)
    ) ON COMMIT DROP;

    FOR v_idx IN 1..v_num_dates LOOP
        v_d := v_dates[v_idx];

        INSERT INTO tmp_bs_acct_vals (
            account_id, account_code, account_name, type_code, classification,
            report_group, report_key, report_side, col_idx, balance
        )
        SELECT
            a.account_id, a.account_code, a.account_name, a.type_code, a.classification,
            a.report_group, a.report_key, a.report_side, v_idx,
            ROUND(COALESCE(SUM(
                CASE
                    WHEN COALESCE(a.report_side, CASE WHEN a.classification = 'asset' THEN 'asset' ELSE 'liability' END) = 'asset'
                        THEN l.debit - l.credit
                    ELSE l.credit - l.debit
                END
            ), 0)::NUMERIC, 2)
        FROM tmp_bs_accounts a
        LEFT JOIN tmp_bs_lines l
          ON l.account_id = a.account_id
         AND l.move_date <= v_d
        WHERE a.classification IN ('asset', 'liability', 'equity')
        GROUP BY a.account_id, a.account_code, a.account_name, a.type_code, a.classification,
                 a.report_group, a.report_key, a.report_side;
    END LOOP;

    -- ------------------------------------------------------------------
    -- 6. Group totals + account drill-down arrays (single pass each)
    -- ------------------------------------------------------------------
    SELECT COALESCE(jsonb_object_agg(report_key, vals), '{}'::JSONB)
    INTO v_group_vals
    FROM (
        SELECT report_key, jsonb_agg(balance ORDER BY col_idx) AS vals
        FROM (
            SELECT report_key, col_idx, ROUND(SUM(balance)::NUMERIC, 2) AS balance
            FROM tmp_bs_acct_vals
            WHERE report_key IS NOT NULL
            GROUP BY report_key, col_idx
        ) g
        GROUP BY report_key
    ) s;

    SELECT COALESCE(jsonb_object_agg(report_key, accts), '{}'::JSONB)
    INTO v_group_accts
    FROM (
        SELECT report_key, jsonb_agg(acct ORDER BY account_code, account_id) AS accts
        FROM (
            SELECT
                report_key,
                account_id,
                account_code,
                jsonb_build_object(
                    'account_id', account_id,
                    'drilldown_type', 'account',
                    'code', account_code,
                    'name', account_name,
                    'values', vals
                ) AS acct
            FROM (
                SELECT
                    v.report_key, v.account_id, v.account_code, v.account_name,
                    jsonb_agg(v.balance ORDER BY v.col_idx) AS vals,
                    BOOL_OR(ABS(v.balance) > 0.001) AS has_nonzero
                FROM tmp_bs_acct_vals v
                WHERE v.report_key IS NOT NULL
                GROUP BY v.report_key, v.account_id, v.account_code, v.account_name
            ) a
            WHERE (NOT v_hide_zero_lines OR a.has_nonzero)
        ) b
        GROUP BY report_key
    ) s;

    -- Unmapped accounts are surfaced, never silently dropped.
    SELECT
        COALESCE(jsonb_agg(acct ORDER BY code, account_id), '[]'::JSONB),
        COUNT(*)::INT
    INTO v_unmapped_accts, v_unmapped_count
    FROM (
        SELECT
            account_id, account_code AS code,
            jsonb_build_object(
                'account_id', account_id,
                'code', account_code,
                'name', account_name,
                'type_code', type_code,
                'classification', classification,
                'report_group', report_group,
                'values', vals,
                'drilldown_type', 'account',
                'reason', 'no account_report_group template row for (type_code, report_group)'
            ) AS acct,
            has_nonzero
        FROM (
            SELECT
                v.account_id, v.account_code, v.account_name, v.type_code,
                v.classification, v.report_group,
                jsonb_agg(v.balance ORDER BY v.col_idx) AS vals,
                BOOL_OR(ABS(v.balance) > 0.001) AS has_nonzero
            FROM tmp_bs_acct_vals v
            WHERE v.report_key IS NULL
            GROUP BY v.account_id, v.account_code, v.account_name, v.type_code, v.classification, v.report_group
        ) u
        WHERE (NOT v_hide_zero_lines OR u.has_nonzero)
    ) m;

    IF v_unmapped_count > 0 THEN
        v_warnings := v_warnings || to_jsonb(format(
            '%s account(s) could not be mapped to a Balance Sheet group and are excluded from the statement totals.',
            v_unmapped_count
        ));
    END IF;

    -- ------------------------------------------------------------------
    -- 7. Virtual P&L rows (current year / prior years profit)
    -- ------------------------------------------------------------------
    FOR v_idx IN 1..v_num_dates LOOP
        v_d := v_dates[v_idx];

        SELECT
            ROUND(COALESCE(SUM(l.credit - l.debit) FILTER (
                WHERE l.classification IN ('income', 'expense')
                  AND l.move_date >= v_fy_starts[v_idx]
                  AND l.move_date <= v_d), 0)::NUMERIC, 2),
            ROUND(COALESCE(SUM(l.credit - l.debit) FILTER (
                WHERE l.classification IN ('income', 'expense')
                  AND l.move_date < v_fy_starts[v_idx]), 0)::NUMERIC, 2)
        INTO v_cy, v_py
        FROM tmp_bs_lines l;

        SELECT
            ROUND(COALESCE(SUM(v.balance) FILTER (WHERE v.report_key = 'retained_earnings'), 0)::NUMERIC, 2),
            ROUND(COALESCE(SUM(v.balance) FILTER (
                WHERE v.report_key = 'retained_earnings' AND v.type_code = 'equity_unaffected'), 0)::NUMERIC, 2),
            ROUND(COALESCE(SUM(v.balance) FILTER (WHERE v.report_key = 'current_year_earnings'), 0)::NUMERIC, 2)
        INTO v_led, v_unaff, v_cy_led
        FROM tmp_bs_acct_vals v
        WHERE v.col_idx = v_idx;

        -- No double count: if an equity_unaffected ledger account already carries
        -- the prior-year closing balance, the virtual prior-year row shows that
        -- balance and is NOT added again on top of the ledger total.
        IF ABS(COALESCE(v_unaff, 0)) > 0.001 THEN
            v_prior := v_unaff;
            v_re_total := v_led;
        ELSE
            v_prior := v_py;
            v_re_total := v_led + v_py;
        END IF;

        v_py_profit := v_py_profit || to_jsonb(COALESCE(v_prior, 0));
        v_cy_profit := v_cy_profit || to_jsonb(COALESCE(v_cy, 0));
        v_cy_ledger := v_cy_ledger || to_jsonb(COALESCE(v_cy_led, 0));
        -- Current Year Earnings presents any real equity_unaffected/current-year
        -- ledger accounts *and* the virtual P&L row exactly once.
        v_cy_total := v_cy_total || to_jsonb(COALESCE(v_cy_led, 0) + COALESCE(v_cy, 0));
        v_re_ledger := v_re_ledger || to_jsonb(COALESCE(v_re_total, 0));
        v_re_unaff := v_re_unaff || to_jsonb(COALESCE(v_unaff, 0));
    END LOOP;

    -- Virtual rows respect hide_zero_lines exactly like ledger rows do.
    IF NOT v_hide_zero_lines OR EXISTS (
        SELECT 1 FROM jsonb_array_elements_text(v_py_profit) x WHERE ABS(x::NUMERIC) > 0.001
    ) THEN
        v_py_accts := jsonb_build_array(jsonb_build_object(
            'account_id', NULL,
            'drilldown_type', 'previous_year_profit',
            'code', 'RE',
            'name', 'Prior Years Retained Earnings',
            'values', v_py_profit));
    END IF;
    IF NOT v_hide_zero_lines OR EXISTS (
        SELECT 1 FROM jsonb_array_elements_text(v_cy_profit) x WHERE ABS(x::NUMERIC) > 0.001
    ) THEN
        v_cy_accts := jsonb_build_array(jsonb_build_object(
            'account_id', NULL,
            'drilldown_type', 'current_year_profit',
            'code', 'P&L',
            'name', 'Current Year Profit / (Loss)',
            'values', v_cy_profit));
    END IF;

    -- ------------------------------------------------------------------
    -- 8. Assemble the contract rows (order / key / label / type / level)
    -- ------------------------------------------------------------------
    v_rows := jsonb_build_array(
        jsonb_build_object('key', 'assets', 'label', 'Assets', 'row_type', 'section', 'level', 0, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'current_assets', 'label', 'Current Assets', 'row_type', 'subsection', 'level', 1, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'bank_and_cash', 'label', 'Cash & Bank Balances', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'bank_and_cash', v_zeros), 'accounts', COALESCE(v_group_accts->'bank_and_cash', '[]'::JSONB)),
        jsonb_build_object('key', 'trade_receivables', 'label', 'Trade Receivables', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'trade_receivables', v_zeros), 'accounts', COALESCE(v_group_accts->'trade_receivables', '[]'::JSONB)),
        jsonb_build_object('key', 'inventories', 'label', 'Inventories', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'inventories', v_zeros), 'accounts', COALESCE(v_group_accts->'inventories', '[]'::JSONB)),
        jsonb_build_object('key', 'recoverable_taxes', 'label', 'Recoverable Taxes', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'recoverable_taxes', v_zeros), 'accounts', COALESCE(v_group_accts->'recoverable_taxes', '[]'::JSONB)),
        jsonb_build_object('key', 'other_current_assets', 'label', 'Other Current Assets', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'other_current_assets', v_zeros), 'accounts', COALESCE(v_group_accts->'other_current_assets', '[]'::JSONB)),
        jsonb_build_object('key', 'total_current_assets', 'label', 'Total Current Assets', 'row_type', 'subtotal', 'level', 1,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'bank_and_cash'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'trade_receivables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'inventories'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'recoverable_taxes'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_current_assets'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),

        jsonb_build_object('key', 'non_current_assets', 'label', 'Fixed Assets', 'row_type', 'subsection', 'level', 1, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'property_plant_equipment', 'label', 'Property, Plant & Equipment (PPE)', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'property_plant_equipment', v_zeros), 'accounts', COALESCE(v_group_accts->'property_plant_equipment', '[]'::JSONB)),
        jsonb_build_object('key', 'accumulated_depreciation', 'label', 'Less: Accumulated Depreciation', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'accumulated_depreciation', v_zeros), 'accounts', COALESCE(v_group_accts->'accumulated_depreciation', '[]'::JSONB)),
        jsonb_build_object('key', 'net_property_plant_equipment', 'label', 'Net Property, Plant & Equipment', 'row_type', 'subtotal', 'level', 2,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'property_plant_equipment'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'accumulated_depreciation'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'other_non_current_assets', 'label', 'Other Fixed Assets', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'other_non_current_assets', v_zeros), 'accounts', COALESCE(v_group_accts->'other_non_current_assets', '[]'::JSONB)),
        jsonb_build_object('key', 'total_non_current_assets', 'label', 'Total Fixed Assets', 'row_type', 'subtotal', 'level', 1,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'property_plant_equipment'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'accumulated_depreciation'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_non_current_assets'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),

        jsonb_build_object('key', 'total_assets', 'label', 'Total Assets', 'row_type', 'grand_total', 'level', 0,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'bank_and_cash'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'trade_receivables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'inventories'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'recoverable_taxes'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_current_assets'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'property_plant_equipment'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'accumulated_depreciation'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_non_current_assets'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),

        jsonb_build_object('key', 'liabilities_and_equity', 'label', 'Liabilities & Equity', 'row_type', 'section', 'level', 0, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'liabilities', 'label', 'Liabilities', 'row_type', 'group', 'level', 1, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'current_liabilities', 'label', 'Current Liabilities', 'row_type', 'subsection', 'level', 2, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'trade_payables', 'label', 'Trade Payables', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'trade_payables', v_zeros), 'accounts', COALESCE(v_group_accts->'trade_payables', '[]'::JSONB)),
        jsonb_build_object('key', 'credit_card_payables', 'label', 'Credit Card Payables', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'credit_card_payables', v_zeros), 'accounts', COALESCE(v_group_accts->'credit_card_payables', '[]'::JSONB)),
        jsonb_build_object('key', 'taxes_payable', 'label', 'Taxes Payable', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'taxes_payable', v_zeros), 'accounts', COALESCE(v_group_accts->'taxes_payable', '[]'::JSONB)),
        jsonb_build_object('key', 'other_current_liabilities', 'label', 'Other Current Liabilities', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'other_current_liabilities', v_zeros), 'accounts', COALESCE(v_group_accts->'other_current_liabilities', '[]'::JSONB)),
        jsonb_build_object('key', 'total_current_liabilities', 'label', 'Total Current Liabilities', 'row_type', 'subtotal', 'level', 2,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'trade_payables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'credit_card_payables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'taxes_payable'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_current_liabilities'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'non_current_liabilities', 'label', 'Fixed Liabilities', 'row_type', 'subsection', 'level', 2, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'long_term_borrowings', 'label', 'Long-Term Borrowings', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'long_term_borrowings', v_zeros), 'accounts', COALESCE(v_group_accts->'long_term_borrowings', '[]'::JSONB)),
        jsonb_build_object('key', 'other_non_current_liabilities', 'label', 'Other Fixed Liabilities', 'row_type', 'account_group', 'level', 3,
            'values', COALESCE(v_group_vals->'other_non_current_liabilities', v_zeros), 'accounts', COALESCE(v_group_accts->'other_non_current_liabilities', '[]'::JSONB)),
        jsonb_build_object('key', 'total_non_current_liabilities', 'label', 'Total Fixed Liabilities', 'row_type', 'subtotal', 'level', 2,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'long_term_borrowings'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_non_current_liabilities'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'total_liabilities', 'label', 'Total Liabilities', 'row_type', 'section_total', 'level', 1,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'trade_payables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'credit_card_payables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'taxes_payable'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_current_liabilities'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'long_term_borrowings'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_non_current_liabilities'->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),

        jsonb_build_object('key', 'equity', 'label', 'Equity', 'row_type', 'group', 'level', 1, 'values', NULL, 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'owners_capital', 'label', 'Owner''s Capital', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'owners_capital', v_zeros), 'accounts', COALESCE(v_group_accts->'owners_capital', '[]'::JSONB)),
        jsonb_build_object('key', 'other_equity', 'label', 'Other Equity Accounts', 'row_type', 'account_group', 'level', 2,
            'values', COALESCE(v_group_vals->'other_equity', v_zeros), 'accounts', COALESCE(v_group_accts->'other_equity', '[]'::JSONB)),
        jsonb_build_object('key', 'retained_earnings', 'label', 'Retained Earnings', 'row_type', 'account_group', 'level', 2,
            'values', v_re_ledger,
            'accounts', COALESCE(v_group_accts->'retained_earnings', '[]'::JSONB) || v_py_accts),
        jsonb_build_object('key', 'current_year_earnings', 'label', 'Current Year Earnings', 'row_type', 'account_group', 'level', 2,
            'values', v_cy_total,
            'accounts', COALESCE(v_group_accts->'current_year_earnings', '[]'::JSONB) || v_cy_accts),
        jsonb_build_object('key', 'total_equity', 'label', 'Total Equity', 'row_type', 'section_total', 'level', 1,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'owners_capital'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_equity'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_re_ledger->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_cy_total->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'total_liabilities_and_equity', 'label', 'Total Liabilities & Equity', 'row_type', 'grand_total', 'level', 0,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(COALESCE((v_group_vals->'trade_payables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'credit_card_payables'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'taxes_payable'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_current_liabilities'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'long_term_borrowings'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_non_current_liabilities'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'owners_capital'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_group_vals->'other_equity'->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_re_ledger->>(i - 1))::NUMERIC, 0)
                           + COALESCE((v_cy_total->>(i - 1))::NUMERIC, 0), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB),
        jsonb_build_object('key', 'balance_difference', 'label', 'Balance Difference', 'row_type', 'subtotal', 'level', 0,
            'values', to_jsonb(ARRAY(
                SELECT ROUND(
                    (COALESCE((v_group_vals->'bank_and_cash'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'trade_receivables'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'inventories'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'recoverable_taxes'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'other_current_assets'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'property_plant_equipment'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'accumulated_depreciation'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'other_non_current_assets'->>(i - 1))::NUMERIC, 0))
                    -
                    (COALESCE((v_group_vals->'trade_payables'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'credit_card_payables'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'taxes_payable'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'other_current_liabilities'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'long_term_borrowings'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'other_non_current_liabilities'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'owners_capital'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_group_vals->'other_equity'->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_re_ledger->>(i - 1))::NUMERIC, 0)
                     + COALESCE((v_cy_total->>(i - 1))::NUMERIC, 0)), 2)
                FROM generate_series(1, v_num_dates) AS i)), 'accounts', '[]'::JSONB)
    );

    -- ------------------------------------------------------------------
    -- 9. KPI totals (per period + primary period convenience object)
    -- ------------------------------------------------------------------
    FOR v_idx IN 1..v_num_dates LOOP
        -- Resolve totals by row key, never by array position: adding/removing a
        -- hierarchical row must not silently shift the KPI cards.
        SELECT
            COALESCE(MAX((r->'values'->>(v_idx - 1))::NUMERIC) FILTER (WHERE r->>'key' = 'total_assets'), 0),
            COALESCE(MAX((r->'values'->>(v_idx - 1))::NUMERIC) FILTER (WHERE r->>'key' = 'total_liabilities'), 0),
            COALESCE(MAX((r->'values'->>(v_idx - 1))::NUMERIC) FILTER (WHERE r->>'key' = 'total_equity'), 0),
            COALESCE(MAX((r->'values'->>(v_idx - 1))::NUMERIC) FILTER (WHERE r->>'key' = 'total_liabilities_and_equity'), 0),
            COALESCE(MAX((r->'values'->>(v_idx - 1))::NUMERIC) FILTER (WHERE r->>'key' = 'balance_difference'), 0)
        INTO v_ta, v_tl, v_te, v_tle, v_diff
        FROM jsonb_array_elements(v_rows) r;

        v_balances_check := v_balances_check || jsonb_build_object(
            'key', 'p' || (v_idx - 1)::TEXT,
            'date', TO_CHAR(v_dates[v_idx], 'YYYY-MM-DD'),
            'total_assets', v_ta,
            'total_liabilities', v_tl,
            'total_equity', v_te,
            'total_liabilities_and_equity', v_tle,
            'difference', v_diff,
            'is_balanced', (ABS(v_diff) <= 0.01)
        );

        v_totals_by_period := v_totals_by_period || jsonb_build_object(
            'key', 'p' || (v_idx - 1)::TEXT,
            'date', TO_CHAR(v_dates[v_idx], 'YYYY-MM-DD'),
            'total_assets', v_ta,
            'total_liabilities', v_tl,
            'total_equity', v_te,
            'current_year_profit', COALESCE((v_cy_profit->>(v_idx - 1))::NUMERIC, 0),
            'total_liabilities_and_equity', v_tle,
            'balance_difference', v_diff,
            'is_balanced', (ABS(v_diff) <= 0.01)
        );

        IF v_idx = 1 THEN
            v_totals := jsonb_build_object(
                'key', 'p0',
                'date', TO_CHAR(v_dates[1], 'YYYY-MM-DD'),
                'total_assets', v_ta,
                'total_liabilities', v_tl,
                'total_equity', v_te,
                'current_year_profit', COALESCE((v_cy_profit->>(v_idx - 1))::NUMERIC, 0),
                'total_liabilities_and_equity', v_tle,
                'balance_difference', v_diff,
                'is_balanced', (ABS(v_diff) <= 0.01)
            );
        END IF;
    END LOOP;

    IF ABS(COALESCE(v_diff, 0)) > 0.01 THEN
        v_warnings := v_warnings || to_jsonb(format('Balance sheet does not balance by %s.', v_diff));
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'data', jsonb_build_object(
            'as_of_date', TO_CHAR(v_as_of_date, 'YYYY-MM-DD'),
            'include_unposted', v_include_unposted,
            'hide_zero_lines', v_hide_zero_lines,
            'fiscal_year_start_month', v_fy_start_month,
            'has_unposted_entries', (v_unposted_count > 0),
            'unposted_entries_count', v_unposted_count,
            'unbalanced_moves_count', v_unbalanced_count,
            'columns', v_columns,
            'balances_check', v_balances_check,
            'totals', v_totals,
            'totals_by_period', v_totals_by_period,
            'unmapped_accounts', v_unmapped_accts,
            'has_unmapped_accounts', (v_unmapped_count > 0),
            'has_warnings', (jsonb_array_length(v_warnings) > 0),
            'warnings', v_warnings,
            'rows', v_rows
        )
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_admin_balance_sheet(JSONB);
DROP PROCEDURE IF EXISTS public.get_admin_balance_sheet(JSON);
CREATE OR REPLACE PROCEDURE public.get_admin_balance_sheet(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := (v_payload - 'industry_ids') || jsonb_build_object('panel_scope', 'admin', 'industry_id', NULL);
    result := v_payload::JSON;
    CALL public._compute_balance_sheet_report(result);
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_client_balance_sheet(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_balance_sheet(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_balance_sheet(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := v_payload || jsonb_build_object('panel_scope', 'client');
    result := v_payload::JSON;
    CALL public._compute_balance_sheet_report(result);
END;
$BODY$;


-- ============================================================================
-- Drill-down: journal items behind a Balance Sheet row / account
-- ----------------------------------------------------------------------------
-- Uses exactly the same scope, cumulative as-of date handling and
-- posted/unposted filter as _compute_balance_sheet_report, so a drill-down
-- always reconciles with the row it was opened from.
-- drilldown_type: 'account' | 'current_year_profit' | 'previous_year_profit'
-- ============================================================================
DROP PROCEDURE IF EXISTS public._compute_balance_sheet_account_items(JSONB);
DROP PROCEDURE IF EXISTS public._compute_balance_sheet_account_items(JSON);
CREATE OR REPLACE PROCEDURE public._compute_balance_sheet_account_items(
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
        CASE WHEN v_industry_id IS NOT NULL OR COALESCE(array_length(v_industry_ids, 1), 0) > 0
             THEN 'client' ELSE 'admin' END
    )));
    v_customer_id INT := NULL;
    v_account_id INT := NULLIF(TRIM(local_result->>'account_id'), '')::INT;
    v_drilldown_type TEXT := LOWER(TRIM(COALESCE(NULLIF(local_result->>'drilldown_type', ''), 'account')));
    v_as_of_date DATE;
    v_fy_start DATE;
    v_fy_start_month INT := COALESCE(NULLIF(TRIM(local_result->>'fiscal_year_start_month'), '')::INT, 1);
    v_include_unposted BOOLEAN := COALESCE((local_result->>'include_unposted')::BOOLEAN, FALSE);
    v_limit INT := LEAST(GREATEST(COALESCE(NULLIF(TRIM(local_result->>'limit'), '')::INT, 200), 1), 1000);
    v_offset INT := GREATEST(COALESCE(NULLIF(TRIM(local_result->>'offset'), '')::INT, 0), 0);
    v_acct_info JSONB := NULL;
    v_items JSONB := '[]'::JSONB;
    v_total_records INT := 0;
    v_total_debit NUMERIC(16, 2) := 0;
    v_total_credit NUMERIC(16, 2) := 0;
    v_total_balance NUMERIC(16, 2) := 0;
    v_report_side TEXT;
BEGIN

    IF COALESCE(array_length(v_industry_ids, 1), 0) = 0 AND v_industry_id IS NOT NULL AND v_industry_id > 0 THEN
        v_industry_ids := ARRAY[v_industry_id];
    ELSIF COALESCE(array_length(v_industry_ids, 1), 0) > 0 THEN
        v_industry_id := v_industry_ids[1];
    END IF;

    IF v_panel_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Invalid panel_scope.');
        RETURN;
    END IF;

    IF v_fy_start_month < 1 OR v_fy_start_month > 12 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'fiscal_year_start_month must be between 1 and 12.');
        RETURN;
    END IF;

    BEGIN
        v_as_of_date := COALESCE(NULLIF(TRIM(local_result->>'as_of_date'), '')::DATE, CURRENT_DATE);
    EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'as_of_date must be a valid YYYY-MM-DD date.');
        RETURN;
    END;

    IF EXTRACT(MONTH FROM v_as_of_date)::INT >= v_fy_start_month THEN
        v_fy_start := MAKE_DATE(EXTRACT(YEAR FROM v_as_of_date)::INT, v_fy_start_month, 1);
    ELSE
        v_fy_start := MAKE_DATE(EXTRACT(YEAR FROM v_as_of_date)::INT - 1, v_fy_start_month, 1);
    END IF;

    IF v_drilldown_type NOT IN ('account', 'current_year_profit', 'previous_year_profit') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unsupported drilldown_type.');
        RETURN;
    END IF;

    IF v_drilldown_type = 'account' AND v_account_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_id is required for an account drill-down.');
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

    -- Account header + metadata-driven classification (same template as the report)
    IF v_drilldown_type = 'account' THEN
        SELECT jsonb_build_object(
                   'account_id', aa.id,
                   'code', aa.code,
                   'name', aa.name,
                   'type_code', at.code,
                   'classification', at.classification,
                   'report_group', aa.report_group,
                   'report_key', arg.report_key,
                   'report_side', arg.report_side,
                   'is_mapped', (arg.report_key IS NOT NULL)
               ),
               arg.report_side
        INTO v_acct_info, v_report_side
        FROM account_account aa
        JOIN account_type at ON at.id = aa.account_type_id
        LEFT JOIN account_report_group arg
               ON arg.type_code = at.code
              AND arg.group_code = COALESCE(NULLIF(TRIM(aa.report_group), ''), '')
        WHERE aa.id = v_account_id;

        IF v_acct_info IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Account not found.');
            RETURN;
        END IF;
    ELSE
        v_report_side := 'equity';
        v_acct_info := jsonb_build_object(
            'account_id', NULL,
            'code', CASE WHEN v_drilldown_type = 'current_year_profit' THEN 'P&L' ELSE 'RE' END,
            'name', CASE WHEN v_drilldown_type = 'current_year_profit'
                         THEN 'Current Year Profit / (Loss)' ELSE 'Prior Years Retained Earnings' END,
            'type_code', NULL,
            'classification', NULL,
            'report_group', NULL,
            'report_key', CASE WHEN v_drilldown_type = 'current_year_profit'
                               THEN 'current_year_profit' ELSE 'prior_years_earnings' END,
            'report_side', 'equity',
            'is_mapped', TRUE
        );
    END IF;

    DROP TABLE IF EXISTS tmp_bs_items;
    CREATE TEMP TABLE tmp_bs_items ON COMMIT DROP AS
    SELECT
        aml.id AS line_id,
        aml.move_id,
        m.move_date,
        COALESCE(aml.debit, 0)::NUMERIC(16, 4) AS debit,
        COALESCE(aml.credit, 0)::NUMERIC(16, 4) AS credit,
        aa.id AS account_id,
        aa.code AS account_code,
        aa.name AS account_name,
        at.code AS type_code,
        at.classification,
        COALESCE(ams.code, ams.name, '') AS state,
        m.ref AS move_ref,
        m.name AS move_name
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
      AND m.move_date <= v_as_of_date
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
      AND (
          (v_drilldown_type = 'account' AND aml.account_id = v_account_id)
          OR (
              v_drilldown_type = 'current_year_profit'
              AND at.classification IN ('income', 'expense')
              AND m.move_date >= v_fy_start
          )
          OR (
              v_drilldown_type = 'previous_year_profit'
              AND at.classification IN ('income', 'expense')
              AND m.move_date < v_fy_start
          )
      );

    SELECT COUNT(*)::INT, ROUND(COALESCE(SUM(debit), 0)::NUMERIC, 2), ROUND(COALESCE(SUM(credit), 0)::NUMERIC, 2)
    INTO v_total_records, v_total_debit, v_total_credit
    FROM tmp_bs_items;

    SELECT COALESCE(jsonb_agg(item ORDER BY move_date, line_id), '[]'::JSONB)
    INTO v_items
    FROM (
        SELECT
            move_date, line_id,
            jsonb_build_object(
                'id', line_id,
                'line_id', line_id,
                'move_id', move_id,
                'move_date', TO_CHAR(move_date, 'YYYY-MM-DD'),
                'date', TO_CHAR(move_date, 'YYYY-MM-DD'),
                'state', state,
                'move_ref', COALESCE(move_ref, ''),
                'reference', COALESCE(move_ref, ''),
                'move_name', COALESCE(move_name, ''),
                'account_id', account_id,
                'account_code', account_code,
                'account_name', account_name,
                'code', account_code,
                'name', account_name,
                'type_code', type_code,
                'classification', classification,
                'debit', ROUND(debit::NUMERIC, 2),
                'credit', ROUND(credit::NUMERIC, 2),
                'balance', ROUND(
                    (SUM(CASE WHEN v_report_side = 'asset' THEN debit - credit ELSE credit - debit END)
                        OVER (ORDER BY move_date, line_id ROWS UNBOUNDED PRECEDING))::NUMERIC, 2)
            ) AS item
        FROM tmp_bs_items
        ORDER BY move_date, line_id
        LIMIT v_limit OFFSET v_offset
    ) paged;

    SELECT ROUND(COALESCE(SUM(CASE WHEN v_report_side = 'asset' THEN debit - credit ELSE credit - debit END), 0)::NUMERIC, 2)
    INTO v_total_balance
    FROM tmp_bs_items;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'data', jsonb_build_object(
            'as_of_date', TO_CHAR(v_as_of_date, 'YYYY-MM-DD'),
            'fy_start', TO_CHAR(v_fy_start, 'YYYY-MM-DD'),
            'include_unposted', v_include_unposted,
            'fiscal_year_start_month', v_fy_start_month,
            'drilldown_type', v_drilldown_type,
            'account', v_acct_info,
            'items', v_items,
            'journal_items', v_items,
            'total_records', v_total_records,
            'total_debit', v_total_debit,
            'total_credit', v_total_credit,
            'total_balance', v_total_balance,
            'totals', jsonb_build_object(
                'debit', v_total_debit,
                'credit', v_total_credit,
                'balance', v_total_balance
            ),
            'limit', v_limit,
            'offset', v_offset,
            'has_more', (v_offset + jsonb_array_length(v_items)) < v_total_records
        )
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_admin_balance_sheet_account_items(JSONB);
DROP PROCEDURE IF EXISTS public.get_admin_balance_sheet_account_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_admin_balance_sheet_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := (v_payload - 'industry_ids') || jsonb_build_object('panel_scope', 'admin', 'industry_id', NULL);
    result := v_payload::JSON;
    CALL public._compute_balance_sheet_account_items(result);
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_client_balance_sheet_account_items(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_balance_sheet_account_items(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_balance_sheet_account_items(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
BEGIN
    v_payload := v_payload || jsonb_build_object('panel_scope', 'client');
    result := v_payload::JSON;
    CALL public._compute_balance_sheet_account_items(result);
END;
$BODY$;
