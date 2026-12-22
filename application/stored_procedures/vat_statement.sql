-- 1. Create VAT Statement Stored Procedure
DROP PROCEDURE IF EXISTS public.create_vat_statement;
CREATE OR REPLACE PROCEDURE public.create_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_file_date DATE := (local_result->>'file_date')::DATE;
    v_output_vat FLOAT := 0.0;
    v_input_vat FLOAT := 0.0;
    v_adj_credit FLOAT := 0.0;
    v_adj_debit FLOAT := 0.0;
    v_net_vat FLOAT := 0.0;
    v_net_payable FLOAT := 0.0;
    v_tax_credit FLOAT := 0.0;
    v_final_position FLOAT := 0.0;
    v_name VARCHAR := TRIM(COALESCE(local_result->>'name', ''));
    v_reference VARCHAR := TRIM(COALESCE(local_result->>'reference', ''));
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_draft_state_id INT;
    v_cancelled_state_id INT;
    v_overlap_rec RECORD;
    v_new_id INT;
    v_prev_excess_credit FLOAT := 0.0;
    v_prior_rec RECORD;
    v_prior_net FLOAT := 0.0;
    v_prior_closing FLOAT := 0.0;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    IF v_from_date IS NULL OR v_to_date IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date and to_date are required.');
        RETURN;
    END IF;

    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date cannot be greater than to_date.');
        RETURN;
    END IF;

    -- Resolve 'draft' and 'cancelled' state IDs dynamically
    SELECT id INTO v_draft_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_cancelled_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' OR LOWER(TRIM(name)) = 'cancelled' LIMIT 1;

    -- Check for overlapping active periods (Draft, Reviewed, Submitted, Paid)
    SELECT vs.id, vs.name, vs.reference, vs.from_date, vs.to_date, sm.name AS state_name, sm.code AS state_code
    INTO v_overlap_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.industry_id = v_industry_id
      AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
      AND (v_from_date <= vs.to_date AND v_to_date >= vs.from_date)
    ORDER BY vs.id DESC
    LIMIT 1;

    IF v_overlap_rec.id IS NOT NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'A VAT Statement (' || COALESCE(v_overlap_rec.name, v_overlap_rec.reference, 'ID: ' || v_overlap_rec.id::TEXT) ||
                       ') already exists covering this period (' ||
                       v_overlap_rec.from_date::TEXT || ' to ' || v_overlap_rec.to_date::TEXT ||
                       ') in ' || COALESCE(v_overlap_rec.state_name, 'active') || ' state. Please cancel or delete the existing statement first.'
        );
        RETURN;
    END IF;

    -- Calculate rolling excess credit from prior statements live from vat_ledger
    v_prev_excess_credit := 0.0;
    IF v_from_date IS NOT NULL THEN
        FOR v_prior_rec IN (
            SELECT vs.id, vs.to_date
            FROM vat_statement vs
            WHERE vs.industry_id = v_industry_id
              AND vs.to_date < v_from_date
              AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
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

    -- Auto-generate statement name if omitted (format: VAT/YYYY/MM/MM, e.g. VAT/2026/01/03)
    IF v_name = '' THEN
        IF TO_CHAR(v_from_date, 'YYYY') = TO_CHAR(v_to_date, 'YYYY') THEN
            v_name := 'VAT/' || TO_CHAR(v_from_date, 'YYYY') || '/' || TO_CHAR(v_from_date, 'MM') || '/' || TO_CHAR(v_to_date, 'MM');
        ELSE
            v_name := 'VAT/' || TO_CHAR(v_from_date, 'YYYY/MM') || '-' || TO_CHAR(v_to_date, 'YYYY/MM');
        END IF;
    END IF;

    -- Insert statement header without stored summary columns
    INSERT INTO vat_statement (
        industry_id,
        from_date,
        to_date,
        file_date,
        name,
        reference,
        remarks,
        state_id
    ) VALUES (
        v_industry_id,
        v_from_date,
        v_to_date,
        v_file_date,
        v_name,
        NULLIF(v_reference, ''),
        v_remarks,
        v_draft_state_id
    ) RETURNING id INTO v_new_id;

    -- Link statement_id to all unfiled vat_ledger entries up to this period end
    UPDATE vat_ledger
    SET statement_id = v_new_id
    WHERE industry_id = v_industry_id
      AND date <= v_to_date
      AND statement_id IS NULL;

    -- Link statement_id to related account_move records
    UPDATE account_move
    SET statement_id = v_new_id
    WHERE (
        id IN (
            SELECT DISTINCT move_id
            FROM vat_ledger
            WHERE statement_id = v_new_id AND move_id IS NOT NULL
        )
        OR (
            industry_id = v_industry_id
            AND move_date <= v_to_date
            AND statement_id IS NULL
        )
    );

    -- Calculate live statement figures from vat_ledger
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'sale' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'purchase' THEN vl.debit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.debit ELSE 0.0 END), 0.0)
    INTO v_output_vat, v_input_vat, v_adj_credit, v_adj_debit
    FROM vat_ledger vl
    LEFT JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE vl.statement_id = v_new_id;

    v_net_vat := v_output_vat - v_input_vat;
    v_tax_credit := GREATEST(v_prev_excess_credit + (v_adj_credit - v_adj_debit), 0.0);
    v_final_position := (v_output_vat - v_input_vat) + (v_adj_credit - v_adj_debit) - v_prev_excess_credit;
    v_net_payable := GREATEST(v_final_position, 0.0);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement created successfully.',
        'data', jsonb_build_object(
            'id', v_new_id,
            'name', v_name,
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


-- 2. Update VAT Statement Stored Procedure
DROP PROCEDURE IF EXISTS public.update_vat_statement;
CREATE OR REPLACE PROCEDURE public.update_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_from_date DATE := (local_result->>'from_date')::DATE;
    v_to_date DATE := (local_result->>'to_date')::DATE;
    v_file_date DATE := (local_result->>'file_date')::DATE;
    v_output_vat FLOAT := (local_result->>'output_vat')::FLOAT;
    v_input_vat FLOAT := (local_result->>'input_vat')::FLOAT;
    v_net_vat FLOAT := COALESCE((local_result->>'net_vat')::FLOAT, (local_result->>'net_payable_vat')::FLOAT);
    v_name VARCHAR := TRIM(COALESCE(local_result->>'name', ''));
    v_reference VARCHAR := TRIM(COALESCE(local_result->>'reference', ''));
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_draft_state_id INT;
    v_cancelled_state_id INT;
    v_curr RECORD;
    v_overlap_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft' LIMIT 1;
    SELECT id INTO v_cancelled_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' OR LOWER(TRIM(name)) = 'cancelled' LIMIT 1;

    SELECT id, industry_id, from_date, to_date, file_date, state_id, name, reference, remarks
    INTO v_curr
    FROM vat_statement
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_curr.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    IF v_curr.state_id <> v_draft_state_id THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Only draft VAT statements can be updated.');
        RETURN;
    END IF;

    v_from_date := COALESCE(v_from_date, v_curr.from_date);
    v_to_date := COALESCE(v_to_date, v_curr.to_date);

    IF v_from_date > v_to_date THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'from_date cannot be greater than to_date.');
        RETURN;
    END IF;

    -- Overlap validation against other active statements
    SELECT vs.id, vs.name, vs.reference, vs.from_date, vs.to_date, sm.name AS state_name, sm.code AS state_code
    INTO v_overlap_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id <> v_id
      AND vs.industry_id = v_curr.industry_id
      AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
      AND (v_from_date <= vs.to_date AND v_to_date >= vs.from_date)
    ORDER BY vs.id DESC
    LIMIT 1;

    IF v_overlap_rec.id IS NOT NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'A VAT Statement (' || COALESCE(v_overlap_rec.name, v_overlap_rec.reference, 'ID: ' || v_overlap_rec.id::TEXT) ||
                       ') already exists covering this period (' ||
                       v_overlap_rec.from_date::TEXT || ' to ' || v_overlap_rec.to_date::TEXT ||
                       ') in ' || COALESCE(v_overlap_rec.state_name, 'active') || ' state. Please cancel or delete the existing statement first.'
        );
        RETURN;
    END IF;

    -- Auto-generate or update name if dates change
    IF v_name <> '' THEN
        -- use user-supplied name
    ELSIF v_from_date <> v_curr.from_date OR v_to_date <> v_curr.to_date OR v_curr.name IS NULL THEN
        IF TO_CHAR(v_from_date, 'YYYY') = TO_CHAR(v_to_date, 'YYYY') THEN
            v_name := 'VAT/' || TO_CHAR(v_from_date, 'YYYY') || '/' || TO_CHAR(v_from_date, 'MM') || '/' || TO_CHAR(v_to_date, 'MM');
        ELSE
            v_name := 'VAT/' || TO_CHAR(v_from_date, 'YYYY/MM') || '-' || TO_CHAR(v_to_date, 'YYYY/MM');
        END IF;
    ELSE
        v_name := v_curr.name;
    END IF;

    -- Unlink previously assigned entries for this statement
    UPDATE vat_ledger SET statement_id = NULL WHERE statement_id = v_id;
    UPDATE account_move SET statement_id = NULL WHERE statement_id = v_id;

    -- Re-calculate totals
    IF v_output_vat IS NULL AND v_input_vat IS NULL THEN
        SELECT
            COALESCE(SUM(vl.credit), 0.0),
            COALESCE(SUM(vl.debit), 0.0)
        INTO v_output_vat, v_input_vat
        FROM vat_ledger vl
        WHERE vl.industry_id = v_curr.industry_id
          AND vl.date >= v_from_date
          AND vl.date <= v_to_date;

        v_net_vat := v_output_vat - v_input_vat;
    ELSE
        v_output_vat := COALESCE(v_output_vat, 0.0);
        v_input_vat := COALESCE(v_input_vat, 0.0);
        v_net_vat := COALESCE(v_net_vat, (v_output_vat - v_input_vat));
    END IF;

    UPDATE vat_statement
    SET from_date = v_from_date,
        to_date = v_to_date,
        file_date = COALESCE(v_file_date, file_date),
        name = v_name,
        reference = CASE WHEN v_reference <> '' THEN v_reference ELSE reference END,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id AND industry_id = v_curr.industry_id;

    -- Re-link updated period entries
    UPDATE vat_ledger
    SET statement_id = v_id
    WHERE industry_id = v_curr.industry_id
      AND date >= v_from_date
      AND date <= v_to_date
      AND statement_id IS NULL;

    UPDATE account_move
    SET statement_id = v_id
    WHERE (
        id IN (
            SELECT DISTINCT move_id
            FROM vat_ledger
            WHERE statement_id = v_id AND move_id IS NOT NULL
        )
        OR (
            industry_id = v_curr.industry_id
            AND move_date >= v_from_date
            AND move_date <= v_to_date
            AND statement_id IS NULL
        )
    );

    -- Calculate live statement figures from vat_ledger
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'sale' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'purchase' THEN vl.debit ELSE 0.0 END), 0.0)
    INTO v_output_vat, v_input_vat
    FROM vat_ledger vl
    LEFT JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE vl.statement_id = v_id;

    v_net_vat := v_output_vat - v_input_vat;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement updated successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'output_vat', v_output_vat,
            'input_vat', v_input_vat,
            'net_vat', v_net_vat,
            'net_payable_vat', GREATEST(v_net_vat, 0.0),
            'excess_credit', GREATEST(-v_net_vat, 0.0)
        )
    );
