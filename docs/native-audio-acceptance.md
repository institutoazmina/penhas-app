# Revisão de aceitação — áudio nativo

Revisão atualizada: 2026-12-01. Escopo: preparar publicação de teste usando a autenticação
existente. Testes físicos ocorrerão depois da publicação de teste, por decisão
do responsável pelo produto. Isso não equivale a aprovação para produção.

## Decisões atualizadas em REQUISITES.md

- Reutilizar Flutter e Django/Ninja existentes; não criar app/API paralelos.
- Usar login e token de sessão existentes; remover OIDC e refresh tokens.
- Manter a proprietária estável independente do token.
- Preservar originais e fila em caso de credencial recusada.
- Publicação de teste precede a matriz física; não declarar resiliência
  qualificada em aparelhos antes de executar essa matriz.

## Conferência dos requisitos

| Requisito / histórias | Implementação e evidência | Resultado e limite |
| --- | --- | --- |
| Início explícito, indicador, parada (1–2) | `NativeAudioRecordServices`, controles Flutter, `RecordingService`, `NativeAudio`; testes de controles e Maestro | Implementado; simulador/emulador |
| Tela bloqueada e segundo plano (3–4) | Foreground service microphone, AVAudioSession/audio background, filas nativas | Mecanismos implementados; matriz física após publicação |
| Offline e confirmação local antes da rede (5–6) | Identidade validada no login e persistida nativamente; início sem HTTP; `EvidenceStore`, journal, AES-GCM | Corrigido em 01/12: novas sessões com backend inacessível e reinício do app, via Maestro em iOS/Android |
| Interrupção, retomada e ação requerida (7–8) | `CaptureSession`, `SessionState`, callbacks nativos, quarentena | Testes nativos; chamadas/rotas reais pendentes |
| Cobertura, motivo desconhecido, pausa (9–11) | Auditoria persistida, fontes e limites estimados; testes de relógio/retomada | Implementado; limites temporais documentados no contrato |
| Pendência e confirmação visíveis (12) | `SignedDelivery`, `SyncRetryState`, lista Flutter | Recibo durável antes de confirmação; testes de recibos inválidos |
| Falta de espaço e permissão (13) | Erros de captura, controles de permissão, testes de escrita | Injeção automatizada; armazenamento cheio físico pendente |
| Diretório privado (14) | Android noBackupFilesDir, iOS Library/PenhasEvidence; Keystore/Keychain | Implementado; proteção com aparelho bloqueado ainda física |
| Retomada do envio (15) | WorkManager, background URLSession, inventário persistido | Testes de scheduler e recuperação; ensaio iOS sem OIDC concluído com 9/9 recibos no simulador |
| Assinatura, hashes, ordem (16) | P-256, canonização comum, cadeia; testes Swift/Kotlin/backend e vetor independente | `start` local assinado antes da captura; integração verifica a nova sequência |
| Tempo do aparelho versus servidor (17) | Manifesto declarado, observação monotônica e recibo separados | Epoch por processo; nunca comparar contadores de epochs diferentes |
| Origem/confiança da interrupção (18) | `user`, `os_callback`, `recovery_inference`; gap estimado | Testado; não atribui chamada/bateria sem observação |
| Exportação independente (19) | ZIP accepted_prefix + verificador Python + UI | Testes de adulteração; chooser/save físico pendente |
| Isolamento por conta (20) | `user_jwt`, vínculo de chave, owner, queries por conta | Testes de autorização e identidade passaram |
| Versões/trilha no servidor (21) | S3 versionado, leitura da versão exata, recibos e auditoria | Integração MiniStack; IAM/KMS/retention reais pendentes |
| Idempotência/conflitos (22) | Ingestão contígua, reconciliação, auditoria de conflito | Testes backend passaram |
| Simular falhas (23) | Fontes/relógio/escrita substituíveis, integração e gates HTTP | Implementado; não substitui qualificação física |

## Correções após a revisão — 01/12

As três não conformidades apontadas foram implementadas e testadas:

1. `start` assinado localmente antes de receber amostras, sem rede. Representa
   a solicitação da usuária; não promete áudio. Falha de assinatura impede o
   início e preserva a intenção incerta para recuperação.
