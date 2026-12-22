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

    -- Normalise the fuel-station selection: accept industry_ids array or legacy singular id.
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

    -- Normalise the fuel-station selection: accept industry_ids array or legacy singular id.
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

        SELECT EXISTS (
            SELECT 1
            FROM account_move_line aml
            WHERE aml.move_id = v_id
              AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
              AND aml.nozzle_id IS NOT NULL
              AND COALESCE(aml.quantity, 0.0) > 0
              AND NOT EXISTS (
                  SELECT 1 FROM fuel_shift_transaction fst
                  WHERE fst.account_move_line_id = aml.id
              )
        )
        INTO v_has_unlinked_nozzle_line;

        IF (v_is_debit_invoice AND v_move_rec.shift_id IS NOT NULL) OR v_has_unlinked_nozzle_line THEN
            IF v_move_rec.shift_id IS NOT NULL THEN
                SELECT LOWER(TRIM(sm.name))
                INTO v_shift_state_name
                FROM fuel_shift fs
                JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                WHERE fs.id = v_move_rec.shift_id;

                IF v_shift_state_name IS NULL THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Shift not found for this invoice.');
                    RETURN;
                ELSIF v_shift_state_name = 'not started' THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be confirmed because the shift is not started yet.');
                    RETURN;
                ELSIF v_shift_state_name = 'cancelled' THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be confirmed for a cancelled shift.');
                    RETURN;
                ELSIF v_shift_state_name <> 'in progress' THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be confirmed because the shift is not in progress.');
                    RETURN;
                END IF;

                v_must_be_member := COALESCE(
                    (local_result->>'must_be_shift_member')::BOOLEAN,
                    public._resolve_user_must_be_shift_member(v_acting_user_id, v_move_rec.industry_id, 'client_debit_invoice_must_be_shift_member')
                );
                v_member_err := public._validate_user_shift_membership(v_acting_user_id, v_move_rec.shift_id, v_must_be_member, v_is_super_user);
                IF v_member_err IS NOT NULL THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', v_member_err);
                    RETURN;
                END IF;
            END IF;

            FOR v_confirm_line IN
                SELECT aml.id, aml.nozzle_id
                FROM account_move_line aml
                WHERE aml.move_id = v_id
                  AND COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE
                  AND aml.nozzle_id IS NOT NULL
                  AND COALESCE(aml.quantity, 0.0) > 0
                  AND NOT EXISTS (
                      SELECT 1 FROM fuel_shift_transaction fst
                      WHERE fst.account_move_line_id = aml.id
                  )
            LOOP
                v_target_shift_id := v_move_rec.shift_id;
                IF v_target_shift_id IS NULL THEN
                    SELECT fsn.shift_id
                    INTO v_target_shift_id
                    FROM fuel_shift_nozzle fsn
                    JOIN fuel_shift fs ON fs.id = fsn.shift_id
                    JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                    WHERE fsn.nozzle_id = v_confirm_line.nozzle_id
                      AND LOWER(TRIM(sm.name)) = 'in progress'
                    ORDER BY fsn.id DESC
                    LIMIT 1;

                    IF v_target_shift_id IS NULL THEN
                        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be confirmed because the shift is not in progress.');
                        RETURN;
                    END IF;
                END IF;

                IF NOT public.is_nozzle_valid_for_shift(v_target_shift_id, v_confirm_line.nozzle_id) THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid nozzle. The nozzle is either actively locked in another shift or closed in this shift.');
                    RETURN;
                END IF;
            END LOOP;
        END IF;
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

                    -- Determine current stock quantity prior to this bill's stock movement
                    IF COALESCE(v_prod_rec.is_fuel, FALSE) = TRUE THEN
                        SELECT COALESCE(SUM(stock), 0.0)::numeric(14, 4)
                        INTO v_tank_qty
                        FROM industry_tank
                        WHERE fuel_type_id = v_prod_rec.id
                          AND (v_move_rec.industry_id IS NULL OR industry_id = v_move_rec.industry_id);

                        IF v_tank_qty > 0 THEN
                            v_curr_qty := v_tank_qty;
                        ELSE
                            v_curr_qty := COALESCE(v_prod_rec.industry_available_quantity, 0.0)::numeric(14, 4);
                        END IF;
                    ELSE
                        v_curr_qty := COALESCE(v_prod_rec.industry_available_quantity, 0.0)::numeric(14, 4);
                    END IF;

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

                -- 2. Insert Stock Move History (only for fuel-station-scoped bills; admin bills have NULL industry_id)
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

    -- Process Official Shift Transactions, Nozzle Readings, Tank Stock, and Debit Product Stock on Invoice Confirm
    IF v_is_customer_invoice
       AND v_move_rec.browser_id IS NULL
       AND v_move_rec.payment_history_id IS NULL
       AND v_move_rec.product_payment_history_id IS NULL
    THEN
        SELECT id INTO v_debit_type_id FROM fuel_shift_transaction_type_master WHERE LOWER(code) = 'debit' LIMIT 1;
        SELECT id INTO v_out_type_id FROM industry_product_stock_transaction_type_master WHERE LOWER(code) = 'out' LIMIT 1;

        FOR v_confirm_line IN
            SELECT id, product_id, nozzle_id, quantity, price, subtotal
            FROM account_move_line
            WHERE move_id = v_id
              AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
              AND COALESCE(quantity, 0.0) > 0
            ORDER BY id ASC
        LOOP
            IF v_confirm_line.nozzle_id IS NOT NULL THEN
                IF NOT EXISTS (SELECT 1 FROM fuel_shift_transaction WHERE account_move_line_id = v_confirm_line.id) THEN
                    v_target_shift_id := v_move_rec.shift_id;
                    IF v_target_shift_id IS NULL THEN
                        SELECT fsn.shift_id
                        INTO v_target_shift_id
                        FROM fuel_shift_nozzle fsn
                        JOIN fuel_shift fs ON fs.id = fsn.shift_id
                        JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                        WHERE fsn.nozzle_id = v_confirm_line.nozzle_id
                          AND LOWER(TRIM(sm.name)) = 'in progress'
                        ORDER BY fsn.id DESC
                        LIMIT 1;
                    END IF;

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
                        v_confirm_line.nozzle_id,
                        (SELECT fs_machine_point_id FROM machine_nozzle WHERE id = v_confirm_line.nozzle_id LIMIT 1),
                        v_confirm_line.product_id,
                        v_confirm_line.quantity,
                        v_confirm_line.subtotal,
                        v_move_rec.filler_id,
                        v_move_rec.mobile_user_id,
                        v_confirm_line.id,
                        CURRENT_TIMESTAMP AT TIME ZONE 'UTC'
                    );

                    IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                        CALL public.update_nozzle_reading_helper(v_target_shift_id, v_confirm_line.nozzle_id, 0.0, v_confirm_line.quantity::FLOAT, 0.0, 0.0);
                    END IF;

                    UPDATE industry_tank
                    SET stock = stock - v_confirm_line.quantity
                    WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = v_confirm_line.nozzle_id LIMIT 1);
                END IF;
            ELSIF v_is_debit_invoice AND v_confirm_line.product_id IS NOT NULL THEN
                SELECT COALESCE(is_fuel, false), COALESCE(is_service_product, false)
                INTO v_pp_is_fuel, v_pp_is_service
                FROM product_product
                WHERE id = v_confirm_line.product_id
                LIMIT 1;

                IF v_pp_is_fuel = false AND v_pp_is_service = false THEN
                    IF NOT EXISTS (SELECT 1 FROM fuel_shift_product_sale WHERE account_move_line_id = v_confirm_line.id) THEN
                        INSERT INTO fuel_shift_product_sale (
                            shift_id, product_id, quantity, price_unit, filler_id, type_id, account_move_line_id
                        ) VALUES (
                            v_move_rec.shift_id,
                            v_confirm_line.product_id,
                            v_confirm_line.quantity,
                            v_confirm_line.price,
                            COALESCE(v_move_rec.filler_id, v_move_rec.mobile_user_id),
                            v_debit_type_id,
                            v_confirm_line.id
                        ) RETURNING id INTO v_temp_sale_id;

                        INSERT INTO industry_product_stock (
                            sale_id, product_id, industry_id, date, transaction_type_id, quantity, reference
                        ) VALUES (
                            v_temp_sale_id,
                            v_confirm_line.product_id,
                            v_move_rec.industry_id,
                            NOW() AT TIME ZONE 'UTC',
                            v_out_type_id,
                            v_confirm_line.quantity,
                            'Debit Sale'
                        );

                        PERFORM set_config('app.audit_skip', 'true', true);
                        UPDATE product_product
                        SET industry_available_quantity = COALESCE(industry_available_quantity, 0) - v_confirm_line.quantity
                        WHERE id = v_confirm_line.product_id;
                        PERFORM set_config('app.audit_skip', 'false', true);
                    END IF;
                END IF;
            END IF;
        END LOOP;
    END IF;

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

CREATE OR REPLACE PROCEDURE public.create_account_account(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_code VARCHAR := TRIM(local_result ->> 'code');
    v_name VARCHAR := TRIM(local_result ->> 'name');
    v_account_type_id INT := (local_result ->> 'account_type_id')::INT;
    v_is_non_trade BOOLEAN := FALSE;
    new_id INT;
BEGIN
    IF local_result -> 'is_non_trade' IS NOT NULL THEN
        IF json_typeof(local_result -> 'is_non_trade') <> 'boolean' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'is_non_trade must be a Boolean.');
            RETURN;
        END IF;
        v_is_non_trade := (local_result ->> 'is_non_trade')::BOOLEAN;
    END IF;

    IF v_code IS NULL OR v_code = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account code is required.');
        RETURN;
    END IF;

    IF v_name IS NULL OR v_name = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account name is required.');
        RETURN;
    END IF;

    IF v_account_type_id IS NULL OR v_account_type_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account type ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_type WHERE id = v_account_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected account type does not exist.');
        RETURN;
    END IF;

    IF v_is_non_trade AND NOT EXISTS (
        SELECT 1 FROM account_type
        WHERE id = v_account_type_id
          AND LOWER(TRIM(COALESCE(code, ''))) IN ('asset_receivable', 'liability_payable')
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Non-trade accounts must use the Receivable or Payable account type.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM account_account
        WHERE LOWER(TRIM(code)) = LOWER(TRIM(v_code))
          AND customer_id IS NULL
          AND industry_id IS NULL
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account with this code already exists.');
        RETURN;
    END IF;

    INSERT INTO account_account (code, name, account_type_id, industry_id, customer_id, is_template, is_non_trade)
    VALUES (
        v_code,
        v_name,
        v_account_type_id,
        NULL,
        NULL,
        FALSE,
        v_is_non_trade
    )
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.create_account_move_line(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_product_id INT := (local_result->>'product_id')::INT;
    v_nozzle_id INT := (local_result->>'nozzle_id')::INT;
    v_quantity FLOAT := COALESCE((local_result->>'quantity')::FLOAT, 1.0);
    v_price FLOAT := COALESCE((local_result->>'price')::FLOAT, 0.0);
    v_debit FLOAT := COALESCE((local_result->>'debit')::FLOAT, 0.0);
    v_credit FLOAT := COALESCE((local_result->>'credit')::FLOAT, 0.0);
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_tax_pct FLOAT := 0.0;
    v_untaxed FLOAT;
    v_tax_amt FLOAT;
    v_subtotal FLOAT;
    v_tax_included BOOLEAN := TRUE;
    new_id INT;
BEGIN
    IF v_move_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invoice ID (move_id) is required.'
        );
        RETURN;
    END IF;

    IF v_mobile_user_id IS NULL THEN
        SELECT mobile_user_id INTO v_mobile_user_id FROM account_move WHERE id = v_move_id;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Account not found.'
        );
        RETURN;
    END IF;

    SELECT tax_included INTO v_tax_included FROM account_move WHERE id = v_move_id;
    IF NOT FOUND THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invoice record not found.'
        );
        RETURN;
    END IF;

    -- Calculate tax percentage
    IF (local_result->'tax_ids') IS NOT NULL AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
        SELECT COALESCE(SUM(percentage), 0.0)
        INTO v_tax_pct
        FROM account_tax
        WHERE id IN (
            SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT
        );
    ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
        SELECT COALESCE(percentage, 0.0) INTO v_tax_pct FROM account_tax WHERE id = (local_result->>'tax_id')::INT;
    END IF;

    IF v_tax_included THEN
        v_subtotal := v_quantity * v_price;
        IF v_tax_pct > 0.0 THEN
            v_untaxed := ROUND((v_subtotal / (1.0 + (v_tax_pct / 100.0)))::numeric, 2)::FLOAT;
            v_tax_amt := v_subtotal - v_untaxed;
        ELSE
            v_untaxed := v_subtotal;
            v_tax_amt := 0.0;
        END IF;
    ELSE
        v_untaxed := v_quantity * v_price;
        v_tax_amt := ROUND((v_untaxed * (v_tax_pct / 100.0))::numeric, 2)::FLOAT;
        v_subtotal := v_untaxed + v_tax_amt;
    END IF;

    INSERT INTO account_move_line (
        move_id,
        account_id,
        product_id,
        nozzle_id,
        mobile_user_id,
        quantity,
        price,
        untaxed_amount,
        tax_amount,
        subtotal,
        debit,
        credit,
        line_type,
        exclude_from_invoice_tab
    ) VALUES (
        v_move_id,
        v_account_id,
        v_product_id,
        v_nozzle_id,
        v_mobile_user_id,
        v_quantity,
        v_price,
        v_untaxed,
        v_tax_amt,
        v_subtotal,
        v_debit,
        v_credit,
        'product',
        FALSE
    ) RETURNING id INTO new_id;

    -- Insert into account_tax_rel
    IF (local_result->'tax_ids') IS NOT NULL AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
        INSERT INTO account_tax_rel (tax_id, move_line_id)
        SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT, new_id;
    ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
        INSERT INTO account_tax_rel (tax_id, move_line_id)
        VALUES ((local_result->>'tax_id')::INT, new_id);
    END IF;

    -- Re-generate draft accounting journal items if customer invoice is draft
    IF EXISTS (
        SELECT 1 FROM account_move m
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_move_id AND LOWER(TRIM(ams.name)) = 'draft' AND LOWER(TRIM(amt.name)) = 'invoice'
    ) THEN
        IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'generate_draft_invoice_journal_items') THEN
            DECLARE
                v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(v_move_id, v_journal_res);
                IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    RAISE EXCEPTION '%', COALESCE(v_journal_res->>'message', 'Invoice line journal regeneration failed.');
                END IF;
            END;
        END IF;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Invoice line created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.create_admin_payment_term(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_name TEXT := NULLIF(TRIM(local_result ->> 'name'), '');
    term_days INT := (local_result ->> 'days')::INT;
    new_id INT;
BEGIN
    IF term_name IS NULL OR term_days IS NULL OR term_days < 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term name and valid days are required.');
        RETURN;
    END IF;

    INSERT INTO account_payment_term (name, days, industry_id, is_template)
    VALUES (term_name, term_days, NULL, FALSE)
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Admin payment term created successfully.'
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.create_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := COALESCE((local_result->>'percentage')::FLOAT, 0.0);
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, TRUE);
    v_is_vat BOOLEAN := COALESCE((local_result->>'is_vat')::BOOLEAN, FALSE);
    v_min_unit_tax FLOAT := COALESCE((local_result->>'min_unit_tax')::FLOAT, 0.0);
    new_id INT;
BEGIN
    IF v_name IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Tax name is required.'
        );
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    INSERT INTO account_tax (
        name,
        percentage,
        type_id,
        industry_id,
        account_id,
        is_system_tax,
        is_active,
        is_vat,
        min_unit_tax
    ) VALUES (
        v_name,
        v_percentage,
        v_type_id,
        NULL,
        v_account_id,
        TRUE,
        v_is_active,
        v_is_vat,
        v_min_unit_tax
    ) RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Tax created successfully.',
        'data', jsonb_build_object('id', new_id)
    );
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.create_vendor(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    fs_id INT := (local_result->>'industry_id')::INT;
    v_name VARCHAR := (local_result->>'name')::VARCHAR;
    v_email VARCHAR := (local_result->>'email')::VARCHAR;
    mobile_num VARCHAR := (local_result->>'mobile_number')::VARCHAR;
    user_street VARCHAR := (local_result->>'street')::VARCHAR;
    user_city_id INT := COALESCE((local_result->>'city_id')::INT, (local_result->>'city')::INT);
    user_state_id INT := (local_result->>'state_id')::INT;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
    country_id INT;
    tid INT;
    v_client_type_id INT;
    v_new_id INT;
    v_existing_id INT;
    v_existing_is_dealer BOOLEAN;
    v_existing_role_id INT;
    v_existing_is_vend BOOLEAN;
    v_existing_is_customer BOOLEAN;
    v_existing_type_id INT;
    v_is_customer_record BOOLEAN;
BEGIN
    SELECT id INTO country_id FROM industry_country_master WHERE LOWER(name) = 'india' LIMIT 1;
    SELECT id INTO tid FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;
    SELECT id INTO v_client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;

    SELECT id, is_dealer, user_role_id, is_fuel_vendor, is_fuel_customer, type_id
    INTO v_existing_id, v_existing_is_dealer, v_existing_role_id, v_existing_is_vend, v_existing_is_customer, v_existing_type_id
    FROM mobile_users
    WHERE LOWER(email) = LOWER(v_email)
    LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
        v_is_customer_record := COALESCE(v_existing_is_customer, FALSE)
            OR (v_client_type_id IS NOT NULL AND v_existing_type_id = v_client_type_id AND COALESCE(v_existing_is_dealer, FALSE));

        IF v_existing_is_vend IS TRUE THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Vendor already exists with this email address.');
            RETURN;
        END IF;

        IF (v_existing_is_dealer IS TRUE OR v_existing_role_id IS NOT NULL) AND NOT v_is_customer_record THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'User already exists with this email address.');
            RETURN;
        END IF;

        IF local_result ? 'account_receivable_id' AND v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
            RETURN;
        END IF;

        IF local_result ? 'account_payable_id' AND v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
            RETURN;
        END IF;

        UPDATE mobile_users SET
            name = COALESCE(v_name, name),
            industry_id = COALESCE(fs_id, industry_id),
            mobile_number = COALESCE(mobile_num, mobile_number),
            street = COALESCE(user_street, street),
            state_id = COALESCE(user_state_id, state_id),
            city_id = COALESCE(user_city_id, city_id),
            is_active = CASE WHEN v_is_customer_record THEN is_active ELSE FALSE END,
            is_fuel_customer = CASE WHEN v_is_customer_record THEN TRUE ELSE is_fuel_customer END,
            is_fuel_vendor = TRUE,
            profile_id = COALESCE(v_profile_id, profile_id),
            account_receivable_id = CASE WHEN local_result ? 'account_receivable_id' THEN (CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END) ELSE account_receivable_id END,
            account_payable_id = CASE WHEN local_result ? 'account_payable_id' THEN (CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END) ELSE account_payable_id END
        WHERE id = v_existing_id;

        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'message', 'Vendor created successfully.',
            'data', jsonb_build_object('id', v_existing_id)
        );
        RETURN;
    ELSE
        IF v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
            RETURN;
        END IF;

        IF v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
            RETURN;
        END IF;

        INSERT INTO mobile_users (
            name,
            industry_id,
            email,
            mobile_number,
            street,
            state_id,
            country_id,
            city_id,
            is_active,
            is_dealer,
            is_fuel_customer,
            is_fuel_vendor,
            type_id,
            profile_id,
            account_receivable_id,
            account_payable_id
        ) VALUES (
            v_name,
            fs_id,
            v_email,
            mobile_num,
            user_street,
            user_state_id,
            country_id,
            user_city_id,
            FALSE,
            FALSE,
            FALSE,
            TRUE,
            tid,
            v_profile_id,
            CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END,
            CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END
        )
        RETURNING id INTO v_new_id;

        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'message', 'Vendor created successfully.',
            'data', jsonb_build_object('id', v_new_id)
        );
        RETURN;
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.delete_account_account(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM account_account
        WHERE id = v_id
          AND customer_id IS NULL
          AND industry_id IS NULL
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account record not found.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_account
        WHERE id = v_id
          AND customer_id IS NULL
          AND industry_id IS NULL;
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Account deleted successfully.');
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete account because it is referenced by other records.');
        WHEN OTHERS THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    END;
END;
$BODY$;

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

        -- Revert nozzle readings and tank stock ONLY when a linked debit fuel_shift_transaction actually exists
        -- (new draft invoices do not deduct stock/readings until confirm; legacy drafts created prior to that change are still reverted cleanly).
        IF v_browser_id IS NULL THEN
        FOR line_rec IN SELECT id, nozzle_id, quantity FROM account_move_line WHERE move_id = v_id AND COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
        LOOP
            IF line_rec.nozzle_id IS NOT NULL AND line_rec.quantity > 0 THEN
                SELECT fst.id, fst.shift_id, fst.litres, LOWER(TRIM(COALESCE(tm.code, ''))) AS tx_type
                INTO v_linked_tx
                FROM fuel_shift_transaction fst
                LEFT JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
                WHERE fst.account_move_line_id = line_rec.id
                LIMIT 1;

                IF v_linked_tx.id IS NOT NULL AND v_linked_tx.tx_type = 'debit' THEN
                    v_target_shift_id := COALESCE(v_linked_tx.shift_id, v_shift_id);
                    IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                        CALL public.update_nozzle_reading_helper(v_target_shift_id, line_rec.nozzle_id, 0.0, -COALESCE(v_linked_tx.litres, line_rec.quantity)::FLOAT, 0.0, 0.0);
                    END IF;

                    UPDATE industry_tank SET stock = stock + COALESCE(v_linked_tx.litres, line_rec.quantity) WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = line_rec.nozzle_id LIMIT 1);
                END IF;
            ELSIF line_rec.nozzle_id IS NULL AND line_rec.quantity > 0 THEN
                IF EXISTS (SELECT 1 FROM fuel_shift_product_sale WHERE account_move_line_id = line_rec.id) THEN
                    PERFORM set_config('app.audit_skip', 'true', true);
                    UPDATE product_product SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + line_rec.quantity WHERE id = (SELECT product_id FROM fuel_shift_product_sale WHERE account_move_line_id = line_rec.id LIMIT 1);
                    PERFORM set_config('app.audit_skip', 'false', true);
                    DELETE FROM industry_product_stock WHERE sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = line_rec.id);
                    DELETE FROM fuel_shift_product_sale_payment_history WHERE product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = line_rec.id);
                    DELETE FROM fuel_shift_product_sale_tax_rel WHERE fuel_shift_product_sale_id IN (SELECT id FROM fuel_shift_product_sale WHERE account_move_line_id = line_rec.id);
                    DELETE FROM fuel_shift_product_sale WHERE account_move_line_id = line_rec.id;
                END IF;
            END IF;
        END LOOP;
        END IF;

        -- Unlink browser sale lines, unlink non-debit shift transactions, and delete linked debit transactions
        UPDATE fuel_browser_sale SET invoice_id = NULL WHERE invoice_id = v_id;
        UPDATE fuel_shift_transaction fst
        SET account_move_line_id = NULL
        FROM account_move_line aml, fuel_shift_transaction_type_master tm
        WHERE fst.account_move_line_id = aml.id
          AND aml.move_id = v_id
          AND tm.id = fst.type_id
          AND LOWER(TRIM(COALESCE(tm.code, ''))) <> 'debit';
        DELETE FROM fuel_shift_transaction WHERE account_move_line_id IN (SELECT id FROM account_move_line WHERE move_id = v_id);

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

