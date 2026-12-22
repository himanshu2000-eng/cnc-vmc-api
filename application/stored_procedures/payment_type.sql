-- ==========================================================
-- Schema Preparation for payment_type_master
-- ==========================================================
CREATE TABLE IF NOT EXISTS public.payment_type_master (
    id SERIAL PRIMARY KEY,
    name VARCHAR(100) NOT NULL,
    code VARCHAR(50)
);

INSERT INTO public.payment_type_master (name, code)
SELECT val.name, val.code
FROM (VALUES ('Cash', 'cash'), ('Bank', 'bank'), ('Wallet', 'wallet')) AS val(name, code)
WHERE NOT EXISTS (
    SELECT 1 FROM public.payment_type_master ptm
    WHERE LOWER(TRIM(ptm.code)) = LOWER(TRIM(val.code))
);

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type_master' AND column_name = 'code'
    ) THEN
        ALTER TABLE public.payment_type_master ADD COLUMN code VARCHAR(50);
        UPDATE public.payment_type_master SET code = LOWER(TRIM(name));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'type_id'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN type_id INT REFERENCES public.payment_type_master(id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'use_for_daily_transaction_and_product_sale'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN use_for_daily_transaction_and_product_sale BOOLEAN DEFAULT TRUE;
        UPDATE public.payment_type SET use_for_daily_transaction_and_product_sale = TRUE WHERE use_for_daily_transaction_and_product_sale IS NULL;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'is_auto_transfer'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN is_auto_transfer BOOLEAN DEFAULT FALSE;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'auto_transfer_to_payment_type_id'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN auto_transfer_to_payment_type_id INT REFERENCES public.payment_type(id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'auto_transfer_start_datetime'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN auto_transfer_start_datetime TIMESTAMP WITHOUT TIME ZONE;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'auto_transfer_interval_hours'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN auto_transfer_interval_hours INT;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payment_type' AND column_name = 'auto_transfer_next_run_at'
    ) THEN
        ALTER TABLE public.payment_type ADD COLUMN auto_transfer_next_run_at TIMESTAMP WITHOUT TIME ZONE;
    END IF;
END $$;

-- 0. Get Payment Type Master Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_payment_type_master_dropdown;
CREATE OR REPLACE PROCEDURE public.get_payment_type_master_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'code', t.code
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name, code
        FROM payment_type_master
        ORDER BY id ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Payment type master dropdown retrieved successfully.',
        'data', records
    );
END;
$BODY$;


-- ==========================================================
-- Stored Procedures for industry payment_type Management
-- ==========================================================

-- 1. Create Payment Type Procedure
DROP PROCEDURE IF EXISTS public.create_industry_payment_type;
CREATE OR REPLACE PROCEDURE public.create_industry_payment_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_type_id INT := (local_result ->> 'type_id')::INT;
    v_use_daily_product_sale BOOLEAN := COALESCE((local_result ->> 'use_for_daily_transaction_and_product_sale')::BOOLEAN, true);
    v_account_id INT := (local_result ->> 'account_id')::INT;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_is_auto_transfer BOOLEAN := COALESCE((local_result ->> 'is_auto_transfer')::BOOLEAN, false);
    v_auto_to_pt_id INT := (local_result ->> 'auto_transfer_to_payment_type_id')::INT;
    v_auto_start_dt TIMESTAMP := NULLIF(TRIM(local_result ->> 'auto_transfer_start_datetime'), '')::TIMESTAMP;
    v_auto_interval INT := (local_result ->> 'auto_transfer_interval_hours')::INT;
    v_auto_next_run TIMESTAMP := NULL;
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' OR v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payload parameters.');
        RETURN;
    END IF;

    -- Validate type_id from payment_type_master
    IF v_type_id IS NOT NULL AND v_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM payment_type_master WHERE id = v_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid type_id.');
            RETURN;
        END IF;
    END IF;

    -- Fallback default_payment_account_id if account_id not provided
    IF v_account_id IS NULL OR v_account_id <= 0 THEN
        SELECT default_payment_account_id INTO v_account_id FROM industry WHERE id = v_industry_id;
        IF v_account_id IS NULL OR v_account_id <= 0 THEN
            SELECT default_payment_account_id INTO v_account_id FROM settings ORDER BY id ASC LIMIT 1;
        END IF;
    END IF;

    IF v_account_id IS NOT NULL AND v_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id.');
            RETURN;
        END IF;
    END IF;

    -- Validate and calculate auto transfer schedule
    IF v_is_auto_transfer IS TRUE THEN
        IF v_auto_to_pt_id IS NULL OR v_auto_to_pt_id <= 0 THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Target payment method is required for auto transfer.');
            RETURN;
        END IF;

        IF NOT EXISTS (SELECT 1 FROM payment_type WHERE id = v_auto_to_pt_id AND (industry_id = v_industry_id OR industry_id IS NULL)) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Target payment method not found for this station.');
            RETURN;
        END IF;

        IF v_auto_interval IS NULL OR v_auto_interval <= 0 THEN
            v_auto_interval := 1;
        END IF;

        IF v_auto_start_dt IS NOT NULL THEN
            v_auto_next_run := v_auto_start_dt;
        ELSE
            v_auto_next_run := (CURRENT_TIMESTAMP AT TIME ZONE 'UTC');
        END IF;
    ELSE
        v_auto_to_pt_id := NULL;
        v_auto_start_dt := NULL;
        v_auto_interval := NULL;
        v_auto_next_run := NULL;
    END IF;

    INSERT INTO payment_type(
        name, type_id, use_for_daily_transaction_and_product_sale, industry_id, account_id,
        is_auto_transfer, auto_transfer_to_payment_type_id, auto_transfer_start_datetime,
        auto_transfer_interval_hours, auto_transfer_next_run_at
    )
    VALUES (
        TRIM(v_name), v_type_id, v_use_daily_product_sale, v_industry_id, v_account_id,
        v_is_auto_transfer, v_auto_to_pt_id, v_auto_start_dt,
        v_auto_interval, v_auto_next_run
    )
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Payment type created successfully.'
    );
