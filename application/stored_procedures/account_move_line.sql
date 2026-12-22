
-- 1. Create Account Move Line
DROP PROCEDURE IF EXISTS public.create_account_move_line;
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


-- 2. Get Account Move Line List
DROP PROCEDURE IF EXISTS public.get_account_move_line_list;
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


-- 3. Get Account Move Line Form
DROP PROCEDURE IF EXISTS public.get_account_move_line_form;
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


-- 4. Update Account Move Line
DROP PROCEDURE IF EXISTS public.update_account_move_line;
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


-- 5. Delete Account Move Line
DROP PROCEDURE IF EXISTS public.delete_account_move_line;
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
