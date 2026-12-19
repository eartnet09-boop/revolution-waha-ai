-- Executar como administrador/owner confiável durante provisionamento.
-- Substitua o placeholder por segredo forte fora do controle de versão.
-- Não use esta senha literal em produção.

CREATE ROLE n8n_app
    WITH LOGIN PASSWORD '<STRONG_PASSWORD>'
    NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;

GRANT USAGE ON SCHEMA app TO n8n_app;

GRANT SELECT ON TABLE app.clients, app.client_config TO n8n_app;
GRANT SELECT, INSERT ON TABLE app.messages_log TO n8n_app;
GRANT USAGE, SELECT ON SEQUENCE app.messages_log_id_seq TO n8n_app;

-- Policies tenant-scoped: sem app.current_tenant, o predicado não autoriza linhas.
-- app.clients permanece sem RLS para permitir o lookup inicial da sessão WAHA.
ALTER TABLE app.client_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.messages_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.appointments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS tenant_config ON app.client_config;
CREATE POLICY tenant_config ON app.client_config
    FOR ALL TO n8n_app
    USING (client_id = current_setting('app.current_tenant', true)::uuid)
    WITH CHECK (client_id = current_setting('app.current_tenant', true)::uuid);

DROP POLICY IF EXISTS tenant_log ON app.messages_log;
CREATE POLICY tenant_log ON app.messages_log
    FOR ALL TO n8n_app
    USING (client_id = current_setting('app.current_tenant', true)::uuid)
    WITH CHECK (client_id = current_setting('app.current_tenant', true)::uuid);

DROP POLICY IF EXISTS tenant_appointments ON app.appointments;
CREATE POLICY tenant_appointments ON app.appointments
    FOR ALL TO n8n_app
    USING (client_id = current_setting('app.current_tenant', true)::uuid)
    WITH CHECK (client_id = current_setting('app.current_tenant', true)::uuid);

-- Impede dois agendamentos ativos do mesmo cliente no mesmo horário inicial.
-- Horários cancelados podem ser reutilizados.
CREATE UNIQUE INDEX IF NOT EXISTS idx_no_double_booking
    ON app.appointments (client_id, start_time)
    WHERE status = 'scheduled';

CREATE OR REPLACE FUNCTION app.get_client_config(p_client_id uuid)
RETURNS TABLE (
    client_id uuid,
    system_prompt text,
    llm_provider text,
    llm_model text,
    tts_voice text,
    respond_in_audio boolean,
    memory_window integer,
    settings jsonb
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = app, public
AS $function$
    SELECT c.client_id, c.system_prompt, c.llm_provider, c.llm_model,
           c.tts_voice, c.respond_in_audio, c.memory_window, c.settings
    FROM app.client_config AS c
    WHERE c.client_id = p_client_id
$function$;

CREATE OR REPLACE FUNCTION app.create_appointment(
    p_client_id uuid,
    p_calendar_event_id text,
    p_calendar_id text,
    p_patient_name text,
    p_patient_phone text,
    p_service text,
    p_start_time timestamptz,
    p_end_time timestamptz,
    p_source_msg_id text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = app, public
AS $function$
DECLARE
    v_appointment_id uuid;
BEGIN
    INSERT INTO app.appointments (
        client_id, calendar_event_id, calendar_id, patient_name,
        patient_phone, service, start_time, end_time, source_msg_id
    )
    VALUES (
        p_client_id, p_calendar_event_id, p_calendar_id, p_patient_name,
        p_patient_phone, p_service, p_start_time, p_end_time, p_source_msg_id
    )
    RETURNING id INTO v_appointment_id;

    RETURN v_appointment_id;
END;
$function$;

REVOKE ALL ON FUNCTION app.get_client_config(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.create_appointment(
    uuid, text, text, text, text, text, timestamptz, timestamptz, text
) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION app.get_client_config(uuid) TO n8n_app;
GRANT EXECUTE ON FUNCTION app.create_appointment(
    uuid, text, text, text, text, text, timestamptz, timestamptz, text
) TO n8n_app;

-- n8n_app não recebe acesso direto a appointments; a operação ocorre
-- pela função controlada. Não habilitar FORCE RLS sem rever owners e funções.
