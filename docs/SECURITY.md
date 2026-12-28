# Segurança e AppSec

## Escopo e ativos

O sistema processa mensagens de WhatsApp, transcrições/áudio, configuração por cliente, dados de agenda e credenciais de integração em uma implantação self-hosted. Ativos relevantes incluem identidade de tenant (`client_id`/sessão), prompts e settings, memória conversacional efêmera no Redis, dados pessoais e eventos do Google Calendar, telemetria operacional em `app.system_alerts`, além de credenciais WAHA, PostgreSQL, Redis, Google Gemini Flash e Google Service Account.

Na arquitetura multi-tenant, diferentes sessões compartilham o workflow n8n, mas recebem contexto isolado no PostgreSQL: prompt, modelo, voz, janela de memória, resposta por áudio e settings JSONB. A agenda é isolada por `calendar_id` e acessada por uma identidade de serviço com permissões limitadas.

| Ameaça | Risco | Controles existentes / estado |
|---|---|---|
| SQL injection | Leitura/modificação entre tenants ou execução indevida | Queries n8n parametrizadas com `$1`, `$2`; não interpolar expressões `{{ }}` no SQL. |
| Confiança excessiva em função `SECURITY DEFINER` | Acesso a dados/agendamentos de outro tenant usando `p_client_id` | As funções não validam autorização do tenant internamente; `n8n_app` com `EXECUTE` é principal de confiança. RLS direta não limita automaticamente funções definer. |
| RLS bypass em acesso direto | Exposição de configuração/logs/agendamentos de outro cliente | `n8n_app` sem SUPERUSER/BYPASSRLS; policies em `client_config`, `messages_log` e `appointments` restringem acessos diretos sujeitos a elas. |
| Duplo agendamento concorrente | Dois agendamentos ativos no mesmo horário inicial | Índice único parcial em `(client_id, start_time)` para `status = 'scheduled'`; horários cancelados podem ser reutilizados. Não cobre horários sobrepostos com início diferente. |
| Acesso a appointments por função | Criação de agendamento fora do tenant esperado por chamada privilegiada | `n8n_app` não tem grants diretos e a tabela tem RLS, mas `app.create_appointment` grava via `SECURITY DEFINER` sem validar autorização do tenant. |
| Prompt/tool injection e escolha maliciosa de calendário | Acesso a calendário não autorizado | `calendar_id` sempre vem do banco/config do tenant; o modelo não o controla. Validar também os argumentos de negócio antes de criar evento. |
| Webhook forjado | Processamento e envio de mensagens não autorizadas | **P1:** HMAC/segredo no webhook ainda não implementado. Restringir rede e endpoint enquanto isso. |
| Segredos em logs, capturas ou repositório | Comprometimento de APIs/contas | Não versionar credenciais; sanitizar prints; `.gitignore` cobre arquivos e exports sensíveis. Credenciais ficam no credential store do ambiente. |
| Retenção de contexto conversacional | Histórico persiste além da finalidade ou cruza sessões/tenants | Redis Chat Memory usa TTL de 86400 segundos e chave `mem:<client_id>:<chat_id>`; a expiração reduz a retenção, mas não cobre outros registros ou cópias externas. |
| SSRF e path traversal no download de mídia | Requisição induzida a acessar host/caminho não confiável | Validação determinística do URL de mídia: apenas HTTP/HTTPS, prefixo estrito `/api/files/`, rejeição de `..` e `%2e`; a requisição é reconstruída usando somente o host interno confiável `waha_base_url`. |
| Concorrência na criação de eventos | Duas execuções tentam reservar a mesma faixa de horário | No sub-workflow 01a, lock Redis atômico por tenant/faixa com TTL, auditoria de disponibilidade considerando duração e buffer e tratamento explícito de conflito HTTP 409. |
| Exposição de dados de terceiros ao LLM | Nomes ou telefones de outros pacientes entram no contexto do agente | A auditoria de disponibilidade retorna ao agente somente `id`, `status` e `transparency`; nenhum nome ou telefone de outros pacientes deve fazer parte da resposta da tool. |
| Retenção de execuções n8n | Dados de execução permanecem acessíveis além da janela operacional | `EXECUTIONS_DATA_MAX_AGE=24` limita a retenção automática de execuções a 24 horas, alinhada ao TTL de 24 horas do Redis; outros armazenamentos têm políticas próprias. |
| Telemetria privilegiada ou com PII | Exposição de dados pessoais ou uso indevido de escrita privilegiada | `app.log_alert` grava incidentes em `app.system_alerts` via `SECURITY DEFINER`; manter entradas sem conteúdo de mensagens e limitar execução. O nó n8n usa `On Error = Continue`, então falha de logging não deve interromper o atendimento e pode deixar incidentes sem registro. |
| Acesso ao painel de observabilidade | Visualização ou alteração de dados além da função administrativa | NocoDB usa `nocodb_viewer` e views com `security_invoker = true`; verificar grants das views e tabelas subjacentes e evitar credenciais administrativas na aplicação. |
| Pressão de memória/OOM | OOM Killer pode interromper PostgreSQL ou o orquestrador durante inferência concorrente | VPS KVM 2 informada com 2 vCPUs, 8 GB de RAM e 100 GB NVMe; uso observado de memória em torno de 37%. É uma medição pontual; limites de container, monitoramento e controle de concorrência continuam necessários. A chave Redis de memória é composta por tenant e conversa e expira após 24 horas. |
| Repetição de webhook | Resposta ou ação de agenda duplicada | Redis `INCR` com chave composta e TTL; `messages_log` define UNIQUE composta como defesa adicional quando integrado. Redis é fail-open hoje. |
| Abuso de tokens ou respostas excessivas | Latência, prolixidade e consumo de quota do provedor | Google Gemini Flash usa `maxTokens = 600`; esse teto limita a saída por resposta, mas não substitui rate limiting, quotas ou controles de concorrência. |
| Vazamento de conteúdo interno do agente | Exposição de tool calls ou JSON técnico ao usuário | Nó determinístico `[CORE] Sanitizar Saída` remove padrões de tool call/JSON bruto e usa contingência segura antes dos canais WAHA/TTS. |
| Perda de mídia ou recuperação insuficiente | Incapacidade de processar/reprocessar e perda operacional | **P1:** volume persistente WAHA `/app/.media` e backups ainda precisam ser implantados/verificados. |

