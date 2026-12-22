-- ==========================================================
-- Schema Preparation for email_template
-- ==========================================================
CREATE TABLE IF NOT EXISTS public.email_template (
    id SERIAL PRIMARY KEY,
    name VARCHAR(150) NOT NULL,
    code VARCHAR(50) NOT NULL,
    type VARCHAR(50) NOT NULL,
    template_scope VARCHAR(20),
    subject VARCHAR(255) NOT NULL DEFAULT '',
    body_html TEXT NOT NULL DEFAULT '',
    attach_pdf BOOLEAN NOT NULL DEFAULT TRUE,
    user_id INT REFERENCES public.mobile_users(id) ON DELETE CASCADE,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
);

ALTER TABLE public.email_template
    ADD COLUMN IF NOT EXISTS template_scope VARCHAR(20);

-- Before scopes existed, global templates were used as client fallbacks.
UPDATE public.email_template
SET template_scope = 'client'
WHERE user_id IS NULL AND template_scope IS NULL;

CREATE INDEX IF NOT EXISTS idx_email_template_code ON public.email_template(code);
CREATE INDEX IF NOT EXISTS idx_email_template_type ON public.email_template(type);
CREATE INDEX IF NOT EXISTS idx_email_template_user_id ON public.email_template(user_id);

-- Invoice reminder templates reuse this table with type = 'invoice_reminder'.
-- reminders are many per scope (one per day offset / tone / language).
ALTER TABLE public.email_template
    ADD COLUMN IF NOT EXISTS reminder_direction VARCHAR(10);

ALTER TABLE public.email_template
    ADD COLUMN IF NOT EXISTS days_offset INT;

-- Delivery channels: at least one must be enabled (email and/or Cloakroom chat).
ALTER TABLE public.email_template
    ADD COLUMN IF NOT EXISTS send_email BOOLEAN DEFAULT TRUE;

ALTER TABLE public.email_template
    ADD COLUMN IF NOT EXISTS send_cloakroom BOOLEAN DEFAULT FALSE;

UPDATE public.email_template
SET send_email = TRUE
WHERE type = 'invoice_reminder'
  AND COALESCE(send_email, FALSE) = FALSE
  AND COALESCE(send_cloakroom, FALSE) = FALSE;

CREATE INDEX IF NOT EXISTS idx_email_template_reminder
    ON public.email_template(type, template_scope)
    WHERE type = 'invoice_reminder';

-- ==========================================================
-- Default System Master Seed Templates (user_id IS NULL)
-- ==========================================================
INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT
    'Customer Invoice Default',
    'customer_invoice',
    'invoice',
    'client',
    'Tax Invoice {{invoice_number}} from {{industry_name}}',
    '<p>Dear <span class="erp-variable" data-var="customer_name">{{customer_name}}</span>,</p><p>Please find attached your invoice <span class="erp-variable" data-var="invoice_number">{{invoice_number}}</span> dated <span class="erp-variable" data-var="invoice_date">{{invoice_date}}</span> from <span class="erp-variable" data-var="industry_name">{{industry_name}}</span>, <span class="erp-variable" data-var="industry_city">{{industry_city}}</span>.</p><p>Total Untaxed Amount: <span class="erp-variable" data-var="total_untaxed_amount">{{total_untaxed_amount}}</span><br>Total Amount: <span class="erp-variable" data-var="total_amount">{{total_amount}}</span></p><p>Thank you for your business!</p><p>Sincerely,<br><span class="erp-variable" data-var="industry_name">{{industry_name}}</span></p>',
    TRUE,
    NULL,
    TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM public.email_template
    WHERE type = 'invoice' AND template_scope = 'client' AND user_id IS NULL
);

INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT
    'Vendor Bill Default',
    'vendor_bill',
    'bill',
    'client',
    'Bill Reference {{bill_number}} - {{industry_name}}',
    '<p>Dear <span class="erp-variable" data-var="vendor_name">{{vendor_name}}</span>,</p><p>Regarding your bill <span class="erp-variable" data-var="bill_number">{{bill_number}}</span> dated <span class="erp-variable" data-var="bill_date">{{bill_date}}</span> for <span class="erp-variable" data-var="industry_name">{{industry_name}}</span>, <span class="erp-variable" data-var="industry_city">{{industry_city}}</span>.</p><p>Total Untaxed Amount: <span class="erp-variable" data-var="total_untaxed_amount">{{total_untaxed_amount}}</span><br>Total Amount: <span class="erp-variable" data-var="total_amount">{{total_amount}}</span></p><p>Best regards,<br><span class="erp-variable" data-var="industry_name">{{industry_name}}</span></p>',
    TRUE,
    NULL,
    TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM public.email_template
    WHERE type = 'bill' AND template_scope = 'client' AND user_id IS NULL
);

INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT 'Client Payment Default', 'customer_payment', 'payment', 'client',
       'Payment {{payment_number}} from {{industry_name}}',
       '<p>Dear {{partner_name}},</p><p>We recorded your {{payment_direction}} payment of {{payment_amount}} on {{payment_date}}.</p><p>Payment method: {{payment_method}}</p><p>Regards,<br>{{industry_name}}</p>',
       TRUE, NULL, TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM public.email_template
    WHERE type = 'payment' AND template_scope = 'client' AND user_id IS NULL
);

INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT 'Client Overdue Default', 'customer_overdue', 'overdue', 'client',
       'Overdue Statement - {{industry_name}}',
       '<p>Dear {{partner_name}},</p><p>Please find attached your overdue statement for your reference.</p><p>As of {{statement_date}}, your total overdue amount is <strong>{{overdue_amount}}</strong>.</p><p>Kindly review the attached statement and arrange payment of the overdue amount at your earliest convenience.</p><p>If payment has already been made, please share the payment details for our records.</p><p>Thank you for your cooperation.</p><p>Best regards,<br>{{industry_name}}</p>',
       TRUE, NULL, TRUE
WHERE NOT EXISTS (
    SELECT 1 FROM public.email_template
    WHERE type = 'overdue' AND template_scope = 'client' AND user_id IS NULL
);

-- Separate Admin editor defaults. They can be customized independently from client fallback templates.
INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT 'Admin Invoice Default', 'admin_invoice', 'invoice', 'admin',
       'Admin Invoice {{invoice_number}}',
       '<p>Invoice {{invoice_number}} dated {{invoice_date}}.</p><p>Customer: {{customer_name}}</p><p>Total: {{total_amount}}</p>',
       TRUE, NULL, TRUE
WHERE NOT EXISTS (SELECT 1 FROM public.email_template WHERE type = 'invoice' AND template_scope = 'admin' AND user_id IS NULL);

INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT 'Admin Bill Default', 'admin_bill', 'bill', 'admin',
       'Admin Bill {{bill_number}}',
       '<p>Bill {{bill_number}} dated {{bill_date}}.</p><p>Vendor: {{vendor_name}}</p><p>Total: {{total_amount}}</p>',
       TRUE, NULL, TRUE
WHERE NOT EXISTS (SELECT 1 FROM public.email_template WHERE type = 'bill' AND template_scope = 'admin' AND user_id IS NULL);

INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
SELECT 'Admin Payment Default', 'admin_payment', 'payment', 'admin',
       'Payment {{payment_number}} from {{industry_name}}',
       '<p>Payment {{payment_number}} for {{partner_name}}.</p><p>{{payment_direction}} payment: {{payment_amount}} on {{payment_date}} via {{payment_method}}.</p>',
       TRUE, NULL, TRUE
WHERE NOT EXISTS (SELECT 1 FROM public.email_template WHERE type = 'payment' AND template_scope = 'admin' AND user_id IS NULL);


-- ==========================================================
-- 1. Get Admin Email Template (Invoice, Bill, or Payment by Scope)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_admin_email_template;
CREATE OR REPLACE PROCEDURE public.get_admin_email_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_type VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'type', 'invoice')));
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'admin')));
    v_move_id INT := NULLIF(local_result ->> 'move_id', '')::INT;
    v_template RECORD;
    v_vars JSONB;
    v_due_date VARCHAR;
    v_due_amount VARCHAR;
    v_industry_name VARCHAR;