2. Manifestos incluem epoch do processo e observação monotônica real.
   Eventos usam a observação da transição persistida; segmentos usam a
   observação da finalização. Não se inventa um instante de início monotônico
   para áudio recuperado. Duração continua derivada das amostras.
3. Novo transporte multipart, um registro por requisição, com áudio em
   temporário de disco e hash/leitura de 64 KiB no backend. Admissão por
   processo e retry persistente protegem o processamento; detalhes e limites
   em `docs/native-audio-upload.md`.

Validação: **119 testes backend, 50 Swift e 47 Kotlin**, incluindo
S3 compatível, reenvio após perda de resposta, recibos e originais preservados.
Plugin Android compilado e testes de scheduler aprovados; build iOS simulator
compilado com o novo transporte e leitura de `Retry-After`.
Os ensaios Maestro e background descritos abaixo antecedem esse transporte:
não constituem uma nova qualificação de URLSession em segundo plano.

## Correções da revisão e gravação exclusivamente nativa

- Nova captura após `needs_user_action`: regressão Flutter falhou antes da
  correção e passou depois; preserva a sessão anterior e inicia outra por ação
  explícita da usuária, sem exigir rede.
- Falha observada de captura agora persiste `capture_error`, origem
  `native_observation` e motivo `capture_failed`. Regressões Swift/Kotlin
  verificam o evento após reabrir o armazenamento e preservação dos bytes.
- Exportação de cadeia iniciada por `start`: regressão retornava 409 e agora
  passa pela API e pelo verificador independente. Ingestão e verificador
  compartilham a mesma validação do manifesto.
- Construção do gravador e persistência criptografada foram centralizadas.
- Removidos gravador Flutter legado, rotação por timers e feature flag.
  `flutter_sound`, sua interface, implementação web e pod foram removidos.
  Reprodução reutiliza just_audio, já presente no app, com testes de falha,
  conclusão, descarte e identificação dos containers AAC/MP4/WAV.

Validação no checkout da PR: **1.011 testes Flutter passaram / 35 ignorados**;
Swift **48 passaram / 2 integrações ignoradas** e Kotlin **45 passaram / 2
integrações ignoradas** (sem token nesse comando). Backend **126 passaram**
com PostgreSQL/MiniStack. Geração de código, build iOS simulator e compilação
do plugin Android passaram. O tamanho dos artefatos release não foi comparado;
qualificação em hardware continua necessária antes da distribuição final.

## Limites de evidência e implantação (distintos de bugs funcionais)

### Watermark e cleanup — TDD

`NATIVE_AUDIO_DISK_WATERMARK_MB=100` mantém reserva livre, além do orçamento
conservador de cada requisição. Locks de filesystem compartilham as reservas
entre workers. Falta de capacidade retorna 503 com retry; a fila permanece no
aparelho. A limpeza automática e o comando `cleanup_native_audio_uploads`
preservam uploads ativos e removem diretórios de processos mortos.

Os testes novos da API e cleanup falharam antes das respectivas correções e
passaram depois, incluindo duas instâncias WSGI em processos distintos,
SIGKILL durante upload, disco caindo abaixo da reserva durante recebimento e
falha de storage seguida de reenvio sem duplicação. Regressão backend:
**125 testes passaram**, com S3 compatível. Os testes Swift/Kotlin de
recuperação passaram também para `upload_disk_busy`, preservando bytes,
estado pendente e prazo persistido. A fila nativa já tratava 503 corretamente;
essa etapa acrescentou cobertura, sem alteração do comportamento do cliente.

A proteção ainda depende de configuração de ingresso sem buffering ilimitado,
workers compartilhando a área gerenciada e disco local. O watermark é controle
de admissão, não uma quota do filesystem contra outros serviços da instância.

### Demais limites

- Exportação cobre somente o prefixo aceito pelo servidor. Intenções locais
   em quarentena/itens não sincronizados não fazem parte desse pacote.
- O ZIP tem limite de 256 MiB em memória; a especificação exige streaming
  explicitamente para ingestão, não para exportação. O limite deve ser informado.
