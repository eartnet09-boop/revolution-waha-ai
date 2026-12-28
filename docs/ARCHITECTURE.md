# Arquitetura e fluxo operacional

Este documento descreve o workflow `01 - WAHA Assistente Multimodal (Núcleo)` e seus limites operacionais. A implantação é self-hosted em VPS/EasyPanel. Os nomes de serviço e versões abaixo refletem o ambiente descrito: n8n 2.21.0 (`n8n-main` e `n8n-main-runner`), PostgreSQL 16 (`postgres-db`, database `automation_db`, schema `app`), Redis 7 (`redis-queue`), WAHA Core 2026.11.1 WEBJS e Speaches em `http://speaches:8000`.

## Validação Multi-Tenant

A validação multi-tenant atende diferentes sessões no mesmo workflow n8n, sem clonagem. A resolução ocorre por `waha_session -> app.clients -> app.get_client_config(uuid) -> [CORE] Contexto do Cliente`; a documentação e as capturas devem usar identificadores genéricos para os tenants.

O contexto carrega isoladamente `system_prompt`, `llm_model`, `tts_voice`, `memory_window`, `respond_in_audio` e `settings` JSONB. Os settings incluem `calendar_id`, `timezone`, `slot_duration_min`, `buffer_min`, `reminder_min`, `business_hours` e `service_catalog`. Nenhum desses valores é compartilhado implicitamente entre tenants.

```mermaid
sequenceDiagram
    participant W as WAHA Sessão
    participant N as n8n Único
    participant PG as PostgreSQL app
    participant R as Redis
    participant AI as Gemini + Tools
    participant GC as Google Calendar

    W->>N: Webhook /webhook/waha
    N->>PG: Lookup por waha_session
    PG-->>N: client_id ativo
    N->>PG: app.get_client_config(client_id)
    PG-->>N: prompt, model, voice, memory, settings
    N->>N: [CORE] Contexto do Cliente
    N->>R: Dedup waha:dedup:client:session:msgId
    R-->>N: Primeira ocorrência
    N->>R: Chat Memory mem:client_id:chatId
    R-->>N: Último contexto válido (TTL 24h)
    N->>AI: Mensagem + contexto isolado
    AI->>GC: Disponibilidade/agendamento no calendar_id do tenant
    GC-->>AI: Resultado
    AI-->>N: Resposta
    N->>N: [CORE] Sanitizar Saída
    N-->>W: Texto ou voz isolado por tenant
```

## Arquitetura modular v1.3.0

A versão v1.3.0 separa o workflow principal `01 — Orquestração Multimodal` do sub-workflow transacional `01a — Gravação Segura na Agenda`. O fluxo principal resolve o tenant, monta o contexto governado, processa texto/áudio e sanitiza a saída. Para gravar um agendamento, aciona internamente o `01a` pela tool **Workflow** do n8n. O agente não escolhe o calendário ou as regras de negócio: esses valores são definidos pelo contexto de sessão/PostgreSQL.

### Contrato de 12 parâmetros

| Grupo e mutabilidade | Parâmetro | Origem / responsabilidade |
|---|---|---|
| Contexto e governança — imutável | `client_id` | PostgreSQL; escopo do tenant |
| Contexto e governança — imutável | `calendar_id` | PostgreSQL; agenda do tenant |
| Contexto e governança — imutável | `timezone` | PostgreSQL; fuso de interpretação |
| Contexto e governança — imutável | `slot_min` | PostgreSQL; duração da reserva |
| Contexto e governança — imutável | `buffer_min` | PostgreSQL; intervalo de segurança |
| Contexto e governança — imutável | `reminder_min` | PostgreSQL; antecedência do lembrete |
| Contexto e governança — imutável | `chat_id` | Sessão validada; conversa de origem |
| Atendimento — variável | `tipo_atendimento` | Conversa; tipo de serviço solicitado |
| Atendimento — variável | `nome_cliente` | Conversa; nome fornecido para o evento |
| Atendimento — variável | `telefone_contato` | Conversa; contato informado |
| Atendimento — variável | `assunto` | Conversa; motivo/descrição |
| Atendimento — variável | `inicio` | Conversa; início solicitado, validado no fuso governado |

