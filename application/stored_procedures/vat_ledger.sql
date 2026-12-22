-- Helper Procedure: Post VAT Ledger Entries for Account Move
DROP PROCEDURE IF EXISTS public.post_vat_ledger_for_move;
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


-- Get Sales Ledger List Stored Procedure
DROP PROCEDURE IF EXISTS public.get_sales_ledger_list;
CREATE OR REPLACE PROCEDURE public.get_sales_ledger_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_tax_id INT := (local_result->>'tax_id')::INT;
    v_statement_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'vat_statement_id')::INT);
    v_status VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', 'pending')));
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 1;
    records JSONB := '[]'::jsonb;
BEGIN
    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    SELECT COUNT(DISTINCT vl.id) INTO v_total_records
    FROM vat_ledger vl
    JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE LOWER(TRIM(lt.code)) = 'sale'
      AND (
          CASE
              WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
              WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0
                   THEN vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
              WHEN v_status = 'filed' THEN vl.statement_id IS NOT NULL
              WHEN v_status = 'all' THEN TRUE
              ELSE vl.statement_id IS NULL
          END
      )
      AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
      AND (v_tax_id IS NULL OR vl.tax_id = v_tax_id)
      AND (v_from_date IS NULL OR vl.date >= v_from_date)
      AND (v_to_date IS NULL OR vl.date <= v_to_date)
      AND (v_search_word = '' OR vl.reference ILIKE '%' || v_search_word || '%');

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
    ELSE
        v_total_pages := 1;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', vl.id,
            'statement_id', vl.statement_id,
            'invoice_id', vl.move_id,
            'invoice_name', COALESCE(vl.reference, m.name),
            'reference', vl.reference,
            'amount', CASE WHEN COALESCE(vl.credit, 0.0) > 0 THEN vl.credit ELSE -COALESCE(vl.debit, 0.0) END,
            'tax_id', vl.tax_id,
            'tax_name', at.name,
            'tax_percentage', at.percentage,
            'date', vl.date
        ) ORDER BY vl.date DESC, vl.id DESC
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT vl.id, vl.statement_id, vl.move_id, vl.tax_id, vl.ledger_type_id, vl.date, vl.credit, vl.debit, vl.reference
        FROM vat_ledger vl
        JOIN ledger_types lt ON lt.id = vl.ledger_type_id
        WHERE LOWER(TRIM(lt.code)) = 'sale'
          AND (
              CASE
                  WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
                  WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0
                       THEN vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                  WHEN v_status = 'filed' THEN vl.statement_id IS NOT NULL
                  WHEN v_status = 'all' THEN TRUE
                  ELSE vl.statement_id IS NULL
              END
          )
          AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
          AND (v_tax_id IS NULL OR vl.tax_id = v_tax_id)
          AND (v_from_date IS NULL OR vl.date >= v_from_date)
          AND (v_to_date IS NULL OR vl.date <= v_to_date)
          AND (v_search_word = '' OR vl.reference ILIKE '%' || v_search_word || '%')
        ORDER BY vl.date DESC, vl.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) vl
    LEFT JOIN account_move m ON m.id = vl.move_id
    LEFT JOIN account_tax at ON at.id = vl.tax_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'filter_status', v_status,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', records
    );
END;
$BODY$;


-- Get Purchase Ledger List Stored Procedure
DROP PROCEDURE IF EXISTS public.get_purchase_ledger_list;
CREATE OR REPLACE PROCEDURE public.get_purchase_ledger_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_tax_id INT := (local_result->>'tax_id')::INT;
    v_statement_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'vat_statement_id')::INT);
    v_status VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', 'pending')));
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 1;
    records JSONB := '[]'::jsonb;
