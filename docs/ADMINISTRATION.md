# Administração de acessos

O painel é acessível em **Conta → Administração**, no domínio público. Não exige Tailscale. Administrador e vendedor são permissões independentes; a conta Google não pode escolher nem enviar permissões no cadastro.

## Fluxo

1. Um administrador autenticado informa e-mail Google, perfil e motivo, e confirma a autorização.
2. Vendedor já cadastrado recebe a permissão imediatamente. Para uma conta ainda ausente, a autorização é aplicada no primeiro login Google com o e-mail confirmado. A autorização pendente expira em sete dias. O painel não envia e-mails automaticamente.
3. Administrador convidado entra com sua própria conta e configura seu próprio autenticador. O convite sozinho não libera o painel.
4. Token Google válido + código TOTP liberam uma sessão administrativa de sete dias. Convites de administrador exigem que essa confirmação tenha ocorrido nos últimos dois minutos.

## Tokens Google no Android

O Google pode reutilizar um ID token ainda válido após o usuário selecionar a conta.
A data de emissão (`iat`) não comprova um novo login interativo. A API verifica
assinatura, emissor, audiência, apresentador autorizado e expiração do token.
A confirmação recente da administração é feita pelo TOTP, com proteção contra
reutilização, sessão de sete dias e janela de dois minutos para convidar admins.
O cadastro inicial continua exigindo convite válido e confirmação do novo TOTP.

## Proteções

- Identidade Google verificada criptograficamente; permissões consultadas no banco a cada requisição.
- Segundo fator individual RFC6238, 30 segundos, seis dígitos, tolerância de um passo e proteção contra reutilização.
- Segredos TOTP criptografados com AES-256-GCM e identificador da conta como dados autenticados. A chave mestra não fica no banco ou Git.
- Cinco tentativas inválidas bloqueiam novos desbloqueios por quinze minutos; sessões têm limite de requisições e expiração no servidor.
- Token administrativo aleatório de 256 bits, armazenado apenas por hash no banco e no armazenamento criptografado do Android ou em cookie Secure/HttpOnly/SameSite=Strict no site. Exige também uma sessão autenticada da mesma conta.
- Autorização de alterações dentro de transação, verificação de administrador ativo, parâmetros SQL, campos permitidos, identificador idempotente e auditoria.
- Nada de cookies administrativos ou tokens em URL/localStorage. Respostas não devem ser armazenadas em cache. Origem administrativa do navegador limitada a `https://orcex.shop`.
- Configuração do autenticador só é entregue ao próprio convidado, com prazo de dez minutos. Depois de ativada, a chave não é devolvida novamente. Uma redefinição autorizada invalida o segredo anterior e exige nova configuração pessoal.
- A aplicação não administra contas Google, senhas Google ou acesso SSH ao servidor.

## Configuração pelo operador

1. Aplique as migrations pelo processo normal, com backup verificado.
2. Gere `ADMIN_MFA_KEY` com 32 bytes aleatórios codificados em base64, em arquivo protegido do servidor. Não imprima a chave em logs, não a envie ao chat e não a comite. Inclua a variável no ambiente do serviço `api`. Guarde cópia em cofre protegido separado do backup do banco. A perda da chave exige recadastrar os autenticadores.
3. O recurso fica desativado sem essa variável. A aplicação recusa combiná-la com autenticação de demonstração ou sem Google configurado.
4. Para o primeiro administrador, com a conta Google já registrada, execute no servidor:

   `sudo python3 scripts/bootstrap_admin.py --email EMAIL_AUTORIZADO --reason 'Autorização explícita do responsável pelo projeto'`

   Esse procedimento só cria o convite inicial, não configura MFA nem cria sessão. Ele recusa execução se já existir administrador ativo.
5. O titular entra novamente no site, abre Conta → Administração e configura/confirma pessoalmente seu aplicativo autenticador. Nunca compartilhe QR, chave ou códigos.
6. Configure o proxy para impedir enquadramento da página por outros sites (`Content-Security-Policy: frame-ancestors 'none'`) e mantenha HTTPS e autenticação demonstrativa desativada.

## Recuperação e suspensão