## Controles implementados

- **Privilégio mínimo:** `n8n_app` não é superusuário nem tem `BYPASSRLS`. Recebe apenas acesso ao schema/tabelas, sequence e funções requeridas pelo fluxo.
- **RLS no acesso direto:** políticas `tenant_config`, `tenant_log` e `tenant_appointments` com `client_id = current_setting('app.current_tenant', true)::uuid` restringem acessos diretos sujeitos a essas policies. `clients` fica intencionalmente sem RLS para permitir lookup inicial por sessão, antes de haver tenant context.
- **Funções `SECURITY DEFINER` — limite importante:** `app.get_client_config` e `app.create_appointment` executam com privilégios do owner e não ficam automaticamente limitadas pelas policies RLS. Ambas recebem `p_client_id` e as definições atuais não validam a autorização do tenant dentro das funções. Como `n8n_app` tem `EXECUTE`, deve ser tratado como principal de confiança para essas chamadas; RLS fail-closed aplica-se ao acesso direto que esteja sujeito às policies, não neutraliza essa via definer.
- **Appointments e concorrência:** `appointments` tem RLS habilitado com a policy `tenant_appointments`; `n8n_app` continua sem grants diretos na tabela. O índice único parcial `idx_no_double_booking` serializa no banco tentativas concorrentes para o mesmo `(client_id, start_time)` enquanto `status = 'scheduled'`, impedindo duplicidade exata e liberando o horário após cancelamento. Ele não detecta sobreposição de intervalos com `start_time` diferente. `create_appointment` insere via `SECURITY DEFINER`, portanto a policy não autentica automaticamente o `p_client_id` usado nessa via.
- **Memória efêmera:** o histórico conversacional operacional fica no Redis com TTL de 86400 segundos e chave `mem:<client_id>:<chat_id>`. A expiração automática e o escopo composto reduzem retenção e colisões entre conversas; não implicam expurgo de appointments, logs de negócio, backups ou dados enviados aos provedores externos.
- **Memória LGPD por tenant:** a chave Redis `mem:<client_id>:<CHAT_ID>` expira em 86.400 segundos (24 horas). O escopo composto permite recuperar exatamente o contexto após pausas sem compartilhar memória entre tenants. Essa retenção curta não substitui políticas para appointments, mensagens, backups e provedores externos.
- **Sanitização e limite de saída:** `[CORE] Sanitizar Saída` remove vazamentos de tool calls e JSON antes de WAHA/TTS e fornece contingência quando necessário. `maxTokens = 600` limita o tamanho da resposta Gemini Flash, mas proteção contra abuso também depende de limites de taxa, quotas e concorrência.
- **Proteção contra SSRF e path traversal no download de áudio (OWASP A10):** validar o URL de mídia de forma determinística antes de qualquer requisição. Aceitar somente protocolo HTTP/HTTPS e caminho iniciado estritamente por `/api/files/`; rejeitar segmentos `..` e codificações `%2e` (incluindo variações de caixa após normalização). Não usar o host fornecido pelo evento: reconstruir a requisição com o host interno confiável de `waha_base_url` e o caminho validado. Falha de validação deve interromper o download sem fallback para host externo.
- **Saída do agente:** aplicar o filtro determinístico depois do agente e antes de WAHA/TTS; bloquear padrões de chamadas internas (`Calling <tool>{...}`) e JSON bruto. Se o conteúdo não passar, retornar contingência amigável padronizada, sem encaminhar saída técnica.
- **Transação de agendamento v1.3.0:** o fluxo principal chama internamente o sub-workflow `01a` pela tool Workflow. O sub-workflow valida payload e janela futura, usa lock atômico Redis com TTL por tenant/faixa, consulta disponibilidade incluindo duração e buffer e grava idempotentemente. A consulta que chega ao LLM é minimizada a `id`, `status` e `transparency`, sem nomes ou telefones de outros pacientes. Conflito 409 segue o contrato uniforme `{ "ok": boolean, "mensagem": string }`.
- **Contrato de entrada governado:** sete parâmetros imutáveis (`client_id`, `calendar_id`, `timezone`, `slot_min`, `buffer_min`, `reminder_min`, `chat_id`) vêm do PostgreSQL/sessão; cinco valores variáveis (`tipo_atendimento`, `nome_cliente`, `telefone_contato`, `assunto`, `inicio`) são coletados na conversa e validados. O modelo não define o calendário nem as regras de negócio.
- **Retenção de execuções:** `EXECUTIONS_DATA_MAX_AGE=24` configura retenção automática de execuções n8n por 24 horas, alinhada ao TTL Redis. Confirmar o valor efetivo no ambiente de deployment; a configuração não expurga appointments, logs de negócio, backups ou registros de provedores externos.
- **Contexto temporal:** `[CORE] Calendário de Referência` interpreta datas relativas com `America/Sao_Paulo` antes da chamada ao modelo, sem API adicional. Validar timezone e comportamento em datas de transição/limites de calendário nos testes do workflow.
- **Alertas operacionais:** `app.log_alert(...)` é `SECURITY DEFINER` e escreve somente metadados em `app.system_alerts`: severidade, componente, código de erro e resumo técnico truncado. Restringir `EXECUTE`, manter a função e o owner com privilégios mínimos e nunca registrar mensagem, transcrição, telefone, prompt ou conteúdo de tool. Os nós `[DB] log Alerta IA` e `[DB]Log Alerta Áudio` usam `onError: continueRegularOutput`, preservando `WAHA - Falha na IA` ou `WAHA - Falha no Áudio`; o logging é best-effort.
- **Painel NocoDB:** `nocodb_viewer` possui CRUD apenas em `app.clients` e `app.client_config`, SELECT-only em `app.appointments`, `app.messages_log` e views, e UPDATE somente em `resolved` de `app.system_alerts`. `app.vw_client_overview`, `app.vw_health_summary` e `app.vw_open_alerts` usam `security_invoker = true`. Evitar credenciais privilegiadas no NocoDB e auditar grants subjacentes.
- **DevSecOps CI/CD:** `.github/workflows/devsecops-ci.yml` executa Gitleaks em pushes e pull requests para `main`; valida JSON e confirma que arquivos SQL são não vazios e UTF-8. Esses checks complementam, mas não substituem, revisão de código, análise de permissões e testes de isolamento.
- **SQL parametrizado:** valores fornecidos por evento/usuário devem ser bind parameters, nunca concatenação de SQL.
- **Calendar com autoridade restrita:** o calendário alvo vem de `settings` do cliente; autorização Google é uma Service Account compartilhada apenas com o calendário apropriado. Nenhuma senha pessoal/OAuth2 de usuário é necessária.
- **Tratamento de falhas desigual por intenção:** lookup de sessão usa `stopWorkflow` (fail-closed); Redis dedup usa `continueRegularOutput` (fail-open e, portanto, risco conhecido de duplicação se Redis falhar).
- **Higiene de dados:** manter dados no ambiente controlado auxilia soberania e conformidade, mas requer política de retenção, acesso e atendimento aos direitos LGPD.

