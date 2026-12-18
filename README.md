# Revolution WAHA AI

> **Executive Summary (English)** — A self-hosted, data-driven SaaS platform for multimodal WhatsApp customer service. One n8n workflow routes multiple tenant sessions through PostgreSQL-backed configuration, Redis idempotency, local speech services, Groq and Google Calendar. Tenant-scoped policies, least-privilege database access and service-account credentials support an auditable deployment model.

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
    WA[WhatsApp] <--> WH[WAHA multi-sessão]
    WH -->|webhook| N8N[n8n workflow único]
    N8N -->|lookup da sessão| PG[(PostgreSQL 16<br/>app)]
    N8N -->|deduplicação e fila| R[(Redis 7)]
    N8N -->|STT / TTS local| SP[Speaches]
    N8N -->|modelo de linguagem| G[Groq]
    N8N -->|tools de agenda| GC[Google Calendar API v3]
    PG -.->|configuração do tenant| N8N
    N8N -->|texto ou voz| WH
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
| Estado efêmero | Redis 7 (`redis-queue`) | Deduplicação e infraestrutura para Queue Mode |
| Áudio local | Speaches em `http://speaches:8000` | STT Whisper e TTS Kokoro |
| LLM | Groq, `openai/gpt-oss-20b` | Respostas conversacionais, modelo definido por tenant |
| Agenda | Google Calendar API v3 | Disponibilidade e criação de eventos via Service Account |

## Workflow: nove zonas funcionais

O workflow **`01 - WAHA Assistente Multimodal (Núcleo)`** organiza o processamento em zonas visuais:

1. **Azul — Ingestão, normalização e validação.** Identifica sessão e mensagem; consulta o tenant ativo em `app.clients` (`waha_session = $1`, usando `$json.session`). Um erro de lookup interrompe com `stopWorkflow`. Carrega a configuração via `app.get_client_config($1::uuid)`, monta o contexto e incrementa `waha:dedup:<client_id>:<session>:<msgId>` no Redis, com TTL de 86400 segundos. A mensagem segue como primeira ocorrência somente quando a contagem é `<= 1`.
2. **Cinza — Roteamento de evento.** Classifica áudio quando há `message.any`, mídia e MIME de áudio; chamada por `call.received`; texto quando há `message.any`, sem mídia e com texto não vazio após trim. Eventos restantes não seguem para resposta.
3. **Roxa — Transcrição.** Baixa a mídia autenticada do WAHA, com timeout/retries e saída de erro, e envia o binário `data` em multipart para Speaches `/v1/audio/transcriptions`, modelo `Systran/faster-whisper-base`, idioma `pt`, JSON e timeout de 120 segundos.
4. **Roxa — Unificação de entrada.** Converte texto ou transcrição em `mensagem` e define `origem: audio|texto`; sinaliza digitação no WAHA.
5. **Verde — Agente de IA e tools.** LangChain Agent recebe mensagem, prompt dinâmico e contexto de tenant/data. Groq usa o modelo configurado no banco. Memória PostgreSQL usa chave `client_id:chatId` e janela configurada. As tools `verificar_disponibilidade` e `criar_agendamento` acessam Google Calendar; o `calendar_id` vem sempre do banco, nunca do modelo.
6. **Amarela — Decisão e envio de resposta.** Apenas entrada de áudio com `respond_in_audio=true` usa TTS Speaches Kokoro, extrai MP3 em Base64 e chama WAHA `sendVoice` com `convert: true`. Os demais casos enviam `sendText`. Endpoints usam o `waha_base_url` contextual.
7. **Fallback de áudio.** Em falha na transcrição/fluxo de áudio, envia aviso amigável em texto.
8. **Fallback do agente.** Em falha do agente, envia aviso amigável ao usuário em vez de resposta técnica bruta.
9. **Calls App.** Rejeita chamadas recebidas e envia mensagem explicando que o atendimento ocorre por texto/áudio.

## Escalabilidade e multi-tenant

