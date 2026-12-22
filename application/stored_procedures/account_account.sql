-- ==========================================================
-- Stored Procedures for account_account
-- ==========================================================


-- 1. Create Account Procedure
-- Admin creates accounts only in the Admin Master COA.
DROP PROCEDURE IF EXISTS public.create_account_account;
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


-- Client creates customer-owned accounts using active subscription ownership.
DROP PROCEDURE IF EXISTS public.create_client_account_account;
CREATE OR REPLACE PROCEDURE public.create_client_account_account(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_code VARCHAR := TRIM(local_result ->> 'code');
    v_name VARCHAR := TRIM(local_result ->> 'name');
    v_account_type_id INT := (local_result ->> 'account_type_id')::INT;
    v_is_non_trade BOOLEAN := FALSE;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_request_user_id INT := (local_result ->> 'request_user_id')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result ->> 'is_super_user')::BOOLEAN, FALSE);
    v_customer_id INT;
    new_id INT;
BEGIN
    IF local_result -> 'is_non_trade' IS NOT NULL THEN
        IF json_typeof(local_result -> 'is_non_trade') <> 'boolean' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'is_non_trade must be a Boolean.');
            RETURN;
        END IF;
        v_is_non_trade := (local_result ->> 'is_non_trade')::BOOLEAN;
    END IF;

    IF v_is_super_user AND v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry is required for admin account access.');
        RETURN;
    END IF;

    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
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

    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station does not exist.');
        RETURN;
    END IF;

    SELECT sub.mobile_user_id
    INTO v_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) IN ('active', 'live')
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
      AND sub.mobile_user_id IS NOT NULL
    ORDER BY sub.id DESC
    LIMIT 1;

    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No active subscription customer was found for this Industry.');
        RETURN;
    END IF;

    IF NOT v_is_super_user AND (v_request_user_id IS NULL OR v_request_user_id <> v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'You do not have permission to perform this operation.');
        RETURN;
    END IF;

    PERFORM pg_advisory_xact_lock(hashtext('customer_chart_of_accounts_' || v_customer_id::TEXT));

    IF EXISTS (
        SELECT 1 FROM account_account
        WHERE LOWER(TRIM(code)) = LOWER(TRIM(v_code))
          AND customer_id = v_customer_id
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account with this code already exists.');
        RETURN;
    END IF;

    INSERT INTO account_account (code, name, account_type_id, industry_id, customer_id, is_template, is_non_trade, report_group)
    VALUES (
        v_code,
        v_name,
        v_account_type_id,
        NULL,
        v_customer_id,
        FALSE,
        v_is_non_trade,
        (SELECT src.report_group
                       FROM account_account src
                      WHERE src.code = v_code
                        AND src.account_type_id = v_account_type_id
                        AND src.report_group IS NOT NULL
                        AND NULLIF(TRIM(src.report_group), '') IS NOT NULL
                        AND src.industry_id IS NULL
                        AND src.customer_id IS NULL
                      ORDER BY src.is_template DESC, src.id
                      LIMIT 1)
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


DROP PROCEDURE IF EXISTS public.create_account_account_template;
CREATE OR REPLACE PROCEDURE public.create_account_account_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_code VARCHAR := NULLIF(TRIM(local_result ->> 'code'), '');
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_account_type_id INT := (local_result ->> 'account_type_id')::INT;
    new_id INT;
BEGIN
    IF v_code IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account code is required.');
        RETURN;
    END IF;

    IF v_name IS NULL THEN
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

    IF EXISTS (
        SELECT 1 FROM account_account
        WHERE LOWER(TRIM(code)) = LOWER(TRIM(v_code))
          AND is_template = TRUE
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account template with this code already exists.');
        RETURN;
    END IF;

    INSERT INTO account_account (code, name, account_type_id, industry_id, is_template, report_group)
    VALUES (v_code, v_name, v_account_type_id, NULL, TRUE,
        (SELECT src.report_group
                       FROM account_account src
                      WHERE src.code = v_code
                        AND src.account_type_id = v_account_type_id
                        AND src.report_group IS NOT NULL
                        AND NULLIF(TRIM(src.report_group), '') IS NOT NULL
                        AND src.industry_id IS NULL
                        AND src.customer_id IS NULL
                      ORDER BY src.is_template DESC, src.id
                      LIMIT 1))
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Account template created successfully.'
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 2. Update Account Procedure
-- Admin updates only Admin Master COA accounts.
DROP PROCEDURE IF EXISTS public.update_account_account;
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


-- Client updates only accounts owned by the active subscription customer.
DROP PROCEDURE IF EXISTS public.update_client_account_account;
CREATE OR REPLACE PROCEDURE public.update_client_account_account(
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
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_request_user_id INT := (local_result ->> 'request_user_id')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result ->> 'is_super_user')::BOOLEAN, FALSE);
    v_customer_id INT;
BEGIN
    IF v_is_super_user AND v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry is required for admin account access.');
        RETURN;
    END IF;

    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    SELECT sub.mobile_user_id
    INTO v_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) = 'active'
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
      AND sub.mobile_user_id IS NOT NULL
    ORDER BY sub.id DESC
    LIMIT 1;

    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No active subscription customer was found for this Industry.');
        RETURN;
    END IF;

    IF NOT v_is_super_user AND (v_request_user_id IS NULL OR v_request_user_id <> v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'You do not have permission to perform this operation.');
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM account_account
        WHERE id = v_id
          AND customer_id = v_customer_id
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account record not found.');
        RETURN;
    END IF;

    SELECT account_type_id, is_non_trade
    INTO v_existing_account_type_id, v_existing_is_non_trade
    FROM account_account
    WHERE id = v_id AND customer_id = v_customer_id;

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
          AND customer_id = v_customer_id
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
      AND customer_id = v_customer_id;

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


DROP PROCEDURE IF EXISTS public.update_account_account_template;
CREATE OR REPLACE PROCEDURE public.update_account_account_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT);
    v_code VARCHAR := NULLIF(TRIM(local_result ->> 'code'), '');
    v_name VARCHAR := NULLIF(TRIM(local_result ->> 'name'), '');
    v_account_type_id INT := (local_result ->> 'account_type_id')::INT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_id AND is_template = TRUE) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account template not found.');
        RETURN;
    END IF;

    IF v_account_type_id IS NOT NULL AND v_account_type_id > 0
       AND NOT EXISTS (SELECT 1 FROM account_type WHERE id = v_account_type_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected account type does not exist.');
        RETURN;
    END IF;

    IF v_code IS NOT NULL AND EXISTS (
        SELECT 1 FROM account_account
        WHERE LOWER(TRIM(code)) = LOWER(TRIM(v_code))
          AND id <> v_id
          AND is_template = TRUE
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account with this code already exists.');
        RETURN;
    END IF;

    UPDATE account_account
    SET code = COALESCE(v_code, code),
        name = COALESCE(v_name, name),
        account_type_id = COALESCE(v_account_type_id, account_type_id)
    WHERE id = v_id AND is_template = TRUE;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account template updated successfully.'
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 3. Get Admin Master Account List Procedure (Paginated & Filtered)
DROP PROCEDURE IF EXISTS public.get_account_account_list;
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


-- Client account list keeps the existing station-to-customer ownership mapping.
DROP PROCEDURE IF EXISTS public.get_client_account_account_list;
CREATE OR REPLACE PROCEDURE public.get_client_account_account_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    search_column TEXT := local_result ->> 'column';
    filter_type_id INT := (local_result ->> 'account_type_id')::INT;
    filter_fs_id INT := (local_result ->> 'industry_id')::INT;
    v_customer_id INT;
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    -- Strictly isolate client Chart of Accounts per industry (never leak Admin industry_id IS NULL rows)
    IF filter_fs_id IS NULL OR filter_fs_id <= 0 THEN
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'total_records', 0,
            'total_pages', 0,
            'page_size', limit_value,
            'data', '[]'::JSONB
        );
        RETURN;
    END IF;

    SELECT COUNT(a.id)
    INTO total_records
    FROM account_account a
    LEFT JOIN account_type at ON at.id = a.account_type_id
    WHERE COALESCE(a.is_template, FALSE) = FALSE
    AND a.industry_id = filter_fs_id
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
        AND a.industry_id = filter_fs_id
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


-- Account templates are shared across fuel stations and are not scoped by industry_id.
DROP PROCEDURE IF EXISTS public.get_account_account_template_list;
CREATE OR REPLACE PROCEDURE public.get_account_account_template_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    search_column TEXT := local_result ->> 'column';
    filter_type_id INT := (local_result ->> 'account_type_id')::INT;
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
    WHERE a.is_template = TRUE
      AND (filter_type_id IS NULL OR a.account_type_id = filter_type_id)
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
            'industry_id', t.industry_id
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
            a.industry_id
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE a.is_template = TRUE
          AND (filter_type_id IS NULL OR a.account_type_id = filter_type_id)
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


-- Dropdown query for shared Chart of Accounts templates; intentionally separate
-- from the paginated template list procedure.
DROP PROCEDURE IF EXISTS public.get_account_account_template_dropdown;
CREATE OR REPLACE PROCEDURE public.get_account_account_template_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_customer_id INT := (local_result->>'customer_id')::INT;
    records JSONB := '[]'::JSONB;
BEGIN
    IF v_customer_id IS NOT NULL AND EXISTS (
        SELECT 1 FROM account_account WHERE customer_id = v_customer_id
    ) THEN
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', a.id,
                'code', a.code,
                'name', a.name,
                'account_type_id', a.account_type_id,
                'account_type_name', at.name,
                'industry_id', a.industry_id
            ) ORDER BY a.code ASC, a.name ASC
        ), '[]'::JSONB)
        INTO records
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE a.customer_id = v_customer_id;
    ELSE
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', a.id,
                'code', a.code,
                'name', a.name,
                'account_type_id', a.account_type_id,
                'account_type_name', at.name,
                'industry_id', a.industry_id
            ) ORDER BY a.code ASC, a.name ASC
        ), '[]'::JSONB)
        INTO records
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE a.is_template = TRUE;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'data', records);
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 4. Get Account Form Procedure (By ID)
DROP PROCEDURE IF EXISTS public.get_account_account_form;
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


