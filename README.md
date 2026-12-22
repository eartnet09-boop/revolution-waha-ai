# Revolution WAHA AI


> **Executive Summary (English)** — A self-hosted, data-driven SaaS platform for multimodal WhatsApp customer service. One n8n workflow routes multiple tenant sessions through PostgreSQL-backed configuration, Redis idempotency, local speech services, Groq and Google Calendar. Tenant-scoped policies, least-privilege database access and service-account credentials support an auditable deployment model.

[![DevSecOps CI](https://shields.io)](https://github.com)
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
- RLS protege o acesso direto sujeito às policies em `client_config`, `messages_log` e `appointments` com `current_setting('app.current_tenant', true)::uuid`. `clients` permanece sem RLS para permitir o lookup inicial da sessão. As funções `SECURITY DEFINER` têm `search_path` fixo `app, public`, mas executam com privilégios do owner e não ficam automaticamente limitadas pelas policies RLS.
- `n8n_app` é um principal de confiança para `EXECUTE`: as funções aceitam `p_client_id` e não validam a autorização do tenant internamente. Embora `n8n_app` não tenha grants diretos em `appointments`, `create_appointment` é uma via `SECURITY DEFINER`; consulte esse limite em [docs/SECURITY.md](docs/SECURITY.md).
- O índice único parcial `idx_no_double_booking` impede dois agendamentos `scheduled` do mesmo cliente com o mesmo `start_time` e permite reutilizar horários cancelados. Ele não impede sobreposição entre horários iniciais diferentes.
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
| `appointments` | `id uuid PK DEFAULT gen_random_uuid()`, `client_id uuid NOT NULL FK→clients(id)`, `calendar_event_id text`, `calendar_id text NOT NULL`, `patient_name text NOT NULL`, `patient_phone text NOT NULL`, `service text`, `start_time timestamptz NOT NULL`, `end_time timestamptz NOT NULL`, `status text NOT NULL DEFAULT 'scheduled' CHECK ('scheduled','cancelled','completed','no_show')`, `source_msg_id text`, `created_at timestamptz`, `updated_at timestamptz`; RLS `tenant_appointments`; índice único parcial `idx_no_double_booking` em `(client_id, start_time)` para `status = 'scheduled'`. |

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
- Whisper + Kokoro + n8n chegaram a cerca de 3,8 GB de RAM no pico observado. A VPS agora tem swapfile de 4 GiB persistente; limites de memória dos containers e monitoramento seguem necessários antes de escalar.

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
| VPS: 3,8 GiB de RAM e swap de 4 GiB persistente | Configurado, ativo e validado |
| Persistência automática de mensagens e agendamentos no banco | **P1 — ainda não integrada ao workflow** |
| Volume persistente WAHA `/app/.media` | P1 |
| HMAC/segredo no webhook, Error Workflow global, backups | P1 |
| Rotação da senha de `n8n_app`, painel de onboarding e limites de recursos dos containers | P1 |

## Evidências visuais

Todas as figuras visuais deste documento foram adicionadas em docs/images/ com os nomes referenciados abaixo.

### Figura 1 — Arquitetura geral n8n e integrações

![Figura 1 — Visão geral da arquitetura n8n](docs/images/01-arquitetura-n8n-overview.png)

**Legenda técnica — Figura 1.**
A captura apresenta o workflow self-hosted e suas integrações entre WAHA, n8n, PostgreSQL, Redis, Speaches, Groq e Google Calendar.<br>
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
A captura apresenta o agente LangChain, o modelo Groq configurado por tenant e o prompt dinâmico.<br>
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

### Figura 8 — Swap e capacidade da VPS

![Figura 8 — Swap de 4 GiB configurado e ativo na VPS](docs/images/07-configuracao_blindagem-servidor.png)

**Legenda técnica — Figura 8.**
A captura registra a criação do swapfile de 4 GiB, permissões restritas, ativação do swap e persistência configurada em `/etc/fstab`.<br>
O comando `free -h` confirma 3,8 GiB de RAM e 4,0 GiB de swap disponíveis no momento da captura.<br>
Essa reserva reduz a pressão de memória durante picos de Whisper + Kokoro; limites de recursos e monitoramento continuam necessários para gerenciar risco de OOM.

### Figura 9 — Comandos de hardening de appointments

![Figura 9 — Comandos de hardening de app.appointments](docs/images/08-blindagem-do-banco_de_dados.png)

**Legenda técnica — Figura 9.**
A captura registra a auditoria de baseline, com RLS desativado e nenhuma policy/índice antes das alterações, e a execução bem-sucedida dos comandos que ativam RLS, criam `tenant_appointments` e `idx_no_double_booking`.<br>
A validação posterior em produção confirmou RLS e índice ativos; os valores `false` e `0` registram o baseline anterior à aplicação.

### Validação de resiliência em produção

O teste de ponta a ponta foi validado em produção: mensagens de texto e áudio percorrem o workflow; a IA usa fallback gracioso durante pico de taxa sem perder contexto; o sistema envia resposta sintetizada em voz e cria o evento no Google Calendar via Service Account. A gravação automática desse atendimento em `messages_log` e `appointments` continua fora do workflow e permanece P1.

## Credenciais e contribuição

Não commite credenciais, senhas, tokens, exports brutos de workflow ou dados de clientes. Use placeholders como `<STRONG_PASSWORD>`, `CLIENTE_EXEMPLO`, `SEU_DOMINIO_WAHA` e `agenda.exemplo@group.calendar.google.com`; guarde segredos no gerenciador de credenciais do ambiente. Consulte [`.gitignore`](.gitignore), [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) e [docs/SECURITY.md](docs/SECURITY.md) antes de preparar artefatos operacionais.