END;
$BODY$;


-- 3. Mark VAT Statement In Review Stored Procedure (Draft -> In Review)
DROP PROCEDURE IF EXISTS public.mark_vat_statement_in_review;
CREATE OR REPLACE PROCEDURE public.mark_vat_statement_in_review(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_in_review_state_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_in_review_state_id
    FROM vat_statement_state_master
    WHERE LOWER(TRIM(code)) = 'in_review' OR LOWER(TRIM(name)) = 'in review'
    LIMIT 1;

    IF v_in_review_state_id IS NULL THEN
        v_in_review_state_id := 6;
    END IF;

    SELECT vs.id, vs.industry_id, vs.state_id, vs.from_date, vs.to_date,
           LOWER(TRIM(COALESCE(sm.code, sm.name, ''))) AS state_code
    INTO v_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id = v_id
      AND (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
    FOR UPDATE OF vs;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    IF v_rec.state_code IN ('submitted', 'paid') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot move statement to In Review because it is already submitted.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'cancelled' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot move a cancelled statement to In Review.'
        );
        RETURN;
    END IF;

    -- 1. Auto-link any remaining unlinked period entries before putting in review
    UPDATE vat_ledger
    SET statement_id = v_id
    WHERE industry_id = v_rec.industry_id
      AND date <= v_rec.to_date
      AND statement_id IS NULL;

    UPDATE account_move
    SET statement_id = v_id
    WHERE (
        id IN (
            SELECT DISTINCT move_id
            FROM vat_ledger
            WHERE statement_id = v_id AND move_id IS NOT NULL
        )
        OR (
            industry_id = v_rec.industry_id
            AND move_date <= v_rec.to_date
            AND statement_id IS NULL
        )
    );

    -- 2. Transition state to in_review (NO STATIC TOTALS STORED)
    UPDATE vat_statement
    SET state_id = v_in_review_state_id,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement moved to In Review successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'statement_id', v_id,
            'industry_id', v_rec.industry_id,
            'status', 'in_review'
        )
    );