DROP PROCEDURE IF EXISTS public.get_account_account_form_template;
CREATE OR REPLACE PROCEDURE public.get_account_account_form_template(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_record JSONB;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT a.id, a.code, a.name, a.account_type_id,
               at.name AS account_type_name, a.industry_id
        FROM account_account a
        LEFT JOIN account_type at ON at.id = a.account_type_id
        WHERE a.id = v_id
          AND a.is_template = TRUE
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account template not found.');
    END IF;
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 5. Delete Account Procedure
-- Admin deletes only Admin Master COA accounts.
DROP PROCEDURE IF EXISTS public.delete_account_account;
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


-- Client deletes only accounts owned by the active subscription customer.
DROP PROCEDURE IF EXISTS public.delete_client_account_account;
CREATE OR REPLACE PROCEDURE public.delete_client_account_account(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_request_user_id INT := (local_result ->> 'request_user_id')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result ->> 'is_super_user')::BOOLEAN, FALSE);
    v_customer_id INT;
BEGIN
    IF v_is_super_user AND v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry is required for admin account access.');
        RETURN;
    END IF;

    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account ID is required.');
        RETURN;
    END IF;

    IF v_industry_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
            RETURN;
        END IF;

        SELECT sub.mobile_user_id
        INTO v_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_industry_id
          AND LOWER(TRIM(status.name)) = 'active'
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
          AND sub.mobile_user_id IS NOT NULL
        ORDER BY sub.id DESC
        LIMIT 1;

        IF v_customer_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'No active subscription customer was found for this Industry.');
            RETURN;
        END IF;

        IF NOT v_is_super_user AND (v_request_user_id IS NULL OR v_request_user_id <> v_customer_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'You do not have permission to perform this operation.');
            RETURN;
        END IF;

    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM account_account
        WHERE id = v_id
          AND customer_id = v_customer_id
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account record not found.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM account_account
        WHERE id = v_id
          AND customer_id = v_customer_id;
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Account deleted successfully.');
    EXCEPTION
        WHEN foreign_key_violation THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete account because it is referenced by other records.');
        WHEN OTHERS THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
    END;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.delete_account_account_template;