- Recibos não são assinados pelo servidor: o verificador offline verifica
   estrutura e vínculos, sem autenticar sozinho a origem de todo recibo.
- Hardware, queda de energia, retenção efetiva, IAM/KMS e política de exclusão
   continuam fora das evidências locais.
- Na inicialização do emulador Android foram observadas falhas do serviço
  legado `flutter_background_service` ao receber BOOT_COMPLETED
  (`ForegroundServiceStartNotAllowedException`). Não veio do novo gravador
  nativo; demanda investigação antes de qualificar o comportamento após boot.

## Correção offline e revisão de 01/12

Causa reproduzida por teste: `NativeAudioRecordServices.start()` chamava a
API de identidade mesmo com conta já persistida nativamente. O teste falhou
com `ClientException: No network` antes da correção.

A identidade agora é preparada no login; a captura só consulta o vínculo
local protegido, conferindo token e endpoint. Logout/troca de conta removem
o vínculo ativo; arquivos anteriores permanecem. Uma segunda conferência na
fronteira nativa impede usar a configuração de uma conta que mudou durante
a abertura do gravador. Nenhuma conexão é tentada no início da captura.

Evidência de interface, além dos testes com canal simulado:

- iOS: proxy do backend desligado; duas novas sessões, uma após reinício do
  app, geraram **15 originais cifrados / 17 registros** sem recibos enquanto
  offline. Após restaurar a rede, backend confirmou **17/17 registros**;
  versões S3, hashes e bytes dos 15 áudios verificados.
- Android: encaminhamento ADB da porta do backend removido; o fluxo
  `e2e/maestro/native-audio-offline.yaml` iniciou e parou duas novas sessões
  após relançamentos. A primeira execução encontrou um seletor de estado
  ausente na árvore de acessibilidade, apesar da captura ativa; o seletor
  foi corrigido e o fluxo passou. Incluindo essa captura, **23 originais
  cifrados / 26 registros**, todos finalizados sem recibos enquanto offline.
  Depois de restaurar o acesso, **26/26 recibos** conferidos contra o backend,
  com versões S3 e hashes dos 23 áudios. Originais locais preservados nas duas
  plataformas. Resumo em `offline-acceptance/verification-final.json`.
- Não foi usado modo avião físico: o backend configurado ficou inacessível.
- Testes automatizados cobrem login com preparação, login offline na mesma
  sessão, reconstrução dos serviços Dart, nova gravação, conta não preparada,
  troca de conta/endpoint e remoção da sessão.
- Flutter completo em modo CI: **1019 passaram, 36 ignorados**. O teste de
  login nativo era executado separadamente na fase opt-in; agora roda por padrão.
- Suíte focada com áudio nativo habilitado: **12 passaram**, incluindo logout.
  Scheduler Android: **3 passaram**. Análise estática focada sem problemas.
- Builds debug Android e iOS simulator compilaram com a correção.
  Os builds release listados mais abaixo são anteriores a esta correção e
  precisam ser regenerados antes de qualquer distribuição.
- Evidências locais: `$TMPDIR/opencode/offline-acceptance/` e
  `$TMPDIR/opencode/offline-*.log`.

Os requisitos não foram relaxados. A matriz acima foi relida junto dos
adaptadores Flutter/nativos, armazenamento, validadores, ingestão e exportação.
A ausência de teste de início de gravação sem rede foi a falha da revisão
anterior: testar upload offline não testava o início da captura offline.

## Regressão depois da remoção

### iOS: observação sem reabertura em primeiro plano

Na sessão `8b35fbb0-c40f-4ddd-abc2-626d459a54ac`, com login normal,
o processo 83344 foi encerrado por SIGKILL após parada explícita da captura.
O sistema reativou o app como processo 85436 para callbacks de URLSession.
Após 918 segundos, havia **4/9 recibos contíguos**, sem reabertura manual.
Os quatro recibos conferem com as versões exatas dos objetos no backend,
incluindo bytes, hashes e proprietária. Os oito originais criptografados e o
journal assinado permaneceram idênticos ao snapshot anterior ao encerramento.

