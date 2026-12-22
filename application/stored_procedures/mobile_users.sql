
CREATE INDEX IF NOT EXISTS idx_account_move_industry_id ON public.account_move (industry_id);
CREATE INDEX IF NOT EXISTS idx_account_move_line_move_id ON public.account_move_line (move_id);


DROP PROCEDURE IF EXISTS public.admn_check_login_token_expiry;
CREATE OR REPLACE PROCEDURE public.admn_check_login_token_expiry(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	user_token varchar = (local_result ->> 'login_token')::varchar;
	logintime TIMESTAMP = (local_result ->> 'time')::TIMESTAMP;
	stored_token varchar;
	stored_exp_time TIMESTAMP;
	cid INT;
	msg varchar;
BEGIN
	SELECT lt.token, lt.expired_at, mu.id
    INTO stored_token, stored_exp_time, cid
    FROM login_token lt
    INNER JOIN mobile_users mu ON lt.mobile_users_id = mu.id
    INNER JOIN user_type ut ON mu.type_id = ut.id
    WHERE lt.token = user_token AND LOWER(ut.name) = 'admin' AND mu.is_active IS TRUE
    ORDER BY lt.id DESC LIMIT 1;

	IF stored_token IS NULL OR cid IS NULL THEN
		msg = 'User Not Found.';
	ELSE
		IF stored_exp_time > logintime THEN

            SELECT JSON_BUILD_OBJECT('user_id',mu.id,
            'industry_id',mu.industry_id,
            'role',ur.name,
            'admin_manage_users',ur.admin_manage_users,
            'admin_manage_roles',ur.admin_manage_roles,
            'admin_manage_master_data',ur.admin_manage_master_data,
            'admin_manage_subscription',ur.admin_manage_subscription,
            'admin_manage_settings',ur.admin_manage_settings)INTO result
            FROM mobile_users mu
            INNER JOIN user_role ur ON mu.user_role_id = ur.id
            WHERE mu.id = cid LIMIT 1;

		ELSE
			msg = 'Token Has Been Expired.';
		END IF;
	END IF;

	IF msg IS NOT NULL THEN
		result = JSON_BUILD_OBJECT('message', msg);
	END IF;
END;
$BODY$;

-- Outstanding overdue invoices for one Partner Ledger partner.
DROP PROCEDURE IF EXISTS public.get_client_overdue_statement(JSONB);
DROP PROCEDURE IF EXISTS public.get_client_overdue_statement(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_overdue_statement(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT;
    v_partner_id INT;
    v_requested_station_id INT;
    v_station_id INT;
    v_station_name VARCHAR;
    v_partner_name VARCHAR;
    v_partner_street VARCHAR;
    v_partner_city_name VARCHAR;
    v_partner_state_name VARCHAR;
    v_partner_country_name VARCHAR;
    v_start_date DATE;
    v_end_date DATE;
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
    IF COALESCE(local_result->>'user_id', '') !~ '^[1-9][0-9]*$'
       OR COALESCE(local_result->>'partner_id', '') !~ '^[1-9][0-9]*$'
       OR (local_result ? 'industry_id' AND COALESCE(local_result->>'industry_id', '') !~ '^[1-9][0-9]*$') THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'A valid user_id, partner_id and industry_id are required.');
        RETURN;
    END IF;
    BEGIN
        v_user_id := (local_result->>'user_id')::INT;
        v_partner_id := (local_result->>'partner_id')::INT;
        v_requested_station_id := NULLIF(local_result->>'industry_id', '')::INT;
    EXCEPTION WHEN numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Invalid user_id or partner_id.');
        RETURN;
    END;

    SELECT partner.industry_id,
           station.name,
           partner.name,
           partner.street,
           city_master.name,
           state_master.name,
           country_master.name
    INTO v_station_id,
         v_station_name,
         v_partner_name,
         v_partner_street,
         v_partner_city_name,
         v_partner_state_name,
         v_partner_country_name
    FROM mobile_users partner
    LEFT JOIN industry station ON station.id = partner.industry_id
    LEFT JOIN city_master city_master ON city_master.id = partner.city_id
    LEFT JOIN state_master state_master ON state_master.id = partner.state_id
    LEFT JOIN country_master country_master ON country_master.id = partner.country_id
    WHERE partner.id = v_partner_id
      AND (COALESCE(partner.is_fuel_customer, FALSE) OR COALESCE(partner.is_fuel_vendor, FALSE));

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Partner was not found or is not assigned to a Industry.');
        RETURN;
    END IF;

    IF v_requested_station_id IS NOT NULL THEN
        -- The selected station must be the partner's primary station or an assigned relation.
        IF NOT EXISTS (
            SELECT 1
            FROM mobile_users partner
            WHERE partner.id = v_partner_id
              AND (
                  partner.industry_id = v_requested_station_id
                  OR EXISTS (
                      SELECT 1 FROM mobile_users_industry_rel rel
                      WHERE rel.mobile_user_id = partner.id
                        AND rel.industry_id = v_requested_station_id
                  )
              )
        ) THEN
            result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Partner does not belong to the selected Industry.');
            RETURN;
        END IF;

        v_station_id := v_requested_station_id;
        SELECT station.name INTO v_station_name
        FROM industry station
        WHERE station.id = v_station_id;
    ELSIF v_station_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Partner was not found or is not assigned to a Industry.');
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM industry fs JOIN mobile_users caller ON caller.id = v_user_id
        WHERE fs.id = v_station_id AND (
            caller.industry_id = fs.id OR EXISTS (
                SELECT 1 FROM mobile_users_industry_rel rel
                WHERE rel.mobile_user_id = caller.id AND rel.industry_id = fs.id
            )
        )
    ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Partner does not belong to a Industry assigned to this user.');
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
          AND payment.industry_id = v_station_id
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

    -- Outstanding vendor bills eligible for netting-off against this partner's
    -- overdue invoices. The remaining amount is the Payable journal-item
    -- residual used by settle_invoice_bill_netoff, so partially paid and
    -- partially reconciled bills are supported without duplicating accounting.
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
          AND bill.industry_id = v_station_id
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

    -- Overdue documents combine two non-overlapping accounting sources:
    -- Customer Invoices (including Debit Invoices, which are ordinary Customer
    -- Invoices in this structure) and manually created Direct Journal Entries.
    -- Their account_move_type can never overlap, so a document is not counted
    -- once as an Invoice and again through a generated Journal Entry.
    WITH overdue_documents AS (
        SELECT
            invoice.id,
            invoice.name,
            invoice.ref AS reference,
            invoice.mobile_user_id AS partner_id,
            partner.name AS partner_name,
            invoice.industry_id,
            station.name AS industry_name,
            invoice.move_date AS invoice_date,
            invoice.due_date,
            totals.amount_total,
            residual.outstanding_amount,
            'customer_invoice' AS document_type
        FROM account_move invoice
        JOIN account_move_type move_type ON move_type.id = invoice.type_id
        JOIN account_move_state move_state ON move_state.id = invoice.state_id
        JOIN mobile_users partner ON partner.id = invoice.mobile_user_id
        LEFT JOIN industry station ON station.id = invoice.industry_id
        JOIN LATERAL (
            SELECT COALESCE(SUM(COALESCE(line.subtotal, 0)), 0)::NUMERIC AS amount_total
            FROM account_move_line line
            WHERE line.move_id = invoice.id
              AND COALESCE(line.exclude_from_invoice_tab, FALSE) = FALSE
        ) totals ON TRUE
        JOIN LATERAL (
            -- The invoice residual is the current receivable journal-item
            -- residual, so payments, Direct Journal Entries, netting-off and
            -- unreconciliation are all reflected without a second calculation.
            SELECT COALESCE(SUM(public.get_account_move_line_residual(line.id)), 0)::NUMERIC AS outstanding_amount
            FROM account_move_line line
            WHERE line.move_id = invoice.id
              AND LOWER(TRIM(COALESCE(line.line_type, ''))) = 'receivable'
              AND COALESCE(line.debit, 0) > COALESCE(line.credit, 0)
        ) residual ON TRUE
        WHERE invoice.mobile_user_id = v_partner_id
          AND invoice.industry_id = v_station_id
          AND invoice.due_date < CURRENT_DATE
        --   AND (v_start_date IS NULL OR invoice.move_date BETWEEN v_start_date AND v_end_date)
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
            entry.industry_id,
            station.name AS industry_name,
            entry.move_date AS invoice_date,
            entry_totals.due_date,
            entry_totals.amount_total,
            entry_totals.outstanding_amount,
            'direct_journal_entry' AS document_type
        FROM account_move entry
        JOIN account_move_type entry_type ON entry_type.id = entry.type_id
        JOIN account_move_state entry_state ON entry_state.id = entry.state_id
        LEFT JOIN industry station ON station.id = entry.industry_id
        JOIN LATERAL (
            -- Only the selected customer's Receivable journal items are used,
            -- not the whole entry debit/credit total. Debit residual is
            -- positive, Credit residual is negative, and the current residual
            -- already reflects partial and full reconciliation.
            SELECT
                -- Only a real Journal Item Due Date is reported. A Direct
                -- Journal Entry without one keeps its empty Due Date instead
                -- of inheriting the accounting date.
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
              -- condition. Entries without one are overdue from their
              -- accounting date, so a same-day Direct Journal Entry is
              -- included while a future-dated one is still excluded.
              AND (
                  (line.date_maturity IS NOT NULL AND line.date_maturity < CURRENT_DATE)
                  OR (line.date_maturity IS NULL AND entry.move_date <= CURRENT_DATE)
              )
        ) entry_totals ON TRUE
        WHERE entry.industry_id = v_station_id
          AND (LOWER(TRIM(COALESCE(entry_type.code, ''))) = 'entry'
               OR LOWER(TRIM(COALESCE(entry_type.name, ''))) = 'entry')
          AND (LOWER(TRIM(COALESCE(entry_state.code, ''))) IN ('posted', 'confirmed')
               OR LOWER(TRIM(COALESCE(entry_state.name, ''))) IN ('posted', 'confirmed'))
          -- Manual Direct Journal Entry identification mirrors the existing
          -- Journal Entry reconciliation list and Partner Ledger predicates.
          -- The popup-only is_client_manual_reconciliation_entry() helper is not
          -- used because it also rejects entries already reconciled with an
          -- Invoice/Bill, which this report must keep visible while residual
          -- amounts remain.
          -- Exclude payment and internal-transfer origins.
          AND NOT EXISTS (SELECT 1 FROM account_payment payment WHERE payment.move_id = entry.id)
          AND entry.from_payment_type_id IS NULL
          AND entry.to_payment_type_id IS NULL
          -- Exclude tax/VAT statement origins and reversals.
          AND entry.tax_statement_id IS NULL
          AND entry.statement_id IS NULL
          AND entry.reversed_entry_id IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM account_move_line tax_line
              WHERE tax_line.move_id = entry.id AND tax_line.tax_statement_id IS NOT NULL
          )
          -- Exclude operational/document source relationships.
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
              -- Netting-off Journal Entries reconcile to both an Invoice and a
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
            entry.industry_id = v_station_id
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
        'industry_id', v_station_id,
        'industry_name', v_station_name,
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



DROP PROCEDURE IF EXISTS public.check_login_token_expiry;
CREATE OR REPLACE PROCEDURE public.check_login_token_expiry(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	user_token varchar = (local_result ->> 'login_token')::varchar;
	logintime TIMESTAMP = (local_result ->> 'time')::TIMESTAMP;
	stored_token varchar;
	stored_exp_time TIMESTAMP;
	cid INT;
	msg varchar;
    fsid INT;
    type_name VARCHAR;
    sub_id INT;
    sub_end_date DATE;
    sub_status INT;
    fallback_fsid INT;
    is_sub_valid BOOLEAN := FALSE;
BEGIN
	SELECT lt.token, lt.expired_at, mu.id, mu.industry_id, ut.name
    INTO stored_token, stored_exp_time, cid, fsid, type_name
    FROM login_token lt
    INNER JOIN mobile_users mu ON lt.mobile_users_id = mu.id
    INNER JOIN user_type ut ON mu.type_id = ut.id
    WHERE lt.token = user_token
    ORDER BY lt.id DESC LIMIT 1;

	IF stored_token IS NULL OR cid IS NULL THEN
		msg = 'User Not Found.';
	ELSE
        -- Admin users bypass subscription check completely
        IF LOWER(COALESCE(type_name, '')) = 'admin' THEN
            is_sub_valid := TRUE;
        ELSE
            SELECT id INTO sub_status FROM subscriptions_status_master WHERE LOWER(TRIM(name)) IN ('active', 'live') ORDER BY CASE WHEN LOWER(TRIM(name)) = 'active' THEN 1 ELSE 2 END LIMIT 1;

            sub_id := NULL;
            sub_end_date := NULL;

            IF fsid IS NOT NULL THEN
                SELECT id, end_date INTO sub_id, sub_end_date
                FROM subscriptions
                WHERE industry_id = fsid AND status_id = sub_status
                ORDER BY id DESC LIMIT 1;
            END IF;

            IF sub_id IS NOT NULL AND sub_end_date > logintime::DATE THEN
                is_sub_valid := TRUE;
            ELSE
                -- Fallback: Check if user has access to any other fuel station with a live, non-expired subscription
                SELECT rel.industry_id INTO fallback_fsid
                FROM mobile_users_industry_rel rel
                JOIN subscriptions s ON s.industry_id = rel.industry_id
                WHERE rel.mobile_user_id = cid
                  AND s.status_id = sub_status
                  AND s.end_date > logintime::DATE
                ORDER BY rel.id ASC
                LIMIT 1;

                IF fallback_fsid IS NOT NULL THEN
                    -- Auto-switch user's selected fuel station to the fallback active station (without audit log)
                    PERFORM set_config('app.audit_skip', 'true', true);
                    UPDATE mobile_users SET industry_id = fallback_fsid WHERE id = cid;
                    PERFORM set_config('app.audit_skip', 'false', true);
                    fsid := fallback_fsid;
                    is_sub_valid := TRUE;
                ELSE
                    IF sub_id IS NOT NULL THEN
                        msg = 'Subscription has been expired.';
                    ELSE
                        msg = 'Subscription not found with your industry.';
                    END IF;
                    is_sub_valid := FALSE;
                END IF;
            END IF;
        END IF;

        IF is_sub_valid THEN
            IF stored_exp_time > logintime THEN
                SELECT (
                    JSONB_BUILD_OBJECT(
                        'user_id', mu.id,
                        'industry_id', mu.industry_id,
                        'branch_id', COALESCE(
                            (SELECT ib.id FROM industry_branch ib
                             WHERE ib.id = mu.selected_branch_id
                               AND ib.industry_id = mu.industry_id
                               AND COALESCE(ib.is_deleted, FALSE) = FALSE
                               AND COALESCE(ib.active, TRUE) = TRUE
                             LIMIT 1),
                            (SELECT ib.id FROM industry_branch ib
                             WHERE ib.industry_id = mu.industry_id
                               AND COALESCE(ib.is_deleted, FALSE) = FALSE
                               AND COALESCE(ib.active, TRUE) = TRUE
                             ORDER BY COALESCE(ib.is_default, FALSE) DESC, ib.id ASC
                             LIMIT 1)
                        ),
                        'role', COALESCE(ur_rel.name, ur_mu.name, ''),
                        'is_super_user', CASE WHEN LOWER(type_name) = 'admin' THEN TRUE ELSE FALSE END,
                        'client_manage_layout', COALESCE(ur_rel.client_manage_layout, ur_mu.client_manage_layout, FALSE),
                        'client_view_layout', COALESCE(ur_rel.client_view_layout, ur_mu.client_view_layout, FALSE),
                        'client_view_positional_layout', COALESCE(ur_rel.client_view_positional_layout, ur_mu.client_view_positional_layout, FALSE),
                        'client_view_own_shift', COALESCE(ur_rel.client_view_own_shift, ur_mu.client_view_own_shift, FALSE),
                        'client_view_all_shift', COALESCE(ur_rel.client_view_all_shift, ur_mu.client_view_all_shift, FALSE),
                        'client_manage_shift', COALESCE(ur_rel.client_manage_shift, ur_mu.client_manage_shift, FALSE),
                        'client_view_shift_overview', COALESCE(ur_rel.client_view_shift_overview, ur_mu.client_view_shift_overview, FALSE),
                        'client_create_non_revenue_fueling', COALESCE(ur_rel.client_create_non_revenue_fueling, ur_mu.client_create_non_revenue_fueling, FALSE),
                        'client_view_own_non_revenue_fueling', COALESCE(ur_rel.client_view_own_non_revenue_fueling, ur_mu.client_view_own_non_revenue_fueling, FALSE),
                        'client_view_all_non_revenue_fueling', COALESCE(ur_rel.client_view_all_non_revenue_fueling, ur_mu.client_view_all_non_revenue_fueling, FALSE),
                        'client_manage_non_revenue_fueling', COALESCE(ur_rel.client_manage_non_revenue_fueling, ur_mu.client_manage_non_revenue_fueling, FALSE),
                        'client_create_debit_invoice', COALESCE(ur_rel.client_create_debit_invoice, ur_mu.client_create_debit_invoice, FALSE),
                        'client_view_own_debit_invoice', COALESCE(ur_rel.client_view_own_debit_invoice, ur_mu.client_view_own_debit_invoice, FALSE),
                        'client_view_all_debit_invoice', COALESCE(ur_rel.client_view_all_debit_invoice, ur_mu.client_view_all_debit_invoice, FALSE),
                        'client_manage_debit_invoice', COALESCE(ur_rel.client_manage_debit_invoice, ur_mu.client_manage_debit_invoice, FALSE)
                    ) || JSONB_BUILD_OBJECT(
                        'client_view_products', COALESCE(ur_rel.client_view_products, ur_mu.client_view_products, FALSE),
                        'client_manage_products', COALESCE(ur_rel.client_manage_products, ur_mu.client_manage_products, FALSE),
                        'client_view_configuration', COALESCE(ur_rel.client_view_configuration, ur_mu.client_view_configuration, FALSE),
                        'client_manage_configuration', COALESCE(ur_rel.client_manage_configuration, ur_mu.client_manage_configuration, FALSE),
                        'client_view_branches', COALESCE(ur_rel.client_view_branches, ur_mu.client_view_branches, FALSE),
                        'client_manage_branches', COALESCE(ur_rel.client_manage_branches, ur_mu.client_manage_branches, FALSE),
                        'client_manage_operation', COALESCE(ur_rel.client_manage_operation, ur_mu.client_manage_operation, FALSE),
                        'client_view_fuel_prices', COALESCE(ur_rel.client_view_fuel_prices, ur_mu.client_view_fuel_prices, FALSE),
                        'client_manage_fuel_prices', COALESCE(ur_rel.client_manage_fuel_prices, ur_mu.client_manage_fuel_prices, FALSE),
                        'client_view_nozzle_reading', COALESCE(ur_rel.client_view_nozzle_reading, ur_mu.client_view_nozzle_reading, FALSE),
                        'client_view_tank_operation', COALESCE(ur_rel.client_view_tank_operation, ur_mu.client_view_tank_operation, FALSE),
                        'client_manage_tank_operation', COALESCE(ur_rel.client_manage_tank_operation, ur_mu.client_manage_tank_operation, FALSE),
                        'client_create_transaction', COALESCE(ur_rel.client_create_transaction, ur_mu.client_create_transaction, FALSE),
                        'client_view_own_transaction', COALESCE(ur_rel.client_view_own_transaction, ur_mu.client_view_own_transaction, FALSE),
                        'client_view_all_transaction', COALESCE(ur_rel.client_view_all_transaction, ur_mu.client_view_all_transaction, FALSE),
                        'client_manage_transaction', COALESCE(ur_rel.client_manage_transaction, ur_mu.client_manage_transaction, FALSE),
                        'client_create_product_sale', COALESCE(ur_rel.client_create_product_sale, ur_mu.client_create_product_sale, FALSE),
                        'client_view_own_product_sale', COALESCE(ur_rel.client_view_own_product_sale, ur_mu.client_view_own_product_sale, FALSE),
                        'client_view_all_product_sale', COALESCE(ur_rel.client_view_all_product_sale, ur_mu.client_view_all_product_sale, FALSE),
                        'client_manage_product_sale', COALESCE(ur_rel.client_manage_product_sale, ur_mu.client_manage_product_sale, FALSE),
                        'client_create_cash_handover', COALESCE(ur_rel.client_create_cash_handover, ur_mu.client_create_cash_handover, FALSE),
                        'client_view_own_cash_handover', COALESCE(ur_rel.client_view_own_cash_handover, ur_mu.client_view_own_cash_handover, FALSE),
                        'client_view_all_cash_handover', COALESCE(ur_rel.client_view_all_cash_handover, ur_mu.client_view_all_cash_handover, FALSE),
                        'client_manage_cash_handover', COALESCE(ur_rel.client_manage_cash_handover, ur_mu.client_manage_cash_handover, FALSE),
                        'client_view_nozzle_and_collection_summary', COALESCE(ur_rel.client_view_nozzle_and_collection_summary, ur_mu.client_view_nozzle_and_collection_summary, FALSE),
                        'client_manage_and_verify_transaction', COALESCE(ur_rel.client_manage_and_verify_transaction, ur_mu.client_manage_and_verify_transaction, FALSE),
                        'client_view_browsers', COALESCE(ur_rel.client_view_browsers, ur_mu.client_view_browsers, FALSE),
                        'client_manage_browsers', COALESCE(ur_rel.client_manage_browsers, ur_mu.client_manage_browsers, FALSE),
                        'client_view_users', COALESCE(ur_rel.client_view_users, ur_mu.client_view_users, FALSE),
                        'client_manage_users', COALESCE(ur_rel.client_manage_users, ur_mu.client_manage_users, FALSE),
                        'client_view_roles', COALESCE(ur_rel.client_view_roles, ur_mu.client_view_roles, FALSE),
                        'client_manage_roles', COALESCE(ur_rel.client_manage_roles, ur_mu.client_manage_roles, FALSE),
                        'client_view_customers', COALESCE(ur_rel.client_view_customers, ur_mu.client_view_customers, FALSE),
                        'client_manage_customers', COALESCE(ur_rel.client_manage_customers, ur_mu.client_manage_customers, FALSE),
                        'client_view_vendors', COALESCE(ur_rel.client_view_vendors, ur_mu.client_view_vendors, FALSE),
                        'client_manage_vendors', COALESCE(ur_rel.client_manage_vendors, ur_mu.client_manage_vendors, FALSE),
                        'client_view_fuel_types', COALESCE(ur_rel.client_view_fuel_types, ur_mu.client_view_fuel_types, FALSE),
                        'client_manage_fuel_types', COALESCE(ur_rel.client_manage_fuel_types, ur_mu.client_manage_fuel_types, FALSE),
                        'client_view_shift_types', COALESCE(ur_rel.client_view_shift_types, ur_mu.client_view_shift_types, FALSE),
                        'client_manage_shift_types', COALESCE(ur_rel.client_manage_shift_types, ur_mu.client_manage_shift_types, FALSE),
                        'client_view_payment_types', COALESCE(ur_rel.client_view_payment_types, ur_mu.client_view_payment_types, FALSE),
                        'client_manage_payment_types', COALESCE(ur_rel.client_manage_payment_types, ur_mu.client_manage_payment_types, FALSE),
                        'client_view_vehicle', COALESCE(ur_rel.client_view_vehicle, ur_mu.client_view_vehicle, FALSE),
                        'client_manage_vehicle', COALESCE(ur_rel.client_manage_vehicle, ur_mu.client_manage_vehicle, FALSE),
                        'client_view_browser_sale', COALESCE(ur_rel.client_view_browser_sale, ur_mu.client_view_browser_sale, FALSE),
                        'client_manage_browser_sale', COALESCE(ur_rel.client_manage_browser_sale, ur_mu.client_manage_browser_sale, FALSE)
                    ) || JSONB_BUILD_OBJECT(
                        'client_manage_invoices', COALESCE(ur_rel.client_manage_invoices, ur_mu.client_manage_invoices, FALSE),
                        'client_create_invoice', COALESCE(ur_rel.client_create_invoice, ur_mu.client_create_invoice, FALSE),
                        'client_view_all_invoices', COALESCE(ur_rel.client_view_all_invoices, ur_mu.client_view_all_invoices, FALSE),
                        'client_view_own_invoices', COALESCE(ur_rel.client_view_own_invoices, ur_mu.client_view_own_invoices, FALSE),
                        'client_manage_bills', COALESCE(ur_rel.client_manage_bills, ur_mu.client_manage_bills, FALSE),
                        'client_create_bill', COALESCE(ur_rel.client_create_bill, ur_mu.client_create_bill, FALSE),
                        'client_view_all_bills', COALESCE(ur_rel.client_view_all_bills, ur_mu.client_view_all_bills, FALSE),
                        'client_view_own_bills', COALESCE(ur_rel.client_view_own_bills, ur_mu.client_view_own_bills, FALSE),
                        'client_manage_payments', COALESCE(ur_rel.client_manage_payments, ur_mu.client_manage_payments, FALSE),
                        'client_create_payment', COALESCE(ur_rel.client_create_payment, ur_mu.client_create_payment, FALSE),
                        'client_view_payments', COALESCE(ur_rel.client_view_payments, ur_mu.client_view_payments, FALSE),
                        'client_create_browser_sale_invoice', COALESCE(ur_rel.client_create_browser_sale_invoice, ur_mu.client_create_browser_sale_invoice, FALSE),
                        'client_create_non_revenue_invoice', COALESCE(ur_rel.client_create_non_revenue_invoice, ur_mu.client_create_non_revenue_invoice, FALSE),
                        'client_manage_testing_transaction', COALESCE(ur_rel.client_manage_testing_transaction, ur_mu.client_manage_testing_transaction, FALSE),
                        'client_create_testing_transaction', COALESCE(ur_rel.client_create_testing_transaction, ur_mu.client_create_testing_transaction, FALSE),
                        'client_view_testing_transaction', COALESCE(ur_rel.client_view_testing_transaction, ur_mu.client_view_testing_transaction, FALSE),
                        'client_manage_self_use_transaction', COALESCE(ur_rel.client_manage_self_use_transaction, ur_mu.client_manage_self_use_transaction, FALSE),
                        'client_create_self_use_transaction', COALESCE(ur_rel.client_create_self_use_transaction, ur_mu.client_create_self_use_transaction, FALSE),
                        'client_view_self_use_transaction', COALESCE(ur_rel.client_view_self_use_transaction, ur_mu.client_view_self_use_transaction, FALSE),
                        'client_invite_to_chat', COALESCE(ur_rel.client_invite_to_chat, ur_mu.client_invite_to_chat, FALSE),
                        'client_can_chat', COALESCE(ur_rel.client_can_chat, ur_mu.client_can_chat, FALSE),
                        'client_create_load_browser', COALESCE(ur_rel.client_create_load_browser, ur_mu.client_create_load_browser, FALSE),
                        'client_view_own_load_browser', COALESCE(ur_rel.client_view_own_load_browser, ur_mu.client_view_own_load_browser, FALSE),
                        'client_view_all_load_browser', COALESCE(ur_rel.client_view_all_load_browser, ur_mu.client_view_all_load_browser, FALSE),
                        'client_manage_load_browser', COALESCE(ur_rel.client_manage_load_browser, ur_mu.client_manage_load_browser, FALSE),
                        'client_load_browser_must_be_shift_member', COALESCE(ur_rel.client_load_browser_must_be_shift_member, ur_mu.client_load_browser_must_be_shift_member, FALSE),
                        'client_transaction_must_be_shift_member', COALESCE(ur_rel.client_transaction_must_be_shift_member, ur_mu.client_transaction_must_be_shift_member, FALSE),
                        'client_non_revenue_must_be_shift_member', COALESCE(ur_rel.client_non_revenue_must_be_shift_member, ur_mu.client_non_revenue_must_be_shift_member, FALSE),
                        'client_testing_transaction_must_be_shift_member', COALESCE(ur_rel.client_testing_transaction_must_be_shift_member, ur_mu.client_testing_transaction_must_be_shift_member, FALSE),
                        'client_self_use_transaction_must_be_shift_member', COALESCE(ur_rel.client_self_use_transaction_must_be_shift_member, ur_mu.client_self_use_transaction_must_be_shift_member, FALSE),
                        'client_debit_invoice_must_be_shift_member', COALESCE(ur_rel.client_debit_invoice_must_be_shift_member, ur_mu.client_debit_invoice_must_be_shift_member, FALSE),
                        'client_product_sale_must_be_shift_member', COALESCE(ur_rel.client_product_sale_must_be_shift_member, ur_mu.client_product_sale_must_be_shift_member, FALSE),
                        'client_cash_handover_must_be_shift_member', COALESCE(ur_rel.client_cash_handover_must_be_shift_member, ur_mu.client_cash_handover_must_be_shift_member, FALSE),
                        'client_manage_vat_report', COALESCE(ur_rel.client_manage_vat_report, ur_mu.client_manage_vat_report, FALSE),
                        'client_manage_gst_report', COALESCE(ur_rel.client_manage_gst_report, ur_mu.client_manage_gst_report, FALSE),
                        'client_manage_partner_ledger', COALESCE(ur_rel.client_manage_partner_ledger, ur_mu.client_manage_partner_ledger, FALSE),
                        'client_manage_dssr_report', COALESCE(ur_rel.client_manage_dssr_report, ur_mu.client_manage_dssr_report, FALSE),
                        'client_manage_sales_register', COALESCE(ur_rel.client_manage_sales_register, ur_mu.client_manage_sales_register, FALSE)
                    )
                )::json INTO result
                FROM mobile_users mu
                LEFT JOIN mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id AND (fsid IS NULL OR rel.industry_id = fsid)
                LEFT JOIN user_role ur_rel ON rel.user_role_id = ur_rel.id
                LEFT JOIN user_role ur_mu ON mu.user_role_id = ur_mu.id
                WHERE mu.id = cid LIMIT 1;
            ELSE
                msg = 'Token Has Been Expired.';
            END IF;
        END IF;
	END IF;

	IF msg IS NOT NULL THEN
		result = JSON_BUILD_OBJECT('message', msg);
	END IF;
END;
$BODY$;



DROP PROCEDURE IF EXISTS public.login_user;
CREATE OR REPLACE PROCEDURE public.login_user(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    user_email VARCHAR := (local_result->>'email')::VARCHAR;
    user_id INT;
BEGIN

    SELECT mu.id
    INTO user_id
    FROM mobile_users mu
    WHERE LOWER(mu.email) = LOWER(user_email) AND mu.is_active IS TRUE
    LIMIT 1;

    IF user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('message','Authentication failed.');
        RETURN;
    END IF;

    SELECT JSON_BUILD_OBJECT(
                'user_id', mu.id,
                'name', mu.name,
                'email', mu.email,
                'password', mu.password,
                'two_factor_authentication', mu.two_factor_authentication,
                'type', ut.name,
                'role', ur.name
            ) INTO result
    FROM mobile_users mu
    LEFT JOIN user_role ur ON mu.user_role_id = ur.id
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE mu.id = user_id
    LIMIT 1;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.create_login_token;
CREATE OR REPLACE PROCEDURE public.create_login_token(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_token VARCHAR := (local_result->>'token')::VARCHAR;
    v_exp_date TIMESTAMP := (local_result->>'exp_date')::TIMESTAMP;
    v_user_id INT := (local_result->>'user_id')::INT;
BEGIN

    IF v_token IS NULL OR v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Token and user_id required.');
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM mobile_users WHERE is_active = true AND id = v_user_id) THEN

        INSERT INTO login_token (token, expired_at, mobile_users_id)
        VALUES (v_token, v_exp_date, v_user_id);

        SELECT JSON_BUILD_OBJECT(
                    'name', mu.name,
                    'email', mu.email,
                    'role', ur.name,
                    'id', mu.id
                ) INTO result
        FROM mobile_users mu
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        WHERE mu.id = v_user_id
        LIMIT 1;

    ELSE
		result := jsonb_build_object('message', 'Your account has been suspended. Please contact support for assistance.');
        RETURN;
	END IF;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_user_password;
CREATE OR REPLACE PROCEDURE public.update_user_password(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_password VARCHAR := (local_result->>'password')::VARCHAR;
    v_user_id INT := COALESCE(
        (local_result->>'user_id')::INT,
        (local_result->>'customer_id')::INT,
        (local_result->>'mobile_users_id')::INT
    );
BEGIN

    UPDATE mobile_users
    SET password = v_password
    WHERE id = v_user_id;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true);

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_customer_password;
CREATE OR REPLACE PROCEDURE public.update_customer_password(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_password VARCHAR := (local_result->>'password')::VARCHAR;
    v_user_id INT := COALESCE(
        (local_result->>'user_id')::INT,
        (local_result->>'customer_id')::INT,
        (local_result->>'mobile_users_id')::INT
    );
BEGIN

    UPDATE mobile_users
    SET password = v_password
    WHERE id = v_user_id;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true);

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.create_user;
CREATE OR REPLACE PROCEDURE public.create_user(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    fs_id INT := (local_result->>'industry_id')::INT;
    user_name VARCHAR := (local_result->>'name')::VARCHAR;
    user_email VARCHAR := (local_result->>'email')::varchar;
    mobile_num VARCHAR := (local_result->>'mobile_number')::VARCHAR;
    user_street VARCHAR := (local_result->>'street')::VARCHAR;
    user_city_id INT := COALESCE((local_result->>'city_id')::INT, (local_result->>'city')::INT);
	v_user_role_id INT := (local_result->>'user_role_id')::INT;
	active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, true);
    user_state_id INT := (local_result->>'state_id')::INT;
	v_is_dealer BOOLEAN := COALESCE((local_result->>'is_dealer')::BOOLEAN, false);
	v_is_fuel_customer BOOLEAN := COALESCE((local_result->>'is_fuel_customer')::BOOLEAN, false);
	v_is_fuel_vendor BOOLEAN := COALESCE((local_result->>'is_fuel_vendor')::BOOLEAN, false);
	v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, false);
    user_type_str VARCHAR := (local_result->>'user_type')::VARCHAR;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_credit_limit FLOAT := COALESCE((local_result->>'credit_limit')::FLOAT, 0.0);
    v_apply_credit BOOLEAN := COALESCE((local_result->>'apply_credit')::BOOLEAN, false);
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
    country_id INT;
    tid INT;
    v_new_user_id INT;
BEGIN
    SELECT id INTO country_id FROM country_master WHERE LOWER(name) = 'india';

    IF user_type_str IS NOT NULL AND TRIM(user_type_str) != '' THEN
        SELECT id INTO tid FROM user_type WHERE LOWER(name) = LOWER(TRIM(user_type_str)) LIMIT 1;
    END IF;

    IF tid IS NULL THEN
        SELECT id INTO tid FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;
    END IF;

    IF EXISTS (SELECT 1 FROM mobile_users WHERE LOWER(email) = LOWER(user_email) LIMIT 1) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User already exist with same email');
        RETURN;
    END IF;

    IF v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
        RETURN;
    END IF;

    IF v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
        RETURN;
    END IF;

    INSERT INTO mobile_users
    (name, industry_id, email, mobile_number, user_role_id, street, state_id, country_id, city_id, is_active, is_dealer, is_fuel_customer, is_fuel_vendor, type_id, two_factor_authentication, profile_id, credit_limit, apply_credit, account_receivable_id, account_payable_id)
    VALUES
    (user_name, fs_id, user_email, mobile_num, v_user_role_id, user_street, user_state_id, country_id, user_city_id, active, v_is_dealer, v_is_fuel_customer, v_is_fuel_vendor, tid, FALSE, v_profile_id, v_credit_limit, v_apply_credit, CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END, CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END)
    RETURNING id INTO v_new_user_id;

    IF fs_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM mobile_users_industry_rel WHERE mobile_user_id = v_new_user_id AND industry_id = fs_id) THEN
            UPDATE mobile_users_industry_rel
            SET user_role_id = COALESCE(v_user_role_id, user_role_id)
            WHERE mobile_user_id = v_new_user_id AND industry_id = fs_id;
        ELSE
            INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
            VALUES (fs_id, v_new_user_id, v_user_role_id);
        END IF;
    END IF;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'message', 'User created successfully.',
        'data', JSON_BUILD_OBJECT('id', v_new_user_id)
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.update_user;
CREATE OR REPLACE PROCEDURE public.update_user(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$

DECLARE
    local_result JSONB := result::jsonb;
	user_id INT = (local_result->>'id')::INT;
    user_name VARCHAR = (local_result->>'name')::VARCHAR;
	user_mobile_num VARCHAR = (local_result->>'mobile_number')::VARCHAR;
	user_street VARCHAR = (local_result->>'street')::VARCHAR;
	user_city_id INT = COALESCE((local_result->>'city_id')::INT, (local_result->>'city')::INT);
	user_state_id INT = (local_result->>'state_id')::INT;
	role_id INT = (local_result->>'user_role_id')::INT;
	active BOOLEAN = (local_result->>'is_active')::BOOLEAN;
    v_is_dealer BOOLEAN := (local_result->>'is_dealer')::BOOLEAN;
	v_is_fuel_customer BOOLEAN := (local_result->>'is_fuel_customer')::BOOLEAN;
	v_is_fuel_vendor BOOLEAN := (local_result->>'is_fuel_vendor')::BOOLEAN;
	v_is_super_user BOOLEAN := (local_result->>'is_super_user')::BOOLEAN;
	fs_id INT := (local_result->>'industry_id')::INT;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_credit_limit FLOAT := (local_result->>'credit_limit')::FLOAT;
    v_apply_credit BOOLEAN := (local_result->>'apply_credit')::BOOLEAN;
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
    v_reporting_company_name VARCHAR := (local_result->>'reporting_company_name')::VARCHAR;
    v_reporting_phone VARCHAR := (local_result->>'reporting_phone')::VARCHAR;
    v_reporting_email VARCHAR := (local_result->>'reporting_email')::VARCHAR;
    v_reporting_gst_number VARCHAR := (local_result->>'reporting_gst_number')::VARCHAR;
    v_reporting_vat_number VARCHAR := (local_result->>'reporting_vat_number')::VARCHAR;
    v_reporting_cin_number VARCHAR := (local_result->>'reporting_cin_number')::VARCHAR;
    v_reporting_logo_id INT := (local_result->>'reporting_logo_id')::INT;
    v_reporting_watermark_logo_id INT := (local_result->>'reporting_watermark_logo_id')::INT;
    v_reporting_theme_color VARCHAR := (local_result->>'reporting_theme_color')::VARCHAR;
    v_reporting_label_color VARCHAR := (local_result->>'reporting_label_color')::VARCHAR;
    v_reporting_value_color VARCHAR := (local_result->>'reporting_value_color')::VARCHAR;
    v_reporting_table_header_color VARCHAR := (local_result->>'reporting_table_header_color')::VARCHAR;
    v_reporting_street VARCHAR := (local_result->>'reporting_street')::VARCHAR;
    v_reporting_city_id INT := (local_result->>'reporting_city_id')::INT;
    v_reporting_state_id INT := (local_result->>'reporting_state_id')::INT;
    v_reporting_country_id INT := (local_result->>'reporting_country_id')::INT;
    v_reporting_pincode VARCHAR := (local_result->>'reporting_pincode')::VARCHAR;
BEGIN
    IF local_result ? 'account_receivable_id' AND v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
        RETURN;
    END IF;

    IF local_result ? 'account_payable_id' AND v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
        RETURN;
    END IF;

	UPDATE mobile_users
	SET name = COALESCE(NULLIF(user_name, ''), name),
        mobile_number = CASE WHEN user_mobile_num = '' THEN NULL WHEN user_mobile_num IS NOT NULL THEN user_mobile_num ELSE mobile_number END,
        street = CASE WHEN user_street = '' THEN NULL WHEN user_street IS NOT NULL THEN user_street ELSE street END,
		city_id = CASE WHEN user_city_id = 0 THEN NULL WHEN user_city_id IS NOT NULL THEN user_city_id ELSE city_id END,
		state_id = CASE WHEN user_state_id = 0 THEN NULL WHEN user_state_id IS NOT NULL THEN user_state_id ELSE state_id END,
		user_role_id = COALESCE(role_id, user_role_id),
		is_active = COALESCE(active, is_active),
		is_dealer = COALESCE(v_is_dealer, is_dealer),
		is_fuel_customer = COALESCE(v_is_fuel_customer, is_fuel_customer),
		is_fuel_vendor = COALESCE(v_is_fuel_vendor, is_fuel_vendor),
        industry_id = COALESCE(fs_id, industry_id),
        credit_limit = COALESCE(v_credit_limit, credit_limit),
        apply_credit = COALESCE(v_apply_credit, apply_credit),
        profile_id = CASE WHEN v_profile_id = 0 THEN NULL WHEN v_profile_id IS NOT NULL THEN v_profile_id ELSE profile_id END,
        account_receivable_id = CASE WHEN local_result ? 'account_receivable_id' THEN (CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END) ELSE account_receivable_id END,
        account_payable_id = CASE WHEN local_result ? 'account_payable_id' THEN (CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END) ELSE account_payable_id END,
        reporting_company_name = CASE WHEN local_result ? 'reporting_company_name' THEN NULLIF(TRIM(v_reporting_company_name), '') ELSE reporting_company_name END,
        reporting_phone = CASE WHEN local_result ? 'reporting_phone' THEN NULLIF(TRIM(v_reporting_phone), '') ELSE reporting_phone END,
        reporting_email = CASE WHEN local_result ? 'reporting_email' THEN NULLIF(TRIM(v_reporting_email), '') ELSE reporting_email END,
        reporting_gst_number = CASE WHEN local_result ? 'reporting_gst_number' THEN NULLIF(TRIM(v_reporting_gst_number), '') ELSE reporting_gst_number END,
        reporting_vat_number = CASE WHEN local_result ? 'reporting_vat_number' THEN NULLIF(TRIM(v_reporting_vat_number), '') ELSE reporting_vat_number END,
        reporting_cin_number = CASE WHEN local_result ? 'reporting_cin_number' THEN NULLIF(TRIM(v_reporting_cin_number), '') ELSE reporting_cin_number END,
        reporting_logo_id = CASE WHEN local_result ? 'reporting_logo_id' THEN (CASE WHEN v_reporting_logo_id <= 0 THEN NULL ELSE v_reporting_logo_id END) ELSE reporting_logo_id END,
        reporting_watermark_logo_id = CASE WHEN local_result ? 'reporting_watermark_logo_id' THEN (CASE WHEN v_reporting_watermark_logo_id <= 0 THEN NULL ELSE v_reporting_watermark_logo_id END) ELSE reporting_watermark_logo_id END,
        reporting_theme_color = CASE WHEN local_result ? 'reporting_theme_color' THEN NULLIF(TRIM(v_reporting_theme_color), '') ELSE reporting_theme_color END,
        reporting_label_color = CASE WHEN local_result ? 'reporting_label_color' THEN NULLIF(TRIM(v_reporting_label_color), '') ELSE reporting_label_color END,
        reporting_value_color = CASE WHEN local_result ? 'reporting_value_color' THEN NULLIF(TRIM(v_reporting_value_color), '') ELSE reporting_value_color END,
        reporting_table_header_color = CASE WHEN local_result ? 'reporting_table_header_color' THEN NULLIF(TRIM(v_reporting_table_header_color), '') ELSE reporting_table_header_color END,
        reporting_street = CASE WHEN local_result ? 'reporting_street' THEN NULLIF(TRIM(v_reporting_street), '') ELSE reporting_street END,
        reporting_city_id = CASE WHEN local_result ? 'reporting_city_id' THEN (CASE WHEN v_reporting_city_id <= 0 THEN NULL ELSE v_reporting_city_id END) ELSE reporting_city_id END,
        reporting_state_id = CASE WHEN local_result ? 'reporting_state_id' THEN (CASE WHEN v_reporting_state_id <= 0 THEN NULL ELSE v_reporting_state_id END) ELSE reporting_state_id END,
        reporting_country_id = CASE WHEN local_result ? 'reporting_country_id' THEN (CASE WHEN v_reporting_country_id <= 0 THEN NULL ELSE v_reporting_country_id END) ELSE reporting_country_id END,
        reporting_pincode = CASE WHEN local_result ? 'reporting_pincode' THEN NULLIF(TRIM(v_reporting_pincode), '') ELSE reporting_pincode END
	WHERE id = user_id;
    IF fs_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM mobile_users_industry_rel WHERE mobile_user_id = user_id AND industry_id = fs_id) THEN
            UPDATE mobile_users_industry_rel
            SET user_role_id = COALESCE(role_id, user_role_id)
            WHERE mobile_user_id = user_id AND industry_id = fs_id;
        ELSE
            INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
            VALUES (fs_id, user_id, role_id);
        END IF;
    END IF;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.delete_user;
CREATE OR REPLACE PROCEDURE public.delete_user(
    INOUT result json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
	local_result JSON := result;
	rec_id INT = (local_result ->> 'rec_id')::INT;
BEGIN

	BEGIN

        DELETE FROM mobile_users_industry_rel WHERE mobile_user_id = rec_id;
		DELETE FROM mobile_users WHERE id = rec_id;

		result := json_build_object('success',true);

	EXCEPTION

		WHEN foreign_key_violation THEN

		result := json_build_object('success',false,'msg','Cannot delete records because they are referenced in another table.');

	END;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_user_list;
CREATE OR REPLACE PROCEDURE public.get_user_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_active BOOLEAN := (local_result->>'active')::BOOLEAN;
    v_two_factor BOOLEAN := (local_result->>'2fa')::BOOLEAN;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    admin_type_id INT;
BEGIN
    -- Static filter by type 'Admin'
    SELECT id INTO admin_type_id FROM user_type WHERE LOWER(name) = 'admin' LIMIT 1;

    SELECT COUNT(mu.id)
    INTO v_total_records
    FROM mobile_users mu
    LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
    LEFT JOIN user_role ur ON mu.user_role_id = ur.id
    WHERE (CASE WHEN admin_type_id IS NOT NULL THEN mu.type_id = admin_type_id ELSE TRUE END)
      AND mu.is_fuel_vendor IS NOT TRUE
      AND (CASE WHEN v_id IS NOT NULL THEN mu.id = v_id ELSE TRUE END)
      AND (v_active IS NULL OR mu.is_active = v_active)
      AND (v_two_factor IS NULL OR mu.two_factor_authentication = v_two_factor)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           (v_column = 'name' AND mu.name ILIKE '%' || v_search || '%') OR
           (v_column = 'email' AND mu.email ILIKE '%' || v_search || '%') OR
           (v_column = 'mobile' AND mu.mobile_number ILIKE '%' || v_search || '%') OR
           (v_column = 'role' AND ur.name ILIKE '%' || v_search || '%'));

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            fs.name AS industry_name,
            ur.name AS user_role_name,
            mu.street,
            mu.is_active,
            mu.two_factor_authentication,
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
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN industry fs ON mu.industry_id = fs.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN account_account aa_rec ON aa_rec.id = mu.account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = mu.account_payable_id
        WHERE mu.type_id = admin_type_id AND mu.is_fuel_vendor IS NOT TRUE
          AND (CASE WHEN v_id IS NOT NULL THEN mu.id = v_id ELSE TRUE END)
          AND (v_active IS NULL OR mu.is_active = v_active)
          AND (v_two_factor IS NULL OR mu.two_factor_authentication = v_two_factor)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               (v_column = 'name' AND mu.name ILIKE '%' || v_search || '%') OR
               (v_column = 'email' AND mu.email ILIKE '%' || v_search || '%') OR
               (v_column = 'mobile' AND mu.mobile_number ILIKE '%' || v_search || '%') OR
               (v_column = 'role' AND ur.name ILIKE '%' || v_search || '%'))
        ORDER BY mu.id DESC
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


DROP PROCEDURE IF EXISTS public.set_forgot_pwd_token;
CREATE OR REPLACE PROCEDURE public.set_forgot_pwd_token(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_email VARCHAR := LOWER(TRIM(local_result ->> 'email'));
    v_token VARCHAR := (local_result ->> 'token')::VARCHAR;
    v_user_id INT;
    v_name VARCHAR;
BEGIN
    SELECT id, name
    INTO v_user_id, v_name
    FROM mobile_users
    WHERE LOWER(email) = v_email
    LIMIT 1;

    IF v_user_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid Email.'
        );
        RETURN;
    END IF;

    UPDATE mobile_users
    SET forgot_pwd_token = v_token
    WHERE id = v_user_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'first_name', v_name
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.reset_password;
CREATE OR REPLACE PROCEDURE public.reset_password(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_token VARCHAR := (local_result ->> 'token')::VARCHAR;
    v_password VARCHAR := (local_result ->> 'password')::VARCHAR;
    v_user_id INT;
BEGIN
    IF v_token IS NULL OR TRIM(v_token) = '' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid or expired reset token.'
        );
        RETURN;
    END IF;

    SELECT id
    INTO v_user_id
    FROM mobile_users
    WHERE forgot_pwd_token = v_token
    LIMIT 1;

    IF v_user_id IS NULL THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid or expired reset token.'
        );
        RETURN;
    END IF;

    UPDATE mobile_users
    SET password = v_password,
        forgot_pwd_token = ''
    WHERE id = v_user_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Password Updated Successfully.'
    );
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.mark_auto_assign_industry;
CREATE OR REPLACE PROCEDURE public.mark_auto_assign_industry(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE((local_result ->> 'user_id')::INT, (local_result ->> 'id')::INT);
    v_new_state BOOLEAN;
BEGIN
    IF v_user_id IS NULL OR v_user_id <= 0 THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Invalid user ID.'
        );
        RETURN;
    END IF;

    UPDATE mobile_users
    SET auto_assign_industry = NOT COALESCE(auto_assign_industry, FALSE)
    WHERE id = v_user_id
    RETURNING auto_assign_industry INTO v_new_state;

    IF FOUND THEN
        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'auto_assign_industry', v_new_state,
            'message', 'Auto assign fuel station status updated successfully.'
        );
    ELSE
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'User not found.'
        );
    END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.change_industry;
