-- Admin Email Template Stored Procedures

CREATE OR REPLACE PROCEDURE public.get_admin_email_template(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_code TEXT := NULLIF(TRIM(result->>'code'), '');
    v_scope TEXT := COALESCE(NULLIF(LOWER(TRIM(result->>'template_scope')), ''), 'admin');
    v_rec JSON;
BEGIN
    SELECT json_build_object(
        'id', id,
        'name', name,
        'code', code,
        'type', type,
        'template_scope', template_scope,
        'subject', subject,
        'body_html', body_html,
        'is_active', is_active
    )
    INTO v_rec
    FROM email_template
    WHERE code = v_code
      AND (template_scope IS NULL OR LOWER(template_scope) = v_scope)
      AND user_id IS NULL
    ORDER BY id DESC
    LIMIT 1;

    result := json_build_object('code', 0, 'status', TRUE, 'data', v_rec);
END;
$$;


CREATE OR REPLACE PROCEDURE public.save_admin_email_template(INOUT result JSON)
LANGUAGE plpgsql
AS $$
DECLARE
    v_code TEXT := NULLIF(TRIM(result->>'code'), '');
    v_scope TEXT := COALESCE(NULLIF(LOWER(TRIM(result->>'template_scope')), ''), 'admin');
    v_name TEXT := COALESCE(NULLIF(TRIM(result->>'name'), ''), v_code);
    v_type TEXT := COALESCE(NULLIF(TRIM(result->>'type'), ''), 'notification');
    v_subject TEXT := COALESCE(result->>'subject', '');
    v_body TEXT := COALESCE(result->>'body_html', '');
    v_active BOOLEAN := COALESCE((result->>'is_active')::BOOLEAN, TRUE);
    v_id INT;
BEGIN
    IF v_code IS NULL THEN
        result := json_build_object('code', 1, 'status', FALSE, 'message', 'Template code is required.');
        RETURN;
    END IF;

    SELECT id INTO v_id
    FROM email_template
    WHERE code = v_code AND COALESCE(LOWER(template_scope), 'admin') = v_scope AND user_id IS NULL
    LIMIT 1;

    IF v_id IS NULL THEN
        INSERT INTO email_template (name, code, type, template_scope, subject, body_html, is_active)
        VALUES (v_name, v_code, v_type, v_scope, v_subject, v_body, v_active)
        RETURNING id INTO v_id;
    ELSE
        UPDATE email_template
        SET name = v_name, type = v_type, subject = v_subject, body_html = v_body, is_active = v_active, updated_at = NOW()
        WHERE id = v_id;
    END IF;

    result := json_build_object('code', 0, 'status', TRUE, 'id', v_id, 'message', 'Email template saved successfully.');
END;
$$;
