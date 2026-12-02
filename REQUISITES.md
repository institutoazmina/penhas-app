# Spec: gravação de áudio com integridade e sincronização auditável

**Estado:** pronta para execução por agente de código, com decisões de produção indicadas no fim.

**Contexto:** evolução do app PenhaS Flutter e do backend Django/Ninja existentes.

**Objetivo da entrega:** captura nativa Kotlin/Swift integrada ao app, API Django/Ninja, metadados em PostgreSQL e objetos de áudio no S3.

## Problem Statement

Uma pessoa que registra áudio como possível prova de violência precisa continuar a captura após bloquear a tela ou colocar o app em segundo plano, trabalhar sem rede e saber exatamente o que foi gravado, o que ficou sem áudio e o que chegou ao servidor. Interrupções do sistema, falta de espaço, encerramento do processo e falhas de upload não podem ser ocultadas por uma linha do tempo aparentemente contínua. Um hash isolado prova apenas que certos bytes não mudaram depois do cálculo; não prova que o microfone capturou todo o intervalo, que o relógio do aparelho estava correto ou que o evento relatado ocorreu.

## Solution

Construir um gravador iniciado pela usuária e mantido pelo mecanismo nativo permitido em cada sistema. Cada sessão é uma sequência de segmentos curtos e independentes, mais eventos de auditoria que registram pausas, falhas, retomadas e trechos de causa desconhecida. O dispositivo guarda os dados em armazenamento privado protegido, assina uma cadeia de manifestos e mantém uma fila persistente. A API recebe itens idempotentes, confere assinatura, ordem, tamanho e SHA-256 dos bytes, armazena os segmentos no S3 e devolve confirmação com horário do servidor. O app mostra separadamente “salvo neste aparelho”, “pendente de envio” e “confirmado pelo servidor”.

Não prometer captura ou upload ininterruptos: o sistema operacional, falta de espaço, desligamento, desinstalação e encerramento forçado podem impedi-los. A resposta do produto deve ser detectar e expor esses limites com a maior precisão observável.

## User Stories

1. Como usuária, quero iniciar e encerrar uma gravação conscientemente, para controlar quando o microfone é usado.
2. Como usuária, quero ver um indicador claro de gravação e o status da sessão, para saber se há áudio sendo capturado.
3. Como usuária, quero que a gravação continue ao bloquear a tela, para não depender de manter o app aberto.
4. Como usuária, quero que a gravação continue em segundo plano quando o sistema permitir, para poder usar o aparelho durante a sessão.
5. Como usuária, quero gravar sem conexão, para não perder a captura por falta de rede.
6. Como usuária, quero que cada trecho finalizado seja salvo antes de depender do upload, para reduzir a perda em falhas de rede ou processo.
7. Como usuária, quero que o app tente retomar a captura após uma interrupção observada, quando o sistema permitir, para reduzir lacunas.
8. Como usuária, quero saber quando a retomada depende de minha ação, para não acreditar que o áudio continua sendo capturado.
9. Como usuária, quero ver início, fim, duração capturada e lacunas da sessão, para entender a cobertura real do áudio.
10. Como usuária, quero que um motivo desconhecido apareça como desconhecido, para não receber uma explicação inventada após uma falha.
11. Como usuária, quero que uma pausa manual fique distinta de uma interrupção do sistema, para que a auditoria represente o ocorrido.
12. Como usuária, quero ver quantos segmentos estão apenas no aparelho e quantos foram confirmados, para avaliar o risco antes de trocar ou apagar o aparelho.
13. Como usuária, quero receber aviso claro quando faltar espaço ou a permissão de microfone for revogada, para agir sobre uma falha de captura.
14. Como usuária, quero que os arquivos não apareçam na galeria nem em pastas compartilhadas, para reduzir exposição indevida.
15. Como usuária, quero que tentativas de sincronização se recuperem depois de queda de rede ou reinício do app, para enviar o que ficou pendente.
16. Como auditora autorizada, quero conferir a assinatura e os hashes de cada segmento e evento, para detectar alteração dos bytes ou da sequência entregue.
17. Como auditora autorizada, quero distinguir horários declarados pelo aparelho de horários de recebimento do servidor, para avaliar a confiança temporal.
18. Como auditora autorizada, quero ver a origem e a confiança de cada motivo de interrupção, para distinguir evento observado de inferência na recuperação.
19. Como auditora autorizada, quero exportar um pacote com áudio, manifestos, chave pública e recibos, para verificar o material sem depender da interface do app.
20. Como administradora do serviço, quero impedir que um usuário acesse sessões de outro, para proteger material sensível.
21. Como administradora do serviço, quero preservar versões e trilha de recebimento dos objetos, para investigar alterações ou exclusões indevidas.
22. Como operadora, quero que reenvios idênticos recebam a mesma confirmação e conflitos sejam rejeitados, para evitar duplicações ou substituições silenciosas.
23. Como responsável pelo desenvolvimento, quero simular falhas de microfone, armazenamento, relógio e rede, para verificar o comportamento observável antes do teste em aparelhos.