## RLS, SECURITY DEFINER e pooling n8n

O contexto de tenant nas policies usa `current_setting('app.current_tenant', true)`. `SET LOCAL` é limitado à transação/conexão e não é confiável entre nodes n8n que podem retirar outra conexão do pool. Não tratar uma configuração de sessão feita em um node como contexto persistente do próximo. Se não houver contexto válido, o predicado da policy não concede linhas para acessos diretos sujeitos ao RLS; isso não autoriza assumir o mesmo comportamento dentro de uma função `SECURITY DEFINER`.

As funções atuais usam `SECURITY DEFINER` e fixam o `search_path` em `app, public`, mas executam com privilégios do owner e não são automaticamente filtradas pelas policies RLS. `app.get_client_config(p_client_id)` e `app.create_appointment(p_client_id, ...)` não validam autorização do tenant internamente. `n8n_app` tem `EXECUTE`, portanto é um principal de confiança: quem controla essa credencial pode chamar as funções com um `p_client_id` arbitrário. Revogar execução de PUBLIC e conceder explicitamente a `n8n_app` reduz a superfície de chamada, mas não substitui a autorização tenant-aware dentro das funções.

`appointments` tem RLS habilitado para acesso direto sujeito à policy `tenant_appointments`. Embora `n8n_app` não tenha grants diretos na tabela, `app.create_appointment` insere nela como função definer. A execução da função não valida a autorização do tenant internamente; a policy RLS não torna essa via automaticamente tenant-aware. O owner deve ser confiável, ter acesso apenas aos objetos necessários e nenhum usuário não confiável deve poder criar objetos nos schemas do `search_path`.

