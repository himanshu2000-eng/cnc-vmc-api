-- ==========================================================
-- Stored Procedures for account_payment_term APIs
-- ==========================================================

-- Global payment terms for admin dropdowns.
DROP PROCEDURE IF EXISTS public.get_admin_payment_term_dropdown;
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


-- Payment terms belonging to the active fuel station for client dropdowns.
DROP PROCEDURE IF EXISTS public.get_client_payment_term_dropdown;
CREATE OR REPLACE PROCEDURE public.get_client_payment_term_dropdown(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    industry_id_value INT := (local_result ->> 'industry_id')::INT;
    records JSONB := '[]'::jsonb;
BEGIN
    IF industry_id_value IS NULL OR industry_id_value <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object('id', t.id, 'name', t.name, 'days', t.days)
        ORDER BY t.id ASC
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT id, name, days
        FROM account_payment_term
        WHERE is_template = FALSE
          AND industry_id = industry_id_value
        ORDER BY id ASC
    ) t;

    result := jsonb_build_object('code', 0, 'status', true, 'data', records);
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

-- Update a global payment term managed by the admin side.
DROP PROCEDURE IF EXISTS public.update_admin_payment_term;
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


-- Delete a global payment term managed by the admin side.
DROP PROCEDURE IF EXISTS public.delete_admin_payment_term;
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

-- Create a global payment term managed by the admin side.
DROP PROCEDURE IF EXISTS public.create_admin_payment_term;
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


-- Paginated list of global, non-template payment terms for admin.
DROP PROCEDURE IF EXISTS public.get_admin_payment_term_list;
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

-- Delete a shared payment term template.
DROP PROCEDURE IF EXISTS public.delete_payment_term_template;
CREATE OR REPLACE PROCEDURE public.delete_payment_term_template(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_id INT := (local_result ->> 'rec_id')::INT;
BEGIN
    IF term_id IS NULL OR term_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term ID is required.');
        RETURN;
    END IF;

    DELETE FROM public.account_payment_term
    WHERE id = term_id
      AND is_template = TRUE
      AND industry_id IS NULL;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term template not found.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment term template deleted successfully.');
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- Delete only the payment term owned by the authenticated fuel station.
DROP PROCEDURE IF EXISTS public.delete_client_payment_term;
CREATE OR REPLACE PROCEDURE public.delete_client_payment_term(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_id INT := (local_result ->> 'rec_id')::INT;
    industry_id_value INT := (local_result ->> 'industry_id')::INT;
BEGIN
    IF term_id IS NULL OR term_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term ID is required.');
        RETURN;
    END IF;
    IF industry_id_value IS NULL OR industry_id_value <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    DELETE FROM public.account_payment_term
    WHERE id = term_id
      AND is_template = FALSE
      AND industry_id = industry_id_value;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client payment term not found.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Client payment term deleted successfully.');
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

-- Update a shared payment term template.
DROP PROCEDURE IF EXISTS public.update_payment_term_template;
CREATE OR REPLACE PROCEDURE public.update_payment_term_template(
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
      AND is_template = TRUE
      AND industry_id IS NULL;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term template not found.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Payment term template updated successfully.');
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- Update only the payment term owned by the authenticated fuel station.
DROP PROCEDURE IF EXISTS public.update_client_payment_term;
CREATE OR REPLACE PROCEDURE public.update_client_payment_term(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_id INT := (local_result ->> 'res_id')::INT;
    term_name TEXT := NULLIF(TRIM(local_result ->> 'name'), '');
    term_days INT := (local_result ->> 'days')::INT;
    industry_id_value INT := (local_result ->> 'industry_id')::INT;
BEGIN
    IF term_id IS NULL OR term_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term ID is required.');
        RETURN;
    END IF;
    IF industry_id_value IS NULL OR industry_id_value <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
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
      AND is_template = FALSE
      AND industry_id = industry_id_value;

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Client payment term not found.');
        RETURN;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Client payment term updated successfully.');
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

-- Create a shared payment term template for administrative users.
DROP PROCEDURE IF EXISTS public.create_payment_term_template;
CREATE OR REPLACE PROCEDURE public.create_payment_term_template(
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
    VALUES (term_name, term_days, NULL, TRUE)
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Payment term template created successfully.'
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;


-- Create a payment term scoped to the authenticated fuel station.
DROP PROCEDURE IF EXISTS public.create_client_payment_term;
CREATE OR REPLACE PROCEDURE public.create_client_payment_term(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    term_name TEXT := NULLIF(TRIM(local_result ->> 'name'), '');
    term_days INT := (local_result ->> 'days')::INT;
    industry_id_value INT := (local_result ->> 'industry_id')::INT;
    new_id INT;
BEGIN
    IF term_name IS NULL OR term_days IS NULL OR term_days < 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment term name and valid days are required.');
        RETURN;
    END IF;
    IF industry_id_value IS NULL OR industry_id_value <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = industry_id_value) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    INSERT INTO account_payment_term (name, days, industry_id, is_template)
    VALUES (term_name, term_days, industry_id_value, FALSE)
    RETURNING id INTO new_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', new_id,
        'message', 'Client payment term created successfully.'
    );
EXCEPTION
    WHEN OTHERS THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Internal Server Error');
END;
$BODY$;

-- Shared payment term templates for administrative users.
DROP PROCEDURE IF EXISTS public.get_payment_term_template_list;
CREATE OR REPLACE PROCEDURE public.get_payment_term_template_list(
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
    FROM account_payment_term
    WHERE is_template = TRUE
      AND industry_id IS NULL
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
        WHERE is_template = TRUE
          AND industry_id IS NULL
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


-- Client payment terms are always scoped to the authenticated fuel station.
DROP PROCEDURE IF EXISTS public.get_client_payment_term_list;
CREATE OR REPLACE PROCEDURE public.get_client_payment_term_list(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    industry_id_value INT := (local_result ->> 'industry_id')::INT;
    search_word TEXT := NULLIF(TRIM(local_result ->> 'search_word'), '');
    limit_value INT := COALESCE((local_result ->> 'limit')::INT, 80);
    page_number INT := COALESCE((local_result ->> 'page')::INT, 1);
    offset_value INT := (page_number - 1) * limit_value;
    total_records INT := 0;
    total_pages INT := 0;
    records JSONB := '[]'::jsonb;
BEGIN
    IF industry_id_value IS NULL OR industry_id_value <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;
    SELECT COUNT(id)
    INTO total_records
    FROM account_payment_term
    WHERE is_template = FALSE
      AND industry_id = industry_id_value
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
        WHERE is_template = FALSE
          AND industry_id = industry_id_value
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