## Implementation Decisions

### Limites de plataforma e interface

- Flutter implementa telas, navegação, autenticação e exibição de estado. Kotlin e Swift possuem o microfone, a máquina de estados, o armazenamento da sessão e a fila persistente; a continuidade não depende de um isolate Dart ativo.
- A captura começa por ação explícita com a permissão vigente. No Android, criar o serviço de primeiro plano de tipo `microphone` enquanto o app está visível, com notificação persistente. No iOS, configurar `AVAudioSession` e `UIBackgroundModes=audio` para uma gravação ativa. Não implementar início oculto ou automático após boot.
- Estados mínimos: `idle`, `recording`, `interrupted`, `resuming`, `needs_user_action`, `stopped`, `failed`. O estado exibido vem do mecanismo nativo persistido, não de um cronômetro Flutter.
- A retomada automática só ocorre quando o app recebe um sinal de fim da interrupção e tem permissão e recursos. Se o processo foi encerrado ou a retomada é proibida, registrar a lacuna ao recuperar a sessão e pedir ação da usuária. No iOS, encerramento forçado pelo usuário também cancela transferências de fundo até reabrir o app.

### Registro durável e tempo

- Cada sessão tem UUID local; cada registro tem sequência monotônica dentro da sessão. O registro é `segment` ou `event`, com hash do registro anterior. Não concatenar segmentos na fonte da prova.
- Segmentar em torno de 5 segundos, com ajuste após medição em aparelhos. Encerrar e confirmar cada arquivo de forma atômica; recuperar arquivos parciais após falha. O intervalo potencialmente perdido antes da confirmação de um segmento deve ser medido e documentado, nunca descrito como zero.
- Para cada segmento: `session_id`, `sequence`, `codec/container`, bytes, SHA-256 dos bytes originais, horário UTC declarado de início e fim, duração medida por amostras/quadros, relógio monotônico quando disponível, versão do app e sistema, além do hash anterior. Guardar também o identificador da chave de assinatura.
- Para eventos: tipo (`start`, `pause`, `interruption_begin`, `interruption_end`, `resume_attempt`, `resume`, `stop`, `capture_error`, `clock_change`, `recovery`), horário declarado, relógio monotônico, origem (`user`, `os_callback`, `recovery_inference`), motivo observado ou `unknown`, e hash anterior. Uma lacuna é o intervalo entre o fim do último áudio confirmado localmente e o começo do próximo; registrar se seus limites são observados ou estimados.
- Após morte abrupta, usar o último ponto durável conhecido como limite inferior do áudio anterior; não atribuir “chamada”, “bateria” ou outro motivo sem callback observado. Mudança de relógio ou reinício do aparelho deve ser assinalado; não usar UTC do dispositivo como única medida de duração.
- O diário de sessão é persistido antes de expor uma transição como concluída. Nenhum erro de codificação, escrita, assinatura ou sincronização pode ser apenas registrado em log e ignorado.

### Armazenamento e criptografia

- Usar diretório privado do app, protegido pelo sistema, sem gravação na galeria. Segmentos finalizados são cifrados localmente com AES-256-GCM e chave protegida por Android Keystore ou iOS Keychain. Arquivos temporários necessários à codificação/recuperação ficam apenas na área privada protegida pelo sistema e são removidos após finalização confirmada.
- A fila e os metadados persistem entre reinícios. Não apagar automaticamente um segmento local apenas por iniciar ou concluir um upload; exclusão local posterior exige política explícita e recibo válido.
- A chave de assinatura P-256 é gerada no dispositivo. Preferir proteção por hardware quando disponível e registrar quando não houver; não afirmar atestação de hardware sem verificação própria. Assinar, com ECDSA/SHA-256, bytes JSON canonizados de cada registro contendo hash SHA-256 do segmento e hash do registro anterior. Fixar a serialização e vetores de teste iguais nos dois sistemas e no servidor.
- A chave pública é vinculada à conta no primeiro envio autenticado. O manifesto assinado detecta alterações após sua criação; não autentica por si só o ambiente físico ou todo o histórico anterior ao primeiro contato com o servidor.
- Para enviar, o app lê o segmento cifrado, verifica sua integridade local e disponibiliza os bytes originais à API por TLS. No iOS, qualquer arquivo temporário exigido pelo upload em segundo plano deve permanecer na área privada protegida até a confirmação ou falha da tarefa. Se a chave local for perdida ou invalidada, conservar os arquivos cifrados, sinalizar que estão inacessíveis e nunca marcá-los como enviados.
- Não coletar GPS, SSID, contatos ou identificadores de rede por padrão. Guardar apenas metadados necessários à auditoria acima. A captura de localização, se solicitada no futuro, terá consentimento e escopo próprios.