Não aplicar `FORCE ROW LEVEL SECURITY` às tabelas dessas funções sem primeiro redesenhar e testar owner/contexto: forçar RLS sobre o owner pode bloquear a operação definida. Se a arquitetura passar a depender de contexto de sessão real, documentar como o valor é estabelecido na mesma transação e conexão.

### Hardening futuro

Antes de tratar as chamadas como isoladas por tenant, redesenhar e testar a autorização dentro das funções (ou adotar um mecanismo equivalente que o chamador não possa falsificar) e reavaliar o owner/grants das funções. Testar chamadas de `n8n_app` usando IDs de tenants diferentes, acesso direto com contexto ausente e comportamento do owner/RLS. O RLS de `appointments` e seu índice de horário já estão implementados; essa recomendação futura diz respeito ao limite privilegiado das funções e não altera as assinaturas atuais.

## LGPD e soberania de dados

STT e TTS são self-hosted, reduzindo o envio de mídia de áudio a terceiros. A memória conversacional no Redis expira após 24 horas, mas isso não define a retenção de appointments, logs de negócio, backups ou dados já transmitidos. O workflow usa serviços externos de LLM (Google Gemini Flash) e calendário (Google); limitar conteúdo enviado, configurar credenciais por ambiente e documentar operadores/subprocessadores. A telemetria de incidentes deve conter somente metadados operacionais e não PII. Aplicar retenção mínima, controle de acesso, backups protegidos e processo de exclusão/atendimento aos titulares. Este documento não constitui parecer jurídico nem certificação LGPD.

