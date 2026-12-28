# Revolution WAHA AI


> **Executive Summary (English)** — A self-hosted, data-driven SaaS platform for multimodal WhatsApp customer service. One n8n workflow routes multiple tenant sessions through PostgreSQL-backed configuration, Redis idempotency and ephemeral chat memory, local speech services, Google Gemini Flash and Google Calendar. Tenant-scoped policies, least-privilege database access and service-account credentials support an auditable deployment model.

[![DevSecOps CI](https://img.shields.io/badge/DevSecOps_CI-GitHub_Actions-2EA44F?logo=githubactions&logoColor=white)](https://github.com/eartnet09-boop/revolution-waha-ai/actions/workflows/devsecops-ci.yml)
[![n8n 2.21.0](https://img.shields.io/badge/n8n-2.21.0-EA4B71)](#stack)
[![WAHA Core 2026.11.1](https://img.shields.io/badge/WAHA_Core-2026.11.1-25D366)](#stack)
[![Speaches](https://img.shields.io/badge/Speaches-self--hosted-5B6E9E)](#stack)
[![PostgreSQL 16](https://img.shields.io/badge/PostgreSQL-16-4169E1)](#modelo-de-dados)
[![Redis 7](https://img.shields.io/badge/Redis-7-DC382D)](#stack)
[![Google Calendar API v3](https://img.shields.io/badge/Google_Calendar-API_v3-4285F4)](#onboarding-conceitual)
[![Multi-Tenant](https://img.shields.io/badge/Architecture-Multi--Tenant-6F42C1)](#escalabilidade-e-multi-tenant)
[![Security-AppSec](https://img.shields.io/badge/Security-AppSec-2EA44F)](docs/SECURITY.md)

## Visão executiva

O projeto oferece atendimento automatizado por WhatsApp para vários clientes a partir de uma única instalação self-hosted em VPS/EasyPanel. Um workflow n8n recebe eventos WAHA, identifica o tenant pela sessão, carrega configuração isolada no PostgreSQL e processa texto, áudio e chamadas. A resposta pode ser texto ou voz; tools do agente consultam disponibilidade e criam eventos no Google Calendar.

O problema operacional é crescer sem clonar workflows, misturar contexto entre clientes ou encaminhar áudio a um serviço externo. A configuração por tenant está no banco; Redis deduplica eventos; Speaches executa STT/TTS localmente. O sistema combina automação de atendimento e agendamento, mantendo a infraestrutura e os dados sob controle da implantação.

## Arquitetura

```mermaid
flowchart LR
  subgraph WAHA["WAHA Core (Multi-Sessão)"]
    S1["Sessão <TENANT_A_SESSION><br/>Tenant A"]
    S2["Sessão <TENANT_B_SESSION><br/>Tenant B"]
  end

  subgraph N8N["n8n Workflow Único (Data-Driven)"]
    WH["Webhook /webhook/waha"]
    LOOK["Lookup Cliente + Config<br/>(PostgreSQL)"]
    CTX["[CORE] Contexto do Cliente<br/>prompt + settings + timezone"]
    DEDUP["Redis Dedup<br/>waha:dedup:client:session:msg"]
    ROUTER{"Router por Evento"}
    AUDIO["STT Speaches<br/>Whisper local"]
    AGENT["Agente de IA<br/>Gemini + Tools Calendar"]
    SAN["[CORE] Sanitizar Saída"]
    OUT["Saída Texto / Voz (Kokoro TTS)"]
  end

  subgraph DB["PostgreSQL automation_db (schema app)"]
    CLI["app.clients"]
    CFG["app.client_config (RLS)"]
    LOG["app.messages_log"]
    APT["app.appointments"]
    ALT["app.system_alerts"]
  end

  subgraph REDIS["Redis 7"]
    MEM["mem:client_id:chat_id<br/>TTL 24h (LGPD)"]
  end

  subgraph CAL["Google Calendar (Service Account)"]
    G1["Agenda EAR (default)"]
    G2["Agenda secundária<br/>tenant B"]
  end

  S1 --> WH
  S2 --> WH
  WH --> LOOK
  CLI --> LOOK
  CFG --> LOOK
  LOOK --> CTX --> DEDUP --> ROUTER
  ROUTER -->|Áudio| AUDIO --> AGENT
  ROUTER -->|Texto| AGENT
  AGENT <--> MEM
  AGENT <-->|Tools| CAL
  G1 -.-> AGENT
  G2 -.-> AGENT
  AGENT --> SAN --> OUT
  OUT --> WAHA
  DEDUP -.-> LOG
  AGENT -.-> APT
```

### Diagrama 2 — Resiliência, Guardrails e Telemetria Não-Bloqueante

```mermaid
flowchart LR
  MSG["Evento WhatsApp"]
  LOCK["Redis Dedup<br/>waha:dedup:*"]
  AI["Agente Gemini"]
  SAN["[CORE] Sanitizar Saída"]
  WAHA["WAHA - Texto / Voz"]
  ALERT["[DB] Gravação de Alerta"]
  ALERTDB["app.system_alerts"]
  FALLBACK["Fallback amigável"]

  MSG --> LOCK
  LOCK -->|Primeira ocorrência| AI
  LOCK -->|Duplicada| END1["Descarta"]
  AI -->|Resposta segura| SAN --> WAHA
  AI -->|Falha IA| ALERT
  SAN -->|Tool call / JSON detectado| FALLBACK --> WAHA
  AI -->|Falha áudio| ALERT
  ALERT -->|"SECURITY DEFINER<br/>app.log_alert"| ALERTDB
  ALERT -->|"continueRegularOutput"| WAHA
  ALERTDB -.->|"views security_invoker"| NOC["NocoDB / nocodb_viewer"]
```

### Single-tenant vs. multi-tenant data-driven

| Aspecto | Um workflow por cliente | Workflow único data-driven |
|---|---|---|
| Ativação de cliente | Clonar, alterar e manter workflow | Inserir cliente e configuração no banco |
| Evolução | Alterações repetidas e divergentes | Uma mudança atende os tenants compatíveis |
| Contexto | Credenciais/configuração espalhadas | Lookup por `waha_session`, contexto por `client_id` |
| Estado | Maior risco de colisão entre sessões | Chaves Redis e memória compostas por tenant |
| Operação | Cresce a quantidade de workflows | Crescem registros e sessões, não cópias do workflow |

### Stack

| Camada | Componente | Responsabilidade |
|---|---|---|
| Orquestração | n8n 2.21.0 (`n8n-main` + `n8n-main-runner`) | Workflow, agente, memória e integrações |
| Entrada/saída WhatsApp | WAHA Core 2026.11.1 WEBJS | Sessões, eventos e envio de texto/voz |
| Persistência operacional | `n8n-main-db` | Banco de apoio do n8n |
| Dados da aplicação | PostgreSQL 16, `postgres-db`, `automation_db`, schema `app` | Tenants, configuração, logs e agendamentos |
| Estado efêmero | Redis 7 (`redis-queue`) | Deduplicação e memória conversacional isolada com TTL de 24 horas |
| Áudio local | Speaches em `http://speaches:8000` | STT Whisper e TTS Kokoro |
| LLM | Google Gemini Flash | Respostas conversacionais e Function Calling nativo; saída limitada a 600 tokens |
| Agenda | Google Calendar API v3 | Disponibilidade e criação de eventos via Service Account |

## Workflow: zonas funcionais

O workflow **`01 - WAHA Assistente Multimodal (Núcleo)`** organiza o processamento em zonas visuais:

1. **Azul — Ingestão, normalização e validação.** Identifica sessão e mensagem; consulta o tenant ativo em `app.clients` (`waha_session = $1`, usando `$json.session`). Um erro de lookup interrompe com `stopWorkflow`. Carrega a configuração via `app.get_client_config($1::uuid)`, monta o contexto e incrementa `waha:dedup:<client_id>:<session>:<msgId>` no Redis, com TTL de 86400 segundos. A mensagem segue como primeira ocorrência somente quando a contagem é `<= 1`.
2. **Cinza — Roteamento de evento.** Classifica áudio quando há `message.any`, mídia e MIME de áudio; chamada por `call.received`; texto quando há `message.any`, sem mídia e com texto não vazio após trim. Eventos restantes não seguem para resposta.
3. **Roxa — Transcrição.** Baixa a mídia autenticada do WAHA, com timeout/retries e saída de erro, e envia o binário `data` em multipart para Speaches `/v1/audio/transcriptions`, modelo `Systran/faster-whisper-base`, idioma `pt`, JSON e timeout de 120 segundos.
4. **Roxa — Unificação de entrada.** Converte texto ou transcrição em `mensagem` e define `origem: audio|texto`; sinaliza digitação no WAHA.
5. **[CORE] Calendário de Referência.** Pré-processa datas relativas usando o fuso `America/Sao_Paulo` e acrescenta uma referência temporal determinística ao contexto, sem chamadas extras de API.
6. **Verde — Agente de IA e tools.** LangChain Agent recebe mensagem, prompt dinâmico e contexto do tenant. O modelo é selecionado dinamicamente por `llm_model` no PostgreSQL; a versão validada usa Google Gemini com `maxOutputTokens = 600`. Redis Chat Memory mantém o histórico na chave `mem:<client_id>:<chat_id>` com TTL de 86400 segundos. As tools `verificar_disponibilidade` e `criar_agendamento` acessam Google Calendar; o `calendar_id` vem sempre do banco, nunca do modelo.
7. **[CORE] Sanitizar Saída.** Nó determinístico em JavaScript puro, entre o agente e os canais de saída, que remove texto de tool calls (`Calling ... with input: {...}`) e JSON bruto; conteúdo não seguro recebe uma resposta de contingência.
8. **Amarela — Decisão e envio de resposta.** Apenas entrada de áudio com `respond_in_audio=true` usa TTS Speaches Kokoro, extrai MP3 em Base64 e chama WAHA `sendVoice` com `convert: true`. Os demais casos enviam `sendText`. Ambos recebem a saída sanitizada; endpoints usam o `waha_base_url` contextual.
9. **Fallback de áudio.** Em falha na transcrição/fluxo de áudio, envia aviso amigável em texto.
10. **Fallback do agente.** Em falha do agente, envia aviso amigável ao usuário em vez de resposta técnica bruta.
11. **Calls App.** Rejeita chamadas recebidas e envia mensagem explicando que o atendimento ocorre por texto/áudio.

## Escalabilidade e multi-tenant

Um workflow atende N tenants por configuração em `app.clients` e `app.client_config`; onboarding não duplica o workflow. O identificador `client_id` acompanha o contexto e as chaves compostas evitam compartilhar estado Redis ou memória entre clientes. `app.clients` não usa RLS intencionalmente: o lookup inicial precisa resolver a sessão WAHA antes de existir contexto de tenant. RLS restringe o acesso direto às tabelas cobertas pelas policies; as funções `SECURITY DEFINER` são uma via privilegiada e têm o limite de confiança descrito em AppSec.

Configurações variáveis, incluindo `calendar_id`, fuso, duração/buffer de slot, expediente, lembretes e catálogo de serviços, ficam em `settings` JSONB. Mudanças suportadas podem ser feitas por configuração sem editar o workflow. A infraestrutura de fala self-hosted reduz o custo marginal por cliente e não envia o áudio para provedores externos. Redis já está presente; Queue Mode com workers n8n é uma evolução horizontal possível, não uma afirmação de que já esteja habilitado.

## AppSec e limites de segurança

- `n8n_app` tem privilégio mínimo: não é SUPERUSER nem tem BYPASSRLS; queries SQL usam parâmetros `$1`, `$2`, etc. Nunca interpolar expressões `{{ }}` dentro do SQL.
- RLS protege o acesso direto sujeito às policies em `client_config`, `messages_log` e `appointments` com `current_setting('app.current_tenant', true)::uuid`. `clients` permanece sem RLS para permitir o lookup inicial da sessão. As funções `SECURITY DEFINER` têm `search_path` fixo `app, public`, mas executam com privilégios do owner e não ficam automaticamente limitadas pelas policies RLS.
- `n8n_app` é um principal de confiança para `EXECUTE`: as funções aceitam `p_client_id` e não validam a autorização do tenant internamente. Embora `n8n_app` não tenha grants diretos em `appointments`, `create_appointment` é uma via `SECURITY DEFINER`; consulte esse limite em [docs/SECURITY.md](docs/SECURITY.md).
- O índice único parcial `idx_no_double_booking` impede dois agendamentos `scheduled` do mesmo cliente com o mesmo `start_time` e permite reutilizar horários cancelados. Ele não impede sobreposição entre horários iniciais diferentes.
- O lookup de sessão para em caso de erro; Redis é melhor esforço e pode continuar no ramo de saída regular se indisponível. A restrição UNIQUE de mensagens é uma defesa de persistência adicional quando a gravação for integrada.
- O LLM não escolhe `calendar_id`; o fluxo obtém o valor persistido no tenant. Credenciais de Service Account devem ser mantidas no gerenciador de credenciais, nunca neste repositório.
- A implantação preserva áudio e processamento na infraestrutura própria, contribuindo para soberania de dados e controles LGPD, mas não substitui análise jurídica, política de retenção ou controles de acesso operacionais.

Detalhes, riscos residuais e checklist de pré-produção: [docs/SECURITY.md](docs/SECURITY.md).

## Evolução Arquitetural e Guardrails de Produção (v1.2)

Após os testes de carga e segurança, a versão 1.2 introduz controles determinísticos para retenção de contexto, conteúdo de saída, custo de inferência, datas e telemetria:

1. **Privacidade por Design (LGPD) — memória efêmera no Redis.** A persistência do histórico conversacional no PostgreSQL foi substituída por Redis Chat Memory com TTL de `86400` segundos (24 horas) e chave `mem:<client_id>:<chat_id>`. O prazo automático e o escopo por tenant/conversa reduzem a retenção de PII na memória conversacional. Isso não define a retenção de outros registros de negócio ou de integrações externas.
2. **Sanitização determinística de saída — `[CORE] Sanitizar Saída`.** Uma camada em JavaScript puro fica entre o agente e as saídas WAHA/TTS. Ela intercepta vazamentos de tool calls, como `Calling ... with input: {...}`, e JSON bruto; quando não consegue produzir uma resposta segura, aplica uma contingência amigável em vez de encaminhar conteúdo técnico.
3. **Limitação de saída e migração Groq → Google Gemini.** `maxOutputTokens = 600` limita o tamanho máximo de cada resposta. A migração removeu a dependência da cota gratuita do Groq de 8.000 TPM, que causava HTTP 429 em fluxos com tool call seguido de resposta; além disso, `llama-3.3-70b-versatile` foi descontinuado. O modelo é dinâmico por tenant em `llm_model`, por exemplo `models/gemini-2.5-flash` ou `gemini-3.5-flash-lite`, conforme disponibilidade. O teto de saída complementa, mas não substitui, quota e concorrência.
4. **Engenharia de contexto temporal — `[CORE] Calendário de Referência`.** Um pré-processamento determinístico resolve referências relativas com o fuso `America/Sao_Paulo` antes da chamada ao agente. Assim, o contexto temporal não depende de inferência livre nem de uma chamada extra de API.
5. **Observabilidade sem PII e DevSecOps CI/CD.** Incidentes operacionais são registrados em `app.system_alerts` por `app.log_alert` (`SECURITY DEFINER`); no n8n, o tratamento `On Error = Continue` impede que uma falha de telemetria interrompa o atendimento, portanto o registro não deve ser tratado como confirmação de entrega. O painel NocoDB usa o papel de menor privilégio `nocodb_viewer` e views com `security_invoker = true`. O workflow [DevSecOps CI](.github/workflows/devsecops-ci.yml) executa Gitleaks em pushes/PRs para `main` e valida sintaxe de JSON e arquivos SQL não vazios em UTF-8.

## Evolução Arquitetural v1.3.0 — Agendamento Modular e Seguro

A v1.3.0 separa a **Orquestração Multimodal** do **registro transacional na agenda**. O workflow principal `01` recebe e normaliza texto/áudio, resolve o tenant, fornece contexto governado ao agente e aplica sanitização antes da resposta. Quando é necessário criar um agendamento, o agente invoca internamente o sub-workflow `01a` por meio da tool **Workflow** do n8n. O sub-workflow valida e persiste a operação; não delega ao modelo a escolha do calendário nem das regras do tenant.

### Contrato entre workflows: 12 parâmetros

Os parâmetros de contexto são lidos da configuração PostgreSQL/sessão validada e permanecem imutáveis durante a conversa. Os dados operacionais são coletados com o usuário e validados antes da gravação.

| Grupo | Parâmetro | Origem e responsabilidade |
|---|---|---|
| Contexto e governança — imutável | `client_id` | PostgreSQL; identifica o tenant autorizado |
| Contexto e governança — imutável | `calendar_id` | PostgreSQL; agenda vinculada ao tenant |
| Contexto e governança — imutável | `timezone` | PostgreSQL; fuso usado para interpretar o horário |
| Contexto e governança — imutável | `slot_min` | PostgreSQL; duração-base da reserva |
| Contexto e governança — imutável | `buffer_min` | PostgreSQL; intervalo de segurança entre reservas |
| Contexto e governança — imutável | `reminder_min` | PostgreSQL; antecedência configurada para lembretes |
| Contexto e governança — imutável | `chat_id` | Sessão validada; vincula a operação à conversa |
| Atendimento — variável | `tipo_atendimento` | Conversa; serviço solicitado |
| Atendimento — variável | `nome_cliente` | Conversa; nome fornecido para o evento |
| Atendimento — variável | `telefone_contato` | Conversa; contato informado pelo usuário |
| Atendimento — variável | `assunto` | Conversa; motivo/descrição do evento |
| Atendimento — variável | `inicio` | Conversa; horário solicitado, normalizado no fuso governado |

O modelo pode propor valores de atendimento, mas não pode substituir `client_id`, `calendar_id`, fuso, duração, buffer ou lembrete. O sub-workflow valida formato e coerência dos valores variáveis antes de qualquer efeito externo.

### Sub-workflow 01a — cinco zonas transacionais

1. **Entrada e sanitização:** valida a estrutura do payload, os tipos/campos obrigatórios e que `inicio` represente uma janela futura válida no fuso governado.
2. **Lock atômico no Redis:** adquire trava distribuída com TTL, escopada por tenant e faixa de horário. A operação atômica evita que execuções concorrentes disputem a mesma janela; o TTL limita locks órfãos.
3. **Auditoria de disponibilidade — Privacy by Design:** consulta a agenda em tempo real considerando duração `slot_min` e `buffer_min`. Ao agente retorna somente `id`, `status` e `transparency`; nomes e telefones de outros pacientes nunca são disponibilizados ao LLM.
4. **Gravação idempotente:** cria o evento com `event_id` determinístico codificado em hexadecimal (base32hex), para que retries possam reconhecer a mesma operação. Conflitos HTTP 409 são tratados como conflito de agenda, não como sucesso.
5. **Contingência padronizada:** todos os ramos retornam o mesmo formato `{ "ok": boolean, "mensagem": string }`, sem repassar detalhes internos ou dados de terceiros.

### Evidências visuais v1.3.0

![Workflow principal 01 — WAHA Assistente Multimodal v1.3.0](docs/images/010-new_workflow.png)

**Figura — Workflow principal 01.** A captura registra a orquestração multimodal v1.3.0 e seus guardrails; a faixa de homologação nela visível foi mantida conforme autorização explícita.

![Sub-workflow transacional 01a — Criar Agendamento em cinco zonas](docs/images/09-subworkflow.png)

**Figura — Sub-workflow 01a.** A captura organiza visualmente a validação de entrada, o lock distribuído, a consulta de disponibilidade, a gravação idempotente e os retornos de contingência.

### Retenção e capacidade operacional v1.3.0

A retenção automática de execuções do n8n está limitada a 24 horas por `EXECUTIONS_DATA_MAX_AGE=24`, alinhada ao TTL de 24 horas usado para memória/estado efêmero no Redis. Esse prazo se aplica às execuções do n8n e ao estado Redis configurado, não define por si só a retenção de dados de negócio, backups ou serviços externos. A infraestrutura de produção informada para esta versão é uma VPS KVM 2 com 2 vCPUs, 8 GB de RAM e 100 GB NVMe; o uso de memória observado é de aproximadamente 37%, uma medição pontual, não um limite de capacidade.

## Modelo de dados

O schema `app` contém quatro tabelas de negócio e a tabela operacional de incidentes `system_alerts`:

| Tabela | Campos e finalidade |
|---|---|
| `clients` | `id uuid PK DEFAULT gen_random_uuid()`, `name text NOT NULL`, `waha_session text NOT NULL UNIQUE`, `waha_base_url text NOT NULL`, `is_active boolean NOT NULL DEFAULT true`, `plan text NOT NULL DEFAULT 'basic'`, `created_at timestamptz NOT NULL DEFAULT now()`. Sem RLS para permitir o lookup inicial da sessão. |
| `client_config` | `client_id uuid PK FK→clients(id) ON DELETE CASCADE`, `system_prompt text NOT NULL`, `llm_provider text NOT NULL DEFAULT 'groq'`, `llm_model text NOT NULL DEFAULT 'openai/gpt-oss-20b'`, `tts_voice text NOT NULL DEFAULT 'pf_dora'`, `respond_in_audio boolean NOT NULL DEFAULT false`, `memory_window int NOT NULL DEFAULT 12`, `settings jsonb NOT NULL DEFAULT '{}'::jsonb`. RLS `tenant_config`. Os defaults exibidos são os do DDL de baseline; o workflow v1.2 usa Gemini Flash como motor principal. |
| `messages_log` | `id bigserial PK`, `client_id uuid NOT NULL FK→clients(id)`, `session text`, `chat_id text`, `msg_id text`, `direction text CHECK ('in','out')`, `kind text CHECK ('text','audio','call')`, `payload jsonb`, `created_at timestamptz DEFAULT now()`. UNIQUE `(client_id, session, msg_id)`, índice `(client_id, chat_id)` e RLS `tenant_log`. |
| `appointments` | `id uuid PK DEFAULT gen_random_uuid()`, `client_id uuid NOT NULL FK→clients(id)`, `calendar_event_id text`, `calendar_id text NOT NULL`, `patient_name text NOT NULL`, `patient_phone text NOT NULL`, `service text`, `start_time timestamptz NOT NULL`, `end_time timestamptz NOT NULL`, `status text NOT NULL DEFAULT 'scheduled' CHECK ('scheduled','cancelled','completed','no_show')`, `source_msg_id text`, `created_at timestamptz`, `updated_at timestamptz`; RLS `tenant_appointments`; índice único parcial `idx_no_double_booking` em `(client_id, start_time)` para `status = 'scheduled'`. |
| `system_alerts` | Telemetria operacional de incidentes, sem conteúdo conversacional ou dados pessoais; escrita controlada por `app.log_alert`. |

A sequence associada às mensagens é `app.messages_log_id_seq`. As funções de aplicação `SECURITY DEFINER` com `SET search_path = app, public` são:

- `app.get_client_config(p_client_id uuid) RETURNS TABLE (client_id uuid, system_prompt text, llm_provider text, llm_model text, tts_voice text, respond_in_audio boolean, memory_window integer, settings jsonb)`.
- `app.create_appointment(p_client_id uuid, p_calendar_event_id text, p_calendar_id text, p_patient_name text, p_patient_phone text, p_service text, p_start_time timestamptz, p_end_time timestamptz, p_source_msg_id text) RETURNS uuid`.
- `app.log_alert` registra incidentes operacionais em `app.system_alerts`; por ser `SECURITY DEFINER`, sua execução e os dados aceitos devem permanecer restritos e não incluir conteúdo de mensagens.

O papel `n8n_app` tem `LOGIN`, não tem `SUPERUSER` nem `BYPASSRLS`; recebe `USAGE` no schema `app`, `SELECT` em `clients` e `client_config`, `SELECT/INSERT` em `messages_log`, `USAGE/SELECT` na sequence e `EXECUTE` nas funções. Não recebe acesso direto a `appointments`. Definições completas estão em [database/02_security_rls.sql](database/02_security_rls.sql).

O painel de observabilidade usa o papel `nocodb_viewer` e views declaradas com `security_invoker = true`, de modo que as permissões do usuário que consulta sejam aplicadas às tabelas subjacentes.

**Limite de implementação:** criação de eventos reais no Calendar foi validada; a gravação automática do atendimento em `messages_log` e do agendamento em `appointments` ainda não está integrada ao workflow e permanece P1.

## Onboarding conceitual

1. Criar uma linha ativa em `app.clients` com nome do cliente, sessão WAHA exclusiva e URL base da instância.
2. Inserir em `app.client_config` o prompt e parâmetros de modelo/voz do tenant.
3. Compartilhar o calendário desejado com o principal da Google Service Account, com permissão adequada para consultar e criar eventos.
4. Salvar o `calendar_id` compartilhado em `settings` do tenant, junto com timezone, horários e catálogo de serviços. O modelo não recebe autoridade para selecionar outro calendário.
5. Registrar credenciais e configurar a sessão no sistema de deployment/gerenciador de credenciais, fora dos arquivos do repositório.

O arquivo [database/03_seed_example.sql](database/03_seed_example.sql) é um exemplo sanitizado, não contém dados reais nem substitui um processo administrativo de onboarding.

## Lições aprendidas

- O prefixo `=` em valores de `$fromAI(...)` causou HTTP 400 no Calendar e foi removido.
- `calendar_id` com caracteres como `@` precisa ser codificado com `encodeURIComponent` quando compõe uma URL.
- `SET LOCAL` não permanece entre nodes/conexões do n8n; as funções `SECURITY DEFINER` com `search_path` explícito são o mecanismo usado para operações privilegiadas controladas.
- Um espaço invisível no nome do campo binário (`" data"`) impediu a transcrição; o campo correto é `data`.
- O perfil de produção v1.3.0 informado é VPS KVM 2 (2 vCPUs, 8 GB RAM, 100 GB NVMe), com cerca de 37% de uso de memória na medição observada. O uso varia com a concorrência; limites de containers e monitoramento continuam necessários.

## Status atual e roadmap P1

| Área | Status |
|---|---|
| Lookup multi-tenant, RLS, funções `SECURITY DEFINER` e role de privilégio mínimo | Implementado e validado |
| Deduplicação Redis com chave composta e TTL | Implementado e validado; ramo Redis continua em saída regular em caso de indisponibilidade |
| STT/TTS local, resposta por texto/voz e fallbacks | Implementado e validado |
| Calls App | Rejeição e aviso por texto implementados e validados |
| Tools Calendar com Service Account e criação real de evento | Implementado e validado |
| Schema: quatro tabelas e duas funções | Implementado e validado |
| RLS em `client_config`, `messages_log` e `appointments`; anti-duplicidade por início | Implementado e validado em produção |
| VPS KVM 2: 2 vCPUs, 8 GB RAM e 100 GB NVMe; ~37% de memória observada | Perfil de produção informado na v1.3.0 |
| Persistência automática de mensagens e agendamentos no banco | **P1 — ainda não integrada ao workflow** |
| Volume persistente WAHA `/app/.media` | P1 |
| HMAC/segredo no webhook, Error Workflow global, backups | P1 |
| Rotação da senha de `n8n_app`, painel de onboarding e limites de recursos dos containers | P1 |

## Evidências visuais

Todas as figuras visuais deste documento estão em `docs/images/`. As Figuras 1–9 são evidências históricas preservadas das etapas anteriores; as Figuras 10–13 documentam a arquitetura v1.2.

### Figura 1 — Arquitetura geral n8n e integrações

![Figura 1 — Visão geral da arquitetura n8n](docs/images/01-arquitetura-n8n-overview.png)

**Legenda técnica — Figura 1.**
A captura apresenta o workflow self-hosted e suas integrações entre WAHA, n8n, PostgreSQL, Redis, Speaches, Google Gemini e Google Calendar.<br>
Ela evidencia os limites entre a entrada WhatsApp, o processamento e a resposta ao usuário.<br>
Queue Mode e persistência automática de logs permanecem fora do escopo desta evidência.

### Figura 2 — Lookup e contexto multi-tenant

![Figura 2 — Lookup da sessão e contexto multi-tenant](docs/images/02-lookup-multitenant-contexto.png)

**Legenda técnica — Figura 2.**
A captura mostra a resolução da sessão WAHA para um cliente ativo antes do processamento e o uso de `client_id` para carregar configuração e contexto.<br>
O lookup inicial de `clients` precede as policies RLS porque ainda não há tenant definido.<br>
Falhas de lookup encerram o fluxo sem processar uma identidade não validada.

### Figura 3 — Idempotência Redis e memória isolada

![Figura 3 — Deduplicação Redis e memória por tenant](docs/images/03-redis-idempotencia-memoria.png)

**Legenda técnica — Figura 3.**
A captura evidencia o incremento Redis por tenant, sessão e identificador da mensagem e o TTL operacional de 86400 segundos.<br>
A chave de memória PostgreSQL `client_id:chatId` separa o histórico de cada cliente.<br>
A restrição UNIQUE de `messages_log` complementa a deduplicação quando a gravação P1 for integrada.

### Figura 4 — Agente, tools e voz

![Figura 4 — Agente de IA, ferramentas e processamento de voz](docs/images/04-agente-ia-tools-voz.png)

**Legenda técnica — Figura 4.**
A captura apresenta o agente LangChain, o modelo Gemini configurado por tenant e o prompt dinâmico.<br>
As tools de disponibilidade e criação de agendamento conectam o agente ao Google Calendar.<br>
O pipeline usa Speaches local para STT/TTS, com preferência de resposta em voz configurável.<br>
O `calendar_id` vem da configuração persistida e não é escolhido pelo modelo.

### Figura 5 — Baseline anterior de políticas RLS

![Figura 5 — Estado do schema antes do hardening de appointments](docs/images/05-auditoria-banco-rls.png)

**Legenda técnica — Figura 5.**
A captura registra o baseline anterior à ativação de RLS em `appointments`: `client_config` e `messages_log` já estavam protegidas, enquanto `clients` e `appointments` apareciam sem RLS.<br>
Ela documenta o estado histórico do schema; o estado atual após o hardening está descrito na Figura 9.<br>
O artefato publicado apresenta metadados do schema sem credenciais ou dados pessoais.

### Figura 6 — Policies e grants no baseline anterior

![Figura 6 — Policies e grants antes do hardening de appointments](docs/images/05.01-auditoria-banco-rls.png)

**Legenda técnica — Figura 6.**
A captura documenta as policies `tenant_config` e `tenant_log` e os roles antes da ativação da policy de `appointments`.<br>
Ela complementa o baseline da Figura 5; a configuração atual inclui também `tenant_appointments`, conforme os comandos registrados na Figura 9.<br>
A imagem publicada está sanitizada e contém apenas informações de roles e policies.

### Figura 7 — Execução do workflow e validação ponta a ponta

![Figura 7 — Execução bem-sucedida do workflow multimodal](docs/images/06-resultado-whatsapp-calendar.png)

**Legenda técnica — Figura 7.**
A captura registra uma execução bem-sucedida do workflow e suas zonas de processamento.<br>
A validação real em produção confirmou entrada por texto e áudio, fallback gracioso da IA sem perda de contexto, resposta sintetizada em voz e criação de evento no Google Calendar via Service Account.<br>
O escopo visual desta figura é a execução do workflow; os resultados de conversa e Calendar estão descritos na validação de ponta a ponta abaixo.<br>
A imagem publicada está sanitizada para preservar nomes, telefones, URLs privadas, tokens e identificadores de conta.

### Figura 8 — Capacidade da VPS (evidência histórica)

![Figura 8 — Swap de 4 GiB configurado e ativo na VPS](docs/images/07-configuracao_blindagem-servidor.png)

**Legenda técnica — Figura 8.**
A captura registra a criação do swapfile de 4 GiB, permissões restritas, ativação do swap e persistência configurada em `/etc/fstab`.<br>
A captura registra o estado histórico do servidor anterior à atualização de capacidade v1.3.0.<br>
O perfil atual documentado é VPS KVM 2 com 2 vCPUs, 8 GB de RAM e 100 GB NVMe; a medição de aproximadamente 37% de memória é pontual e não substitui monitoramento.

### Figura 9 — Comandos de hardening de appointments

![Figura 9 — Comandos de hardening de app.appointments](docs/images/08-blindagem-do-banco_de_dados.png)

**Legenda técnica — Figura 9.**
A captura registra a auditoria de baseline, com RLS desativado e nenhuma policy/índice antes das alterações, e a execução bem-sucedida dos comandos que ativam RLS, criam `tenant_appointments` e `idx_no_double_booking`.<br>
A validação posterior em produção confirmou RLS e índice ativos; os valores `false` e `0` registram o baseline anterior à aplicação.

### Figura 10 — Observabilidade operacional no NocoDB

![Figura 10 — Painel NocoDB com alertas e views executivas](docs/images/09-nocodb-observability.png)

**Legenda técnica — Figura 10.**
A captura apresenta o painel administrativo NocoDB sobre os alertas operacionais e views executivas.<br>
O acesso de consulta usa `nocodb_viewer` e views `security_invoker = true`, mantendo a aplicação das permissões do usuário às tabelas subjacentes.<br>
A telemetria documentada não deve conter mensagens, transcrições, telefones ou outros dados pessoais.

### Figura 11 — Workflow completo atualizado v1.2

![Figura 11 — Workflow multimodal v1.2 com memória Redis, Gemini Flash, sanitização e telemetria](docs/images/010-new_workflow-v1.2.png)

**Legenda técnica — Figura 11.**
A captura registra o canvas do workflow principal v1.2, incluindo Redis Chat Memory, Google Gemini Flash, os nós determinísticos de contexto temporal e sanitização, e o tratamento de incidentes.<br>
As evidências 1–9 permanecem como histórico das etapas anteriores do sistema.

### Figura 12 — Sanitização determinística da saída

![Figura 12 — Nó CORE Sanitizar Saída entre o agente e os canais de resposta](docs/images/011-sanitizar_saida.png)

**Legenda técnica — Figura 12.**
A captura detalha o nó `[CORE] Sanitizar Saída`, em JavaScript puro, no caminho entre a resposta do agente e os nós de saída WAHA/TTS.<br>
O guardrail remove tool calls e JSON bruto e usa uma resposta de contingência quando a saída não é segura para encaminhamento.

### Figura 13 — Calendário de Referência

![Figura 13 — Nó CORE Calendário de Referência para contexto temporal](docs/images/012-calendario-de-referencia.png)

**Legenda técnica — Figura 13.**
A captura mostra o nó `[CORE] Calendário de Referência`, que prepara datas relativas com o fuso `America/Sao_Paulo` antes do agente.<br>
O processamento determinístico reduz ambiguidades de calendário sem realizar chamadas adicionais de API.

### Validação de resiliência em produção

O teste de ponta a ponta foi validado em produção: mensagens de texto e áudio percorrem o workflow; a IA usa fallback gracioso durante pico de taxa sem perder contexto; o sistema envia resposta sintetizada em voz e cria o evento no Google Calendar via Service Account. A gravação automática desse atendimento em `messages_log` e `appointments` continua fora do workflow e permanece P1.

## Validação Multi-Tenant em Produção (v1.2)

Na versão v1.2, dois inquilinos operam simultaneamente no mesmo workflow n8n, sem clonagem:

| Tenant validado | Sessão WAHA | Isolamento comprovado |
|---|---|---|
| Tenant A | `<TENANT_A_SESSION>` | Prompt, modelo, voz, memória, settings e agenda próprios |
| Tenant B | `<TENANT_B_SESSION>` | Prompt, modelo, voz, memória, settings e agenda próprios |

O roteamento é data-driven: `waha_session` resolve `app.clients`, `app.get_client_config(uuid)` retorna o contexto do tenant e `[CORE] Contexto do Cliente` combina prompt, `llm_model`, `tts_voice`, `memory_window`, `respond_in_audio` e `settings` JSONB. A agenda vem de `settings.calendar_id` e é compartilhada com uma identidade de serviço configurada fora do repositório, com as permissões mínimas necessárias.

### Evidências v1.2

#### Figura v1.1 — Sessões WAHA simultâneas

![Figura v1.1 — Sessões WAHA isoladas por tenant](docs/images/multitenant-waha-sessions.png)

**Legenda técnica — Figura v1.1.** A captura deve mostrar sessões ativas identificadas por placeholders no dashboard WAHA.<br>
Cada sessão é resolvida para um `client_id` diferente antes do processamento no workflow único.<br>
A imagem publicada deve ocultar URLs privadas, identificadores de contato e dados de sessão.

#### Figura v1.2 — Continuidade da conversa da clínica

![Figura v1.2 — Conversa da clínica com recuperação de contexto](docs/images/multitenant-whatsapp-clinica.png)

**Legenda técnica — Figura v1.2.** A captura demonstra recuperação exata do contexto após uma pausa e a criação de um agendamento na clínica.<br>
A memória usa `mem:<client_id>:<CHAT_ID>` no Redis com TTL de 86.400 segundos (24 horas), isolando tenant e conversa.<br>
Ocultar telefone, nome real, foto, identificadores de contato e confirmar que a saída passou pelo guardrail antes do envio.

#### Figura v1.3 — Isolamento da agenda da clínica

![Figura v1.3 — Evento criado na agenda isolada da clínica](docs/images/multitenant-calendar-isolated.png)

**Legenda técnica — Figura v1.3.** A captura deve mostrar o evento criado na agenda secundária da clínica pela Service Account.<br>
O `calendar_id` vem do PostgreSQL e não é selecionado pelo modelo; o fluxo não usa o calendário principal por e-mail.<br>
Higienizar nome do paciente, telefone, e-mail da conta, identificadores da agenda e metadados internos.

As imagens v1.2 são placeholders até que os prints sanitizados sejam adicionados em `docs/images/`. As Figuras 1–13 continuam registrando as evidências anteriores da arquitetura, RLS, recursos, NocoDB e workflow.

## Credenciais e contribuição

Não commite credenciais, senhas, tokens, exports brutos de workflow ou dados de clientes. Use placeholders genéricos como `<STRONG_PASSWORD>`, `<TENANT_ID>`, `<WAHA_BASE_URL>` e `<CALENDAR_ID>`; guarde segredos no gerenciador de credenciais do ambiente. Consulte [`.gitignore`](.gitignore), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) e [docs/SECURITY.md](docs/SECURITY.md) antes de preparar artefatos operacionais.