### Identidade, API e persistência no servidor

- Reutilizar a autenticação de sessão existente do PenhaS, inclusive nos uploads nativos. Não adicionar provedor externo, fluxo de autorização paralelo ou renovação independente. O backend resolve a proprietária estável a partir da conta autenticada; trocar o token não muda a proprietária.
- Módulos do backend: autenticação/autorização por proprietária, registro de chave pública, ingestão de sessões/segmentos/eventos, armazenamento S3, geração de recibos, exportação e verificador independente. PostgreSQL guarda sessão, sequência, hash, assinatura, estado, horário de recebimento, chave pública vinculada e identificador de versão S3; os bytes de áudio ficam no S3.
- Contrato mínimo versionado: registrar chave; criar/consultar sessão por UUID do cliente; enviar registro e bytes do segmento; enviar evento; consultar confirmações; encerrar sessão; exportar pacote. Repetição com mesmo UUID, sequência e hash retorna o mesmo recibo. Mesmo UUID e sequência com conteúdo diferente gera conflito, preserva a primeira versão e produz log de segurança.
- O servidor confirma registros apenas em sequência contígua. Se chegar um item futuro antes do anterior, responde que falta a sequência anterior; o cliente mantém ambos na fila e tenta novamente. Sessões encerradas continuam consultáveis para reconciliação e exportação, sem aceitar alteração dos registros já confirmados.
- A API transmite por TLS, calcula SHA-256 dos bytes recebidos em fluxo e confere tamanho, hash, assinatura, sequência e vínculo da chave antes de confirmar. Só marca `server_confirmed` após a gravação durável no S3 e no banco. Recibo contém UUID, sequência, hash, tamanho, horário UTC do servidor e `version_id` do S3. ETag de upload multipart não substitui SHA-256.
- Produção usa SSE-KMS, versionamento S3, permissões mínimas e proibição de exclusão para a identidade da API. Infraestrutura deve suportar Object Lock com retenção configurável; ativar retenção de produção apenas depois de definida a política de guarda e exclusão. Não chamar o bucket de imutável enquanto essa política não estiver ativa e verificada.
- Sincronização Android por fila persistente/WorkManager com restrição de rede e retry; iOS por fila persistente e `URLSession` de fundo com uploads a partir de arquivo. Reconciliar tarefas de fundo após relançamento; não cancelar tarefas anteriores só por iniciar o serviço. A fila mostra estado e erro recuperável para a usuária.
- Credenciais expiradas ou revogadas não descartam itens da fila: o envio fica em `action_required` até a usuária reautenticar pelo login existente. A captura usa `needs_user_action` quando sua retomada depende da usuária. Não manter credenciais ou links de acesso aos áudios em logs.
- O pacote exportado inclui segmentos originais, registros assinados, chave pública, recibos e versão do esquema. Um verificador Python de linha de comando valida hashes, assinaturas e encadeamento, e relata faltas, duplicatas, conflitos e lacunas. Não declarar “prova autêntica” apenas porque a verificação criptográfica passou.
- Exportação é restrita a uma identidade autorizada, requer ação explícita e gera trilha de auditoria no servidor. Nenhum objeto S3 ou pacote recebe URL pública permanente.

### Ordem de implementação para o agente

1. Integrar os projetos Flutter, nativos e Django/Ninja existentes com contratos de sessão/registro e ambiente local reproduzível.
2. Implementar captura nativa segmentada, estados, recuperação, armazenamento privado e exibição Flutter antes de integrar rede.
3. Implementar cifragem local, assinatura, vetores cruzados e verificador independente.
4. Implementar autenticação, ingestão idempotente, PostgreSQL, S3, recibos e filas de sincronização.
5. Validar em dispositivos reais e corrigir comportamentos observados antes de declarar resiliência em segundo plano.

