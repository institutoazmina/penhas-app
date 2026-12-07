import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/core/managers/audio_record_services.dart';
import 'package:penhas/app/features/help_center/presentation/pages/audio/audio_record_controls.dart';
import 'package:penhas/app/shared/utils/date_time_format.dart';

void main() {
  testWidgets('shows recovery uncertainty without recording identifiers',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: AudioRecordControls(
      activity: AudioActivity('00:00:00', 0,
          status: 'needs_user_action',
          recoveryWarnings: const ['finalization_uncertain']),
    ))));
    expect(
        find.text(
            'Há áudio preservado que precisa de verificação. O envio dos trechos incertos está bloqueado.'),
        findsOneWidget);
    expect(find.text('finalization_uncertain'), findsNothing);
  });

  testWidgets(
      'manual controls follow native state and show estimated gap bounds',
      (tester) async {
    var pauses = 0;
    var resumes = 0;
    Future<void> show(String state) => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: AudioRecordControls(
              activity:
                  AudioActivity('00:05:50', 0, status: state, gaps: const [
                AudioGap(
                    start: '2026-01-01T10:00:00Z',
                    end: '2026-01-01T10:00:03Z',
                    bounds: 'estimated'),
                AudioGap(start: '2026-01-01T10:00:05Z', bounds: 'estimated'),
              ]),
              onPause: () => pauses++,
              onResume: () => resumes++,
            ),
          ),
        ));
    await show('recording');
    await tester.tap(find.text('Pausar gravação'));
    expect(pauses, 1);
    await show('paused');
    expect(find.text('Pausar gravação'), findsNothing);
    await tester.tap(find.text('Retomar gravação'));
    expect(resumes, 1);
    expect(find.text('Lacuna 1 — limites estimados'), findsOneWidget);
    expect(
        find.text(
            'Início declarado: ${formatDeclaredInstant('2026-01-01T10:00:00Z')}'),
        findsOneWidget);
    expect(
        find.text(
            'Fim declarado: ${formatDeclaredInstant('2026-01-01T10:00:03Z')}'),
        findsOneWidget);
    // The device time zone is shown, never the stored UTC instant.
    expect(find.text('Início declarado: 2026-01-01T10:00:00Z'), findsNothing);
    expect(find.text('Ainda sem áudio retomado'), findsOneWidget);
    await show('stopped');
    expect(find.text('Retomar gravação'), findsNothing);
    expect(find.text('Pausar gravação'), findsNothing);
  });
}
