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
