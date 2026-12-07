import 'package:flutter/material.dart';

import '../../../../shared/utils/date_time_format.dart';

class RecoveryHistoryPage extends StatefulWidget {
  const RecoveryHistoryPage({super.key, required this.load});
  final Future<Map<String, dynamic>> Function() load;

  @override
  State<RecoveryHistoryPage> createState() => _RecoveryHistoryPageState();
}

class _RecoveryHistoryPageState extends State<RecoveryHistoryPage> {
  late Future<Map<String, dynamic>> _history = widget.load();

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Avisos de recuperação')),
        body: FutureBuilder<Map<String, dynamic>>(
          future: _history,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return Center(
                child: TextButton(
                  onPressed: () => setState(() => _history = widget.load()),
                  child: const Text(
                      'Não foi possível consultar os avisos. Tentar novamente'),
                ),
              );
            }
            final data = snapshot.data!;
            final warnings = data['warnings'] as List? ?? const [];
            return ListView(
              padding: const EdgeInsets.all(24),
              children: [
                if (data['deviceDiagnostic'] == true)
                  const ListTile(
                    title: Text('Diagnóstico local do aparelho'),
                    subtitle: Text(
                      'Há metadados que não puderam ser lidos neste aparelho. '
                      'Não é possível atribuí-los a uma conta. Nenhum detalhe desses arquivos é exibido ou enviado.',
                    ),
                  ),
                if (warnings.isEmpty)
                  const Text('Nenhum aviso de recuperação para esta conta.'),
                for (final warning in warnings)
                  ListTile(
                    title: Text(
                        warning['reason'] == 'encrypted_audio_inaccessible'
                            ? 'Áudio criptografado inacessível'
                            : 'Áudio preservado para verificação'),
                    subtitle: Text(
                      'Observado em: ${formatDeclaredInstant('${warning['observedAt']}')}\n'
                      '${warning['reason'] == 'encrypted_audio_inaccessible' ? 'Não foi possível abrir o áudio criptografado nesta verificação. '
                          'Desbloqueie o aparelho e reabra o aplicativo para tentar novamente. '
                          'O arquivo foi preservado; não apague os dados do aplicativo. '
                          'O envio fica bloqueado enquanto o áudio estiver inacessível.' : 'O envio do trecho incerto permanece bloqueado.'}',
                    ),
                  ),
              ],
            );
          },
        ),
      );
}