BEGIN
    -- Normalize type
    IF v_type NOT IN ('invoice', 'bill', 'payment', 'overdue') THEN
        v_type := 'invoice';
    END IF;

    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'template_scope must be either admin or client.');
        RETURN;
    END IF;

    IF v_type = 'overdue' AND v_template_scope = 'admin' THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Overdue email templates are only available for client scope.');
        RETURN;
    END IF;

    -- Fetch the global template for the requested document type and scope.
    SELECT id, name, code, type, subject, body_html, attach_pdf, is_active
    INTO v_template
    FROM public.email_template
    WHERE type = v_type
      AND template_scope = v_template_scope
      AND user_id IS NULL
    ORDER BY id ASC
    LIMIT 1;

    -- Include live due values when the caller supplies an invoice or bill move ID.
    IF v_move_id IS NOT NULL THEN
        SELECT
            COALESCE(TO_CHAR(due.due_date, 'YYYY-MM-DD'), TO_CHAR(m.move_date, 'YYYY-MM-DD'), ''),
            TO_CHAR(
                GREATEST(COALESCE(lines.amount_total, 0.00) - COALESCE(paid.total_paid, 0.00), 0.00),
                'FM999,999,990.00'
            ),
            COALESCE(fs.name, '')
        INTO v_due_date, v_due_amount, v_industry_name
        FROM public.account_move m
        LEFT JOIN public.industry fs ON fs.id = m.industry_id
        LEFT JOIN (
            SELECT move_id, SUM(COALESCE(subtotal, 0.00)) AS amount_total
            FROM public.account_move_line
            WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
            GROUP BY move_id
        ) lines ON lines.move_id = m.id
        LEFT JOIN public.v_account_move_paid_totals paid ON paid.move_id = m.id
        LEFT JOIN (
            SELECT move_id, MIN(date_maturity) AS due_date
            FROM public.account_move_line
            WHERE date_maturity IS NOT NULL
            GROUP BY move_id
        ) due ON due.move_id = m.id
        WHERE m.id = v_move_id;
    END IF;

    -- Define variable registry for Admin. Payment variables match the fields
    -- exposed by get_account_payment_form (with direction derived from is_out).
    IF v_type = 'payment' THEN
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'partner_name', 'label', 'Partner Name', 'group', 'Partner', 'sample', 'Partner Customer'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
            jsonb_build_object('key', 'payment_number', 'label', 'Payment Number', 'group', 'Payment', 'sample', 'PMT/2026/00001'),
            jsonb_build_object('key', 'payment_date', 'label', 'Payment Date', 'group', 'Payment', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'payment_direction', 'label', 'Payment Direction', 'group', 'Payment', 'sample', 'Incoming'),
            jsonb_build_object('key', 'payment_status', 'label', 'Payment Status', 'group', 'Payment', 'sample', 'Posted'),
            jsonb_build_object('key', 'payment_method', 'label', 'Payment Method', 'group', 'Payment', 'sample', 'Cash'),
            jsonb_build_object('key', 'payment_amount', 'label', 'Payment Amount', 'group', 'Financials', 'sample', '10,000.00'),
            jsonb_build_object('key', 'allocated_amount', 'label', 'Allocated Amount', 'group', 'Financials', 'sample', '0.00'),
            jsonb_build_object('key', 'unallocated_amount', 'label', 'Unallocated Amount', 'group', 'Financials', 'sample', '10,000.00')
        );
    ELSIF v_type = 'overdue' THEN
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'partner_name', 'label', 'Partner Name', 'group', 'Partner', 'sample', 'Partner Customer'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry', 'value', v_industry_name),
            jsonb_build_object('key', 'statement_date', 'label', 'Statement Date', 'group', 'Overdue', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'overdue_amount', 'label', 'Overdue Amount', 'group', 'Financials', 'sample', '10,000.00')
        );
    ELSIF v_type = 'bill' THEN
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'vendor_name', 'label', 'Vendor Name', 'group', 'Vendor', 'sample', 'Aramco Fuel Supply'),
            jsonb_build_object('key', 'vendor_email', 'label', 'Vendor Email', 'group', 'Vendor', 'sample', 'vendor@example.com'),
            jsonb_build_object('key', 'vendor_phone', 'label', 'Vendor Phone', 'group', 'Vendor', 'sample', '+1 555-0188'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry', 'value', v_industry_name),
            jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'sample', 'Los Angeles'),
            jsonb_build_object('key', 'bill_number', 'label', 'Bill Number', 'group', 'Bill', 'sample', 'BILL-2026-0042'),
            jsonb_build_object('key', 'bill_date', 'label', 'Bill Date', 'group', 'Bill', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'due_date', 'label', 'Due Date', 'group', 'Bill', 'sample', '2026-12-18', 'value', v_due_date),
            jsonb_build_object('key', 'due_amount', 'label', 'Due Amount', 'group', 'Financials', 'sample', '4,500.00', 'value', v_due_amount),
            jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'sample', '4,500.00'),
            jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'sample', '3,913.04')
        );
    ELSE
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'customer_name', 'label', 'Customer Name', 'group', 'Customer', 'sample', 'John Doe'),
            jsonb_build_object('key', 'customer_email', 'label', 'Customer Email', 'group', 'Customer', 'sample', 'customer@example.com'),
            jsonb_build_object('key', 'customer_phone', 'label', 'Customer Phone', 'group', 'Customer', 'sample', '+1 555-0199'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry', 'value', v_industry_name),
            jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'sample', 'Los Angeles'),
            jsonb_build_object('key', 'invoice_number', 'label', 'Invoice Number', 'group', 'Invoice', 'sample', 'INV-2026-0001'),
            jsonb_build_object('key', 'invoice_date', 'label', 'Invoice Date', 'group', 'Invoice', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'due_date', 'label', 'Due Date', 'group', 'Invoice', 'sample', '2026-12-18', 'value', v_due_date),
            jsonb_build_object('key', 'due_amount', 'label', 'Due Amount', 'group', 'Financials', 'sample', '1,250.00', 'value', v_due_amount),
            jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'sample', '1,250.00'),
            jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'sample', '1,086.96')
        );
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'id', COALESCE(v_template.id, 0),
            'type', v_type,
            'template_scope', v_template_scope,
            'name', COALESCE(v_template.name, INITCAP(v_type) || ' Default'),
            'subject', COALESCE(v_template.subject, ''),
            'body_html', COALESCE(v_template.body_html, ''),
            'attach_pdf', COALESCE(v_template.attach_pdf, TRUE),
            'available_variables', v_vars
        )
    );
END;
$BODY$;


-- ==========================================================
-- 2. Save Admin Email Template (Upsert Master Template)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.save_admin_email_template;
CREATE OR REPLACE PROCEDURE public.save_admin_email_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_type VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'type', 'invoice')));
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'admin')));
    v_subject VARCHAR := COALESCE(local_result ->> 'subject', '');
    v_body_html TEXT := COALESCE(local_result ->> 'body_html', '');
    v_attach_pdf BOOLEAN := COALESCE((local_result ->> 'attach_pdf')::BOOLEAN, TRUE);
    v_id INT;
BEGIN
    IF v_type NOT IN ('invoice', 'bill', 'payment', 'overdue') THEN
        v_type := 'invoice';
    END IF;

    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'template_scope must be either admin or client.'
        );
        RETURN;
    END IF;

    IF v_type = 'overdue' AND v_template_scope = 'admin' THEN
        result := jsonb_build_object(
            'code', 1,
            'status', false,
            'message', 'Overdue email templates are only available for client scope.'
        );
        RETURN;
    END IF;

    SELECT id INTO v_id
    FROM public.email_template
    WHERE type = v_type
      AND template_scope = v_template_scope
      AND user_id IS NULL
    ORDER BY id ASC
    LIMIT 1;

    IF v_id IS NOT NULL THEN
        UPDATE public.email_template
        SET
            subject = v_subject,
            body_html = v_body_html,
            attach_pdf = v_attach_pdf,
            template_scope = v_template_scope,
            is_active = TRUE,
            updated_at = CURRENT_TIMESTAMP
        WHERE id = v_id;
    ELSE
        INSERT INTO public.email_template (name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active)
        VALUES (
            INITCAP(v_type) || ' Default',
            CASE WHEN v_template_scope = 'admin' THEN 'admin_' ELSE 'customer_' END || v_type,
            v_type,
            v_template_scope,
            v_subject,
            v_body_html,
            v_attach_pdf,
            NULL,
            TRUE
        )
        RETURNING id INTO v_id;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', v_id,
        'type', v_type,
        'template_scope', v_template_scope,
        'message', 'Email template saved successfully.'
    );
END;
$BODY$;


-- ==========================================================
-- 3. Get Prepared Email for Move (Invoice or Bill)
--    Supports:
--    - force_system_default: false (loads owner custom if exists, else system default)
--    - force_system_default: true (loads system default baseline with live values)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_prepared_invoice_bill_email;
CREATE OR REPLACE PROCEDURE public.get_prepared_invoice_bill_email(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_move_id INT := (local_result ->> 'move_id')::INT;
    v_template_type VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_type', 'invoice')));
    v_force_default BOOLEAN := COALESCE((local_result ->> 'force_system_default')::BOOLEAN, FALSE);
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'client')));
    v_fs_id INT := (local_result ->> 'industry_id')::INT;
    v_reminder_id INT := NULLIF(local_result ->> 'reminder_template_id', '')::INT;

    v_move RECORD;
    v_partner_name VARCHAR := '';
    v_partner_email VARCHAR := '';
    v_partner_phone VARCHAR := '';
    v_fs_name VARCHAR := '';
    v_fs_city VARCHAR := '';
    v_company_name VARCHAR := '';

    v_owner_id INT;
    v_template_id INT;
    v_template_name VARCHAR;
    v_template_attach_pdf BOOLEAN := TRUE;
    v_raw_subject TEXT := '';
    v_raw_body TEXT := '';
    v_is_customized BOOLEAN := FALSE;

    v_doc_number VARCHAR := '';
    v_doc_date VARCHAR := '';
    v_due_date VARCHAR := '';
    v_total_amount VARCHAR := '0.00';
    v_total_untaxed_amount VARCHAR := '0.00';
    v_untaxed_num NUMERIC := 0.00;
    v_due_amount VARCHAR := '0.00';
    v_days_until_due VARCHAR := '0';
    v_days_overdue VARCHAR := '0';
    v_overdue_amount VARCHAR := '0.00';
    v_due_delta INT := 0;

    v_rendered_subject TEXT;
    v_rendered_body TEXT;
    v_available_variables JSONB;
    v_rec_var RECORD;