CREATE OR REPLACE PROCEDURE public.change_industry(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'

AS $BODY$
DECLARE
    local_result JSON := result;
    rec_id INT := COALESCE(
        (local_result ->> 'rec_id')::INT,
        (local_result ->> 'industry_id')::INT
    );
    cid INT := COALESCE(
        (local_result ->> 'user_id')::INT,
        (local_result ->> 'users_id')::INT,
        (local_result ->> 'mobile_user_id')::INT,
        (local_result ->> 'id')::INT
    );
    fs_id INT;
    type_name VARCHAR;
    sub_id INT;
    sub_end_date DATE;
    sub_status INT;
BEGIN

    -- 1. Locate target fuel station ID and verify user association
    SELECT industry_id INTO fs_id
    FROM mobile_users_industry_rel
    WHERE (id = rec_id OR industry_id = rec_id) AND mobile_user_id = cid
    LIMIT 1;

    IF fs_id IS NULL THEN
        SELECT industry_id INTO fs_id
        FROM mobile_users
        WHERE id = cid AND industry_id = rec_id;
    END IF;

    IF fs_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Access Denied.');
        RETURN;
    END IF;

    -- 2. Retrieve user type
    SELECT LOWER(COALESCE(ut.name, '')) INTO type_name
    FROM mobile_users mu
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE mu.id = cid;

    -- 3. Check subscription status & expiry for target fuel station (non-admin users)
    IF type_name != 'admin' THEN
        SELECT id INTO sub_status
        FROM subscriptions_status_master
        WHERE LOWER(TRIM(name)) IN ('active', 'live')
        ORDER BY CASE WHEN LOWER(TRIM(name)) = 'active' THEN 1 ELSE 2 END
        LIMIT 1;

        SELECT id, end_date INTO sub_id, sub_end_date
        FROM subscriptions
        WHERE industry_id = fs_id AND status_id = sub_status
        ORDER BY id DESC
        LIMIT 1;

        IF sub_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription not found with your industry.');
            RETURN;
        ELSIF sub_end_date <= CURRENT_DATE THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription for this fuel station is expired.');
            RETURN;
        END IF;
    END IF;

    -- 4. Execute fuel station switch (do not record audit log for station switching)
    PERFORM set_config('app.audit_skip', 'true', true);
    UPDATE mobile_users
    SET industry_id = fs_id,
        selected_branch_id = (
            SELECT ib.id FROM industry_branch ib
            WHERE ib.industry_id = fs_id
              AND COALESCE(ib.is_deleted, FALSE) = FALSE
              AND COALESCE(ib.active, TRUE) = TRUE
            ORDER BY COALESCE(ib.is_default, FALSE) DESC, ib.id ASC
            LIMIT 1
        )
    WHERE id = cid;
    PERFORM set_config('app.audit_skip', 'false', true);

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Industry has been switched successfully.');

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_access_rights;
CREATE OR REPLACE PROCEDURE public.get_access_rights(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_login_token VARCHAR := (local_result ->> 'login_token')::VARCHAR;
    v_time TIMESTAMP := COALESCE((local_result ->> 'time')::TIMESTAMP, NOW() AT TIME ZONE 'UTC');
    stored_exp_time TIMESTAMP;
    v_user_id INT;
    v_type_name VARCHAR;
    v_is_super_user BOOLEAN := FALSE;
    v_industry_id INT;
    v_subscription_customer_id INT;
BEGIN
    IF v_login_token IS NULL OR TRIM(v_login_token) = '' THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Access Denied.');
        RETURN;
    END IF;

    -- Lookup user and token expiry
    SELECT mu.id, LOWER(COALESCE(ut.name, '')), lt.expired_at
    INTO v_user_id, v_type_name, stored_exp_time
    FROM login_token lt
    INNER JOIN mobile_users mu ON lt.mobile_users_id = mu.id
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE lt.token = v_login_token
    ORDER BY lt.id DESC
    LIMIT 1;

    IF v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User Not Found.');
        RETURN;
    END IF;

    IF stored_exp_time IS NULL OR stored_exp_time <= v_time THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Token Has Been Expired.');
        RETURN;
    END IF;

    v_is_super_user := (v_type_name = 'admin');

    SELECT industry_id INTO v_industry_id
    FROM mobile_users
    WHERE id = v_user_id;

    IF v_industry_id IS NOT NULL THEN
        SELECT sub.mobile_user_id INTO v_subscription_customer_id
        FROM subscriptions sub
        JOIN subscriptions_status_master status ON status.id = sub.status_id
        WHERE sub.industry_id = v_industry_id
          AND LOWER(TRIM(status.name)) IN ('active', 'live')
          AND CURRENT_DATE BETWEEN sub.start_date AND sub.end_date
        ORDER BY sub.id DESC
        LIMIT 1;
    END IF;

    -- If Admin: return metadata with is_super_user = true and admin-side access rights
    IF v_is_super_user THEN
        SELECT JSON_BUILD_OBJECT(
            'code', 0,
            'status', true,
            'user_id', mu.id,
            'industry_id', mu.industry_id,
            'subscription_mobile_user_id', v_subscription_customer_id,
            'role_id', ur.id,
            'role_name', COALESCE(ur.name, ''),
            'user_type', COALESCE(ut.name, 'Admin'),
            'user_name', mu.name,
            'is_super_user', TRUE,
            'admin_manage_users', COALESCE(ur.admin_manage_users, FALSE),
            'admin_manage_roles', COALESCE(ur.admin_manage_roles, FALSE),
            'admin_manage_master_data', COALESCE(ur.admin_manage_master_data, FALSE),
            'admin_manage_subscription', COALESCE(ur.admin_manage_subscription, FALSE),
            'admin_manage_settings', COALESCE(ur.admin_manage_settings, FALSE)
        ) INTO result
        FROM mobile_users mu
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        WHERE mu.id = v_user_id
        LIMIT 1;

    -- If Client: return metadata with is_super_user = false AND all client-side permission flags
    ELSE
        SELECT (
            JSONB_BUILD_OBJECT(
                'code', 0,
                'status', true,
                'user_id', mu.id,
                'industry_id', mu.industry_id,
                'subscription_mobile_user_id', v_subscription_customer_id,
                'role_id', COALESCE(ur_rel.id, ur.id),
                'role_name', COALESCE(ur_rel.name, ur.name, ''),
                'user_type', COALESCE(ut.name, 'Client'),
                'user_name', mu.name,
                'is_super_user', FALSE,
                'client_manage_layout', COALESCE(ur_rel.client_manage_layout, ur.client_manage_layout, FALSE),
                'client_view_layout', COALESCE(ur_rel.client_view_layout, ur.client_view_layout, FALSE),
                'client_view_positional_layout', COALESCE(ur_rel.client_view_positional_layout, ur.client_view_positional_layout, FALSE),
                'client_view_own_shift', COALESCE(ur_rel.client_view_own_shift, ur.client_view_own_shift, FALSE),
                'client_view_all_shift', COALESCE(ur_rel.client_view_all_shift, ur.client_view_all_shift, FALSE),
                'client_manage_shift', COALESCE(ur_rel.client_manage_shift, ur.client_manage_shift, FALSE),
                'client_view_shift_overview', COALESCE(ur_rel.client_view_shift_overview, ur.client_view_shift_overview, FALSE),
                'client_create_non_revenue_fueling', COALESCE(ur_rel.client_create_non_revenue_fueling, ur.client_create_non_revenue_fueling, FALSE),
                'client_view_own_non_revenue_fueling', COALESCE(ur_rel.client_view_own_non_revenue_fueling, ur.client_view_own_non_revenue_fueling, FALSE),
                'client_view_all_non_revenue_fueling', COALESCE(ur_rel.client_view_all_non_revenue_fueling, ur.client_view_all_non_revenue_fueling, FALSE),
                'client_manage_non_revenue_fueling', COALESCE(ur_rel.client_manage_non_revenue_fueling, ur.client_manage_non_revenue_fueling, FALSE),
                'client_create_debit_invoice', COALESCE(ur_rel.client_create_debit_invoice, ur.client_create_debit_invoice, FALSE),
                'client_view_own_debit_invoice', COALESCE(ur_rel.client_view_own_debit_invoice, ur.client_view_own_debit_invoice, FALSE),
                'client_view_all_debit_invoice', COALESCE(ur_rel.client_view_all_debit_invoice, ur.client_view_all_debit_invoice, FALSE),
                'client_manage_debit_invoice', COALESCE(ur_rel.client_manage_debit_invoice, ur.client_manage_debit_invoice, FALSE)
            ) || JSONB_BUILD_OBJECT(
                'client_view_products', COALESCE(ur_rel.client_view_products, ur.client_view_products, FALSE),
                'client_manage_products', COALESCE(ur_rel.client_manage_products, ur.client_manage_products, FALSE),
                'client_view_configuration', COALESCE(ur_rel.client_view_configuration, ur.client_view_configuration, FALSE),
                'client_manage_configuration', COALESCE(ur_rel.client_manage_configuration, ur.client_manage_configuration, FALSE),
                'client_manage_operation', COALESCE(ur_rel.client_manage_operation, ur.client_manage_operation, FALSE),
                'client_view_fuel_prices', COALESCE(ur_rel.client_view_fuel_prices, ur.client_view_fuel_prices, FALSE),
                'client_manage_fuel_prices', COALESCE(ur_rel.client_manage_fuel_prices, ur.client_manage_fuel_prices, FALSE),
                'client_view_nozzle_reading', COALESCE(ur_rel.client_view_nozzle_reading, ur.client_view_nozzle_reading, FALSE),
                'client_view_tank_operation', COALESCE(ur_rel.client_view_tank_operation, ur.client_view_tank_operation, FALSE),
                'client_manage_tank_operation', COALESCE(ur_rel.client_manage_tank_operation, ur.client_manage_tank_operation, FALSE),
                'client_create_transaction', COALESCE(ur_rel.client_create_transaction, ur.client_create_transaction, FALSE),
                'client_view_own_transaction', COALESCE(ur_rel.client_view_own_transaction, ur.client_view_own_transaction, FALSE),
                'client_view_all_transaction', COALESCE(ur_rel.client_view_all_transaction, ur.client_view_all_transaction, FALSE),
                'client_manage_transaction', COALESCE(ur_rel.client_manage_transaction, ur.client_manage_transaction, FALSE),
                'client_create_product_sale', COALESCE(ur_rel.client_create_product_sale, ur.client_create_product_sale, FALSE),
                'client_view_own_product_sale', COALESCE(ur_rel.client_view_own_product_sale, ur.client_view_own_product_sale, FALSE),
                'client_view_all_product_sale', COALESCE(ur_rel.client_view_all_product_sale, ur.client_view_all_product_sale, FALSE),
                'client_manage_product_sale', COALESCE(ur_rel.client_manage_product_sale, ur.client_manage_product_sale, FALSE),
                'client_create_cash_handover', COALESCE(ur_rel.client_create_cash_handover, ur.client_create_cash_handover, FALSE),
                'client_view_own_cash_handover', COALESCE(ur_rel.client_view_own_cash_handover, ur.client_view_own_cash_handover, FALSE),
                'client_view_all_cash_handover', COALESCE(ur_rel.client_view_all_cash_handover, ur.client_view_all_cash_handover, FALSE),
                'client_manage_cash_handover', COALESCE(ur_rel.client_manage_cash_handover, ur.client_manage_cash_handover, FALSE),
                'client_view_nozzle_and_collection_summary', COALESCE(ur_rel.client_view_nozzle_and_collection_summary, ur.client_view_nozzle_and_collection_summary, FALSE),
                'client_manage_and_verify_transaction', COALESCE(ur_rel.client_manage_and_verify_transaction, ur.client_manage_and_verify_transaction, FALSE),
                'client_view_browsers', COALESCE(ur_rel.client_view_browsers, ur.client_view_browsers, FALSE),
                'client_manage_browsers', COALESCE(ur_rel.client_manage_browsers, ur.client_manage_browsers, FALSE),
                'client_view_users', COALESCE(ur_rel.client_view_users, ur.client_view_users, FALSE),
                'client_manage_users', COALESCE(ur_rel.client_manage_users, ur.client_manage_users, FALSE),
                'client_view_roles', COALESCE(ur_rel.client_view_roles, ur.client_view_roles, FALSE),
                'client_manage_roles', COALESCE(ur_rel.client_manage_roles, ur.client_manage_roles, FALSE),
                'client_view_customers', COALESCE(ur_rel.client_view_customers, ur.client_view_customers, FALSE),
                'client_manage_customers', COALESCE(ur_rel.client_manage_customers, ur.client_manage_customers, FALSE),
                'client_view_vendors', COALESCE(ur_rel.client_view_vendors, ur.client_view_vendors, FALSE),
                'client_manage_vendors', COALESCE(ur_rel.client_manage_vendors, ur.client_manage_vendors, FALSE),
                'client_view_fuel_types', COALESCE(ur_rel.client_view_fuel_types, ur.client_view_fuel_types, FALSE),
                'client_manage_fuel_types', COALESCE(ur_rel.client_manage_fuel_types, ur.client_manage_fuel_types, FALSE),
                'client_view_shift_types', COALESCE(ur_rel.client_view_shift_types, ur.client_view_shift_types, FALSE),
                'client_manage_shift_types', COALESCE(ur_rel.client_manage_shift_types, ur.client_manage_shift_types, FALSE),
                'client_view_payment_types', COALESCE(ur_rel.client_view_payment_types, ur.client_view_payment_types, FALSE),
                'client_manage_payment_types', COALESCE(ur_rel.client_manage_payment_types, ur.client_manage_payment_types, FALSE),
                'client_view_vehicle', COALESCE(ur_rel.client_view_vehicle, ur.client_view_vehicle, FALSE),
                'client_manage_vehicle', COALESCE(ur_rel.client_manage_vehicle, ur.client_manage_vehicle, FALSE),
                'client_view_browser_sale', COALESCE(ur_rel.client_view_browser_sale, ur.client_view_browser_sale, FALSE),
                'client_manage_browser_sale', COALESCE(ur_rel.client_manage_browser_sale, ur.client_manage_browser_sale, FALSE)
            ) || JSONB_BUILD_OBJECT(
                'client_manage_invoices', COALESCE(ur_rel.client_manage_invoices, ur.client_manage_invoices, FALSE),
                'client_create_invoice', COALESCE(ur_rel.client_create_invoice, ur.client_create_invoice, FALSE),
                'client_view_all_invoices', COALESCE(ur_rel.client_view_all_invoices, ur.client_view_all_invoices, FALSE),
                'client_view_own_invoices', COALESCE(ur_rel.client_view_own_invoices, ur.client_view_own_invoices, FALSE),
                'client_manage_bills', COALESCE(ur_rel.client_manage_bills, ur.client_manage_bills, FALSE),
                'client_create_bill', COALESCE(ur_rel.client_create_bill, ur.client_create_bill, FALSE),
                'client_view_all_bills', COALESCE(ur_rel.client_view_all_bills, ur.client_view_all_bills, FALSE),
                'client_view_own_bills', COALESCE(ur_rel.client_view_own_bills, ur.client_view_own_bills, FALSE),
                'client_manage_payments', COALESCE(ur_rel.client_manage_payments, ur.client_manage_payments, FALSE),
                'client_create_payment', COALESCE(ur_rel.client_create_payment, ur.client_create_payment, FALSE),
                'client_view_payments', COALESCE(ur_rel.client_view_payments, ur.client_view_payments, FALSE),
                'client_create_browser_sale_invoice', COALESCE(ur_rel.client_create_browser_sale_invoice, ur.client_create_browser_sale_invoice, FALSE),
                'client_create_non_revenue_invoice', COALESCE(ur_rel.client_create_non_revenue_invoice, ur.client_create_non_revenue_invoice, FALSE),
                'client_manage_testing_transaction', COALESCE(ur_rel.client_manage_testing_transaction, ur.client_manage_testing_transaction, FALSE),
                'client_create_testing_transaction', COALESCE(ur_rel.client_create_testing_transaction, ur.client_create_testing_transaction, FALSE),
                'client_view_testing_transaction', COALESCE(ur_rel.client_view_testing_transaction, ur.client_view_testing_transaction, FALSE),
                'client_manage_self_use_transaction', COALESCE(ur_rel.client_manage_self_use_transaction, ur.client_manage_self_use_transaction, FALSE),
                'client_create_self_use_transaction', COALESCE(ur_rel.client_create_self_use_transaction, ur.client_create_self_use_transaction, FALSE),
                'client_view_self_use_transaction', COALESCE(ur_rel.client_view_self_use_transaction, ur.client_view_self_use_transaction, FALSE),
                'client_invite_to_chat', COALESCE(ur_rel.client_invite_to_chat, ur.client_invite_to_chat, FALSE),
                'client_can_chat', COALESCE(ur_rel.client_can_chat, ur.client_can_chat, FALSE),
                'client_create_load_browser', COALESCE(ur_rel.client_create_load_browser, ur.client_create_load_browser, FALSE),
                'client_view_own_load_browser', COALESCE(ur_rel.client_view_own_load_browser, ur.client_view_own_load_browser, FALSE),
                'client_view_all_load_browser', COALESCE(ur_rel.client_view_all_load_browser, ur.client_view_all_load_browser, FALSE),
                'client_manage_load_browser', COALESCE(ur_rel.client_manage_load_browser, ur.client_manage_load_browser, FALSE),
                'client_load_browser_must_be_shift_member', COALESCE(ur_rel.client_load_browser_must_be_shift_member, ur.client_load_browser_must_be_shift_member, FALSE),
                'client_transaction_must_be_shift_member', COALESCE(ur_rel.client_transaction_must_be_shift_member, ur.client_transaction_must_be_shift_member, FALSE),
                'client_non_revenue_must_be_shift_member', COALESCE(ur_rel.client_non_revenue_must_be_shift_member, ur.client_non_revenue_must_be_shift_member, FALSE),
                'client_testing_transaction_must_be_shift_member', COALESCE(ur_rel.client_testing_transaction_must_be_shift_member, ur.client_testing_transaction_must_be_shift_member, FALSE),
                'client_self_use_transaction_must_be_shift_member', COALESCE(ur_rel.client_self_use_transaction_must_be_shift_member, ur.client_self_use_transaction_must_be_shift_member, FALSE),
                'client_debit_invoice_must_be_shift_member', COALESCE(ur_rel.client_debit_invoice_must_be_shift_member, ur.client_debit_invoice_must_be_shift_member, FALSE),
                'client_product_sale_must_be_shift_member', COALESCE(ur_rel.client_product_sale_must_be_shift_member, ur.client_product_sale_must_be_shift_member, FALSE),
                'client_cash_handover_must_be_shift_member', COALESCE(ur_rel.client_cash_handover_must_be_shift_member, ur.client_cash_handover_must_be_shift_member, FALSE),
                'client_manage_vat_report', COALESCE(ur_rel.client_manage_vat_report, ur.client_manage_vat_report, FALSE),
                'client_manage_gst_report', COALESCE(ur_rel.client_manage_gst_report, ur.client_manage_gst_report, FALSE),
                'client_manage_partner_ledger', COALESCE(ur_rel.client_manage_partner_ledger, ur.client_manage_partner_ledger, FALSE),
                'client_manage_dssr_report', COALESCE(ur_rel.client_manage_dssr_report, ur.client_manage_dssr_report, FALSE),
                'client_manage_sales_register', COALESCE(ur_rel.client_manage_sales_register, ur.client_manage_sales_register, FALSE)
            )
        )::JSON INTO result
        FROM mobile_users mu
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id AND rel.industry_id = mu.industry_id
        LEFT JOIN user_role ur_rel ON rel.user_role_id = ur_rel.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        WHERE mu.id = v_user_id
        LIMIT 1;
    END IF;

    IF result IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User or Role not found.');
    END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_user_email;
CREATE OR REPLACE PROCEDURE public.get_user_email(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
	local_result JSON := result;
	user_id INT := (local_result->>'user_id')::INT;
BEGIN

	SELECT JSON_BUILD_OBJECT('email',email) INTO result FROM mobile_users WHERE id = user_id;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.admin_set_secret_key;
CREATE OR REPLACE PROCEDURE public.admin_set_secret_key(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	secret varchar = (local_result ->> 'secret_key')::varchar;
	user_id INT = (local_result ->> 'user_id')::INT;
BEGIN
	IF EXISTS(SELECT id FROM mobile_users WHERE id = user_id) THEN
    	UPDATE mobile_users SET secret_key = secret WHERE id = user_id;
	ELSE
		SELECT row_to_json(fa) FROM (SELECT 'User Not Found' AS "message")fa INTO result;
	END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.store_otp_column_values;
CREATE OR REPLACE PROCEDURE public.store_otp_column_values(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	gen_otp varchar = (local_result ->> 'otp')::varchar;
	user_token varchar = (local_result ->> 'token')::varchar;
	generated_time TIMESTAMP = (local_result ->> 'generated_at')::TIMESTAMP;
	expired_time TIMESTAMP = (local_result ->> 'expired_at')::TIMESTAMP;
	resend_time TIMESTAMP = (local_result ->> 'resend')::TIMESTAMP;
	phone varchar = (local_result ->> 'phone_number')::varchar;
	old_token varchar = (local_result ->> 'old_token')::varchar;
	cid INT = (local_result ->> 'user_id')::INT;
BEGIN

	IF cid IS NOT NULL THEN

		IF EXISTS (SELECT 1 FROM otp_verification WHERE resend_at::TIMESTAMP > NOW() AT TIME ZONE 'UTC' AND customer_id = cid) THEN
			result = json_build_object('message','Please try again later.');
			RETURN;
		END IF;

	ELSEIF old_token IS NOT NULL THEN
		IF EXISTS (SELECT 1 FROM otp_verification WHERE resend_at::TIMESTAMP > NOW() AT TIME ZONE 'UTC' AND token = old_token) THEN
			result = json_build_object('message','Please try again later.');
			RETURN;
		END IF;

	END IF;

	INSERT INTO otp_verification(otp,token,generated_at,expired_at,resend_at,mobile_users_id)
	VALUES (gen_otp,user_token,generated_time,expired_time,resend_time,cid);

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.admin_get_secret_key;
CREATE OR REPLACE PROCEDURE public.admin_get_secret_key(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = (local_result ->> 'user_id')::INT;
	secretkey varchar;
BEGIN

	IF EXISTS(SELECT secret_key FROM mobile_users WHERE id = uid) THEN
		SELECT secret_key INTO secretkey FROM mobile_users WHERE id = uid;
		result := jsonb_build_object('secret_key', secretkey);
	ELSE
		result := jsonb_build_object('message', 'Secret Key Not Found');
	END IF;
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.verify_otp_delete_expired;
CREATE OR REPLACE PROCEDURE public.verify_otp_delete_expired(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	gen_otp varchar = (local_result ->> 'otp')::varchar;
	user_token varchar = (local_result ->> 'token')::varchar;
	time TIMESTAMP = (local_result ->> 'time')::TIMESTAMP;
	delete_from TIMESTAMP = (local_result ->> 'exp_time')::TIMESTAMP;
	stored_otp varchar;
	stored_exp_time TIMESTAMP;
	msg varchar;
	customer_id INT;
	success BOOLEAN = false;
BEGIN

	SELECT otp, expired_at INTO stored_otp, stored_exp_time FROM otp_verification WHERE token = user_token;
	IF stored_otp IS NULL THEN
		msg = 'Internal Server Error';
	ELSE
		IF gen_otp = stored_otp THEN
			IF stored_exp_time > time THEN
				msg = 'OTP verified.';
				success = true;
				DELETE FROM otp_verification WHERE token = user_token;
			ELSE
				msg = 'OTP has been expired.';
				DELETE FROM otp_verification WHERE token = user_token;
			END IF;
		ELSE
			msg = 'Invalid OTP.';
		END IF;
	END IF;

	DELETE FROM otp_verification WHERE expired_at < delete_from;

	SELECT row_to_json(otp) FROM (SELECT msg AS "message",customer_id AS "customer_id",success AS "success")otp INTO result;

END;
$BODY$;

DROP PROCEDURE IF EXISTS public.admin_activation_2fa;
CREATE OR REPLACE PROCEDURE public.admin_activation_2fa(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = (local_result ->> 'user_id')::INT;
BEGIN
	UPDATE mobile_users SET two_factor_authentication = TRUE WHERE id = uid;
	result := jsonb_build_object('success', true);
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.admin_deactivate_2fa;
CREATE OR REPLACE PROCEDURE public.admin_deactivate_2fa(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = COALESCE(
		(local_result ->> 'user_id')::INT,
		(local_result ->> 'id')::INT,
		(local_result ->> 'rec_id')::INT
	);
BEGIN
	IF uid IS NULL OR NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = uid) THEN
		result := jsonb_build_object('code', 1, 'status', false, 'message', 'User not found.');
		RETURN;
	END IF;

	UPDATE mobile_users SET two_factor_authentication = FALSE WHERE id = uid;
	DELETE FROM login_token WHERE mobile_users_id = uid;
	result := jsonb_build_object('code', 0, 'status', true, 'message', 'Operation successful');
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.reset_login_otp;
CREATE OR REPLACE PROCEDURE public.reset_login_otp(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
	uid INT = (local_result ->> 'user_id')::INT;
BEGIN

	DELETE FROM otp_verification WHERE mobile_users_id = uid;

END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_customer_list;
CREATE OR REPLACE PROCEDURE public.get_customer_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    fs_id INT := (local_result->>'industry_id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_active BOOLEAN := (local_result->>'active')::BOOLEAN;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    client_type_id INT;
BEGIN
    -- Static filter by type 'Admin'
    SELECT id INTO client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;

    SELECT COUNT(mu.id)
    INTO v_total_records
    FROM mobile_users mu
    LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
    WHERE (
          (CASE WHEN client_type_id IS NOT NULL THEN mu.type_id = client_type_id ELSE TRUE END AND mu.is_dealer IS TRUE)
          OR COALESCE(mu.is_fuel_customer, FALSE) IS TRUE
      )
      AND (CASE WHEN fs_id IS NULL THEN mu.industry_id IS NULL ELSE mu.industry_id = fs_id END)
      AND (CASE WHEN v_id IS NOT NULL THEN mu.id = v_id ELSE TRUE END)
      AND (v_active IS NULL OR mu.is_active = v_active)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           (v_column = 'name' AND mu.name ILIKE '%' || v_search || '%') OR
           (v_column = 'email' AND mu.email ILIKE '%' || v_search || '%') OR
           (v_column = 'mobile' AND mu.mobile_number ILIKE '%' || v_search || '%') OR
           (COALESCE(v_column, '') = '' AND (
               mu.name ILIKE '%' || v_search || '%' OR
               mu.email ILIKE '%' || v_search || '%' OR
               mu.mobile_number ILIKE '%' || v_search || '%' OR
               cm_city.name ILIKE '%' || v_search || '%'
           )));

    IF v_total_records IS NOT NULL AND v_total_records > 0 THEN
        v_total_pages := CEIL(v_total_records::DECIMAL / v_limit::DECIMAL);
    ELSE
        v_total_pages := 0;
    END IF;

    SELECT COALESCE(json_agg(t)::JSONB, '[]'::JSONB)
    INTO v_records
    FROM (
        SELECT
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            fs.name AS industry_name,
            ur.name AS user_role_name,
            mu.street,
            COALESCE(cm_city.name, '') AS city,
            COALESCE(sm.name, '') AS state,
            COALESCE(sm.name, '') AS state_name,
            COALESCE(mu.credit_limit, 0.0) AS credit_limit,
            COALESCE(mu.apply_credit, FALSE) AS apply_credit,
            GREATEST(COALESCE(due_agg.total_inv_due, 0.0) - COALESCE(pmt_agg.total_unalloc_pmt, 0.0), 0.0) AS total_due_amount,
            mu.is_active,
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
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN industry fs ON mu.industry_id = fs.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN state_master sm ON sm.id = mu.state_id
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
        WHERE (
            (mu.type_id = client_type_id AND mu.is_dealer IS TRUE)
            OR COALESCE(mu.is_fuel_customer, FALSE) IS TRUE
        )
          AND (CASE WHEN fs_id IS NULL THEN mu.industry_id IS NULL ELSE mu.industry_id = fs_id END)
          AND (CASE WHEN v_id IS NOT NULL THEN mu.id = v_id ELSE TRUE END)
          AND (v_active IS NULL OR mu.is_active = v_active)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               (v_column = 'name' AND mu.name ILIKE '%' || v_search || '%') OR
               (v_column = 'email' AND mu.email ILIKE '%' || v_search || '%') OR
               (v_column = 'mobile' AND mu.mobile_number ILIKE '%' || v_search || '%') OR
               (COALESCE(v_column, '') = '' AND (
                   mu.name ILIKE '%' || v_search || '%' OR
                   mu.email ILIKE '%' || v_search || '%' OR
                   mu.mobile_number ILIKE '%' || v_search || '%' OR
                   cm_city.name ILIKE '%' || v_search || '%'
               )))
        ORDER BY mu.id DESC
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



DROP PROCEDURE IF EXISTS public.create_customer;
CREATE OR REPLACE PROCEDURE public.create_customer(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    -- fs_id INT := (local_result->>'industry_id')::INT;
    user_name VARCHAR := (local_result->>'name')::VARCHAR;
    user_email VARCHAR := (local_result->>'email')::varchar;
    mobile_num VARCHAR := (local_result->>'mobile_number')::VARCHAR;
    user_street VARCHAR := (local_result->>'street')::VARCHAR;
    user_city_id INT := COALESCE((local_result->>'city_id')::INT, (local_result->>'city')::INT);
    user_state_id INT := (local_result->>'state_id')::INT;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_credit_limit FLOAT := COALESCE((local_result->>'credit_limit')::FLOAT, 0.0);
    v_apply_credit BOOLEAN := COALESCE((local_result->>'apply_credit')::BOOLEAN, FALSE);
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
    country_id INT;
    v_user_role_id INT;
    tid INT;
    v_new_id INT;
    v_existing_id INT;
    v_existing_is_customer BOOLEAN;
    v_existing_is_vendor BOOLEAN;
    v_existing_is_dealer BOOLEAN;
    v_existing_role_id INT;
BEGIN
	SELECT id INTO country_id FROM country_master WHERE LOWER(name) = 'india';
    SELECT id INTO tid FROM user_type WHERE LOWER(name) = 'client';
    SELECT id INTO v_user_role_id FROM user_role WHERE type_id = tid AND LOWER(name) = 'owner' LIMIT 1;

    SELECT id, is_fuel_customer, is_fuel_vendor, is_dealer, user_role_id
    INTO v_existing_id, v_existing_is_customer, v_existing_is_vendor, v_existing_is_dealer, v_existing_role_id
    FROM mobile_users
    WHERE LOWER(email) = LOWER(user_email)
    LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
        IF COALESCE(v_existing_is_customer, FALSE) OR NOT COALESCE(v_existing_is_vendor, FALSE)
           OR COALESCE(v_existing_is_dealer, FALSE) OR v_existing_role_id IS NOT NULL THEN
            result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User already exist with same email');
            RETURN;
        END IF;

        IF v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
            result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
            RETURN;
        END IF;

        IF v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
            result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
            RETURN;
        END IF;

        UPDATE mobile_users SET
            name = COALESCE(user_name, name),
            mobile_number = COALESCE(mobile_num, mobile_number),
            street = COALESCE(user_street, street),
            state_id = COALESCE(user_state_id, state_id),
            city_id = COALESCE(user_city_id, city_id),
            is_active = TRUE,
            is_dealer = TRUE,
            is_fuel_customer = TRUE,
            credit_limit = v_credit_limit,
            apply_credit = v_apply_credit,
            profile_id = COALESCE(v_profile_id, profile_id),
            account_receivable_id = CASE WHEN v_account_receivable_id > 0 THEN v_account_receivable_id ELSE account_receivable_id END,
            account_payable_id = CASE WHEN v_account_payable_id > 0 THEN v_account_payable_id ELSE account_payable_id END
        WHERE id = v_existing_id;

        result := JSON_BUILD_OBJECT(
            'code', 0,
            'status', true,
            'message', 'Customer created successfully.',
            'data', JSON_BUILD_OBJECT('id', v_existing_id),
            'id', v_existing_id
        );
        RETURN;
    END IF;

    IF v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
        RETURN;
    END IF;

    IF v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
        RETURN;
    END IF;

    INSERT INTO mobile_users
    (name, email, mobile_number, user_role_id, street, state_id, country_id, city_id, is_active, is_dealer, is_fuel_customer, type_id, two_factor_authentication, profile_id, credit_limit, apply_credit, account_receivable_id, account_payable_id)
    VALUES
    (user_name, user_email, mobile_num, v_user_role_id, user_street, user_state_id, country_id, user_city_id, TRUE, TRUE, TRUE, tid, FALSE, v_profile_id, v_credit_limit, v_apply_credit, CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END, CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END)
    RETURNING id INTO v_new_id;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'message', 'Customer created successfully.',
        'data', JSON_BUILD_OBJECT('id', v_new_id),
        'id', v_new_id
    );
    RETURN;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.get_access_industry_list;
CREATE OR REPLACE PROCEDURE public.get_access_industry_list(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    cid INT := COALESCE(
        (local_result->>'user_id')::INT,
        (local_result->>'users_id')::INT,
        (local_result->>'mobile_user_id')::INT,
        (local_result->>'id')::INT
    );
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_user_type_name VARCHAR;
    v_live_status_id INT;
    v_is_selected_sub_expired BOOLEAN := TRUE;
    industrys JSONB;
    selected_industry JSONB;
BEGIN

    -- Get user type name for user ID
    SELECT LOWER(COALESCE(ut.name, ''))
    INTO v_user_type_name
    FROM mobile_users mu
    LEFT JOIN user_type ut ON mu.type_id = ut.id
    WHERE mu.id = cid
    LIMIT 1;

    -- Get active subscription status ID
    SELECT id INTO v_live_status_id
    FROM subscriptions_status_master
    WHERE LOWER(TRIM(name)) IN ('active', 'live')
    ORDER BY CASE WHEN LOWER(TRIM(name)) = 'active' THEN 1 ELSE 2 END
    LIMIT 1;

    SELECT COALESCE(json_agg(cst)::JSONB, '[]'::jsonb)
    FROM (
        SELECT DISTINCT ON (rel.industry_id)
            rel.id,
            rel.industry_id,
            b.name AS industry,
            b.name AS industry_name,
            (CASE
                WHEN v_user_type_name = 'admin' THEN FALSE
                WHEN sub.id IS NULL THEN TRUE
                WHEN sub.end_date > CURRENT_DATE THEN FALSE
                ELSE TRUE
            END) AS is_subscription_expired,
            (CASE
                WHEN b.profile_id IS NOT NULL AND att_fs.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl IS NULL OR iurl = '' THEN att_fs.file_path
                        WHEN iurl LIKE '%/' THEN iurl || att_fs.file_path
                        ELSE iurl || '/' || att_fs.file_path
                    END
                ELSE NULL
            END) AS image_url
        FROM mobile_users_industry_rel rel
        LEFT JOIN industry b
            ON rel.industry_id = b.id
        LEFT JOIN attachments att_fs
            ON att_fs.id = b.profile_id
        LEFT JOIN subscriptions sub
            ON sub.industry_id = rel.industry_id
           AND sub.status_id = v_live_status_id
        WHERE rel.mobile_user_id = cid
        ORDER BY rel.industry_id, rel.id ASC
    ) cst
    INTO industrys;

    SELECT row_to_json(tb)::JSONB
    FROM (
        SELECT
            rel.id,
            COALESCE(c.industry_id, rel.industry_id) AS industry_id,
            b.name AS industry,
            b.name AS industry_name,
            ur.name AS role,
            (CASE
                WHEN v_user_type_name = 'admin' THEN FALSE
                WHEN sub.id IS NULL THEN TRUE
                WHEN sub.end_date > CURRENT_DATE THEN FALSE
                ELSE TRUE
            END) AS is_subscription_expired,
            (CASE
                WHEN c.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END) AS image_url
        FROM mobile_users c
        LEFT JOIN attachments a ON c.profile_id = a.id
        LEFT JOIN mobile_users_industry_rel rel
            ON rel.mobile_user_id = c.id
            AND (c.industry_id IS NULL OR rel.industry_id = c.industry_id)
        LEFT JOIN industry b
            ON b.id = COALESCE(c.industry_id, rel.industry_id)
        LEFT JOIN user_role ur
            ON ur.id = COALESCE(rel.user_role_id, c.user_role_id)
        LEFT JOIN subscriptions sub
            ON sub.industry_id = COALESCE(c.industry_id, rel.industry_id)
           AND sub.status_id = v_live_status_id
        WHERE c.id = cid AND (c.industry_id IS NOT NULL OR rel.industry_id IS NOT NULL)
        LIMIT 1
    ) tb
    INTO selected_industry;

    IF selected_industry IS NOT NULL AND selected_industry ? 'is_subscription_expired' THEN
        v_is_selected_sub_expired := (selected_industry->>'is_subscription_expired')::BOOLEAN;
    ELSIF industrys IS NOT NULL AND jsonb_array_length(industrys) > 0 THEN
        v_is_selected_sub_expired := COALESCE((industrys->0->>'is_subscription_expired')::BOOLEAN, TRUE);
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'is_subscription_expired', v_is_selected_sub_expired,
        'industries', industrys,
        'selected_industry', selected_industry
    );

END;
$BODY$;


---------------------------- Get Industry Users Dropdown ----------------------------
DROP PROCEDURE IF EXISTS public.get_industry_users_dropdown;
CREATE OR REPLACE PROCEDURE public.get_industry_users_dropdown(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_client_type_id INT;
    users_data JSON;
BEGIN

    IF v_industry_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    -- 1. Pre-calculate Client user type ID extremely fast (O(1)) instead of evaluating it dynamically per user via JOIN
    SELECT id INTO v_client_type_id FROM user_type WHERE name ILIKE 'Client' LIMIT 1;

    -- 2. Construct JSON bypassing the bloated user_type join entirely
    SELECT COALESCE(json_agg(t), '[]'::json) INTO users_data
    FROM (
        SELECT DISTINCT ON (mu.id)
            mu.id,
            mu.name,
            COALESCE(ur.name, '') AS role_name,
            CASE
                WHEN mu.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a.file_path
                        ELSE iurl || '/' || a.file_path
                    END
                ELSE NULL
            END AS image_url
        FROM mobile_users_industry_rel rel
        JOIN mobile_users mu ON mu.id = rel.mobile_user_id
        LEFT JOIN user_role ur ON ur.id = COALESCE(rel.user_role_id, mu.user_role_id)
        LEFT JOIN attachments a ON mu.profile_id = a.id
        WHERE rel.industry_id = v_industry_id
          AND mu.is_active = true
          AND (mu.type_id IS NULL OR mu.type_id = v_client_type_id)
        ORDER BY mu.id, mu.name ASC
    ) t;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true, 'data', COALESCE(users_data, '[]'::json));
END;
$BODY$;


---------------------------- Get Client User List ----------------------------
DROP PROCEDURE IF EXISTS public.get_client_user_list;
CREATE OR REPLACE PROCEDURE public.get_client_user_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    v_search VARCHAR := (local_result->>'search_word')::VARCHAR;
    v_column VARCHAR := (local_result->>'column')::VARCHAR;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    v_offset INT := (v_page - 1) * v_limit;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_active_str VARCHAR := LOWER(TRIM(COALESCE(local_result->>'active', local_result->>'is_active', '')));
    v_active BOOLEAN;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
    v_client_type_id INT;
BEGIN
    SELECT id INTO v_client_type_id FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;

    IF (local_result->>'active' IS NOT NULL) OR (local_result->>'is_active' IS NOT NULL) THEN
        IF v_active_str IN ('true', '1', 't', 'yes') THEN
            v_active := TRUE;
        ELSIF v_active_str IN ('false', '0', 'f', 'no') THEN
            v_active := FALSE;
        ELSE
            v_active := (local_result->>'active')::BOOLEAN;
        END IF;
    ELSE
        v_active := NULL;
    END IF;

    SELECT COUNT(DISTINCT mu.id)
    INTO v_total_records
    FROM mobile_users mu
    LEFT JOIN mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id
    LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
    LEFT JOIN user_role ur ON ur.id = COALESCE(rel.user_role_id, mu.user_role_id)
    WHERE (v_industry_id IS NULL OR rel.industry_id = v_industry_id)
      AND (v_client_type_id IS NULL OR mu.type_id = v_client_type_id)
      AND COALESCE(mu.is_fuel_customer, FALSE) = FALSE
      AND COALESCE(mu.is_fuel_vendor, FALSE) = FALSE
      AND (v_id IS NULL OR mu.id = v_id)
      AND (v_active IS NULL OR COALESCE(mu.is_active, TRUE) = v_active)
      AND (v_search IS NULL OR TRIM(v_search) = '' OR
           CASE v_column
               WHEN 'name' THEN mu.name ILIKE '%' || v_search || '%'
               WHEN 'email' THEN mu.email ILIKE '%' || v_search || '%'
               WHEN 'mobile' THEN mu.mobile_number ILIKE '%' || v_search || '%'
               WHEN 'role' THEN ur.name ILIKE '%' || v_search || '%'
               WHEN 'active' THEN
                   CASE
                       WHEN TRIM(LOWER(v_search)) IN ('true', '1', 't', 'yes', 'y') THEN COALESCE(mu.is_active, TRUE) = TRUE
                       WHEN TRIM(LOWER(v_search)) IN ('false', '0', 'f', 'no', 'n') THEN COALESCE(mu.is_active, TRUE) = FALSE
                       ELSE FALSE
                   END
               ELSE (
                   mu.name ILIKE '%' || v_search || '%' OR
                   mu.email ILIKE '%' || v_search || '%' OR
                   mu.mobile_number ILIKE '%' || v_search || '%' OR
                   cm_city.name ILIKE '%' || v_search || '%'
               )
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
        SELECT DISTINCT ON (mu.id)
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            ur.name AS user_role_name,
            mu.street,
            COALESCE(cm_city.name, '') AS city,
            COALESCE(sm.name, '') AS state,
            COALESCE(sm.name, '') AS state_name,
            COALESCE(mu.is_active, TRUE) AS is_active,
            COALESCE(mu.is_cloakroom_invited, FALSE) AS is_cloakroom_invited,
            mu.two_factor_authentication,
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
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN mobile_users_industry_rel rel ON rel.mobile_user_id = mu.id
        LEFT JOIN industry fs ON fs.id = COALESCE(rel.industry_id, mu.industry_id)
        LEFT JOIN user_role ur ON ur.id = COALESCE(rel.user_role_id, mu.user_role_id)
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN state_master sm ON sm.id = mu.state_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN account_account aa_rec ON aa_rec.id = mu.account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = mu.account_payable_id
        WHERE (v_industry_id IS NULL OR rel.industry_id = v_industry_id)
          AND (v_client_type_id IS NULL OR mu.type_id = v_client_type_id)
          AND COALESCE(mu.is_fuel_customer, FALSE) = FALSE
          AND COALESCE(mu.is_fuel_vendor, FALSE) = FALSE
          AND (v_id IS NULL OR mu.id = v_id)
          AND (v_active IS NULL OR COALESCE(mu.is_active, TRUE) = v_active)
          AND (v_search IS NULL OR TRIM(v_search) = '' OR
               CASE v_column
                   WHEN 'name' THEN mu.name ILIKE '%' || v_search || '%'
                   WHEN 'email' THEN mu.email ILIKE '%' || v_search || '%'
                   WHEN 'mobile' THEN mu.mobile_number ILIKE '%' || v_search || '%'
                   WHEN 'role' THEN ur.name ILIKE '%' || v_search || '%'
                   WHEN 'active' THEN
                       CASE
                           WHEN TRIM(LOWER(v_search)) IN ('true', '1', 't', 'yes', 'y') THEN COALESCE(mu.is_active, TRUE) = TRUE
                           WHEN TRIM(LOWER(v_search)) IN ('false', '0', 'f', 'no', 'n') THEN COALESCE(mu.is_active, TRUE) = FALSE
                           ELSE FALSE
                       END
                   ELSE (
                       mu.name ILIKE '%' || v_search || '%' OR
                       mu.email ILIKE '%' || v_search || '%' OR
                       mu.mobile_number ILIKE '%' || v_search || '%' OR
                       cm_city.name ILIKE '%' || v_search || '%'
                   )
               END
          )
        ORDER BY mu.id DESC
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


---------------------------- Get Client User Form ----------------------------
DROP PROCEDURE IF EXISTS public.get_client_user_form;
CREATE OR REPLACE PROCEDURE public.get_client_user_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'rec_id')::INT;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            mu.type_id,
            ut.name AS type_name,
            mu.industry_id,
            fs.name AS industry_name,
            mu.user_role_id,
            ur.name AS user_role_name,
            mu.street,
            mu.city_id,
            COALESCE(cm_city.name, '') AS city,
            COALESCE(cm_city.name, '') AS city_name,
            mu.state_id,
            mu.country_id,
            mu.is_active,
            mu.is_dealer,
            mu.is_fuel_customer,
            mu.is_fuel_vendor,
            mu.two_factor_authentication,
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
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN industry fs ON mu.industry_id = fs.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN account_account aa_rec ON aa_rec.id = mu.account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = mu.account_payable_id
        WHERE mu.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'User record not found.');
    END IF;
END;
$BODY$;


DROP PROCEDURE IF EXISTS public.create_client_user;
CREATE OR REPLACE PROCEDURE public.create_client_user(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    fs_id INT := (local_result->>'industry_id')::INT;
    user_name VARCHAR := (local_result->>'name')::VARCHAR;
    user_email VARCHAR := (local_result->>'email')::varchar;
    mobile_num VARCHAR := (local_result->>'mobile_number')::VARCHAR;
    user_street VARCHAR := (local_result->>'street')::VARCHAR;
    user_city_id INT := COALESCE((local_result->>'city_id')::INT, (local_result->>'city')::INT);
	v_user_role_id INT := (local_result->>'user_role_id')::INT;
	active BOOLEAN := COALESCE((local_result->>'is_active')::BOOLEAN, true);
    user_state_id INT := (local_result->>'state_id')::INT;
	v_is_dealer BOOLEAN := COALESCE((local_result->>'is_dealer')::BOOLEAN, false);
	v_is_fuel_customer BOOLEAN := COALESCE((local_result->>'is_fuel_customer')::BOOLEAN, false);
	v_is_fuel_vendor BOOLEAN := COALESCE((local_result->>'is_fuel_vendor')::BOOLEAN, false);
	v_is_super_user BOOLEAN := COALESCE((local_result->>'is_super_user')::BOOLEAN, false);
    user_type_str VARCHAR := (local_result->>'user_type')::VARCHAR;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_credit_limit FLOAT := COALESCE((local_result->>'credit_limit')::FLOAT, 0.0);
    v_apply_credit BOOLEAN := COALESCE((local_result->>'apply_credit')::BOOLEAN, false);
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
    country_id INT;
    tid INT;
    v_new_user_id INT;
    v_existing_id INT;
BEGIN
	SELECT id INTO country_id FROM country_master WHERE LOWER(name) = 'india';

    IF user_type_str IS NOT NULL AND TRIM(user_type_str) != '' THEN
        SELECT id INTO tid FROM user_type WHERE LOWER(name) = LOWER(TRIM(user_type_str)) LIMIT 1;
    END IF;

    IF tid IS NULL THEN
        SELECT id INTO tid FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;
    END IF;

    SELECT id INTO v_existing_id FROM mobile_users WHERE LOWER(email) = LOWER(user_email) LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
        IF fs_id IS NOT NULL THEN
            IF EXISTS (SELECT 1 FROM mobile_users_industry_rel WHERE mobile_user_id = v_existing_id AND industry_id = fs_id) THEN
                result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User already exist with same email');
                RETURN;
            END IF;
        ELSE
            result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User already exist with same email');
            RETURN;
        END IF;

        v_new_user_id := v_existing_id;
    ELSE
        IF v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
            result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
            RETURN;
        END IF;

        IF v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
            result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
            RETURN;
        END IF;

        INSERT INTO mobile_users
        (name, industry_id, email, mobile_number, user_role_id, street, state_id, country_id, city_id, is_active, is_dealer, is_fuel_customer, is_fuel_vendor, type_id, two_factor_authentication, profile_id, credit_limit, apply_credit, account_receivable_id, account_payable_id)
        VALUES
        (user_name, fs_id, user_email, mobile_num, v_user_role_id, user_street, user_state_id, country_id, user_city_id, active, v_is_dealer, v_is_fuel_customer, v_is_fuel_vendor, tid, FALSE, v_profile_id, v_credit_limit, v_apply_credit, CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END, CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END)
        RETURNING id INTO v_new_user_id;
    END IF;

    IF fs_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM mobile_users_industry_rel WHERE mobile_user_id = v_new_user_id AND industry_id = fs_id) THEN
            UPDATE mobile_users_industry_rel
            SET user_role_id = COALESCE(v_user_role_id, user_role_id)
            WHERE mobile_user_id = v_new_user_id AND industry_id = fs_id;
        ELSE
            INSERT INTO mobile_users_industry_rel (industry_id, mobile_user_id, user_role_id)
            VALUES (fs_id, v_new_user_id, v_user_role_id);
        END IF;
    END IF;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'message', 'User created successfully.',
        'data', JSON_BUILD_OBJECT('id', v_new_user_id)
    );
END;
$BODY$;


---------------------------- Create Client Customer / Vendor ----------------------------
DROP PROCEDURE IF EXISTS public.create_client_customer;
CREATE OR REPLACE PROCEDURE public.create_client_customer(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    fs_id INT := (local_result->>'industry_id')::INT;
    user_name VARCHAR := (local_result->>'name')::VARCHAR;
    user_email VARCHAR := (local_result->>'email')::VARCHAR;
    mobile_num VARCHAR := (local_result->>'mobile_number')::VARCHAR;
    user_street VARCHAR := (local_result->>'street')::VARCHAR;
    user_city_id INT := (local_result->>'city_id')::INT;
    user_state_id INT := (local_result->>'state_id')::INT;
    v_is_fuel_customer BOOLEAN := COALESCE((local_result->>'is_fuel_customer')::BOOLEAN, FALSE);
    v_is_default_customer BOOLEAN := COALESCE((local_result->>'is_default_customer')::BOOLEAN, FALSE);
    v_is_fuel_vendor BOOLEAN := COALESCE((local_result->>'is_fuel_vendor')::BOOLEAN, FALSE);
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_credit_limit FLOAT := COALESCE((local_result->>'credit_limit')::FLOAT, 0.0);
    v_apply_credit BOOLEAN := COALESCE((local_result->>'apply_credit')::BOOLEAN, FALSE);
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
    country_id INT;
    tid INT;
    v_new_id INT;
    v_existing_id INT;
    v_existing_is_cust BOOLEAN;
    v_existing_is_vend BOOLEAN;
    v_success_message VARCHAR;
BEGIN
    IF user_email IS NULL OR TRIM(user_email) = '' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Email address is required.');
        RETURN;
    END IF;

    IF v_account_receivable_id IS NOT NULL AND v_account_receivable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_receivable_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_receivable_id.');
        RETURN;
    END IF;

    IF v_account_payable_id IS NOT NULL AND v_account_payable_id > 0 AND NOT EXISTS (SELECT 1 FROM account_account WHERE id = v_account_payable_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid account_payable_id.');
        RETURN;
    END IF;

    SELECT id INTO country_id FROM country_master WHERE LOWER(name) = 'india' LIMIT 1;
    SELECT id INTO tid FROM user_type WHERE LOWER(name) = 'client' LIMIT 1;

    SELECT id, is_fuel_customer, is_fuel_vendor
    INTO v_existing_id, v_existing_is_cust, v_existing_is_vend
    FROM mobile_users
    WHERE LOWER(email) = LOWER(user_email) AND industry_id = fs_id
    LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
        IF v_is_fuel_customer AND v_existing_is_cust IS TRUE THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer already exists with this email address at this station.');
            RETURN;
        END IF;

        IF v_is_fuel_vendor AND v_existing_is_vend IS TRUE THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Vendor already exists with this email address at this station.');
            RETURN;
        END IF;

        UPDATE mobile_users SET
            name = COALESCE(user_name, name),
            mobile_number = COALESCE(mobile_num, mobile_number),
            street = COALESCE(user_street, street),
            state_id = COALESCE(user_state_id, state_id),
            city_id = COALESCE(user_city_id, city_id),
            is_fuel_customer = CASE WHEN v_is_fuel_customer THEN TRUE ELSE is_fuel_customer END,
            is_default_customer = COALESCE((local_result->>'is_default_customer')::BOOLEAN, is_default_customer),
            is_fuel_vendor = CASE WHEN v_is_fuel_vendor THEN TRUE ELSE is_fuel_vendor END,
            credit_limit = COALESCE((local_result->>'credit_limit')::FLOAT, credit_limit),
            apply_credit = COALESCE((local_result->>'apply_credit')::BOOLEAN, apply_credit),
            profile_id = COALESCE(v_profile_id, profile_id),
            account_receivable_id = CASE WHEN local_result ? 'account_receivable_id' THEN (CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END) ELSE account_receivable_id END,
            account_payable_id = CASE WHEN local_result ? 'account_payable_id' THEN (CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END) ELSE account_payable_id END
        WHERE id = v_existing_id;

        IF v_is_fuel_customer THEN
            v_success_message := 'Customer created successfully.';
        ELSIF v_is_fuel_vendor THEN
            v_success_message := 'Vendor created successfully.';
        ELSE
            v_success_message := 'Record updated successfully.';
        END IF;

        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'message', v_success_message,
            'data', jsonb_build_object('id', v_existing_id)
        );
        RETURN;
    ELSE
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
            is_default_customer,
            is_fuel_vendor,
            credit_limit,
            apply_credit,
            type_id,
            profile_id,
            account_receivable_id,
            account_payable_id
        ) VALUES (
            user_name,
            fs_id,
            user_email,
            mobile_num,
            user_street,
            user_state_id,
            country_id,
            user_city_id,
            FALSE,
            FALSE,
            v_is_fuel_customer,
            v_is_default_customer,
            v_is_fuel_vendor,
            v_credit_limit,
            v_apply_credit,
            tid,
            v_profile_id,
            CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END,
            CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END
        )
        RETURNING id INTO v_new_id;

        IF v_is_fuel_customer THEN
            v_success_message := 'Customer created successfully.';
        ELSIF v_is_fuel_vendor THEN
            v_success_message := 'Vendor created successfully.';
        ELSE
            v_success_message := 'Record created successfully.';
        END IF;

        result := jsonb_build_object(
            'code', 0,
            'status', true,
            'message', v_success_message,
            'data', jsonb_build_object('id', v_new_id)
        );
        RETURN;
    END IF;
END;
$BODY$;


---------------------------- Update Client Customer / Vendor ----------------------------
DROP PROCEDURE IF EXISTS public.update_client_customer;
CREATE OR REPLACE PROCEDURE public.update_client_customer(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSONB := COALESCE(result::jsonb, '{}'::jsonb);
    v_id INT := (local_result->>'id')::INT;
    fs_id INT := (local_result->>'industry_id')::INT;
    user_name VARCHAR := (local_result->>'name')::VARCHAR;
    -- user_email VARCHAR := (local_result->>'email')::VARCHAR;
    mobile_num VARCHAR := (local_result->>'mobile_number')::VARCHAR;
    user_street VARCHAR := (local_result->>'street')::VARCHAR;
    user_city_id INT := (local_result->>'city_id')::INT;
    user_state_id INT := (local_result->>'state_id')::INT;
    v_is_fuel_customer BOOLEAN := (local_result->>'is_fuel_customer')::BOOLEAN;
    v_is_default_customer BOOLEAN := (local_result->>'is_default_customer')::BOOLEAN;
    v_is_fuel_vendor BOOLEAN := (local_result->>'is_fuel_vendor')::BOOLEAN;
    v_is_active BOOLEAN := (local_result->>'is_active')::BOOLEAN;
    v_profile_id INT := (local_result->>'profile_id')::INT;
    v_credit_limit FLOAT := (local_result->>'credit_limit')::FLOAT;
    v_apply_credit BOOLEAN := (local_result->>'apply_credit')::BOOLEAN;
    v_account_receivable_id INT := (local_result->>'account_receivable_id')::INT;
    v_account_payable_id INT := (local_result->>'account_payable_id')::INT;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer record not found.');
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

    UPDATE mobile_users
    SET
        name = COALESCE(user_name, name),
        -- email = COALESCE(user_email, email),
        mobile_number = COALESCE(mobile_num, mobile_number),
        street = COALESCE(user_street, street),
        city_id = CASE WHEN user_city_id = 0 THEN NULL ELSE COALESCE(user_city_id, city_id) END,
        state_id = CASE WHEN user_state_id = 0 THEN NULL ELSE COALESCE(user_state_id, state_id) END,
        is_fuel_customer = COALESCE(v_is_fuel_customer, is_fuel_customer),
        is_default_customer = COALESCE(v_is_default_customer, is_default_customer),
        is_fuel_vendor = COALESCE(v_is_fuel_vendor, is_fuel_vendor),
        is_active = COALESCE(v_is_active, is_active),
        credit_limit = COALESCE(v_credit_limit, credit_limit),
        apply_credit = COALESCE(v_apply_credit, apply_credit),
        industry_id = CASE WHEN fs_id = 0 THEN NULL ELSE COALESCE(fs_id, industry_id) END,
        profile_id = CASE WHEN v_profile_id = 0 THEN NULL ELSE COALESCE(v_profile_id, profile_id) END,
        account_receivable_id = CASE WHEN local_result ? 'account_receivable_id' THEN (CASE WHEN v_account_receivable_id <= 0 THEN NULL ELSE v_account_receivable_id END) ELSE account_receivable_id END,
        account_payable_id = CASE WHEN local_result ? 'account_payable_id' THEN (CASE WHEN v_account_payable_id <= 0 THEN NULL ELSE v_account_payable_id END) ELSE account_payable_id END
    WHERE id = v_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Client customer updated successfully.'
    );
END;
$BODY$;


---------------------------- Get Client Customer / Vendor List ----------------------------
DROP PROCEDURE IF EXISTS public.get_client_customer_list;
CREATE OR REPLACE PROCEDURE public.get_client_customer_list(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := (local_result->>'id')::INT;
    fs_id INT := (local_result->>'industry_id')::INT;
    search_word TEXT := TRIM(COALESCE(local_result->>'search_word', local_result->>'search', ''));
    column_name TEXT := TRIM(COALESCE(local_result->>'column', ''));
    v_is_fuel_customer BOOLEAN := (local_result->>'is_fuel_customer')::BOOLEAN;
    v_is_fuel_vendor BOOLEAN := (local_result->>'is_fuel_vendor')::BOOLEAN;
    v_active BOOLEAN := (local_result->>'active')::BOOLEAN;
    v_limit INT := COALESCE((local_result->>'limit')::INT, 80);
    v_page INT := COALESCE((local_result->>'page')::INT, 1);
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_offset INT;
    v_total_records INT;
    v_total_pages INT;
    v_records JSONB;
BEGIN
    v_offset := (v_page - 1) * v_limit;

    SELECT COUNT(mu.id) INTO v_total_records
    FROM mobile_users mu
    LEFT JOIN user_type ut ON ut.id = mu.type_id
    LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
    WHERE (v_id IS NULL OR mu.id = v_id)
      AND (fs_id IS NULL OR mu.industry_id = fs_id)
      AND (v_active IS NULL OR mu.is_active = v_active)
      AND (COALESCE(v_is_fuel_customer, FALSE) = FALSE OR mu.is_fuel_customer = TRUE)
      AND (COALESCE(v_is_fuel_vendor, FALSE) = FALSE OR mu.is_fuel_vendor = TRUE)
      AND (
        COALESCE(v_is_fuel_customer, FALSE) = TRUE OR COALESCE(v_is_fuel_vendor, FALSE) = TRUE OR mu.is_fuel_customer = TRUE OR mu.is_fuel_vendor = TRUE
      )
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
            COALESCE(mu.is_active, TRUE) AS is_active,
            COALESCE(mu.is_fuel_customer, FALSE) AS is_fuel_customer,
            COALESCE(mu.is_fuel_vendor, FALSE) AS is_fuel_vendor,
            COALESCE(mu.is_default_customer, FALSE) AS is_default_customer,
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
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN state_master sm ON sm.id = mu.state_id
        LEFT JOIN country_master cm ON cm.id = mu.country_id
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
        WHERE (v_id IS NULL OR mu.id = v_id)
          AND (fs_id IS NULL OR mu.industry_id = fs_id)
          AND (COALESCE(v_is_fuel_customer, FALSE) = FALSE OR mu.is_fuel_customer = TRUE)
          AND (COALESCE(v_is_fuel_vendor, FALSE) = FALSE OR mu.is_fuel_vendor = TRUE)
          AND (
            COALESCE(v_is_fuel_customer, FALSE) = TRUE OR COALESCE(v_is_fuel_vendor, FALSE) = TRUE OR mu.is_fuel_customer = TRUE OR mu.is_fuel_vendor = TRUE
          )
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


---------------------------- Get Client Customer / Vendor Form ----------------------------
DROP PROCEDURE IF EXISTS public.get_client_customer_form;
CREATE OR REPLACE PROCEDURE public.get_client_customer_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'rec_id')::INT,
        (local_result->>'id')::INT
    );
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    form_data JSONB;
BEGIN
    SELECT jsonb_build_object(
        'id', mu.id,
        'name', mu.name,
        'email', mu.email,
        'mobile_number', mu.mobile_number,
        'street', mu.street,
        'city_id', mu.city_id,
        'city', COALESCE(cm_city.name, ''),
        'city_name', COALESCE(cm_city.name, ''),
        'state_id', mu.state_id,
        'state_name', COALESCE(sm.name, ''),
        'country_id', mu.country_id,
        'country_name', COALESCE(cm.name, ''),
        'industry_id', mu.industry_id,
        'industry_name', COALESCE(fs.name, ''),
        'is_fuel_customer', COALESCE(mu.is_fuel_customer, FALSE),
        'is_default_customer', COALESCE(mu.is_default_customer, FALSE),
        'is_fuel_vendor', COALESCE(mu.is_fuel_vendor, FALSE),
        'is_active', COALESCE(mu.is_active, TRUE),
        'is_cloakroom_invited', COALESCE(mu.is_cloakroom_invited, FALSE),
        'credit_limit', COALESCE(mu.credit_limit, 0.0),
        'apply_credit', COALESCE(mu.apply_credit, FALSE),
        'total_due_amount', GREATEST(COALESCE(due_agg.total_inv_due, 0.0) - COALESCE(pmt_agg.total_unalloc_pmt, 0.0), 0.0),
        'account_receivable_id', mu.account_receivable_id,
        'account_receivable_name', aa_rec.name,
        'account_receivable_code', aa_rec.code,
        'account_payable_id', mu.account_payable_id,
        'account_payable_name', aa_pay.name,
        'account_payable_code', aa_pay.code,
        'image_url', CASE
            WHEN mu.profile_id IS NOT NULL AND a.file_path IS NOT NULL THEN
                CASE
                    WHEN iurl = '' THEN a.file_path
                    WHEN iurl LIKE '%/' THEN iurl || a.file_path
                    ELSE iurl || '/' || a.file_path
                END
            ELSE NULL
        END
    ) INTO form_data
    FROM mobile_users mu
    LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
    LEFT JOIN state_master sm ON sm.id = mu.state_id
    LEFT JOIN country_master cm ON cm.id = mu.country_id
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
    WHERE mu.id = v_id;

    IF form_data IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer record not found.');
    ELSE
        result := jsonb_build_object('code', 0, 'status', true, 'data', form_data);
    END IF;
END;
$BODY$;


---------------------------- Delete Client Customer / Vendor ----------------------------
DROP PROCEDURE IF EXISTS public.delete_client_customer;
CREATE OR REPLACE PROCEDURE public.delete_client_customer(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'rec_id')::INT,
        (local_result->>'id')::INT
    );
    v_req_is_customer BOOLEAN := (local_result->>'is_customer')::BOOLEAN;
    v_req_is_vendor BOOLEAN := (local_result->>'is_vendor')::BOOLEAN;
    v_is_vend BOOLEAN;
    v_is_cust BOOLEAN;
BEGIN
    IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer record not found.');
        RETURN;
    END IF;

    SELECT is_fuel_vendor, is_fuel_customer INTO v_is_vend, v_is_cust FROM mobile_users WHERE id = v_id;

    IF COALESCE(v_req_is_customer, FALSE) IS TRUE THEN
        IF v_is_vend IS TRUE THEN
            UPDATE mobile_users SET is_fuel_customer = FALSE WHERE id = v_id;
        ELSE
            DELETE FROM mobile_users WHERE id = v_id;
        END IF;
    ELSIF COALESCE(v_req_is_vendor, FALSE) IS TRUE THEN
        IF v_is_cust IS TRUE THEN
            UPDATE mobile_users SET is_fuel_vendor = FALSE WHERE id = v_id;
        ELSE
            DELETE FROM mobile_users WHERE id = v_id;
        END IF;
    ELSE
        -- Default to full delete
        DELETE FROM mobile_users WHERE id = v_id;
    END IF;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Record has been deleted successfully!');
END;
$BODY$;


---------------------------- Create Vendor ----------------------------
DROP PROCEDURE IF EXISTS public.create_vendor;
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
    SELECT id INTO country_id FROM country_master WHERE LOWER(name) = 'india' LIMIT 1;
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


---------------------------- Get Vendor List ----------------------------
DROP PROCEDURE IF EXISTS public.get_vendor_list;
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
    LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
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
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN state_master sm ON sm.id = mu.state_id
        LEFT JOIN country_master cm ON cm.id = mu.country_id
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


---------------------------- Get Mobile User Due Amount ----------------------------
DROP PROCEDURE IF EXISTS public.get_mobile_user_due_amount;
CREATE OR REPLACE PROCEDURE public.get_mobile_user_due_amount(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'mobile_user_id')::INT,
        (local_result->>'rec_id')::INT,
        (local_result->>'id')::INT
    );
    v_user_name VARCHAR;
    v_credit_limit FLOAT := 0.0;
    v_apply_credit BOOLEAN := FALSE;
    v_total_invoiced FLOAT := 0.0;
    v_total_paid FLOAT := 0.0;
    v_total_due FLOAT := 0.0;
    v_unallocated_payment FLOAT := 0.0;
    v_net_due FLOAT := 0.0;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Mobile User ID is required.');
        RETURN;
    END IF;

    SELECT name, COALESCE(credit_limit, 0.0), COALESCE(apply_credit, FALSE)
    INTO v_user_name, v_credit_limit, v_apply_credit
    FROM mobile_users WHERE id = v_id;

    IF v_user_name IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Mobile User record not found.');
        RETURN;
    END IF;

    SELECT
        COALESCE(SUM(inv_sums.total_amount), 0.0),
        COALESCE(SUM(COALESCE(alloc.total_paid, 0.0)), 0.0),
        COALESCE(SUM(GREATEST(inv_sums.total_amount - COALESCE(alloc.total_paid, 0.0), 0.0)), 0.0)
    INTO v_total_invoiced, v_total_paid, v_total_due
    FROM account_move m
    JOIN account_move_state ams ON ams.id = m.state_id
    JOIN (
        SELECT move_id, SUM(subtotal) AS total_amount
        FROM account_move_line
        GROUP BY move_id
    ) inv_sums ON inv_sums.move_id = m.id
    LEFT JOIN public.v_account_move_paid_totals alloc ON alloc.move_id = m.id
    WHERE m.mobile_user_id = v_id
      AND LOWER(TRIM(ams.name)) = 'confirmed';

    SELECT COALESCE(SUM(GREATEST(p.amount - COALESCE(alloc.total_allocated, 0.0), 0.0)), 0.0)
    INTO v_unallocated_payment
    FROM account_payment p
    LEFT JOIN public.v_account_payment_allocated_totals alloc ON alloc.payment_id = p.id
    WHERE p.mobile_user_id = v_id;

    v_net_due := GREATEST(v_total_due - v_unallocated_payment, 0.0);

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'mobile_user_id', v_id,
            'mobile_user_name', v_user_name,
            'total_invoiced_amount', v_total_invoiced,
            'total_paid_amount', v_total_paid,
            'total_due_amount', v_net_due,
            'unallocated_payment_amount', v_unallocated_payment,
            'net_due_amount', v_net_due,
            'credit_limit', v_credit_limit,
            'apply_credit', v_apply_credit
        )
    );
END;
$BODY$;


---------------------------- Get Vendor Dropdown List ----------------------------
DROP PROCEDURE IF EXISTS public.get_vendor_dropdown_list;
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


---------------------------- Get Mobile User Form ----------------------------
DROP PROCEDURE IF EXISTS public.get_mobile_user_form;
CREATE OR REPLACE PROCEDURE public.get_mobile_user_form(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := COALESCE(
        (local_result->>'rec_id')::INT,
        (local_result->>'id')::INT,
        (local_result->>'user_id')::INT,
        (local_result->>'mobile_user_id')::INT
    );
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    v_record JSONB;
BEGIN
    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Mobile User ID is required.');
        RETURN;
    END IF;

    SELECT to_jsonb(t) INTO v_record
    FROM (
        SELECT
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            mu.user_role_id,
            ur.name AS user_role_name,
            mu.street,
            mu.city_id,
            COALESCE(cm_city.name, '') AS city,
            COALESCE(cm_city.name, '') AS city_name,
            mu.state_id,
            sm.name AS state_name,
            mu.country_id,
            cm.name AS country_name,
            mu.account_receivable_id,
            aa_rec.name AS account_receivable_name,
            aa_rec.code AS account_receivable_code,
            mu.account_payable_id,
            aa_pay.name AS account_payable_name,
            aa_pay.code AS account_payable_code,
            COALESCE(mu.is_active, FALSE) AS is_active,
            COALESCE(mu.credit_limit, 0.0) AS credit_limit,
            COALESCE(mu.apply_credit, FALSE) AS apply_credit,
            COALESCE(mu.reporting_company_name, '') AS reporting_company_name,
            COALESCE(mu.reporting_phone, '') AS reporting_phone,
            COALESCE(mu.reporting_email, '') AS reporting_email,
            COALESCE(mu.reporting_gst_number, '') AS reporting_gst_number,
            COALESCE(mu.reporting_vat_number, '') AS reporting_vat_number,
            COALESCE(mu.reporting_cin_number, '') AS reporting_cin_number,
            mu.reporting_logo_id,
            CASE
                WHEN mu.reporting_logo_id IS NOT NULL AND a_logo.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a_logo.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a_logo.file_path
                        ELSE iurl || '/' || a_logo.file_path
                    END
                ELSE NULL
            END AS reporting_logo_url,
            mu.reporting_watermark_logo_id,
            CASE
                WHEN mu.reporting_watermark_logo_id IS NOT NULL AND a_watermark.file_path IS NOT NULL THEN
                    CASE
                        WHEN iurl = '' THEN a_watermark.file_path
                        WHEN iurl LIKE '%/' THEN iurl || a_watermark.file_path
                        ELSE iurl || '/' || a_watermark.file_path
                    END
                ELSE NULL
            END AS reporting_watermark_logo_url,
            COALESCE(mu.reporting_theme_color, '#063bea') AS reporting_theme_color,
            COALESCE(NULLIF(TRIM(mu.reporting_label_color), ''), '#0f172a') AS reporting_label_color,
            COALESCE(NULLIF(TRIM(mu.reporting_value_color), ''), '#212529') AS reporting_value_color,
            COALESCE(NULLIF(TRIM(mu.reporting_table_header_color), ''), '#ffffff') AS reporting_table_header_color,
            COALESCE(mu.reporting_street, '') AS reporting_street,
            mu.reporting_city_id,
            COALESCE(cm_rep_city.name, '') AS reporting_city_name,
            mu.reporting_state_id,
            COALESCE(sm_rep.name, '') AS reporting_state_name,
            mu.reporting_country_id,
            COALESCE(cm_rep.name, '') AS reporting_country_name,
            COALESCE(mu.reporting_pincode, '') AS reporting_pincode,
            GREATEST(COALESCE(due_agg.total_inv_due, 0.0) - COALESCE(pmt_agg.total_unalloc_pmt, 0.0), 0.0) AS total_due_amount,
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
        LEFT JOIN user_type ut ON mu.type_id = ut.id
        LEFT JOIN user_role ur ON mu.user_role_id = ur.id
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN state_master sm ON sm.id = mu.state_id
        LEFT JOIN country_master cm ON cm.id = mu.country_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN attachments a_logo ON mu.reporting_logo_id = a_logo.id
        LEFT JOIN attachments a_watermark ON mu.reporting_watermark_logo_id = a_watermark.id
        LEFT JOIN city_master cm_rep_city ON cm_rep_city.id = mu.reporting_city_id
        LEFT JOIN state_master sm_rep ON sm_rep.id = mu.reporting_state_id
        LEFT JOIN country_master cm_rep ON cm_rep.id = mu.reporting_country_id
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
        WHERE mu.id = v_id
    ) t;

    IF v_record IS NOT NULL THEN
        result := jsonb_build_object('code', 0, 'status', true, 'data', v_record);
    ELSE
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Mobile User record not found.');
    END IF;
END;
$BODY$;


---------------------------- Get Industry Customers Dropdown ----------------------------
DROP PROCEDURE IF EXISTS public.get_industry_customers;
CREATE OR REPLACE PROCEDURE public.get_industry_customers(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    customers_data JSON;
BEGIN
    IF v_industry_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    SELECT COALESCE(json_agg(t), '[]'::json) INTO customers_data
    FROM (
        SELECT DISTINCT ON (mu.id)
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            mu.industry_id,
            mu.account_receivable_id,
            aa_rec.name AS account_receivable_name,
            aa_rec.code AS account_receivable_code,
            mu.account_payable_id,
            aa_pay.name AS account_payable_name,
            aa_pay.code AS account_payable_code,
            COALESCE(mu.is_fuel_customer, FALSE) AS is_fuel_customer,
            COALESCE(mu.is_default_customer, FALSE) AS is_default_customer,
            COALESCE(mu.is_fuel_vendor, FALSE) AS is_fuel_vendor,
            COALESCE(mu.is_active, TRUE) AS is_active,
            COALESCE(mu.credit_limit, 0.0) AS credit_limit,
            COALESCE(mu.apply_credit, FALSE) AS apply_credit,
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
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN account_account aa_rec ON aa_rec.id = mu.account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = mu.account_payable_id
        WHERE mu.industry_id = v_industry_id
          AND COALESCE(mu.is_fuel_customer, FALSE) = TRUE
        --   AND COALESCE(mu.is_fuel_vendor, FALSE) = FALSE
          AND (ut.name IS NULL OR LOWER(ut.name) = 'client')
        ORDER BY mu.id, mu.name ASC
    ) t;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true, 'data', COALESCE(customers_data, '[]'::json));
END;
$BODY$;


---------------------------- Get Industry Vendors Dropdown ----------------------------
DROP PROCEDURE IF EXISTS public.get_industry_vendors;
CREATE OR REPLACE PROCEDURE public.get_industry_vendors(
    INOUT result JSON
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_industry_id INT := (local_result->>'industry_id')::INT;
    iurl TEXT := COALESCE(local_result ->> 'image_url', '');
    vendors_data JSON;
BEGIN
    IF v_industry_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    SELECT COALESCE(json_agg(t), '[]'::json) INTO vendors_data
    FROM (
        SELECT DISTINCT ON (mu.id)
            mu.id,
            mu.name,
            mu.email,
            mu.mobile_number,
            mu.industry_id,
            mu.account_receivable_id,
            aa_rec.name AS account_receivable_name,
            aa_rec.code AS account_receivable_code,
            mu.account_payable_id,
            aa_pay.name AS account_payable_name,
            aa_pay.code AS account_payable_code,
            COALESCE(mu.is_fuel_customer, FALSE) AS is_fuel_customer,
            COALESCE(mu.is_fuel_vendor, FALSE) AS is_fuel_vendor,
            COALESCE(mu.is_active, TRUE) AS is_active,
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
        LEFT JOIN city_master cm_city ON cm_city.id = mu.city_id
        LEFT JOIN attachments a ON mu.profile_id = a.id
        LEFT JOIN account_account aa_rec ON aa_rec.id = mu.account_receivable_id
        LEFT JOIN account_account aa_pay ON aa_pay.id = mu.account_payable_id
        WHERE mu.industry_id = v_industry_id
        --   AND COALESCE(mu.is_fuel_customer, FALSE) = FALSE
          AND COALESCE(mu.is_fuel_vendor, FALSE) = TRUE
          AND (ut.name IS NULL OR LOWER(ut.name) = 'client')
        ORDER BY mu.id, mu.name ASC
    ) t;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true, 'data', COALESCE(vendors_data, '[]'::json));
END;
$BODY$;


---------------------------- Delete Industry User Relation ----------------------------
DROP PROCEDURE IF EXISTS public.delete_industry_user;
CREATE OR REPLACE PROCEDURE public.delete_industry_user(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_user_id INT := COALESCE((local_result->>'user_id')::INT, (local_result->>'rec_id')::INT);
    v_fs_id INT := (local_result->>'industry_id')::INT;
BEGIN
    IF v_user_id IS NULL OR v_user_id <= 0 THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User ID is required.');
        RETURN;
    END IF;

    IF v_fs_id IS NULL OR v_fs_id <= 0 THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    -- Delete relation from relation table
    DELETE FROM mobile_users_industry_rel
    WHERE mobile_user_id = v_user_id AND industry_id = v_fs_id;

    -- Unset industry_id on mobile_users ONLY IF it matches v_fs_id
    UPDATE mobile_users
    SET industry_id = NULL
    WHERE id = v_user_id AND industry_id = v_fs_id;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true, 'message', 'Fuel station user relation removed successfully.');
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_my_profile;
CREATE OR REPLACE PROCEDURE public.get_my_profile(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSON := result;
    v_user_id int;
    v_industry_id int;
    v_image_url text;
    v_user_record record;
BEGIN
    v_user_id := (local_input->>'user_id')::int;
    v_industry_id := (local_input->>'industry_id')::int;
    v_image_url := (local_input->>'image_url')::text;

    IF v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User ID is required.');
        RETURN;
    END IF;

    -- Fetch user details
    SELECT
        mu.id,
        mu.name,
        mu.email,
        mu.mobile_number,
        mu.street,
        mu.city_id,
        c.name as city_name,
        mu.state_id,
        s.name as state_name,
        mu.country_id,
        co.name as country_name,
        mu.profile_id,
        CASE
            WHEN a.file_path IS NOT NULL THEN
                CASE
                    WHEN COALESCE(v_image_url, '') = '' THEN a.file_path
                    WHEN v_image_url LIKE '%/' THEN v_image_url || a.file_path
                    ELSE v_image_url || '/' || a.file_path
                END
            ELSE NULL
        END as image_url,
        ur.id as user_role_id,
        ur.name as user_role_name,
        COALESCE(mu.reporting_company_name, '') as reporting_company_name,
        COALESCE(mu.reporting_phone, '') as reporting_phone,
        COALESCE(mu.reporting_email, '') as reporting_email,
        COALESCE(mu.reporting_gst_number, '') as reporting_gst_number,
        COALESCE(mu.reporting_vat_number, '') as reporting_vat_number,
        COALESCE(mu.reporting_cin_number, '') as reporting_cin_number,
        mu.reporting_logo_id,
        CASE
            WHEN a_logo.file_path IS NOT NULL THEN
                CASE
                    WHEN COALESCE(v_image_url, '') = '' THEN a_logo.file_path
                    WHEN v_image_url LIKE '%/' THEN v_image_url || a_logo.file_path
                    ELSE v_image_url || '/' || a_logo.file_path
                END
            ELSE NULL
        END as reporting_logo_url,
        COALESCE(mu.reporting_theme_color, '#063bea') as reporting_theme_color,
        COALESCE(mu.reporting_street, '') as reporting_street,
        mu.reporting_city_id,
        c_rep.name as reporting_city_name,
        mu.reporting_state_id,
        s_rep.name as reporting_state_name,
        mu.reporting_country_id,
        co_rep.name as reporting_country_name,
        COALESCE(mu.reporting_pincode, '') as reporting_pincode
    INTO v_user_record
    FROM public.mobile_users mu
    LEFT JOIN public.attachments a ON mu.profile_id = a.id
    LEFT JOIN public.attachments a_logo ON mu.reporting_logo_id = a_logo.id
    LEFT JOIN public.city_master c ON mu.city_id = c.id
    LEFT JOIN public.state_master s ON mu.state_id = s.id
    LEFT JOIN public.country_master co ON mu.country_id = co.id
    LEFT JOIN public.city_master c_rep ON mu.reporting_city_id = c_rep.id
    LEFT JOIN public.state_master s_rep ON mu.reporting_state_id = s_rep.id
    LEFT JOIN public.country_master co_rep ON mu.reporting_country_id = co_rep.id
    LEFT JOIN public.mobile_users_industry_rel mufsr ON mu.id = mufsr.mobile_user_id AND mufsr.industry_id = v_industry_id
    LEFT JOIN public.user_role ur ON mufsr.user_role_id = ur.id
    WHERE mu.id = v_user_id;

    IF NOT FOUND THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User not found.');
        RETURN;
    END IF;

    result := JSON_BUILD_OBJECT(
        'code', 0,
        'status', true,
        'data', JSON_BUILD_OBJECT(
            'id', v_user_record.id,
            'name', v_user_record.name,
            'email', v_user_record.email,
            'mobile_number', v_user_record.mobile_number,
            'street', v_user_record.street,
            'city_id', v_user_record.city_id,
            'city_name', v_user_record.city_name,
            'state_id', v_user_record.state_id,
            'state_name', v_user_record.state_name,
            'country_id', v_user_record.country_id,
            'country_name', v_user_record.country_name,
            'image_url', v_user_record.image_url,
            'user_role_id', v_user_record.user_role_id,
            'user_role_name', v_user_record.user_role_name,
            'reporting_company_name', v_user_record.reporting_company_name,
            'reporting_phone', v_user_record.reporting_phone,
            'reporting_email', v_user_record.reporting_email,
            'reporting_gst_number', v_user_record.reporting_gst_number,
            'reporting_vat_number', v_user_record.reporting_vat_number,
            'reporting_cin_number', v_user_record.reporting_cin_number,
            'reporting_logo_id', v_user_record.reporting_logo_id,
            'reporting_logo_url', v_user_record.reporting_logo_url,
            'reporting_theme_color', v_user_record.reporting_theme_color,
            'reporting_street', v_user_record.reporting_street,
            'reporting_city_id', v_user_record.reporting_city_id,
            'reporting_city_name', v_user_record.reporting_city_name,
            'reporting_state_id', v_user_record.reporting_state_id,
            'reporting_state_name', v_user_record.reporting_state_name,
            'reporting_country_id', v_user_record.reporting_country_id,
            'reporting_country_name', v_user_record.reporting_country_name,
            'reporting_pincode', v_user_record.reporting_pincode
        )
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.update_my_profile;
CREATE OR REPLACE PROCEDURE public.update_my_profile(
    INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_input JSONB := result;
    v_user_id int;
    v_name text;
    v_mobile_number text;
    v_street text;
    v_city_id int;
    v_state_id int;
    v_country_id int;
    v_profile_id int;
    v_reporting_company_name text;
    v_reporting_phone text;
    v_reporting_email text;
    v_reporting_gst_number text;
    v_reporting_vat_number text;
    v_reporting_cin_number text;
    v_reporting_logo_id int;
    v_reporting_theme_color text;
    v_reporting_label_color text;
    v_reporting_value_color text;
    v_reporting_street text;
    v_reporting_city_id int;
    v_reporting_state_id int;
    v_reporting_country_id int;
    v_reporting_pincode text;
BEGIN
    v_user_id := (local_input->>'user_id')::int;
    v_name := local_input->>'name';
    v_mobile_number := local_input->>'mobile_number';
    v_street := local_input->>'street';

    -- 0 (or an empty string) means "no value": the reference is cleared below.
    -- Without NULLIF, clients sending placeholder ids (e.g. country_id: 0) would
    -- violate the master-table foreign keys and fail the whole update.
    v_city_id := NULLIF(NULLIF(local_input->>'city_id', '')::int, 0);
    v_state_id := NULLIF(NULLIF(local_input->>'state_id', '')::int, 0);
    v_country_id := NULLIF(NULLIF(local_input->>'country_id', '')::int, 0);
    v_profile_id := NULLIF(NULLIF(local_input->>'profile_id', '')::int, 0);

    IF local_input ? 'reporting_company_name' THEN
        v_reporting_company_name := local_input->>'reporting_company_name';
    END IF;
    IF local_input ? 'reporting_phone' THEN
        v_reporting_phone := local_input->>'reporting_phone';
    END IF;
    IF local_input ? 'reporting_email' THEN
        v_reporting_email := local_input->>'reporting_email';
    END IF;
    IF local_input ? 'reporting_gst_number' THEN
        v_reporting_gst_number := local_input->>'reporting_gst_number';
    END IF;
    IF local_input ? 'reporting_vat_number' THEN
        v_reporting_vat_number := local_input->>'reporting_vat_number';
    END IF;
    IF local_input ? 'reporting_cin_number' THEN
        v_reporting_cin_number := local_input->>'reporting_cin_number';
    END IF;
    IF local_input ? 'reporting_logo_id' THEN
        v_reporting_logo_id := NULLIF(NULLIF(local_input->>'reporting_logo_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_theme_color' THEN
        v_reporting_theme_color := local_input->>'reporting_theme_color';
    END IF;
    IF local_input ? 'reporting_label_color' THEN
        v_reporting_label_color := local_input->>'reporting_label_color';
    END IF;
    IF local_input ? 'reporting_value_color' THEN
        v_reporting_value_color := local_input->>'reporting_value_color';
    END IF;
    IF local_input ? 'reporting_street' THEN
        v_reporting_street := local_input->>'reporting_street';
    END IF;
    IF local_input ? 'reporting_city_id' THEN
        v_reporting_city_id := NULLIF(NULLIF(local_input->>'reporting_city_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_state_id' THEN
        v_reporting_state_id := NULLIF(NULLIF(local_input->>'reporting_state_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_country_id' THEN
        v_reporting_country_id := NULLIF(NULLIF(local_input->>'reporting_country_id', '')::int, 0);
    END IF;
    IF local_input ? 'reporting_pincode' THEN
        v_reporting_pincode := local_input->>'reporting_pincode';
    END IF;

    IF v_user_id IS NULL THEN
        result := JSON_BUILD_OBJECT('code', 1, 'status', false, 'message', 'User ID is required.');
        RETURN;
    END IF;

    UPDATE public.mobile_users SET
        name = COALESCE(v_name, name),
        mobile_number = COALESCE(v_mobile_number, mobile_number),
        street = COALESCE(v_street, street),
        city_id = CASE WHEN local_input ? 'city_id' THEN v_city_id ELSE city_id END,
        state_id = CASE WHEN local_input ? 'state_id' THEN v_state_id ELSE state_id END,
        country_id = CASE WHEN local_input ? 'country_id' THEN v_country_id ELSE country_id END,
        profile_id = CASE WHEN local_input ? 'profile_id' THEN v_profile_id ELSE profile_id END,
        reporting_company_name = CASE WHEN local_input ? 'reporting_company_name' THEN v_reporting_company_name ELSE reporting_company_name END,
        reporting_phone = CASE WHEN local_input ? 'reporting_phone' THEN v_reporting_phone ELSE reporting_phone END,
        reporting_email = CASE WHEN local_input ? 'reporting_email' THEN v_reporting_email ELSE reporting_email END,
        reporting_gst_number = CASE WHEN local_input ? 'reporting_gst_number' THEN v_reporting_gst_number ELSE reporting_gst_number END,
        reporting_vat_number = CASE WHEN local_input ? 'reporting_vat_number' THEN v_reporting_vat_number ELSE reporting_vat_number END,
        reporting_cin_number = CASE WHEN local_input ? 'reporting_cin_number' THEN v_reporting_cin_number ELSE reporting_cin_number END,
        reporting_logo_id = CASE WHEN local_input ? 'reporting_logo_id' THEN v_reporting_logo_id ELSE reporting_logo_id END,
        reporting_theme_color = CASE WHEN local_input ? 'reporting_theme_color' THEN v_reporting_theme_color ELSE reporting_theme_color END,
        reporting_label_color = CASE WHEN local_input ? 'reporting_label_color' THEN v_reporting_label_color ELSE reporting_label_color END,
        reporting_value_color = CASE WHEN local_input ? 'reporting_value_color' THEN v_reporting_value_color ELSE reporting_value_color END,
        reporting_street = CASE WHEN local_input ? 'reporting_street' THEN v_reporting_street ELSE reporting_street END,
        reporting_city_id = CASE WHEN local_input ? 'reporting_city_id' THEN v_reporting_city_id ELSE reporting_city_id END,
        reporting_state_id = CASE WHEN local_input ? 'reporting_state_id' THEN v_reporting_state_id ELSE reporting_state_id END,
        reporting_country_id = CASE WHEN local_input ? 'reporting_country_id' THEN v_reporting_country_id ELSE reporting_country_id END,
        reporting_pincode = CASE WHEN local_input ? 'reporting_pincode' THEN v_reporting_pincode ELSE reporting_pincode END
    WHERE id = v_user_id;

    result := JSON_BUILD_OBJECT('code', 0, 'status', true, 'message', 'Profile updated successfully.');
END;
$BODY$;



-- Customer-level Chart of Accounts loader. Kept separate from the existing
-- Industry initial-template procedure to preserve its current behavior.
DROP PROCEDURE IF EXISTS public.save_customer_chart_of_accounts;
CREATE OR REPLACE PROCEDURE public.save_customer_chart_of_accounts(
    INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
    v_customer_id INT := (local_result ->> 'customer_id')::INT;
    v_chart_of_accounts JSONB := local_result -> 'chart_of_accounts';
    v_account_map JSONB := '{}'::JSONB;
    v_source_account_id TEXT;
    v_new_account_id INT;
    v_default_key TEXT;
    v_default_account_id TEXT;
    v_has_customer_accounts BOOLEAN;
    l_elem JSONB;
BEGIN
    IF v_customer_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer ID is required.');
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM mobile_users WHERE id = v_customer_id) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Customer not found.');
        RETURN;
    END IF;

    -- Serialize loads per customer, so simultaneous requests cannot duplicate the COA.
    PERFORM pg_advisory_xact_lock(hashtext('customer_chart_of_accounts_' || v_customer_id::TEXT));

    SELECT EXISTS (
        SELECT 1 FROM account_account WHERE customer_id = v_customer_id
    ) INTO v_has_customer_accounts;

    IF EXISTS (
        SELECT 1
        FROM mobile_users mu
        WHERE mu.id = v_customer_id
          AND (
              mu.default_sales_account_id IS NOT NULL
              OR mu.default_purchase_account_id IS NOT NULL
              OR mu.default_account_receivable_id IS NOT NULL
              OR mu.default_account_payable_id IS NOT NULL
              OR mu.default_account_tax_received_id IS NOT NULL
              OR mu.default_account_tax_paid_id IS NOT NULL
              OR mu.default_payment_account_id IS NOT NULL
              OR mu.default_inventory_account_id IS NOT NULL
              OR mu.default_cogs_account_id IS NOT NULL
          )
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Chart of Accounts is already loaded for this customer.');
        RETURN;
    END IF;

    IF v_chart_of_accounts IS NULL OR jsonb_typeof(v_chart_of_accounts) <> 'array' OR jsonb_array_length(v_chart_of_accounts) = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Chart of Accounts template data is required.');
        RETURN;
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_chart_of_accounts) AS template_account(elem)
        WHERE NULLIF(COALESCE(elem->>'id', elem->>'temp_id'), '') IS NULL
    ) OR EXISTS (
        SELECT NULLIF(COALESCE(elem->>'id', elem->>'temp_id'), '')
        FROM jsonb_array_elements(v_chart_of_accounts) AS template_account(elem)
        GROUP BY NULLIF(COALESCE(elem->>'id', elem->>'temp_id'), '')
        HAVING COUNT(*) > 1
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Chart of Accounts template rows must have unique id or temp_id values.');
        RETURN;
    END IF;

    -- Submitted defaults must refer to an account in the supplied account list.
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
        v_default_account_id := local_result->>v_default_key;
        IF v_default_account_id IS NOT NULL AND NOT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(v_chart_of_accounts) AS template_account(elem)
            WHERE COALESCE(elem->>'id', elem->>'temp_id') = v_default_account_id
        ) THEN
            result := jsonb_build_object(
                'code', 1,
                'status', false,
                'message', 'Selected ' || v_default_key || ' is not part of the supplied Chart of Accounts.'
            );
            RETURN;
        END IF;
    END LOOP;

    FOR l_elem IN SELECT * FROM jsonb_array_elements(v_chart_of_accounts)
    LOOP
        v_source_account_id := COALESCE(l_elem->>'id', l_elem->>'temp_id');
        IF v_source_account_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Every Chart of Accounts template row must include id or temp_id.');
            RETURN;
        END IF;

        IF v_has_customer_accounts THEN
            IF v_source_account_id !~ '^[0-9]+$' THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected account does not belong to this customer.');
                RETURN;
            END IF;

            IF NOT EXISTS (
                SELECT 1
                FROM account_account customer_account
                WHERE customer_account.id = v_source_account_id::INT
                  AND customer_account.customer_id = v_customer_id
            ) THEN
                result := jsonb_build_object('code', 1, 'status', false, 'message', 'Selected account does not belong to this customer.');
                RETURN;
            END IF;

            -- Existing customer COA: retain account rows and use their IDs for defaults.
            v_new_account_id := v_source_account_id::INT;
        ELSE
            -- No customer COA yet: copy the selected template accounts first.
            INSERT INTO account_account(code, name, account_type_id, customer_id, is_template, report_group)
            VALUES (
                (l_elem->>'code')::VARCHAR,
                (l_elem->>'name')::VARCHAR,
                (l_elem->>'account_type_id')::INT,
                v_customer_id,
                FALSE,
                (SELECT src.report_group FROM account_account src WHERE src.id = v_source_account_id)
            ) RETURNING id INTO v_new_account_id;
        END IF;

        v_account_map := v_account_map || jsonb_build_object(v_source_account_id, v_new_account_id);
    END LOOP;

    UPDATE mobile_users
    SET default_sales_account_id = COALESCE((v_account_map->>(local_result->>'default_sales_account_id'))::INT, default_sales_account_id),
        default_purchase_account_id = COALESCE((v_account_map->>(local_result->>'default_purchase_account_id'))::INT, default_purchase_account_id),
        default_account_receivable_id = COALESCE((v_account_map->>(local_result->>'default_account_receivable_id'))::INT, default_account_receivable_id),
        default_account_payable_id = COALESCE((v_account_map->>(local_result->>'default_account_payable_id'))::INT, default_account_payable_id),
        default_account_tax_received_id = COALESCE((v_account_map->>(local_result->>'default_account_tax_received_id'))::INT, default_account_tax_received_id),
        default_account_tax_paid_id = COALESCE((v_account_map->>(local_result->>'default_account_tax_paid_id'))::INT, default_account_tax_paid_id),
        default_payment_account_id = COALESCE((v_account_map->>(local_result->>'default_payment_account_id'))::INT, default_payment_account_id),
        default_inventory_account_id = COALESCE((v_account_map->>(local_result->>'default_inventory_account_id'))::INT, default_inventory_account_id),
        default_cogs_account_id = COALESCE((v_account_map->>(local_result->>'default_cogs_account_id'))::INT, default_cogs_account_id)
    WHERE id = v_customer_id;

    result := jsonb_build_object('code', 0, 'status', true, 'message', 'Customer default accounts saved successfully.');
END;
$BODY$;

-- Get Customer Default Accounts
DROP PROCEDURE IF EXISTS public.get_customer_default_accounts;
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

-- Update Customer Default Accounts
DROP PROCEDURE IF EXISTS public.update_customer_default_accounts;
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



-- Read-only Partner Ledger built from existing accounting journal lines.
DROP PROCEDURE IF EXISTS public.get_client_partners(JSON);
CREATE OR REPLACE PROCEDURE public.get_client_partners(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_industry_ids_json JSONB;
    v_industry_ids INT[] := ARRAY[]::INT[];
    v_data JSONB;
BEGIN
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
        SELECT 1 FROM jsonb_array_elements(v_industry_ids_json) AS requested_station(value)
        WHERE jsonb_typeof(value) <> 'number' OR (value #>> '{}') !~ '^[1-9][0-9]*$'
    ) THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'industry_ids must contain only positive integer IDs.');
        RETURN;
    END IF;

    BEGIN
        SELECT ARRAY_AGG(DISTINCT station_id::INT ORDER BY station_id::INT)
        INTO v_industry_ids
        FROM jsonb_array_elements_text(v_industry_ids_json) AS requested_station(station_id);
    EXCEPTION WHEN numeric_value_out_of_range THEN
        result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'industry_ids contains an invalid Industry ID.');
        RETURN;
    END;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', partner.id,
        'name', partner.name,
        'is_fuel_customer', COALESCE(partner.is_fuel_customer, FALSE),
        'is_fuel_vendor', COALESCE(partner.is_fuel_vendor, FALSE)
    ) ORDER BY LOWER(COALESCE(partner.name, '')), partner.id), '[]'::JSONB)
    INTO v_data
    FROM (
        SELECT DISTINCT mu.id, mu.name, mu.is_fuel_customer, mu.is_fuel_vendor
        FROM mobile_users mu
        WHERE mu.industry_id = ANY(v_industry_ids)
          AND (COALESCE(mu.is_fuel_customer, FALSE) OR COALESCE(mu.is_fuel_vendor, FALSE))
    ) partner;

    result := jsonb_build_object('code', 0, 'status', TRUE, 'data', v_data);
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', FALSE, 'message', 'Unable to retrieve partner list.');
END;
$BODY$;

-- Read-only Admin Partner Ledger partner list across all Admin customers and vendors.
DROP PROCEDURE IF EXISTS public.get_admin_partners(JSON);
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

DROP PROCEDURE IF EXISTS public.get_partner_ledger(JSONB);
DROP PROCEDURE IF EXISTS public.get_partner_ledger(JSON);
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

-- Read-only Admin Partner Ledger across all Admin customer and vendor transactions.
-- Admin partner ledger: recognises direct journal entries and netting-off journal entries.
DROP PROCEDURE IF EXISTS public.get_admin_partner_ledger(JSONB);
DROP PROCEDURE IF EXISTS public.get_admin_partner_ledger(JSON);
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


-- ============================================================================
-- Admin Partner Ledger: overdue statement (Download / adjustment preview)
-- Mirrors public.get_client_overdue_statement accounting rules for the
-- Admin accounting scope: cross-station, manual Direct Journal Entries only
-- (no client Industry operational transactions) and Admin partner types.
-- ============================================================================
DROP PROCEDURE IF EXISTS public.get_admin_overdue_statement(JSONB);
DROP PROCEDURE IF EXISTS public.get_admin_overdue_statement(JSON);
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
    LEFT JOIN city_master city_master ON city_master.id = partner.city_id
    LEFT JOIN state_master state_master ON state_master.id = partner.state_id
    LEFT JOIN country_master country_master ON country_master.id = partner.country_id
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