END;
$BODY$;


-- 3.1 Validate VAT Statement Stored Procedure (In Review -> Reviewed)
DROP PROCEDURE IF EXISTS public.validate_vat_statement;
CREATE OR REPLACE PROCEDURE public.validate_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_reviewed_state_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_reviewed_state_id
    FROM vat_statement_state_master
    WHERE LOWER(TRIM(code)) = 'reviewed' OR LOWER(TRIM(name)) = 'reviewed'
    LIMIT 1;

    IF v_reviewed_state_id IS NULL THEN
        v_reviewed_state_id := 1;
    END IF;

    SELECT vs.id, vs.industry_id, vs.state_id, vs.from_date, vs.to_date,
           LOWER(TRIM(COALESCE(sm.code, sm.name, ''))) AS state_code
    INTO v_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id = v_id
      AND (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
    FOR UPDATE OF vs;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    IF v_rec.state_code IN ('submitted', 'paid') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot validate statement because it is already submitted.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'cancelled' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot validate a cancelled statement.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'draft' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'VAT Statement must be In Review before it can be validated.'
        );
        RETURN;
    END IF;

    -- Transition state to reviewed
    UPDATE vat_statement
    SET state_id = v_reviewed_state_id,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement validated and marked as Reviewed successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'statement_id', v_id,
            'industry_id', v_rec.industry_id,
            'status', 'reviewed'
        )
    );