BEGIN
    IF v_move_id IS NULL OR v_move_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Move ID is required.');
        RETURN;
    END IF;

    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid template scope.');
        RETURN;
    END IF;

    -- 1. Fetch move details
    SELECT
        m.id,
        m.name,
        m.ref,
        m.move_date,
        m.industry_id,
        m.subscription_id,
        m.mobile_user_id,
        COALESCE(sums.amount_total, 0.00) AS amount_total,
        COALESCE(sums.amount_untaxed, 0.00) AS amount_untaxed,
        GREATEST(COALESCE(sums.amount_total, 0.00) - COALESCE(pmt_sums.total_paid, 0.00), 0.00) AS amount_residual,
        amt.name AS move_type_name
    INTO v_move
    FROM public.account_move m
    LEFT JOIN public.account_move_type amt ON amt.id = m.type_id
    LEFT JOIN (
        SELECT
            move_id,
            SUM(COALESCE(untaxed_amount, 0.00)) AS amount_untaxed,
            SUM(COALESCE(subtotal, 0.00)) AS amount_total
        FROM public.account_move_line
        WHERE COALESCE(exclude_from_invoice_tab, FALSE) = FALSE
        GROUP BY move_id
    ) sums ON sums.move_id = m.id
    LEFT JOIN public.v_account_move_paid_totals pmt_sums ON pmt_sums.move_id = m.id
    WHERE m.id = v_move_id;

    IF v_move.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Move record not found.');
        RETURN;
    END IF;

    -- Admin invoice templates resolve their station through the invoice's
    -- linked subscription. Other scopes/types retain the move-level station.
    IF v_template_scope = 'admin' AND v_template_type = 'invoice' THEN
        SELECT s.industry_id
        INTO v_fs_id
        FROM public.subscriptions s
        WHERE s.id = v_move.subscription_id;
    ELSIF v_fs_id IS NULL OR v_fs_id <= 0 THEN
        v_fs_id := v_move.industry_id;
    END IF;

    -- Determine template type if not provided
    IF v_template_type IS NULL OR v_template_type = '' THEN
        IF LOWER(COALESCE(v_move.move_type_name, '')) IN ('bill', 'in_invoice', 'in_bill', 'vendor_bill') THEN
            v_template_type := 'bill';
        ELSE
            v_template_type := 'invoice';
        END IF;
    END IF;

    -- 2. Fetch Partner (Customer / Vendor) details
    IF v_move.mobile_user_id IS NOT NULL THEN
        SELECT
            COALESCE(NULLIF(TRIM(mu.name), ''), 'Customer/Vendor'),
            COALESCE(mu.email, ''),
            COALESCE(mu.mobile_number, '')
        INTO v_partner_name, v_partner_email, v_partner_phone
        FROM public.mobile_users mu
        WHERE mu.id = v_move.mobile_user_id;
    END IF;

    IF (v_partner_email IS NULL OR v_partner_email = '') AND v_move.mobile_user_id IS NOT NULL THEN
        SELECT
            COALESCE(NULLIF(TRIM(rp.name), ''), v_partner_name),
            COALESCE(rp.email, '')
        INTO v_partner_name, v_partner_email
        FROM public.res_partner rp
        WHERE rp.id = v_move.mobile_user_id;
    END IF;

    -- 3. Fetch Industry details (Station Name & City)
    IF v_fs_id IS NOT NULL THEN
        SELECT
            COALESCE(fs.name, ''),
            COALESCE(fcm.name, '')
        INTO v_fs_name, v_fs_city
        FROM public.industry fs
        LEFT JOIN public.city_master fcm ON fcm.id = fs.city_id
        WHERE fs.id = v_fs_id;
    END IF;

    -- 4. Fetch Company Settings name
    SELECT COALESCE(name, 'Nexora ERP')
    INTO v_company_name
    FROM public.settings
    LIMIT 1;

    -- 5. Format Financial & Date fields
    v_doc_number := COALESCE(NULLIF(TRIM(v_move.name), ''), NULLIF(TRIM(v_move.ref), ''), 'DOC-' || v_move.id::TEXT);
    v_doc_date := COALESCE(TO_CHAR(v_move.move_date, 'YYYY-MM-DD'), '');

    SELECT TO_CHAR(MIN(date_maturity), 'YYYY-MM-DD')
    INTO v_due_date
    FROM public.account_move_line
    WHERE move_id = v_move_id AND date_maturity IS NOT NULL;
    IF v_due_date IS NULL OR v_due_date = '' THEN
        v_due_date := v_doc_date;
    END IF;

    -- Reminder templates use these relative-day and overdue-amount variables.
    -- Mirrors the daily reminder cron: days are clamped at zero and the overdue
    -- amount is only populated once the invoice is past its due date.
    IF v_due_date IS NOT NULL AND v_due_date <> '' THEN
        v_due_delta := (v_due_date::DATE - CURRENT_DATE);
        v_days_until_due := GREATEST(v_due_delta, 0)::TEXT;
        v_days_overdue := GREATEST(-v_due_delta, 0)::TEXT;
        IF v_due_delta < 0 THEN
            v_overdue_amount := v_due_amount;
        END IF;
    END IF;

    v_total_amount := TO_CHAR(COALESCE(v_move.amount_total, 0.00), 'FM999,999,990.00');
    v_due_amount := TO_CHAR(COALESCE(v_move.amount_residual, 0.00), 'FM999,999,990.00');

    -- Compute Total Untaxed Amount
    v_untaxed_num := COALESCE(v_move.amount_untaxed, 0.00);
    IF v_untaxed_num = 0.00 THEN
        v_untaxed_num := COALESCE(v_move.amount_total, 0.00);
    END IF;
    v_total_untaxed_amount := TO_CHAR(v_untaxed_num, 'FM999,999,990.00');

    -- 6. Resolve Subscription Owner ID
    IF v_fs_id IS NOT NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;
    END IF;

    -- 7. Load Template
    -- Manual override: the Send Email modal may request an invoice overdue reminder template.
    -- Its subject/body are rendered in place of the default invoice template while every
    -- live invoice variable stays identical.
    IF v_reminder_id IS NOT NULL THEN
        IF v_template_type <> 'invoice' THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder templates can only be used for invoice emails.');
            RETURN;
        END IF;

        IF v_template_scope = 'admin' THEN
            SELECT et.id, et.name, et.subject, et.body_html, COALESCE(et.attach_pdf, TRUE), FALSE
            INTO v_template_id, v_template_name, v_raw_subject, v_raw_body, v_template_attach_pdf, v_is_customized
            FROM public.email_template et
            WHERE et.id = v_reminder_id
              AND et.type = 'invoice_reminder'
              AND et.template_scope = 'admin'
            LIMIT 1;
        ELSE
            -- Client reminders stay isolated per industry owner; owner rows shadow the
            -- global client defaults for the same schedule.
            SELECT et.id, et.name, et.subject, et.body_html, COALESCE(et.attach_pdf, TRUE),
                   COALESCE(et.user_id = v_owner_id, FALSE)
            INTO v_template_id, v_template_name, v_raw_subject, v_raw_body, v_template_attach_pdf, v_is_customized
            FROM public.email_template et
            WHERE et.id = v_reminder_id
              AND et.type = 'invoice_reminder'
              AND (
                  et.user_id = v_owner_id
                  OR (et.user_id IS NULL AND (et.template_scope = 'client' OR et.template_scope IS NULL))
              )
            LIMIT 1;
        END IF;

        IF v_template_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template not found for this station.');
            RETURN;
        END IF;
    -- If NOT forcing system default, check owner custom template first
    ELSIF v_template_scope = 'client' AND (NOT v_force_default) AND (v_owner_id IS NOT NULL) THEN
        SELECT id, name, subject, body_html, COALESCE(attach_pdf, TRUE), TRUE
        INTO v_template_id, v_template_name, v_raw_subject, v_raw_body, v_template_attach_pdf, v_is_customized
        FROM public.email_template
        WHERE type = v_template_type
          AND user_id = v_owner_id
          AND (template_scope = 'client' OR template_scope IS NULL)
          AND COALESCE(is_active, TRUE) IS TRUE
        ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id DESC
        LIMIT 1;
    END IF;

    -- Fallback to System Master template (user_id IS NULL)
    IF v_template_id IS NULL THEN
        SELECT id, name, subject, body_html, COALESCE(attach_pdf, TRUE), FALSE
        INTO v_template_id, v_template_name, v_raw_subject, v_raw_body, v_template_attach_pdf, v_is_customized
        FROM public.email_template
        WHERE type = v_template_type
          AND user_id IS NULL
          AND (
              (v_template_scope = 'admin' AND template_scope = 'admin')
              OR (v_template_scope = 'client' AND (template_scope = 'client' OR template_scope IS NULL))
          )
          AND COALESCE(is_active, TRUE) IS TRUE
        ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id ASC
        LIMIT 1;
    END IF;

    -- If still not found, provide standard fallback content
    IF v_template_id IS NULL THEN
        IF v_template_type = 'bill' THEN
            v_raw_subject := 'Vendor Bill {{bill_number}} from {{industry_name}}';
            v_raw_body := '<p>Dear {{vendor_name}},</p><p>Please find attached purchase bill <b>{{bill_number}}</b> for amount <b>{{total_amount}}</b> from {{industry_name}}.</p>';
        ELSE
            v_raw_subject := 'Tax Invoice {{invoice_number}} from {{industry_name}}';
            v_raw_body := '<p>Dear {{customer_name}},</p><p>Thank you for choosing {{industry_name}}.</p><p>Please find attached your invoice <b>{{invoice_number}}</b> for <b>{{total_amount}}</b>.</p>';
        END IF;
    END IF;

    -- 8. Build Variable Registry with Live Values (Strictly requested fields)
    IF v_template_type = 'bill' THEN
        v_available_variables := jsonb_build_array(
            jsonb_build_object('key', 'vendor_name', 'label', 'Vendor Name', 'group', 'Vendor', 'value', v_partner_name),
            jsonb_build_object('key', 'vendor_email', 'label', 'Vendor Email', 'group', 'Vendor', 'value', v_partner_email),
            jsonb_build_object('key', 'vendor_phone', 'label', 'Vendor Phone', 'group', 'Vendor', 'value', v_partner_phone),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'value', v_fs_name),
            jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'value', v_fs_city),
            jsonb_build_object('key', 'bill_number', 'label', 'Bill Number', 'group', 'Bill', 'value', v_doc_number),
            jsonb_build_object('key', 'bill_date', 'label', 'Bill Date', 'group', 'Bill', 'value', v_doc_date),
            jsonb_build_object('key', 'due_date', 'label', 'Due Date', 'group', 'Bill', 'value', v_due_date),
            jsonb_build_object('key', 'due_amount', 'label', 'Due Amount', 'group', 'Financials', 'value', v_due_amount),
            jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'value', v_total_amount),
            jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'value', v_total_untaxed_amount)
        );
    ELSE
        v_available_variables := jsonb_build_array(
            jsonb_build_object('key', 'customer_name', 'label', 'Customer Name', 'group', 'Customer', 'value', v_partner_name),
            jsonb_build_object('key', 'customer_email', 'label', 'Customer Email', 'group', 'Customer', 'value', v_partner_email),
            jsonb_build_object('key', 'customer_phone', 'label', 'Customer Phone', 'group', 'Customer', 'value', v_partner_phone),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'value', v_fs_name),
            jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'value', v_fs_city),
            jsonb_build_object('key', 'invoice_number', 'label', 'Invoice Number', 'group', 'Invoice', 'value', v_doc_number),
            jsonb_build_object('key', 'invoice_date', 'label', 'Invoice Date', 'group', 'Invoice', 'value', v_doc_date),
            jsonb_build_object('key', 'due_date', 'label', 'Due Date', 'group', 'Invoice', 'value', v_due_date),
            jsonb_build_object('key', 'days_until_due', 'label', 'Days Until Due', 'group', 'Invoice', 'value', v_days_until_due),
            jsonb_build_object('key', 'days_overdue', 'label', 'Days Overdue', 'group', 'Invoice', 'value', v_days_overdue),
            jsonb_build_object('key', 'due_amount', 'label', 'Due Amount', 'group', 'Financials', 'value', v_due_amount),
            jsonb_build_object('key', 'overdue_amount', 'label', 'Overdue Amount', 'group', 'Financials', 'value', v_overdue_amount),
            jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'value', v_total_amount),
            jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'value', v_total_untaxed_amount)
        );
    END IF;

    -- 9. Render Subject and Body HTML with Live Values
    v_rendered_subject := COALESCE(v_raw_subject, '');
    v_rendered_body := COALESCE(v_raw_body, '');

    FOR v_rec_var IN
        SELECT
            value ->> 'key' AS var_key,
            value ->> 'value' AS var_val
        FROM jsonb_array_elements(v_available_variables)
    LOOP
        v_rendered_subject := REPLACE(v_rendered_subject, '{{' || v_rec_var.var_key || '}}', COALESCE(v_rec_var.var_val, ''));
        v_rendered_subject := REPLACE(v_rendered_subject, '{{ ' || v_rec_var.var_key || ' }}', COALESCE(v_rec_var.var_val, ''));

        v_rendered_body := regexp_replace(
            v_rendered_body,
            '(<span[^>]*data-var="' || v_rec_var.var_key || '"[^>]*>)([^<]*)(</span>)',
            '\1' || COALESCE(v_rec_var.var_val, '') || '\3',
            'gi'
        );

        v_rendered_body := REPLACE(
            v_rendered_body,
            '{{' || v_rec_var.var_key || '}}',
            '<span class="erp-variable" data-var="' || v_rec_var.var_key || '">' || COALESCE(v_rec_var.var_val, '') || '</span>'
        );
    END LOOP;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'template_id', v_template_id,
            'template_name', v_template_name,
            'template_type', v_template_type,
            'template_scope', v_template_scope,
            'is_customized', v_is_customized,
            'attach_pdf', COALESCE(v_template_attach_pdf, TRUE),
            'industry_id', v_move.industry_id,
            'industry_name', v_fs_name,
            'subject', v_rendered_subject,
            'body_html', v_rendered_body,
            'recipient_email', v_partner_email,
            'recipient_name', v_partner_name,
            'available_variables', v_available_variables
        )
    );
