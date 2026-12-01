# Autenticação do áudio nativo

O áudio usa a sessão existente do PenhaS (`X-Api-Key`), sem login adicional.
Flutter resolve a conta em `/me/audio-capture/v1/identity` e entrega ao nativo
somente endpoint, token de sessão e identificador estável da proprietária.
Essa preparação ocorre no login e na inicialização autenticada, não ao apertar
gravar. `configuredOwner` consulta apenas a configuração cifrada já persistida:
exige o mesmo token e endpoint, devolve somente a proprietária e não faz HTTP.
Uma conta já preparada pode iniciar novas sessões offline, inclusive depois
de reiniciar o app. A primeira validação da conta continua exigindo rede,
assim como o primeiro login; a captura não tenta fazer essa validação.

O identificador estável é SHA-256 do namespace do backend, quebra de linha e
ID da conta. `NATIVE_AUDIO_IDENTITY_ISSUER` nomeia esse namespace; não é um
provedor de identidade e não exige um serviço externo.

Android protege a credencial com Keystore; iOS usa Keychain device-only.
Os uploaders usam a credencial persistida sem depender de um isolate Dart.
401/403 deixam o envio pendente de ação, preservando os originais.
O JWT de sessão existente não contém `exp`; sua invalidação ocorre pela remoção
da sessão no servidor (`users/auth/jwt_session.py`). Não requer refresh token.
Novo login/configuração permite retomar a fila da mesma conta.
Logout suspende uploads e remove as credenciais nativas antes de apagar a
sessão Flutter. Troca de conta não transfere a propriedade das gravações.
Troca de token suspende a configuração anterior antes de salvar a nova sessão.
Se a preparação falhar (por exemplo, conta ainda inativa), o login continua
disponível, mas a captura rejeita a configuração ausente, sem reutilizar a conta
anterior. A inicialização autenticada tenta novamente após a ativação.
O comando nativo de início confere novamente token, endpoint e proprietária
para rejeitar uma troca de conta ocorrida durante a abertura do gravador.

## Remoção da implementação experimental

Por decisão de escopo, foram removidos OIDC, PKCE, JWKS, autorização via
navegador, refresh tokens e rotação nativa. Evidências anteriores obtidas com
esse experimento são históricas e não validam o build atual.

A migração backend 0011 é mantida somente como histórico de banco já aplicado;
0012 remove sua tabela de vínculos. Nenhuma sessão, gravação ou recibo é apagado
por essa migração.
