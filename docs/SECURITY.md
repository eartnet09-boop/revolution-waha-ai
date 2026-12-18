# Segurança e AppSec

## Escopo e ativos

O sistema processa mensagens de WhatsApp, transcrições/áudio, configuração por cliente, dados de agenda e credenciais de integração em uma implantação self-hosted. Ativos relevantes incluem identidade de tenant (`client_id`/sessão), prompts e settings, histórico conversacional/memória, dados pessoais e eventos do Google Calendar, além de credenciais WAHA, PostgreSQL, Redis, Groq e Google Service Account.

| Ameaça | Risco | Controles existentes / estado |
|---|---|---|
| SQL injection | Leitura/modificação entre tenants ou execução indevida | Queries n8n parametrizadas com `$1`, `$2`; não interpolar expressões `{{ }}` no SQL. |
| Confiança excessiva em função `SECURITY DEFINER` | Acesso a dados/agendamentos de outro tenant usando `p_client_id` | As funções não validam autorização do tenant internamente; `n8n_app` com `EXECUTE` é principal de confiança. RLS direta não limita automaticamente funções definer. |
| RLS bypass em acesso direto | Exposição de configuração/logs de outro cliente | `n8n_app` sem SUPERUSER/BYPASSRLS; policies em `client_config` e `messages_log` restringem acessos diretos sujeitos a elas. |
| Acesso a appointments | Criação/acesso de agendamento fora do tenant esperado | A tabela não tem RLS; `n8n_app` não tem grants diretos, mas `app.create_appointment` grava via `SECURITY DEFINER` sem validar autorização do tenant. |
| Prompt/tool injection e escolha maliciosa de calendário | Acesso a calendário não autorizado | `calendar_id` sempre vem do banco/config do tenant; o modelo não o controla. Validar também os argumentos de negócio antes de criar evento. |
| Webhook forjado | Processamento e envio de mensagens não autorizadas | **P1:** HMAC/segredo no webhook ainda não implementado. Restringir rede e endpoint enquanto isso. |
| Segredos em logs, capturas ou repositório | Comprometimento de APIs/contas | Não versionar credenciais; sanitizar prints; `.gitignore` cobre arquivos e exports sensíveis. Credenciais ficam no credential store do ambiente. |
| Abuso/DoS de memória | Crescimento de custo/recursos e contenção entre conversas | Chave de memória inclui `client_id:chatId` e respeita janela configurada; limitar taxa, retenção e recursos no perímetro operacional. |
| Repetição de webhook | Resposta ou ação de agenda duplicada | Redis `INCR` com chave composta e TTL; `messages_log` define UNIQUE composta como defesa adicional quando integrado. Redis é fail-open hoje. |
| Perda de mídia ou recuperação insuficiente | Incapacidade de processar/reprocessar e perda operacional | **P1:** volume persistente WAHA `/app/.media` e backups ainda precisam ser implantados/verificados. |

## Controles implementados

- **Privilégio mínimo:** `n8n_app` não é superusuário nem tem `BYPASSRLS`. Recebe apenas acesso ao schema/tabelas, sequence e funções requeridas pelo fluxo.
- **RLS no acesso direto:** políticas `tenant_config` e `tenant_log` com `client_id = current_setting('app.current_tenant', true)::uuid` restringem acessos diretos sujeitos a essas policies. `clients` fica intencionalmente sem RLS para permitir lookup inicial por sessão, antes de haver tenant context.
- **Funções `SECURITY DEFINER` — limite importante:** `app.get_client_config` e `app.create_appointment` executam com privilégios do owner e não ficam automaticamente limitadas pelas policies RLS. Ambas recebem `p_client_id` e as definições atuais não validam a autorização do tenant dentro das funções. Como `n8n_app` tem `EXECUTE`, deve ser tratado como principal de confiança para essas chamadas; RLS fail-closed aplica-se ao acesso direto que esteja sujeito às policies, não neutraliza essa via definer.
- **Appointments:** a tabela não tem RLS no schema fornecido. `n8n_app` não possui grants diretos nela, mas `create_appointment` insere via `SECURITY DEFINER`; não afirmar que esse caminho garante isolamento entre tenants.
- **SQL parametrizado:** valores fornecidos por evento/usuário devem ser bind parameters, nunca concatenação de SQL.
- **Calendar com autoridade restrita:** o calendário alvo vem de `settings` do cliente; autorização Google é uma Service Account compartilhada apenas com o calendário apropriado. Nenhuma senha pessoal/OAuth2 de usuário é necessária.
- **Tratamento de falhas desigual por intenção:** lookup de sessão usa `stopWorkflow` (fail-closed); Redis dedup usa `continueRegularOutput` (fail-open e, portanto, risco conhecido de duplicação se Redis falhar).
- **Higiene de dados:** manter dados no ambiente controlado auxilia soberania e conformidade, mas requer política de retenção, acesso e atendimento aos direitos LGPD.