CREATE OR REPLACE PROCEDURE public.delete_account_move_line(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'rec_id')::INT;
    v_del_move_id INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invoice line ID is required.'
        );
        RETURN;
    END IF;

    BEGIN
        SELECT move_id INTO v_del_move_id FROM account_move_line WHERE id = v_id;
        DELETE FROM account_tax_rel WHERE move_line_id = v_id;
        DELETE FROM account_move_line WHERE id = v_id;

        IF FOUND THEN
            -- Re-generate draft accounting journal items if customer invoice is draft
            IF v_del_move_id IS NOT NULL AND EXISTS (
                SELECT 1 FROM account_move m
                JOIN account_move_state ams ON ams.id = m.state_id
                JOIN account_move_type amt ON amt.id = m.type_id
                WHERE m.id = v_del_move_id AND LOWER(TRIM(ams.name)) = 'draft' AND LOWER(TRIM(amt.name)) = 'invoice'
            ) THEN
                IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'generate_draft_invoice_journal_items') THEN
                    DECLARE
                        v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
                    BEGIN
                        CALL public.generate_draft_invoice_journal_items(v_del_move_id, v_journal_res);
                        IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                            RAISE EXCEPTION '%', COALESCE(v_journal_res->>'message', 'Invoice line journal regeneration failed.');
                        END IF;
                    END;
                END IF;
            END IF;

            result := jsonb_build_object(
                'code', 0,
                'status', true,
                'message', 'Invoice line deleted successfully.'
            );
        ELSE
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Invoice line record not found.'
            );
        END IF;

    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot delete invoice line because it is referenced in another table.'
        );
    END;
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.delete_admin_payment_term(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF term_id IS NULL OR term_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term ID is required.');
        RETURN;
    END IF;

    DELETE FROM account_payment_term
    WHERE id = term_id
      AND industry_id IS NULL
      AND COALESCE(is_template, FALSE) = FALSE;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Admin payment term not found.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Admin payment term deleted successfully.');
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete payment term because it is referenced by other records.');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.delete_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_tax WHERE id = v_id;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
        END IF;
    EXCEPTION WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete this record, it is in use.');
    END;
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.edit_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT;
    v_default_sales_account_id INT := (local_result->>'default_sales_account_id')::INT;
    v_default_purchase_account_id INT := (local_result->>'default_purchase_account_id')::INT;
    v_default_account_receivable_id INT := (local_result->>'default_account_receivable_id')::INT;
    v_default_account_payable_id INT := (local_result->>'default_account_payable_id')::INT;
    v_default_account_tax_received_id INT := (local_result->>'default_account_tax_received_id')::INT;
    v_default_account_tax_paid_id INT := (local_result->>'default_account_tax_paid_id')::INT;
    v_default_payment_account_id INT := (local_result->>'default_payment_account_id')::INT;
    v_default_inventory_account_id INT := (local_result->>'default_inventory_account_id')::INT;
    v_default_cogs_account_id INT := (local_result->>'default_cogs_account_id')::INT;
BEGIN
    SELECT id INTO v_id FROM settings ORDER BY id ASC LIMIT 1;
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Settings record not found.');
        RETURN;
    END IF;

    IF local_result ? 'default_sales_account_id' AND v_default_sales_account_id IS NOT NULL AND v_default_sales_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_sales_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_sales_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_purchase_account_id' AND v_default_purchase_account_id IS NOT NULL AND v_default_purchase_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_purchase_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_purchase_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_receivable_id' AND v_default_account_receivable_id IS NOT NULL AND v_default_account_receivable_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_receivable_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_receivable_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_payable_id' AND v_default_account_payable_id IS NOT NULL AND v_default_account_payable_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_payable_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_payable_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_tax_received_id' AND v_default_account_tax_received_id IS NOT NULL AND v_default_account_tax_received_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_tax_received_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_tax_received_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_account_tax_paid_id' AND v_default_account_tax_paid_id IS NOT NULL AND v_default_account_tax_paid_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_account_tax_paid_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_account_tax_paid_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_payment_account_id' AND v_default_payment_account_id IS NOT NULL AND v_default_payment_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_payment_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_payment_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_inventory_account_id' AND v_default_inventory_account_id IS NOT NULL AND v_default_inventory_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_inventory_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_inventory_account_id.');
            RETURN;
        END IF;
    END IF;

    IF local_result ? 'default_cogs_account_id' AND v_default_cogs_account_id IS NOT NULL AND v_default_cogs_account_id > 0 THEN
        IF NOT EXISTS (
            SELECT 1 FROM account_account
            WHERE id = v_default_cogs_account_id AND industry_id IS NULL
        ) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid default_cogs_account_id.');
            RETURN;
        END IF;
    END IF;

    UPDATE settings
    SET
        default_sales_account_id = CASE WHEN local_result ? 'default_sales_account_id' THEN (CASE WHEN v_default_sales_account_id <= 0 THEN NULL ELSE v_default_sales_account_id END) ELSE default_sales_account_id END,
        default_purchase_account_id = CASE WHEN local_result ? 'default_purchase_account_id' THEN (CASE WHEN v_default_purchase_account_id <= 0 THEN NULL ELSE v_default_purchase_account_id END) ELSE default_purchase_account_id END,
        default_account_receivable_id = CASE WHEN local_result ? 'default_account_receivable_id' THEN (CASE WHEN v_default_account_receivable_id <= 0 THEN NULL ELSE v_default_account_receivable_id END) ELSE default_account_receivable_id END,
        default_account_payable_id = CASE WHEN local_result ? 'default_account_payable_id' THEN (CASE WHEN v_default_account_payable_id <= 0 THEN NULL ELSE v_default_account_payable_id END) ELSE default_account_payable_id END,
        default_account_tax_received_id = CASE WHEN local_result ? 'default_account_tax_received_id' THEN (CASE WHEN v_default_account_tax_received_id <= 0 THEN NULL ELSE v_default_account_tax_received_id END) ELSE default_account_tax_received_id END,
        default_account_tax_paid_id = CASE WHEN local_result ? 'default_account_tax_paid_id' THEN (CASE WHEN v_default_account_tax_paid_id <= 0 THEN NULL ELSE v_default_account_tax_paid_id END) ELSE default_account_tax_paid_id END,
        default_payment_account_id = CASE WHEN local_result ? 'default_payment_account_id' THEN (CASE WHEN v_default_payment_account_id <= 0 THEN NULL ELSE v_default_payment_account_id END) ELSE default_payment_account_id END,
        default_inventory_account_id = CASE WHEN local_result ? 'default_inventory_account_id' THEN (CASE WHEN v_default_inventory_account_id <= 0 THEN NULL ELSE v_default_inventory_account_id END) ELSE default_inventory_account_id END,
        default_cogs_account_id = CASE WHEN local_result ? 'default_cogs_account_id' THEN (CASE WHEN v_default_cogs_account_id <= 0 THEN NULL ELSE v_default_cogs_account_id END) ELSE default_cogs_account_id END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account settings updated successfully.'
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account ID reference.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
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

CREATE OR REPLACE PROCEDURE public.get_account_account_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    filter_type_id INT := (local_result ->> 'account_type_id')::INT;
    v_data JSON;