END;
$BODY$;


-- 2. Update Payment Type Procedure
DROP PROCEDURE IF EXISTS public.update_industry_payment_type;
CREATE OR REPLACE PROCEDURE public.update_industry_payment_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_type_id INT := (local_result ->> 'type_id')::INT;
    v_use_daily_product_sale BOOLEAN := (local_result ->> 'use_for_daily_transaction_and_product_sale')::BOOLEAN;
    v_account_id INT := (local_result ->> 'account_id')::INT;
    v_is_auto_transfer BOOLEAN := (local_result ->> 'is_auto_transfer')::BOOLEAN;
    v_auto_to_pt_id INT := (local_result ->> 'auto_transfer_to_payment_type_id')::INT;
    v_auto_start_dt TIMESTAMP := NULLIF(TRIM(local_result ->> 'auto_transfer_start_datetime'), '')::TIMESTAMP;
    v_auto_interval INT := (local_result ->> 'auto_transfer_interval_hours')::INT;
    v_curr_is_auto BOOLEAN;
    v_curr_interval INT;
    v_curr_start_dt TIMESTAMP;
    v_curr_next_run TIMESTAMP;
    v_final_is_auto BOOLEAN;
    v_final_interval INT;
    v_final_start_dt TIMESTAMP;
    v_final_next_run TIMESTAMP;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    -- Fetch current auto transfer values
    SELECT is_auto_transfer, auto_transfer_interval_hours, auto_transfer_start_datetime, auto_transfer_next_run_at
    INTO v_curr_is_auto, v_curr_interval, v_curr_start_dt, v_curr_next_run
    FROM payment_type WHERE id = v_id;

    -- Validate type_id from payment_type_master if provided
    IF (local_result::jsonb ? 'type_id') AND v_type_id IS NOT NULL AND v_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM payment_type_master WHERE id = v_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid type_id.');
            RETURN;
        END IF;
    END IF;

    IF (local_result::jsonb ? 'account_id') AND v_account_id IS NOT NULL AND v_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id.');
            RETURN;
        END IF;
    END IF;

    -- Compute auto-transfer state
    v_final_is_auto := CASE WHEN (local_result::jsonb ? 'is_auto_transfer') THEN COALESCE(v_is_auto_transfer, false) ELSE COALESCE(v_curr_is_auto, false) END;
    v_final_interval := CASE WHEN (local_result::jsonb ? 'auto_transfer_interval_hours') THEN v_auto_interval ELSE v_curr_interval END;
    v_final_start_dt := CASE WHEN (local_result::jsonb ? 'auto_transfer_start_datetime') THEN v_auto_start_dt ELSE v_curr_start_dt END;
    v_final_next_run := v_curr_next_run;

    IF v_final_is_auto IS TRUE THEN
        IF (local_result::jsonb ? 'auto_transfer_to_payment_type_id') AND v_auto_to_pt_id = v_id THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Source and target payment types cannot be the same.');
            RETURN;
        END IF;

        IF COALESCE(v_final_interval, 0) <= 0 THEN
            v_final_interval := 1;
        END IF;

        -- Recalculate next run if toggled on, or if interval/start_dt changed, or if next_run was null
        IF (COALESCE(v_curr_is_auto, false) IS FALSE)
           OR (local_result::jsonb ? 'auto_transfer_start_datetime')
           OR (local_result::jsonb ? 'auto_transfer_interval_hours')
           OR v_final_next_run IS NULL THEN
            IF v_final_start_dt IS NOT NULL THEN
                v_final_next_run := v_final_start_dt;
            ELSE
                v_final_next_run := (CURRENT_TIMESTAMP AT TIME ZONE 'UTC');
            END IF;
        END IF;
    ELSE
        v_final_next_run := NULL;
    END IF;

    UPDATE payment_type
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        type_id = CASE WHEN (local_result::jsonb ? 'type_id') THEN v_type_id ELSE type_id END,
        use_for_daily_transaction_and_product_sale = CASE
            WHEN (local_result::jsonb ? 'use_for_daily_transaction_and_product_sale') THEN v_use_daily_product_sale
            ELSE use_for_daily_transaction_and_product_sale
        END,
        account_id = CASE WHEN (local_result::jsonb ? 'account_id') THEN v_account_id ELSE account_id END,
        is_auto_transfer = v_final_is_auto,
        auto_transfer_to_payment_type_id = CASE
            WHEN (local_result::jsonb ? 'auto_transfer_to_payment_type_id') THEN v_auto_to_pt_id
            WHEN v_final_is_auto IS FALSE THEN NULL
            ELSE auto_transfer_to_payment_type_id
        END,
        auto_transfer_start_datetime = CASE
            WHEN (local_result::jsonb ? 'auto_transfer_start_datetime') THEN v_auto_start_dt
            WHEN v_final_is_auto IS FALSE THEN NULL
            ELSE auto_transfer_start_datetime
        END,
        auto_transfer_interval_hours = CASE
            WHEN (local_result::jsonb ? 'auto_transfer_interval_hours') THEN v_final_interval
            WHEN v_final_is_auto IS FALSE THEN NULL
            ELSE auto_transfer_interval_hours
        END,
        auto_transfer_next_run_at = v_final_next_run
    WHERE id = v_id;

    IF FOUND THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment type updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type not found.');
    END IF;