END;
$BODY$;


-- ==========================================================
-- 4. Get Prepared Payment Email
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_prepared_payment_email;
CREATE OR REPLACE PROCEDURE public.get_prepared_payment_email(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_payment_id INT := NULLIF(local_result ->> 'payment_id', '')::INT;
    v_industry_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_force_default BOOLEAN := COALESCE((local_result ->> 'force_system_default')::BOOLEAN, FALSE);
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'client')));
    v_payment RECORD;
    v_owner_id INT;
    v_template_id INT;
    v_template_name VARCHAR;
    v_template_attach_pdf BOOLEAN := TRUE;
    v_raw_subject TEXT := '';
    v_raw_body TEXT := '';
    v_is_customized BOOLEAN := FALSE;
    v_available_variables JSONB;
    v_rec_var RECORD;
    v_rendered_subject TEXT;
    v_rendered_body TEXT;
BEGIN
    IF v_payment_id IS NULL OR v_payment_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment ID is required.');
        RETURN;
    END IF;

    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Invalid template scope.');
        RETURN;
    END IF;

    IF v_template_scope = 'client' AND (v_industry_id IS NULL OR v_industry_id <= 0) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station ID is required.');
        RETURN;
    END IF;

    SELECT
        p.id,
        p.name,
        p.payment_date,
        COALESCE(p.amount, 0.00) AS payment_amount,
        COALESCE(p.is_out, FALSE) AS is_out,
        COALESCE(p.state, '') AS payment_status,
        p.industry_id,
        p.mobile_user_id,
        COALESCE(NULLIF(TRIM(mu.name), ''), NULLIF(TRIM(rp.name), ''), '') AS partner_name,
        COALESCE(NULLIF(TRIM(mu.email), ''), rp.email, '') AS partner_email,
        COALESCE(pt.name, '') AS payment_method,
        COALESCE(fs.name, '') AS industry_name,
        COALESCE(allocation.allocated_amount, 0.00) AS allocated_amount,
        GREATEST(COALESCE(p.amount, 0.00) - COALESCE(allocation.allocated_amount, 0.00), 0.00) AS unallocated_amount
    INTO v_payment
    FROM public.account_payment p
    LEFT JOIN public.mobile_users mu ON mu.id = p.mobile_user_id
    LEFT JOIN public.res_partner rp ON rp.id = p.mobile_user_id
    LEFT JOIN public.payment_type pt ON pt.id = p.payment_type_id
    LEFT JOIN public.industry fs ON fs.id = p.industry_id
    LEFT JOIN LATERAL (
        SELECT SUM(pr.amount) AS allocated_amount
        FROM public.account_move_line counterpart
        JOIN public.account_partial_reconcile pr ON (
            (counterpart.credit > 0 AND pr.credit_move_line_id = counterpart.id)
            OR (counterpart.debit > 0 AND pr.debit_move_line_id = counterpart.id)
        )
        WHERE counterpart.move_id = p.move_id
          AND counterpart.exclude_from_invoice_tab IS TRUE
          AND (counterpart.debit > 0 OR counterpart.credit > 0)
    ) allocation ON TRUE
    WHERE p.id = v_payment_id
      AND (v_template_scope = 'admin' OR p.industry_id = v_industry_id);

    IF v_payment.id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Payment not found for this scope.');
        RETURN;
    END IF;

    SELECT s.mobile_user_id
    INTO v_owner_id
    FROM public.subscriptions s
    LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
    WHERE s.industry_id = v_industry_id
      AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
    ORDER BY s.id DESC
    LIMIT 1;

    IF v_owner_id IS NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        WHERE s.industry_id = v_industry_id
        ORDER BY s.id DESC
        LIMIT 1;
    END IF;

    IF v_template_scope = 'client' AND NOT v_force_default AND v_owner_id IS NOT NULL THEN
        SELECT id, name, subject, body_html, COALESCE(attach_pdf, TRUE), TRUE
        INTO v_template_id, v_template_name, v_raw_subject, v_raw_body, v_template_attach_pdf, v_is_customized
        FROM public.email_template
        WHERE type = 'payment'
          AND user_id = v_owner_id
          AND (template_scope = 'client' OR template_scope IS NULL)
          AND COALESCE(is_active, TRUE) IS TRUE
        ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id DESC
        LIMIT 1;
    END IF;

    IF v_template_id IS NULL THEN
        SELECT id, name, subject, body_html, COALESCE(attach_pdf, TRUE), FALSE
        INTO v_template_id, v_template_name, v_raw_subject, v_raw_body, v_template_attach_pdf, v_is_customized
        FROM public.email_template
        WHERE type = 'payment'
          AND user_id IS NULL
          AND (
              (v_template_scope = 'admin' AND template_scope = 'admin')
              OR (v_template_scope = 'client' AND (template_scope = 'client' OR template_scope IS NULL))
          )
          AND COALESCE(is_active, TRUE) IS TRUE
        ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id ASC
        LIMIT 1;
    END IF;

    IF v_template_id IS NULL THEN
        v_raw_subject := 'Payment {{payment_number}} from {{industry_name}}';
        v_raw_body := '<p>Dear {{partner_name}},</p><p>We recorded your {{payment_direction}} payment of {{payment_amount}} on {{payment_date}}.</p><p>Payment method: {{payment_method}}</p><p>Regards,<br>{{industry_name}}</p>';
    END IF;

    v_available_variables := jsonb_build_array(
        jsonb_build_object('key', 'partner_name', 'label', 'Partner Name', 'group', 'Partner', 'value', COALESCE(v_payment.partner_name, '')),
        jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'value', COALESCE(v_payment.industry_name, '')),
        jsonb_build_object('key', 'payment_number', 'label', 'Payment Number', 'group', 'Payment', 'value', COALESCE(v_payment.name, '')),
        jsonb_build_object('key', 'payment_date', 'label', 'Payment Date', 'group', 'Payment', 'value', COALESCE(TO_CHAR(v_payment.payment_date, 'YYYY-MM-DD'), '')),
        jsonb_build_object('key', 'payment_direction', 'label', 'Payment Direction', 'group', 'Payment', 'value', CASE WHEN v_payment.is_out THEN 'Outgoing' ELSE 'Incoming' END),
        jsonb_build_object('key', 'payment_status', 'label', 'Payment Status', 'group', 'Payment', 'value', COALESCE(INITCAP(v_payment.payment_status), '')),
        jsonb_build_object('key', 'payment_method', 'label', 'Payment Method', 'group', 'Payment', 'value', COALESCE(v_payment.payment_method, '')),
        jsonb_build_object('key', 'payment_amount', 'label', 'Payment Amount', 'group', 'Financials', 'value', TO_CHAR(v_payment.payment_amount, 'FM999,999,990.00')),
        jsonb_build_object('key', 'allocated_amount', 'label', 'Allocated Amount', 'group', 'Financials', 'value', TO_CHAR(v_payment.allocated_amount, 'FM999,999,990.00')),
        jsonb_build_object('key', 'unallocated_amount', 'label', 'Unallocated Amount', 'group', 'Financials', 'value', TO_CHAR(v_payment.unallocated_amount, 'FM999,999,990.00'))
    );

    v_rendered_subject := COALESCE(v_raw_subject, '');
    v_rendered_body := COALESCE(v_raw_body, '');
    FOR v_rec_var IN
        SELECT value ->> 'key' AS var_key, value ->> 'value' AS var_val
        FROM jsonb_array_elements(v_available_variables)
    LOOP
        v_rendered_subject := REPLACE(v_rendered_subject, '{{' || v_rec_var.var_key || '}}', COALESCE(v_rec_var.var_val, ''));
        v_rendered_subject := REPLACE(v_rendered_subject, '{{ ' || v_rec_var.var_key || ' }}', COALESCE(v_rec_var.var_val, ''));
        v_rendered_body := regexp_replace(
            v_rendered_body,
            '(<span[^>]*data-var="' || v_rec_var.var_key || '"[^>]*>)([^<]*)(</span>)',
            '\1' || COALESCE(v_rec_var.var_val, '') || '\3',
            'gi'
        );
        v_rendered_body := REPLACE(
            v_rendered_body,
            '{{' || v_rec_var.var_key || '}}',
            '<span class="erp-variable" data-var="' || v_rec_var.var_key || '">' || COALESCE(v_rec_var.var_val, '') || '</span>'
        );
    END LOOP;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'payment_id', v_payment.id,
            'industry_id', v_payment.industry_id,
            'industry_name', v_payment.industry_name,
            'template_id', v_template_id,
            'template_name', v_template_name,
            'template_type', 'payment',
            'template_scope', v_template_scope,
            'is_customized', v_is_customized,
            'attach_pdf', COALESCE(v_template_attach_pdf, TRUE),
            'subject', v_rendered_subject,
            'body_html', v_rendered_body,
            'recipient_email', COALESCE(v_payment.partner_email, ''),
            'recipient_name', COALESCE(v_payment.partner_name, ''),
            'available_variables', v_available_variables
        )
    );
