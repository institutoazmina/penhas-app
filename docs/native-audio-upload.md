# Upload nativo: escopo de confiabilidade

Um registro por requisição, em ordem por sessão. O transporte é multipart
HTTP comum, sem lotes nem transmissão ao vivo do microfone. O app finaliza e
cifra primeiro; o envio independe da captura.

## Orçamento do backend

```dotenv
NATIVE_AUDIO_DISK_WATERMARK_MB=100
NATIVE_AUDIO_UPLOAD_TEMP_DIR=/tmp/penhas-native-uploads
```

O watermark é a **reserva mínima livre**, não o limite de tamanho da fila.
MB é decimal (100 = 100.000.000 bytes). Antes de ler o corpo, a API exige
espaço livre para essa reserva, **4× o Content-Length** do novo upload e os
orçamentos dos uploads ativos. O fator cobre entrada, cópia de mídia,
derivados e margem de reconciliação. A conta é conservadora: um orçamento
ativo continua reservado inteiro mesmo após parte dele já ocupar disco.

Reservas são serializadas com `flock` no diretório configurado, compartilhadas
pelos workers **no mesmo filesystem local**. Não usar diretórios isolados por
worker, NFS ou tmpfs para esse orçamento. Instâncias/containers com diretórios
distintos não compartilham reservas; se dividirem o mesmo volume, devem usar o
mesmo diretório. A checagem usa o espaço realmente livre nesse filesystem.

Sem capacidade, ou se não conseguir consultar/reservar disco, responde
**503 `upload_disk_busy` + Retry-After**, sem confirmar nem enfileirar o áudio
no servidor. O celular mantém o original. Durante o recebimento do arquivo,
cada bloco verifica novamente a reserva livre; se outro serviço consumir
disco, o recebimento é interrompido com 503.

### Cleanup

- Cada upload admitido tem um diretório privado e um lock mantido pelo processo.
  Entrada multipart, cópia para conversão, AAC, waveform e temporário de
  reconciliação no caminho de upload usam esse diretório.
- Ao terminar a requisição, inclusive em erro, os arquivos são fechados e o
  diretório é removido antes de liberar a reserva.
- Antes de admitir outro upload, uma varredura remove diretórios abandonados.
  O critério é conseguir o lock exclusivo, **não idade nem PID**: upload ativo
  permanece protegido; morte do processo libera o lock no kernel.
- Para limpar mesmo sem novos uploads:

  ```sh
  python manage.py cleanup_native_audio_uploads
  ```

  O comando atua só nos diretórios `upload-*` da área gerenciada. Não apaga
  originais S3, dados do celular nem temporários legados fora dessa área.
  Pode ser chamado pela manutenção da instância; nenhum cron foi instalado.

### Limites por requisição

- `/records/upload`: um WAV de até 35.000.000 bytes, mais até 65.536 bytes de
  envelope multipart. Exige `Content-Length`; sem ele retorna 411; acima do
  limite retorna 413. O handler também conta os bytes efetivos do arquivo.
- `TemporaryFileUploadHandler`: áudio em disco desde o primeiro bloco,
  inclusive arquivos pequenos. Hash e verificação leem no máximo 64 KiB por
  operação. O cliente S3 recebe arquivo seekable, não um buffer de áudio.
- O SHA-256 e o tamanho são conferidos antes do armazenamento. A versão exata
  no S3 é relida e conferida antes do commit do recibo no banco.
- A reconciliação de originais legados também usa arquivo temporário e hash
  incremental. A rota JSON antiga continua limitada a 2 MiB por requisição.
- `NATIVE_AUDIO_UPLOAD_CONCURRENCY` (padrão 2) limita requisições de ingestão
  admitidas **por processo**, incluindo parsing, armazenamento e commit.
  Sem vaga: 503 com `Retry-After: 30`, antes de ler o corpo. A vaga é liberada
  inclusive em erro. Não há fila de espera dentro desse middleware.
- O cliente conserva arquivos e recibos, persiste o prazo de retry e usa o
  maior prazo entre backoff exponencial e `Retry-After` inteiro em segundos
  (429/503, no máximo 24 h). Resposta perdida implica reenvio idempotente;
  nenhum erro de transporte promove o arquivo a confirmado.

Não confundir o buffer de 64 KiB com o RSS total do processo: Django,
campos de formulário, SDK S3 e geração de derivados também consomem memória.
O áudio original deixa de ser proporcionalmente materializado no novo caminho;
o pipeline de mídia continua usando temporários para os derivados.

## Limites de implantação

O semáforo é local, não uma quota distribuída. Com workers WSGI síncronos,
o número de workers já limita o processamento simultâneo; requests aguardando
no proxy/socket ainda não chegaram ao middleware. Dimensionar workers,
backlog, limites de conexões, tamanho de corpo, deadlines e espaço temporário
no ingresso antes de usar dados reais. O limite global depende dessa configuração.
ASGI pode receber/spoolar o corpo antes do middleware; não presumir proteção
de ingresso equivalente sem testar o servidor selecionado.

O ensaio local usa Django/WSGI e S3 compatível MiniStack. Ainda não foi medida
capacidade em carga sustentada nem RSS de produção. Arquivos temporários e
derivados precisam de volume privado com capacidade compatível com o número
de uploads simultâneos.

## Evidência automatizada

- Requisição multipart real via Django Client: arquivo temporário em disco,
  leitura limitada a 64 KiB, mesmo recibo no reenvio.
- Áudio alterado: rejeição sem original S3 nem recibo.
- Concorrência: requisição excedente rejeitada antes de ler o corpo; liberação
  da vaga após exceção; limite declarado e efetivo de arquivo.
- Watermark: rejeição e retomada pela API sem duplicação; orçamento compartilhado
  com outro processo WSGI; queda de espaço durante recebimento retorna 503.
- Cleanup: upload real em andamento preservado; após SIGKILL, remoção dos
  temporários órfãos; falha no S3 limpa derivados e permite reenvio.
- Swift/Kotlin contra Django e MiniStack: registro de chave, `start`, segmento
  e pausa em ordem, perda simulada do recibo, reenvio e preservação dos bytes.
- Prazo de backpressure persistido e recuperado após reconstrução do serviço.

As assinaturas independem do envelope multipart: mudar boundary ou reenviar
não modifica o manifesto, a cadeia, o hash do áudio nem a confirmação.