É evidência de entrega parcial e reativação pelo sistema no simulador, não de
esvaziamento completo da fila nem de qualificação física. O log também contém
um callback HTTP 400: os logs HTTP do backend o associam à sessão experimental
anterior `5f9e89f8-f81f-42be-98e4-1ccb0d212400`, não à sessão atual.

Na segunda observação, após **2485 segundos (41min25s)**, havia **6/9 recibos
contíguos**. Todos os seis foram conferidos contra bytes, hashes, proprietária e
versões exatas S3. Os oito originais e o journal continuavam intactos.
Os callbacks bem-sucedidos ocorreram com intervalos aproximados de 1, 2, 4, 8
e 16 minutos; isso é observação do agendamento, não garantia de prazo futuro.
Para evitar o timeout de uma hora da infraestrutura do ensaio, o proxy foi
reiniciado com a passagem liberada e janela de quatro horas; essa troca implica
uma breve indisponibilidade do proxy. Um novo coletor grava
`callbacks-extended.log`. O app não foi aberto nem reiniciado manualmente.
Entrega completa ainda pendente; próxima observação agendada em 125 minutos.
Evidências: `$TMPDIR/opencode/ios-session-background/`.

Terceira observação: após **10062 segundos (2h47min42s)**, **8/9 recibos**
contíguos, conferidos com as versões S3, hashes, bytes e proprietária. Todos os
oito segmentos de áudio estão confirmados; falta o registro final `stop`.
Originais locais e journal permanecem intactos. Os últimos callbacks HTTP 200
foram às 18:36:41 e 19:36:43 locais, sem abertura manual do app.
Será feita uma última observação em 35 minutos; se ainda incompleta, esta
rodada será encerrada como parcial, sem estender indefinidamente o ensaio.

**Resultado final: entrega completa no simulador — 9/9 recibos.**
O registro final `stop` foi recebido às **20:36:43 locais**
(`2026-11-30T23:36:43.946660+00:00`), aproximadamente **3h10min** após
o encerramento do processo. A observação final ocorreu aos 12209 segundos.
O sistema acordou o app para o callback HTTP 200 às 20:36:44; não houve
abertura ou reinicialização manual do app durante a espera.

- Nove recibos contíguos conferidos com os registros da conta 52 no backend.
- Payloads e assinaturas dos nove registros idênticos ao journal local.
- Oito objetos de áudio lidos por versão S3 exata, com bytes e SHA-256
  correspondentes aos manifestos; o evento `stop` não tem objeto S3.
- Oito originais criptografados locais e journal preservados sem alteração.
- Evidência consolidada: `verification-final.json` e `backend-final.txt`.

Proxy e coletor exclusivos do ensaio foram encerrados após a verificação;
app e backend não foram encerrados. Não há nova extensão agendada.
O resultado comprova este cenário de entrega após SIGKILL no simulador, com
login existente e a breve troca de proxy documentada acima. Não comprova
prazo máximo de entrega, force-quit pela interface do iOS ou qualificação
em aparelho físico. A latência observada continua uma limitação relevante.

- Backend + S3 compatível: **113 testes passaram**.
- Swift: **49 testes passaram**.
- Kotlin core/integrado: **46 testes passaram**.
- Android scheduler: **3 testes passaram**.
- Flutter focado em áudio/identidade/logout: **38 testes passaram**.
- Flutter completo com configuração CI do repositório:
  **1016 passaram, 35 ignorados**.
- Análise estática focada: sem problemas.
- `makemigrations --check --dry-run`: sem alterações pendentes.
- `git diff --check`: sem erros nos dois repositórios.

A execução Flutter sem `--dart-define=isCI=true` encontrou 78 falhas de
goldens macOS ausentes. A configuração CI existente desativa somente goldens
específicos da plataforma e mantém os goldens CI. Não foram regeneradas imagens
para esconder diferenças.

Logs em `$TMPDIR/opencode/remove-oidc-*.log`.

## Builds preparados

- Android debug local: compilado, áudio nativo habilitado.
- Android release de homologação: `build/app/outputs/flutter-apk/app-release.apk`,
  `IS_FIREBASE_DISTRIBUTION=true`, base `https://api-hmg.penhas.com.br`.
  Assinatura APK v2 verificada com `apksigner verify`.
