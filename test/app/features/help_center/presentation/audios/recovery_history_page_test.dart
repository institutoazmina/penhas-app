import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/features/help_center/presentation/audios/recovery_history_page.dart';
import 'package:penhas/app/shared/utils/date_time_format.dart';

void main() {
  testWidgets(
      'explains inaccessible encrypted audio without claiming permanent loss',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: RecoveryHistoryPage(
            load: () async => {
                  'warnings': [
                    {
                      'reason': 'encrypted_audio_inaccessible',
                      'observedAt': '2026-01-01T00:00:00Z'
                    }
                  ],
                  'deviceDiagnostic': false,
                })));
    await tester.pumpAndSettle();
    expect(find.text('Áudio criptografado inacessível'), findsOneWidget);
    expect(find.textContaining('Desbloqueie o aparelho'), findsOneWidget);
    expect(find.textContaining('não apague os dados'), findsOneWidget);
  });

  testWidgets('shows older warnings and generic local diagnostics only',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: RecoveryHistoryPage(
            load: () async => {
                  'warnings': [
                    {
                      'observedAt': '2026-01-01T00:00:00Z',
                      'reason': 'finalization_uncertain'
                    },
                    {
                      'observedAt': '2025-12-01T00:00:00Z',
                      'reason': 'audio_unrecoverable'
                    },
                  ],
                  'deviceDiagnostic': true,
                })));
    await tester.pumpAndSettle();
    expect(find.text('Áudio preservado para verificação'), findsNWidgets(2));
    expect(find.text('Diagnóstico local do aparelho'), findsOneWidget);
    final older = formatDeclaredInstant('2025-12-01T00:00:00Z');
    expect(find.textContaining(older), findsOneWidget);
    expect(find.textContaining('2025-12-01T00:00:00Z'), findsNothing);
    expect(find.text('audio_unrecoverable'), findsNothing);
  });

  testWidgets('failed owner check displays no cached warning details',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: RecoveryHistoryPage(
      load: () async => throw StateError('other-account-secret'),
    )));
    await tester.pumpAndSettle();
    expect(find.textContaining('Tentar novamente'), findsOneWidget);
    expect(find.textContaining('other-account-secret'), findsNothing);
    expect(find.text('Áudio preservado para verificação'), findsNothing);
  });
}