BEGIN
    SELECT COALESCE(JSON_AGG(t_data), '[]'::json)
    INTO v_data
    FROM (
        SELECT
            a.id,
            a.code,
            a.name,
            a.account_type_id,
            at.name AS account_type_name,
            a.industry_id
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE COALESCE(a.is_template, FALSE) = FALSE
        AND a.industry_id IS NULL
        AND a.customer_id IS NULL
        AND (filter_type_id IS NULL OR a.account_type_id = filter_type_id)
        AND (search_word IS NULL OR a.name ILIKE '%' || search_word || '%' OR a.code ILIKE '%' || search_word || '%')
        ORDER BY a.code ASC, a.name ASC
    ) t_data;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', v_data
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_account_account_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_record JSONB;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            a.id,
            a.code,
            a.name,
            a.account_type_id,
            at.name AS account_type_name,
            a.industry_id,
            a.is_non_trade
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE a.id = v_id
          AND (
              (v_industry_id IS NULL AND a.industry_id IS NULL)
              OR (v_industry_id IS NOT NULL AND a.industry_id = v_industry_id)
          )
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account record not found.');
    END IF;
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_account_account_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    search_column TEXT := local_result ->> 'column';
    filter_type_id INT := (local_result ->> 'account_type_id')::INT;
    filter_fs_id INT := (local_result ->> 'industry_id')::INT;
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(a.id)
    INTO total_records
    FROM account_account a
    LEFT JOIN account_type at ON at.id = a.account_type_id
    WHERE COALESCE(a.is_template, FALSE) = FALSE
    AND (
        a.industry_id IS NULL
        AND a.customer_id IS NULL
    )
    AND (
        filter_type_id IS NULL OR a.account_type_id = filter_type_id
    )
    AND (
        search_word IS NULL OR
        CASE search_column
            WHEN 'code' THEN a.code ILIKE '%' || search_word || '%'
            WHEN 'name' THEN a.name ILIKE '%' || search_word || '%'
            ELSE (a.name ILIKE '%' || search_word || '%' OR a.code ILIKE '%' || search_word || '%')
        END
    );

    IF total_records > 0 AND limit_value > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSIF total_records > 0 AND limit_value = -1 THEN
        total_pages := 1;
        limit_value := total_records;
        offset_value := 0;
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'code', t.code,
            'name', t.name,
            'account_type_id', t.account_type_id,
            'account_type_name', t.account_type_name,
            'industry_id', t.industry_id,
            'is_non_trade', t.is_non_trade
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            a.id,
            a.code,
            a.name,
            a.account_type_id,
            at.name AS account_type_name,
            a.industry_id,
            a.is_non_trade
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE COALESCE(a.is_template, FALSE) = FALSE
        AND (
            a.industry_id IS NULL
            AND a.customer_id IS NULL
        )
        AND (
            filter_type_id IS NULL OR a.account_type_id = filter_type_id
        )
        AND (
            search_word IS NULL OR
            CASE search_column
                WHEN 'code' THEN a.code ILIKE '%' || search_word || '%'
                WHEN 'name' THEN a.name ILIKE '%' || search_word || '%'
                ELSE (a.name ILIKE '%' || search_word || '%' OR a.code ILIKE '%' || search_word || '%')
            END
        )
        ORDER BY a.code ASC, a.name ASC
        LIMIT limit_value OFFSET offset_value
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', total_records,
        'total_pages', total_pages,
        'page_size', limit_value,
        'data', records
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_theme_color, '#094E90')
                ELSE COALESCE(owner_info.theme_color, '#094E90')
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
            cv.name AS vehicle_name,
            cv.number AS vehicle_number,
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
        LEFT JOIN customer_vehicle cv ON cv.id = m.vehicle_id
        LEFT JOIN industry fs ON fs.id = m.industry_id
        LEFT JOIN attachments fs_logo ON fs_logo.id = fs.reporting_logo_id
        LEFT JOIN industry_city_master cm_fs ON cm_fs.id = fs.reporting_city_id
        LEFT JOIN industry_state_master sm_fs ON sm_fs.id = fs.reporting_state_id
        LEFT JOIN industry_country_master cn_fs ON cn_fs.id = fs.reporting_country_id
        LEFT JOIN mobile_users mu ON mu.id = m.mobile_user_id
        LEFT JOIN industry_city_master cm_cust ON cm_cust.id = mu.city_id
        LEFT JOIN industry_state_master sm_cust ON sm_cust.id = mu.state_id
        LEFT JOIN industry_country_master cn_cust ON cn_cust.id = mu.country_id
        LEFT JOIN LATERAL (
            SELECT
                mu_o.id AS owner_id,
                COALESCE(mu_o.reporting_company_name, '') AS company_name,
                COALESCE(mu_o.reporting_gst_number, '') AS gst_number,
                COALESCE(mu_o.reporting_vat_number, '') AS vat_number,
                COALESCE(mu_o.reporting_cin_number, '') AS cin_number,
                COALESCE(mu_o.reporting_theme_color, '#094E90') AS theme_color,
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
            LEFT JOIN public.industry_city_master cm_o ON cm_o.id = mu_o.reporting_city_id
            LEFT JOIN public.industry_state_master sm_o ON sm_o.id = mu_o.reporting_state_id
            LEFT JOIN public.industry_country_master cn_o ON cn_o.id = mu_o.reporting_country_id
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
                    'nozzle_name', mn.name,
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
            LEFT JOIN machine_nozzle mn ON mn.id = aml.nozzle_id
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

CREATE OR REPLACE PROCEDURE public.get_account_move_fuel_invoice_type_master_dropdown(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
	v_data JSON;
BEGIN
	SELECT COALESCE(JSON_AGG(t_data), '[]'::json) INTO v_data
	FROM (
		SELECT
			id,
			name
		FROM account_move_fuel_invoice_type_master
		ORDER BY id ASC
	) t_data;

	result := JSON_BUILD_OBJECT(
		'code', 0,
		'status', true,
		'data', v_data
	);
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_account_move_line_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'rec_id')::INT;
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice line ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            aml.id,
            aml.move_id,
            m.name AS move_name,
            aml.account_id,
            aa.code AS account_code,
            aa.name AS account_name,
            aml.product_id,
            p.name AS product_name,
            aml.nozzle_id,
            aml.quantity,
            aml.price,
            COALESCE(tax_rel.tax_ids, '[]'::jsonb) AS tax_ids,
            COALESCE(tax_rel.taxes, '[]'::jsonb) AS taxes,
            tax_rel.tax_names AS tax_name,
            COALESCE(tax_rel.total_pct, 0.0) AS tax_percentage,
            aml.untaxed_amount,
            aml.tax_amount,
            aml.subtotal,
            COALESCE(aml.debit, 0.0) AS debit,
            COALESCE(aml.credit, 0.0) AS credit,
            aml.name,
            aml.mobile_user_id,
            aml.line_type,
            aml.tax_line_id,
            COALESCE(aml.exclude_from_invoice_tab, FALSE) AS exclude_from_invoice_tab
        FROM account_move_line aml
        LEFT JOIN account_move m ON m.id = aml.move_id
        LEFT JOIN account_account aa ON aa.id = aml.account_id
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
        WHERE aml.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice line record not found.');
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_account_move_line_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_product_id INT := (local_result->>'product_id')::INT;
    v_nozzle_id INT := (local_result->>'nozzle_id')::INT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_is_journal_items BOOLEAN := COALESCE((local_result->>'is_journal_items')::BOOLEAN, FALSE);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(aml.id)
    INTO v_total_records
    FROM account_move_line aml
    WHERE (v_id IS NULL OR aml.id = v_id)
      AND (v_move_id IS NULL OR aml.move_id = v_move_id)
      AND (v_account_id IS NULL OR aml.account_id = v_account_id)
      AND (v_product_id IS NULL OR aml.product_id = v_product_id)
      AND (v_nozzle_id IS NULL OR aml.nozzle_id = v_nozzle_id)
      AND (v_mobile_user_id IS NULL OR aml.mobile_user_id = v_mobile_user_id)
      AND (v_is_journal_items IS TRUE OR COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE);

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            aml.id,
            aml.move_id,
            m.name AS move_name,
            aml.account_id,
            aa.code AS account_code,
            aa.name AS account_name,
            aml.product_id,
            p.name AS product_name,
            aml.nozzle_id,
            aml.quantity,
            aml.price,
            COALESCE(tax_rel.tax_ids, '[]'::jsonb) AS tax_ids,
            COALESCE(tax_rel.taxes, '[]'::jsonb) AS taxes,
            tax_rel.tax_names AS tax_name,
            COALESCE(tax_rel.total_pct, 0.0) AS tax_percentage,
            aml.untaxed_amount,
            aml.tax_amount,
            aml.subtotal,
            COALESCE(aml.debit, 0.0) AS debit,
            COALESCE(aml.credit, 0.0) AS credit,
            aml.name,
            aml.mobile_user_id,
            aml.line_type,
            aml.tax_line_id,
            COALESCE(aml.exclude_from_invoice_tab, FALSE) AS exclude_from_invoice_tab
        FROM account_move_line aml
        LEFT JOIN account_move m ON m.id = aml.move_id
        LEFT JOIN account_account aa ON aa.id = aml.account_id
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
        WHERE (v_id IS NULL OR aml.id = v_id)
          AND (v_move_id IS NULL OR aml.move_id = v_move_id)
          AND (v_account_id IS NULL OR aml.account_id = v_account_id)
          AND (v_product_id IS NULL OR aml.product_id = v_product_id)
          AND (v_nozzle_id IS NULL OR aml.nozzle_id = v_nozzle_id)
          AND (v_mobile_user_id IS NULL OR aml.mobile_user_id = v_mobile_user_id)
          AND (v_is_journal_items IS TRUE OR COALESCE(aml.exclude_from_invoice_tab, FALSE) = FALSE)
        ORDER BY aml.id DESC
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
                cv.name AS vehicle_name,
                cv.number AS vehicle_number,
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
        LEFT JOIN customer_vehicle cv ON cv.id = m.vehicle_id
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
                    'nozzle_name', mn.name,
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
            LEFT JOIN machine_nozzle mn ON mn.id = aml.nozzle_id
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

CREATE OR REPLACE PROCEDURE public.get_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_rec RECORD;
BEGIN
    SELECT
        s.id,
        s.default_sales_account_id,
        aa_sales.name AS default_sales_account_name,
        aa_sales.code AS default_sales_account_code,
        s.default_purchase_account_id,
        aa_purch.name AS default_purchase_account_name,
        aa_purch.code AS default_purchase_account_code,
        s.default_account_receivable_id,
        aa_rec.name AS default_account_receivable_name,
        aa_rec.code AS default_account_receivable_code,
        s.default_account_payable_id,
        aa_pay.name AS default_account_payable_name,
        aa_pay.code AS default_account_payable_code,
        s.default_account_tax_received_id,
        aa_tax_rec.name AS default_account_tax_received_name,
        aa_tax_rec.code AS default_account_tax_received_code,
        s.default_account_tax_paid_id,
        aa_tax_paid.name AS default_account_tax_paid_name,
        aa_tax_paid.code AS default_account_tax_paid_code,
        s.default_payment_account_id,
        aa_paym.name AS default_payment_account_name,
        aa_paym.code AS default_payment_account_code,
        s.default_inventory_account_id,
        aa_inv.name AS default_inventory_account_name,
        aa_inv.code AS default_inventory_account_code,
        s.default_cogs_account_id,
        aa_cogs.name AS default_cogs_account_name,
        aa_cogs.code AS default_cogs_account_code
    INTO v_rec
    FROM settings s
    LEFT JOIN account_account aa_sales ON aa_sales.id = s.default_sales_account_id
    LEFT JOIN account_account aa_purch ON aa_purch.id = s.default_purchase_account_id
    LEFT JOIN account_account aa_rec ON aa_rec.id = s.default_account_receivable_id
    LEFT JOIN account_account aa_pay ON aa_pay.id = s.default_account_payable_id
    LEFT JOIN account_account aa_tax_rec ON aa_tax_rec.id = s.default_account_tax_received_id
    LEFT JOIN account_account aa_tax_paid ON aa_tax_paid.id = s.default_account_tax_paid_id
    LEFT JOIN account_account aa_paym ON aa_paym.id = s.default_payment_account_id
    LEFT JOIN account_account aa_inv ON aa_inv.id = s.default_inventory_account_id
    LEFT JOIN account_account aa_cogs ON aa_cogs.id = s.default_cogs_account_id
    ORDER BY s.id ASC
    LIMIT 1;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'default_sales_account_id', v_rec.default_sales_account_id,
            'default_sales_account_name', v_rec.default_sales_account_name,
            'default_sales_account_code', v_rec.default_sales_account_code,
            'default_purchase_account_id', v_rec.default_purchase_account_id,
            'default_purchase_account_name', v_rec.default_purchase_account_name,
            'default_purchase_account_code', v_rec.default_purchase_account_code,
            'default_account_receivable_id', v_rec.default_account_receivable_id,
            'default_account_receivable_name', v_rec.default_account_receivable_name,
            'default_account_receivable_code', v_rec.default_account_receivable_code,
            'default_account_payable_id', v_rec.default_account_payable_id,
            'default_account_payable_name', v_rec.default_account_payable_name,
            'default_account_payable_code', v_rec.default_account_payable_code,
            'default_account_tax_received_id', v_rec.default_account_tax_received_id,
            'default_account_tax_received_name', v_rec.default_account_tax_received_name,
            'default_account_tax_received_code', v_rec.default_account_tax_received_code,
            'default_account_tax_paid_id', v_rec.default_account_tax_paid_id,
            'default_account_tax_paid_name', v_rec.default_account_tax_paid_name,
            'default_account_tax_paid_code', v_rec.default_account_tax_paid_code,
            'default_payment_account_id', v_rec.default_payment_account_id,
            'default_payment_account_name', v_rec.default_payment_account_name,
            'default_payment_account_code', v_rec.default_payment_account_code,
            'default_inventory_account_id', v_rec.default_inventory_account_id,
            'default_inventory_account_name', v_rec.default_inventory_account_name,
            'default_inventory_account_code', v_rec.default_inventory_account_code,
            'default_cogs_account_id', v_rec.default_cogs_account_id,
            'default_cogs_account_name', v_rec.default_cogs_account_name,
            'default_cogs_account_code', v_rec.default_cogs_account_code
        )
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_account_type_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    v_data JSON;
BEGIN
    SELECT COALESCE(JSON_AGG(t_data), '[]'::json)
    INTO v_data
    FROM (
        SELECT id, name, code, classification, normal_balance
        FROM account_type
        WHERE (search_word IS NULL OR name ILIKE '%' || search_word || '%' OR code ILIKE '%' || search_word || '%')
        ORDER BY name ASC, id ASC
    ) t_data;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', v_data
    );
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_admin_overdue_statement(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_partner_id INT;
    v_partner_name VARCHAR;
    v_partner_street VARCHAR;
    v_partner_city_name VARCHAR;
    v_partner_state_name VARCHAR;
    v_partner_country_name VARCHAR;
    v_advance_payment_amount NUMERIC := 0;
    v_outstanding_bill_amount NUMERIC := 0;
    v_advance_payments JSONB := '[]'::JSONB;
    v_outstanding_bills JSONB := '[]'::JSONB;
    v_has_overdue_receivable_invoice BOOLEAN := FALSE;
    v_has_overdue_debit_direct_je BOOLEAN := FALSE;
    v_matching_journal_entries JSONB := '[]'::JSONB;
    v_matching_journal_entry_amount NUMERIC := 0;
    v_has_matching_journal_entry BOOLEAN := FALSE;
    v_data JSONB;
BEGIN
    IF COALESCE(local_result->>'partner_id', '') !~ '^[1-9][0-9]*$' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A valid partner_id is required.');
        RETURN;
    END IF;
    BEGIN
        v_partner_id := (local_result->>'partner_id')::INT;
    EXCEPTION WHEN numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Invalid partner_id.');
        RETURN;
    END;

    SELECT partner.name,
           partner.street,
           city_master.name,
           state_master.name,
           country_master.name
    INTO v_partner_name,
         v_partner_street,
         v_partner_city_name,
         v_partner_state_name,
         v_partner_country_name
    FROM mobile_users partner
    JOIN user_type partner_user_type ON partner_user_type.id = partner.type_id
    LEFT JOIN industry_city_master city_master ON city_master.id = partner.city_id
    LEFT JOIN industry_state_master state_master ON state_master.id = partner.state_id
    LEFT JOIN industry_country_master country_master ON country_master.id = partner.country_id
    WHERE partner.id = v_partner_id
      AND (
          (LOWER(TRIM(partner_user_type.name)) = 'client' AND partner.is_dealer IS TRUE)
          OR (
              LOWER(TRIM(partner_user_type.name)) = 'admin'
              AND (
                  COALESCE(partner.is_fuel_customer, FALSE)
                  OR COALESCE(partner.is_fuel_vendor, FALSE)
              )
          )
      );

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Partner was not found or is not an eligible Admin partner.');
        RETURN;
    END IF;

    WITH advance_payment_details AS (
        SELECT payment.id,
               payment.name,
               payment.payment_date,
               GREATEST(COALESCE(payment.amount, 0) - COALESCE(allocated.total_allocated, 0), 0)::NUMERIC AS available_amount
        FROM account_payment payment
        LEFT JOIN public.v_account_payment_allocated_totals allocated
          ON allocated.payment_id = payment.id
        LEFT JOIN account_payment_state_master payment_state
          ON payment_state.id = payment.state_id
        WHERE payment.mobile_user_id = v_partner_id
          AND COALESCE(payment.is_out, FALSE) = FALSE
          AND (
              NULLIF(LOWER(TRIM(payment.state)), '') = 'posted'
              OR NULLIF(LOWER(TRIM(payment_state.code)), '') = 'posted'
              OR NULLIF(LOWER(TRIM(payment_state.name)), '') = 'posted'
          )
          AND COALESCE(NULLIF(LOWER(TRIM(payment.state)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
          AND COALESCE(NULLIF(LOWER(TRIM(payment_state.code)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
          AND COALESCE(NULLIF(LOWER(TRIM(payment_state.name)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
    )
    SELECT COALESCE(SUM(details.available_amount), 0)::NUMERIC,
           COALESCE(
               jsonb_agg(
                   jsonb_build_object(
                       'id', details.id,
                       'name', details.name,
                       'available_amount', details.available_amount
                   )
                   ORDER BY details.payment_date, details.id
               ) FILTER (WHERE details.available_amount > 0),
               '[]'::JSONB
           )
    INTO v_advance_payment_amount, v_advance_payments
    FROM advance_payment_details details;

    WITH outstanding_bill_details AS (
        SELECT bill.id,
               bill.name,
               bill.move_date,
               SUM(public.get_account_move_line_residual(bill_line.id))::NUMERIC AS outstanding_amount
        FROM account_move bill
        JOIN account_move_type bill_type ON bill_type.id = bill.type_id
        JOIN account_move_state bill_state ON bill_state.id = bill.state_id
        JOIN account_move_line bill_line ON bill_line.move_id = bill.id
        JOIN account_account bill_account ON bill_account.id = bill_line.account_id
        JOIN account_type bill_account_type ON bill_account_type.id = bill_account.account_type_id
        WHERE bill.mobile_user_id = v_partner_id
          AND LOWER(TRIM(COALESCE(bill_type.code, bill_type.name, ''))) IN ('in_invoice', 'bill', 'vendor_bill', 'in_bill')
          AND LOWER(TRIM(COALESCE(bill_state.code, bill_state.name, ''))) IN ('posted', 'confirmed')
          AND LOWER(TRIM(COALESCE(bill_account_type.code, ''))) = 'liability_payable'
          AND COALESCE(bill_line.credit, 0) > 0
        GROUP BY bill.id
        HAVING SUM(public.get_account_move_line_residual(bill_line.id)) > 0
    )
    SELECT COALESCE(SUM(details.outstanding_amount), 0)::NUMERIC,
           COALESCE(
               jsonb_agg(
                   jsonb_build_object(
                       'id', details.id,
                       'name', details.name,
                       'outstanding_amount', details.outstanding_amount
                   )
                   ORDER BY details.move_date, details.id
               ) FILTER (WHERE details.outstanding_amount > 0),
               '[]'::JSONB
           )
    INTO v_outstanding_bill_amount, v_outstanding_bills
    FROM outstanding_bill_details details;

    WITH overdue_documents AS (
        SELECT
            invoice.id,
            invoice.name,
            invoice.ref AS reference,
            invoice.mobile_user_id AS partner_id,
            partner.name AS partner_name,
            NULL::INT AS industry_id,
            NULL::VARCHAR AS industry_name,
            invoice.move_date AS invoice_date,
            invoice.due_date,
            totals.amount_total,
            residual.outstanding_amount,
            'customer_invoice' AS document_type
        FROM account_move invoice
        JOIN account_move_type move_type ON move_type.id = invoice.type_id
        JOIN account_move_state move_state ON move_state.id = invoice.state_id
        JOIN mobile_users partner ON partner.id = invoice.mobile_user_id
        JOIN LATERAL (
            SELECT COALESCE(SUM(COALESCE(line.subtotal, 0)), 0)::NUMERIC AS amount_total
            FROM account_move_line line
            WHERE line.move_id = invoice.id
              AND COALESCE(line.exclude_from_invoice_tab, FALSE) = FALSE
        ) totals ON TRUE
        JOIN LATERAL (
            SELECT COALESCE(SUM(public.get_account_move_line_residual(line.id)), 0)::NUMERIC AS outstanding_amount
            FROM account_move_line line
            WHERE line.move_id = invoice.id
              AND LOWER(TRIM(COALESCE(line.line_type, ''))) = 'receivable'
              AND COALESCE(line.debit, 0) > COALESCE(line.credit, 0)
        ) residual ON TRUE
        WHERE invoice.mobile_user_id = v_partner_id
          AND invoice.due_date < CURRENT_DATE
          AND LOWER(TRIM(COALESCE(move_type.name, ''))) IN ('invoice', 'out_invoice', 'client_invoice')
          AND LOWER(TRIM(COALESCE(move_state.name, move_state.code, ''))) IN ('posted', 'confirmed')
          AND residual.outstanding_amount > 0

        UNION ALL

        SELECT
            entry.id,
            entry.name,
            entry.ref AS reference,
            v_partner_id AS partner_id,
            v_partner_name AS partner_name,
            NULL::INT AS industry_id,
            NULL::VARCHAR AS industry_name,
            entry.move_date AS invoice_date,
            entry_totals.due_date,
            entry_totals.amount_total,
            entry_totals.outstanding_amount,
            'direct_journal_entry' AS document_type
        FROM account_move entry
        JOIN account_move_type entry_type ON entry_type.id = entry.type_id
        JOIN account_move_state entry_state ON entry_state.id = entry.state_id
        JOIN LATERAL (
            SELECT
                MIN(line.date_maturity) AS due_date,
                COALESCE(SUM(
                    CASE WHEN COALESCE(line.debit, 0) > 0
                         THEN COALESCE(line.debit, 0)
                         ELSE -COALESCE(line.credit, 0) END
                ), 0)::NUMERIC AS amount_total,
                COALESCE(SUM(
                    CASE WHEN COALESCE(line.debit, 0) > 0
                         THEN public.get_account_move_line_residual(line.id)
                         ELSE -public.get_account_move_line_residual(line.id) END
                ), 0)::NUMERIC AS outstanding_amount
            FROM account_move_line line
            JOIN account_account line_account ON line_account.id = line.account_id
            JOIN account_type line_account_type ON line_account_type.id = line_account.account_type_id
            WHERE line.move_id = entry.id
              AND line.mobile_user_id = v_partner_id
              AND LOWER(TRIM(COALESCE(line_account_type.code, ''))) = 'asset_receivable'
              AND COALESCE(line.debit, 0) > COALESCE(line.credit, 0)
              AND public.get_account_move_line_residual(line.id) > 0
              AND (
                  (line.date_maturity IS NOT NULL AND line.date_maturity < CURRENT_DATE)
                  OR (line.date_maturity IS NULL AND entry.move_date <= CURRENT_DATE)
              )
        ) entry_totals ON TRUE
        WHERE (LOWER(TRIM(COALESCE(entry_type.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(entry_type.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(entry_state.code, ''))) IN ('posted', 'confirmed')
               OR LOWER(TRIM(COALESCE(entry_state.name, ''))) IN ('posted', 'confirmed'))
          -- Admin accounting scope: a manual Direct Journal Entry is never a
          -- client Industry operational transaction and carries no partner
          -- on its header.
          AND NOT EXISTS (SELECT 1 FROM account_payment payment WHERE payment.move_id = entry.id)
          AND entry.from_payment_type_id IS NULL
          AND entry.to_payment_type_id IS NULL
          AND entry.tax_statement_id IS NULL
          AND entry.statement_id IS NULL
          AND entry.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = entry.id AND tax_line.tax_statement_id IS NOT NULL
          )
          AND entry.subscription_id IS NULL
          AND entry.shift_id IS NULL
          AND entry.payment_history_id IS NULL
          AND entry.product_payment_history_id IS NULL
          AND entry.vehicle_id IS NULL
          AND entry.browser_id IS NULL
          AND entry.browser_day_id IS NULL
          AND entry.browser_payment_history_id IS NULL
          AND entry.daily_operation_id IS NULL
          AND entry.fuel_invoice_type_id IS NULL
          AND entry.split_id IS NULL
          AND COALESCE(entry.is_invoice_split, FALSE) = FALSE
          AND NOT EXISTS (
              SELECT 1 FROM public.get_client_net_off_entry_lines(entry.id, entry.industry_id, NULL)
          )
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
                  WHERE entry_line.move_id = entry.id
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
                  WHERE entry_line.move_id = entry.id
                    AND NOT EXISTS (SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id)
                    AND (
                        LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund')
                        OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'vendor bill')
                    )
              )
          )
          AND entry_totals.outstanding_amount <> 0
    ),
    eligible_overdue_direct_je_lines AS (
        SELECT DISTINCT
            document.id AS move_id,
            line.account_id
        FROM overdue_documents document
        JOIN account_move_line line ON line.move_id = document.id
        JOIN account_account line_account ON line_account.id = line.account_id
        JOIN account_type line_account_type ON line_account_type.id = line_account.account_type_id
        WHERE document.document_type = 'direct_journal_entry'
          AND document.outstanding_amount > 0
          AND line.mobile_user_id = v_partner_id
          AND LOWER(TRIM(COALESCE(line_account_type.code, ''))) = 'asset_receivable'
          AND COALESCE(line.debit, 0) > COALESCE(line.credit, 0)
          AND public.get_account_move_line_residual(line.id) > 0
    ),
    matching_journal_entries AS (
        SELECT
            entry.id AS move_id,
            COALESCE(NULLIF(TRIM(entry.ref), ''), entry.name) AS reference,
            COALESCE(entry_totals.available_amount, 0)::NUMERIC AS residual_amount,
            1 AS entry_count
        FROM account_move entry
        JOIN account_move_type entry_type ON entry_type.id = entry.type_id
        JOIN account_move_state entry_state ON entry_state.id = entry.state_id
        JOIN LATERAL (
            SELECT COALESCE(SUM(public.get_account_move_line_residual(line.id)), 0)::NUMERIC AS available_amount
            FROM account_move_line line
            JOIN account_account line_account ON line_account.id = line.account_id
            JOIN account_type line_account_type ON line_account_type.id = line_account.account_type_id
            WHERE line.move_id = entry.id
              AND line.mobile_user_id = v_partner_id
              AND LOWER(TRIM(COALESCE(line_account_type.code, ''))) = 'asset_receivable'
              AND COALESCE(line.credit, 0) > COALESCE(line.debit, 0)
              AND public.get_account_move_line_residual(line.id) > 0
              AND EXISTS (
                  SELECT 1
                  FROM eligible_overdue_direct_je_lines overdue_line
                  WHERE overdue_line.move_id <> entry.id
                    AND overdue_line.account_id = line.account_id
              )
        ) entry_totals ON TRUE
        WHERE
            TRUE
          AND (LOWER(TRIM(COALESCE(entry_type.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(entry_type.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(entry_state.code, ''))) IN ('posted', 'confirmed')
               OR LOWER(TRIM(COALESCE(entry_state.name, ''))) IN ('posted', 'confirmed'))
          AND NOT EXISTS (SELECT 1 FROM account_payment payment WHERE payment.move_id = entry.id)
          AND entry.from_payment_type_id IS NULL
          AND entry.to_payment_type_id IS NULL
          AND entry.tax_statement_id IS NULL
          AND entry.statement_id IS NULL
          AND entry.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = entry.id AND tax_line.tax_statement_id IS NOT NULL
          )
          AND entry.subscription_id IS NULL
          AND entry.shift_id IS NULL
          AND entry.payment_history_id IS NULL
          AND entry.product_payment_history_id IS NULL
          AND entry.vehicle_id IS NULL
          AND entry.browser_id IS NULL
          AND entry.browser_day_id IS NULL
          AND entry.browser_payment_history_id IS NULL
          AND entry.daily_operation_id IS NULL
          AND entry.fuel_invoice_type_id IS NULL
          AND entry.split_id IS NULL
          AND COALESCE(entry.is_invoice_split, FALSE) = FALSE
          AND NOT EXISTS (
              SELECT 1 FROM public.get_client_net_off_entry_lines(entry.id, entry.industry_id, NULL)
          )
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
                  WHERE entry_line.move_id = entry.id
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
                  WHERE entry_line.move_id = entry.id
                    AND NOT EXISTS (SELECT 1 FROM account_payment peer_payment WHERE peer_payment.move_id = peer_move.id)
                    AND (
                        LOWER(TRIM(COALESCE(peer_type.code, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund')
                        OR LOWER(TRIM(COALESCE(peer_type.name, ''))) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill', 'in_refund', 'vendor bill')
                    )
              )
          )
          AND entry_totals.available_amount > 0
          AND NOT EXISTS (
              SELECT 1 FROM overdue_documents document
              WHERE document.document_type = 'direct_journal_entry'
                AND document.outstanding_amount > 0
                AND document.id = entry.id
          )
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', documents.id,
        'name', documents.name,
        'reference', documents.reference,
        'partner_id', documents.partner_id,
        'partner_name', documents.partner_name,
        'industry_id', documents.industry_id,
        'industry_name', documents.industry_name,
        'invoice_date', documents.invoice_date,
        'due_date', documents.due_date,
        'amount_total', documents.amount_total,
        'outstanding_amount', documents.outstanding_amount
    ) ORDER BY documents.due_date, documents.id), '[]'::JSONB),
        COALESCE(BOOL_OR(
            documents.document_type = 'customer_invoice'
            AND documents.outstanding_amount > 0
        ), FALSE),
        COALESCE(BOOL_OR(
            documents.document_type = 'direct_journal_entry'
            AND documents.outstanding_amount > 0
        ), FALSE),
        (SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'move_id', matching.move_id,
            'reference', matching.reference,
            'residual_amount', matching.residual_amount,
            'entry_count', matching.entry_count
        ) ORDER BY matching.move_id), '[]'::JSONB) FROM matching_journal_entries matching),
        (SELECT COALESCE(SUM(matching.residual_amount), 0)::NUMERIC FROM matching_journal_entries matching),
        (SELECT EXISTS (SELECT 1 FROM matching_journal_entries matching))
    INTO v_data, v_has_overdue_receivable_invoice, v_has_overdue_debit_direct_je, v_matching_journal_entries, v_matching_journal_entry_amount, v_has_matching_journal_entry
    FROM overdue_documents documents;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'partner_id', v_partner_id,
        'partner_name', v_partner_name,
        'partner_street', v_partner_street,
        'partner_city_name', v_partner_city_name,
        'partner_state_name', v_partner_state_name,
        'partner_country_name', v_partner_country_name,
        'data', v_data,
        'has_overdue_receivable_invoice', v_has_overdue_receivable_invoice,
        'has_overdue_debit_direct_je', v_has_overdue_debit_direct_je,
        'has_advance_payment', v_advance_payment_amount > 0,
        'advance_payment_amount', v_advance_payment_amount,
        'has_outstanding_bill', v_outstanding_bill_amount > 0,
        'outstanding_bill_amount', v_outstanding_bill_amount,
        'advance_payments', v_advance_payments,
        'outstanding_bills', v_outstanding_bills,
        'has_matching_journal_entry', v_has_matching_journal_entry,
        'matching_journal_entry_amount', v_matching_journal_entry_amount,
        'matching_journal_entries', v_matching_journal_entries
    );
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to retrieve overdue invoices.');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_admin_partner_ledger(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_start_date DATE;
    v_end_date DATE;
    v_include_draft BOOLEAN := FALSE;
    v_account_types_json JSONB;
    v_account_types TEXT[] := ARRAY['receivable', 'payable'];
    v_account_classifications_json JSONB;
    v_account_classifications TEXT[] := ARRAY[]::TEXT[];
    v_partner_ids_json JSONB;
    v_partner_ids INT[] := ARRAY[]::INT[];
    v_data JSONB;
    v_grand_total JSONB;
BEGIN
    IF local_result ? 'include_draft'
       AND jsonb_typeof(local_result->'include_draft') <> 'boolean' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'include_draft must be a boolean.');
        RETURN;
    END IF;
    v_include_draft := COALESCE((local_result->>'include_draft')::BOOLEAN, FALSE);

    v_partner_ids_json := NULLIF(local_result->'partner_ids', 'null'::JSONB);
    IF v_partner_ids_json IS NOT NULL THEN
        IF jsonb_typeof(v_partner_ids_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'partner_ids must be an array of positive partner IDs.');
            RETURN;
        END IF;
        IF EXISTS (
            SELECT 1 FROM jsonb_array_elements(v_partner_ids_json) AS requested_partner(value)
            WHERE jsonb_typeof(value) <> 'number'
               OR (value #>> '{}') !~ '^[1-9][0-9]*$'
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'partner_ids must contain only positive integer IDs.');
            RETURN;
        END IF;
        BEGIN
            SELECT COALESCE(ARRAY_AGG(DISTINCT partner_id::INT ORDER BY partner_id::INT), ARRAY[]::INT[])
            INTO v_partner_ids
            FROM jsonb_array_elements_text(v_partner_ids_json) AS requested_partner(partner_id);
        EXCEPTION WHEN numeric_value_out_of_range THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'partner_ids contains an invalid partner ID.');
            RETURN;
        END;

        IF EXISTS (
            SELECT 1
            FROM unnest(v_partner_ids) requested(id)
            LEFT JOIN mobile_users partner ON partner.id = requested.id
            LEFT JOIN user_type partner_type ON partner_type.id = partner.type_id
            WHERE partner.id IS NULL
               OR NOT (
                   (LOWER(partner_type.name) = 'client' AND partner.is_dealer IS TRUE)
                   OR (
                       LOWER(partner_type.name) = 'admin'
                       AND (
                           COALESCE(partner.is_fuel_customer, FALSE) IS TRUE
                           OR COALESCE(partner.is_fuel_vendor, FALSE) IS TRUE
                       )
                   )
               )
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'One or more selected partners are invalid.');
            RETURN;
        END IF;
    END IF;

    BEGIN
        v_start_date := NULLIF(local_result->>'start_date', '')::DATE;
        v_end_date := NULLIF(local_result->>'end_date', '')::DATE;
    EXCEPTION
        WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'start_date and end_date must be valid dates in YYYY-MM-DD format.');
            RETURN;
    END;

    IF (v_start_date IS NULL) <> (v_end_date IS NULL) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Both start_date and end_date are required when filtering by date.');
        RETURN;
    END IF;

    IF v_start_date > v_end_date THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'start_date cannot be greater than end_date.');
        RETURN;
    END IF;

    v_account_types_json := NULLIF(local_result->'account_types', 'null'::JSONB);
    IF v_account_types_json IS NOT NULL THEN
        IF jsonb_typeof(v_account_types_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_types must be an array containing receivable and/or payable.');
            RETURN;
        END IF;

        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_account_types_json) AS requested_type(value)
            WHERE jsonb_typeof(value) <> 'string'
               OR LOWER(BTRIM(value #>> '{}')) NOT IN ('receivable', 'payable')
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_types may contain only receivable and payable.');
            RETURN;
        END IF;

        SELECT COALESCE(
            ARRAY_AGG(DISTINCT LOWER(BTRIM(value)) ORDER BY LOWER(BTRIM(value))),
            ARRAY[]::TEXT[]
        )
        INTO v_account_types
        FROM jsonb_array_elements_text(v_account_types_json) AS requested_type(value);
    END IF;

    v_account_classifications_json := NULLIF(local_result->'account_classifications', 'null'::JSONB);
    IF v_account_classifications_json IS NOT NULL THEN
        IF jsonb_typeof(v_account_classifications_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_classifications must be an array containing receivable, non_trade_receivable, payable, and/or non_trade_payable.');
            RETURN;
        END IF;

        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_account_classifications_json) AS requested_classification(value)
            WHERE jsonb_typeof(value) <> 'string'
               OR LOWER(BTRIM(value #>> '{}')) NOT IN ('receivable', 'non_trade_receivable', 'payable', 'non_trade_payable')
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_classifications may contain only receivable, non_trade_receivable, payable, and non_trade_payable.');
            RETURN;
        END IF;

        SELECT COALESCE(
            ARRAY_AGG(DISTINCT LOWER(BTRIM(value)) ORDER BY LOWER(BTRIM(value))),
            ARRAY[]::TEXT[]
        )
        INTO v_account_classifications
        FROM jsonb_array_elements_text(v_account_classifications_json) AS requested_classification(value);
    END IF;

    WITH payment_moves AS (
        SELECT
            m.id AS move_id,
            m.move_date,
            m.due_date,
            m.name AS move_name,
            m.ref AS move_reference,
            m.type_id,
            m.mobile_user_id AS move_partner_id,
            m.subscription_id,
            m.industry_id,
            amt.name AS move_type_name,
            ams.name AS move_state_name,
            ams.code AS move_state_code,
            (EXISTS (SELECT 1 FROM account_payment ap_any WHERE ap_any.move_id = m.id)) AS has_payment_record,
            p.id AS payment_id,
            p.name AS payment_name,
            p.payment_date,
            p.payment_type_id,
            p.state AS payment_state,
            p.payment_state_name,
            p.payment_state_code,
            pt.name AS payment_type_name,
            payment_linked_references.linked_reference_list,
            direct_entry.is_direct_journal_entry,
            netting_entry.is_netting_off_journal_entry,
            mu.id AS partner_id,
            mu.name AS partner_name,
            partner_user_type.name AS partner_user_type_name,
            mu.is_dealer,
            mu.is_fuel_customer,
            mu.is_fuel_vendor,
            mu.account_receivable_id,
            mu.account_payable_id,
            station_owner.default_account_receivable_id AS owner_receivable_account_id,
            station_owner.default_account_payable_id AS owner_payable_account_id,
            aml.id AS move_line_id,
            aml.line_type,
            aml.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            aml.debit,
            aml.credit
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN mobile_users mu ON mu.id = aml.mobile_user_id
        JOIN user_type partner_user_type ON partner_user_type.id = mu.type_id
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        LEFT JOIN LATERAL (
            SELECT sub.mobile_user_id
            FROM subscriptions sub
            WHERE sub.id = m.subscription_id
              AND sub.industry_id = m.industry_id
            ORDER BY sub.id
            LIMIT 1
        ) move_subscription_owner ON TRUE
        LEFT JOIN LATERAL (
            SELECT sub.mobile_user_id
            FROM subscriptions sub
            LEFT JOIN subscriptions_status_master sub_status ON sub_status.id = sub.status_id
            WHERE sub.industry_id = m.industry_id
            ORDER BY
                CASE
                    WHEN LOWER(TRIM(COALESCE(sub_status.name, ''))) IN ('active', 'live')
                     AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date THEN 0
                    ELSE 1
                END,
                COALESCE(sub.start_date, sub.create_date) DESC NULLS LAST,
                sub.start_date DESC NULLS LAST,
                sub.create_date DESC NULLS LAST,
                sub.id DESC
            LIMIT 1
        ) station_subscription_owner ON TRUE
        LEFT JOIN mobile_users station_owner
          ON station_owner.id = COALESCE(move_subscription_owner.mobile_user_id, station_subscription_owner.mobile_user_id)
        LEFT JOIN LATERAL (
            SELECT
                ap.*,
                aps.name AS payment_state_name,
                aps.code AS payment_state_code
            FROM account_payment ap
            LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
            WHERE ap.move_id = m.id
              AND (LOWER(TRIM(COALESCE(amt.name, ''))) = 'journal entry'
                   OR LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry')
              AND (
                  (
                      (
                          NULLIF(LOWER(TRIM(ap.state)), '') = 'posted'
                          OR NULLIF(LOWER(TRIM(aps.code)), '') = 'posted'
                          OR NULLIF(LOWER(TRIM(aps.name)), '') = 'posted'
                      )
                      AND COALESCE(NULLIF(LOWER(TRIM(ap.state)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                      AND COALESCE(NULLIF(LOWER(TRIM(aps.code)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                      AND COALESCE(NULLIF(LOWER(TRIM(aps.name)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                  )
                  OR
                  (
                      v_include_draft
                      AND (
                          NULLIF(LOWER(TRIM(ap.state)), '') = 'draft'
                          OR NULLIF(LOWER(TRIM(aps.code)), '') = 'draft'
                          OR NULLIF(LOWER(TRIM(aps.name)), '') = 'draft'
                      )
                      AND COALESCE(NULLIF(LOWER(TRIM(ap.state)), ''), '') NOT IN ('posted', 'cancel', 'cancelled', 'canceled')
                      AND COALESCE(NULLIF(LOWER(TRIM(aps.code)), ''), '') NOT IN ('posted', 'cancel', 'cancelled', 'canceled')
                      AND COALESCE(NULLIF(LOWER(TRIM(aps.name)), ''), '') NOT IN ('posted', 'cancel', 'cancelled', 'canceled')
                  )
              )
            ORDER BY ap.id
            LIMIT 1
        ) p ON TRUE
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN LATERAL (
            SELECT STRING_AGG(linked_references.reference, ', ' ORDER BY linked_references.reference) AS linked_reference_list
            FROM (
                SELECT DISTINCT
                    COALESCE(
                        NULLIF(BTRIM(linked_move.name), ''),
                        NULLIF(BTRIM(linked_move.ref), '')
                    ) AS reference
                FROM account_partial_reconcile pr
                JOIN account_move_line linked_line ON linked_line.id = CASE
                    WHEN COALESCE(aml.credit, 0) > 0 THEN pr.debit_move_line_id
                    WHEN COALESCE(aml.debit, 0) > 0 THEN pr.credit_move_line_id
                END
                JOIN account_move linked_move ON linked_move.id = linked_line.move_id
                JOIN account_move_type linked_type ON linked_type.id = linked_move.type_id
                JOIN account_move_state linked_state ON linked_state.id = linked_move.state_id
                WHERE p.id IS NOT NULL
                  AND (
                      v_start_date IS NULL
                      OR p.payment_date BETWEEN v_start_date AND v_end_date
                  )
                  AND (
                      (COALESCE(aml.credit, 0) > 0 AND pr.credit_move_line_id = aml.id)
                      OR
                      (COALESCE(aml.debit, 0) > 0 AND pr.debit_move_line_id = aml.id)
                  )
                  AND linked_line.id <> aml.id
                  AND linked_line.mobile_user_id = aml.mobile_user_id
                  AND linked_line.line_type IN ('receivable', 'payable')
                  AND LOWER(TRIM(COALESCE(linked_type.name, ''))) IN ('invoice', 'bill')
                  AND (
                      LOWER(TRIM(COALESCE(linked_state.name, ''))) = 'confirmed'
                      OR LOWER(TRIM(COALESCE(linked_state.code, ''))) = 'confirmed'
                  )
                  AND LOWER(TRIM(COALESCE(linked_state.name, ''))) NOT IN ('draft', 'cancelled', 'canceled')
                  AND LOWER(TRIM(COALESCE(linked_state.code, ''))) NOT IN ('draft', 'cancelled', 'canceled')
                  AND COALESCE(
                      NULLIF(BTRIM(linked_move.name), ''),
                      NULLIF(BTRIM(linked_move.ref), '')
                  ) IS NOT NULL
            ) linked_references
        ) payment_linked_references ON TRUE
        CROSS JOIN LATERAL (
            SELECT EXISTS (
                SELECT 1
                FROM public.get_client_net_off_entry_lines(m.id, m.industry_id, NULL)
            ) AS is_netting_off_journal_entry
        ) netting_entry
        CROSS JOIN LATERAL (
            SELECT
                (
                    (
                        LOWER(TRIM(COALESCE(amt.name, ''))) IN ('entry', 'journal entry')
                        OR LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
                    )
                    AND p.id IS NULL
                    AND NOT EXISTS (
                        SELECT 1 FROM account_payment ap_manual WHERE ap_manual.move_id = m.id
                    )
                    AND m.from_payment_type_id IS NULL
                    AND m.to_payment_type_id IS NULL
                    AND m.payment_history_id IS NULL
                    AND m.product_payment_history_id IS NULL
                    AND m.vehicle_id IS NULL
                    AND m.shift_id IS NULL
                    AND m.browser_id IS NULL
                    AND m.browser_day_id IS NULL
                    AND m.daily_operation_id IS NULL
                    AND m.fuel_invoice_type_id IS NULL
                    AND m.subscription_id IS NULL
                    AND m.split_id IS NULL
                    AND COALESCE(m.is_invoice_split, FALSE) IS FALSE
                    AND m.statement_id IS NULL
                    AND m.tax_statement_id IS NULL
                    AND m.reversed_entry_id IS NULL
                    AND m.mobile_user_id IS NULL
                    AND NOT netting_entry.is_netting_off_journal_entry
                ) AS is_direct_journal_entry
        ) direct_entry
        WHERE (
              (LOWER(partner_user_type.name) = 'client' AND mu.is_dealer IS TRUE)
              OR (
                  LOWER(partner_user_type.name) = 'admin'
                  AND (
                      COALESCE(mu.is_fuel_customer, FALSE) IS TRUE
                      OR COALESCE(mu.is_fuel_vendor, FALSE) IS TRUE
                  )
              )
          )
          AND (cardinality(v_partner_ids) = 0 OR mu.id = ANY(v_partner_ids))
          AND (
              (
                  (LOWER(TRIM(COALESCE(ams.name, ''))) = 'confirmed'
                   OR LOWER(TRIM(COALESCE(ams.code, ''))) = 'confirmed')
                  AND LOWER(TRIM(COALESCE(ams.name, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                  AND LOWER(TRIM(COALESCE(ams.code, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
              )
              OR
              (
                  v_include_draft
                  AND (LOWER(TRIM(COALESCE(ams.name, ''))) = 'draft'
                       OR LOWER(TRIM(COALESCE(ams.code, ''))) = 'draft')
                  AND LOWER(TRIM(COALESCE(ams.name, ''))) NOT IN ('confirmed', 'cancel', 'cancelled', 'canceled')
                  AND LOWER(TRIM(COALESCE(ams.code, ''))) NOT IN ('confirmed', 'cancel', 'cancelled', 'canceled')
              )
          )
          AND (
              LOWER(TRIM(COALESCE(amt.name, ''))) IN ('invoice', 'bill')
              OR
              (EXISTS (SELECT 1 FROM account_payment ap_any WHERE ap_any.move_id = m.id)
               AND p.id IS NOT NULL
               AND (LOWER(TRIM(COALESCE(amt.name, ''))) = 'journal entry'
                    OR LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'))
              OR direct_entry.is_direct_journal_entry
              OR netting_entry.is_netting_off_journal_entry
          )
          AND aml.line_type IN ('receivable', 'payable')
          AND (cardinality(v_account_types) = 0 OR aml.line_type = ANY(v_account_types))
          AND (
              cardinality(v_account_classifications) = 0
              OR ('receivable' = ANY(v_account_classifications)
                  AND aml.line_type = 'receivable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS FALSE)
              OR ('non_trade_receivable' = ANY(v_account_classifications)
                  AND aml.line_type = 'receivable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS TRUE)
              OR ('payable' = ANY(v_account_classifications)
                  AND aml.line_type = 'payable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS FALSE)
              OR ('non_trade_payable' = ANY(v_account_classifications)
                  AND aml.line_type = 'payable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS TRUE)
          )
          AND (
              (aml.line_type = 'receivable' AND at.code = 'asset_receivable')
              OR
              (aml.line_type = 'payable' AND at.code = 'liability_payable')
          )
          AND (
              (LOWER(TRIM(COALESCE(amt.name, ''))) = 'invoice'
               AND aml.line_type = 'receivable'
               AND (
                   COALESCE(mu.is_fuel_customer, FALSE)
                   OR (LOWER(partner_user_type.name) = 'client' AND mu.is_dealer IS TRUE)
               ))
              OR
              (LOWER(TRIM(COALESCE(amt.name, ''))) = 'bill'
               AND aml.line_type = 'payable'
               AND COALESCE(mu.is_fuel_vendor, FALSE))
              OR
              (p.id IS NOT NULL
               AND aml.line_type = 'receivable'
               AND COALESCE(aml.credit, 0) > 0)
              OR
              (p.id IS NOT NULL
               AND aml.line_type = 'payable'
               AND COALESCE(aml.debit, 0) > 0)
              OR
              (direct_entry.is_direct_journal_entry
               AND aml.line_type = 'receivable')
              OR
              (direct_entry.is_direct_journal_entry
               AND aml.line_type = 'payable')
              OR
              (netting_entry.is_netting_off_journal_entry
               AND aml.line_type = 'receivable')
              OR
              (netting_entry.is_netting_off_journal_entry
               AND aml.line_type = 'payable')
          )
    ),
    eligible_lines AS (
        SELECT
            move_line_id,
            move_id,
            CASE WHEN payment_id IS NOT NULL THEN payment_date ELSE move_date END AS transaction_date,
            due_date,
            partner_id,
            partner_name,
            CASE
                WHEN payment_id IS NOT NULL AND line_type = 'receivable' AND COALESCE(credit, 0) > 0 THEN 'customer'
                WHEN payment_id IS NOT NULL AND line_type = 'payable' AND COALESCE(debit, 0) > 0 THEN 'vendor'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'invoice' THEN 'customer'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'bill' THEN 'vendor'
                WHEN is_netting_off_journal_entry AND line_type = 'receivable' THEN 'customer'
                WHEN is_netting_off_journal_entry AND line_type = 'payable' THEN 'vendor'
                WHEN is_direct_journal_entry AND line_type = 'receivable' THEN 'customer'
                WHEN is_direct_journal_entry AND line_type = 'payable' THEN 'vendor'
            END AS partner_type,
            CASE WHEN line_type = 'receivable' THEN 'receivable' ELSE 'payable' END AS ledger_account_type,
            CASE
                WHEN payment_id IS NOT NULL AND line_type = 'receivable' AND COALESCE(credit, 0) > 0 THEN 'customer_payment'
                WHEN payment_id IS NOT NULL AND line_type = 'payable' AND COALESCE(debit, 0) > 0 THEN 'vendor_payment'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'invoice' THEN 'customer_invoice'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'bill' THEN 'vendor_bill'
                WHEN is_netting_off_journal_entry THEN 'netting_off_journal_entry'
                WHEN is_direct_journal_entry THEN 'manual_journal_entry'
            END AS transaction_type,
            CASE
                WHEN payment_id IS NOT NULL AND line_type = 'receivable' THEN COALESCE(payment_type_name, 'Customer Payments')
                WHEN payment_id IS NOT NULL AND line_type = 'payable' THEN COALESCE(payment_type_name, 'Vendor Payments')
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'bill' THEN 'Vendor Bills'
                WHEN is_direct_journal_entry OR is_netting_off_journal_entry THEN 'Journal Entries'
                ELSE 'Customer Invoices'
            END AS journal_label,
            CASE WHEN payment_id IS NOT NULL THEN
                     COALESCE(payment_name, move_name)
                     || CASE
                         WHEN linked_reference_list IS NOT NULL THEN ' (' || linked_reference_list || ')'
                         ELSE ''
                     END
                 ELSE COALESCE(move_name, move_reference)
            END AS reference,
            account_id,
            account_name,
            account_code,
            ROUND(COALESCE(debit, 0)::NUMERIC, 2) AS debit,
            ROUND(COALESCE(credit, 0)::NUMERIC, 2) AS credit
        FROM payment_moves
        WHERE partner_id IS NOT NULL
    ),
    historical_lines AS (
        SELECT *
        FROM eligible_lines
        WHERE v_start_date IS NOT NULL
          AND transaction_date < v_start_date
          AND partner_type IS NOT NULL
          AND transaction_type IS NOT NULL
    ),
    period_lines AS (
        SELECT *
        FROM eligible_lines
        WHERE (
                (v_start_date IS NULL AND v_end_date IS NULL)
                OR transaction_date BETWEEN v_start_date AND v_end_date
              )
          AND partner_type IS NOT NULL
          AND transaction_type IS NOT NULL
    ),
    initial_balances AS (
        SELECT
            partner_id,
            partner_name,
            SUM(debit - credit) AS initial_balance
        FROM historical_lines
        GROUP BY partner_id, partner_name
    ),
    running_lines AS (
        SELECT
            period_lines.*,
            COALESCE(initial_balances.initial_balance, 0)
            + SUM(debit - credit) OVER (
                PARTITION BY period_lines.partner_id
                ORDER BY transaction_date NULLS FIRST, move_id, move_line_id
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
            ) AS running_balance
        FROM period_lines
        LEFT JOIN initial_balances
          ON initial_balances.partner_id = period_lines.partner_id
         AND initial_balances.partner_name = period_lines.partner_name
        WHERE period_lines.partner_type IS NOT NULL AND period_lines.transaction_type IS NOT NULL
    ),
    partner_groups AS (
        SELECT
            partner_id,
            partner_name,
            jsonb_agg(
                jsonb_build_object(
                    'move_line_id', move_line_id,
                    'move_id', move_id,
                    'date', transaction_date,
                    'transaction_type', transaction_type,
                    'transaction_type_display', CASE transaction_type
                        WHEN 'customer_invoice' THEN 'Invoice'
                        WHEN 'vendor_bill' THEN 'Bill'
                        WHEN 'customer_payment' THEN 'Invoice Payment'
                        WHEN 'vendor_payment' THEN 'Bill Payment'
                        WHEN 'manual_journal_entry' THEN 'Journal Entry'
                        WHEN 'netting_off_journal_entry' THEN 'Netting Off'
                        ELSE NULL
                    END,
                    'due_date', due_date,
                    'journal', journal_label,
                    'reference', reference,
                    'account_id', account_id,
                    'account_name', account_name,
                    'account_code', account_code,
                    'debit', debit,
                    'credit', credit,
                    'balance', running_balance
                ) ORDER BY transaction_date NULLS FIRST, move_id, move_line_id
            ) AS transactions,
            SUM(debit) AS total_debit,
            SUM(credit) AS total_credit
        FROM running_lines
        GROUP BY partner_id, partner_name
    ),
    partner_scope AS (
        SELECT partner_id, partner_name FROM historical_lines
        UNION
        SELECT partner_id, partner_name FROM period_lines
    ),
    partner_totals AS (
        SELECT
            partner_scope.partner_id,
            partner_scope.partner_name,
            COALESCE(initial_balances.initial_balance, 0) AS initial_balance,
            COALESCE(partner_groups.total_debit, 0) AS total_debit,
            COALESCE(partner_groups.total_credit, 0) AS total_credit,
            COALESCE(initial_balances.initial_balance, 0)
                + COALESCE(partner_groups.total_debit, 0)
                - COALESCE(partner_groups.total_credit, 0) AS closing_balance,
            COALESCE(partner_groups.transactions, '[]'::JSONB) AS transactions
        FROM partner_scope
        LEFT JOIN initial_balances
          ON initial_balances.partner_id = partner_scope.partner_id
         AND initial_balances.partner_name = partner_scope.partner_name
        LEFT JOIN partner_groups
          ON partner_groups.partner_id = partner_scope.partner_id
         AND partner_groups.partner_name = partner_scope.partner_name
    ),
    visible_partner_totals AS (
        SELECT partner_totals.*
        FROM partner_totals
        WHERE EXISTS (
            SELECT 1
            FROM period_lines
            WHERE period_lines.partner_id = partner_totals.partner_id
        )
        OR COALESCE(partner_totals.initial_balance, 0) <> 0
    ),
    grand_totals AS (
        SELECT jsonb_build_object(
            'initial_balance', COALESCE(SUM(initial_balance), 0),
            'total_debit', COALESCE(SUM(total_debit), 0),
            'total_credit', COALESCE(SUM(total_credit), 0),
            'balance', COALESCE(SUM(closing_balance), 0),
            'closing_balance', COALESCE(SUM(closing_balance), 0)
        ) AS total
        FROM visible_partner_totals
    )
    SELECT
        COALESCE(
            (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'partner_id', partner_id,
                        'partner_name', partner_name,
                        'initial_balance', initial_balance,
                        'transactions', transactions,
                        'subtotal', jsonb_build_object(
                            'initial_balance', initial_balance,
                            'total_debit', total_debit,
                            'total_credit', total_credit,
                            'balance', closing_balance,
                            'closing_balance', closing_balance
                        )
                    ) ORDER BY LOWER(COALESCE(partner_name, '')), partner_id
                )
                FROM visible_partner_totals
            ),
            '[]'::JSONB
        ),
        total
    INTO v_data, v_grand_total
    FROM grand_totals;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'grand_total', v_grand_total,
        'data', v_data
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to retrieve partner ledger.');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_admin_partners(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_data JSONB;
BEGIN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', partner.id,
        'name', partner.name,
        'is_fuel_customer', COALESCE(partner.is_fuel_customer, FALSE),
        'is_fuel_vendor', COALESCE(partner.is_fuel_vendor, FALSE)
    ) ORDER BY LOWER(COALESCE(partner.name, '')), partner.id), '[]'::JSONB)
    INTO v_data
    FROM (
        SELECT DISTINCT
            mu.id,
            mu.name,
            COALESCE(mu.is_fuel_customer, FALSE) AS is_fuel_customer,
            COALESCE(mu.is_fuel_vendor, FALSE) AS is_fuel_vendor
        FROM mobile_users mu
        JOIN user_type partner_type ON partner_type.id = mu.type_id
        WHERE (
            LOWER(partner_type.name) = 'admin'
            AND (
                COALESCE(mu.is_fuel_customer, FALSE) IS TRUE
                OR COALESCE(mu.is_fuel_vendor, FALSE) IS TRUE
            )
        )
        OR (
            LOWER(partner_type.name) = 'client'
            AND mu.is_dealer IS TRUE
        )
    ) partner;

    result := jsonb_build_object('code', 0, 'status', TRUE, 'data', v_data);
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to retrieve partner list.');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_admin_payment_term_dropdown(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object('id', t.id, 'name', t.name, 'days', t.days)
        ORDER BY t.id ASC
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name, days
        FROM account_payment_term
        WHERE industry_id IS NULL
          AND COALESCE(is_template, FALSE) = FALSE
        ORDER BY id ASC
    ) t;

    result := jsonb_build_object('code', 0, 'status', true, 'data', records);
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_admin_payment_term_list(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COUNT(id)
    INTO total_records
    FROM public.account_payment_term
    WHERE industry_id IS NULL
      AND COALESCE(is_template, FALSE) = FALSE
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.id), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name, days, industry_id, is_template
        FROM account_payment_term
        WHERE industry_id IS NULL
          AND COALESCE(is_template, FALSE) = FALSE
          AND (search_word IS NULL OR name ILIKE '%' || search_word || '%')
        ORDER BY id ASC
        LIMIT limit_value OFFSET offset_value
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', total_records,
        'total_pages', total_pages,
        'page_size', limit_value,
        'data', records
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_client_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    CALL public.get_client_default_accounts(result);
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_client_default_accounts(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_customer_id INT;
    v_rec RECORD;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    SELECT sub.mobile_user_id INTO v_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) = 'active'
      AND sub.mobile_user_id IS NOT NULL;

    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No active subscription customer was found for this Industry.');
        RETURN;
    END IF;

    SELECT
        v_industry_id AS industry_id,
        mu.id AS customer_id,
        mu.default_sales_account_id,
        aa_sales.name AS default_sales_account_name,
        aa_sales.code AS default_sales_account_code,
        mu.default_purchase_account_id,
        aa_purch.name AS default_purchase_account_name,
        aa_purch.code AS default_purchase_account_code,
        mu.default_account_receivable_id,
        aa_rec.name AS default_account_receivable_name,
        aa_rec.code AS default_account_receivable_code,
        mu.default_account_payable_id,
        aa_pay.name AS default_account_payable_name,
        aa_pay.code AS default_account_payable_code,
        mu.default_account_tax_received_id,
        aa_tax_rec.name AS default_account_tax_received_name,
        aa_tax_rec.code AS default_account_tax_received_code,
        mu.default_account_tax_paid_id,
        aa_tax_paid.name AS default_account_tax_paid_name,
        aa_tax_paid.code AS default_account_tax_paid_code,
        mu.default_payment_account_id,
        aa_paym.name AS default_payment_account_name,
        aa_paym.code AS default_payment_account_code,
        mu.default_inventory_account_id,
        aa_inv.name AS default_inventory_account_name,
        aa_inv.code AS default_inventory_account_code,
        mu.default_cogs_account_id,
        aa_cogs.name AS default_cogs_account_name,
        aa_cogs.code AS default_cogs_account_code
    INTO v_rec
    FROM mobile_users mu
    LEFT JOIN account_account aa_sales ON aa_sales.id = mu.default_sales_account_id
    LEFT JOIN account_account aa_purch ON aa_purch.id = mu.default_purchase_account_id
    LEFT JOIN account_account aa_rec ON aa_rec.id = mu.default_account_receivable_id
    LEFT JOIN account_account aa_pay ON aa_pay.id = mu.default_account_payable_id
    LEFT JOIN account_account aa_tax_rec ON aa_tax_rec.id = mu.default_account_tax_received_id
    LEFT JOIN account_account aa_tax_paid ON aa_tax_paid.id = mu.default_account_tax_paid_id
    LEFT JOIN account_account aa_paym ON aa_paym.id = mu.default_payment_account_id
    LEFT JOIN account_account aa_inv ON aa_inv.id = mu.default_inventory_account_id
    LEFT JOIN account_account aa_cogs ON aa_cogs.id = mu.default_cogs_account_id
    WHERE mu.id = v_customer_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'industry_id', v_rec.industry_id,
            'customer_id', v_rec.customer_id,
            'default_sales_account_id', v_rec.default_sales_account_id,
            'default_sales_account_name', v_rec.default_sales_account_name,
            'default_sales_account_code', v_rec.default_sales_account_code,
            'default_purchase_account_id', v_rec.default_purchase_account_id,
            'default_purchase_account_name', v_rec.default_purchase_account_name,
            'default_purchase_account_code', v_rec.default_purchase_account_code,
            'default_account_receivable_id', v_rec.default_account_receivable_id,
            'default_account_receivable_name', v_rec.default_account_receivable_name,
            'default_account_receivable_code', v_rec.default_account_receivable_code,
            'default_account_payable_id', v_rec.default_account_payable_id,
            'default_account_payable_name', v_rec.default_account_payable_name,
            'default_account_payable_code', v_rec.default_account_payable_code,
            'default_account_tax_received_id', v_rec.default_account_tax_received_id,
            'default_account_tax_received_name', v_rec.default_account_tax_received_name,
            'default_account_tax_received_code', v_rec.default_account_tax_received_code,
            'default_account_tax_paid_id', v_rec.default_account_tax_paid_id,
            'default_account_tax_paid_name', v_rec.default_account_tax_paid_name,
            'default_account_tax_paid_code', v_rec.default_account_tax_paid_code,
            'default_payment_account_id', v_rec.default_payment_account_id,
            'default_payment_account_name', v_rec.default_payment_account_name,
            'default_payment_account_code', v_rec.default_payment_account_code,
            'default_inventory_account_id', v_rec.default_inventory_account_id,
            'default_inventory_account_name', v_rec.default_inventory_account_name,
            'default_inventory_account_code', v_rec.default_inventory_account_code,
            'default_cogs_account_id', v_rec.default_cogs_account_id,
            'default_cogs_account_name', v_rec.default_cogs_account_name,
            'default_cogs_account_code', v_rec.default_cogs_account_code
        )
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

CREATE OR REPLACE FUNCTION public.get_client_direct_je_allocations(
    p_move_id INT, p_station_id INT, p_filler_id INT
)
RETURNS TABLE(allocation_id INT, source_line_id INT, counterpart_line_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT * FROM public.get_direct_je_allocations(p_move_id, p_station_id, p_filler_id, FALSE);
$BODY$;

CREATE OR REPLACE FUNCTION public.get_client_direct_payment_allocations(
    p_move_id INT, p_station_id INT, p_filler_id INT)
RETURNS TABLE(allocation_id INT, source_line_id INT, payment_line_id INT, amount NUMERIC, full_reconcile_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT * FROM public.get_direct_payment_allocations(p_move_id, p_station_id, p_filler_id, FALSE);
$BODY$;

CREATE OR REPLACE FUNCTION public.get_client_direct_payment_pairs(
    p_move_id INT, p_station_id INT, p_filler_id INT, p_payment_id INT)
RETURNS TABLE(source_line_id INT, payment_line_id INT, payment_id INT, is_out BOOLEAN)
LANGUAGE sql STABLE
AS $BODY$
    SELECT * FROM public.get_direct_payment_pairs(p_move_id, p_station_id, p_filler_id, p_payment_id, FALSE);
$BODY$;

CREATE OR REPLACE FUNCTION public.get_client_net_off_allocations(
    p_move_id INT, p_industry_id INT, p_filler_id INT)
RETURNS TABLE(allocation_id INT, entry_line_id INT, document_line_id INT, amount NUMERIC, full_reconcile_id INT)
LANGUAGE sql STABLE
AS $BODY$
    SELECT *
    FROM public.get_client_net_off_allocations(p_move_id, p_industry_id, p_filler_id, FALSE);
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_customer_default_accounts(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_customer_id INT := (local_result->>'customer_id')::INT;
    v_data JSONB;
BEGIN
    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer not found.');
        RETURN;
    END IF;

    SELECT jsonb_build_object(
        'customer_id', mu.id,
        'is_chart_of_accounts_loaded', (
            mu.default_sales_account_id IS NOT NULL
            OR mu.default_purchase_account_id IS NOT NULL
            OR mu.default_account_receivable_id IS NOT NULL
            OR mu.default_account_payable_id IS NOT NULL
            OR mu.default_account_tax_received_id IS NOT NULL
            OR mu.default_account_tax_paid_id IS NOT NULL
            OR mu.default_payment_account_id IS NOT NULL
            OR mu.default_inventory_account_id IS NOT NULL
            OR mu.default_cogs_account_id IS NOT NULL
        ),
        'chart_of_accounts', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'id', customer_account.id,
                    'code', customer_account.code,
                    'name', customer_account.name,
                    'account_type_id', customer_account.account_type_id,
                    'account_type_name', customer_account_type.name
                ) ORDER BY customer_account.code, customer_account.name
            )
            FROM account_account customer_account
            LEFT JOIN account_type customer_account_type
                ON customer_account_type.id = customer_account.account_type_id
            WHERE customer_account.customer_id = mu.id
        ), '[]'::JSONB),
        'default_sales_account_id', mu.default_sales_account_id,
        'default_sales_account_name', sales.name,
        'default_sales_account_code', sales.code,
        'default_purchase_account_id', mu.default_purchase_account_id,
        'default_purchase_account_name', purchase.name,
        'default_purchase_account_code', purchase.code,
        'default_account_receivable_id', mu.default_account_receivable_id,
        'default_account_receivable_name', receivable.name,
        'default_account_receivable_code', receivable.code,
        'default_account_payable_id', mu.default_account_payable_id,
        'default_account_payable_name', payable.name,
        'default_account_payable_code', payable.code,
        'default_account_tax_received_id', mu.default_account_tax_received_id,
        'default_account_tax_received_name', tax_received.name,
        'default_account_tax_received_code', tax_received.code,
        'default_account_tax_paid_id', mu.default_account_tax_paid_id,
        'default_account_tax_paid_name', tax_paid.name,
        'default_account_tax_paid_code', tax_paid.code,
        'default_payment_account_id', mu.default_payment_account_id,
        'default_payment_account_name', payment.name,
        'default_payment_account_code', payment.code,
        'default_inventory_account_id', mu.default_inventory_account_id,
        'default_inventory_account_name', inventory.name,
        'default_inventory_account_code', inventory.code,
        'default_cogs_account_id', mu.default_cogs_account_id,
        'default_cogs_account_name', cogs.name,
        'default_cogs_account_code', cogs.code
    ) INTO v_data
    FROM mobile_users mu
    LEFT JOIN account_account sales ON sales.id = mu.default_sales_account_id
    LEFT JOIN account_account purchase ON purchase.id = mu.default_purchase_account_id
    LEFT JOIN account_account receivable ON receivable.id = mu.default_account_receivable_id
    LEFT JOIN account_account payable ON payable.id = mu.default_account_payable_id
    LEFT JOIN account_account tax_received ON tax_received.id = mu.default_account_tax_received_id
    LEFT JOIN account_account tax_paid ON tax_paid.id = mu.default_account_tax_paid_id
    LEFT JOIN account_account payment ON payment.id = mu.default_payment_account_id
    LEFT JOIN account_account inventory ON inventory.id = mu.default_inventory_account_id
    LEFT JOIN account_account cogs ON cogs.id = mu.default_cogs_account_id
    WHERE mu.id = v_customer_id;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_data);
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_industry_reporting(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := COALESCE(
        (local_result ->> 'industry_id')::INT,
        (local_result ->> 'rec_id')::INT,
        (local_result ->> 'id')::INT
    );
    v_image_url VARCHAR := (local_result ->> 'image_url')::VARCHAR;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    SELECT row_to_json(comp) INTO result
    FROM (
        SELECT
            fs.id AS industry_id,
            fs.name AS industry_name,
            COALESCE(fs.override_reporting, FALSE) AS override_reporting,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_company_name, '')
                ELSE COALESCE(owner_info.company_name, '')
            END AS reporting_company_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_phone, '')
                ELSE COALESCE(owner_info.phone, '')
            END AS reporting_phone,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_email, '')
                ELSE COALESCE(owner_info.email, '')
            END AS reporting_email,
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
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_logo_id
                ELSE owner_info.logo_id
            END AS reporting_logo_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN
                    CASE
                        WHEN fs.reporting_logo_id IS NOT NULL AND att.file_path IS NOT NULL THEN
                            CASE
                                WHEN v_image_url IS NULL OR v_image_url = '' THEN att.file_path
                                WHEN v_image_url LIKE '%/' THEN v_image_url || att.file_path
                                ELSE v_image_url || '/' || att.file_path
                            END
                        ELSE NULL
                    END
                ELSE owner_info.logo_url
            END AS reporting_logo_url,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_watermark_logo_id
                ELSE owner_info.watermark_logo_id
            END AS reporting_watermark_logo_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN
                    CASE
                        WHEN fs.reporting_watermark_logo_id IS NOT NULL AND att_watermark.file_path IS NOT NULL THEN
                            CASE
                                WHEN v_image_url IS NULL OR v_image_url = '' THEN att_watermark.file_path
                                WHEN v_image_url LIKE '%/' THEN v_image_url || att_watermark.file_path
                                ELSE v_image_url || '/' || att_watermark.file_path
                            END
                        ELSE NULL
                    END
                ELSE owner_info.watermark_logo_url
            END AS reporting_watermark_logo_url,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_theme_color, '#094E90')
                ELSE COALESCE(owner_info.theme_color, '#094E90')
            END AS reporting_theme_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(NULLIF(TRIM(fs.reporting_label_color), ''), '#0f172a')
                ELSE COALESCE(owner_info.label_color, '#0f172a')
            END AS reporting_label_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(NULLIF(TRIM(fs.reporting_value_color), ''), '#212529')
                ELSE COALESCE(owner_info.value_color, '#212529')
            END AS reporting_value_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(NULLIF(TRIM(fs.reporting_table_header_color), ''), '#ffffff')
                ELSE COALESCE(owner_info.table_header_color, '#ffffff')
            END AS reporting_table_header_color,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_street, '')
                ELSE COALESCE(owner_info.street, '')
            END AS reporting_street,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_city_id
                ELSE owner_info.city_id
            END AS reporting_city_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN cm.name
                ELSE owner_info.city_name
            END AS reporting_city_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_state_id
                ELSE owner_info.state_id
            END AS reporting_state_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN sm.name
                ELSE owner_info.state_name
            END AS reporting_state_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN fs.reporting_country_id
                ELSE owner_info.country_id
            END AS reporting_country_id,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN cn.name
                ELSE owner_info.country_name
            END AS reporting_country_name,
            CASE
                WHEN COALESCE(fs.override_reporting, FALSE) IS TRUE THEN COALESCE(fs.reporting_pincode, '')
                ELSE COALESCE(owner_info.pincode, '')
            END AS reporting_pincode
        FROM industry fs
        LEFT JOIN attachments att ON att.id = fs.reporting_logo_id
        LEFT JOIN attachments att_watermark ON att_watermark.id = fs.reporting_watermark_logo_id
        LEFT JOIN industry_city_master cm ON cm.id = fs.reporting_city_id
        LEFT JOIN industry_state_master sm ON sm.id = fs.reporting_state_id
        LEFT JOIN industry_country_master cn ON cn.id = fs.reporting_country_id
        LEFT JOIN LATERAL (
            SELECT
                mu_o.id AS owner_id,
                COALESCE(mu_o.reporting_company_name, '') AS company_name,
                COALESCE(mu_o.reporting_phone, mu_o.mobile_number, '') AS phone,
                COALESCE(mu_o.reporting_email, mu_o.email, '') AS email,
                COALESCE(mu_o.reporting_gst_number, '') AS gst_number,
                COALESCE(mu_o.reporting_vat_number, '') AS vat_number,
                COALESCE(mu_o.reporting_cin_number, '') AS cin_number,
                mu_o.reporting_logo_id AS logo_id,
                mu_o.reporting_watermark_logo_id AS watermark_logo_id,
                CASE
                    WHEN mu_o.reporting_logo_id IS NOT NULL AND a_o.file_path IS NOT NULL THEN
                        CASE
                            WHEN v_image_url IS NULL OR v_image_url = '' THEN a_o.file_path
                            WHEN v_image_url LIKE '%/' THEN v_image_url || a_o.file_path
                            ELSE v_image_url || '/' || a_o.file_path
                        END
                    ELSE NULL
                END AS logo_url,
                CASE
                    WHEN mu_o.reporting_watermark_logo_id IS NOT NULL AND a_watermark.file_path IS NOT NULL THEN
                        CASE
                            WHEN v_image_url IS NULL OR v_image_url = '' THEN a_watermark.file_path
                            WHEN v_image_url LIKE '%/' THEN v_image_url || a_watermark.file_path
                            ELSE v_image_url || '/' || a_watermark.file_path
                        END
                    ELSE NULL
                END AS watermark_logo_url,
                COALESCE(mu_o.reporting_theme_color, '#094E90') AS theme_color,
                COALESCE(NULLIF(TRIM(mu_o.reporting_label_color), ''), '#0f172a') AS label_color,
                COALESCE(NULLIF(TRIM(mu_o.reporting_value_color), ''), '#212529') AS value_color,
                COALESCE(NULLIF(TRIM(mu_o.reporting_table_header_color), ''), '#ffffff') AS table_header_color,
                COALESCE(mu_o.reporting_street, mu_o.street, '') AS street,
                COALESCE(mu_o.reporting_city_id, mu_o.city_id) AS city_id,
                COALESCE(cm_o.name, '') AS city_name,
                COALESCE(mu_o.reporting_state_id, mu_o.state_id) AS state_id,
                COALESCE(sm_o.name, '') AS state_name,
                COALESCE(mu_o.reporting_country_id, mu_o.country_id) AS country_id,
                COALESCE(cn_o.name, '') AS country_name,
                COALESCE(mu_o.reporting_pincode, '') AS pincode
            FROM (
                SELECT s.mobile_user_id AS owner_id, 1 AS priority, s.id AS sort_id
                FROM public.subscriptions s
                WHERE s.industry_id = fs.id
                UNION ALL
                SELECT mu_sub.id AS owner_id, 2 AS priority, mu_sub.id AS sort_id
                FROM public.mobile_users mu_sub
                JOIN public.user_type ut ON ut.id = mu_sub.type_id AND LOWER(ut.name) = 'client'
                JOIN public.mobile_users_industry_rel rel ON rel.mobile_user_id = mu_sub.id AND rel.industry_id = fs.id
                WHERE mu_sub.is_fuel_customer IS TRUE OR mu_sub.is_dealer IS TRUE
                ORDER BY priority ASC, sort_id DESC
                LIMIT 1
            ) matched_owner
            JOIN public.mobile_users mu_o ON mu_o.id = matched_owner.owner_id
            LEFT JOIN public.attachments a_o ON a_o.id = mu_o.reporting_logo_id
            LEFT JOIN public.attachments a_watermark ON a_watermark.id = mu_o.reporting_watermark_logo_id
            LEFT JOIN public.industry_city_master cm_o ON cm_o.id = COALESCE(mu_o.reporting_city_id, mu_o.city_id)
            LEFT JOIN public.industry_state_master sm_o ON sm_o.id = COALESCE(mu_o.reporting_state_id, mu_o.state_id)
            LEFT JOIN public.industry_country_master cn_o ON cn_o.id = COALESCE(mu_o.reporting_country_id, mu_o.country_id)
        ) owner_info ON TRUE
        WHERE fs.id = v_industry_id
    ) comp;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', result
    );
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_invoice_bill_settlement_options(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_move_id INT := NULLIF(v_payload->>'move_id', '')::INT;
    v_station_id INT := NULLIF(v_payload->>'industry_id', '')::INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(v_payload->>'access_scope', 'client')));
    v_partner_id INT;
    v_source_kind TEXT;
    v_options JSONB;
BEGIN
    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;
    IF v_access_scope = 'client' AND (v_station_id IS NULL OR v_station_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    SELECT m.mobile_user_id,
           CASE
             WHEN LOWER(COALESCE(mt.code, mt.name, '')) IN ('in_invoice', 'bill', 'vendor_bill', 'in_bill') THEN 'bill'
             WHEN LOWER(COALESCE(mt.code, mt.name, '')) IN ('out_invoice', 'invoice') THEN 'invoice'
             ELSE NULL
           END,
           m.industry_id
      INTO v_partner_id, v_source_kind, v_station_id
    FROM account_move m
    JOIN account_move_type mt ON mt.id = m.type_id
    WHERE m.id = v_move_id
      AND (v_access_scope = 'admin' OR m.industry_id = v_station_id);

    IF v_partner_id IS NULL OR v_source_kind IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false,
            'message', 'Invoice or Bill not found for this Industry.');
        RETURN;
    END IF;

    SELECT COALESCE(jsonb_agg(to_jsonb(items) ORDER BY items.move_date DESC NULLS LAST, items.id DESC), '[]'::JSONB)
      INTO v_options
    FROM (
        SELECT m.id, m.name, m.ref, m.move_date,
               SUM(GREATEST(COALESCE(aml.debit, 0), COALESCE(aml.credit, 0)))::NUMERIC(14,2) AS total_amount,
               (SUM(GREATEST(COALESCE(aml.debit, 0), COALESCE(aml.credit, 0))) -
                SUM(public.get_account_move_line_residual(aml.id)))::NUMERIC(14,2) AS paid_amount,
               SUM(public.get_account_move_line_residual(aml.id))::NUMERIC(14,2) AS outstanding_amount
        FROM account_move m
        JOIN account_move_type mt ON mt.id = m.type_id
        JOIN account_move_line aml ON aml.move_id = m.id
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        WHERE (v_access_scope = 'admin' OR m.industry_id = v_station_id)
          AND m.mobile_user_id = v_partner_id
          AND (
              (v_source_kind = 'invoice'
               AND LOWER(COALESCE(mt.code, mt.name, '')) IN ('in_invoice', 'bill', 'vendor_bill', 'in_bill')
               AND LOWER(at.code) = 'liability_payable')
              OR
              (v_source_kind = 'bill'
               AND LOWER(COALESCE(mt.code, mt.name, '')) IN ('out_invoice', 'invoice')
               AND LOWER(at.code) = 'asset_receivable')
          )
        GROUP BY m.id
        HAVING SUM(public.get_account_move_line_residual(aml.id)) > 0
    ) items;

    result := jsonb_build_object('code', 0, 'status', true, 'data', v_options);
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_partner_ledger(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT;
    v_industry_ids_json JSONB;
    v_industry_ids INT[] := ARRAY[]::INT[];
    v_start_date DATE;
    v_end_date DATE;
    v_include_draft BOOLEAN := FALSE;
    v_account_classifications_json JSONB;
    v_account_classifications TEXT[] := ARRAY[]::TEXT[];
    v_partner_ids_json JSONB;
    v_partner_ids INT[] := ARRAY[]::INT[];
    v_data JSONB;
    v_grand_total JSONB;
BEGIN
    BEGIN
        v_user_id := NULLIF(local_result->>'user_id', '')::INT;
    EXCEPTION
        WHEN invalid_text_representation OR numeric_value_out_of_range THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A valid authenticated user ID is required.');
            RETURN;
    END;

    IF v_user_id IS NULL OR v_user_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A valid authenticated user ID is required.');
        RETURN;
    END IF;

    v_industry_ids_json := NULLIF(local_result->'industry_ids', 'null'::JSONB);
    IF jsonb_typeof(v_industry_ids_json) IS DISTINCT FROM 'array' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'industry_ids must be a non-empty array of positive Industry IDs.');
        RETURN;
    END IF;
    IF jsonb_array_length(v_industry_ids_json) = 0 THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'industry_ids must be a non-empty array of positive Industry IDs.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(v_industry_ids_json) AS requested_station(value)
        WHERE jsonb_typeof(value) <> 'number'
           OR (value #>> '{}') !~ '^[1-9][0-9]*$'
    ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'industry_ids must contain only positive integer IDs.');
        RETURN;
    END IF;

    BEGIN
        SELECT ARRAY_AGG(DISTINCT industry_id::INT ORDER BY industry_id::INT)
        INTO v_industry_ids
        FROM jsonb_array_elements_text(v_industry_ids_json) AS requested_station(industry_id);
    EXCEPTION WHEN numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'industry_ids contains an invalid Industry ID.');
        RETURN;
    END;

    IF EXISTS (
        SELECT 1
        FROM UNNEST(v_industry_ids) AS requested_station(id)
        WHERE NOT EXISTS (
            SELECT 1
            FROM industry fs
            JOIN mobile_users mu ON mu.id = v_user_id
            WHERE fs.id = requested_station.id
              AND (
                  mu.industry_id = fs.id
                  OR EXISTS (
                      SELECT 1
                      FROM mobile_users_industry_rel rel
                      WHERE rel.mobile_user_id = mu.id
                        AND rel.industry_id = fs.id
                  )
              )
        )
    ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'One or more selected Industries are not assigned to this user.');
        RETURN;
    END IF;

    IF local_result ? 'include_draft'
       AND jsonb_typeof(local_result->'include_draft') <> 'boolean' THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'include_draft must be a boolean.');
        RETURN;
    END IF;
    v_include_draft := COALESCE((local_result->>'include_draft')::BOOLEAN, FALSE);

    v_partner_ids_json := NULLIF(local_result->'partner_ids', 'null'::JSONB);
    IF v_partner_ids_json IS NOT NULL THEN
        IF jsonb_typeof(v_partner_ids_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'partner_ids must be an array of positive partner IDs.');
            RETURN;
        END IF;
        IF EXISTS (
            SELECT 1 FROM jsonb_array_elements(v_partner_ids_json) AS requested_partner(value)
            WHERE jsonb_typeof(value) <> 'number'
               OR (value #>> '{}') !~ '^[1-9][0-9]*$'
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'partner_ids must contain only positive integer IDs.');
            RETURN;
        END IF;
        BEGIN
            SELECT COALESCE(ARRAY_AGG(DISTINCT partner_id::INT ORDER BY partner_id::INT), ARRAY[]::INT[])
            INTO v_partner_ids
            FROM jsonb_array_elements_text(v_partner_ids_json) AS requested_partner(partner_id);
        EXCEPTION WHEN numeric_value_out_of_range THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'partner_ids contains an invalid partner ID.');
            RETURN;
        END;

        IF EXISTS (
            SELECT 1
            FROM unnest(v_partner_ids) requested(id)
            LEFT JOIN mobile_users partner ON partner.id = requested.id
            WHERE partner.id IS NULL
               OR NOT (
                   COALESCE(partner.industry_id = ANY(v_industry_ids), FALSE)
                   OR EXISTS (
                       SELECT 1
                       FROM mobile_users_industry_rel rel
                       WHERE rel.mobile_user_id = partner.id
                         AND rel.industry_id = ANY(v_industry_ids)
                   )
               )
               OR NOT (COALESCE(partner.is_fuel_customer, FALSE) OR COALESCE(partner.is_fuel_vendor, FALSE))
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'One or more selected partners do not belong to the requested Industries.');
            RETURN;
        END IF;
    END IF;

    BEGIN
        v_start_date := NULLIF(local_result->>'start_date', '')::DATE;
        v_end_date := NULLIF(local_result->>'end_date', '')::DATE;
    EXCEPTION
        WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'start_date and end_date must be valid dates in YYYY-MM-DD format.');
            RETURN;
    END;

    IF (v_start_date IS NULL) <> (v_end_date IS NULL) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Both start_date and end_date are required when filtering by date.');
        RETURN;
    END IF;

    IF v_start_date > v_end_date THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'start_date cannot be greater than end_date.');
        RETURN;
    END IF;

    v_account_classifications_json := NULLIF(local_result->'account_classifications', 'null'::JSONB);
    IF v_account_classifications_json IS NOT NULL THEN
        IF jsonb_typeof(v_account_classifications_json) <> 'array' THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_classifications must be an array containing receivable, non_trade_receivable, payable, and/or non_trade_payable.');
            RETURN;
        END IF;

        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_account_classifications_json) AS requested_classification(value)
            WHERE jsonb_typeof(value) <> 'string'
               OR LOWER(BTRIM(value #>> '{}')) NOT IN ('receivable', 'non_trade_receivable', 'payable', 'non_trade_payable')
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'account_classifications may contain only receivable, non_trade_receivable, payable, and non_trade_payable.');
            RETURN;
        END IF;

        SELECT COALESCE(
            ARRAY_AGG(DISTINCT LOWER(BTRIM(value)) ORDER BY LOWER(BTRIM(value))),
            ARRAY[]::TEXT[]
        )
        INTO v_account_classifications
        FROM jsonb_array_elements_text(v_account_classifications_json) AS requested_classification(value);
    END IF;

    WITH selected_payments AS (
        SELECT DISTINCT ON (ap.move_id)
            ap.id,
            ap.move_id,
            ap.name,
            ap.payment_date,
            ap.payment_type_id,
            ap.state,
            aps.name AS payment_state_name,
            aps.code AS payment_state_code
        FROM account_move m
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_payment ap
          ON ap.move_id = m.id
         AND ap.industry_id = m.industry_id
        LEFT JOIN account_payment_state_master aps ON aps.id = ap.state_id
        WHERE m.industry_id = ANY(v_industry_ids)
          AND (LOWER(TRIM(COALESCE(amt.name, ''))) = 'journal entry'
               OR LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry')
          AND (
              (
                  (
                      NULLIF(LOWER(TRIM(ap.state)), '') = 'posted'
                      OR NULLIF(LOWER(TRIM(aps.code)), '') = 'posted'
                      OR NULLIF(LOWER(TRIM(aps.name)), '') = 'posted'
                  )
                  AND COALESCE(NULLIF(LOWER(TRIM(ap.state)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                  AND COALESCE(NULLIF(LOWER(TRIM(aps.code)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                  AND COALESCE(NULLIF(LOWER(TRIM(aps.name)), ''), '') NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
              )
              OR
              (
                  v_include_draft
                  AND (
                      NULLIF(LOWER(TRIM(ap.state)), '') = 'draft'
                      OR NULLIF(LOWER(TRIM(aps.code)), '') = 'draft'
                      OR NULLIF(LOWER(TRIM(aps.name)), '') = 'draft'
                  )
                  AND COALESCE(NULLIF(LOWER(TRIM(ap.state)), ''), '') NOT IN ('posted', 'cancel', 'cancelled', 'canceled')
                  AND COALESCE(NULLIF(LOWER(TRIM(aps.code)), ''), '') NOT IN ('posted', 'cancel', 'cancelled', 'canceled')
                  AND COALESCE(NULLIF(LOWER(TRIM(aps.name)), ''), '') NOT IN ('posted', 'cancel', 'cancelled', 'canceled')
              )
          )
        ORDER BY ap.move_id, ap.id
    ),
    payment_moves AS (
        SELECT
            m.id AS move_id,
            m.move_date,
            m.due_date,
            m.name AS move_name,
            m.ref AS move_reference,
            m.type_id,
            m.industry_id,
            amt.name AS move_type_name,
            ams.name AS move_state_name,
            ams.code AS move_state_code,
            p.id AS payment_id,
            p.name AS payment_name,
            p.payment_date,
            p.payment_type_id,
            p.state AS payment_state,
            p.payment_state_name,
            p.payment_state_code,
            pt.name AS payment_type_name,
            payment_linked_references.linked_reference_list,
            direct_entry.is_direct_journal_entry,
            netting_entry.is_netting_off_journal_entry,
            mu.id AS partner_id,
            mu.name AS partner_name,
            mu.is_fuel_customer,
            mu.is_fuel_vendor,
            aml.id AS move_line_id,
            aml.line_type,
            aml.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            aml.debit,
            aml.credit
        FROM account_move m
        JOIN account_move_line aml ON aml.move_id = m.id
        JOIN account_move_type amt ON amt.id = m.type_id
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN mobile_users mu ON mu.id = aml.mobile_user_id
        JOIN account_account aa ON aa.id = aml.account_id
        JOIN account_type at ON at.id = aa.account_type_id
        LEFT JOIN selected_payments p ON p.move_id = m.id
        LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
        LEFT JOIN LATERAL (
            SELECT STRING_AGG(linked_references.reference, ', ' ORDER BY linked_references.reference) AS linked_reference_list
            FROM (
                SELECT DISTINCT
                    COALESCE(
                        NULLIF(BTRIM(linked_move.name), ''),
                        NULLIF(BTRIM(linked_move.ref), '')
                    ) AS reference
                FROM account_partial_reconcile pr
                JOIN account_move_line linked_line ON linked_line.id = CASE
                    WHEN COALESCE(aml.credit, 0) > 0 THEN pr.debit_move_line_id
                    WHEN COALESCE(aml.debit, 0) > 0 THEN pr.credit_move_line_id
                END
                JOIN account_move linked_move ON linked_move.id = linked_line.move_id
                JOIN account_move_type linked_type ON linked_type.id = linked_move.type_id
                JOIN account_move_state linked_state ON linked_state.id = linked_move.state_id
                WHERE p.id IS NOT NULL
                  AND (
                      v_start_date IS NULL
                      OR p.payment_date BETWEEN v_start_date AND v_end_date
                  )
                  AND (
                      (COALESCE(aml.credit, 0) > 0 AND pr.credit_move_line_id = aml.id)
                      OR
                      (COALESCE(aml.debit, 0) > 0 AND pr.debit_move_line_id = aml.id)
                  )
                  AND linked_line.id <> aml.id
                  AND linked_line.mobile_user_id = aml.mobile_user_id
                  AND linked_line.line_type IN ('receivable', 'payable')
                --   AND linked_move.industry_id = ANY(v_industry_ids)
                    AND linked_move.industry_id = m.industry_id
                  AND LOWER(TRIM(COALESCE(linked_type.name, ''))) IN ('invoice', 'bill')
                  AND (
                      LOWER(TRIM(COALESCE(linked_state.name, ''))) = 'confirmed'
                      OR LOWER(TRIM(COALESCE(linked_state.code, ''))) = 'confirmed'
                  )
                  AND LOWER(TRIM(COALESCE(linked_state.name, ''))) NOT IN ('draft', 'cancelled', 'canceled')
                  AND LOWER(TRIM(COALESCE(linked_state.code, ''))) NOT IN ('draft', 'cancelled', 'canceled')
                  AND COALESCE(
                      NULLIF(BTRIM(linked_move.name), ''),
                      NULLIF(BTRIM(linked_move.ref), '')
                  ) IS NOT NULL
            ) linked_references
        ) payment_linked_references ON TRUE
        CROSS JOIN LATERAL (
            SELECT EXISTS (
                SELECT 1
                FROM public.get_client_net_off_entry_lines(m.id, m.industry_id, NULL)
            ) AS is_netting_off_journal_entry
        ) netting_entry
        CROSS JOIN LATERAL (
            SELECT
                (
                    (
                        LOWER(TRIM(COALESCE(amt.name, ''))) IN ('entry', 'journal entry')
                        OR LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'
                    )
                    AND p.id IS NULL
                    AND NOT EXISTS (
                        SELECT 1 FROM account_payment ap_manual WHERE ap_manual.move_id = m.id
                    )
                    AND m.from_payment_type_id IS NULL
                    AND m.to_payment_type_id IS NULL
                    AND m.payment_history_id IS NULL
                    AND m.product_payment_history_id IS NULL
                    AND m.vehicle_id IS NULL
                    AND m.shift_id IS NULL
                    AND m.browser_id IS NULL
                    AND m.browser_day_id IS NULL
                    AND m.daily_operation_id IS NULL
                    AND m.fuel_invoice_type_id IS NULL
                    AND m.subscription_id IS NULL
                    AND m.split_id IS NULL
                    AND COALESCE(m.is_invoice_split, FALSE) IS FALSE
                    AND m.statement_id IS NULL
                    AND m.tax_statement_id IS NULL
                    AND m.reversed_entry_id IS NULL
                    AND m.mobile_user_id IS NULL
                    AND NOT netting_entry.is_netting_off_journal_entry
                ) AS is_direct_journal_entry
        ) direct_entry
        WHERE m.industry_id = ANY(v_industry_ids)
          AND (
              v_end_date IS NULL
              OR CASE WHEN p.id IS NOT NULL THEN p.payment_date ELSE m.move_date END <= v_end_date
          )
          AND (cardinality(v_partner_ids) = 0 OR mu.id = ANY(v_partner_ids))
          AND (
              (
                  (LOWER(TRIM(COALESCE(ams.name, ''))) = 'confirmed'
                   OR LOWER(TRIM(COALESCE(ams.code, ''))) = 'confirmed')
                  AND LOWER(TRIM(COALESCE(ams.name, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
                  AND LOWER(TRIM(COALESCE(ams.code, ''))) NOT IN ('draft', 'cancel', 'cancelled', 'canceled')
              )
              OR
              (
                  v_include_draft
                  AND (LOWER(TRIM(COALESCE(ams.name, ''))) = 'draft'
                       OR LOWER(TRIM(COALESCE(ams.code, ''))) = 'draft')
                  AND LOWER(TRIM(COALESCE(ams.name, ''))) NOT IN ('confirmed', 'cancel', 'cancelled', 'canceled')
                  AND LOWER(TRIM(COALESCE(ams.code, ''))) NOT IN ('confirmed', 'cancel', 'cancelled', 'canceled')
              )
          )
          AND (
              LOWER(TRIM(COALESCE(amt.name, ''))) IN ('invoice', 'bill')
              OR
              (p.id IS NOT NULL
               AND (LOWER(TRIM(COALESCE(amt.name, ''))) = 'journal entry'
                    OR LOWER(TRIM(COALESCE(amt.code, ''))) = 'entry'))
              OR direct_entry.is_direct_journal_entry
              OR netting_entry.is_netting_off_journal_entry
          )
          AND aml.line_type IN ('receivable', 'payable')
          AND (
              cardinality(v_account_classifications) = 0
              OR ('receivable' = ANY(v_account_classifications)
                  AND aml.line_type = 'receivable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS FALSE)
              OR ('non_trade_receivable' = ANY(v_account_classifications)
                  AND aml.line_type = 'receivable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS TRUE)
              OR ('payable' = ANY(v_account_classifications)
                  AND aml.line_type = 'payable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS FALSE)
              OR ('non_trade_payable' = ANY(v_account_classifications)
                  AND aml.line_type = 'payable'
                  AND COALESCE(aa.is_non_trade, FALSE) IS TRUE)
          )
          AND (
              (aml.line_type = 'receivable' AND at.code = 'asset_receivable')
              OR
              (aml.line_type = 'payable' AND at.code = 'liability_payable')
          )
          AND (
              (LOWER(TRIM(COALESCE(amt.name, ''))) = 'invoice'
               AND aml.line_type = 'receivable'
               AND COALESCE(mu.is_fuel_customer, FALSE))
              OR
              (LOWER(TRIM(COALESCE(amt.name, ''))) = 'bill'
               AND aml.line_type = 'payable'
               AND COALESCE(mu.is_fuel_vendor, FALSE))
              OR
              (p.id IS NOT NULL
               AND aml.line_type = 'receivable'
               AND COALESCE(aml.credit, 0) > 0)
              OR
              (p.id IS NOT NULL
               AND aml.line_type = 'payable'
               AND COALESCE(aml.debit, 0) > 0)
              OR
              (direct_entry.is_direct_journal_entry
               AND aml.line_type = 'receivable'
               AND COALESCE(mu.is_fuel_customer, FALSE))
              OR
              (direct_entry.is_direct_journal_entry
               AND aml.line_type = 'payable'
               AND COALESCE(mu.is_fuel_vendor, FALSE))
              OR
              (netting_entry.is_netting_off_journal_entry
               AND aml.line_type = 'receivable'
               AND COALESCE(mu.is_fuel_customer, FALSE))
              OR
              (netting_entry.is_netting_off_journal_entry
               AND aml.line_type = 'payable'
               AND COALESCE(mu.is_fuel_vendor, FALSE))
          )
    ),
    eligible_lines AS (
        SELECT
            move_line_id,
            move_id,
            CASE WHEN payment_id IS NOT NULL THEN payment_date ELSE move_date END AS transaction_date,
            due_date,
            partner_id,
            partner_name,
            CASE
                WHEN payment_id IS NOT NULL AND line_type = 'receivable' AND COALESCE(credit, 0) > 0 THEN 'customer'
                WHEN payment_id IS NOT NULL AND line_type = 'payable' AND COALESCE(debit, 0) > 0 THEN 'vendor'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'invoice' THEN 'customer'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'bill' THEN 'vendor'
                WHEN is_netting_off_journal_entry AND line_type = 'receivable' THEN 'customer'
                WHEN is_netting_off_journal_entry AND line_type = 'payable' THEN 'vendor'
                WHEN is_direct_journal_entry AND line_type = 'receivable' THEN 'customer'
                WHEN is_direct_journal_entry AND line_type = 'payable' THEN 'vendor'
            END AS partner_type,
            CASE WHEN line_type = 'receivable' THEN 'receivable' ELSE 'payable' END AS ledger_account_type,
            CASE
                WHEN payment_id IS NOT NULL AND line_type = 'receivable' AND COALESCE(credit, 0) > 0 THEN 'customer_payment'
                WHEN payment_id IS NOT NULL AND line_type = 'payable' AND COALESCE(debit, 0) > 0 THEN 'vendor_payment'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'invoice' THEN 'customer_invoice'
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'bill' THEN 'vendor_bill'
                WHEN is_netting_off_journal_entry THEN 'netting_off_journal_entry'
                WHEN is_direct_journal_entry THEN 'manual_journal_entry'
            END AS transaction_type,
            CASE
                WHEN payment_id IS NOT NULL AND line_type = 'receivable' THEN COALESCE(payment_type_name, 'Customer Payments')
                WHEN payment_id IS NOT NULL AND line_type = 'payable' THEN COALESCE(payment_type_name, 'Vendor Payments')
                WHEN LOWER(TRIM(COALESCE(move_type_name, ''))) = 'bill' THEN 'Vendor Bills'
                WHEN is_direct_journal_entry OR is_netting_off_journal_entry THEN 'Journal Entries'
                ELSE 'Customer Invoices'
            END AS journal_label,
            CASE WHEN payment_id IS NOT NULL THEN
                     COALESCE(payment_name, move_name)
                     || CASE
                         WHEN linked_reference_list IS NOT NULL THEN ' (' || linked_reference_list || ')'
                         ELSE ''
                     END
                 ELSE COALESCE(move_name, move_reference)
            END AS reference,
            account_id,
            account_name,
            account_code,
            ROUND(COALESCE(debit, 0)::NUMERIC, 2) AS debit,
            ROUND(COALESCE(credit, 0)::NUMERIC, 2) AS credit
        FROM payment_moves
        WHERE partner_id IS NOT NULL
    ),
    historical_lines AS (
        SELECT *
        FROM eligible_lines
        WHERE v_start_date IS NOT NULL
          AND transaction_date < v_start_date
          AND partner_type IS NOT NULL
          AND transaction_type IS NOT NULL
    ),
    period_lines AS (
        SELECT *
        FROM eligible_lines
        WHERE (
                (v_start_date IS NULL AND v_end_date IS NULL)
                OR transaction_date BETWEEN v_start_date AND v_end_date
              )
          AND partner_type IS NOT NULL
          AND transaction_type IS NOT NULL
    ),
    initial_balances AS (
        SELECT
            partner_id,
            partner_name,
            SUM(debit - credit) AS initial_balance
        FROM historical_lines
        GROUP BY partner_id, partner_name
    ),
    running_lines AS (
        SELECT
            period_lines.*,
            COALESCE(initial_balances.initial_balance, 0)
            + SUM(debit - credit) OVER (
                PARTITION BY period_lines.partner_id
                ORDER BY transaction_date NULLS FIRST, move_id, move_line_id
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
            ) AS running_balance
        FROM period_lines
        LEFT JOIN initial_balances
          ON initial_balances.partner_id = period_lines.partner_id
         AND initial_balances.partner_name = period_lines.partner_name
        WHERE period_lines.partner_type IS NOT NULL AND period_lines.transaction_type IS NOT NULL
    ),
    partner_groups AS (
        SELECT
            partner_id,
            partner_name,
            jsonb_agg(
                jsonb_build_object(
                    'move_line_id', move_line_id,
                    'move_id', move_id,
                    'date', transaction_date,
                    'transaction_type', transaction_type,
                    'transaction_type_display', CASE transaction_type
                        WHEN 'customer_invoice' THEN 'Invoice'
                        WHEN 'vendor_bill' THEN 'Bill'
                        WHEN 'customer_payment' THEN 'Invoice Payment'
                        WHEN 'vendor_payment' THEN 'Bill Payment'
                        WHEN 'manual_journal_entry' THEN 'Journal Entry'
                        WHEN 'netting_off_journal_entry' THEN 'Netting Off'
                        ELSE NULL
                    END,
                    'due_date', due_date,
                    'journal', journal_label,
                    'reference', reference,
                    'account_id', account_id,
                    'account_name', account_name,
                    'account_code', account_code,
                    'debit', debit,
                    'credit', credit,
                    'balance', running_balance
                ) ORDER BY transaction_date NULLS FIRST, move_id, move_line_id
            ) AS transactions,
            SUM(debit) AS total_debit,
            SUM(credit) AS total_credit
        FROM running_lines
        GROUP BY partner_id, partner_name
    ),
    partner_scope AS (
        SELECT partner_id, partner_name FROM historical_lines
        UNION
        SELECT partner_id, partner_name FROM period_lines
    ),
    partner_totals AS (
        SELECT
            partner_scope.partner_id,
            partner_scope.partner_name,
            COALESCE(initial_balances.initial_balance, 0) AS initial_balance,
            COALESCE(partner_groups.total_debit, 0) AS total_debit,
            COALESCE(partner_groups.total_credit, 0) AS total_credit,
            COALESCE(initial_balances.initial_balance, 0)
                + COALESCE(partner_groups.total_debit, 0)
                - COALESCE(partner_groups.total_credit, 0) AS closing_balance,
            COALESCE(partner_groups.transactions, '[]'::JSONB) AS transactions
        FROM partner_scope
        LEFT JOIN initial_balances
          ON initial_balances.partner_id = partner_scope.partner_id
         AND initial_balances.partner_name = partner_scope.partner_name
        LEFT JOIN partner_groups
          ON partner_groups.partner_id = partner_scope.partner_id
         AND partner_groups.partner_name = partner_scope.partner_name
    ),
    visible_partner_totals AS (
        SELECT partner_totals.*
        FROM partner_totals
        WHERE EXISTS (
            SELECT 1
            FROM period_lines
            WHERE period_lines.partner_id = partner_totals.partner_id
        )
        OR COALESCE(partner_totals.initial_balance, 0) <> 0
    ),
    grand_totals AS (
        SELECT jsonb_build_object(
            'initial_balance', COALESCE(SUM(initial_balance), 0),
            'total_debit', COALESCE(SUM(total_debit), 0),
            'total_credit', COALESCE(SUM(total_credit), 0),
            'balance', COALESCE(SUM(closing_balance), 0),
            'closing_balance', COALESCE(SUM(closing_balance), 0)
        ) AS total
        FROM visible_partner_totals
    )
    SELECT
        COALESCE(
            (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'partner_id', partner_id,
                        'partner_name', partner_name,
                        'initial_balance', initial_balance,
                        'transactions', transactions,
                        'subtotal', jsonb_build_object(
                            'initial_balance', initial_balance,
                            'total_debit', total_debit,
                            'total_credit', total_credit,
                            'balance', closing_balance,
                            'closing_balance', closing_balance
                        )
                    ) ORDER BY LOWER(COALESCE(partner_name, '')), partner_id
                )
                FROM visible_partner_totals
            ),
            '[]'::JSONB
        ),
        total
    INTO v_data, v_grand_total
    FROM grand_totals;

    result := jsonb_build_object(
        'code', 0,
        'status', TRUE,
        'grand_total', v_grand_total,
        'data', v_data
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to retrieve partner ledger.');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_tax_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_tax_type VARCHAR := COALESCE(NULLIF(TRIM((local_result->>'type')::VARCHAR), ''), NULLIF(TRIM((local_result->>'tax_type')::VARCHAR), ''));
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'percentage', t.percentage,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code,
            'industry_id', t.industry_id,
            'is_system_tax', COALESCE(t.is_system_tax, false),
            'is_active', COALESCE(t.is_active, true),
            'is_vat', COALESCE(t.is_vat, false),
            'min_unit_tax', COALESCE(t.min_unit_tax, 0.0)
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id, t.is_system_tax, t.is_active, COALESCE(t.is_vat, false) AS is_vat, COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.industry_id IS NULL
          AND COALESCE(t.is_template, false) = false
          AND COALESCE(t.is_active, true) = true
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (
              v_tax_type IS NULL OR TRIM(v_tax_type) = '' OR
              (LOWER(v_tax_type) IN ('sales', 'sales_tax', 'sales tax', 'invoice', 'nvoce') AND (tt.name ILIKE '%sales%' OR tt.name ILIKE '%invoice%' OR t.type_id = 1)) OR
              (LOWER(v_tax_type) IN ('purchase', 'purchase_tax', 'purchase tax', 'bill', 'bills', 'bil') AND (tt.name ILIKE '%purchase%' OR tt.name ILIKE '%bill%' OR t.type_id = 2)) OR
              (tt.name ILIKE '%' || v_tax_type || '%')
          )
        ORDER BY t.name ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_tax_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT t.id, t.name, t.percentage, t.type_id, tt.name AS type_name,
               t.account_id, aa.name AS account_name, aa.code AS account_code,
               t.industry_id,
               COALESCE(t.is_system_tax, false) AS is_system_tax,
               COALESCE(t.is_active, true) AS is_active,
               COALESCE(t.is_vat, false) AS is_vat,
               COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE t.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
    END IF;
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_tax_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    SELECT COUNT(t.id)
    INTO v_total_records
    FROM account_tax t
    LEFT JOIN account_tax_type tt ON tt.id = t.type_id
    WHERE (v_id IS NULL OR t.id = v_id)
      AND (v_type_id IS NULL OR t.type_id = v_type_id)
      AND (v_account_id IS NULL OR t.account_id = v_account_id)
      AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
      AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
               WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
               WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
               ELSE t.name ILIKE '%' || v_search || '%'
           END
      )
      AND t.industry_id IS NULL
      AND COALESCE(t.is_template, false) = false;

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t_res)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            t.id,
            t.name,
            t.percentage,
            t.type_id,
            tt.name AS type_name,
            t.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            t.industry_id,
            COALESCE(t.is_system_tax, false) AS is_system_tax,
            COALESCE(t.is_active, true) AS is_active,
            COALESCE(t.is_vat, false) AS is_vat,
            COALESCE(t.min_unit_tax, 0.0) AS min_unit_tax
        FROM account_tax t
        LEFT JOIN account_tax_type tt ON tt.id = t.type_id
        LEFT JOIN account_account aa ON aa.id = t.account_id
        WHERE (v_id IS NULL OR t.id = v_id)
          AND (v_type_id IS NULL OR t.type_id = v_type_id)
          AND (v_account_id IS NULL OR t.account_id = v_account_id)
          AND (v_is_active IS NULL OR COALESCE(t.is_active, true) = v_is_active)
          AND (v_is_vat IS NULL OR COALESCE(t.is_vat, false) = v_is_vat)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN t.name ILIKE '%' || v_search || '%'
                   WHEN 'percentage' THEN CAST(t.percentage AS TEXT) ILIKE '%' || v_search || '%'
                   WHEN 'type' THEN tt.name ILIKE '%' || v_search || '%'
                   ELSE t.name ILIKE '%' || v_search || '%'
               END
          )
          AND t.industry_id IS NULL
          AND COALESCE(t.is_template, false) = false
        ORDER BY t.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t_res;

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

CREATE OR REPLACE PROCEDURE public.get_tax_type_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_data JSON;
BEGIN
    SELECT COALESCE(JSON_AGG(t_data), '[]'::json)
    INTO v_data
    FROM (
        SELECT id, name
        FROM account_tax_type
        ORDER BY name ASC, id ASC
    ) t_data;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', v_data
    );
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.get_vendor_dropdown_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    fs_id INT := (local_result->>'industry_id')::INT;
    search_word TEXT := TRIM(COALESCE(local_result->>'search_word', local_result->>'search', ''));
    column_name TEXT := TRIM(COALESCE(local_result->>'column', ''));
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_records JSONB;
    v_admin_type_id INT;
BEGIN
    SELECT id INTO v_admin_type_id FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB) INTO v_records
    FROM (
        SELECT
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            mu.industry_id,
            fs.name AS industry_name,
            COALESCE(mu.is_fuel_vendor, FALSE) AS is_fuel_vendor,
            COALESCE(mu.is_active, FALSE) AS is_active,
            ut.name AS type_name,
            CASE
                WHEN mu.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END AS image_url
        FROM mobile_users mu
        LEFT JOIN user_type ut ON ut.id = mu.type_id
        LEFT JOIN industry fs ON fs.id = mu.industry_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        WHERE mu.is_fuel_vendor IS TRUE
          AND (v_admin_type_id IS NULL OR mu.type_id = v_admin_type_id OR COALESCE(mu.is_fuel_customer, FALSE) IS TRUE)
          AND (v_id IS NULL OR mu.id = v_id)
          AND (fs_id IS NULL OR mu.industry_id = fs_id)
          AND (
            search_word = ''
            OR CASE
                WHEN column_name IN ('name', 'user_name') THEN mu.name ILIKE '%' || search_word || '%'
                WHEN column_name IN ('email') THEN mu.email ILIKE '%' || search_word || '%'
                WHEN column_name IN ('mobile_number', 'mobile') THEN mu.mobile_number ILIKE '%' || search_word || '%'
                ELSE (
                    mu.name ILIKE '%' || search_word || '%'
                    OR mu.email ILIKE '%' || search_word || '%'
                    OR mu.mobile_number ILIKE '%' || search_word || '%'
                )
            END
          )
        ORDER BY mu.name ASC, mu.id DESC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', v_records
    );
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_vendor_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    fs_id INT := (local_result->>'industry_id')::INT;
    search_word TEXT := TRIM(COALESCE(local_result->>'search_word', local_result->>'search', ''));
    column_name TEXT := TRIM(COALESCE(local_result->>'column', ''));
    v_active BOOLEAN := (local_result->>'active')::BOOLEAN;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_offset INT;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    v_admin_type_id INT;
BEGIN
    v_offset := (v_page - 1) * v_limit;

    SELECT id INTO v_admin_type_id FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;

    SELECT COUNT(mu.id) INTO v_total_records
    FROM mobile_users mu
    LEFT JOIN user_type ut ON ut.id = mu.type_id
    LEFT JOIN industry_city_master cm_city ON cm_city.id = mu.city_id
    WHERE mu.is_fuel_vendor IS TRUE
      AND (v_admin_type_id IS NULL OR mu.type_id = v_admin_type_id OR COALESCE(mu.is_fuel_customer, FALSE) IS TRUE)
      AND (v_id IS NULL OR mu.id = v_id)
      AND (CASE WHEN fs_id IS NULL THEN mu.industry_id IS NULL ELSE mu.industry_id = fs_id END)
      AND (v_active IS NULL OR mu.is_active = v_active)
      AND (
        search_word = ''
        OR CASE
            WHEN column_name IN ('name', 'user_name') THEN mu.name ILIKE '%' || search_word || '%'
            WHEN column_name IN ('email') THEN mu.email ILIKE '%' || search_word || '%'
            WHEN column_name IN ('mobile_number', 'mobile') THEN mu.mobile_number ILIKE '%' || search_word || '%'
            WHEN column_name IN ('city', 'city_name') THEN cm_city.name ILIKE '%' || search_word || '%'
            ELSE (
                mu.name ILIKE '%' || search_word || '%'
                OR mu.email ILIKE '%' || search_word || '%'
                OR mu.mobile_number ILIKE '%' || search_word || '%'
                OR cm_city.name ILIKE '%' || search_word || '%'
            )
        END
      );

    v_total_pages := CASE WHEN v_total_records > 0 THEN CEIL(v_total_records::DECIMAL / NULLIF(v_limit, 0)::DECIMAL) ELSE 0 END;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB) INTO v_records
    FROM (
        SELECT
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            mu.street,
            COALESCE(cm_city.name, '') AS city,
            COALESCE(sm.name, '') AS state,
            sm.name AS state_name,
            fs.name AS industry_name,
            COALESCE(mu.is_fuel_customer, FALSE) AS is_fuel_customer,
            COALESCE(mu.is_fuel_vendor, FALSE) AS is_fuel_vendor,
            COALESCE(mu.is_active, FALSE) AS is_active,
            mu.account_receivable_id,
            aa_rec.name AS account_receivable_name,
            aa_rec.code AS account_receivable_code,
            mu.account_payable_id,
            aa_pay.name AS account_payable_name,
            aa_pay.code AS account_payable_code,
            CASE
                WHEN mu.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END AS image_url
        FROM mobile_users mu
        LEFT JOIN user_type ut ON ut.id = mu.type_id
        LEFT JOIN industry_city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN industry_state_master sm ON sm.id = mu.state_id
        LEFT JOIN industry_country_master cm ON cm.id = mu.country_id
        LEFT JOIN industry fs ON fs.id = mu.industry_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN account_account aa_rec ON aa_rec.id = mu.account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = mu.account_payable_id
        LEFT JOIN (
            SELECT
                m.mobile_user_id,
                SUM(GREATEST(inv_sums.total_amount - COALESCE(alloc.total_paid, 0.0), 0.0)) AS total_inv_due
            FROM account_move m
            JOIN account_move_state ams ON ams.id = m.state_id
            JOIN (
                SELECT move_id, SUM(subtotal) AS total_amount
                FROM account_move_line
                GROUP BY move_id
            ) inv_sums ON inv_sums.move_id = m.id
            LEFT JOIN public.v_account_move_paid_totals alloc ON alloc.move_id = m.id
            WHERE m.mobile_user_id IS NOT NULL
              AND LOWER(TRIM(ams.name)) = 'confirmed'
            GROUP BY m.mobile_user_id
        ) due_agg ON due_agg.mobile_user_id = mu.id
        LEFT JOIN (
            SELECT
                p.mobile_user_id,
                SUM(GREATEST(p.amount - COALESCE(alloc.total_allocated, 0.0), 0.0)) AS total_unalloc_pmt
            FROM account_payment p
            LEFT JOIN public.v_account_payment_allocated_totals alloc ON alloc.payment_id = p.id
            WHERE p.mobile_user_id IS NOT NULL
            GROUP BY p.mobile_user_id
        ) pmt_agg ON pmt_agg.mobile_user_id = mu.id
        WHERE mu.is_fuel_vendor IS TRUE
          AND (v_admin_type_id IS NULL OR mu.type_id = v_admin_type_id OR COALESCE(mu.is_fuel_customer, FALSE) IS TRUE)
          AND (v_id IS NULL OR mu.id = v_id)
          AND (CASE WHEN fs_id IS NULL THEN mu.industry_id IS NULL ELSE mu.industry_id = fs_id END)
          AND (v_active IS NULL OR mu.is_active = v_active)
          AND (
            search_word = ''
            OR CASE
                WHEN column_name IN ('name', 'user_name') THEN mu.name ILIKE '%' || search_word || '%'
                WHEN column_name IN ('email') THEN mu.email ILIKE '%' || search_word || '%'
                WHEN column_name IN ('mobile_number', 'mobile') THEN mu.mobile_number ILIKE '%' || search_word || '%'
                WHEN column_name IN ('city', 'city_name') THEN cm_city.name ILIKE '%' || search_word || '%'
                ELSE (
                    mu.name ILIKE '%' || search_word || '%'
                    OR mu.email ILIKE '%' || search_word || '%'
                    OR mu.mobile_number ILIKE '%' || search_word || '%'
                    OR cm_city.name ILIKE '%' || search_word || '%'
                )
            END
          )
        ORDER BY mu.id DESC
        LIMIT v_limit OFFSET v_offset
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', COALESCE(v_total_records, 0),
        'total_pages', COALESCE(v_total_pages, 0),
        'page_size', v_limit,
        'data', v_records
    );
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.post_vat_ledger_for_move(p_move_id INT)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    v_move_rec RECORD;
    v_type_name VARCHAR;
    v_is_bill BOOLEAN := FALSE;
    v_ledger_type_id INT;
    v_tax_rec RECORD;
BEGIN
    IF p_move_id IS NULL THEN
        RETURN;
    END IF;

    -- Ensure ledger_types table has seed records
    IF NOT EXISTS (SELECT 1 FROM ledger_types WHERE LOWER(code) = 'sale') THEN
        INSERT INTO ledger_types (code, name) VALUES ('sale', 'Sale');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM ledger_types WHERE LOWER(code) = 'purchase') THEN
        INSERT INTO ledger_types (code, name) VALUES ('purchase', 'Purchase');
    END IF;

    -- Fetch move details including industry_id
    SELECT m.id, m.name, m.move_date, m.industry_id, m.type_id, amt.name AS type_name
    INTO v_move_rec
    FROM account_move m
    LEFT JOIN account_move_type amt ON amt.id = m.type_id
    WHERE m.id = p_move_id;

    IF v_move_rec.id IS NULL THEN
        RETURN;
    END IF;

    v_type_name := LOWER(TRIM(COALESCE(v_move_rec.type_name, '')));
    IF v_type_name = 'bill' OR v_type_name LIKE '%purchase%' OR v_type_name LIKE '%vendor%' THEN
        v_is_bill := TRUE;
    END IF;

    -- Resolve ledger_type_id ('sale' or 'purchase')
    IF v_is_bill THEN
        SELECT id INTO v_ledger_type_id FROM ledger_types WHERE LOWER(code) = 'purchase' LIMIT 1;
        IF v_ledger_type_id IS NULL THEN
            SELECT id INTO v_ledger_type_id FROM ledger_types WHERE LOWER(name) = 'purchase' LIMIT 1;
        END IF;
    ELSE
        SELECT id INTO v_ledger_type_id FROM ledger_types WHERE LOWER(code) = 'sale' LIMIT 1;
        IF v_ledger_type_id IS NULL THEN
            SELECT id INTO v_ledger_type_id FROM ledger_types WHERE LOWER(name) = 'sale' LIMIT 1;
        END IF;
    END IF;

    -- Clear existing vat_ledger entries for this move_id
    DELETE FROM vat_ledger WHERE move_id = p_move_id;

    -- Calculate grouped VAT tax amounts per tax_id (ONLY for taxes where is_vat = true)
    FOR v_tax_rec IN
        SELECT
            at.id AS tax_id,
            ROUND(SUM(
                GREATEST(
                    (COALESCE(aml.untaxed_amount, 0.0) * (COALESCE(at.percentage, 0.0) / 100.0)),
                    (COALESCE(aml.quantity, 0.0) * COALESCE(at.min_unit_tax, 0.0))
                )
            )::numeric, 2)::FLOAT AS total_vat_amount
        FROM account_move_line aml
        JOIN account_tax_rel rel ON rel.move_line_id = aml.id
        JOIN account_tax at ON at.id = rel.tax_id
        WHERE aml.move_id = p_move_id
          AND COALESCE(at.is_vat, false) = true
        GROUP BY at.id
    LOOP
        IF v_tax_rec.total_vat_amount > 0 THEN
            IF v_is_bill THEN
                INSERT INTO vat_ledger (
                    move_id, industry_id, ledger_type_id, tax_id, date, credit, debit, balance, reference
                ) VALUES (
                    p_move_id, v_move_rec.industry_id, v_ledger_type_id, v_tax_rec.tax_id, COALESCE(v_move_rec.move_date, CURRENT_DATE), 0.0, v_tax_rec.total_vat_amount, 0.0, v_move_rec.name
                );
            ELSE
                INSERT INTO vat_ledger (
                    move_id, industry_id, ledger_type_id, tax_id, date, credit, debit, balance, reference
                ) VALUES (
                    p_move_id, v_move_rec.industry_id, v_ledger_type_id, v_tax_rec.tax_id, COALESCE(v_move_rec.move_date, CURRENT_DATE), v_tax_rec.total_vat_amount, 0.0, 0.0, v_move_rec.name
                );
            END IF;
        END IF;
    END LOOP;
END;
$BODY$;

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

        SELECT EXISTS (
            SELECT 1
            FROM fuel_shift_transaction fst
            JOIN account_move_line aml ON aml.id = fst.account_move_line_id
            JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
            WHERE aml.move_id = v_id
              AND LOWER(TRIM(tm.code)) = 'debit'
        )
        INTO v_has_debit_tx;

        SELECT EXISTS (
            SELECT 1
            FROM fuel_shift_product_sale fps
            JOIN account_move_line aml ON aml.id = fps.account_move_line_id
            JOIN fuel_shift_transaction_type_master tm ON tm.id = fps.type_id
            WHERE aml.move_id = v_id
              AND LOWER(TRIM(tm.code)) = 'debit'
        )
        INTO v_has_debit_prod_sale;

        IF v_is_debit_invoice OR v_has_debit_tx OR v_has_debit_prod_sale THEN
            v_shift_id_to_check := v_move_rec.shift_id;
            IF v_shift_id_to_check IS NULL THEN
                SELECT fst.shift_id
                INTO v_shift_id_to_check
                FROM fuel_shift_transaction fst
                JOIN account_move_line aml ON aml.id = fst.account_move_line_id
                JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
                WHERE aml.move_id = v_id
                  AND LOWER(TRIM(tm.code)) = 'debit'
                  AND fst.shift_id IS NOT NULL
                LIMIT 1;
            END IF;
            IF v_shift_id_to_check IS NULL THEN
                SELECT fps.shift_id
                INTO v_shift_id_to_check
                FROM fuel_shift_product_sale fps
                JOIN account_move_line aml ON aml.id = fps.account_move_line_id
                JOIN fuel_shift_transaction_type_master tm ON tm.id = fps.type_id
                WHERE aml.move_id = v_id
                  AND LOWER(TRIM(tm.code)) = 'debit'
                  AND fps.shift_id IS NOT NULL
                LIMIT 1;
            END IF;

            IF v_shift_id_to_check IS NOT NULL THEN
                SELECT LOWER(TRIM(sm.name))
                INTO v_shift_state_name
                FROM fuel_shift fs
                JOIN fuel_shift_state_master sm ON sm.id = fs.state_id
                WHERE fs.id = v_shift_id_to_check;

                IF v_shift_state_name IS NULL OR v_shift_state_name <> 'in progress' THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Debit invoice cannot be reset to draft because the shift is not in progress.');
                    RETURN;
                END IF;

                v_must_be_member := COALESCE(
                    (local_result->>'must_be_shift_member')::BOOLEAN,
                    public._resolve_user_must_be_shift_member(v_acting_user_id, v_move_rec.industry_id, 'client_debit_invoice_must_be_shift_member')
                );
                v_member_err := public._validate_user_shift_membership(v_acting_user_id, v_shift_id_to_check, v_must_be_member, v_is_super_user);
                IF v_member_err IS NOT NULL THEN
                    result := jsonb_build_object('code', 1, 'status', false, 'message', v_member_err);
                    RETURN;
                END IF;
            END IF;

            FOR v_tx_rec IN
                SELECT fst.id, fst.shift_id, fst.nozzle_id, fst.litres
                FROM fuel_shift_transaction fst
                JOIN account_move_line aml ON aml.id = fst.account_move_line_id
                JOIN fuel_shift_transaction_type_master tm ON tm.id = fst.type_id
                WHERE aml.move_id = v_id
                  AND LOWER(TRIM(tm.code)) = 'debit'
            LOOP
                IF v_tx_rec.nozzle_id IS NOT NULL AND COALESCE(v_tx_rec.litres, 0.0) > 0 THEN
                    IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'update_nozzle_reading_helper') THEN
                        CALL public.update_nozzle_reading_helper(COALESCE(v_tx_rec.shift_id, v_move_rec.shift_id), v_tx_rec.nozzle_id, 0.0, -v_tx_rec.litres::FLOAT, 0.0, 0.0);
                    END IF;

                    UPDATE industry_tank
                    SET stock = stock + v_tx_rec.litres
                    WHERE id = (SELECT fuel_tank_id FROM machine_nozzle WHERE id = v_tx_rec.nozzle_id LIMIT 1);
                END IF;

                DELETE FROM fuel_shift_transaction WHERE id = v_tx_rec.id;
            END LOOP;

            FOR v_ps_rec IN
                SELECT fps.id, fps.product_id, fps.quantity
                FROM fuel_shift_product_sale fps
                JOIN account_move_line aml ON aml.id = fps.account_move_line_id
                JOIN fuel_shift_transaction_type_master tm ON tm.id = fps.type_id
                WHERE aml.move_id = v_id
                  AND LOWER(TRIM(tm.code)) = 'debit'
            LOOP
                PERFORM set_config('app.audit_skip', 'true', true);
                UPDATE product_product
                SET industry_available_quantity = COALESCE(industry_available_quantity, 0) + COALESCE(v_ps_rec.quantity, 0)
                WHERE id = v_ps_rec.product_id;
                PERFORM set_config('app.audit_skip', 'false', true);

                DELETE FROM industry_product_stock WHERE sale_id = v_ps_rec.id;
                DELETE FROM fuel_shift_product_sale_payment_history WHERE product_sale_id = v_ps_rec.id;
                DELETE FROM fuel_shift_product_sale_tax_rel WHERE fuel_shift_product_sale_id = v_ps_rec.id;
                DELETE FROM fuel_shift_product_sale WHERE id = v_ps_rec.id;
            END LOOP;
        END IF;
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

CREATE OR REPLACE PROCEDURE public.settle_invoice_bill_netoff(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_payload JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_invoice_id INT := NULLIF(v_payload->>'invoice_id', '')::INT;
    v_bill_id INT := NULLIF(v_payload->>'bill_id', '')::INT;
    v_station_id INT := NULLIF(v_payload->>'industry_id', '')::INT;
    v_access_scope TEXT := LOWER(TRIM(COALESCE(v_payload->>'access_scope', 'client')));
    v_filler_id INT := NULLIF(v_payload->>'filler_id', '')::INT;
    v_amount NUMERIC(14,2);
    v_invoice RECORD;
    v_bill RECORD;
    v_invoice_line RECORD;
    v_bill_line RECORD;
    v_invoice_residual NUMERIC(14,2);
    v_bill_residual NUMERIC(14,2);
    v_create_result JSON := '{}'::JSON;
    v_confirm_result JSON := '{}'::JSON;
    v_reconcile_result JSON := '{}'::JSON;
    v_entry_id INT;
    v_entry_payable_line_id INT;
    v_entry_receivable_line_id INT;
    v_ref TEXT;
BEGIN
    BEGIN
        v_amount := ROUND((v_payload->>'amount')::NUMERIC, 2);
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Settlement amount must be a valid number.');
        RETURN;
    END;
    IF v_invoice_id IS NULL OR v_bill_id IS NULL OR v_amount IS NULL OR v_amount <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice, Bill and a positive settlement amount are required.');
        RETURN;
    END IF;
    IF v_access_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid access scope is required.');
        RETURN;
    END IF;
    IF v_access_scope = 'client' AND (v_station_id IS NULL OR v_station_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Authenticated Industry is required.');
        RETURN;
    END IF;

    -- Lock both documents in a consistent order, then re-read them and their residuals.
    PERFORM m.id FROM account_move m
    WHERE m.id IN (v_invoice_id, v_bill_id)
      AND (v_access_scope = 'admin' OR m.industry_id = v_station_id)
    ORDER BY m.id FOR UPDATE;
    IF v_access_scope = 'admin' THEN
        SELECT m.industry_id INTO v_station_id
        FROM account_move m
        WHERE m.id = v_invoice_id;
    END IF;
    IF v_access_scope = 'client' AND (v_station_id IS NULL OR v_station_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice and Bill must belong to a Industry.');
        RETURN;
    END IF;
    IF v_access_scope = 'client'
       AND (SELECT COUNT(*) FROM account_move WHERE id IN (v_invoice_id, v_bill_id) AND industry_id = v_station_id) <> 2 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice and Bill must belong to this Industry.');
        RETURN;
    END IF;

    SELECT m.id, m.name, m.ref, m.move_date, m.mobile_user_id, m.industry_id,
           LOWER(COALESCE(mt.code, mt.name, '')) AS kind,
           LOWER(COALESCE(ms.code, ms.name, '')) AS state
    INTO v_invoice
    FROM account_move m JOIN account_move_type mt ON mt.id = m.type_id
    JOIN account_move_state ms ON ms.id = m.state_id
    WHERE m.id = v_invoice_id;
    SELECT m.id, m.name, m.ref, m.move_date, m.mobile_user_id, m.industry_id,
           LOWER(COALESCE(mt.code, mt.name, '')) AS kind,
           LOWER(COALESCE(ms.code, ms.name, '')) AS state
    INTO v_bill
    FROM account_move m JOIN account_move_type mt ON mt.id = m.type_id
    JOIN account_move_state ms ON ms.id = m.state_id
    WHERE m.id = v_bill_id;

    IF v_invoice.kind IS NULL OR v_invoice.kind NOT IN ('out_invoice', 'invoice')
       OR v_bill.kind IS NULL OR v_bill.kind NOT IN ('in_invoice', 'bill', 'vendor_bill', 'in_bill') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected documents must be a Customer Invoice and a Vendor Bill.');
        RETURN;
    END IF;
    IF v_invoice.state IS NULL OR v_invoice.state NOT IN ('confirmed', 'posted')
       OR v_bill.state IS NULL OR v_bill.state NOT IN ('confirmed', 'posted') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Both documents must be posted before settlement.');
        RETURN;
    END IF;
    IF v_invoice.mobile_user_id IS NULL OR v_invoice.mobile_user_id <> v_bill.mobile_user_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invoice and Bill must belong to the same partner.');
        RETURN;
    END IF;

    -- Lock eligible source lines before validating residuals to prevent concurrent net-off.
    SELECT aml.id, aml.account_id, aml.debit, aml.credit
    INTO v_invoice_line
    FROM account_move_line aml
    JOIN account_account aa ON aa.id = aml.account_id
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE aml.move_id = v_invoice_id AND LOWER(at.code) = 'asset_receivable'
    ORDER BY aml.id LIMIT 1 FOR UPDATE OF aml;
    SELECT aml.id, aml.account_id, aml.debit, aml.credit
    INTO v_bill_line
    FROM account_move_line aml
    JOIN account_account aa ON aa.id = aml.account_id
    JOIN account_type at ON at.id = aa.account_type_id
    WHERE aml.move_id = v_bill_id AND LOWER(at.code) = 'liability_payable'
    ORDER BY aml.id LIMIT 1 FOR UPDATE OF aml;
    IF v_invoice_line.id IS NULL OR v_bill_line.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Documents do not have eligible reconcilable Receivable and Payable lines.');
        RETURN;
    END IF;
    v_invoice_residual := public.get_account_move_line_residual(v_invoice_line.id);
    v_bill_residual := public.get_account_move_line_residual(v_bill_line.id);
    IF v_invoice_residual <= 0 OR v_bill_residual <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Both documents must have outstanding amounts.');
        RETURN;
    END IF;
    IF v_amount > LEAST(v_invoice_residual, v_bill_residual) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Settlement amount exceeds the available outstanding amount.');
        RETURN;
    END IF;

    v_ref := 'Net-off: ' || COALESCE(NULLIF(v_invoice.name, ''), NULLIF(v_invoice.ref, ''), v_invoice_id::TEXT)
             || ' / ' || COALESCE(NULLIF(v_bill.name, ''), NULLIF(v_bill.ref, ''), v_bill_id::TEXT);
    v_create_result := jsonb_build_object(
        'access_scope', v_access_scope, 'industry_id', v_station_id, 'filler_id', v_filler_id,
        'move_date', CURRENT_DATE, 'ref', v_ref,
        'lines', jsonb_build_array(
            jsonb_build_object('account_id', v_bill_line.account_id, 'mobile_user_id', v_invoice.mobile_user_id,
                'name', 'Accounts Payable Net-Off', 'debit', v_amount, 'credit', 0),
            jsonb_build_object('account_id', v_invoice_line.account_id, 'mobile_user_id', v_invoice.mobile_user_id,
                'name', 'Accounts Receivable Net-Off', 'debit', 0, 'credit', v_amount)
        )
    );
    CALL public.create_journal_entry(v_create_result);
    IF COALESCE((v_create_result::JSONB->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_create_result::JSONB->>'message', 'Net-off Journal Entry creation failed.');
    END IF;
    v_entry_id := NULLIF(v_create_result::JSONB->'data'->>'id', '')::INT;
    IF v_entry_id IS NULL THEN
        RAISE EXCEPTION 'Net-off Journal Entry was not created.';
    END IF;

    v_confirm_result := jsonb_build_object('move_id', v_entry_id, 'access_scope', v_access_scope, 'industry_id', v_station_id);
    CALL public.confirm_journal_entry(v_confirm_result);
    IF COALESCE((v_confirm_result::JSONB->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_confirm_result::JSONB->>'message', 'Net-off Journal Entry posting failed.');
    END IF;

    SELECT id INTO v_entry_payable_line_id FROM account_move_line
    WHERE move_id = v_entry_id AND account_id = v_bill_line.account_id AND debit = v_amount ORDER BY id LIMIT 1;
    SELECT id INTO v_entry_receivable_line_id FROM account_move_line
    WHERE move_id = v_entry_id AND account_id = v_invoice_line.account_id AND credit = v_amount ORDER BY id LIMIT 1;
    IF v_entry_payable_line_id IS NULL OR v_entry_receivable_line_id IS NULL THEN
        RAISE EXCEPTION 'Net-off Journal Entry lines could not be located.';
    END IF;

    v_reconcile_result := '{}'::JSON;
    CALL public.reconcile_move_lines(v_entry_payable_line_id, v_bill_line.id, v_amount, v_reconcile_result);
    IF COALESCE((v_reconcile_result::JSONB->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_reconcile_result::JSONB->>'message', 'Bill Payable reconciliation failed.');
    END IF;
    v_reconcile_result := '{}'::JSON;
    CALL public.reconcile_move_lines(v_invoice_line.id, v_entry_receivable_line_id, v_amount, v_reconcile_result);
    IF COALESCE((v_reconcile_result::JSONB->>'status')::BOOLEAN, FALSE) IS NOT TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_reconcile_result::JSONB->>'message', 'Invoice Receivable reconciliation failed.');
    END IF;

    result := jsonb_build_object('code', 0, 'status', true,
        'message', 'Invoice and Bill settled successfully.',
        'data', jsonb_build_object('journal_entry_id', v_entry_id, 'amount', v_amount));
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.unreconcile_client_net_off(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_move_id INT := (result->>'move_id')::INT;
    v_entry_id INT := (result->>'journal_entry_id')::INT;
    v_station_id INT := (result->>'industry_id')::INT;
    v_is_admin BOOLEAN := COALESCE(result->>'access_scope' = 'admin', FALSE);
    v_invoice RECORD;
    v_bill RECORD;
    v_cleanup JSON;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 OR v_entry_id IS NULL OR v_entry_id <= 0
       OR (NOT v_is_admin AND COALESCE(v_station_id, 0) <= 0) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'An Invoice or Vendor Bill, Netting-off Journal Entry, and Industry are required.');
        RETURN;
    END IF;

    -- Match the reconciliation engine's transaction lock. NOWAIT prevents a
    -- lock inversion with callers that already hold a move or line lock.
    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    -- For Admin requests the locked entry determines the settlement's scope.
    SELECT industry_id INTO v_station_id FROM account_move
    WHERE id = v_entry_id AND (v_is_admin OR industry_id = v_station_id)
    FOR UPDATE NOWAIT;
    IF NOT FOUND THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Netting-off Journal Entry was not found for this Industry.');
        RETURN;
    END IF;

    SELECT allocation.allocation_id, allocation.entry_line_id, allocation.document_line_id,
           document.move_id, allocation.amount, allocation.full_reconcile_id
    INTO v_invoice
    FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL) allocation
    JOIN account_move_line entry ON entry.id = allocation.entry_line_id
    JOIN account_move_line document ON document.id = allocation.document_line_id
    WHERE entry.credit = allocation.amount;

    SELECT allocation.allocation_id, allocation.entry_line_id, allocation.document_line_id,
           document.move_id, allocation.amount, allocation.full_reconcile_id
    INTO v_bill
    FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL) allocation
    JOIN account_move_line entry ON entry.id = allocation.entry_line_id
    JOIN account_move_line document ON document.id = allocation.document_line_id
    WHERE entry.debit = allocation.amount;

    IF v_invoice.allocation_id IS NULL OR v_bill.allocation_id IS NULL
       OR v_move_id NOT IN (v_invoice.move_id, v_bill.move_id) OR v_invoice.amount <> v_bill.amount
       OR (SELECT COUNT(*) FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL)) <> 2 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Both Netting-off allocations must still be linked to the selected Invoice or Vendor Bill.');
        RETURN;
    END IF;

    PERFORM id FROM account_move WHERE id IN (v_invoice.move_id, v_bill.move_id)
    ORDER BY id FOR UPDATE NOWAIT;

    -- Lock lines in affected full groups before the shared unlink helper can
    -- clear their full-group metadata. Keep all unrelated partial allocations.
    PERFORM line.id FROM account_move_line line
    WHERE line.id IN (v_invoice.entry_line_id, v_invoice.document_line_id, v_bill.entry_line_id, v_bill.document_line_id)
       OR line.full_reconcile_id IN (v_invoice.full_reconcile_id, v_bill.full_reconcile_id)
    ORDER BY line.id FOR UPDATE NOWAIT;

    PERFORM id FROM account_partial_reconcile
    WHERE id IN (v_invoice.allocation_id, v_bill.allocation_id)
       OR full_reconcile_id IN (v_invoice.full_reconcile_id, v_bill.full_reconcile_id)
    ORDER BY id FOR UPDATE NOWAIT;

    IF (SELECT COUNT(*) FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL) allocation
        WHERE allocation.allocation_id IN (v_invoice.allocation_id, v_bill.allocation_id)) <> 2
       OR EXISTS (
           SELECT 1 FROM account_move move
           LEFT JOIN account_move_state state ON state.id = move.state_id
           WHERE move.id IN (v_entry_id, v_invoice.move_id, v_bill.move_id)
             AND (move.industry_id IS DISTINCT FROM v_station_id
                  OR LOWER(TRIM(COALESCE(state.code, ''))) NOT IN ('confirmed', 'posted')
                     AND LOWER(TRIM(COALESCE(state.name, ''))) NOT IN ('confirmed', 'posted'))
       )
       OR EXISTS (
           SELECT 1 FROM account_move_line line JOIN account_move move ON move.id = line.move_id
           WHERE line.full_reconcile_id IN (v_invoice.full_reconcile_id, v_bill.full_reconcile_id)
             AND move.industry_id IS DISTINCT FROM v_station_id
       )
       OR (v_is_admin AND EXISTS (
           SELECT 1 FROM account_partial_reconcile partial
           JOIN account_move_line line ON line.id IN (partial.debit_move_line_id, partial.credit_move_line_id)
           JOIN account_move move ON move.id = line.move_id
           WHERE partial.full_reconcile_id IN (v_invoice.full_reconcile_id, v_bill.full_reconcile_id)
             AND move.industry_id IS DISTINCT FROM v_station_id
       )) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'The Invoice, Vendor Bill and Netting-off Journal Entry must be posted and accessible.');
        RETURN;
    END IF;


    CALL public.unreconcile_move_lines(v_invoice.allocation_id, v_cleanup);
    IF (v_cleanup->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_cleanup->>'message', 'Invoice allocation could not be unreconciled.');
    END IF;
    CALL public.unreconcile_move_lines(v_bill.allocation_id, v_cleanup);
    IF (v_cleanup->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION '%', COALESCE(v_cleanup->>'message', 'Vendor Bill allocation could not be unreconciled.');
    END IF;

    result := json_build_object('code', 0, 'status', true, 'message', 'Netting-off settlement unreconciled successfully.');
EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
    result := json_build_object('code', 1, 'status', false, 'message', 'The settlement is being updated. Refresh the Invoice and try again.');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.unreconcile_client_net_off_groups(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_entry_id INT := (result->>'journal_entry_id')::INT;
    v_station_id INT := (result->>'industry_id')::INT;
    v_is_admin BOOLEAN := COALESCE(result->>'access_scope' = 'admin', FALSE);
    v_selected_ids INT[];
    v_allocation_ids INT[];
    v_line_ids INT[];
    v_move_ids INT[];
    v_full_ids INT[];
    v_allocation_id INT;
    v_cleanup JSON;
BEGIN
    SELECT ARRAY(SELECT DISTINCT value::INT FROM json_array_elements_text(result->'move_line_ids'))
    INTO v_selected_ids;
    IF v_entry_id IS NULL OR v_entry_id <= 0
       OR (NOT v_is_admin AND COALESCE(v_station_id, 0) <= 0)
       OR cardinality(v_selected_ids) = 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'A Netting-off Journal Entry and selected Journal Items are required.');
        RETURN;
    END IF;

    -- Use the reconciliation engine's lock and avoid waiting on rows held by
    -- callers that acquired their row locks before this advisory lock.
    PERFORM pg_advisory_xact_lock(hashtext('reconcile_move_lines_global'));

    -- Every selected item must be an endpoint of an allocation that still
    -- belongs to this Netting-off Journal Entry.
    IF EXISTS (
        SELECT id FROM unnest(v_selected_ids) selected(id)
        EXCEPT
        SELECT endpoint.line_id
        FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL, TRUE) allocation
        CROSS JOIN LATERAL (VALUES (allocation.entry_line_id), (allocation.document_line_id)) endpoint(line_id)
    ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'Select active reconciled Journal Items linked to this Netting-off Journal Entry.');
        RETURN;
    END IF;

    -- Resolve only the Netting-off allocations touched by the selected items.
    -- Selecting either endpoint of an allocation selects that allocation, and
    -- DISTINCT prevents a both-endpoints selection from deleting it twice.
    SELECT ARRAY(
        SELECT DISTINCT allocation.allocation_id
        FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL, TRUE) allocation
        WHERE allocation.entry_line_id = ANY(v_selected_ids)
           OR allocation.document_line_id = ANY(v_selected_ids)
        ORDER BY allocation.allocation_id
    ) INTO v_allocation_ids;

    IF cardinality(v_allocation_ids) = 0 THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'No active Netting-off allocation was found for the selected Journal Items.');
        RETURN;
    END IF;

    SELECT ARRAY(
        SELECT DISTINCT endpoint.line_id
        FROM account_partial_reconcile partial
        CROSS JOIN LATERAL (VALUES (partial.debit_move_line_id), (partial.credit_move_line_id)) endpoint(line_id)
        WHERE partial.id = ANY(v_allocation_ids)
        ORDER BY endpoint.line_id
    ) INTO v_line_ids;

    SELECT ARRAY(SELECT DISTINCT move_id FROM account_move_line WHERE id = ANY(v_line_ids) ORDER BY move_id)
    INTO v_move_ids;

    IF cardinality(v_line_ids) = 0 OR EXISTS (
        SELECT 1 FROM account_move WHERE id = ANY(v_move_ids)
          AND industry_id IS DISTINCT FROM v_station_id
    ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', CASE WHEN v_is_admin
            THEN 'The selected Netting-off allocations must belong to the Admin accounting scope.'
            ELSE 'The selected Netting-off allocations must belong to your Industry.' END);
        RETURN;
    END IF;

    SELECT ARRAY(
        SELECT DISTINCT full_reconcile_id FROM account_partial_reconcile
        WHERE id = ANY(v_allocation_ids) AND full_reconcile_id IS NOT NULL
        ORDER BY full_reconcile_id
    ) INTO v_full_ids;

    PERFORM id FROM account_move
    WHERE id = v_entry_id OR id = ANY(v_move_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    PERFORM id FROM account_move_line
    WHERE id = ANY(v_line_ids) OR full_reconcile_id = ANY(v_full_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    PERFORM id FROM account_partial_reconcile
    WHERE id = ANY(v_allocation_ids) OR full_reconcile_id = ANY(v_full_ids)
    ORDER BY id FOR UPDATE NOWAIT;

    -- Revalidate after locking so a concurrent reconciliation cannot widen the
    -- deletion scope or leave one of the selected allocations behind.
    IF (SELECT COUNT(*) FROM account_partial_reconcile WHERE id = ANY(v_allocation_ids))
           <> cardinality(v_allocation_ids)
       OR EXISTS (
           SELECT id FROM unnest(v_allocation_ids) selected(id)
           EXCEPT
           SELECT allocation_id FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL, TRUE)
       )
       OR EXISTS (
           SELECT id FROM unnest(v_selected_ids) selected(id)
           EXCEPT
           SELECT endpoint.line_id
           FROM public.get_client_net_off_allocations(v_entry_id, v_station_id, NULL, TRUE) allocation
           CROSS JOIN LATERAL (VALUES (allocation.entry_line_id), (allocation.document_line_id)) endpoint(line_id)
       )
       OR EXISTS (
           SELECT 1 FROM account_move WHERE id = ANY(v_move_ids)
             AND industry_id IS DISTINCT FROM v_station_id
       )
       OR NOT EXISTS (
           SELECT 1 FROM account_move move
           JOIN account_move_state state ON state.id = move.state_id
           WHERE move.id = v_entry_id AND move.industry_id IS NOT DISTINCT FROM v_station_id
             AND (LOWER(TRIM(COALESCE(state.code, ''))) IN ('confirmed', 'posted')
                  OR LOWER(TRIM(COALESCE(state.name, ''))) IN ('confirmed', 'posted'))
       ) THEN
        result := json_build_object('code', 1, 'status', false, 'message', 'The selected Netting-off allocations must still be linked to a posted Netting-off Journal Entry.');
        RETURN;
    END IF;

    FOREACH v_allocation_id IN ARRAY v_allocation_ids LOOP
        CALL public.unreconcile_move_lines(v_allocation_id, v_cleanup);
        IF (v_cleanup->>'status')::BOOLEAN IS DISTINCT FROM TRUE THEN
            RAISE EXCEPTION '%', COALESCE(v_cleanup->>'message', 'The selected Netting-off allocation could not be unreconciled.');
        END IF;
    END LOOP;

    result := json_build_object(
        'code', 0, 'status', true,
        'message', 'Selected Netting-off allocations unreconciled successfully.',
        'data', json_build_object(
            'removed_allocation_count', cardinality(v_allocation_ids),
            'affected_move_ids', v_move_ids
        )
    );
EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
    result := json_build_object('code', 1, 'status', false, 'message', 'The settlement is being updated. Refresh the Journal Items and try again.');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.update_account_account(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT);
    v_code VARCHAR := NULLIF(TRIM(local_result ->> 'code'), '');
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_account_type_id INT := (local_result ->> 'account_type_id')::INT;
    v_is_non_trade_supplied BOOLEAN := local_result -> 'is_non_trade' IS NOT NULL;
    v_is_non_trade BOOLEAN;
    v_existing_is_non_trade BOOLEAN;
    v_existing_account_type_id INT;
    v_effective_account_type_id INT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM account_account
        WHERE id = v_id
          AND customer_id IS NULL
          AND industry_id IS NULL
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account record not found.');
        RETURN;
    END IF;

    SELECT account_type_id, is_non_trade
    INTO v_existing_account_type_id, v_existing_is_non_trade
    FROM account_account
    WHERE id = v_id;

    IF v_is_non_trade_supplied THEN
        IF json_typeof(local_result -> 'is_non_trade') <> 'boolean' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'is_non_trade must be a Boolean.');
            RETURN;
        END IF;
        v_is_non_trade := (local_result ->> 'is_non_trade')::BOOLEAN;
    ELSE
        v_is_non_trade := COALESCE(v_existing_is_non_trade, FALSE);
    END IF;
    v_effective_account_type_id := COALESCE(v_account_type_id, v_existing_account_type_id);

    IF v_account_type_id IS NOT NULL AND v_account_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_type WHERE id = v_account_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected account type does not exist.');
            RETURN;
        END IF;
    END IF;

    IF v_is_non_trade AND NOT EXISTS (
        SELECT 1 FROM account_type
        WHERE id = v_effective_account_type_id
          AND LOWER(TRIM(COALESCE(code, ''))) IN ('asset_receivable', 'liability_payable')
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Non-trade accounts must use the Receivable or Payable account type.');
        RETURN;
    END IF;

    IF v_code IS NOT NULL AND EXISTS (
        SELECT 1 FROM account_account
        WHERE LOWER(TRIM(code)) = LOWER(TRIM(v_code))
          AND id <> v_id
          AND customer_id IS NULL
          AND industry_id IS NULL
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account with this code already exists.');
        RETURN;
    END IF;

    UPDATE account_account
    SET
        code = COALESCE(v_code, code),
        name = COALESCE(v_name, name),
        account_type_id = COALESCE(v_account_type_id, account_type_id),
        is_non_trade = v_is_non_trade
    WHERE id = v_id
      AND customer_id IS NULL
      AND industry_id IS NULL;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account updated successfully.'
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.update_account_move_line(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_move_id INT := (local_result->>'move_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_product_id INT := (local_result->>'product_id')::INT;
    v_nozzle_id INT := (local_result->>'nozzle_id')::INT;
    v_quantity FLOAT := (local_result->>'quantity')::FLOAT;
    v_price FLOAT := (local_result->>'price')::FLOAT;
    v_debit FLOAT := (local_result->>'debit')::FLOAT;
    v_credit FLOAT := (local_result->>'credit')::FLOAT;
    v_mobile_user_id INT := (local_result->>'mobile_user_id')::INT;
    v_tax_pct FLOAT := 0.0;
    v_untaxed FLOAT;
    v_tax_amt FLOAT;
    v_subtotal FLOAT;
    v_tax_included BOOLEAN := TRUE;

    cur_move_id INT;
    cur_prod_id INT;
    cur_nozzle_id INT;
    cur_qty FLOAT;
    cur_price FLOAT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invoice line ID is required.'
        );
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Account not found.'
        );
        RETURN;
    END IF;

    SELECT move_id, product_id, nozzle_id, quantity, price
    INTO cur_move_id, cur_prod_id, cur_nozzle_id, cur_qty, cur_price
    FROM account_move_line
    WHERE id = v_id;

    IF cur_move_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invoice line record not found.'
        );
        RETURN;
    END IF;

    v_move_id := COALESCE(v_move_id, cur_move_id);
    v_product_id := COALESCE(v_product_id, cur_prod_id);
    v_nozzle_id := COALESCE(v_nozzle_id, cur_nozzle_id);
    v_quantity := COALESCE(v_quantity, cur_qty, 1.0);
    v_price := COALESCE(v_price, cur_price, 0.0);

    SELECT COALESCE(tax_included, TRUE) INTO v_tax_included FROM account_move WHERE id = v_move_id;

    -- Calculate tax
    IF (local_result->'tax_ids') IS NOT NULL AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
        SELECT COALESCE(SUM(percentage), 0.0)
        INTO v_tax_pct
        FROM account_tax
        WHERE id IN (
            SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT
        );
    ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
        SELECT COALESCE(percentage, 0.0) INTO v_tax_pct FROM account_tax WHERE id = (local_result->>'tax_id')::INT;
    ELSIF (local_result->'tax_id') IS NOT NULL OR (local_result->'tax_ids') IS NOT NULL THEN
        v_tax_pct := 0.0;
    ELSE
        -- keep current tax from account_tax_rel
        SELECT COALESCE(SUM(at.percentage), 0.0) INTO v_tax_pct
        FROM account_tax_rel rel
        JOIN account_tax at ON at.id = rel.tax_id
        WHERE rel.move_line_id = v_id;
    END IF;

    IF v_tax_included THEN
        v_subtotal := v_quantity * v_price;
        IF v_tax_pct > 0.0 THEN
            v_untaxed := ROUND((v_subtotal / (1.0 + (v_tax_pct / 100.0)))::numeric, 2)::FLOAT;
            v_tax_amt := v_subtotal - v_untaxed;
        ELSE
            v_untaxed := v_subtotal;
            v_tax_amt := 0.0;
        END IF;
    ELSE
        v_untaxed := v_quantity * v_price;
        v_tax_amt := ROUND((v_untaxed * (v_tax_pct / 100.0))::numeric, 2)::FLOAT;
        v_subtotal := v_untaxed + v_tax_amt;
    END IF;

    UPDATE account_move_line
    SET move_id = v_move_id,
        account_id = CASE WHEN local_result ? 'account_id' THEN v_account_id ELSE account_id END,
        product_id = v_product_id,
        nozzle_id = v_nozzle_id,
        mobile_user_id = CASE WHEN local_result ? 'mobile_user_id' THEN v_mobile_user_id ELSE mobile_user_id END,
        quantity = v_quantity,
        price = v_price,
        untaxed_amount = v_untaxed,
        tax_amount = v_tax_amt,
        subtotal = v_subtotal,
        debit = CASE WHEN local_result ? 'debit' THEN v_debit ELSE debit END,
        credit = CASE WHEN local_result ? 'credit' THEN v_credit ELSE credit END
    WHERE id = v_id;

    -- Update account_tax_rel if tax parameters passed
    IF (local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array') OR (local_result ? 'tax_id') THEN
        DELETE FROM account_tax_rel WHERE move_line_id = v_id;

        IF local_result ? 'tax_ids' AND jsonb_typeof(local_result->'tax_ids') = 'array' AND jsonb_array_length(local_result->'tax_ids') > 0 THEN
            INSERT INTO account_tax_rel (tax_id, move_line_id)
            SELECT (jsonb_array_elements_text(local_result->'tax_ids'))::INT, v_id;
        ELSIF (local_result->>'tax_id') IS NOT NULL AND (local_result->>'tax_id')::INT IS NOT NULL THEN
            INSERT INTO account_tax_rel (tax_id, move_line_id)
            VALUES ((local_result->>'tax_id')::INT, v_id);
        END IF;
    END IF;

    -- Re-generate draft accounting journal items if customer invoice is draft
    IF EXISTS (
        SELECT 1 FROM account_move m
        JOIN account_move_state ams ON ams.id = m.state_id
        JOIN account_move_type amt ON amt.id = m.type_id
        WHERE m.id = v_move_id AND LOWER(TRIM(ams.name)) = 'draft' AND LOWER(TRIM(amt.name)) = 'invoice'
    ) THEN
        IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'generate_draft_invoice_journal_items') THEN
            DECLARE
                v_journal_res JSONB := jsonb_build_object('accounting_origin', local_result->>'accounting_origin');
            BEGIN
                CALL public.generate_draft_invoice_journal_items(v_move_id, v_journal_res);
                IF COALESCE((v_journal_res->>'status')::BOOLEAN, FALSE) IS FALSE THEN
                    RAISE EXCEPTION '%', COALESCE(v_journal_res->>'message', 'Invoice line journal regeneration failed.');
                END IF;
            END;
        END IF;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Invoice line updated successfully.'
    );
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.update_admin_payment_term(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_id INT := (local_result ->> 'res_id')::INT;
    term_name TEXT := NULLIF(TRIM(local_result ->> 'name'), '');
    term_days INT := (local_result ->> 'days')::INT;
BEGIN
    IF term_id IS NULL OR term_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term ID is required.');
        RETURN;
    END IF;
    IF term_days IS NOT NULL AND term_days < 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term days must be zero or greater.');
        RETURN;
    END IF;

    UPDATE account_payment_term
    SET name = COALESCE(term_name, name),
        days = COALESCE(term_days, days)
    WHERE id = term_id
      AND industry_id IS NULL
      AND COALESCE(is_template, FALSE) = FALSE;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Admin payment term not found.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Admin payment term updated successfully.');
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.update_customer_default_accounts(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::JSONB, '{}'::JSONB);
    v_customer_id INT := (local_result->>'customer_id')::INT;
    v_default_key TEXT;
    v_account_id INT;
    v_has_default_field BOOLEAN := FALSE;
BEGIN
    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer not found.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_account WHERE customer_id = v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Chart of Accounts is not loaded for this customer.');
        RETURN;
    END IF;

    FOREACH v_default_key IN ARRAY ARRAY[
        'default_sales_account_id',
        'default_purchase_account_id',
        'default_account_receivable_id',
        'default_account_payable_id',
        'default_account_tax_received_id',
        'default_account_tax_paid_id',
        'default_payment_account_id',
        'default_inventory_account_id',
        'default_cogs_account_id'
    ] LOOP
        IF local_result ? v_default_key THEN
            v_has_default_field := TRUE;
            v_account_id := NULLIF(local_result->>v_default_key, '')::INT;
            IF v_account_id < 0 THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account IDs must be positive or null.');
                RETURN;
            END IF;
            IF v_account_id > 0 AND NOT EXISTS (
                SELECT 1 FROM account_account
                WHERE id = v_account_id
                  AND customer_id = v_customer_id
                  AND COALESCE(is_template, FALSE) = FALSE
            ) THEN
                result := jsonb_build_object(
                    'code', 1,
                    'status', false,
                    'message', 'Selected account for ' || v_default_key || ' does not belong to this customer.'
                );
                RETURN;
            END IF;
        END IF;
    END LOOP;

    IF NOT v_has_default_field THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'At least one default account field must be provided.');
        RETURN;
    END IF;

    UPDATE mobile_users
    SET default_sales_account_id = CASE WHEN local_result ? 'default_sales_account_id' THEN NULLIF((local_result->>'default_sales_account_id')::INT, 0) ELSE default_sales_account_id END,
        default_purchase_account_id = CASE WHEN local_result ? 'default_purchase_account_id' THEN NULLIF((local_result->>'default_purchase_account_id')::INT, 0) ELSE default_purchase_account_id END,
        default_account_receivable_id = CASE WHEN local_result ? 'default_account_receivable_id' THEN NULLIF((local_result->>'default_account_receivable_id')::INT, 0) ELSE default_account_receivable_id END,
        default_account_payable_id = CASE WHEN local_result ? 'default_account_payable_id' THEN NULLIF((local_result->>'default_account_payable_id')::INT, 0) ELSE default_account_payable_id END,
        default_account_tax_received_id = CASE WHEN local_result ? 'default_account_tax_received_id' THEN NULLIF((local_result->>'default_account_tax_received_id')::INT, 0) ELSE default_account_tax_received_id END,
        default_account_tax_paid_id = CASE WHEN local_result ? 'default_account_tax_paid_id' THEN NULLIF((local_result->>'default_account_tax_paid_id')::INT, 0) ELSE default_account_tax_paid_id END,
        default_payment_account_id = CASE WHEN local_result ? 'default_payment_account_id' THEN NULLIF((local_result->>'default_payment_account_id')::INT, 0) ELSE default_payment_account_id END,
        default_inventory_account_id = CASE WHEN local_result ? 'default_inventory_account_id' THEN NULLIF((local_result->>'default_inventory_account_id')::INT, 0) ELSE default_inventory_account_id END,
        default_cogs_account_id = CASE WHEN local_result ? 'default_cogs_account_id' THEN NULLIF((local_result->>'default_cogs_account_id')::INT, 0) ELSE default_cogs_account_id END
    WHERE id = v_customer_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Customer default accounts updated successfully.',
        'data', jsonb_build_object('customer_id', v_customer_id)
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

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

CREATE OR REPLACE PROCEDURE public.update_tax(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_id INT := (local_result->>'id')::INT;
    v_name VARCHAR := NULLIF(TRIM((local_result->>'name')::VARCHAR), '');
    v_percentage FLOAT := (local_result->>'percentage')::FLOAT;
    v_type_id INT := (local_result->>'type_id')::INT;
    v_account_id INT := (local_result->>'account_id')::INT;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_is_vat BOOLEAN := (local_result->>'is_vat')::BOOLEAN;
    v_min_unit_tax FLOAT := (local_result->>'min_unit_tax')::FLOAT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_tax WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax record not found.');
        RETURN;
    END IF;

    IF v_type_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_tax_type WHERE id = v_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Tax type not found.');
        RETURN;
    END IF;

    IF v_account_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account not found.');
        RETURN;
    END IF;

    UPDATE account_tax
    SET name = COALESCE(v_name, name),
        percentage = COALESCE(v_percentage, percentage),
        type_id = CASE WHEN local_result ? 'type_id' THEN v_type_id ELSE type_id END,
        account_id = CASE WHEN local_result ? 'account_id' THEN v_account_id ELSE account_id END,
        is_active = CASE WHEN local_result ? 'is_active' THEN v_is_active ELSE is_active END,
        is_vat = CASE WHEN local_result ? 'is_vat' THEN v_is_vat ELSE is_vat END,
        min_unit_tax = CASE WHEN local_result ? 'min_unit_tax' THEN v_min_unit_tax ELSE min_unit_tax END
    WHERE id = v_id;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Tax updated successfully.');
END;
$BODY$;