Um workflow atende N tenants por configuração em `app.clients` e `app.client_config`; onboarding não duplica o workflow. O identificador `client_id` acompanha o contexto e as chaves compostas evitam compartilhar estado Redis ou memória entre clientes. `app.clients` não usa RLS intencionalmente: o lookup inicial precisa resolver a sessão WAHA antes de existir contexto de tenant. RLS restringe o acesso direto às tabelas cobertas pelas policies; as funções `SECURITY DEFINER` são uma via privilegiada e têm o limite de confiança descrito em AppSec.

Configurações variáveis, incluindo `calendar_id`, fuso, duração/buffer de slot, expediente, lembretes e catálogo de serviços, ficam em `settings` JSONB. Mudanças suportadas podem ser feitas por configuração sem editar o workflow. A infraestrutura de fala self-hosted reduz o custo marginal por cliente e não envia o áudio para provedores externos. Redis já está presente; Queue Mode com workers n8n é uma evolução horizontal possível, não uma afirmação de que já esteja habilitado.

## AppSec e limites de segurança

- `n8n_app` tem privilégio mínimo: não é SUPERUSER nem tem BYPASSRLS; queries SQL usam parâmetros `$1`, `$2`, etc. Nunca interpolar expressões `{{ }}` dentro do SQL.
- RLS protege o acesso direto sujeito às policies em `client_config` e `messages_log` com `current_setting('app.current_tenant', true)::uuid`. As funções `SECURITY DEFINER` têm `search_path` fixo `app, public`, mas executam com privilégios do owner e não ficam automaticamente limitadas pelas policies RLS.
- `n8n_app` é um principal de confiança para `EXECUTE`: as funções aceitam `p_client_id` e não validam a autorização do tenant internamente. `appointments` não tem RLS; embora `n8n_app` não tenha grants diretos nessa tabela, `create_appointment` é uma via `SECURITY DEFINER`. Consulte o limite e o hardening futuro em [docs/SECURITY.md](docs/SECURITY.md).
- O lookup de sessão para em caso de erro; Redis é melhor esforço e pode continuar no ramo de saída regular se indisponível. A restrição UNIQUE de mensagens é uma defesa de persistência adicional quando a gravação for integrada.
- O LLM não escolhe `calendar_id`; o fluxo obtém o valor persistido no tenant. Credenciais de Service Account devem ser mantidas no gerenciador de credenciais, nunca neste repositório.
- A implantação preserva áudio e processamento na infraestrutura própria, contribuindo para soberania de dados e controles LGPD, mas não substitui análise jurídica, política de retenção ou controles de acesso operacionais.

Detalhes, riscos residuais e checklist de pré-produção: [docs/SECURITY.md](docs/SECURITY.md).

## Modelo de dados

O schema `app` contém **exatamente quatro tabelas**:

| Tabela | Campos e finalidade |
|---|---|
| `clients` | `id uuid PK DEFAULT gen_random_uuid()`, `name text NOT NULL`, `waha_session text NOT NULL UNIQUE`, `waha_base_url text NOT NULL`, `is_active boolean NOT NULL DEFAULT true`, `plan text NOT NULL DEFAULT 'basic'`, `created_at timestamptz NOT NULL DEFAULT now()`. Sem RLS para permitir o lookup inicial da sessão. |
| `client_config` | `client_id uuid PK FK→clients(id) ON DELETE CASCADE`, `system_prompt text NOT NULL`, `llm_provider text NOT NULL DEFAULT 'groq'`, `llm_model text NOT NULL DEFAULT 'openai/gpt-oss-20b'`, `tts_voice text NOT NULL DEFAULT 'pf_dora'`, `respond_in_audio boolean NOT NULL DEFAULT false`, `memory_window int NOT NULL DEFAULT 12`, `settings jsonb NOT NULL DEFAULT '{}'::jsonb`. RLS `tenant_config`. |
| `messages_log` | `id bigserial PK`, `client_id uuid NOT NULL FK→clients(id)`, `session text`, `chat_id text`, `msg_id text`, `direction text CHECK ('in','out')`, `kind text CHECK ('text','audio','call')`, `payload jsonb`, `created_at timestamptz DEFAULT now()`. UNIQUE `(client_id, session, msg_id)`, índice `(client_id, chat_id)` e RLS `tenant_log`. |
| `appointments` | `id uuid PK DEFAULT gen_random_uuid()`, `client_id uuid NOT NULL FK→clients(id)`, `calendar_event_id text`, `calendar_id text NOT NULL`, `patient_name text NOT NULL`, `patient_phone text NOT NULL`, `service text`, `start_time timestamptz NOT NULL`, `end_time timestamptz NOT NULL`, `status text NOT NULL DEFAULT 'scheduled' CHECK ('scheduled','cancelled','completed','no_show')`, `source_msg_id text`, `created_at timestamptz`, `updated_at timestamptz`; índice `(client_id, start_time)`. |

