-- ============================================================================
-- Balance Sheet report-group metadata (idempotent, non-destructive)
-- ----------------------------------------------------------------------------
-- Adds the *only* metadata the Balance Sheet needs to classify accounts
-- without ever matching on account code/name inside report logic:
--
--   account_account.report_group  -- NULL = use the account_type default group
--   account_report_group          -- template table: (account_type.code,
--                                    report_group) -> balance sheet row key
--
-- Rules
--   * (type_code, COALESCE(report_group,'')) must match at most one template
--     row -> exactly one report row per account (no double counting).
--   * Accounts that do not match any template row are reported back to the
--     caller in `unmapped_accounts[]` with a warning instead of being dropped.
--   * report_side drives the sign: 'asset' = SUM(debit-credit),
--     'liability'/'equity' = SUM(credit-debit). Negatives are preserved.
--   * Seeds only ever SET a NULL report_group and only for the seeded default
--     account codes, so user customisations are never overwritten.
-- This file is applied on every deploy/test bootstrap, so it must stay
-- idempotent and non-destructive.
-- ============================================================================

ALTER TABLE account_account
    ADD COLUMN IF NOT EXISTS report_group VARCHAR(64);

COMMENT ON COLUMN account_account.report_group IS
    'Balance Sheet sub-group override (e.g. inventory, recoverable_tax, tax_payable, capital). NULL = account_type default group.';

CREATE TABLE IF NOT EXISTS account_report_group (
    id SERIAL PRIMARY KEY,
    type_code VARCHAR(64) NOT NULL,
    group_code VARCHAR(64) NOT NULL DEFAULT '',
    report_key VARCHAR(64) NOT NULL,
    report_side VARCHAR(16) NOT NULL,
    sort_order INT NOT NULL DEFAULT 0,
    label VARCHAR(128)
);

CREATE UNIQUE INDEX IF NOT EXISTS ux_account_report_group_type_group
    ON account_report_group (type_code, group_code);

COMMENT ON TABLE account_report_group IS
    'Balance Sheet classification template: maps (account_type.code, account_account.report_group) to a report row key + sign side.';

INSERT INTO account_report_group (type_code, group_code, report_key, report_side, sort_order, label) VALUES
    ('asset_cash',          '',                        'bank_and_cash',                'asset',    10, 'Cash & Bank Balances'),
    ('asset_receivable',    '',                        'trade_receivables',            'asset',    20, 'Trade Receivables'),
    ('asset_current',       'inventory',               'inventories',                  'asset',    30, 'Inventories'),
    ('asset_current',       'recoverable_tax',         'recoverable_taxes',            'asset',    40, 'Recoverable Taxes'),
    ('asset_current',       '',                        'other_current_assets',         'asset',    50, 'Other Current Assets'),
    ('asset_prepayments',   '',                        'other_current_assets',         'asset',    51, 'Other Current Assets'),
    ('asset_fixed',         'accumulated_depreciation','accumulated_depreciation',     'asset',    60, 'Less: Accumulated Depreciation'),
    ('asset_fixed',         '',                        'property_plant_equipment',     'asset',    61, 'Property, Plant & Equipment (PPE)'),
    ('asset_non_current',   '',                        'other_non_current_assets',     'asset',    70, 'Other Fixed Assets'),
    ('liability_payable',   '',                        'trade_payables',               'liability', 110, 'Trade Payables'),
    ('liability_credit_card','',                       'credit_card_payables',         'liability', 120, 'Credit Card Payables'),
    ('liability_current',   'tax_payable',             'taxes_payable',                'liability', 130, 'Taxes Payable'),
    ('liability_current',   'recoverable_tax',         'recoverable_taxes',            'asset',     131, 'Recoverable Taxes'),
    ('liability_current',   '',                        'other_current_liabilities',    'liability', 140, 'Other Current Liabilities'),
    ('liability_non_current','other_non_current',      'other_non_current_liabilities','liability', 150, 'Other Fixed Liabilities'),
    ('liability_non_current','',                       'long_term_borrowings',         'liability', 151, 'Long-Term Borrowings'),
    ('equity',              'capital',                 'owners_capital',               'equity',   210, 'Owner''s Capital'),
    ('equity',              'retained_earnings',       'retained_earnings',            'equity',   220, 'Retained Earnings'),
    ('equity',              'current_year_earnings',   'current_year_earnings',        'equity',   225, 'Current Year Earnings'),
    ('equity',              '',                        'other_equity',                 'equity',   230, 'Other Equity Accounts'),
    ('equity_unaffected',   '',                        'retained_earnings',            'equity',   240, 'Retained Earnings')
ON CONFLICT (type_code, group_code) DO UPDATE
    SET report_key  = EXCLUDED.report_key,
        report_side = EXCLUDED.report_side,
        sort_order  = EXCLUDED.sort_order,
        label       = EXCLUDED.label;

-- ----------------------------------------------------------------------------
-- Metadata backfill for the *verified default* accounts only (idempotent).
--
-- Root cause this block fixes: the default COA rows are seeded independently of
-- this metadata file. Depending on install/upgrade order the seed ran either
-- after the first backfill or after the accounts had already been renamed, so
-- existing rows kept report_group = NULL and fell back to their account_type
-- default ("Other Current Assets" / "Other Current Liabilities" / etc.).
--
-- Identity guards (never match on name alone at runtime; this is a one-off
-- data migration, not report logic):
--   * exact default code,
--   * global default only (industry_id / customer_id IS NULL),
--   * not a template row, not a RAJ- demo row,
--   * current label is either the historical seed label or the recommended
--     label (so a user-customised name is never treated as a default).
-- report_group is only filled when it is NULL, preserving explicit overrides.
-- ----------------------------------------------------------------------------