O sub-workflow deve rejeitar payload incompleto ou incompatível com o contrato. Valores variáveis não podem sobrescrever os sete parâmetros de governança.

### Zonas visuais do sub-workflow 01a

1. **Entrada e sanitização:** valida estrutura, campos e tipos do payload, além de exigir uma janela temporal futura válida.
2. **Lock atômico no Redis:** obtém trava distribuída com TTL, escopada por tenant e faixa de horário, para serializar tentativas concorrentes e evitar race conditions. O TTL permite liberar locks órfãos.
3. **Auditoria de disponibilidade — Privacy by Design:** consulta disponibilidade em tempo real considerando duração do slot e buffer. A resposta destinada ao agente contém somente `id`, `status` e `transparency`; nomes e telefones de outros pacientes nunca são expostos ao LLM.
4. **Gravação idempotente:** cria evento com identificador determinístico `event_id`, em hexadecimal (base32hex), e trata HTTP 409 como conflito de gravação/agenda, sem convertê-lo em sucesso.
5. **Contrato padronizado de contingência:** todos os caminhos de sucesso, validação, conflito e erro retornam `{ "ok": boolean, "mensagem": string }`, sem detalhes internos desnecessários.

### Evidência visual

![Workflow principal 01 — WAHA Assistente Multimodal v1.3.0](images/010-new_workflow.png)

![Sub-workflow transacional 01a — Criar Agendamento em cinco zonas](images/09-subworkflow.png)

### Retenção e capacidade

O n8n limita a retenção automática de execuções a 24 horas por `EXECUTIONS_DATA_MAX_AGE=24`. O prazo é alinhado ao TTL de 24 horas do Redis para memória/estado efêmero. Isso não define a retenção de dados de negócio, backups ou dados enviados a serviços externos. A infraestrutura de produção informada para v1.3.0 é VPS KVM 2 (2 vCPUs, 8 GB RAM, 100 GB NVMe), com aproximadamente 37% de uso de memória na observação reportada; esse percentual é uma medição pontual, não uma garantia de capacidade.

## Mapa do fluxo funcional

1. **Azul — ingestão/normalização/validação:** consome eventos WAHA, extrai sessão e identificador da mensagem, resolve o tenant ativo por `waha_session = $1`, busca configuração via `app.get_client_config($1::uuid)` e monta contexto. O lookup inicial usa:

   ```sql
   SELECT id AS client_id, name, waha_base_url, is_active
   FROM app.clients
   WHERE waha_session = $1 AND is_active = true
   LIMIT 1
   ```

   O valor é `$json.session`; falha nessa consulta usa `stopWorkflow`. Todas as consultas parametrizam valores com `$1`, `$2`, etc.; não colocar `{{ }}` no SQL. A deduplicação usa Redis `INCR` em `waha:dedup:<client_id>:<session>:<msgId>`, TTL 86400 e condição de primeira ocorrência `count <= 1`.