BEGIN
    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    SELECT COUNT(DISTINCT vl.id) INTO v_total_records
    FROM vat_ledger vl
    JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE LOWER(TRIM(lt.code)) = 'purchase'
      AND (
          CASE
              WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
              WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0
                   THEN vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
              WHEN v_status = 'filed' THEN vl.statement_id IS NOT NULL
              WHEN v_status = 'all' THEN TRUE
              ELSE vl.statement_id IS NULL
          END
      )
      AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
      AND (v_tax_id IS NULL OR vl.tax_id = v_tax_id)
      AND (v_from_date IS NULL OR vl.date >= v_from_date)
      AND (v_to_date IS NULL OR vl.date <= v_to_date)
      AND (v_search_word = '' OR vl.reference ILIKE '%' || v_search_word || '%');

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
    ELSE
        v_total_pages := 1;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', vl.id,
            'statement_id', vl.statement_id,
            'invoice_id', vl.move_id,
            'invoice_name', COALESCE(vl.reference, m.name),
            'reference', vl.reference,
            'amount', CASE WHEN COALESCE(vl.debit, 0.0) > 0 THEN vl.debit ELSE -COALESCE(vl.credit, 0.0) END,
            'tax_id', vl.tax_id,
            'tax_name', at.name,
            'tax_percentage', at.percentage,
            'date', vl.date
        ) ORDER BY vl.date DESC, vl.id DESC
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT vl.id, vl.statement_id, vl.move_id, vl.tax_id, vl.ledger_type_id, vl.date, vl.credit, vl.debit, vl.reference
        FROM vat_ledger vl
        JOIN ledger_types lt ON lt.id = vl.ledger_type_id
        WHERE LOWER(TRIM(lt.code)) = 'purchase'
          AND (
              CASE
                  WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
                  WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0
                       THEN vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                  WHEN v_status = 'filed' THEN vl.statement_id IS NOT NULL
                  WHEN v_status = 'all' THEN TRUE
                  ELSE vl.statement_id IS NULL
              END
          )
          AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
          AND (v_tax_id IS NULL OR vl.tax_id = v_tax_id)
          AND (v_from_date IS NULL OR vl.date >= v_from_date)
          AND (v_to_date IS NULL OR vl.date <= v_to_date)
          AND (v_search_word = '' OR vl.reference ILIKE '%' || v_search_word || '%')
        ORDER BY vl.date DESC, vl.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) vl
    LEFT JOIN account_move m ON m.id = vl.move_id
    LEFT JOIN account_tax at ON at.id = vl.tax_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'filter_status', v_status,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', records
    );
END;
$BODY$;


-- Get Payments Ledger List Stored Procedure
DROP PROCEDURE IF EXISTS public.get_payments_ledger_list;
DROP PROCEDURE IF EXISTS public.get_payment_ledger_list;
CREATE OR REPLACE PROCEDURE public.get_payments_ledger_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_statement_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'vat_statement_id')::INT);
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 1;
    records JSONB := '[]'::jsonb;
BEGIN
    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    SELECT COUNT(DISTINCT vl.id) INTO v_total_records
    FROM vat_ledger vl
    JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    LEFT JOIN account_payment p ON p.id = vl.payment_id
    WHERE LOWER(TRIM(lt.code)) = 'payment'
      AND (
          CASE
              WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
              WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0
                   THEN vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
              ELSE TRUE
          END
      )
      AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
      AND (v_from_date IS NULL OR vl.date >= v_from_date)
      AND (v_to_date IS NULL OR vl.date <= v_to_date)
      AND (
          v_search_word = ''
          OR vl.reference ILIKE '%' || v_search_word || '%'
          OR p.name ILIKE '%' || v_search_word || '%'
      );

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
    ELSE
        v_total_pages := 1;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', vl.id,
            'statement_id', vl.statement_id,
            'statement_name', vs.name,
            'payment_id', vl.payment_id,
            'payment_name', p.name,
            'reference', vl.reference,
            'amount', COALESCE(vl.debit, p.amount, 0.0),
            'date', vl.date,
            'payment_type_id', p.payment_type_id,
            'payment_type_name', pt.name,
            'partner_id', p.mobile_user_id,
            'partner_name', mu.name
        ) ORDER BY vl.date DESC, vl.id DESC
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT vl.id, vl.statement_id, vl.payment_id, vl.industry_id, vl.ledger_type_id, vl.date, vl.credit, vl.debit, vl.reference
        FROM vat_ledger vl
        JOIN ledger_types lt ON lt.id = vl.ledger_type_id
        LEFT JOIN account_payment p ON p.id = vl.payment_id
        WHERE LOWER(TRIM(lt.code)) = 'payment'
          AND (
              CASE
                  WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
                  WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0
                       THEN vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                  ELSE TRUE
              END
          )
          AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
          AND (v_from_date IS NULL OR vl.date >= v_from_date)
          AND (v_to_date IS NULL OR vl.date <= v_to_date)
          AND (
              v_search_word = ''
              OR vl.reference ILIKE '%' || v_search_word || '%'
              OR p.name ILIKE '%' || v_search_word || '%'
          )
        ORDER BY vl.date DESC, vl.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) vl
    LEFT JOIN account_payment p ON p.id = vl.payment_id
    LEFT JOIN payment_type pt ON pt.id = p.payment_type_id
    LEFT JOIN mobile_users mu ON mu.id = p.mobile_user_id
    LEFT JOIN vat_statement vs ON vs.id = vl.statement_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'data', records
    );