-- 221000 Input VAT/GST is a recoverable asset: its historical seed type was
-- liability_current. Only the verified default row is corrected, and only when
-- it still carries one of the known seeded labels and the old type.
UPDATE account_account aa
SET account_type_id = (SELECT at.id FROM account_type at WHERE at.code = 'asset_current' LIMIT 1)
WHERE aa.code = '221000'
  AND aa.industry_id IS NULL
  AND aa.customer_id IS NULL
  AND COALESCE(aa.is_template, FALSE) = FALSE
  AND aa.code NOT LIKE 'RAJ-%'
  AND aa.account_type_id = (SELECT at.id FROM account_type at WHERE at.code = 'liability_current' LIMIT 1)
  AND TRIM(aa.name) IN ('Tax Paid (Input VAT / GST)', 'Recoverable Input VAT / GST');

UPDATE account_account aa
SET report_group = v.group_code
FROM (VALUES
    ('140000', 'inventory',       'Fuel & Product Inventory',     'Fuel & Product Inventory'),
    ('220000', 'tax_payable',     'Tax Received (Output VAT / GST)', 'Output VAT / GST Payable'),
    ('221000', 'recoverable_tax', 'Tax Paid (Input VAT / GST)',    'Recoverable Input VAT / GST'),
    ('300000', 'capital',         'Owner Equity & Capital',        'Owner''s Capital')
) AS v(code, group_code, seeded_name, new_name)
WHERE aa.code = v.code
  AND aa.report_group IS NULL
  AND aa.industry_id IS NULL
  AND aa.customer_id IS NULL
  AND COALESCE(aa.is_template, FALSE) = FALSE
  AND aa.code NOT LIKE 'RAJ-%'
  AND TRIM(aa.name) IN (v.seeded_name, v.new_name);

-- ----------------------------------------------------------------------------
-- Propagate the default report group to every scoped copy of a default account
-- (fuel-station / customer / template rows) that still has no explicit
-- classification. Balance-sheet classification is metadata driven
-- (account_type.code + account_account.report_group), so a scoped copy without
-- report_group would otherwise fall back to the type default group and land in
-- a wrong row (e.g. 140000 Fuel & Product Inventory under Other Current Assets
-- instead of Inventories). Explicit user set values always win, app-created
-- copies inherit the global default, and RAJ demo accounts are untouched.
-- ----------------------------------------------------------------------------
UPDATE account_account aa
SET report_group = src.report_group
FROM account_account src
WHERE aa.report_group IS NULL
  AND aa.code NOT LIKE 'RAJ-%'
  AND src.code = aa.code
  AND src.account_type_id = aa.account_type_id
  AND src.id <> aa.id
  AND src.report_group IS NOT NULL
  AND NULLIF(TRIM(src.report_group), '') IS NOT NULL
  AND src.industry_id IS NULL
  AND src.customer_id IS NULL;

-- ----------------------------------------------------------------------------
-- Default account master labels (spec "Default account master labels").
-- Only applied while the account still carries its historical or recommended
-- label, so user-customised names are never overwritten. Codes/IDs untouched.
-- `RAJ-` demo accounts are excluded. Journal-item links are irrelevant here:
-- renaming an account does not touch its move lines or balances, so the old
-- "NOT EXISTS account_move_line" guard (which left in-use defaults unrenamed)
-- has been removed.
-- ----------------------------------------------------------------------------
UPDATE account_account aa
SET name = v.new_name
FROM (VALUES
    ('101000', 'Cash on Hand',                        'Cash on Hand',                       'Cash on Hand'),
    ('102000', 'Bank Accounts',                       'Bank Account',                       'Bank Accounts'),
    ('120000', 'Accounts Receivable',                 'Accounts Receivable',                'Accounts Receivable'),
    ('150000', 'Industry Machinery & Equipment',  'Industry Machinery & Equipment', 'Industry Machinery & Equipment'),
    ('221000', 'Recoverable Input VAT / GST',         'Tax Paid (Input VAT / GST)',         'Recoverable Input VAT / GST'),
    ('210000', 'Accounts Payable',                    'Accounts Payable',                   'Accounts Payable'),
    ('220000', 'Output VAT / GST Payable',            'Tax Received (Output VAT / GST)',    'Output VAT / GST Payable'),
    ('230000', 'Credit Card Payable',                 'Credit Card Payable',                'Credit Card Payable'),
    ('300000', 'Owner''s Capital',                    'Owner Equity & Capital',             'Owner''s Capital'),
    ('390000', 'Current Year Earnings',               'Current Year Earnings',              'Current Year Earnings')
) AS v(code, new_name, seeded_name, current_name)
WHERE aa.code = v.code
  AND aa.industry_id IS NULL
  AND aa.customer_id IS NULL
  AND COALESCE(aa.is_template, FALSE) = FALSE
  AND aa.code NOT LIKE 'RAJ-%'
  AND TRIM(aa.name) IN (v.seeded_name, v.current_name)
  AND TRIM(aa.name) <> v.new_name;