2. **Cinza — roteamento:** áudio exige `message.any`, mídia e MIME de áudio; chamada é `call.received`; texto exige `message.any`, ausência de mídia e texto não vazio após trim. Outros eventos viram `none`.
3. **Roxa — STT:** baixa mídia autenticada pelo WAHA usando `mediaUrl`, binário `data`, timeout 30 s, retries e ramo de erro; Speaches recebe multipart em `/v1/audio/transcriptions`, campo binário `data`, modelo `Systran/faster-whisper-base`, idioma `pt`, formato JSON e timeout 120 s.
4. **Roxa — unificação:** texto ou transcrição são normalizados em `mensagem`, `origem` recebe `audio` ou `texto` e WAHA recebe indicação de digitação.
5. **[CORE] Calendário de Referência:** pré-processa datas relativas com `America/Sao_Paulo` antes da chamada ao agente, sem API adicional.
6. **Verde — agente e ferramentas:** LangChain Agent combina a mensagem com prompt dinâmico (configuração, cliente, settings e data). A camada v1.2 usa Google Gemini com `llm_model` dinâmico do PostgreSQL, como `models/gemini-2.5-flash` ou `gemini-3.5-flash-lite`, conforme disponibilidade, e `maxOutputTokens = 600`. Redis Chat Memory usa a chave `mem:<client_id>:<chat_id>` e TTL de 86400 segundos.
7. **[CORE] Sanitizar Saída:** JavaScript determinístico remove vazamentos como `Calling <tool> with input: {...}`, blocos JSON e `Tool Call ID` entre o agente e as saídas WAHA/TTS; conteúdo não seguro recebe uma resposta amigável de contingência.
8. **Amarela — resposta:** somente uma entrada originalmente de áudio e `respond_in_audio=true` gera voz: Kokoro TTS, MP3, extração em Base64 e WAHA `sendVoice` com `convert: true`. Nos demais casos usa `sendText`. Ambas as saídas recebem conteúdo sanitizado; URL base contextualizada pelo cliente (`waha_base_url`).
9. **Fallback de áudio:** erro de download/STT/rota de áudio gera aviso amigável em texto.
10. **Fallback de IA:** falha do agente resulta em mensagem amigável, sem expor erro interno.
11. **Calls App:** WAHA Calls App recebe o evento; o fluxo rejeita a chamada e envia texto explicando o canal de atendimento.

## Idempotência e persistência

`INCR` é uma operação atômica no Redis: eventos repetidos com a mesma chave incrementam o contador e apenas a primeira passagem (`<= 1`) é processada. A chave inclui cliente, sessão e mensagem para não colidir entre tenants; TTL de um dia permite expirar estado antigo automaticamente. Como numa fila de atendimento ou numa cobrança PIX, receber novamente a mesma solicitação não deve disparar de novo a ação de negócio.

O node Redis está configurado com `onError: continueRegularOutput`: indisponibilidade do cache é **fail-open** para continuidade, então pode haver processamento duplicado durante falha/evicção do Redis. O lookup do tenant usa `stopWorkflow`: é **fail-closed**, pois não se deve responder sem identidade de cliente validada. A constraint `UNIQUE (client_id, session, msg_id)` de `app.messages_log` dá uma segunda defesa persistente quando a gravação desse log for conectada.

**Limite conhecido:** o schema e a constraint existem, mas a gravação automática de eventos em `messages_log` e de agendamentos em `appointments` ainda não foi ligada ao workflow (P1).

O histórico conversacional não é persistido no PostgreSQL: Redis Chat Memory mantém a conversa em `mem:<client_id>:<chat_id>` por até 24 horas. Essa expiração vale para a memória, não para mensagens, appointments, backups ou dados de provedores externos.

## Decisão de LLM: Groq → Google Gemini

A migração para Google Gemini em v1.2 foi motivada por três limites operacionais: o plano gratuito do Groq limitava o uso a 8.000 TPM, o que causava HTTP 429 em chamadas sequenciais de tool call e resposta; o modelo `llama-3.3-70b-versatile` foi descontinuado; e a resposta precisava respeitar um teto previsível de 600 tokens. O modelo é selecionado por `client_config.llm_model`, permitindo ajustes sem clonar o workflow. Exemplos sanitizados são `models/gemini-2.5-flash` e `gemini-3.5-flash-lite`, sujeitos à disponibilidade da conta.

**Concorrência de agenda:** `idx_no_double_booking` é um índice único parcial em `(client_id, start_time)` para linhas com `status = 'scheduled'`. O PostgreSQL rejeita atomicamente duas gravações concorrentes com o mesmo cliente e horário inicial; após cancelamento, o horário pode ser reutilizado. O índice não detecta intervalos que se sobrepõem quando os horários iniciais são diferentes.