END;
$BODY$;


-- 3. Delete Payment Type Procedure
DROP PROCEDURE IF EXISTS public.delete_industry_payment_type;
CREATE OR REPLACE PROCEDURE public.delete_industry_payment_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM payment_type WHERE id = v_id;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment type deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type not found.');
        END IF;
    EXCEPTION WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete payment type as it is referenced in transactions.');
    END;
END;
$BODY$;



-- 5. Get Payment Type List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_industry_payment_type_list;
CREATE OR REPLACE PROCEDURE public.get_industry_payment_type_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'total_records', 0,
            'total_pages', 0,
            'page_size', limit_value,
            'data', '[]'::jsonb
        );
        RETURN;
    END IF;

    SELECT COUNT(id)
    INTO total_records
    FROM payment_type
    WHERE industry_id = v_industry_id
      AND COALESCE(is_template, FALSE) = FALSE
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'type_code', t.type_code,
            'use_for_daily_transaction_and_product_sale', t.use_for_daily_transaction_and_product_sale,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code,
            'is_auto_transfer', t.is_auto_transfer,
            'auto_transfer_to_payment_type_id', t.auto_transfer_to_payment_type_id,
            'auto_transfer_to_payment_type_name', t.auto_transfer_to_payment_type_name,
            'auto_transfer_start_datetime', t.auto_transfer_start_datetime,
            'auto_transfer_interval_hours', t.auto_transfer_interval_hours
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            pt.id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code,
            COALESCE(pt.use_for_daily_transaction_and_product_sale, true) AS use_for_daily_transaction_and_product_sale,
            pt.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            COALESCE(pt.is_auto_transfer, false) AS is_auto_transfer,
            pt.auto_transfer_to_payment_type_id,
            target_pt.name AS auto_transfer_to_payment_type_name,
            pt.auto_transfer_start_datetime,
            pt.auto_transfer_interval_hours
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        LEFT JOIN account_account aa ON aa.id = pt.account_id
        LEFT JOIN payment_type target_pt ON target_pt.id = pt.auto_transfer_to_payment_type_id
        WHERE pt.industry_id = v_industry_id
          AND COALESCE(pt.is_template, FALSE) = FALSE
          AND (search_word IS NULL OR pt.name ILIKE '%' || search_word || '%' OR ptm.name ILIKE '%' || search_word || '%')
        ORDER BY pt.id ASC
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
END;
$BODY$;


-- 5.1 Get Industry Payment Type Form Procedure
DROP PROCEDURE IF EXISTS public.get_industry_payment_type_form;
CREATE OR REPLACE PROCEDURE public.get_industry_payment_type_form(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT, (local_result ->> 'res_id')::INT);
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_record JSONB;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            pt.id,
            pt.id AS res_id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code,
            COALESCE(pt.use_for_daily_transaction_and_product_sale, true) AS use_for_daily_transaction_and_product_sale,
            pt.account_id,
            aa.name AS account_name,
            aa.code AS account_code,
            COALESCE(pt.is_auto_transfer, false) AS is_auto_transfer,
            pt.auto_transfer_to_payment_type_id,
            target_pt.name AS auto_transfer_to_payment_type_name,
            pt.auto_transfer_start_datetime,
            pt.auto_transfer_interval_hours,
            pt.auto_transfer_next_run_at
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        LEFT JOIN account_account aa ON aa.id = pt.account_id
        LEFT JOIN payment_type target_pt ON target_pt.id = pt.auto_transfer_to_payment_type_id
        WHERE pt.id = v_id
          AND pt.industry_id = v_industry_id
          AND COALESCE(pt.is_template, FALSE) = FALSE
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type not found.');
    END IF;
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- ==========================================================
-- Admin Stored Procedures for payment_type
-- ==========================================================