A sequence associada é `app.messages_log_id_seq`. Há duas funções `SECURITY DEFINER` com `SET search_path = app, public`:

- `app.get_client_config(p_client_id uuid) RETURNS TABLE (client_id uuid, system_prompt text, llm_provider text, llm_model text, tts_voice text, respond_in_audio boolean, memory_window integer, settings jsonb)`.
- `app.create_appointment(p_client_id uuid, p_calendar_event_id text, p_calendar_id text, p_patient_name text, p_patient_phone text, p_service text, p_start_time timestamptz, p_end_time timestamptz, p_source_msg_id text) RETURNS uuid`.

O papel `n8n_app` tem `LOGIN`, não tem `SUPERUSER` nem `BYPASSRLS`; recebe `USAGE` no schema `app`, `SELECT` em `clients` e `client_config`, `SELECT/INSERT` em `messages_log`, `USAGE/SELECT` na sequence e `EXECUTE` nas funções. Não recebe acesso direto a `appointments`. Definições completas estão em [database/02_security_rls.sql](database/02_security_rls.sql).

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
- Whisper + Kokoro + n8n chegaram a cerca de 3,8 GB de RAM no pico observado. Swap e limites de memória dos containers devem ser planejados antes de escalar.

## Status atual e roadmap P1

| Área | Status |
|---|---|
| Lookup multi-tenant, RLS, funções `SECURITY DEFINER` e role de privilégio mínimo | Implementado e validado |
| Deduplicação Redis com chave composta e TTL | Implementado e validado; ramo Redis continua em saída regular em caso de indisponibilidade |
| STT/TTS local, resposta por texto/voz e fallbacks | Implementado e validado |
| Calls App | Rejeição e aviso por texto implementados e validados |
| Tools Calendar com Service Account e criação real de evento | Implementado e validado |
| Schema: quatro tabelas e duas funções | Implementado e validado |
| Persistência automática de mensagens e agendamentos no banco | **P1 — ainda não integrada ao workflow** |
| Volume persistente WAHA `/app/.media` | P1 |
| HMAC/segredo no webhook, Error Workflow global, backups | P1 |
| Rotação da senha de `n8n_app`, painel de onboarding, swap/limites RAM VPS | P1 |

## Evidências visuais

As capturas serão adicionadas em docs/images/ com os nomes acima. Os caminhos abaixo são as referências previstas; **as imagens ainda não estão presentes neste checkout**.

### Figura 1 — Arquitetura geral n8n e integrações

![Figura 1 — Visão geral da arquitetura n8n](docs/images/01-arquitetura-n8n-overview.png)

**Legenda técnica — Figura 1.**
A captura deve demonstrar a composição do serviço self-hosted e o fluxo principal do workflow.<br>
Deve evidenciar as integrações entre WAHA, n8n, PostgreSQL, Redis, Speaches, Groq e Google Calendar.<br>
O diagrama contextualiza os limites entre entrada WhatsApp, processamento e resposta ao usuário.<br>
Não implica que Queue Mode ou persistência automática de logs já estejam ativos.

### Figura 2 — Lookup e contexto multi-tenant

![Figura 2 — Lookup da sessão e contexto multi-tenant](docs/images/02-lookup-multitenant-contexto.png)

