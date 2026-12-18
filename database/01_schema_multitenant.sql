-- Schema de aplicação multi-tenant. Executar com um owner de implantação confiável.
-- Não inserir dados reais neste arquivo.

CREATE SCHEMA IF NOT EXISTS app;

-- Intencionalmente sem RLS: o webhook precisa resolver waha_session antes
-- de existir um contexto app.current_tenant.
CREATE TABLE app.clients (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    waha_session text NOT NULL UNIQUE,
    waha_base_url text NOT NULL,
    is_active boolean NOT NULL DEFAULT true,
    plan text NOT NULL DEFAULT 'basic',
    created_at timestamptz NOT NULL DEFAULT now()
);

-- Dados de configuração do tenant; RLS é habilitada e a policy tenant_config
-- é definida em 02_security_rls.sql.
CREATE TABLE app.client_config (
    client_id uuid PRIMARY KEY
        REFERENCES app.clients(id) ON DELETE CASCADE,
    system_prompt text NOT NULL,
    llm_provider text NOT NULL DEFAULT 'groq',
    llm_model text NOT NULL DEFAULT 'openai/gpt-oss-20b',
    tts_voice text NOT NULL DEFAULT 'pf_dora',
    respond_in_audio boolean NOT NULL DEFAULT false,
    memory_window int NOT NULL DEFAULT 12,
    settings jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE TABLE app.messages_log (
    id bigserial PRIMARY KEY,
    client_id uuid NOT NULL REFERENCES app.clients(id),
    session text,
    chat_id text,
    msg_id text,
    direction text CHECK (direction IN ('in', 'out')),
    kind text CHECK (kind IN ('text', 'audio', 'call')),
    payload jsonb,
    created_at timestamptz DEFAULT now(),
    CONSTRAINT messages_log_client_session_msg_unique
        UNIQUE (client_id, session, msg_id)
);

CREATE INDEX idx_messages_log_client_chat
    ON app.messages_log (client_id, chat_id);

CREATE TABLE app.appointments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    client_id uuid NOT NULL REFERENCES app.clients(id),
    calendar_event_id text,
    calendar_id text NOT NULL,
    patient_name text NOT NULL,
    patient_phone text NOT NULL,
    service text,
    start_time timestamptz NOT NULL,
    end_time timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'scheduled'
        CHECK (status IN ('scheduled', 'cancelled', 'completed', 'no_show')),
    source_msg_id text,
    created_at timestamptz,
    updated_at timestamptz
);

CREATE INDEX idx_appointments_client_start
    ON app.appointments (client_id, start_time);

-- bigserial cria app.messages_log_id_seq quando a tabela é criada.