## Pipeline de voz

```mermaid
sequenceDiagram
    participant U as WhatsApp
    participant W as WAHA
    participant N as n8n
    participant S as Speaches
    participant A as Agente
    U->>W: Envia áudio
    W->>N: Webhook com mediaUrl e sessão
    N->>W: Download autenticado da mídia
    W-->>N: Binário data
    N->>S: Multipart data para /v1/audio/transcriptions
    S-->>N: Transcrição pt (Whisper)
    N->>A: mensagem normalizada + origem audio
    A-->>N: Resposta textual
    N->>N: Sanitizar saída (tool calls/JSON)
    alt respond_in_audio habilitado
        N->>S: Kokoro TTS, resposta e voz pf_dora
        S-->>N: MP3
        N->>N: Extrair Base64
        N->>W: sendVoice convert:true
        W-->>U: Voz convertida para OGG/OPUS ptt
    else Texto
        N->>W: sendText
        W-->>U: Resposta textual
    end
```

Speaches executa em `http://speaches:8000`. STT usa `Systran/faster-whisper-base`; TTS usa `speaches-ai/Kokoro-82M-v1.0-ONNX`, voz `pf_dora`, saída MP3. O node WAHA converte a voz para OGG/OPUS PTT via `convert: true`. Áudio é baixado do WAHA com autenticação e enviado ao serviço local em multipart; o campo binário precisa ser exatamente `data`.

## Tools do Calendar

O agente pode verificar disponibilidade e solicitar agendamentos usando Google Calendar API v3, autenticada por Google Service Account com escopo de Calendar. A Service Account precisa receber compartilhamento explícito no calendário. Não é OAuth2 pessoal nem senha compartilhada. `calendar_id` vem do `settings` persistido, não do LLM. `[CORE] Calendário de Referência` prepara datas relativas com `America/Sao_Paulo` antes do agente, sem uma chamada extra de API.

Cada tenant usa um `calendar_id` próprio, compartilhado com uma identidade de serviço configurada fora do repositório e com permissões mínimas de leitura/criação. O `calendar_id` deve ser o identificador da agenda compartilhada, não uma identidade de usuário; uma configuração inadequada pode resultar em HTTP 404 na API do Google Calendar.

As tools usam os argumentos estruturados definidos em n8n/LangChain e `$fromAI(...)` apenas para valores que o agente deve propor, como nome, telefone, serviço e horário. Não prefixar argumentos com `=`: esse prefixo em um `$fromAI(...)` causou HTTP 400 e foi removido. Horários devem ser ISO 8601 com offset/fuso explícito, coerentes com `timezone` do tenant. Quando argumentos ou query strings são montados em código, serializar objetos com `JSON.stringify`; codificar componentes de URL com `encodeURIComponent`, especialmente `calendar_id` que contém `@`.

Evoluções possíveis, não declaradas como funcionalidades já concluídas: usar `iCalUID`/IDs do evento para reconciliação idempotente, verificar conflitos de agenda também no instante da gravação e registrar evento/appointment de forma coordenada.

```mermaid
sequenceDiagram
    participant C as Cliente
    participant N as n8n Agent
    participant DB as PostgreSQL app
    participant T as Calendar tool
    participant G as Google Calendar API
    C->>N: Solicita horário
    N->>DB: Carrega config, timezone e calendar_id
    DB-->>N: Configuração do tenant
    N->>T: verificar_disponibilidade (horário ISO 8601)
    T->>G: Consulta calendário configurado
    G-->>T: Disponibilidade/conflitos
    T-->>N: Horários possíveis
    N->>C: Confirma dados e horário
    N->>T: criar_agendamento (argumentos do agente)
    T->>G: Cria evento no calendar_id do banco
    G-->>T: Evento criado
    T-->>N: Resultado da criação
    N->>C: Confirmação
```

## PostgreSQL, RLS e pooling