-- 6. Create Payment Type Template
DROP PROCEDURE IF EXISTS public.create_payment_type_template;
CREATE OR REPLACE PROCEDURE public.create_payment_type_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_type_id INT := (local_result ->> 'type_id')::INT;
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payload parameters.');
        RETURN;
    END IF;

    -- Validate type_id with payment_type_master
    IF v_type_id IS NOT NULL AND v_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM payment_type_master WHERE id = v_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid type_id.');
            RETURN;
        END IF;
    ELSE
        SELECT id INTO v_type_id FROM payment_type_master WHERE LOWER(TRIM(code)) = 'bank' LIMIT 1;
    END IF;

    INSERT INTO payment_type(name, type_id, industry_id, is_template)
    VALUES (TRIM(v_name), v_type_id, NULL, TRUE)
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Payment type template created successfully.'
    );
END;
$BODY$;


-- 7. Update Payment Type Template
DROP PROCEDURE IF EXISTS public.update_payment_type_template;
CREATE OR REPLACE PROCEDURE public.update_payment_type_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_type_id INT := (local_result ->> 'type_id')::INT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    -- Validate type_id if passed
    IF (local_result::jsonb ? 'type_id') AND v_type_id IS NOT NULL AND v_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM payment_type_master WHERE id = v_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid type_id.');
            RETURN;
        END IF;
    END IF;

    UPDATE payment_type
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        type_id = CASE WHEN (local_result::jsonb ? 'type_id') OR v_type_id IS NOT NULL THEN v_type_id ELSE type_id END
    WHERE id = v_id AND is_template = TRUE;

    IF FOUND THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment type template updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type template not found.');
    END IF;
END;
$BODY$;


-- 8. Delete Payment Type Template
DROP PROCEDURE IF EXISTS public.delete_payment_type_template;
CREATE OR REPLACE PROCEDURE public.delete_payment_type_template(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM payment_type WHERE id = v_id AND is_template = TRUE;
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment type template deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type template not found.');
        END IF;
    EXCEPTION WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete payment type as it is referenced in transactions.');
    END;
END;
$BODY$;


-- 9. Get Payment Type Template List
DROP PROCEDURE IF EXISTS public.get_payment_type_template_list;
CREATE OR REPLACE PROCEDURE public.get_payment_type_template_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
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
    FROM payment_type
    WHERE is_template = TRUE
      AND (v_id IS NULL OR id = v_id)
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'type_code', t.type_code
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            pt.id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        WHERE pt.is_template = TRUE
          AND (v_id IS NULL OR pt.id = v_id)
          AND (search_word IS NULL OR pt.name ILIKE '%' || search_word || '%' OR ptm.name ILIKE '%' || search_word || '%')
        ORDER BY pt.id ASC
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
END;
$BODY$;


-- Payment Type Template Form
DROP PROCEDURE IF EXISTS public.get_payment_type_template_form;
CREATE OR REPLACE PROCEDURE public.get_payment_type_template_form(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'rec_id')::INT);
    v_record JSONB;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type template ID is required.');
        RETURN;
    END IF;

    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            pt.id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code,
            COALESCE(pt.is_auto_transfer, false) AS is_auto_transfer,
            pt.auto_transfer_to_payment_type_id,
            target_pt.name AS auto_transfer_to_payment_type_name,
            pt.auto_transfer_start_datetime,
            pt.auto_transfer_interval_hours
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        LEFT JOIN payment_type target_pt ON target_pt.id = pt.auto_transfer_to_payment_type_id
        WHERE pt.id = v_id AND pt.is_template = TRUE
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type template not found.');
    END IF;
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- 10. Get Payment Type Template Dropdown
DROP PROCEDURE IF EXISTS public.get_payment_type_template_dropdown_list;
CREATE OR REPLACE PROCEDURE public.get_payment_type_template_dropdown_list(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'type_code', t.type_code,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            pt.id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code,
            pt.account_id,
            aa.name AS account_name,
            aa.code AS account_code
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        LEFT JOIN account_account aa ON aa.id = pt.account_id
        WHERE pt.is_template = TRUE
        ORDER BY pt.id ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;


-- ==========================================================
-- Admin Stored Procedures for payment_type
-- ==========================================================


-- 6. Create Admin Payment Type Procedure
DROP PROCEDURE IF EXISTS public.create_admin_payment_type;
CREATE OR REPLACE PROCEDURE public.create_admin_payment_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_type_id INT := (local_result ->> 'type_id')::INT;
    v_account_id INT := (local_result ->> 'account_id')::INT;
    new_id INT;
BEGIN
    IF v_name IS NULL OR TRIM(v_name) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid payload parameters.');
        RETURN;
    END IF;

    -- Validate type_id with payment_type_master
    IF v_type_id IS NOT NULL AND v_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM payment_type_master WHERE id = v_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid type_id.');
            RETURN;
        END IF;
    ELSE
        SELECT id INTO v_type_id FROM payment_type_master WHERE LOWER(TRIM(code)) = 'bank' LIMIT 1;
    END IF;

    -- Fallback default_payment_account_id from settings if not provided
    IF v_account_id IS NULL OR v_account_id <= 0 THEN
        SELECT default_payment_account_id INTO v_account_id FROM settings ORDER BY id ASC LIMIT 1;
    END IF;

    IF v_account_id IS NOT NULL AND v_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id.');
            RETURN;
        END IF;
    END IF;

    -- Force industry_id to NULL to make it a global payment type
    INSERT INTO payment_type(name, type_id, industry_id, account_id)
    VALUES (TRIM(v_name), v_type_id, NULL, v_account_id)
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Admin payment type created successfully.'
    );