END;
$BODY$;


-- 4. Submit VAT Statement Stored Procedure (Reviewed -> Submitted)
DROP PROCEDURE IF EXISTS public.submit_vat_statement;
CREATE OR REPLACE PROCEDURE public.submit_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_submitted_state_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_submitted_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'submitted' LIMIT 1;
    IF v_submitted_state_id IS NULL THEN
        v_submitted_state_id := 3;
    END IF;

    SELECT vs.id, vs.industry_id, vs.state_id,
           LOWER(TRIM(COALESCE(sm.code, sm.name, ''))) AS state_code
    INTO v_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id = v_id
      AND (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
    FOR UPDATE OF vs;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    IF v_rec.state_code IN ('submitted', 'paid') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'VAT Statement is already submitted.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'cancelled' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot submit a cancelled statement.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'draft' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'VAT Statement must be In Review before submission.'
        );
        RETURN;
    END IF;

    UPDATE vat_statement
    SET state_id = v_submitted_state_id,
        file_date = CURRENT_DATE,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement submitted successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'industry_id', v_rec.industry_id,
            'status', 'submitted'
        )
    );
END;
$BODY$;


-- 5. Pay VAT Statement Stored Procedure (In Review -> Payment Recorded, Never marks Paid)
DROP PROCEDURE IF EXISTS public.pay_vat_statement;
CREATE OR REPLACE PROCEDURE public.pay_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_amount FLOAT := (local_result->>'amount')::FLOAT;
    v_payment_type_id INT := COALESCE((local_result->>'payment_type_id')::INT, (local_result->>'payment_method_id')::INT);
    v_partner_id INT := COALESCE((local_result->>'vendor_id')::INT, (local_result->>'customer_id')::INT, (local_result->>'mobile_user_id')::INT, (local_result->>'partner_id')::INT);
    v_payment_date DATE := COALESCE((local_result->>'payment_date')::DATE, (local_result->>'date')::DATE, CURRENT_DATE);
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_payment_ledger_type_id INT;
    v_pmt_state_id INT;
    v_rec RECORD;
    v_year VARCHAR(4);
    v_next_number INT;
    v_payment_name VARCHAR;
    new_payment_id INT;
    new_ledger_id INT;
    v_total_paid FLOAT := 0.0;
    v_output_vat FLOAT := 0.0;
    v_input_vat FLOAT := 0.0;
    v_adj_credit FLOAT := 0.0;
    v_adj_debit FLOAT := 0.0;
    v_net_vat FLOAT := 0.0;
    v_net_payable FLOAT := 0.0;
    v_remaining_balance FLOAT := 0.0;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    -- Fetch Statement record with its current state code
    SELECT vs.id, vs.name, vs.industry_id, vs.state_id,
           LOWER(TRIM(COALESCE(sm.code, sm.name, ''))) AS state_code
    INTO v_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id = v_id
      AND (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
    FOR UPDATE OF vs;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    -- State validations:
    -- 1. "dont let pay when statemnt is draft make it"
    IF v_rec.state_code = 'draft' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Payment cannot be recorded for statements in Draft state. Please move the statement to In Review first.'
        );
        RETURN;
    END IF;

    -- 2. "and dont let anythree xcreate record when statment is submitted"
    IF v_rec.state_code IN ('submitted', 'paid') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Records cannot be created for a statement that is already submitted.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'cancelled' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Payment cannot be recorded for a cancelled statement.'
        );
        RETURN;
    END IF;

    -- Amount check
    IF v_amount IS NULL OR v_amount <= 0 THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Please specify a valid payment amount greater than 0.'
        );
        RETURN;
    END IF;

    -- If partner/vendor was not provided, automatically extract it from industry
    IF v_partner_id IS NULL AND v_rec.industry_id IS NOT NULL THEN
        SELECT vat_payment_partner_id INTO v_partner_id
        FROM industry
        WHERE id = v_rec.industry_id;
    END IF;

    IF v_partner_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'No VAT payment customer found.'
        );
        RETURN;
    END IF;

    -- Resolve 'payment' in ledger_types dynamically
    SELECT id INTO v_payment_ledger_type_id
    FROM ledger_types
    WHERE LOWER(TRIM(code)) = 'payment' OR LOWER(TRIM(name)) = 'payment'
    LIMIT 1;

    IF v_payment_ledger_type_id IS NULL THEN
        INSERT INTO ledger_types (code, name) VALUES ('payment', 'Payment') RETURNING id INTO v_payment_ledger_type_id;
    END IF;

    -- Resolve payment state id dynamically from account_payment_state_master
    SELECT id INTO v_pmt_state_id
    FROM account_payment_state_master
    WHERE LOWER(TRIM(code)) IN ('confirmed', 'posted') OR LOWER(TRIM(name)) IN ('confirmed', 'posted')
    LIMIT 1;
    IF v_pmt_state_id IS NULL THEN
        SELECT id INTO v_pmt_state_id
        FROM account_payment_state_master
        WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft'
        LIMIT 1;
    END IF;

    -- Generate sequence for account_payment: PMT/YYYY/XXXXX
    v_year := TO_CHAR(v_payment_date, 'YYYY');
    PERFORM pg_advisory_xact_lock(hashtext('account_payment_number_' || v_year));

    SELECT COALESCE(
        MAX(RIGHT(name, 5)::INT),
        0
    ) + 1
    INTO v_next_number
    FROM account_payment
    WHERE name LIKE 'PMT/' || v_year || '/%'
      AND RIGHT(name, 5) ~ '^[0-9]{5}$';

    v_payment_name := 'PMT/' || v_year || '/' || LPAD(v_next_number::TEXT, 5, '0');

    -- Insert account_payment record (one direction only: send / outbound payment)
    INSERT INTO account_payment (
        name,
        payment_date,
        amount,
        payment_type_id,
        mobile_user_id,
        industry_id,
        state,
        state_id,
        is_out
    ) VALUES (
        v_payment_name,
        v_payment_date,
        v_amount,
        v_payment_type_id,
        v_partner_id,
        v_rec.industry_id,
        'posted',
        v_pmt_state_id,
        TRUE
    ) RETURNING id INTO new_payment_id;

    IF v_remarks = '' THEN
        v_remarks := 'VAT Payment - ' || COALESCE(v_rec.name, v_payment_name);
    END IF;

    -- Insert into vat_ledger (Debit = v_amount, Credit = 0.0)
    INSERT INTO vat_ledger (
        statement_id,
        payment_id,
        industry_id,
        ledger_type_id,
        date,
        debit,
        credit,
        balance,
        reference,
        remarks
    ) VALUES (
        v_id,
        new_payment_id,
        v_rec.industry_id,
        v_payment_ledger_type_id,
        v_payment_date,
        v_amount,
        0.0,
        0.0,
        v_payment_name,
        v_remarks
    ) RETURNING id INTO new_ledger_id;

    -- NEVER SET OR RETURN STAGE PAID! Statement remains in current state
    -- Compute live totals directly from vat_ledger:
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'sale' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'purchase' THEN vl.debit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.debit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'payment' THEN vl.debit ELSE 0.0 END), 0.0)
    INTO v_output_vat, v_input_vat, v_adj_credit, v_adj_debit, v_total_paid
    FROM vat_ledger vl
    LEFT JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE vl.statement_id = v_id;

    v_net_vat := (v_output_vat - v_input_vat) + (v_adj_credit - v_adj_debit);
    v_net_payable := GREATEST(v_net_vat, 0.0);
    v_remaining_balance := GREATEST(v_net_payable - v_total_paid, 0.0);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Payment recorded successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'statement_id', v_id,
            'payment_id', new_payment_id,
            'payment_name', v_payment_name,
            'amount_paid', v_amount,
            'total_paid', v_total_paid,
            'remaining_balance', v_remaining_balance,
            'net_vat', v_net_vat,
            'net_payable_vat', v_net_payable,
            'status', CASE WHEN v_rec.state_code = 'paid' THEN 'submitted' ELSE v_rec.state_code END
        )
    );
