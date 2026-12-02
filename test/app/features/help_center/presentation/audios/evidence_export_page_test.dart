import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/features/help_center/presentation/audios/evidence_export_page.dart';
import 'package:penhas/app/features/help_center/data/services/evidence_export_service.dart';

void main() {
  testWidgets('explicit export shows pending and destination-selection outcome',
      (tester) async {
    var calls = 0;
    final completion = Completer<EvidenceExportOutcome>();
    await tester.pumpWidget(MaterialApp(home: EvidenceExportPage(
      export: (_) {
        calls++;
        return completion.future;
      },
    )));
    expect(calls, 0);
    await tester.tap(find.text('Baixar e salvar ou compartilhar'));
    await tester.pump();
    expect(calls, 1);
    expect(find.text('Preparando exportação…'), findsOneWidget);
    expect(tester.widget<ElevatedButton>(find.byType(ElevatedButton)).onPressed,
        isNull);
    completion.complete(EvidenceExportOutcome.selected);
    await tester.pumpAndSettle();
    expect(find.textContaining('Confirme no aplicativo de destino'),
        findsOneWidget);
  });

  testWidgets(
      'authorization failure allows retry and cancellation is not success',
      (tester) async {
    var calls = 0;
    await tester
        .pumpWidget(MaterialApp(home: EvidenceExportPage(export: (_) async {
      if (calls++ == 0)
        throw const EvidenceExportException('Acesso não autorizado.');
      return EvidenceExportOutcome.dismissed;
    })));
    await tester.tap(find.text('Baixar e salvar ou compartilhar'));
    await tester.pumpAndSettle();
    expect(find.text('Acesso não autorizado.'), findsOneWidget);
    await tester.tap(find.text('Baixar e salvar ou compartilhar'));
    await tester.pumpAndSettle();
    expect(find.text('Compartilhamento cancelado.'), findsOneWidget);
    expect(calls, 2);
  });
}