END;
$BODY$;


-- 7. Update Admin Payment Type Procedure
DROP PROCEDURE IF EXISTS public.update_admin_payment_type;
CREATE OR REPLACE PROCEDURE public.update_admin_payment_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
    v_name VARCHAR := (local_result ->> 'name')::VARCHAR;
    v_type_id INT := (local_result ->> 'type_id')::INT;
    v_account_id INT := (local_result ->> 'account_id')::INT;
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    -- Validate type_id if passed
    IF (local_result::jsonb ? 'type_id') AND v_type_id IS NOT NULL AND v_type_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM payment_type_master WHERE id = v_type_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid type_id.');
            RETURN;
        END IF;
    END IF;

    IF (local_result::jsonb ? 'account_id') AND v_account_id IS NOT NULL AND v_account_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_id.');
            RETURN;
        END IF;
    END IF;

    UPDATE payment_type
    SET
        name = CASE WHEN v_name IS NOT NULL AND TRIM(v_name) <> '' THEN TRIM(v_name) ELSE name END,
        type_id = CASE WHEN (local_result::jsonb ? 'type_id') OR v_type_id IS NOT NULL THEN v_type_id ELSE type_id END,
        account_id = CASE WHEN (local_result::jsonb ? 'account_id') THEN v_account_id ELSE account_id END
    WHERE id = v_id AND industry_id IS NULL AND COALESCE(is_template, false) = false; -- Secure update strictly enforcing it's a global record and not a template

    IF FOUND THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'Admin payment type updated successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Admin payment type not found.');
    END IF;
END;
$BODY$;


-- 8. Delete Admin Payment Type Procedure
DROP PROCEDURE IF EXISTS public.delete_admin_payment_type;
CREATE OR REPLACE PROCEDURE public.delete_admin_payment_type(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result ->> 'id')::INT, (local_result ->> 'res_id')::INT, (local_result ->> 'rec_id')::INT);
BEGIN
    IF v_id IS NULL OR v_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type ID is required.');
        RETURN;
    END IF;

    BEGIN
        DELETE FROM payment_type WHERE id = v_id AND industry_id IS NULL AND COALESCE(is_template, false) = false; -- Secure delete strictly enforcing it's a global record and not a template
        IF FOUND THEN
            result := jsonb_build_object('code', 0, 'status', true, 'message', 'Admin payment type deleted successfully.');
        ELSE
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Admin payment type not found.');
        END IF;
    EXCEPTION WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Cannot delete payment type as it is referenced in transactions.');
    END;
END;
$BODY$;


