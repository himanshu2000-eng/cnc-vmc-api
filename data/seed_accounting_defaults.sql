INSERT INTO account_type (code, name, classification, normal_balance)
VALUES
    ('asset_receivable', 'Receivable', 'asset', 'debit'),
    ('asset_cash', 'Bank and Cash', 'asset', 'debit'),
    ('asset_current', 'Current Assets', 'asset', 'debit'),
    ('asset_non_current', 'Non-current Assets', 'asset', 'debit'),
    ('asset_prepayments', 'Prepayments', 'asset', 'debit'),
    ('asset_fixed', 'Fixed Assets', 'asset', 'debit'),
    ('liability_payable', 'Payable', 'liability', 'credit'),
    ('liability_credit_card', 'Credit Card', 'liability', 'credit'),
    ('liability_current', 'Current Liabilities', 'liability', 'credit'),
    ('liability_non_current', 'Non-current Liabilities', 'liability', 'credit'),
    ('equity', 'Equity', 'equity', 'credit'),
    ('equity_unaffected', 'Current Year Earnings', 'equity', 'credit'),
    ('income', 'Income', 'income', 'credit'),
    ('income_other', 'Other Income', 'income', 'credit'),
    ('expense', 'Expenses', 'expense', 'debit'),
    ('expense_other', 'Other Expenses', 'expense', 'debit'),
    ('expense_depreciation', 'Depreciation', 'expense', 'debit'),
    ('expense_direct_cost', 'Cost of Revenue', 'expense', 'debit'),
    ('expense_income_tax', 'Income Tax', 'expense', 'debit'),
    ('off_balance', 'Off-Balance Sheet', 'off_balance', 'debit')
ON CONFLICT (code) DO NOTHING;

-- Standard platform accounts from the Industry ERP chart. Preserve customized rows.
INSERT INTO account_account
    (code, name, account_type_id, reconcile, is_active, allow_manual_entries, is_template)
SELECT d.code, d.name, t.id, d.reconcile, TRUE, TRUE, FALSE
FROM (VALUES
    ('101000', 'Cash on Hand', 'asset_cash', TRUE),
    ('102000', 'Bank Accounts', 'asset_cash', TRUE),
    ('120000', 'Accounts Receivable', 'asset_receivable', TRUE),
    ('140000', 'Fuel & Product Inventory', 'asset_current', FALSE),
    ('150000', 'Industry Machinery & Equipment', 'asset_fixed', FALSE),
    ('210000', 'Accounts Payable', 'liability_payable', TRUE),
    ('220000', 'Output VAT / GST Payable', 'liability_current', FALSE),
    ('221000', 'Recoverable Input VAT / GST', 'asset_current', FALSE),
    ('230000', 'Credit Card Payable', 'liability_credit_card', TRUE),
    ('300000', 'Owner''s Capital', 'equity', FALSE),
    ('390000', 'Current Year Earnings', 'equity_unaffected', FALSE),
    ('400000', 'Product & Fuel Sales Income', 'income', FALSE),
    ('490000', 'Other Non-Operating Income', 'income_other', FALSE),
    ('500000', 'Cost of Fuel Sold (COGS)', 'expense_direct_cost', FALSE),
    ('600000', 'Operating Expenses', 'expense', FALSE),
    ('610000', 'Depreciation Expense', 'expense_depreciation', FALSE),
    ('690000', 'Other Expenses', 'expense_other', FALSE),
    ('700000', 'Income Tax Expense', 'expense_income_tax', FALSE)
) AS d(code, name, type_code, reconcile)
JOIN account_type t ON t.code = d.type_code
WHERE NOT EXISTS (
    SELECT 1 FROM account_account a
    WHERE a.code = d.code AND a.industry_id IS NULL AND a.customer_id IS NULL
);