END;
$BODY$;


-- 5. Save Owner Default Email Template (Save as Default)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.save_owner_default_email_template;
CREATE OR REPLACE PROCEDURE public.save_owner_default_email_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_template_type VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_type', 'invoice')));
    v_subject VARCHAR := COALESCE(local_result ->> 'subject', '');
    v_body_html TEXT := COALESCE(local_result ->> 'body_html', '');
    v_attach_pdf BOOLEAN := COALESCE((local_result ->> 'attach_pdf')::BOOLEAN, TRUE);
    v_fs_id INT := (local_result ->> 'industry_id')::INT;
    v_owner_id INT;
    v_existing_id INT;
BEGIN
    IF v_template_type NOT IN ('invoice', 'bill', 'payment', 'overdue') THEN
        v_template_type := 'invoice';
    END IF;

    -- Normalize any variable spans to canonical {{key}} tokens so saved template is reusable
    v_body_html := regexp_replace(
        v_body_html,
        '(<span[^>]*data-var="([^"]+)"[^>]*>)([^<]*)(</span>)',
        '\1{{\2}}\4',
        'gi'
    );

    v_subject := regexp_replace(
        v_subject,
        '<span[^>]*data-var="([^"]+)"[^>]*>[^<]*</span>',
        '{{\1}}',
        'gi'
    );

    -- Resolve Owner ID from subscriptions
    IF v_fs_id IS NOT NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_owner_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription owner not found for this fuel station.');
        RETURN;
    END IF;

    SELECT id
    INTO v_existing_id
    FROM public.email_template
    WHERE type = v_template_type
      AND user_id = v_owner_id
      AND (template_scope = 'client' OR template_scope IS NULL)
    ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id DESC
    LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
        UPDATE public.email_template
        SET
            subject = v_subject,
            body_html = v_body_html,
            attach_pdf = v_attach_pdf,
            template_scope = 'client',
            updated_at = CURRENT_TIMESTAMP
        WHERE id = v_existing_id;
    ELSE
        INSERT INTO public.email_template (
            name, code, type, template_scope, subject, body_html, attach_pdf, user_id, is_active
        )
        VALUES (
            INITCAP(v_template_type) || ' Default (Customized)',
            v_template_type || '_custom',
            v_template_type,
            'client',
            v_subject,
            v_body_html,
            v_attach_pdf,
            v_owner_id,
            TRUE
        )
        RETURNING id INTO v_existing_id;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', v_existing_id,
        'message', 'Default email template saved successfully.'
    );
END;
$BODY$;


-- ==========================================================
-- 6. Get Client Email Template (Customer Override or Global Default)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_client_email_template;
CREATE OR REPLACE PROCEDURE public.get_client_email_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_type VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'type', 'invoice')));
    v_fs_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_force_default BOOLEAN := COALESCE((local_result ->> 'force_system_default')::BOOLEAN, FALSE);
    v_owner_id INT;
    v_template_id INT;
    v_template RECORD;
    v_is_customized BOOLEAN := FALSE;
    v_vars JSONB;