END;
$BODY$;


-- 5.1 Create VAT Adjustment Stored Procedure
DROP PROCEDURE IF EXISTS public.create_vat_adjustment;
CREATE OR REPLACE PROCEDURE public.create_vat_adjustment(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_amount FLOAT := (local_result->>'amount')::FLOAT;
    v_type VARCHAR := LOWER(TRIM(COALESCE(local_result->>'type', '')));
    v_reference TEXT := TRIM(COALESCE(local_result->>'reference', ''));
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_date DATE := COALESCE((local_result->>'date')::DATE, CURRENT_DATE);
    v_adjustment_ledger_type_id INT;
    v_rec RECORD;
    new_ledger_id INT;
    v_debit_amt FLOAT := 0.0;
    v_credit_amt FLOAT := 0.0;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    -- Fetch Statement record
    SELECT vs.id, vs.industry_id, vs.state_id,
           LOWER(TRIM(COALESCE(sm.code, sm.name, ''))) AS state_code
    INTO v_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id = v_id
      AND (v_industry_id IS NULL OR vs.industry_id = v_industry_id)
    FOR UPDATE OF vs;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    -- State validations: "dont let anythree xcreate record when statment is submitted"
    IF v_rec.state_code IN ('submitted', 'paid') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Records cannot be created for a statement that is already submitted.'
        );
        RETURN;
    END IF;

    IF v_rec.state_code = 'cancelled' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Cannot create adjustment for a cancelled statement.'
        );
        RETURN;
    END IF;

    -- Amount check
    IF v_amount IS NULL OR v_amount <= 0 THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Adjustment amount must be greater than 0.'
        );
        RETURN;
    END IF;

    -- Type check
    IF v_type NOT IN ('credit', 'debit') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Adjustment type must be either "credit" or "debit".'
        );
        RETURN;
    END IF;

    -- Resolve 'adjustment' in ledger_types
    SELECT id INTO v_adjustment_ledger_type_id
    FROM ledger_types
    WHERE LOWER(TRIM(code)) = 'adjustment' OR LOWER(TRIM(name)) = 'adjustment'
    LIMIT 1;

    IF v_adjustment_ledger_type_id IS NULL THEN
        INSERT INTO ledger_types (code, name) VALUES ('adjustment', 'Adjustment') RETURNING id INTO v_adjustment_ledger_type_id;
    END IF;

    IF v_type = 'debit' THEN
        v_debit_amt := v_amount;
        v_credit_amt := 0.0;
    ELSE
        v_debit_amt := 0.0;
        v_credit_amt := v_amount;
    END IF;

    IF v_reference = '' THEN
        v_reference := 'VAT Adjustment';
    END IF;

    -- Insert into vat_ledger
    INSERT INTO vat_ledger (
        statement_id,
        industry_id,
        ledger_type_id,
        date,
        debit,
        credit,
        balance,
        reference,
        remarks
    ) VALUES (
        v_id,
        v_rec.industry_id,
        v_adjustment_ledger_type_id,
        v_date,
        v_debit_amt,
        v_credit_amt,
        0.0,
        v_reference,
        v_remarks
    ) RETURNING id INTO new_ledger_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT adjustment created successfully.',
        'data', jsonb_build_object(
            'id', new_ledger_id,
            'statement_id', v_id,
            'ledger_id', new_ledger_id,
            'type', v_type,
            'amount', v_amount,
            'date', v_date,
            'reference', v_reference,
            'remarks', v_remarks
        )
    );