- iOS simulator debug: compilado e usado na aceitação com backend isolado.
- iOS release: `build/ios/iphoneos/Runner.app`, bundle
  `dev.penhas.alphacode.com.br`, mesma base de homologação, **sem assinatura**.

Esses artefatos são históricos da fase opt-in e precisam ser regenerados.
O app agora usa exclusivamente o módulo nativo: a flag de seleção, o gravador
Dart e seus timers foram removidos. A reprodução reutiliza just_audio (já
incluído pelo renderizador HTML), sem flutter_sound. A sincronização de arquivos AAC já existentes
permanece para esvaziar filas de versões anteriores; ela não cria gravações.
O serviço de background do manual de fuga continua necessário.
O build iOS release sem assinatura não é um IPA instalável nem um upload
TestFlight. A distribuição deve usar o pipeline de assinatura existente.
`security find-identity -v -p codesigning` retornou **0 identidades válidas**
no Mac. Gerar um IPA assinado localmente depende de instalar certificado com
chave privada; um provisioning profile sozinho não é suficiente.
O backend de homologação precisa receber as rotas/migrações e configuração
de armazenamento antes de distribuir esta versão.
Não foi feita publicação nem implantação remota nesta etapa.
Uma consulta GET sem credencial ao endpoint de identidade de homologação
retornou **HTTP 404**. Isso não comprova disponibilidade das novas rotas; é
necessário validar a implantação antes da distribuição.

Manifesto de hashes dos builds:
`$TMPDIR/opencode/remove-oidc-builds.json`.

## Revisão da PR upstream #536

A integração com a `main` upstream preserva a recuperação de AACs antigos
(fila serializada, autenticação e limpeza somente após conclusão), sem voltar
a criar gravações pelo gravador legado. O pipeline de distribuição consolidado
do upstream substitui os workflows antigos.

Validações locais da reconciliação:

- Flutter: **1.024 testes passaram, 35 ignorados**; analyzer completo sem issues.
- Geração limpa de código: nenhuma alteração nos arquivos gerados.
- Workflows: `actionlint` passou; Fastfile Android com sintaxe Ruby válida.
- Swift: **48 testes passaram, 2 integrações ignoradas**; fontes iOS verificadas
  pelo compilador, incluindo o plugin Flutter.
- Harness Python: **16 testes passaram**, incluindo rejeição de caminhos e
  requisições inválidas e bloqueio das rotas `/records` e `/records/upload`.
- Kotlin: **46 testes de núcleo passaram, 2 integrações ignoradas**, além de
  **4 testes Android de worker/agendamento**; compilação debug/release do plugin passou
  com os lockfiles de dependências.

O uso de Keychain após o primeiro desbloqueio está justificado em
`packages/penhas_native_audio/integration/SECURITY_REVIEW.md`. O HTTP restrito
ao loopback do harness está justificado em `e2e/android/README.md`. Esses
alertas permanecem sujeitos à revisão no Sonar; não foram suprimidos.
As rotas fixas do protocolo e a URL de fixture offline (S1075) também estão
justificadas no documento de revisão, em vez de torná-las configuráveis
independentemente do contrato do backend.

A revisão independente encontrou uma exceção de limpeza no `finally` do
worker que substituía o resultado de retry. Uma regressão reproduziu a falha;
o worker agora libera sua reserva e devolve retry mesmo quando a remoção
continua falhando, preservando evidências e permitindo envio posterior.

Na reanálise do commit `27cdcc9c`, o Sonar reportou 7 apontamentos restantes.
O novo S7044 do proxy foi tratado com lista explícita de métodos, rotas e
parâmetros; o destino é reconstruído usando constantes e UUID canônico,
com rejeição de caminhos codificados e travessia. **18 testes Python passaram**.
O runner Linux dos jobs que usam Ruby foi fixado em `ubuntu-24.04`: o Ruby
3.3.0 do projeto não tem binário pré-compilado para `ubuntu-26.04`.
O alerta Keychain continua dependendo de classificação no Sonar, conforme
revisão humana combinada; sua proteção não foi enfraquecida.
