-- 211. Get Mail Server.
DROP PROCEDURE IF EXISTS public.get_mail_server;
CREATE OR REPLACE PROCEDURE public.get_mail_server(
	INOUT result json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
BEGIN
	SELECT row_to_json(login) FROM (SELECT name FROM outgoing_mail_server LIMIT 1) login INTO result;
END;
$BODY$;



-- 19. Get outgoing mail server parameters.
DROP PROCEDURE IF EXISTS public.get_outgoing_mail_server_parameters;
CREATE OR REPLACE PROCEDURE public.get_outgoing_mail_server_parameters(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$
DECLARE
    local_result JSON := result;
BEGIN

	SELECT json_agg(mail) FROM (SELECT username,password,server,default_sender,port,use_tls,use_ssl FROM settings LIMIT 1) mail INTO result;

END;
$BODY$;



-- 68. Get Email Context.
DROP PROCEDURE IF EXISTS public.get_email_context;
CREATE OR REPLACE PROCEDURE public.get_email_context(
	INOUT result json DEFAULT NULL::json)
LANGUAGE 'plpgsql'
AS $BODY$

BEGIN
	SELECT row_to_json(con) FROM (SELECT name,email,tagline,logo_url FROM settings LIMIT 1) con INTO result;
END;
$BODY$;