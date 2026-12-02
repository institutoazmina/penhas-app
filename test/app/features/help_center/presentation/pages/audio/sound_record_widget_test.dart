import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/core/managers/audio_record_services.dart';
import 'package:penhas/app/features/help_center/presentation/pages/audio/sound_record_widget.dart';

void main() {
  testWidgets('resumed recording still displays its coverage gap',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SoundRecordWidget(
          audioActivity:
              AudioActivity('00:05:50', 0, status: 'recording', gapCount: 1),
        ),
      ),
    ));
    expect(find.text('Gravando'), findsOneWidget);
    expect(find.text('1 lacuna na gravação'), findsOneWidget);
  });

  testWidgets(
      'recovered recording asks for user action instead of showing live capture',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SoundRecordWidget(
          audioActivity:
              AudioActivity('00:05:50', 0, status: 'needs_user_action'),
        ),
      ),
    ));
    expect(find.text('Gravação interrompida. Inicie uma nova gravação.'),
        findsOneWidget);
    expect(find.text('Gravando'), findsNothing);
    expect(find.text('00:05:50'), findsOneWidget);
    await tester.pumpAndSettle();
  });
}
