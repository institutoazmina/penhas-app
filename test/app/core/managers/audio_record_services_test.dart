import 'package:asuka/asuka.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:mocktail/mocktail.dart';
import 'package:penhas/app/core/managers/audio_record_services.dart';
import 'package:penhas/app/core/states/audio_permission_state.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import '../../../utils/golden_tests.dart';
import '../../../utils/widget_test_steps.dart';

void main() {
  late IAudioRecordServices recordServices;
  late PermissionHandlerPlatform mockPermissionHandlerPlatform;

  setUpAll(() async {
    await initializeDateFormatting('pt_BR', null);
  });

  setUp(() {
    PermissionHandlerPlatform.instance =
        mockPermissionHandlerPlatform = MockPermissionHandlerPlatform();

    recordServices = PermissionServicesForTest();
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group(AudioPermissionServices, () {
    test(
      'permissionStatus correct translate PermissionStatus to AudioPermissionState',
      () async {
        // arrange
        final permissionMap = {
          PermissionStatus.denied: AudioPermissionState.denied(),
          PermissionStatus.granted: AudioPermissionState.granted(),
          PermissionStatus.restricted: AudioPermissionState.restricted(),
          PermissionStatus.permanentlyDenied:
              AudioPermissionState.permanentlyDenied(),
          PermissionStatus.limited: AudioPermissionState.undefined(),
        };

        permissionMap.forEach((key, value) async {
          final mockPermissionHandlerPlatform =
              PermissionHandlerPlatform.instance;
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          when((() => mockPermissionHandlerPlatform.checkPermissionStatus(
              Permission.microphone))).thenAnswer((_) async => key);

          // act
          final result = await recordServices.permissionStatus();
          // assert
          expect(result, value,
              reason: 'Expect value $value for permission status $key');
        });
      },
    );

    group(
      'requestPermission()',
      () {
        test(
          'return a AudioPermissionState.granted for PermissionStatus.granted',
          () async {
            // arrange
            final mockPermissionHandlerPlatform =
                PermissionHandlerPlatform.instance;
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

            when((() => mockPermissionHandlerPlatform
                    .checkPermissionStatus(Permission.microphone)))
                .thenAnswer((_) async => PermissionStatus.granted);

            // act
            final result = await recordServices.requestPermission();

            // assert
            expect(result, AudioPermissionState.granted());
          },
        );

        test(
          'return a AudioPermissionState.restricted for PermissionStatus.restricted',
          () async {
            // arrange
            final mockPermissionHandlerPlatform =
                PermissionHandlerPlatform.instance;
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

            when((() => mockPermissionHandlerPlatform
                    .checkPermissionStatus(Permission.microphone)))
                .thenAnswer((_) async => PermissionStatus.restricted);

            // act
            final result = await recordServices.requestPermission();

            // assert
            expect(result, AudioPermissionState.restricted());
          },
        );

        testWidgets(
          'should request for microphone permission when limited',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.limited);

            await theAppIsRunning(tester, Container());

            // act
            recordServices.requestPermission();
            await tester.pumpAndSettle();

            // assert
            await iSeeText('Acesso ao microfone');
          },
        );

        testWidgets(
          'should request for microphone permission when denied',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.denied);

            await theAppIsRunning(tester, Container());

            // act
            recordServices.requestPermission();
            await tester.pumpAndSettle();

            // assert
            await iSeeText('Acesso ao microfone');
          },
        );

        testWidgets(
          'should return denied when "Agora não" is pressed',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.denied);

            await theAppIsRunning(tester, Container());

            // act
            final result = recordServices.requestPermission();
            await tester.pumpAndSettle();
            await iTapButton(tester, 'Agora não');

            // assert
            expectLater(
              result,
              completion(AudioPermissionState.denied()),
            );
          },
        );

        testWidgets(
          'should return granted when "Sim claro!" is pressed',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.denied);
            when(
              () => mockPermissionHandlerPlatform
                  .requestPermissions([Permission.microphone]),
            ).thenAnswer(
              (invocation) async =>
                  {Permission.microphone: PermissionStatus.granted},
            );

            await theAppIsRunning(tester, Container());

            // act
            final result = recordServices.requestPermission();
            await tester.pumpAndSettle();
            await iTapButton(tester, 'Sim claro!');

            // assert
            expectLater(
              result,
              completion(AudioPermissionState.granted()),
            );
          },
        );

        testWidgets(
          'should show new dialog when "Sim claro!" is pressed and is permanently denied',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.denied);
            when(
              () => mockPermissionHandlerPlatform
                  .requestPermissions([Permission.microphone]),
            ).thenAnswer(
              (invocation) async =>
                  {Permission.microphone: PermissionStatus.permanentlyDenied},
            );

            await theAppIsRunning(tester, Container());

            // act
            recordServices.requestPermission();
            await tester.pumpAndSettle();
            await iTapButton(tester, 'Sim claro!');
            await tester.pumpAndSettle();

            // assert
            await iSeeText('Microfone bloqueado');
          },
        );

        testWidgets(
          'should request for microphone permission when permanentlyDenied',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.permanentlyDenied);

            await theAppIsRunning(tester, Container());

            // act
            recordServices.requestPermission();
            await tester.pumpAndSettle();

            // assert
            await iSeeText('Microfone bloqueado');
          },
        );

        testWidgets(
          'should return denied when "Não" is pressed',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.permanentlyDenied);

            await theAppIsRunning(tester, Container());

            // act
            final result = recordServices.requestPermission();
            await tester.pumpAndSettle();
            await iTapButton(tester, 'Não');

            // assert
            expectLater(
              result,
              completion(AudioPermissionState.denied()),
            );
          },
        );

        testWidgets(
          'should return undefined when "Sim" is pressed',
          (tester) async {
            // arrange
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => PermissionStatus.permanentlyDenied);
            when(() => mockPermissionHandlerPlatform.openAppSettings())
                .thenAnswer((_) async => true);

            await theAppIsRunning(tester, Container());

            // act
            final result = recordServices.requestPermission();
            await tester.pumpAndSettle();
            await iTapButton(tester, 'Sim');

            // assert
            expectLater(
              result,
              completion(AudioPermissionState.undefined()),
            );
          },
        );
      },
    );

    group('golden', () {
      [
        PermissionStatus.denied,
        PermissionStatus.permanentlyDenied,
        PermissionStatus.limited,
      ].forEach((status) {
        screenshotTest(
          'requestPermission() should request for microphone permission when ${status.name}',
          fileName:
              'audio_record_services_requestPermission_dialog_${status.name}',
          devices: [testDevices.first],
          transitionBuilder: Asuka.builder,
          setUp: () async {
            when(
              () => mockPermissionHandlerPlatform
                  .checkPermissionStatus(Permission.microphone),
            ).thenAnswer((_) async => status);
          },
          pageBuilder: () => FutureBuilder(
            future: recordServices.requestPermission(),
            builder: (_, __) => Container(),
          ),
        );
      });
    });
  });
}

class PermissionServicesForTest extends AudioPermissionServices {
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
  @override
  Stream<AudioActivity> get onProgress => const Stream.empty();
}

class MockPermissionHandlerPlatform extends Mock
    with
        // ignore: prefer_mixin
        MockPlatformInterfaceMixin
    implements
        PermissionHandlerPlatform {}