-- 9. Get Admin Payment Type List Procedure (Paginated)
DROP PROCEDURE IF EXISTS public.get_admin_payment_type_list;
CREATE OR REPLACE PROCEDURE public.get_admin_payment_type_list(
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
    FROM payment_type
    WHERE industry_id IS NULL
      AND COALESCE(is_template, false) = false
      AND (search_word IS NULL OR name ILIKE '%' || search_word || '%');

    IF total_records > 0 THEN
        total_pages := CEIL(total_records::DECIMAL / limit_value::DECIMAL);
    ELSE
        total_pages := 0;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'type_code', t.type_code,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            pt.id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code,
            pt.account_id,
            aa.name AS account_name,
            aa.code AS account_code
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        LEFT JOIN account_account aa ON aa.id = pt.account_id
        WHERE pt.industry_id IS NULL
          AND COALESCE(pt.is_template, false) = false
          AND (search_word IS NULL OR pt.name ILIKE '%' || search_word || '%' OR ptm.name ILIKE '%' || search_word || '%')
        ORDER BY pt.id ASC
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
END;
$BODY$;


-- 10. Get Admin Payment Type Dropdown Procedure
DROP PROCEDURE IF EXISTS public.get_admin_payment_type_dropdown;
CREATE OR REPLACE PROCEDURE public.get_admin_payment_type_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    records JSONB := '[]'::jsonb;
BEGIN
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', t.id,
            'name', t.name,
            'type_id', t.type_id,
            'type_name', t.type_name,
            'type_code', t.type_code,
            'account_id', t.account_id,
            'account_name', t.account_name,
            'account_code', t.account_code
        )
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT
            pt.id,
            pt.name,
            pt.type_id,
            COALESCE(ptm.name, 'Bank') AS type_name,
            COALESCE(ptm.code, 'bank') AS type_code,
            pt.account_id,
            aa.name AS account_name,
            aa.code AS account_code
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        LEFT JOIN account_account aa ON aa.id = pt.account_id
        WHERE pt.industry_id IS NULL
          AND COALESCE(pt.is_template, false) = false
        ORDER BY pt.id ASC
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', records
    );
END;
$BODY$;