## Testing Decisions

- Testar comportamento observável e material exportado: bytes, ordem, lacunas, estados e recibos. Evitar testes que apenas repetem o código ou dependem de detalhes internos. A costura principal é o mecanismo nativo de sessão com fontes substituíveis de áudio, relógio e falha de armazenamento; o mesmo conjunto de cenários deve rodar em Android e iOS. O contrato API/verificador constitui a segunda costura, necessária por haver outro processo e fronteira de confiança.
- Testes automatizados mínimos: sequência normal, pausa manual, interrupção observada e retomada, falha de escrita, recuperação de arquivo parcial, ajuste do relógio, offline seguido de sync, retry idêntico, conflito de sequência, hash alterado, assinatura inválida, usuário sem autorização e consulta de recibo após falha entre S3 e banco.
- Vetores de assinatura/canonização e arquivos de exemplo devem ser verificados pelo app, backend e verificador independente. O pacote exportado deve falhar ao se alterar um byte do áudio, um horário ou uma lacuna.
- Teste de integração de ingestão deve usar armazenamento S3 compatível ou ambiente de teste isolado e validar hash, tamanho, versão e confirmação durável; simular erro de rede antes, durante e após o upload.
- Matriz manual obrigatória em Android e iPhone reais: tela bloqueada, app em segundo plano, chamada/interrupção de áudio, mudança de rota do microfone, modo avião, retorno da rede, permissão revogada, armazenamento cheio, reinício do processo, reinício do aparelho e encerramento forçado. Registrar aparelho, versão do SO, resultado e limites de cada cenário. A aceitação exige que toda lacuna detectável apareça na auditoria, que arquivos já confirmados localmente sobrevivam ao relançamento e que nenhum item apareça como confirmado antes do recibo do servidor.
- Reutilizar as suítes existentes: testes nativos Android/iOS, testes de contrato/API Django/Ninja e testes Flutter da apresentação e integração com a sessão do app.

## Out of Scope

- Gravação invisível, início automático após boot, bypass de indicadores ou restrições do sistema, e promessa absoluta de “nunca perder um áudio”.
- Transcrição, análise por IA, geolocalização, C2PA, OpenTimestamps, notarização externa e alegação de origem física da gravação.
- Edição ou concatenação destrutiva de áudio; compartilhamento público; exclusão automática de provas sincronizadas; painel completo de investigação.
- Copiar código GPLv3 do ProofMode Android para um produto cuja licença ainda não foi decidida. Tella e ProofMode são referências de comportamento, não dependências obrigatórias.

## Further Notes

**Decisões de produção pendentes, sem bloquear o desenvolvimento local:** região AWS, política de retenção e exclusão, responsáveis pelo acesso aos áudios, custódia das chaves KMS, prazo de conservação local e processo de resposta a incidente. Definir esses pontos antes de usar dados reais. A confirmação do servidor e a assinatura do dispositivo elevam a auditabilidade, mas relógio alterado, captura omitida antes do primeiro sync e aparelho comprometido continuam limites explícitos.

**Fontes técnicas e referências inspecionadas:** [Tella Android](https://github.com/Horizontal-org/Tella-Android/tree/4514c17f663fb501bdd3238cb13f471f48de03cb), [Tella iOS](https://github.com/Horizontal-org/Tella-iOS/tree/e530b335fda180a406b2fcb559f6d14c125ca50b), [ProofMode Android](https://gitlab.com/guardianproject/proofmode/proofmode-android/-/tree/2c04aebcf6a0e8ce17f4aaa7d9e0b59073b8d00f), [LibProofMode iOS](https://gitlab.com/guardianproject/proofmode/libproofmode-ios/-/tree/1690d3a5237426ef6bd2d78dc5476325ad7a6e68). Regras de plataforma: [Android microphone foreground service](https://developer.android.com/about/versions/14/changes/fgs-types-required), [Apple background recording](https://developer.apple.com/documentation/AVFAudio/AVAudioSession/Category-swift.struct/record), [Apple interruptions](https://developer.apple.com/documentation/avfaudio/avaudiosession/interruptionnotification), [Apple background URLSession](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background%28withidentifier%3A%29), [S3 checksum](https://docs.aws.amazon.com/AmazonS3/latest/userguide/checking-object-integrity-upload.html), [S3 Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html).