Administradores podem editar perfis e redefinir MFA pela lista, com motivo, auditoria e confirmação TOTP recente para operações administrativas sensíveis. Se ninguém mais tiver acesso administrativo habilitado ou se o único administrador perder o autenticador, a recuperação continua exigindo um operador autorizado pelo SSH. A alternativa operacional é desabilitar a conta em `admin_accounts` e remover suas liberações em `admin_sessions`, dentro de transação; preserve o vínculo Google, o histórico e os dados dos demais usuários. Faça backup antes de qualquer intervenção direta.

## Endpoints

Leitura, configuração e alterações exigem Google verificado; os acessos são revalidados no servidor. O encerramento apenas revoga a credencial apresentada e não concede acesso nem devolve dados.

| Endpoint | Exigência adicional |
| --- | --- |
| `POST /v1/admin/enrollment` | Convite válido e identidade Google verificada; somente a própria conta ainda não ativada |
| `POST /v1/admin/session` | Identidade Google verificada + TOTP, conta habilitada e convite ainda válido na primeira ativação |
| `GET /v1/admin/overview` | Sessão MFA válida |
| `POST /v1/admin/invitations` | Sessão MFA válida, confirmação no cliente e comando validado/idempotente |
| `POST /v1/admin/lock` | Posse da credencial opaca; somente a liberação apresentada é revogada, mesmo com login expirado |

## Validação

`admin_crypto_test.dart` cobre os vetores SHA1 do RFC6238 e integridade/vínculo da criptografia. `admin_security_postgres_test.dart` cobre negação de acesso, reutilização/bloqueio de códigos, expiração/revogação de sessão, isolamento entre contas, convites e ativação individual. `admin_http_test.dart` cobre acesso público sem credenciais, vendedor, ausência de MFA, origem e recurso desligado. Os testes Flutter verificam confirmação antes de enviar autorização e remoção do painel ao expirar a sessão.

MFA reduz riscos de credencial roubada, mas TOTP pode ser alvo de phishing. Ninguém deve informar códigos em mensagens ou aprovar acessos sem conferir o e-mail e o motivo. Passkeys, recuperação autônoma e remoção de administradores pelo painel não fazem parte desta entrega.

## Sessões de acesso

Login no Android e no site permanece por até dez minutos, inclusive ao reabrir. O servidor valida um envelope assinado com finalidade própria e prazo absoluto, além de verificar a identidade Google e recarregar permissões. Uma sessão curta não pode renovar a si mesma; o prazo também é limitado à validade do token Google. Tokens não ficam no armazenamento JavaScript do navegador.

A liberação MFA dura sete dias por aparelho/navegador e conta, exigindo novo login após os dez minutos sem pedir TOTP novamente nesse período. Navegar para outra tela não revoga a liberação. Sair explicitamente remove a sessão local/cookie e revoga a liberação administrativa; Bloquear administração revoga apenas a liberação MFA. Sessões administrativas anteriores mantêm seu prazo original; a nova duração vale para novos desbloqueios. Convites de administrador continuam exigindo confirmação MFA nos últimos dois minutos.

## Usuários cadastrados

A lista permite buscar nome/e-mail e editar os perfis de vendedor e administrador. Cada alteração tem motivo obrigatório, confirmação, comando idempotente e auditoria. Remover um perfil revoga sessões administrativas e/ou convites antigos quando aplicável; ninguém altera os próprios perfis pelo painel. Autorizar/revogar administrador e redefinir MFA exigem uma confirmação TOTP nova e autorização administrativa criada nos últimos dois minutos.

Redefinir MFA não revela o segredo anterior: ele é invalidado, todas as liberações do destinatário são revogadas e uma nova configuração pessoal é autorizada por sete dias. A identidade Google, os orçamentos e o histórico permanecem. Na redefinição do próprio MFA, o vínculo de recuperação é emitido sem depender do autenticador que acabou de ser invalidado, e o administrador responsável continua identificado na auditoria.

Endpoints: `POST /v1/admin/users/:id/access` e `POST /v1/admin/users/:id/reset-mfa`. Ambos exigem identidade verificada, liberação MFA válida, motivo, comando UUID e validação de acesso no servidor. Não aceitam e-mail arbitrário para escolher uma conta existente.
