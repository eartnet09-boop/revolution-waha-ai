-- Exemplo conceitual de onboarding. Valores demonstrativos; revisar antes de usar.
-- calendar_id deve identificar um calendário compartilhado com a Service Account.

INSERT INTO app.clients (
    id, name, waha_session, waha_base_url, is_active, plan
)
VALUES (
    '11111111-1111-4111-8111-111111111111',
    'CLIENTE_EXEMPLO',
    'CLIENTE_EXEMPLO',
    'https://SEU_DOMINIO_WAHA',
    true,
    'basic'
);

INSERT INTO app.client_config (
    client_id, system_prompt, llm_provider, llm_model, tts_voice,
    respond_in_audio, memory_window, settings
)
VALUES (
    '11111111-1111-4111-8111-111111111111',
    'Você é um assistente de atendimento cordial. Siga os serviços e horários configurados para este cliente.',
    'groq',
    'openai/gpt-oss-20b',
    'pf_dora',
    false,
    12,
    '{
      "calendar_id": "agenda.exemplo@group.calendar.google.com",
      "timezone": "America/Sao_Paulo",
      "slot_duration_min": 30,
      "buffer_min": 10,
      "business_hours": {
        "monday": [{"start": "09:00", "end": "17:00"}],
        "tuesday": [{"start": "09:00", "end": "17:00"}],
        "wednesday": [{"start": "09:00", "end": "17:00"}],
        "thursday": [{"start": "09:00", "end": "17:00"}],
        "friday": [{"start": "09:00", "end": "17:00"}]
      },
      "reminder_min": 60,
      "service_catalog": [
        {"name": "Consulta exemplo", "duration_min": 30}
      ]
    }'::jsonb
);