-- ==========================================================
-- Get Payment Entries List (Ledger with Running Balance)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_payment_entries;
CREATE OR REPLACE PROCEDURE public.get_payment_entries(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_payment_type_id INT := (local_result ->> 'payment_type_id')::INT;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    v_from_date DATE := (local_result ->> 'from_date')::DATE;
    v_to_date DATE := (local_result ->> 'to_date')::DATE;
    v_search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    v_limit INT := COALESCE((local_result ->> 'limit')::INT, 80);
    v_page INT := COALESCE((local_result ->> 'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    v_pt_record RECORD;
    v_total_records INT := 0;
    v_total_pages INT := 0;
    v_total_in NUMERIC(14, 2) := 0.00;
    v_total_out NUMERIC(14, 2) := 0.00;
    v_current_balance NUMERIC(14, 2) := 0.00;
    records JSONB := '[]'::jsonb;
BEGIN
    IF v_payment_type_id IS NULL OR v_payment_type_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'payment_type_id is required.');
        RETURN;
    END IF;

    -- Fetch Payment Type Info
    SELECT pt.id, pt.name, pt.account_id, aa.name AS account_name, aa.code AS account_code
    INTO v_pt_record
    FROM payment_type pt
    LEFT JOIN account_account aa ON aa.id = pt.account_id
    WHERE pt.id = v_payment_type_id;

    IF v_pt_record.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment type not found.');
        RETURN;
    END IF;

    -- Overall Totals for this payment type across the fuel station (posted payments + internal transfers + direct liquidity entries)
    SELECT
        COALESCE(SUM(ROUND(aml.debit::numeric, 2)), 0.00),
        COALESCE(SUM(ROUND(aml.credit::numeric, 2)), 0.00),
        COALESCE(SUM(ROUND((aml.debit - aml.credit)::numeric, 2)), 0.00)
    INTO v_total_in, v_total_out, v_current_balance
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_payment p ON p.move_id = m.id
    WHERE (
        (p.payment_type_id = v_payment_type_id AND aml.line_type = 'liquidity')
        OR (p.id IS NULL AND m.from_payment_type_id = v_payment_type_id AND aml.credit > 0 AND aml.line_type = 'liquidity')
        OR (p.id IS NULL AND m.to_payment_type_id = v_payment_type_id AND aml.debit > 0 AND aml.line_type = 'liquidity')
        OR (
            p.id IS NULL
            AND m.from_payment_type_id IS NULL
            AND m.to_payment_type_id IS NULL
            AND v_pt_record.account_id IS NOT NULL
            AND aml.account_id = v_pt_record.account_id
            AND COALESCE(aml.line_type, 'liquidity') IN ('liquidity', '')
        )
    )
      AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
      AND LOWER(TRIM(COALESCE(ams.name, ''))) IN ('posted', 'confirmed');

    -- Count matching filtered records
    SELECT COUNT(aml.id)
    INTO v_total_records
    FROM account_move_line aml
    JOIN account_move m ON m.id = aml.move_id
    LEFT JOIN account_move_state ams ON ams.id = m.state_id
    LEFT JOIN account_payment p ON p.move_id = m.id
    LEFT JOIN mobile_users mu ON mu.id = COALESCE(aml.mobile_user_id, p.mobile_user_id)
    WHERE (
        (p.payment_type_id = v_payment_type_id AND aml.line_type = 'liquidity')
        OR (p.id IS NULL AND m.from_payment_type_id = v_payment_type_id AND aml.credit > 0 AND aml.line_type = 'liquidity')
        OR (p.id IS NULL AND m.to_payment_type_id = v_payment_type_id AND aml.debit > 0 AND aml.line_type = 'liquidity')
        OR (
            p.id IS NULL
            AND m.from_payment_type_id IS NULL
            AND m.to_payment_type_id IS NULL
            AND v_pt_record.account_id IS NOT NULL
            AND aml.account_id = v_pt_record.account_id
            AND COALESCE(aml.line_type, 'liquidity') IN ('liquidity', '')
        )
    )
      AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
      AND LOWER(TRIM(COALESCE(ams.name, ''))) IN ('posted', 'confirmed')
      AND (v_from_date IS NULL OR COALESCE(p.payment_date, m.move_date) >= v_from_date)
      AND (v_to_date IS NULL OR COALESCE(p.payment_date, m.move_date) <= v_to_date)
      AND (
          v_search_word IS NULL
          OR m.name ILIKE '%' || v_search_word || '%'
          OR aml.name ILIKE '%' || v_search_word || '%'
          OR mu.name ILIKE '%' || v_search_word || '%'
      );

    IF v_total_records > 0 AND v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSIF v_total_records > 0 AND v_limit <= 0 THEN
        v_total_pages := 1;
    ELSE
        v_total_pages := 0;
    END IF;

    -- Compute running balance and return paginated data
    WITH ordered_entries AS (
        SELECT
            aml.id,
            aml.name AS name,
            m.name AS reference,
            COALESCE(p.payment_date, m.move_date) AS date,
            mu.id AS partner_id,
            mu.name AS partner_name,
            ROUND(aml.debit::numeric, 2) AS debit,
            ROUND(aml.credit::numeric, 2) AS credit,
            ROUND(SUM(aml.debit - aml.credit) OVER (
                ORDER BY COALESCE(p.payment_date, m.move_date) ASC, m.id ASC, aml.id ASC
            )::numeric, 2) AS running_balance
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_payment p ON p.move_id = m.id
        LEFT JOIN mobile_users mu ON mu.id = COALESCE(aml.mobile_user_id, p.mobile_user_id)
        WHERE (
            (p.payment_type_id = v_payment_type_id AND aml.line_type = 'liquidity')
            OR (p.id IS NULL AND m.from_payment_type_id = v_payment_type_id AND aml.credit > 0 AND aml.line_type = 'liquidity')
            OR (p.id IS NULL AND m.to_payment_type_id = v_payment_type_id AND aml.debit > 0 AND aml.line_type = 'liquidity')
            OR (
                p.id IS NULL
                AND m.from_payment_type_id IS NULL
                AND m.to_payment_type_id IS NULL
                AND v_pt_record.account_id IS NOT NULL
                AND aml.account_id = v_pt_record.account_id
                AND COALESCE(aml.line_type, 'liquidity') IN ('liquidity', '')
            )
        )
          AND (v_industry_id IS NULL OR m.industry_id = v_industry_id)
          AND LOWER(TRIM(COALESCE(ams.name, ''))) IN ('posted', 'confirmed')
          AND (v_from_date IS NULL OR COALESCE(p.payment_date, m.move_date) >= v_from_date)
          AND (v_to_date IS NULL OR COALESCE(p.payment_date, m.move_date) <= v_to_date)
          AND (
              v_search_word IS NULL
              OR m.name ILIKE '%' || v_search_word || '%'
              OR aml.name ILIKE '%' || v_search_word || '%'
              OR mu.name ILIKE '%' || v_search_word || '%'
          )
        ORDER BY COALESCE(p.payment_date, m.move_date) DESC, m.id DESC, aml.id DESC
    )
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id', t.id,
                'name', t.name,
                'reference', t.reference,
                'date', t.date,
                'partner_id', t.partner_id,
                'partner_name', t.partner_name,
                'debit', t.debit,
                'credit', t.credit,
                'running_balance', t.running_balance
            )
        ),
        '[]'::jsonb
    )
    INTO records
    FROM (
        SELECT * FROM ordered_entries
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET (CASE WHEN v_limit > 0 THEN v_offset ELSE 0 END)
    ) t;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'current_balance', v_current_balance,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', records
    );
END;
$BODY$;


-- ==========================================================
-- 8. Get Daily Payment Types Dropdown Procedure
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_daily_payment_types_dropdown;
CREATE OR REPLACE PROCEDURE public.get_daily_payment_types_dropdown(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result ->> 'industry_id')::INT;
    records JSONB := '[]'::jsonb;
BEGIN
    IF v_industry_id IS NULL OR v_industry_id <= 0 THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Fuel station ID is required.'
        );
        RETURN;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', pt.id,
            'name', pt.name,
            'type_id', pt.type_id,
            'type_name', COALESCE(ptm.name, 'Bank'),
            'type_code', COALESCE(ptm.code, 'bank'),
            'type', COALESCE(ptm.code, 'bank')
        ) ORDER BY pt.id ASC
    ), '[]'::jsonb)
    INTO records
    FROM payment_type pt
    LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
    WHERE pt.industry_id = v_industry_id
      AND COALESCE(pt.use_for_daily_transaction_and_product_sale, TRUE) = TRUE;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Daily payment types dropdown retrieved successfully.',
        'data', records
    );