END;
$BODY$;

CREATE OR REPLACE PROCEDURE public.get_payment_ledger_list(INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    CALL public.get_payments_ledger_list(result);
END;
$BODY$;


-- Get Unified VAT Ledger Entries List (Sales, Purchases, and optionally Payments)
DROP PROCEDURE IF EXISTS public.get_vat_ledger_entries_list;
CREATE OR REPLACE PROCEDURE public.get_vat_ledger_entries_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_tax_id INT := (local_result->>'tax_id')::INT;
    v_statement_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'vat_statement_id')::INT, (local_result->>'id')::INT);
    v_status VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', '')));
    v_search_word TEXT := TRIM(COALESCE(local_result->>'search_word', ''));
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_offset INT;
    v_total_records INT := 0;
    v_total_pages INT := 1;
    v_total_debit FLOAT := 0.0;
    v_total_credit FLOAT := 0.0;
    records JSONB := '[]'::jsonb;
BEGIN
    -- If statement_id is provided, populate missing dates / station ID from statement
    IF v_statement_id IS NOT NULL THEN
        SELECT
            COALESCE(v_industry_id, industry_id),
            COALESCE(v_from_date, from_date),
            COALESCE(v_to_date, to_date)
        INTO v_industry_id, v_from_date, v_to_date
        FROM vat_statement
        WHERE id = v_statement_id;
    END IF;

    -- If status was not explicitly passed in payload, determine default status:
    -- If statement_id or statement_ids provided -> 'filed' (that statement's entries)
    -- Else -> 'pending' (all unfiled entries up to to_date)
    IF v_status = '' THEN
        IF v_statement_id IS NOT NULL OR (jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0) THEN
            v_status := 'filed';
        ELSE
            v_status := 'pending';
        END IF;
    END IF;

    v_page := GREATEST(v_page, 1);
    IF v_limit > 0 THEN
        v_offset := (v_page - 1) * v_limit;
    ELSE
        v_offset := 0;
    END IF;

    -- Count total records and calculate overall totals for this query
    SELECT
        COUNT(DISTINCT vl.id),
        COALESCE(SUM(vl.debit), 0.0),
        COALESCE(SUM(vl.credit), 0.0)
    INTO v_total_records, v_total_debit, v_total_credit
    FROM vat_ledger vl
    JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE (
        CASE
            WHEN v_status = 'pending' THEN
                -- Pending/unfiled sales, purchases, adjustments up to to_date
                vl.statement_id IS NULL
                AND (v_to_date IS NULL OR vl.date <= v_to_date)
                AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'adjustment')

            WHEN v_status = 'filed' THEN
                -- Filed entries: linked to statement_id if passed, or statements covering this period
                (
                    CASE
                        WHEN v_statement_id IS NOT NULL THEN
                            vl.statement_id = v_statement_id
                        WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                            vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                        ELSE
                            vl.statement_id IN (
                                SELECT vs.id FROM vat_statement vs
                                WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
                                  AND (v_from_date IS NULL OR vs.from_date >= v_from_date)
                                  AND (v_to_date IS NULL OR vs.to_date <= v_to_date)
                            )
                    END
                )
                AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'payment', 'adjustment')

            WHEN v_status = 'all' THEN
                -- Both pending entries up to to_date AND filed entries for this statement/period
                (
                    (vl.statement_id IS NULL AND (v_to_date IS NULL OR vl.date <= v_to_date) AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'adjustment'))
                    OR
                    (
                        (
                            CASE
                                WHEN v_statement_id IS NOT NULL THEN
                                    vl.statement_id = v_statement_id
                                WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                                    vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                                ELSE
                                    vl.statement_id IN (
                                        SELECT vs.id FROM vat_statement vs
                                        WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
                                          AND (v_from_date IS NULL OR vs.from_date >= v_from_date)
                                          AND (v_to_date IS NULL OR vs.to_date <= v_to_date)
                                    )
                            END
                        )
                        AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'payment', 'adjustment')
                    )
                )

            ELSE
                (
                    CASE
                        WHEN v_statement_id IS NOT NULL THEN
                            vl.statement_id = v_statement_id
                        ELSE
                            vl.statement_id IS NULL AND (v_to_date IS NULL OR vl.date <= v_to_date)
                    END
                )
                AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'payment', 'adjustment')
        END
    )
    AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
    AND (v_tax_id IS NULL OR vl.tax_id = v_tax_id OR LOWER(TRIM(lt.code)) IN ('payment', 'adjustment'))
    AND (
        v_search_word = ''
        OR vl.reference ILIKE '%' || v_search_word || '%'
        OR COALESCE(vl.remarks, '') ILIKE '%' || v_search_word || '%'
    );

    IF v_limit > 0 THEN
        v_total_pages := CEIL(v_total_records::NUMERIC / v_limit::NUMERIC)::INT;
        IF v_total_pages < 1 THEN v_total_pages := 1; END IF;
    ELSE
        v_total_pages := 1;
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', vl.id,
            'statement_id', vl.statement_id,
            'reference_id', CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN NULL ELSE COALESCE(vl.move_id, vl.payment_id) END,
            'reference_name', CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.reference ELSE COALESCE(m.name, p.name, vl.reference) END,
            'reference_type', LOWER(TRIM(lt.code)),
            'date', vl.date,
            'debit', COALESCE(vl.debit, 0.0),
            'credit', COALESCE(vl.credit, 0.0),
            'tax_id', vl.tax_id,
            'tax_name', at.name,
            'tax_percentage', at.percentage,
            'remarks', COALESCE(NULLIF(TRIM(vl.remarks), ''), NULLIF(TRIM(vl.reference), ''), INITCAP(TRIM(COALESCE(lt.name, lt.code, ''))))
        ) ORDER BY vl.date DESC, vl.id DESC
    ), '[]'::jsonb)
    INTO records
    FROM (
        SELECT vl.id, vl.statement_id, vl.move_id, vl.payment_id, vl.tax_id, vl.ledger_type_id, vl.date, vl.credit, vl.debit, vl.reference, vl.remarks
        FROM vat_ledger vl
        JOIN ledger_types lt ON lt.id = vl.ledger_type_id
        WHERE (
            CASE
                WHEN v_status = 'pending' THEN
                    vl.statement_id IS NULL
                    AND (v_to_date IS NULL OR vl.date <= v_to_date)
                    AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'adjustment')

                WHEN v_status = 'filed' THEN
                    (
                        CASE
                            WHEN v_statement_id IS NOT NULL THEN
                                vl.statement_id = v_statement_id
                            WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                                vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                            ELSE
                                vl.statement_id IN (
                                    SELECT vs.id FROM vat_statement vs
                                    WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
                                      AND (v_from_date IS NULL OR vs.from_date >= v_from_date)
                                      AND (v_to_date IS NULL OR vs.to_date <= v_to_date)
                                )
                        END
                    )
                    AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'payment', 'adjustment')

                WHEN v_status = 'all' THEN
                    (
                        (vl.statement_id IS NULL AND (v_to_date IS NULL OR vl.date <= v_to_date) AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'adjustment'))
                        OR
                        (
                            (
                                CASE
                                    WHEN v_statement_id IS NOT NULL THEN
                                        vl.statement_id = v_statement_id
                                    WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                                        vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                                    ELSE
                                        vl.statement_id IN (
                                            SELECT vs.id FROM vat_statement vs
                                            WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
                                              AND (v_from_date IS NULL OR vs.from_date >= v_from_date)
                                              AND (v_to_date IS NULL OR vs.to_date <= v_to_date)
                                        )
                                END
                            )
                            AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'payment', 'adjustment')
                        )
                    )

                ELSE
                    (
                        CASE
                            WHEN v_statement_id IS NOT NULL THEN
                                vl.statement_id = v_statement_id
                            ELSE
                                vl.statement_id IS NULL AND (v_to_date IS NULL OR vl.date <= v_to_date)
                        END
                    )
                    AND LOWER(TRIM(lt.code)) IN ('sale', 'purchase', 'payment', 'adjustment')
            END
        )
        AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id)
        AND (v_tax_id IS NULL OR vl.tax_id = v_tax_id OR LOWER(TRIM(lt.code)) IN ('payment', 'adjustment'))
        AND (
            v_search_word = ''
            OR vl.reference ILIKE '%' || v_search_word || '%'
            OR COALESCE(vl.remarks, '') ILIKE '%' || v_search_word || '%'
        )
        ORDER BY vl.date DESC, vl.id DESC
        LIMIT (CASE WHEN v_limit > 0 THEN v_limit ELSE NULL END)
        OFFSET v_offset
    ) vl
    JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    LEFT JOIN account_move m ON m.id = vl.move_id
    LEFT JOIN account_payment p ON p.id = vl.payment_id
    LEFT JOIN account_tax at ON at.id = vl.tax_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'filter_status', v_status,
        'total_records', v_total_records,
        'total_pages', v_total_pages,
        'page_size', v_limit,
        'total_debit', v_total_debit,
        'total_credit', v_total_credit,
        'net_balance', (v_total_credit - v_total_debit),
        'data', records
    );
