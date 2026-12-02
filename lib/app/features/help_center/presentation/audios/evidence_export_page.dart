import 'package:flutter/material.dart';

import '../../data/services/evidence_export_service.dart';

class EvidenceExportPage extends StatefulWidget {
  const EvidenceExportPage({super.key, required this.export});
  final Future<EvidenceExportOutcome> Function(Rect origin) export;

  @override
  State<EvidenceExportPage> createState() => _EvidenceExportPageState();
}

class _EvidenceExportPageState extends State<EvidenceExportPage> {
  bool _busy = false;
  String? _message;

  Future<void> _export(BuildContext buttonContext) async {
    if (_busy) return;
    final box = buttonContext.findRenderObject()! as RenderBox;
    final origin = box.localToGlobal(Offset.zero) & box.size;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final result = await widget.export(origin);
      if (!mounted) return;
      setState(() => _message = switch (result) {
            EvidenceExportOutcome.selected =>
              'Opção de compartilhamento selecionada. Confirme no aplicativo de destino se o arquivo foi salvo.',
            EvidenceExportOutcome.dismissed => 'Compartilhamento cancelado.',
            EvidenceExportOutcome.unavailable =>
              'Menu de compartilhamento aberto. Não foi possível confirmar a ação no aplicativo de destino.',
          });
    } on EvidenceExportException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } catch (_) {
      if (mounted) {
        setState(
            () => _message = 'Não foi possível exportar. Tente novamente.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_busy,
        child: Scaffold(
          appBar: AppBar(title: const Text('Exportar evidências')),
          body: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const Text(
                  'Baixe os áudios originais, registros assinados e recibos já confirmados no servidor.'),
              const SizedBox(height: 16),
              const Text(
                  'No menu do sistema, escolha onde salvar ou compartilhar o ZIP. '
                  'Este aplicativo não realiza a verificação independente do pacote.'),
              const SizedBox(height: 24),
              Builder(
                  builder: (buttonContext) => ElevatedButton(
                        onPressed: _busy ? null : () => _export(buttonContext),
                        child: const Text('Baixar e salvar ou compartilhar'),
                      )),
              if (_busy) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(),
                const Text('Preparando exportação…'),
              ],
              if (_message != null)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Semantics(liveRegion: true, child: Text(_message!)),
                ),
            ],
          ),
        ),
      );
}