`n8n_app` não é SUPERUSER e não tem BYPASSRLS. Recebe `USAGE` no schema, `SELECT` nas tabelas necessárias, `SELECT/INSERT` em `messages_log`, uso/leitura da sequence e `EXECUTE` nas funções expostas. `client_config`, `messages_log` e `appointments` têm RLS com policies tenant-scoped. A tabela `clients` não tem RLS deliberadamente porque o primeiro lookup precisa encontrar o tenant a partir da sessão WAHA, antes de definir contexto.

As policies comparam `client_id` com `current_setting('app.current_tenant', true)::uuid`. `SET LOCAL` não atravessa nodes que podem usar conexões diferentes do pool n8n; depender disso para uma sessão longa seria incorreto. Operações privilegiadas de configuração/agendamento são encapsuladas nas funções `SECURITY DEFINER` com `SET search_path = app, public` e grants explícitos. O caminho fixo reduz o risco de resolução de objeto em schema não confiável. Não habilitar `FORCE ROW LEVEL SECURITY` neste desenho sem rever o owner e o comportamento de bypass da função: o owner precisa executar a função controlada sem bloquear a operação nas tabelas protegidas.

### Limite de confiança das funções

`SECURITY DEFINER` executa com os privilégios do owner da função; por isso, as policies RLS não limitam automaticamente as leituras/escritas feitas pela função. RLS fail-closed descreve o acesso direto de `n8n_app` quando esse acesso está sujeito às policies e o contexto de tenant está ausente ou não corresponde; não é uma garantia aplicada às chamadas das funções definer.

As definições atuais de `app.get_client_config` e `app.create_appointment` recebem `p_client_id`, mas não validam dentro da função que o chamador está autorizado para esse tenant. Portanto, `n8n_app`, que recebeu `EXECUTE`, deve ser tratado como principal de confiança para escolher os argumentos dessas chamadas. `n8n_app` não possui grants diretos em `appointments`, que tem RLS para acesso direto; ainda assim, `app.create_appointment` é uma via `SECURITY DEFINER` que insere nela e não valida a autorização do tenant. Este é um limite de segurança real, não isolamento automático garantido pela policy.

Como hardening futuro, revisar a autorização tenant-aware dentro das funções e o owner/grants, e testar chamadas diretas com IDs de outro tenant. O RLS de `appointments` e o índice único parcial contra horários iniciais duplicados já estão ativos; o índice não substitui validação de sobreposição de intervalos nem autorização interna às funções.

## Recursos e limites

A VPS de produção informada para v1.3.0 é KVM 2 com 2 vCPUs, 8 GB de RAM e 100 GB NVMe; a observação mais recente indica aproximadamente 37% de uso de memória. O percentual pode variar com concorrência e carga. Limites de containers e monitoramento continuam necessários antes de aumentar workers. Redis está disponível e permite futura migração a n8n Queue Mode, mas isso requer configuração e validação adicionais.

## Telemetria não-bloqueante e governança

Incidentes de IA e áudio são registrados em `app.system_alerts` por `app.log_alert(...)`, função `SECURITY DEFINER` que aceita apenas dados técnicos sanitizados. Os nós `[DB] log Alerta IA` e `[DB]Log Alerta Áudio` usam `onError: continueRegularOutput`, portanto a falha de logging não interrompe o fallback amigável `WAHA - Falha na IA` ou `WAHA - Falha no Áudio`.

As views `app.vw_client_overview`, `app.vw_health_summary` e `app.vw_open_alerts` usam `security_invoker = true`. O painel NocoDB utiliza `nocodb_viewer`: CRUD em `app.clients` e `app.client_config`, SELECT-only em `app.appointments`, `app.messages_log` e views, e UPDATE somente em `resolved` de `app.system_alerts`.

O trigger `app.trg_default_client_config` em `AFTER INSERT` de `app.clients` cria automaticamente `app.client_config`. Com o processo operacional realizado pelo NocoDB e credenciais já preparadas, o onboarding de um novo tenant foi validado em menos de cinco minutos.