END;
$BODY$;


-- 5.2 Create VAT Refund Stored Procedure (Delegated to unified tax_statement.sql)
-- Note: public.create_vat_refund is managed solely by tax_statement.sql to support unified VAT & GST 2-move adjustments.


-- 6. Reset VAT Statement To Draft Stored Procedure
DROP PROCEDURE IF EXISTS public.reset_vat_statement_to_draft;
CREATE OR REPLACE PROCEDURE public.reset_vat_statement_to_draft(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_draft_state_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_draft_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'draft' OR LOWER(TRIM(name)) = 'draft' LIMIT 1;

    SELECT id, industry_id, state_id
    INTO v_rec
    FROM vat_statement
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    UPDATE vat_statement
    SET state_id = v_draft_state_id,
        file_date = NULL,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement reset to Draft successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'industry_id', v_rec.industry_id,
            'status', 'draft'
        )
    );
END;
$BODY$;


-- 7. Cancel VAT Statement Stored Procedure (Unlinks Ledger Entries & Moves)
DROP PROCEDURE IF EXISTS public.cancel_vat_statement;
CREATE OR REPLACE PROCEDURE public.cancel_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_remarks TEXT := TRIM(COALESCE(local_result->>'remarks', local_result->>'notes', ''));
    v_cancelled_state_id INT;
    v_rec RECORD;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_cancelled_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' LIMIT 1;
    IF v_cancelled_state_id IS NULL THEN
        v_cancelled_state_id := 5;
    END IF;

    SELECT id, industry_id, state_id
    INTO v_rec
    FROM vat_statement
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id)
    FOR UPDATE;

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement not found.');
        RETURN;
    END IF;

    UPDATE vat_statement
    SET state_id = v_cancelled_state_id,
        remarks = CASE WHEN v_remarks <> '' THEN v_remarks ELSE remarks END
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    -- Unlink assigned entries so they can be filed in another statement
    UPDATE vat_ledger SET statement_id = NULL WHERE statement_id = v_id;
    UPDATE account_move SET statement_id = NULL WHERE statement_id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT Statement cancelled successfully.',
        'data', jsonb_build_object(
            'id', v_id,
            'industry_id', v_rec.industry_id,
            'status', 'cancelled'
        )
    );
END;
$BODY$;


-- 8. Get VAT Statement List Stored Procedure
DROP PROCEDURE IF EXISTS public.get_vat_statement_list;
CREATE OR REPLACE PROCEDURE public.get_vat_statement_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
BEGIN
    CALL public.get_statement_list(result);
END;
$BODY$;