BEGIN
    IF v_type NOT IN ('invoice', 'bill', 'payment', 'overdue') THEN
        v_type := 'invoice';
    END IF;

    -- Resolve Owner ID from subscriptions
    IF v_fs_id IS NOT NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;
    END IF;

    -- Load customer-overridden template first unless force_system_default = true
    IF NOT v_force_default AND v_owner_id IS NOT NULL THEN
        SELECT id, name, code, type, subject, body_html, attach_pdf, is_active
        INTO v_template
        FROM public.email_template
        WHERE type = v_type
          AND user_id = v_owner_id
          AND (template_scope = 'client' OR template_scope IS NULL)
        ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id DESC
        LIMIT 1;

        IF v_template.id IS NOT NULL THEN
            v_is_customized := TRUE;
            v_template_id := v_template.id;
        END IF;
    END IF;

    -- Fall back to global system master template (user_id IS NULL)
    IF v_template_id IS NULL THEN
        SELECT id, name, code, type, subject, body_html, attach_pdf, is_active
        INTO v_template
        FROM public.email_template
        WHERE type = v_type
          AND user_id IS NULL
          AND (template_scope = 'client' OR template_scope IS NULL)
        ORDER BY CASE WHEN template_scope = 'client' THEN 0 ELSE 1 END, id ASC
        LIMIT 1;
        v_template_id := v_template.id;
    END IF;

    IF v_type = 'payment' THEN
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'partner_name', 'label', 'Partner Name', 'group', 'Partner', 'sample', 'Partner Customer'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
            jsonb_build_object('key', 'payment_number', 'label', 'Payment Number', 'group', 'Payment', 'sample', 'PMT/2026/00001'),
            jsonb_build_object('key', 'payment_date', 'label', 'Payment Date', 'group', 'Payment', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'payment_direction', 'label', 'Payment Direction', 'group', 'Payment', 'sample', 'Incoming'),
            jsonb_build_object('key', 'payment_status', 'label', 'Payment Status', 'group', 'Payment', 'sample', 'Posted'),
            jsonb_build_object('key', 'payment_method', 'label', 'Payment Method', 'group', 'Payment', 'sample', 'Cash'),
            jsonb_build_object('key', 'payment_amount', 'label', 'Payment Amount', 'group', 'Financials', 'sample', '10,000.00'),
            jsonb_build_object('key', 'allocated_amount', 'label', 'Allocated Amount', 'group', 'Financials', 'sample', '0.00'),
            jsonb_build_object('key', 'unallocated_amount', 'label', 'Unallocated Amount', 'group', 'Financials', 'sample', '10,000.00')
        );
    ELSIF v_type = 'overdue' THEN
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'partner_name', 'label', 'Partner Name', 'group', 'Partner', 'sample', 'Partner Customer'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
            jsonb_build_object('key', 'statement_date', 'label', 'Statement Date', 'group', 'Overdue', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'overdue_amount', 'label', 'Overdue Amount', 'group', 'Financials', 'sample', '10,000.00')
        );
    ELSIF v_type = 'bill' THEN
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'vendor_name', 'label', 'Vendor Name', 'group', 'Vendor', 'sample', 'Aramco Fuel Supply'),
            jsonb_build_object('key', 'vendor_email', 'label', 'Vendor Email', 'group', 'Vendor', 'sample', 'vendor@example.com'),
            jsonb_build_object('key', 'vendor_phone', 'label', 'Vendor Phone', 'group', 'Vendor', 'sample', '+1 555-0188'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
            jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'sample', 'Los Angeles'),
            jsonb_build_object('key', 'bill_number', 'label', 'Bill Number', 'group', 'Bill', 'sample', 'BILL-2026-0042'),
            jsonb_build_object('key', 'bill_date', 'label', 'Bill Date', 'group', 'Bill', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'sample', '4,500.00'),
            jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'sample', '3,913.04')
        );
    ELSE
        v_vars := jsonb_build_array(
            jsonb_build_object('key', 'customer_name', 'label', 'Customer Name', 'group', 'Customer', 'sample', 'John Doe'),
            jsonb_build_object('key', 'customer_email', 'label', 'Customer Email', 'group', 'Customer', 'sample', 'customer@example.com'),
            jsonb_build_object('key', 'customer_phone', 'label', 'Customer Phone', 'group', 'Customer', 'sample', '+1 555-0199'),
            jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
            jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'sample', 'Los Angeles'),
            jsonb_build_object('key', 'invoice_number', 'label', 'Invoice Number', 'group', 'Invoice', 'sample', 'INV-2026-0001'),
            jsonb_build_object('key', 'invoice_date', 'label', 'Invoice Date', 'group', 'Invoice', 'sample', '2026-11-18'),
            jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'sample', '1,250.00'),
            jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'sample', '1,086.96')
        );
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'id', COALESCE(v_template.id, 0),
            'type', v_type,
            'template_scope', 'client',
            'name', COALESCE(v_template.name, INITCAP(v_type) || ' Default'),
            'subject', COALESCE(v_template.subject, ''),
            'body_html', COALESCE(v_template.body_html, ''),
            'attach_pdf', COALESCE(v_template.attach_pdf, TRUE),
            'is_customized', v_is_customized,
            'available_variables', v_vars
        )
    );
END;
$BODY$;


-- ==========================================================
-- 7. Invoice Reminder Templates (list)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_invoice_reminder_templates;
CREATE OR REPLACE PROCEDURE public.get_invoice_reminder_templates(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'admin')));
    v_fs_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_owner_id INT;
    v_templates JSONB;
    v_vars JSONB;
BEGIN
    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'template_scope must be either admin or client.');
        RETURN;
    END IF;

    -- Resolve the industry owner so client reminders stay isolated per owner.
    IF v_template_scope = 'client' AND v_fs_id IS NOT NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_template_scope = 'client' AND v_owner_id IS NOT NULL THEN
        -- Owner overrides shadow the global client defaults for the same schedule.
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'id', eff.id,
                    'template_scope', COALESCE(eff.template_scope, 'client'),
                    'name', eff.name,
                    'reminder_direction', eff.reminder_direction,
                    'days_offset', eff.days_offset,
                    'subject', eff.subject,
                    'body_html', eff.body_html,
                    'attach_pdf', COALESCE(eff.attach_pdf, TRUE),
                    'send_email', COALESCE(eff.send_email, TRUE),
                    'send_cloakroom', COALESCE(eff.send_cloakroom, FALSE),
                    'is_active', COALESCE(eff.is_active, TRUE),
                    'is_customized', (eff.user_id IS NOT NULL),
                    'updated_at', TO_CHAR(eff.updated_at, 'YYYY-MM-DD"T"HH24:MI:SS')
                )
                ORDER BY eff.days_offset ASC,
                         CASE WHEN eff.reminder_direction = 'before' THEN 0 ELSE 1 END ASC,
                         eff.id ASC
            ),
            '[]'::jsonb
        )
        INTO v_templates
        FROM (
            SELECT DISTINCT ON (COALESCE(e.reminder_direction, 'after'), COALESCE(e.days_offset, 0))
                e.id,
                e.template_scope,
                e.name,
                e.user_id,
                COALESCE(e.reminder_direction, 'after') AS reminder_direction,
                COALESCE(e.days_offset, 0) AS days_offset,
                e.subject,
                e.body_html,
                e.attach_pdf,
                e.send_email,
                e.send_cloakroom,
                e.is_active,
                e.updated_at
            FROM public.email_template e
            WHERE e.type = 'invoice_reminder'
              AND (e.template_scope = 'client' OR e.template_scope IS NULL)
              AND (
                  e.user_id = v_owner_id
                  OR (e.user_id IS NULL AND e.template_scope = 'client')
              )
            ORDER BY COALESCE(e.reminder_direction, 'after') ASC,
                     COALESCE(e.days_offset, 0) ASC,
                     CASE WHEN e.user_id = v_owner_id THEN 0 ELSE 1 END ASC,
                     e.id DESC
        ) eff;
    ELSE
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'id', t.id,
                    'template_scope', t.template_scope,
                    'name', t.name,
                    'reminder_direction', COALESCE(t.reminder_direction, 'after'),
                    'days_offset', COALESCE(t.days_offset, 0),
                    'subject', t.subject,
                    'body_html', t.body_html,
                    'attach_pdf', COALESCE(t.attach_pdf, TRUE),
                    'send_email', COALESCE(t.send_email, TRUE),
                    'send_cloakroom', COALESCE(t.send_cloakroom, FALSE),
                    'is_active', COALESCE(t.is_active, TRUE),
                    'updated_at', TO_CHAR(t.updated_at, 'YYYY-MM-DD"T"HH24:MI:SS')
                )
                ORDER BY COALESCE(t.days_offset, 0) ASC,
                         CASE WHEN COALESCE(t.reminder_direction, 'after') = 'before' THEN 0 ELSE 1 END ASC,
                         t.id ASC
            ),
            '[]'::jsonb
        )
        INTO v_templates
        FROM public.email_template t
        WHERE t.type = 'invoice_reminder'
          AND t.template_scope = v_template_scope          AND t.user_id IS NULL;
    END IF;

    v_vars := jsonb_build_array(
        jsonb_build_object('key', 'customer_name', 'label', 'Customer Name', 'group', 'Customer', 'sample', 'John Doe'),
        jsonb_build_object('key', 'customer_email', 'label', 'Customer Email', 'group', 'Customer', 'sample', 'customer@example.com'),
        jsonb_build_object('key', 'customer_phone', 'label', 'Customer Phone', 'group', 'Customer', 'sample', '+1 555-0199'),
        jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
        jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'sample', 'Los Angeles'),
        jsonb_build_object('key', 'invoice_number', 'label', 'Invoice Number', 'group', 'Invoice', 'sample', 'INV-2026-0001'),
        jsonb_build_object('key', 'invoice_date', 'label', 'Invoice Date', 'group', 'Invoice', 'sample', '2026-11-18'),
        jsonb_build_object('key', 'due_date', 'label', 'Due Date', 'group', 'Invoice', 'sample', '2026-12-18'),
        jsonb_build_object('key', 'days_until_due', 'label', 'Days Until Due', 'group', 'Invoice', 'sample', '3'),
        jsonb_build_object('key', 'days_overdue', 'label', 'Days Overdue', 'group', 'Invoice', 'sample', '5'),
        jsonb_build_object('key', 'due_amount', 'label', 'Due Amount', 'group', 'Financials', 'sample', '1,250.00'),
        jsonb_build_object('key', 'overdue_amount', 'label', 'Overdue Amount', 'group', 'Financials', 'sample', '1,250.00'),
        jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'sample', '1,250.00'),
        jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'sample', '1,086.96')
    );

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'templates', v_templates,
            'available_variables', v_vars
        )
    );