**Legenda técnica — Figura 2.**
A captura deve mostrar a resolução da sessão WAHA para um cliente ativo antes do processamento.<br>
O resultado alimenta configuração e contexto da execução a partir de `client_id`.<br>
O lookup inicial de `clients` precede a política RLS por desenho, pois ainda não há tenant definido.<br>
Falhas de lookup encerram o fluxo, evitando continuar sem identidade de cliente validada.

### Figura 3 — Idempotência Redis e memória isolada

![Figura 3 — Deduplicação Redis e memória por tenant](docs/images/03-redis-idempotencia-memoria.png)

**Legenda técnica — Figura 3.**
A captura deve evidenciar o incremento Redis por tenant, sessão e identificador da mensagem.<br>
O TTL de 86400 segundos delimita a janela de deduplicação operacional.<br>
A chave de memória PostgreSQL composta por `client_id:chatId` separa o histórico de cada cliente.<br>
A restrição UNIQUE de `messages_log` é uma salvaguarda do banco quando a gravação P1 for integrada.

### Figura 4 — Agente, tools e voz

![Figura 4 — Agente de IA, ferramentas e processamento de voz](docs/images/04-agente-ia-tools-voz.png)

**Legenda técnica — Figura 4.**
A captura deve apresentar o agente LangChain, modelo Groq configurado por tenant e prompt dinâmico.<br>
As tools de disponibilidade e criação de agendamento conectam o agente ao Google Calendar.<br>
O pipeline de áudio usa Speaches local para STT/TTS; a preferência de resposta em voz é configurável.<br>
O `calendar_id` é obtido da configuração persistida e não é escolhido pelo modelo.

### Figura 5 — Auditoria do banco e políticas RLS

![Figura 5 — Auditoria do schema e políticas RLS](docs/images/05-auditoria-banco-rls.png)

**Legenda técnica — Figura 5.**
A captura deve mostrar as tabelas do schema `app`, as políticas tenant-scoped e as funções controladas.<br>
`client_config` e `messages_log` aplicam RLS com o tenant corrente; `clients` fica sem RLS intencionalmente.<br>
O papel `n8n_app` não possui SUPERUSER nem BYPASSRLS.<br>
O artefato deve ocultar credenciais, dados pessoais e quaisquer identificadores reais.

### Figura 6 — Segunda evidência de auditoria do banco

![Figura 6 — Evidência complementar de auditoria do banco](docs/images/05.01-auditoria-banco-rls.png)

**Legenda técnica — Figura 6.**
A captura complementar deve documentar grants mínimos, constraints e/ou a definição segura das funções.<br>
`get_client_config` e `create_appointment` usam `SECURITY DEFINER` com `search_path` explícito.<br>
A imagem deve ser sanitizada e não deve expor senha, connection string ou dados de clientes.<br>
Gravação automática pelo workflow permanece P1, mesmo com a estrutura do banco definida.

### Figura 7 — Resultado no WhatsApp e Calendar

![Figura 7 — Resultado de atendimento WhatsApp e Google Calendar](docs/images/06-resultado-whatsapp-calendar.png)

**Legenda técnica — Figura 7.**
A captura deve demonstrar o resultado de uma interação de atendimento e o evento correspondente no Calendar.<br>
A criação real do evento via Service Account foi validada; isso não comprova gravação automática em `appointments`.<br>
Texto/voz e o evento visualizado devem usar dados demonstrativos ou ser devidamente anonimizados.<br>
Remover nomes, telefones, URLs privadas, tokens e identificadores de conta antes de publicar a imagem.

## Credenciais e contribuição

Não commite credenciais, senhas, tokens, exports brutos de workflow ou dados de clientes. Use placeholders como `<STRONG_PASSWORD>`, `CLIENTE_EXEMPLO`, `SEU_DOMINIO_WAHA` e `agenda.exemplo@group.calendar.google.com`; guarde segredos no gerenciador de credenciais do ambiente. Consulte [`.gitignore`](.gitignore), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) e [docs/SECURITY.md](docs/SECURITY.md) antes de preparar artefatos operacionais.