-- 9. Get VAT Statement Form Stored Procedure (All fields calculated live, never stored)
DROP PROCEDURE IF EXISTS public.get_vat_statement_form;
CREATE OR REPLACE PROCEDURE public.get_vat_statement_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_rec RECORD;
    v_output_vat FLOAT := 0.0;
    v_input_vat FLOAT := 0.0;
    v_adj_credit FLOAT := 0.0;
    v_adj_debit FLOAT := 0.0;
    v_tot_paid FLOAT := 0.0;
    v_prev_excess_credit FLOAT := 0.0;
    v_net_vat FLOAT := 0.0;
    v_net_payable_vat FLOAT := 0.0;
    v_excess_credit FLOAT := 0.0;
    v_tax_credit FLOAT := 0.0;
    v_final_position FLOAT := 0.0;
    v_remaining_balance FLOAT := 0.0;
    v_status VARCHAR := 'draft';
    v_cancelled_state_id INT;
    v_prior_rec RECORD;
    v_prior_net FLOAT := 0.0;
    v_prior_closing FLOAT := 0.0;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'ID is required.');
        RETURN;
    END IF;

    SELECT id INTO v_cancelled_state_id FROM vat_statement_state_master WHERE LOWER(TRIM(code)) = 'cancelled' OR LOWER(TRIM(name)) = 'cancelled' LIMIT 1;

    SELECT
        vs.id,
        vs.name,
        vs.industry_id,
        vs.from_date,
        vs.to_date,
        vs.file_date,
        vs.reference,
        vs.remarks,
        COALESCE(sm.code, 'draft') AS status,
        sm.name AS state_name
    INTO v_rec
    FROM vat_statement vs
    LEFT JOIN vat_statement_state_master sm ON sm.id = vs.state_id
    WHERE vs.id = v_id
      AND (v_industry_id IS NULL OR vs.industry_id = v_industry_id);

    IF v_rec.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT statement not found.');
        RETURN;
    END IF;

    -- If Draft state, auto-link unfiled entries up to period end
    IF LOWER(TRIM(COALESCE(v_rec.status, 'draft'))) = 'draft' THEN
        -- Auto-link any unfiled vat_ledger entries up to to_date that don't have statement_id
        UPDATE vat_ledger
        SET statement_id = v_id
        WHERE industry_id = v_rec.industry_id
          AND date <= v_rec.to_date
          AND statement_id IS NULL;

        -- Auto-link related moves
        UPDATE account_move
        SET statement_id = v_id
        WHERE (
            id IN (
                SELECT DISTINCT move_id
                FROM vat_ledger
                WHERE statement_id = v_id AND move_id IS NOT NULL
            )
            OR (
                industry_id = v_rec.industry_id
                AND move_date <= v_rec.to_date
                AND statement_id IS NULL
            )
        );
    END IF;

    -- LIVE RECALCULATE FROM vat_ledger FOR ALL STATES (NEVER STORED IN TABLE)
    SELECT
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'sale' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'purchase' THEN vl.debit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.credit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'adjustment' THEN vl.debit ELSE 0.0 END), 0.0),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(lt.code)) = 'payment' THEN vl.debit ELSE 0.0 END), 0.0)
    INTO v_output_vat, v_input_vat, v_adj_credit, v_adj_debit, v_tot_paid
    FROM vat_ledger vl
    LEFT JOIN ledger_types lt ON lt.id = vl.ledger_type_id
    WHERE vl.statement_id = v_id;

    -- Calculate rolling excess credit from prior statements live from vat_ledger
    v_prev_excess_credit := 0.0;
    IF v_rec.from_date IS NOT NULL THEN
        FOR v_prior_rec IN (
            SELECT vs.id, vs.to_date
            FROM vat_statement vs
            WHERE vs.industry_id = v_rec.industry_id
              AND vs.to_date < v_rec.from_date
              AND (v_cancelled_state_id IS NULL OR vs.state_id <> v_cancelled_state_id)
              AND vs.id <> v_id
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

    -- Operational Net VAT (Sales - Purchases)
    v_net_vat := v_output_vat - v_input_vat;

    -- Tax Credit card = previous carried forward credit + current net adjustments
    v_tax_credit := GREATEST(v_prev_excess_credit + (v_adj_credit - v_adj_debit), 0.0);

    -- Final position and net payable
    v_final_position := (v_output_vat - v_input_vat) + (v_adj_credit - v_adj_debit) - v_prev_excess_credit;
    v_net_payable_vat := GREATEST(v_final_position, 0.0);
    v_excess_credit := GREATEST(-v_final_position, 0.0);
    v_remaining_balance := GREATEST(v_net_payable_vat - v_tot_paid, 0.0);
    v_status := COALESCE(v_rec.state_name, 'Draft');

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'id', v_rec.id,
            'name', v_rec.name,
            'industry_id', v_rec.industry_id,
            'from_date', v_rec.from_date,
            'to_date', v_rec.to_date,
            'file_date', v_rec.file_date,
            'output_vat', v_output_vat,
            'input_vat', v_input_vat,
            'adjustment_credit', v_adj_credit,
            'adjustment_debit', v_adj_debit,
            'net_vat', v_net_vat,
            'prev_excess_credit', v_prev_excess_credit,
            'net_payable_vat', v_net_payable_vat,
            'excess_credit', v_tax_credit,
            'tax_credit', v_tax_credit,
            'total_paid', v_tot_paid,
            'remaining_balance', v_remaining_balance,
            'reference', v_rec.reference,
            'remarks', v_rec.remarks,
            'status', v_status
        )
    );