## RLS, SECURITY DEFINER e pooling n8n

O contexto de tenant nas policies usa `current_setting('app.current_tenant', true)`. `SET LOCAL` é limitado à transação/conexão e não é confiável entre nodes n8n que podem retirar outra conexão do pool. Não tratar uma configuração de sessão feita em um node como contexto persistente do próximo. Se não houver contexto válido, o predicado da policy não concede linhas para acessos diretos sujeitos ao RLS; isso não autoriza assumir o mesmo comportamento dentro de uma função `SECURITY DEFINER`.

As funções atuais usam `SECURITY DEFINER` e fixam o `search_path` em `app, public`, mas executam com privilégios do owner e não são automaticamente filtradas pelas policies RLS. `app.get_client_config(p_client_id)` e `app.create_appointment(p_client_id, ...)` não validam autorização do tenant internamente. `n8n_app` tem `EXECUTE`, portanto é um principal de confiança: quem controla essa credencial pode chamar as funções com um `p_client_id` arbitrário. Revogar execução de PUBLIC e conceder explicitamente a `n8n_app` reduz a superfície de chamada, mas não substitui a autorização tenant-aware dentro das funções.

`appointments` não tem RLS. Embora `n8n_app` não tenha grants diretos na tabela, `app.create_appointment` insere nela como função definer. Assim, a ausência de grants diretos não equivale a isolamento da tabela quando a via da função está disponível. O owner deve ser confiável, ter acesso apenas aos objetos necessários e nenhum usuário não confiável deve poder criar objetos nos schemas do `search_path`.

Não aplicar `FORCE ROW LEVEL SECURITY` às tabelas dessas funções sem primeiro redesenhar e testar owner/contexto: forçar RLS sobre o owner pode bloquear a operação definida. Se a arquitetura passar a depender de contexto de sessão real, documentar como o valor é estabelecido na mesma transação e conexão.

### Hardening futuro

Antes de tratar as chamadas como isoladas por tenant, redesenhar e testar a autorização dentro das funções (ou adotar um mecanismo equivalente que o chamador não possa falsificar), revisar como `appointments` deve ser protegido e reavaliar o owner/grants das funções. Testar chamadas de `n8n_app` usando IDs de tenants diferentes, acesso direto com contexto ausente e comportamento do owner/RLS. São recomendações futuras; este repositório não implementa essas mudanças nem altera as assinaturas atuais.

## LGPD e soberania de dados

STT e TTS são self-hosted, reduzindo o envio de mídia de áudio a terceiros. O workflow ainda usa serviços externos de LLM (Groq) e calendário (Google); limitar conteúdo enviado, configurar credenciais por ambiente e documentar operadores/subprocessadores. Aplicar retenção mínima, controle de acesso, backups protegidos e processo de exclusão/atendimento aos titulares. Este documento não constitui parecer jurídico nem certificação LGPD.

## Checklist antes de produção

- [ ] Substituir `<STRONG_PASSWORD>` por segredo forte e único e rotacionar a senha de `n8n_app` antes do uso.
- [ ] Implementar verificação HMAC/segredo do webhook WAHA; até lá, limitar exposição e tráfego de entrada.
- [ ] Configurar volume persistente WAHA em `/app/.media`, validar permissões e restauração.
- [ ] Implantar backups cifrados do PostgreSQL e testar restauração.
- [ ] Criar Error Workflow global, alertas e procedimento de resposta a incidentes.
- [ ] Definir swap e limites de RAM/CPU para containers; o pico medido para Whisper + Kokoro + n8n foi cerca de 3,8 GB.
- [ ] Integrar e testar gravação automática em `app.messages_log` e `app.appointments` (P1); confirmar comportamento de retry/idempotência.
- [ ] Revisar grants/RLS em ambiente equivalente, testar isolamento entre tenants e confirmar que `n8n_app` não tem privilégios implícitos extras.
- [ ] Hardening futuro: validar autorização tenant-aware nas funções `SECURITY DEFINER` e decidir/aplicar a proteção de `appointments`; testar chamadas com `p_client_id` de outro tenant.
- [ ] Proteger credential store e restringir compartilhamento do Google Calendar à Service Account e calendário necessários.
- [ ] Sanitizar logs e capturas; verificar que nenhum token, chave, dado pessoal ou identificador privado é publicado.
- [ ] Definir retenção/expurgo de áudio, transcrições, memória e logs conforme finalidade e política LGPD.

## Gestão de credenciais

Nunca commitar senhas, tokens WAHA/Groq, chaves de Service Account, arquivos `.env`, dumps com dados reais ou prints não sanitizados. Use placeholders nos exemplos e injete segredos pelo gerenciador de credenciais/deployment. A chave JSON da Service Account deve ficar fora do repositório e ter acesso limitado. Rotacione credenciais em caso de exposição e registre o procedimento.