-- Supply missing defaults only for platform billing.
WITH defaults AS (
    SELECT MIN(id) FILTER (WHERE code = '400000') AS sales,
           MIN(id) FILTER (WHERE code = '500000') AS purchase,
           MIN(id) FILTER (WHERE code = '120000') AS receivable,
           MIN(id) FILTER (WHERE code = '210000') AS payable,
           MIN(id) FILTER (WHERE code = '220000') AS output_tax,
           MIN(id) FILTER (WHERE code = '221000') AS input_tax,
           MIN(id) FILTER (WHERE code = '101000') AS cash
    FROM account_account WHERE industry_id IS NULL AND customer_id IS NULL
)
UPDATE settings SET
    default_sales_account_id = COALESCE(default_sales_account_id, sales),
    default_purchase_account_id = COALESCE(default_purchase_account_id, purchase),
    default_account_receivable_id = COALESCE(default_account_receivable_id, receivable),
    default_account_payable_id = COALESCE(default_account_payable_id, payable),
    default_account_tax_received_id = COALESCE(default_account_tax_received_id, output_tax),
    default_account_tax_paid_id = COALESCE(default_account_tax_paid_id, input_tax),
    default_payment_account_id = COALESCE(default_payment_account_id, cash)
FROM defaults
WHERE default_sales_account_id IS NULL OR default_purchase_account_id IS NULL
   OR default_account_receivable_id IS NULL OR default_account_payable_id IS NULL
   OR default_account_tax_received_id IS NULL OR default_account_tax_paid_id IS NULL
   OR default_payment_account_id IS NULL;

INSERT INTO account_move_type (code, name)
SELECT d.code, d.name FROM (VALUES
    ('entry', 'Journal Entry'), ('invoice', 'Invoice'), ('bill', 'Bill'),
    ('credit_note', 'Credit Note'), ('debit_note', 'Debit Note')
) AS d(code, name)
WHERE NOT EXISTS (SELECT 1 FROM account_move_type t
                  WHERE LOWER(TRIM(t.code)) = d.code OR LOWER(TRIM(t.name)) = LOWER(d.name));

INSERT INTO account_move_state (code, name)
SELECT LOWER(v), v FROM unnest(ARRAY['Draft', 'Confirmed', 'Cancelled']) AS v
WHERE NOT EXISTS (SELECT 1 FROM account_move_state WHERE LOWER(TRIM(name)) = LOWER(v));

INSERT INTO account_payment_state_master (code, name)
SELECT LOWER(v), v FROM unnest(ARRAY['Draft', 'Posted', 'Cancelled']) AS v
WHERE NOT EXISTS (SELECT 1 FROM account_payment_state_master
                  WHERE LOWER(TRIM(code)) = LOWER(v) OR LOWER(TRIM(name)) = LOWER(v));

INSERT INTO account_tax_type (name)
SELECT v FROM unnest(ARRAY['Sales', 'Purchase']) AS v
WHERE NOT EXISTS (SELECT 1 FROM account_tax_type WHERE LOWER(TRIM(name)) = LOWER(v));

INSERT INTO industry_product_stock_transaction_type_master (code, name)
SELECT d.code, d.name FROM (VALUES ('in', 'Stock In'), ('out', 'Stock Out')) AS d(code, name)
WHERE NOT EXISTS (SELECT 1 FROM industry_product_stock_transaction_type_master t WHERE t.code = d.code);

-- Reference admin unit dropdown and statement states.
INSERT INTO fuel_units (name)
SELECT v FROM unnest(ARRAY['Litres', 'KG']) AS v
WHERE NOT EXISTS (SELECT 1 FROM fuel_units WHERE LOWER(TRIM(name)) = LOWER(v));

INSERT INTO tax_statement_state_master (code, name)
SELECT d.code, d.name FROM (VALUES
    ('draft', 'Draft'), ('in_review', 'In Review'), ('filed', 'Filed'), ('cancelled', 'Cancelled')
) AS d(code, name)
WHERE NOT EXISTS (SELECT 1 FROM tax_statement_state_master t
                  WHERE LOWER(TRIM(t.code)) = d.code OR LOWER(TRIM(t.name)) = LOWER(d.name));

INSERT INTO vat_statement_state_master (code, name)
SELECT d.code, d.name FROM (VALUES
    ('draft', 'Draft'), ('in_review', 'In Review'), ('filed', 'Filed'), ('cancelled', 'Cancelled')
) AS d(code, name)
WHERE NOT EXISTS (SELECT 1 FROM vat_statement_state_master t
                  WHERE LOWER(TRIM(t.code)) = d.code OR LOWER(TRIM(t.name)) = LOWER(d.name));