CREATE OR REPLACE PROCEDURE public.delete_account_account_template(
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
        WHERE id = v_id AND is_template = TRUE
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account template record not found.');
        RETURN;
    END IF;

    DELETE FROM account_account
    WHERE id = v_id AND is_template = TRUE;

    IF FOUND THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Account template deleted successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Account template record not found.');
    END IF;
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete account template because it is referenced by other records.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 6. Get Account Dropdown Procedure
-- Admin dropdown returns only non-template Admin Master COA accounts.
DROP PROCEDURE IF EXISTS public.get_account_account_dropdown;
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


-- Client dropdown retains station-to-customer subscription ownership filtering.
DROP PROCEDURE IF EXISTS public.get_client_account_account_dropdown;
CREATE OR REPLACE PROCEDURE public.get_client_account_account_dropdown(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    filter_type_id INT := (local_result ->> 'account_type_id')::INT;
    filter_fs_id INT := (local_result ->> 'industry_id')::INT;
    v_customer_id INT;
    v_data JSON;
BEGIN
    IF filter_fs_id IS NULL OR filter_fs_id <= 0 THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', '[]'::json);
        RETURN;
    END IF;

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
          AND a.industry_id = filter_fs_id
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


-- 7. Get Client Default Accounts Procedure
DROP PROCEDURE IF EXISTS public.get_client_default_accounts;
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

-- Alias for backwards compatibility
DROP PROCEDURE IF EXISTS public.get_client_account_settings;
CREATE OR REPLACE PROCEDURE public.get_client_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    CALL public.get_client_default_accounts(result);
END;
$BODY$;


-- 8. Edit Client Account Settings Procedure
DROP PROCEDURE IF EXISTS public.edit_client_account_settings;
CREATE OR REPLACE PROCEDURE public.edit_client_account_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_default_sales_account_id INT := (local_result->>'default_sales_account_id')::INT;
    v_default_purchase_account_id INT := (local_result->>'default_purchase_account_id')::INT;
    v_default_account_receivable_id INT := (local_result->>'default_account_receivable_id')::INT;
    v_default_account_payable_id INT := (local_result->>'default_account_payable_id')::INT;
    v_default_account_tax_received_id INT := (local_result->>'default_account_tax_received_id')::INT;
    v_default_account_tax_paid_id INT := (local_result->>'default_account_tax_paid_id')::INT;
    v_default_payment_account_id INT := (local_result->>'default_payment_account_id')::INT;
    v_default_inventory_account_id INT := (local_result->>'default_inventory_account_id')::INT;
    v_default_cogs_account_id INT := (local_result->>'default_cogs_account_id')::INT;
    v_request_user_id INT := (local_result ->> 'request_user_id')::INT;
    v_is_super_user BOOLEAN := COALESCE((local_result ->> 'is_super_user')::BOOLEAN, FALSE);
    v_customer_id INT;
    v_default_key TEXT;
    v_default_account_id INT;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    SELECT sub.mobile_user_id
    INTO v_customer_id
    FROM subscriptions sub
    JOIN subscriptions_status_master status ON status.id = sub.status_id
    WHERE sub.industry_id = v_industry_id
      AND LOWER(TRIM(status.name)) = 'active'
      AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
      AND sub.mobile_user_id IS NOT NULL
    ORDER BY sub.id DESC
    LIMIT 1;

    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'No active subscription customer was found for this Industry.');
        RETURN;
    END IF;

    IF NOT v_is_super_user AND (v_request_user_id IS NULL OR v_request_user_id <> v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'You do not have permission to perform this operation.');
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
            v_default_account_id := NULLIF(local_result->>v_default_key, '')::INT;
            IF v_default_account_id > 0 AND NOT EXISTS (
                SELECT 1 FROM account_account
                WHERE id = v_default_account_id
                  AND customer_id = v_customer_id
                  AND COALESCE(is_template, FALSE) = FALSE
            ) THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid ' || v_default_key || '.');
                RETURN;
            END IF;
        END IF;
    END LOOP;

    UPDATE mobile_users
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
    WHERE id = v_customer_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Account settings updated successfully.',
        'data', jsonb_build_object(
            'industry_id', v_industry_id
        )
    );
EXCEPTION
    WHEN foreign_key_violation THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account ID reference.');
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;