## Checklist antes de produção

- [ ] Substituir `<STRONG_PASSWORD>` por segredo forte e único e rotacionar a senha de `n8n_app` antes do uso.
- [ ] Implementar verificação HMAC/segredo do webhook WAHA; até lá, limitar exposição e tráfego de entrada.
- [ ] Configurar volume persistente WAHA em `/app/.media`, validar permissões e restauração.
- [ ] Implantar backups cifrados do PostgreSQL e testar restauração.
- [ ] Criar Error Workflow global, alertas e procedimento de resposta a incidentes.
- [x] Usar o perfil de produção informado v1.3.0: VPS KVM 2, 2 vCPUs, 8 GB RAM e 100 GB NVMe; observação reportada de aproximadamente 37% de uso de memória. Confirmar sob carga, pois a medição é pontual.
- [ ] Definir e monitorar limites de RAM/CPU dos containers e concorrência de inferência; swap reduz pressão de memória, mas não garante ausência de OOM.
- [x] Usar Redis Chat Memory com chave composta por tenant/conversa e TTL de 86400 segundos; definir retenção separada para logs, appointments e backups.
- [x] Limitar retenção automática de execuções n8n a 24 horas via `EXECUTIONS_DATA_MAX_AGE=24`; verificar valor efetivo e políticas independentes de outros armazenamentos.
- [x] Aplicar `[CORE] Sanitizar Saída` antes dos canais WAHA/TTS e limitar a saída do Gemini Flash a `maxTokens = 600`; manter também quotas e limites de taxa.
- [x] Pré-processar datas relativas com `[CORE] Calendário de Referência` no fuso `America/Sao_Paulo`.
- [x] Manter telemetria operacional sem PII em `app.system_alerts` por `app.log_alert`; restringir o uso da função privilegiada e monitorar falhas de logging best-effort.
- [x] Restringir o painel NocoDB a `nocodb_viewer` e views `security_invoker = true`; revisar grants subjacentes.
- [x] Executar o workflow DevSecOps CI com Gitleaks para pushes/PRs em `main` e validações de JSON/SQL.
- [ ] Integrar e testar gravação automática em `app.messages_log` e `app.appointments` (P1); confirmar comportamento de retry/idempotência.
- [ ] Revisar grants/RLS em ambiente equivalente, testar isolamento entre tenants e confirmar que `n8n_app` não tem privilégios implícitos extras.
- [ ] Validar o trigger `app.trg_default_client_config` após cada INSERT em `app.clients` e confirmar a criação automática de `app.client_config`.
- [ ] Confirmar isolamento da deduplicação por `waha:dedup:<client_id>:<session>:<msgId>` (TTL 86400) e UNIQUE `(client_id, session, msg_id)` em `app.messages_log`.
- [ ] Hardening futuro: validar autorização tenant-aware nas funções `SECURITY DEFINER` e testar chamadas com `p_client_id` de outro tenant, pois o contexto privilegiado não é validado internamente.
- [ ] Proteger credential store e restringir compartilhamento do Google Calendar à Service Account e calendário necessários.
- [ ] Sanitizar logs e capturas; verificar que nenhum token, chave, dado pessoal ou identificador privado é publicado.
- [ ] Sanitizar capturas antes da publicação: mascarar telefone, nomes, fotos, e-mails, URLs privadas, identificadores WAHA, IDs de agenda e identidades de serviço.
- [ ] Definir retenção/expurgo de áudio, transcrições, memória e logs conforme finalidade e política LGPD.

## Gestão de credenciais

Nunca commitar senhas, tokens WAHA/Gemini, chaves de Service Account, arquivos `.env`, dumps com dados reais ou prints não sanitizados. Use placeholders nos exemplos e injete segredos pelo gerenciador de credenciais/deployment. A chave JSON da Service Account deve ficar fora do repositório e ter acesso limitado. Rotacione credenciais em caso de exposição e registre o procedimento.