END;
$BODY$;


-- ==========================================================
-- 8. Invoice Reminder Template (single)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.get_invoice_reminder_template;
CREATE OR REPLACE PROCEDURE public.get_invoice_reminder_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'admin')));
    v_id INT := NULLIF(local_result ->> 'id', '')::INT;
    v_fs_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_owner_id INT;
    v_template RECORD;
    v_vars JSONB;
BEGIN
    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'template_scope must be either admin or client.');
        RETURN;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template id is required.');
        RETURN;
    END IF;

    -- Resolve the industry owner so client reminders stay isolated per owner.
    IF v_template_scope = 'client' AND v_fs_id IS NOT NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;
    END IF;

    SELECT id, name, template_scope, reminder_direction, days_offset, subject, body_html, attach_pdf, send_email, send_cloakroom, is_active, updated_at
    INTO v_template
    FROM public.email_template
    WHERE id = v_id
      AND type = 'invoice_reminder'
      AND template_scope = v_template_scope
      AND (
          (v_owner_id IS NOT NULL AND user_id = v_owner_id)
          OR (v_owner_id IS NULL AND user_id IS NULL)
      );

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template not found.');
        RETURN;
    END IF;

    v_vars := jsonb_build_array(
        jsonb_build_object('key', 'customer_name', 'label', 'Customer Name', 'group', 'Customer', 'sample', 'John Doe'),
        jsonb_build_object('key', 'customer_email', 'label', 'Customer Email', 'group', 'Customer', 'sample', 'customer@example.com'),
        jsonb_build_object('key', 'customer_phone', 'label', 'Customer Phone', 'group', 'Customer', 'sample', '+1 555-0199'),
        jsonb_build_object('key', 'industry_name', 'label', 'Station Name', 'group', 'Station', 'sample', 'Downtown Industry'),
        jsonb_build_object('key', 'industry_city', 'label', 'Station City', 'group', 'Station', 'sample', 'Los Angeles'),
        jsonb_build_object('key', 'invoice_number', 'label', 'Invoice Number', 'group', 'Invoice', 'sample', 'INV-2026-0001'),
        jsonb_build_object('key', 'invoice_date', 'label', 'Invoice Date', 'group', 'Invoice', 'sample', '2026-11-18'),
        jsonb_build_object('key', 'due_date', 'label', 'Due Date', 'group', 'Invoice', 'sample', '2026-12-18'),
        jsonb_build_object('key', 'days_until_due', 'label', 'Days Until Due', 'group', 'Invoice', 'sample', '3'),
        jsonb_build_object('key', 'days_overdue', 'label', 'Days Overdue', 'group', 'Invoice', 'sample', '5'),
        jsonb_build_object('key', 'due_amount', 'label', 'Due Amount', 'group', 'Financials', 'sample', '1,250.00'),
        jsonb_build_object('key', 'overdue_amount', 'label', 'Overdue Amount', 'group', 'Financials', 'sample', '1,250.00'),
        jsonb_build_object('key', 'total_amount', 'label', 'Total Amount', 'group', 'Financials', 'sample', '1,250.00'),
        jsonb_build_object('key', 'total_untaxed_amount', 'label', 'Total Untaxed Amount', 'group', 'Financials', 'sample', '1,086.96')
    );

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'id', v_template.id,
            'template_scope', v_template.template_scope,
            'name', v_template.name,
            'reminder_direction', COALESCE(v_template.reminder_direction, 'after'),
            'days_offset', COALESCE(v_template.days_offset, 0),
            'subject', COALESCE(v_template.subject, ''),
            'body_html', COALESCE(v_template.body_html, ''),
            'attach_pdf', COALESCE(v_template.attach_pdf, TRUE),            'send_email', COALESCE(v_template.send_email, TRUE),            'send_cloakroom', COALESCE(v_template.send_cloakroom, FALSE),
            'is_active', COALESCE(v_template.is_active, TRUE),
            'updated_at', TO_CHAR(v_template.updated_at, 'YYYY-MM-DD"T"HH24:MI:SS'),
            'available_variables', v_vars
        )
    );
END;
$BODY$;


-- ==========================================================
-- 9. Save Invoice Reminder Template (create or update)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.save_invoice_reminder_template;
CREATE OR REPLACE PROCEDURE public.save_invoice_reminder_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF(local_result ->> 'id', '')::INT;
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'admin')));
    v_direction VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'reminder_direction', 'after')));
    v_days INT := COALESCE(NULLIF(local_result ->> 'days_offset', '')::INT, 0);
    v_subject VARCHAR := COALESCE(local_result ->> 'subject', '');
    v_body_html TEXT := COALESCE(local_result ->> 'body_html', '');
    v_attach_pdf BOOLEAN := COALESCE((local_result ->> 'attach_pdf')::BOOLEAN, TRUE);
    v_send_email BOOLEAN := COALESCE((local_result ->> 'send_email')::BOOLEAN, TRUE);
    v_send_cloakroom BOOLEAN := COALESCE((local_result ->> 'send_cloakroom')::BOOLEAN, FALSE);
    v_is_active BOOLEAN := COALESCE((local_result ->> 'is_active')::BOOLEAN, TRUE);
    v_fs_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_owner_id INT;
    v_name VARCHAR;
    v_code VARCHAR;
    v_updated INT := 0;
BEGIN
    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'template_scope must be either admin or client.');
        RETURN;
    END IF;

    IF v_direction NOT IN ('before', 'after') THEN
        v_direction := 'after';
    END IF;

    IF v_days IS NULL OR v_days < 0 OR v_days > 365 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'days_offset must be between 0 and 365.');
        RETURN;
    END IF;

    IF COALESCE(v_send_email, FALSE) = FALSE AND COALESCE(v_send_cloakroom, FALSE) = FALSE THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'At least one delivery channel must be enabled: send_email or send_cloakroom.');
        RETURN;
    END IF;

    -- Resolve the industry owner so client reminders stay isolated per owner.
    IF v_template_scope = 'client' AND v_fs_id IS NOT NULL THEN
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;
    END IF;

    IF v_template_scope = 'client' AND v_fs_id IS NOT NULL THEN
        IF v_owner_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription owner not found for this fuel station.');
            RETURN;
        END IF;

        -- Always upsert the caller's own override row for this schedule; never touch global rows.
        SELECT id
        INTO v_id
        FROM public.email_template
        WHERE type = 'invoice_reminder'
          AND template_scope = 'client'
          AND user_id = v_owner_id
          AND COALESCE(reminder_direction, 'after') = v_direction
          AND COALESCE(days_offset, 0) = v_days
        ORDER BY id DESC
        LIMIT 1;
    END IF;

    -- Normalize variable pills to canonical {{key}} tokens, same as the default templates.
    v_body_html := regexp_replace(
        v_body_html,
        '(<span[^>]*data-var="([^"]+)"[^>]*>)([^<]*)(</span>)',
        '\1{{\2}}\4',
        'gi'
    );

    v_subject := regexp_replace(
        v_subject,
        '<span[^>]*data-var="([^"]+)"[^>]*>[^<]*</span>',
        '{{\1}}',
        'gi'
    );

    v_name := 'Invoice Reminder - ' || CASE
        WHEN v_days = 0 THEN 'On Due Date'
        ELSE v_days::VARCHAR || ' Day' || CASE WHEN v_days = 1 THEN '' ELSE 's' END || ' ' || INITCAP(v_direction) || ' Due Date'
    END;

    v_code := 'invoice_reminder_' || v_template_scope || '_' || v_direction || '_' || v_days::VARCHAR;

    IF v_id IS NOT NULL THEN
        UPDATE public.email_template
        SET name = v_name,
            code = v_code,
            reminder_direction = v_direction,
            days_offset = v_days,
            subject = v_subject,
            body_html = v_body_html,
            attach_pdf = v_attach_pdf,
            send_email = v_send_email,
            send_cloakroom = v_send_cloakroom,
            is_active = v_is_active,
            updated_at = CURRENT_TIMESTAMP
        WHERE id = v_id
          AND type = 'invoice_reminder'
          AND template_scope = v_template_scope
          AND (
              (v_owner_id IS NOT NULL AND user_id = v_owner_id)
              OR (v_owner_id IS NULL AND user_id IS NULL)
          );

        GET DIAGNOSTICS v_updated = ROW_COUNT;
        IF v_updated = 0 THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template not found.');
            RETURN;
        END IF;
    ELSE
        INSERT INTO public.email_template (
            name, code, type, template_scope, reminder_direction, days_offset,
            subject, body_html, attach_pdf, send_email, send_cloakroom, user_id, is_active
        )
        VALUES (
            v_name,
            v_code,
            'invoice_reminder',
            v_template_scope,
            v_direction,
            v_days,
            v_subject,
            v_body_html,
            v_attach_pdf,
        v_send_email,
        v_send_cloakroom,
            v_owner_id,
            v_is_active
        )
        RETURNING id INTO v_id;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'id', v_id,
        'template_scope', v_template_scope,
        'reminder_direction', v_direction,
        'days_offset', v_days,
        'send_email', v_send_email,
        'send_cloakroom', v_send_cloakroom,
        'is_active', v_is_active,
        'message', 'Invoice reminder template saved successfully.'
    );
