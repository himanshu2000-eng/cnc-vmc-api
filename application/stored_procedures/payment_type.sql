-- Admin Payment Types Stored Procedures

CREATE OR REPLACE PROCEDURE public.create_admin_payment_type(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_name TEXT := NULLIF(TRIM(result->>'name'), '');
    v_type_id INT := (result->>'type_id')::INT;
    v_new_id INT;
BEGIN
    IF v_name IS NULL OR v_type_id IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Name and type_id are required.');
        RETURN;
    END IF;

    INSERT INTO payment_type (name, type_id, industry_id, is_template)
    VALUES (v_name, v_type_id, NULL, FALSE)
    RETURNING id INTO v_new_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_new_id, 'message', 'Payment type created successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.update_admin_payment_type(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM payment_type WHERE id = v_id AND industry_id IS NULL) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Payment type not found.');
        RETURN;
    END IF;

    UPDATE payment_type
    SET
        name = COALESCE(NULLIF(TRIM(result->>'name'), ''), name),
        type_id = COALESCE((result->>'type_id')::INT, type_id)
    WHERE id = v_id;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Payment type updated successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.delete_admin_payment_type(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id INT := (result->>'res_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM payment_type WHERE id = v_id AND industry_id IS NULL) THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Payment type not found.');
        RETURN;
    END IF;

    DELETE FROM payment_type WHERE id = v_id;
    result := json_build_object('code', 0, 'status', TRUE, 'message', 'Payment type deleted successfully.');
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_admin_payment_type_list(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_search TEXT := NULLIF(TRIM(result->>'search_word'), '');
    v_total INT;
    v_records JSON;
BEGIN
    SELECT COUNT(*), COALESCE(json_agg(row_data), '[]'::json)
    INTO v_total, v_records
    FROM (
        SELECT json_build_object(
            'id', pt.id,
            'name', pt.name,
            'type_id', pt.type_id,
            'type_name', ptm.name,
            'type_code', ptm.code
        ) AS row_data
        FROM payment_type pt
        LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
        WHERE pt.industry_id IS NULL AND COALESCE(pt.is_template, FALSE) = FALSE
          AND (v_search IS NULL OR pt.name ILIKE '%' || v_search || '%')
        ORDER BY pt.id DESC
    ) sub;

    result := json_build_object('code', 0, 'status', TRUE, 'total_records', COALESCE(v_total, 0), 'data', COALESCE(v_records, '[]'::json));
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_admin_payment_type_dropdown(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', pt.id, 'name', pt.name, 'type_id', pt.type_id, 'type_code', ptm.code) ORDER BY pt.name), '[]'::json)
    INTO v_records
    FROM payment_type pt
    LEFT JOIN payment_type_master ptm ON ptm.id = pt.type_id
    WHERE pt.industry_id IS NULL AND COALESCE(pt.is_template, FALSE) = FALSE;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;


CREATE OR REPLACE PROCEDURE public.get_payment_type_master_dropdown(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_records JSON;
BEGIN
    SELECT COALESCE(json_agg(json_build_object('id', id, 'name', name, 'code', code) ORDER BY id), '[]'::json)
    INTO v_records
    FROM payment_type_master;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_records);
END;
$$;

