-- Drop unused dropdown procedure (UI passes 'vat' or 'gst' string directly)
DROP PROCEDURE IF EXISTS public.get_tax_report_type_dropdown;