END;
$BODY$;


-- Get VAT Ledger Summary Stored Procedure
DROP PROCEDURE IF EXISTS public.get_vat_ledger_summary;
CREATE OR REPLACE PROCEDURE public.get_vat_ledger_summary(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := result::jsonb;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_statement_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'vat_statement_id')::INT, (local_result->>'id')::INT);
    v_status VARCHAR := LOWER(TRIM(COALESCE(local_result->>'status', '')));
    v_output_vat FLOAT := 0.0;
    v_input_vat FLOAT := 0.0;
    v_adj_credit FLOAT := 0.0;
    v_adj_debit FLOAT := 0.0;
    v_net_vat FLOAT := 0.0;
    v_net_payable FLOAT := 0.0;
    v_prev_excess_credit FLOAT := 0.0;
    v_excess_credit FLOAT := 0.0;
    v_tax_credit FLOAT := 0.0;
    v_final_position FLOAT := 0.0;
    v_prior_rec RECORD;
    v_prior_net FLOAT := 0.0;
    v_prior_closing FLOAT := 0.0;

    -- Settings
    v_vat_start_date DATE;
    v_vat_period_type VARCHAR := 'monthly';
    v_deadline_days INT := 20;
    v_last_to_date DATE;
    v_cancelled_state_id INT;
    v_deadline_date DATE := NULL;
    v_is_filed BOOLEAN := FALSE;
    v_existing_statement_id INT := NULL;
    v_existing_statement_name VARCHAR := NULL;
    v_existing_state_id INT := NULL;
    v_existing_state_code VARCHAR := NULL;
    v_existing_state_name VARCHAR := NULL;
    v_existing_file_date DATE := NULL;
    v_deadline_message TEXT := NULL;
    v_message_color VARCHAR := NULL;
    v_days_diff INT := NULL;
