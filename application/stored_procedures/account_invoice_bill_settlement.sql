-- Invoice <-> Vendor Bill net-off settlement APIs.

DROP PROCEDURE IF EXISTS public.get_invoice_bill_settlement_options(JSON);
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


DROP PROCEDURE IF EXISTS public.settle_invoice_bill_netoff(JSON);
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

-- Unreconcile only the Netting-off allocations belonging to the selected leg(s).
-- A selection identifies allocation endpoints; it must not expand into the whole
-- connected reconciliation graph, because Invoice/Bill payment allocations and
-- other Netting-off entries have to stay reconciled.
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