END;
$BODY$;


-- ==========================================================
-- 10. Delete Invoice Reminder Template (soft delete)
-- ==========================================================
DROP PROCEDURE IF EXISTS public.delete_invoice_reminder_template;
CREATE OR REPLACE PROCEDURE public.delete_invoice_reminder_template(
    INOUT result json DEFAULT NULL::json
)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSON := result;
    v_id INT := NULLIF(local_result ->> 'id', '')::INT;
    v_template_scope VARCHAR := LOWER(TRIM(COALESCE(local_result ->> 'template_scope', 'admin')));
    v_fs_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_owner_id INT;
    v_target RECORD;
    v_owner_row_id INT;
    v_updated INT := 0;
BEGIN
    IF v_template_scope NOT IN ('admin', 'client') THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'template_scope must be either admin or client.');
        RETURN;
    END IF;

    IF v_id IS NULL THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template id is required.');
        RETURN;
    END IF;

    IF v_template_scope = 'client' AND v_fs_id IS NOT NULL THEN
        -- Resolve the industry owner; only that owner's rows may be removed.
        SELECT s.mobile_user_id
        INTO v_owner_id
        FROM public.subscriptions s
        LEFT JOIN public.subscriptions_status_master ssm ON ssm.id = s.status_id
        WHERE s.industry_id = v_fs_id
          AND LOWER(TRIM(COALESCE(ssm.name, ''))) IN ('active', 'live')
        ORDER BY s.id DESC
        LIMIT 1;

        IF v_owner_id IS NULL THEN
            SELECT s.mobile_user_id
            INTO v_owner_id
            FROM public.subscriptions s
            WHERE s.industry_id = v_fs_id
            ORDER BY s.id DESC
            LIMIT 1;
        END IF;

        IF v_owner_id IS NULL THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Subscription owner not found for this fuel station.');
            RETURN;
        END IF;

        SELECT id, user_id, name, code, reminder_direction, days_offset, subject, body_html, attach_pdf, send_email, send_cloakroom
        INTO v_target
        FROM public.email_template
        WHERE id = v_id
          AND type = 'invoice_reminder'
          AND (template_scope = 'client' OR template_scope IS NULL)
          AND (user_id = v_owner_id OR user_id IS NULL)
        LIMIT 1;

        IF NOT FOUND THEN
            result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template not found.');
            RETURN;
        END IF;

        IF v_target.user_id = v_owner_id THEN
            UPDATE public.email_template
            SET is_active = FALSE,
                updated_at = CURRENT_TIMESTAMP
            WHERE id = v_target.id;
            v_updated := 1;
        ELSE
            -- Global default: hide it for this owner with an inactive owner override.
            SELECT id
            INTO v_owner_row_id
            FROM public.email_template
            WHERE type = 'invoice_reminder'
              AND template_scope = 'client'
              AND user_id = v_owner_id
              AND COALESCE(reminder_direction, 'after') = COALESCE(v_target.reminder_direction, 'after')
              AND COALESCE(days_offset, 0) = COALESCE(v_target.days_offset, 0)
            ORDER BY id DESC
            LIMIT 1;

            IF v_owner_row_id IS NOT NULL THEN
                UPDATE public.email_template
                SET is_active = FALSE,
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = v_owner_row_id;
            ELSE
                INSERT INTO public.email_template (
                    name, code, type, template_scope, reminder_direction, days_offset,
                    subject, body_html, attach_pdf, send_email, send_cloakroom, user_id, is_active
                )
                VALUES (
                    v_target.name,
                    v_target.code || '_owner_' || v_owner_id::VARCHAR,
                    'invoice_reminder',
                    'client',
                    COALESCE(v_target.reminder_direction, 'after'),
                    COALESCE(v_target.days_offset, 0),
                    v_target.subject,
                    v_target.body_html,
                    COALESCE(v_target.attach_pdf, TRUE),
                    COALESCE(v_target.send_email, TRUE),
                    COALESCE(v_target.send_cloakroom, FALSE),
                    v_owner_id,
                    FALSE
                );
            END IF;
            v_updated := 1;
        END IF;
    ELSE
        UPDATE public.email_template
        SET is_active = FALSE,
            updated_at = CURRENT_TIMESTAMP
        WHERE id = v_id
          AND type = 'invoice_reminder'
          AND template_scope = v_template_scope
          AND user_id IS NULL;

        GET DIAGNOSTICS v_updated = ROW_COUNT;
    END IF;

    IF v_updated = 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Reminder template not found.');
        RETURN;
    END IF;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'message', 'Invoice reminder template deleted successfully.'
    );
END;
$BODY$;

DROP PROCEDURE IF EXISTS public.get_client_overdue_statement_email_details;
CREATE OR REPLACE PROCEDURE public.get_client_overdue_statement_email_details(INOUT result JSON)
LANGUAGE plpgsql
AS $BODY$
DECLARE
    local_result JSONB := result::JSONB;
    v_user_id INT := NULLIF(local_result ->> 'user_id', '')::INT;
    v_partner_id INT := NULLIF(local_result ->> 'partner_id', '')::INT;
    v_fs_id INT := NULLIF(local_result ->> 'industry_id', '')::INT;
    v_partner_name VARCHAR := '';
    v_partner_email VARCHAR := '';
    v_partner_phone VARCHAR := '';
    v_station_name VARCHAR := '';
    v_station_city VARCHAR := '';
BEGIN
    IF v_user_id IS NULL OR v_user_id <= 0
    OR v_partner_id IS NULL OR v_partner_id <= 0
    OR v_fs_id IS NULL OR v_fs_id <= 0 THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'A valid user_id, partner_id and industry_id are required.');
        RETURN;
    END IF;

    -- Authorise the selected fuel station for the calling user before reading any data.
    IF NOT EXISTS (
        SELECT 1
        FROM public.industry fs
        JOIN public.mobile_users caller ON caller.id = v_user_id
        WHERE fs.id = v_fs_id AND (
            caller.industry_id = fs.id OR EXISTS (
                SELECT 1 FROM public.mobile_users_industry_rel rel
                WHERE rel.mobile_user_id = caller.id AND rel.industry_id = fs.id
            )
        )
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Fuel station does not belong to this user.');
        RETURN;
    END IF;

    SELECT
        COALESCE(NULLIF(TRIM(partner.name), ''), NULLIF(TRIM(rp.name), ''), ''),
        COALESCE(NULLIF(TRIM(partner.email), ''), rp.email, ''),
        COALESCE(partner.mobile_number, '')
    INTO v_partner_name, v_partner_email, v_partner_phone
    FROM public.mobile_users partner
    LEFT JOIN public.res_partner rp ON rp.id = partner.id
    WHERE partner.id = v_partner_id
    AND (COALESCE(partner.is_fuel_customer, FALSE) OR COALESCE(partner.is_fuel_vendor, FALSE));

    IF NOT FOUND THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Partner was not found or is not assigned to a Industry.');
        RETURN;
    END IF;

    -- The partner must belong to the selected station, directly or through the relation table.
    IF NOT EXISTS (
        SELECT 1
        FROM public.mobile_users partner
        WHERE partner.id = v_partner_id AND (
            partner.industry_id = v_fs_id OR EXISTS (
                SELECT 1 FROM public.mobile_users_industry_rel rel
                WHERE rel.mobile_user_id = partner.id AND rel.industry_id = v_fs_id
            )
        )
    ) THEN
        result := jsonb_build_object('code', 1, 'status', false, 'message', 'Partner does not belong to the selected Industry.');
        RETURN;
    END IF;

    SELECT fs.name, cm.name
    INTO v_station_name, v_station_city
    FROM public.industry fs
    LEFT JOIN public.city_master cm ON cm.id = fs.city_id
    WHERE fs.id = v_fs_id;

    result := jsonb_build_object(
        'code', 0,
        'status', true,
        'data', jsonb_build_object(
            'partner_id', v_partner_id,
            'partner_name', COALESCE(v_partner_name, ''),
            'partner_email', COALESCE(v_partner_email, ''),
            'partner_phone', COALESCE(v_partner_phone, ''),
            'industry_id', v_fs_id,
            'industry_name', COALESCE(v_station_name, ''),
            'industry_city', COALESCE(v_station_city, '')
        )
    );
EXCEPTION WHEN OTHERS THEN
    result := jsonb_build_object('code', 1, 'status', false, 'message', 'Unable to retrieve partner and fuel station details.');
END;
$BODY$;