END;
$BODY$;


-- ==========================================================
-- 11. Process Due Payment Type Auto Transfers Procedure (Cron)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.process_due_payment_type_auto_transfers;
CREATE OR REPLACE PROCEDURE public.process_due_payment_type_auto_transfers(
    INOUT result JSON DEFAULT NULL::JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    v_rec RECORD;
    v_current_balance NUMERIC(14, 2) := 0.00;
    v_transfer_payload JSON;
    v_next_run TIMESTAMP;
    v_interval INT;
    v_processed_count INT := 0;
    v_transfers_created INT := 0;
    v_skipped_count INT := 0;
    v_created_transfers JSONB := '[]'::jsonb;
BEGIN
    FOR v_rec IN
        SELECT
            pt.id,
            pt.name,
            pt.industry_id,
            pt.auto_transfer_to_payment_type_id,
            pt.auto_transfer_interval_hours,
            pt.auto_transfer_next_run_at
        FROM payment_type pt
        WHERE COALESCE(pt.is_auto_transfer, FALSE) IS TRUE
          AND pt.auto_transfer_to_payment_type_id IS NOT NULL
          AND pt.auto_transfer_next_run_at IS NOT NULL
          AND pt.auto_transfer_next_run_at <= (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')
        FOR UPDATE OF pt SKIP LOCKED
    LOOP
        v_processed_count := v_processed_count + 1;
        v_interval := COALESCE(v_rec.auto_transfer_interval_hours, 1);

        -- Calculate live liquidity balance for this payment type at this station
        SELECT
            COALESCE(SUM(ROUND((aml.debit - aml.credit)::numeric, 2)), 0.00)
        INTO v_current_balance
        FROM account_move_line aml
        JOIN account_move m ON m.id = aml.move_id
        LEFT JOIN account_move_state ams ON ams.id = m.state_id
        LEFT JOIN account_payment p ON p.move_id = m.id
        WHERE (
            (p.payment_type_id = v_rec.id AND aml.line_type = 'liquidity')
            OR (p.id IS NULL AND m.from_payment_type_id = v_rec.id AND aml.credit > 0 AND aml.line_type = 'liquidity')
            OR (p.id IS NULL AND m.to_payment_type_id = v_rec.id AND aml.debit > 0 AND aml.line_type = 'liquidity')
        )
          AND (m.industry_id = v_rec.industry_id)
          AND LOWER(TRIM(COALESCE(ams.name, ''))) IN ('posted', 'confirmed');

        -- If positive balance exists, execute internal transfer
        IF v_current_balance > 0.00 THEN
            v_transfer_payload := json_build_object(
                'industry_id', v_rec.industry_id,
                'from_payment_type_id', v_rec.id,
                'to_payment_type_id', v_rec.auto_transfer_to_payment_type_id,
                'amount', v_current_balance,
                'date', CURRENT_DATE::TEXT,
                'narration', 'Auto Scheduled Transfer from ' || v_rec.name,
                'confirm', true
            );

            BEGIN
                CALL public.create_internal_transfer_move(v_transfer_payload);
                IF COALESCE((v_transfer_payload ->> 'status')::BOOLEAN, FALSE) IS TRUE THEN
                    v_transfers_created := v_transfers_created + 1;
                    v_created_transfers := v_created_transfers || jsonb_build_object(
                        'from_payment_type_id', v_rec.id,
                        'to_payment_type_id', v_rec.auto_transfer_to_payment_type_id,
                        'amount', v_current_balance,
                        'industry_id', v_rec.industry_id,
                        'move_id', (v_transfer_payload ->> 'id')::INT,
                        'name', v_transfer_payload ->> 'name'
                    );
                ELSE
                    v_skipped_count := v_skipped_count + 1;
                END IF;
            EXCEPTION WHEN OTHERS THEN
                v_skipped_count := v_skipped_count + 1;
            END;
        ELSE
            v_skipped_count := v_skipped_count + 1;
        END IF;

        -- Advance next_run_at to future time
        v_next_run := v_rec.auto_transfer_next_run_at + (v_interval * INTERVAL '1 hour');
        WHILE v_next_run <= (CURRENT_TIMESTAMP AT TIME ZONE 'UTC') LOOP
            v_next_run := v_next_run + (v_interval * INTERVAL '1 hour');
        END LOOP;

        UPDATE payment_type
        SET auto_transfer_next_run_at = v_next_run
        WHERE id = v_rec.id;
    END LOOP;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Auto transfers processed successfully.',
        'data', jsonb_build_object(
            'processed_count', v_processed_count,
            'transfers_created', v_transfers_created,
            'skipped_count', v_skipped_count,
            'created_transfers', v_created_transfers
        )
    );
END;
$BODY$;