BEGIN
    -- If statement_id is passed, retrieve statement dates and fuel station ID if missing
    IF v_statement_id IS NOT NULL THEN
        SELECT
            COALESCE(v_industry_id, industry_id),
            COALESCE(v_from_date, from_date),
            COALESCE(v_to_date, to_date)
        INTO v_industry_id, v_from_date, v_to_date
        FROM vat_statement
        WHERE id = v_statement_id;
    END IF;

    -- Resolve cancelled state id dynamically
    SELECT id INTO v_cancelled_state_id
    FROM vat_statement_state_master
    WHERE LOWER(TRIM(code)) = 'cancelled' OR LOWER(TRIM(name)) = 'cancelled'
    LIMIT 1;

    -- 1. Fetch Station VAT Configuration
    IF v_industry_id IS NOT NULL THEN
        SELECT
            vat_start_date,
            COALESCE(LOWER(TRIM(vat_period_type)), 'monthly'),
            COALESCE(vat_filing_deadline_days, 20)
        INTO
            v_vat_start_date,
            v_vat_period_type,
            v_deadline_days
        FROM industry
        WHERE id = v_industry_id;
    END IF;

    IF v_vat_period_type NOT IN ('monthly', 'quarterly') THEN
        v_vat_period_type := 'monthly';
    END IF;

    -- 2. If dates are omitted (empty payload on initial render), automatically determine active period
    IF v_from_date IS NULL OR v_to_date IS NULL THEN
        -- First check if there is an unsubmitted statement (e.g. Draft, In Review) waiting to be filed
        SELECT vs.from_date, vs.to_date
        INTO v_from_date, v_to_date
        FROM vat_statement vs
        LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
        WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
          AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
          AND LOWER(TRIM(COALESCE(sm.code, sm.name, 'draft'))) NOT IN ('submitted', 'paid')
        ORDER BY vs.from_date ASC, vs.id ASC
        LIMIT 1;

        -- If no unsubmitted statement exists, determine period based on the last SUBMITTED statement
        IF v_from_date IS NULL OR v_to_date IS NULL THEN
            SELECT MAX(vs.to_date) INTO v_last_to_date
            FROM vat_statement vs
            LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
            WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
              AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
              AND LOWER(TRIM(COALESCE(sm.code, sm.name, ''))) IN ('submitted', 'paid');

            IF v_last_to_date IS NOT NULL THEN
                -- Subsequent period starts the day after the last SUBMITTED statement
                v_from_date := v_last_to_date + INTERVAL '1 day';
            ELSE
                -- First period begins at vat_start_date, or beginning of current month
                v_from_date := COALESCE(v_vat_start_date, date_trunc('month', CURRENT_DATE)::DATE);
            END IF;

            -- Statutory tax rules: period ends on calendar month-end or quarter-end
            IF v_vat_period_type = 'quarterly' THEN
                v_to_date := (date_trunc('quarter', v_from_date) + INTERVAL '3 months - 1 day')::DATE;
            ELSE
                v_to_date := (date_trunc('month', v_from_date) + INTERVAL '1 month - 1 day')::DATE;
            END IF;
        END IF;
    END IF;

    -- 3. Check if statement is already filed / exists for this period
    IF v_statement_id IS NOT NULL THEN
        SELECT vs.id, vs.name, vs.state_id, sm.code, sm.name, vs.file_date
        INTO v_existing_statement_id, v_existing_statement_name, v_existing_state_id, v_existing_state_code, v_existing_state_name, v_existing_file_date
        FROM vat_statement vs
        LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
        WHERE vs.id = v_statement_id;

        v_is_filed := (LOWER(TRIM(COALESCE(v_existing_state_code, v_existing_state_name, ''))) IN ('submitted', 'paid'));
    ELSIF v_industry_id IS NOT NULL AND v_from_date IS NOT NULL AND v_to_date IS NOT NULL THEN
        SELECT vs.id, vs.name, vs.state_id, sm.code, sm.name, vs.file_date
        INTO v_existing_statement_id, v_existing_statement_name, v_existing_state_id, v_existing_state_code, v_existing_state_name, v_existing_file_date
        FROM vat_statement vs
        LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
        WHERE vs.industry_id = v_industry_id
          AND vs.from_date = v_from_date
          AND vs.to_date = v_to_date
          AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
        ORDER BY vs.id DESC
        LIMIT 1;

        v_is_filed := (LOWER(TRIM(COALESCE(v_existing_state_code, v_existing_state_name, ''))) IN ('submitted', 'paid'));
    END IF;

    -- 4. Calculate deadline message and message color
    IF v_to_date IS NOT NULL THEN
        v_deadline_date := v_to_date + COALESCE(v_deadline_days, 20);
        v_days_diff := v_deadline_date - CURRENT_DATE;

        -- Case 1: Statement is already Submitted / Paid
        IF v_is_filed THEN
            v_deadline_message := 'VAT statement was successfully submitted on ' || TO_CHAR(COALESCE(v_existing_file_date, CURRENT_DATE), 'DD Mon, YYYY') || '.';
            v_message_color := 'green';

        -- Case 2: Statement is NOT Created Yet
        ELSIF v_existing_statement_id IS NULL THEN
            IF v_days_diff < 0 THEN
                v_deadline_message := 'Overdue by ' || ABS(v_days_diff)::TEXT || ' days. VAT statement has not been created yet. Please create and submit immediately.';
                v_message_color := 'red';
            ELSIF v_days_diff = 0 THEN
                v_deadline_message := 'Today is the filing deadline! Please create and submit your VAT statement today.';
                v_message_color := 'orange';
            ELSE
                v_deadline_message := 'Filing deadline is ' || TO_CHAR(v_deadline_date, 'DD Mon, YYYY') || ' (' || v_days_diff::TEXT || ' days remaining). Please create and submit your VAT statement.';
                v_message_color := 'orange';
            END IF;

        -- Case 3: Statement is in Draft
        ELSIF LOWER(TRIM(COALESCE(v_existing_state_code, v_existing_state_name, 'draft'))) = 'draft' THEN
            IF v_days_diff < 0 THEN
                v_deadline_message := 'Overdue by ' || ABS(v_days_diff)::TEXT || ' days. Statement is still in Draft. Please review and submit immediately.';
                v_message_color := 'red';
            ELSIF v_days_diff = 0 THEN
                v_deadline_message := 'Today is the filing deadline! Statement is still in Draft. Please review and submit today.';
                v_message_color := 'orange';
            ELSE
                v_deadline_message := 'Filing deadline is ' || TO_CHAR(v_deadline_date, 'DD Mon, YYYY') || ' (' || v_days_diff::TEXT || ' days remaining). Statement is in Draft, please review and submit.';
                v_message_color := 'orange';
            END IF;

        -- Case 4: Statement is In Review
        ELSIF LOWER(TRIM(COALESCE(v_existing_state_code, v_existing_state_name, ''))) IN ('in_review', 'in review') THEN
            IF v_days_diff < 0 THEN
                v_deadline_message := 'Overdue by ' || ABS(v_days_diff)::TEXT || ' days. Statement is Under Review but not yet submitted. Please submit immediately.';
                v_message_color := 'red';
            ELSIF v_days_diff = 0 THEN
                v_deadline_message := 'Today is the filing deadline! Statement is Under Review. Please confirm and submit today.';
                v_message_color := 'orange';
            ELSE
                v_deadline_message := 'Filing deadline is ' || TO_CHAR(v_deadline_date, 'DD Mon, YYYY') || ' (' || v_days_diff::TEXT || ' days remaining). Statement is Under Review, please submit before deadline.';
                v_message_color := 'orange';
            END IF;

        -- Fallback for any other unsubmitted state
        ELSE
            IF v_days_diff < 0 THEN
                v_deadline_message := 'Overdue by ' || ABS(v_days_diff)::TEXT || ' days. Please submit your VAT statement immediately.';
                v_message_color := 'red';
            ELSE
                v_deadline_message := 'Filing deadline is ' || TO_CHAR(v_deadline_date, 'DD Mon, YYYY') || ' (' || v_days_diff::TEXT || ' days remaining).';
                v_message_color := 'orange';
            END IF;
        END IF;
    END IF;

    -- 5. Query VAT Ledger Totals for the Period according to status filter
    -- Includes sales, purchases, AND adjustments (both credit and debit)
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'sale' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'purchase' THEN vl.debit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.debit ELSE 0.0 END), 0.0)
    INTO
        v_output_vat,
        v_input_vat,
        v_adj_credit,
        v_adj_debit
    FROM vat_ledger vl
    JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE (
        CASE
            WHEN v_status = 'pending' THEN
                vl.statement_id IS NULL
                AND (v_to_date IS NULL OR vl.date <= v_to_date)
            WHEN v_status = 'filed' THEN
                (
                    CASE
                        WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
                        WHEN v_existing_statement_id IS NOT NULL THEN vl.statement_id = v_existing_statement_id
                        WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                            vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                        ELSE
                            vl.statement_id IN (
                                SELECT vs.id FROM vat_statement vs
                                WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
                                  AND (v_from_date IS NULL OR vs.from_date >= v_from_date)
                                  AND (v_to_date IS NULL OR vs.to_date <= v_to_date)
                            )
                    END
                )
            WHEN v_status = 'all' THEN
                (
                    (vl.statement_id IS NULL AND (v_to_date IS NULL OR vl.date <= v_to_date))
                    OR
                    (
                        CASE
                            WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
                            WHEN v_existing_statement_id IS NOT NULL THEN vl.statement_id = v_existing_statement_id
                            WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                                vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                            ELSE
                                vl.statement_id IN (
                                    SELECT vs.id FROM vat_statement vs
                                    WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
                                      AND (v_from_date IS NULL OR vs.from_date >= v_from_date)
                                      AND (v_to_date IS NULL OR vs.to_date <= v_to_date)
                                )
                        END
                    )
                )
            ELSE
                (
                    CASE
                        WHEN v_statement_id IS NOT NULL THEN vl.statement_id = v_statement_id
                        WHEN v_existing_statement_id IS NOT NULL THEN vl.statement_id = v_existing_statement_id
                        WHEN jsonb_typeof(local_result->'statement_ids') = 'array' AND jsonb_array_length(local_result->'statement_ids') > 0 THEN
                            vl.statement_id IN (SELECT jsonb_array_elements_text(local_result->'statement_ids')::INT)
                        ELSE
                            vl.statement_id IS NULL AND (v_to_date IS NULL OR vl.date <= v_to_date)
                    END
                )
        END
    )
    AND (v_industry_id IS NULL OR vl.industry_id = v_industry_id);

    -- Calculate rolling excess credit from prior statements live from vat_ledger
    v_prev_excess_credit := 0.0;
    IF v_from_date IS NOT NULL THEN
        FOR v_prior_rec IN (
            SELECT vs.id, vs.to_date
            FROM vat_statement vs
            WHERE (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
              AND vs.to_date < v_from_date
              AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
              AND (v_existing_statement_id IS NULL OR vs.id <> v_existing_statement_id)
            ORDER BY vs.to_date ASC, vs.id ASC
        ) LOOP
            SELECT
                (
                    COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'sale' THEN vl.credit ELSE 0.0 END), 0.0)
                    - COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'purchase' THEN vl.debit ELSE 0.0 END), 0.0)
                    + COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.credit ELSE 0.0 END), 0.0)
                    - COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.debit ELSE 0.0 END), 0.0)
                )
            INTO v_prior_net
            FROM vat_ledger vl
            JOIN ledger_types lt ON lt.id = vl.ledger_type_id
            WHERE vl.statement_id = v_prior_rec.id;

            v_prior_closing := COALESCE(v_prior_net, 0.0) - v_prev_excess_credit;
            v_prev_excess_credit := GREATEST(-v_prior_closing, 0.0);
        END LOOP;
    END IF;

    -- Operational Net VAT (Sales VAT - Purchase VAT)
    v_net_vat := v_output_vat - v_input_vat;

    -- Tax Credit card = Previous Carried Forward Credit + Current Period Net Adjustments
    v_tax_credit := GREATEST(v_prev_excess_credit + (v_adj_credit - v_adj_debit), 0.0);

    -- Final Tax Position after applying operational net, adjustments, and prior credit
    v_final_position := (v_output_vat - v_input_vat) + (v_adj_credit - v_adj_debit) - v_prev_excess_credit;
    v_net_payable := GREATEST(v_final_position, 0.0);
    v_excess_credit := GREATEST(-v_final_position, 0.0);

    -- 6. Output Clean & Simple Response
    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'from_date', v_from_date,
            'to_date', v_to_date,
            'period', v_vat_period_type,
            'period_type', v_vat_period_type,
            'status', COALESCE(NULLIF(v_status, ''), CASE WHEN v_existing_statement_id IS NOT NULL THEN 'filed' ELSE 'pending' END),
            'filter_status', COALESCE(NULLIF(v_status, ''), CASE WHEN v_existing_statement_id IS NOT NULL THEN 'filed' ELSE 'pending' END),
            'deadline_message', v_deadline_message,
            'message_color', v_message_color,
            'statement_id', v_existing_statement_id,
            'statement_name', v_existing_statement_name,
            'sales_vat', v_output_vat,
            'purchase_vat', v_input_vat,
            'output_vat', v_output_vat,
            'input_vat', v_input_vat,
            'adjustment_credit', v_adj_credit,
            'adjustment_debit', v_adj_debit,
            'net_adjustment', (v_adj_credit - v_adj_debit),
            'net_vat', v_net_vat,
            'prev_excess_credit', v_prev_excess_credit,
            'excess_credit', v_tax_credit,
            'tax_credit', v_tax_credit,
            'net_payable_vat', v_net_payable
        )
    );
END;
$BODY$;
