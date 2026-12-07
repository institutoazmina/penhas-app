import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/core/managers/audio_record_services.dart';
import 'package:penhas/app/features/help_center/presentation/pages/audio/audio_record_controls.dart';
import 'package:penhas/app/features/help_center/presentation/pages/audio/sound_record_widget.dart';
import 'package:penhas/app/shared/utils/date_time_format.dart';

/// The Maestro flows in `e2e/maestro/` select these identifiers, so each one
/// must reach the platform semantics tree as its own node. A merged subtree
/// exposes only the parent label and the flows fail on Android.
void main() {
  Future<void> show(WidgetTester tester, String status) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SoundRecordWidget(
              audioActivity: AudioActivity('00:05:50', 0, status: status),
            ),
          ),
        ),
      );

  testWidgets('exposes duration and state as their own semantics nodes',
      (tester) async {
    final handle = tester.ensureSemantics();
    await show(tester, 'recording');

    expect(tester.getSemantics(find.bySemanticsIdentifier('audio-duration')),
        matchesSemantics(identifier: 'audio-duration', label: '00:05:50'));
    expect(
        tester
            .getSemantics(find.bySemanticsIdentifier('audio-state-recording')),
        matchesSemantics(
            identifier: 'audio-state-recording',
            label: 'Gravando',
            isLiveRegion: true));

    handle.dispose();
  });

  testWidgets('keeps the stop control reachable by identifier and label',
      (tester) async {
    final handle = tester.ensureSemantics();
    await show(tester, 'recording');

    expect(
        tester.getSemantics(find.bySemanticsIdentifier('audio-stop')),
        matchesSemantics(
            identifier: 'audio-stop',
            label: 'Encerrar gravação',
            isButton: true,
            hasTapAction: true));

    handle.dispose();
  });

  testWidgets('renames the state node when the native state changes',
      (tester) async {
    final handle = tester.ensureSemantics();
    await show(tester, 'paused');

    expect(
        tester.getSemantics(find.bySemanticsIdentifier('audio-state-paused')),
        matchesSemantics(
            identifier: 'audio-state-paused',
            label: 'Gravação pausada',
            isLiveRegion: true));
    expect(find.bySemanticsIdentifier('audio-state-recording'), findsNothing);

    handle.dispose();
  });

  testWidgets('exposes pause and gap controls as their own nodes',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AudioRecordControls(
          activity:
              AudioActivity('00:05:50', 0, status: 'recording', gaps: const [
            AudioGap(
                start: '2026-01-01T10:00:00Z',
                end: '2026-01-01T10:00:03Z',
                bounds: 'estimated'),
          ]),
          onPause: () {},
          onResume: () {},
        ),
      ),
    ));

    // One tappable node carries the identifier and the label, so the flows
    // tap the control itself and not a neighbouring text block.
    expect(
        tester.getSemantics(find.bySemanticsIdentifier('audio-pause')),
        matchesSemantics(
            identifier: 'audio-pause',
            label: 'Pausar gravação',
            isButton: true,
            hasEnabledState: true,
            isEnabled: true,
            hasTapAction: true));
    expect(find.text('Pausar gravação'), findsOneWidget);
    expect(
        tester.getSemantics(find.bySemanticsIdentifier('audio-gap-1')),
        matchesSemantics(
            identifier: 'audio-gap-1',
            // One node holds the whole gap block, with the instants in the
            // device time zone.
            label: 'Lacuna 1 — limites estimados\n'
                'Início declarado: ${formatDeclaredInstant('2026-01-01T10:00:00Z')}\n'
                'Fim declarado: ${formatDeclaredInstant('2026-01-01T10:00:03Z')}'));

    handle.dispose();
  });
}