END;
$BODY$;


-- 10. Delete VAT Statement Stored Procedure (Unlinks Ledger Entries & Moves)
DROP PROCEDURE IF EXISTS public.delete_vat_statement;
CREATE OR REPLACE PROCEDURE public.delete_vat_statement(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE((local_result->>'statement_id')::INT, (local_result->>'rec_id')::INT, (local_result->>'id')::INT);
    v_industry_id INT := (local_result->>'industry_id')::INT;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'ID is required.');
        RETURN;
    END IF;

    -- Unlink assigned entries
    UPDATE vat_ledger
    SET statement_id = NULL
    WHERE statement_id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    UPDATE account_move
    SET statement_id = NULL
    WHERE statement_id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    DELETE FROM vat_statement
    WHERE id = v_id
      AND (v_industry_id IS NULL OR industry_id = v_industry_id);

    IF FOUND THEN
        result := jsonb_build_object('code', 0, 'status', true, 'message', 'VAT Statement deleted successfully.');
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT Statement record not found.');
    END IF;
END;
$BODY$;


-- 11. Get VAT Settings Stored Procedure
DROP PROCEDURE IF EXISTS public.get_vat_settings;
CREATE OR REPLACE PROCEDURE public.get_vat_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_rec RECORD;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    SELECT
        fs.id AS industry_id,
        fs.vat_start_date,
        fs.vat_payment_partner_id,
        mu.name AS vat_payment_partner_name,
        COALESCE(fs.vat_period_type, 'monthly') AS vat_period_type,
        COALESCE(fs.vat_filing_deadline_days, 20) AS vat_filing_deadline_days
    INTO v_rec
    FROM industry fs
    LEFT JOIN mobile_users mu ON mu.id = fs.vat_payment_partner_id
    WHERE fs.id = v_industry_id;

    IF v_rec.industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station record not found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'industry_id', v_rec.industry_id,
            'vat_start_date', v_rec.vat_start_date,
            'vat_payment_partner_id', v_rec.vat_payment_partner_id,
            'vat_payment_partner_name', v_rec.vat_payment_partner_name,
            'vat_period_type', v_rec.vat_period_type,
            'vat_filing_deadline_days', v_rec.vat_filing_deadline_days
        )
    );
END;
$BODY$;


-- 12. Update VAT Settings Stored Procedure
DROP PROCEDURE IF EXISTS public.update_vat_settings;
CREATE OR REPLACE PROCEDURE public.update_vat_settings(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_vat_start_date DATE := (local_result->>'vat_start_date')::DATE;
    v_vat_partner_id INT := (local_result->>'vat_payment_partner_id')::INT;
    v_vat_period_type VARCHAR := NULLIF(TRIM(LOWER(local_result->>'vat_period_type')), '');
    v_deadline_days INT := (local_result->>'vat_filing_deadline_days')::INT;
BEGIN
    IF v_industry_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Industry ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM industry WHERE id = v_industry_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station not found.');
        RETURN;
    END IF;

    IF v_vat_partner_id IS NOT NULL AND v_vat_partner_id > 0 THEN
        IF NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_vat_partner_id) THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected VAT payment partner not found in mobile_users.');
            RETURN;
        END IF;
    END IF;

    IF v_vat_period_type IS NOT NULL AND v_vat_period_type NOT IN ('monthly', 'quarterly') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'VAT period type must be either monthly or quarterly.');
        RETURN;
    END IF;

    UPDATE industry
    SET vat_start_date = CASE WHEN (local_result->>'vat_start_date') IS NOT NULL THEN v_vat_start_date ELSE vat_start_date END,
        vat_payment_partner_id = CASE
            WHEN v_vat_partner_id = 0 THEN NULL
            WHEN v_vat_partner_id IS NOT NULL THEN v_vat_partner_id
            ELSE vat_payment_partner_id
        END,
        vat_period_type = CASE WHEN v_vat_period_type IS NOT NULL THEN v_vat_period_type ELSE vat_period_type END,
        vat_filing_deadline_days = CASE WHEN v_deadline_days IS NOT NULL THEN v_deadline_days ELSE vat_filing_deadline_days END
    WHERE id = v_industry_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'VAT settings updated successfully.',
        'data', jsonb_build_object(
            'industry_id', v_industry_id,
            'vat_start_date', v_vat_start_date,
            'vat_payment_partner_id', v_vat_partner_id,
            'vat_period_type', v_vat_period_type,
            'vat_filing_deadline_days', v_deadline_days
        )
    );
END;
$BODY$;
