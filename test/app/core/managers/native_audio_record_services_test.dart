import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/core/managers/native_audio_record_services.dart';
import 'package:penhas/app/core/network/api_server_configure.dart';
import 'package:penhas/app/core/states/audio_permission_state.dart';

class _Configuration implements IApiServerConfigure {
  String token = 'test-only';
  Uri endpoint = Uri.parse('https://backend.example.test');
  @override
  Uri get baseUri => endpoint;
  @override
  Future<String?> get apiToken async => token;
  @override
  Future<String> get userAgent async => 'test';
}

class _GrantedRecorder extends NativeAudioRecordServices {
  _GrantedRecorder({http.Client? client, IApiServerConfigure? configuration})
      : super(
            configuration: configuration ?? _Configuration(),
            durations: () async => (30, 900),
            client: client);

  @override
  Future<AudioPermissionState> requestPermission() async =>
      const AudioPermissionState.granted();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('penhas/evidence');
  const events = MethodChannel('penhas/evidence/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(events, null);
  });

  for (final recoveredState in ['stopped', 'needs_user_action']) {
    test('starts a new recording offline after $recoveredState', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call.method);
        if (call.method == 'configuredOwner') return 'persisted-owner';
        if (call.method == 'getState') return {'state': recoveredState};
        if (call.method == 'start') return null;
        throw StateError('Unexpected native call: ${call.method}');
      });
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        throw http.ClientException('No network');
      });
      final recorder = _GrantedRecorder(client: client);
      try {
        await recorder.start();
        expect(calls, contains('start'));
        expect(requests, 0);
      } finally {
        await recorder.dispose();
        client.close();
      }
    });
  }

  for (final state in ['stopped', 'recording']) {
    test('never starts or attaches to $state from an unprepared account',
        () async {
      var requested = false;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call.method);
        if (call.method == 'configuredOwner') return null;
        if (call.method == 'getState') return {'state': state};
        return null;
      });
      final client = MockClient((_) async {
        requested = true;
        throw http.ClientException('Offline');
      });
      final recorder = _GrantedRecorder(client: client);
      try {
        await expectLater(recorder.start(), throwsStateError);
        expect(calls, ['configuredOwner']);
        expect(requested, isFalse);
      } finally {
        await recorder.dispose();
        client.close();
      }
    });
  }

  test('recovery warnings are read again after configuring current owner',
      () async {
    var configured = false;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'configuredOwner') {
        return configured ? 'persisted-owner' : null;
      }
      if (call.method == 'configure') {
        configured = true;
        return null;
      }
      if (call.method == 'getState') {
        return {
          'type': 'state',
          'state': 'failed',
          'recoveryWarnings': [
            configured ? 'finalization_uncertain' : 'other-account-warning'
          ],
        };
      }
      if (call.method == 'start') return null;
      throw StateError('Unexpected native call: ${call.method}');
    });
    final client = MockClient((request) async {
      expect(request.headers['x-api-key'], 'test-only');
      const issuer = 'https://backend.example.test';
      return http.Response(
          jsonEncode({
            'issuer': issuer,
            'subject': '1',
            'owner': sha256.convert(utf8.encode('$issuer\n1')).toString(),
          }),
          200);
    });
    final recorder = _GrantedRecorder(client: client);
    final activity = recorder.onProgress.first;
    try {
      await configureNativeAudio(_Configuration(), client: client);
      await recorder.start();
      expect((await activity).recoveryWarnings, ['finalization_uncertain']);
    } finally {
      await recorder.dispose();
      client.close();
    }
  });

  for (final state in ['recording', 'interrupted', 'resuming', 'paused']) {
    test('reattaches to native $state with its persisted captured duration',
        () async {
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(methods, (call) async {
        if (call.method == 'configuredOwner') return 'persisted-owner';
        if (call.method == 'getState') {
          return {
            'type': 'state',
            'state': state,
            'session': 'existing-session',
            'elapsedMs': 5500,
            'gaps': [
              {
                'start': '2026-01-01T10:00:00Z',
                'end': null,
                'bounds': 'estimated'
              },
            ],
          };
        }
        throw PlatformException(
            code: 'busy', message: 'Capture is already active');
      });
      final recorder = _GrantedRecorder();
      final activity = recorder.onProgress.first;
      try {
        await recorder.start();
        final current = await activity;
        expect(current.status, state);
        expect(current.time, '00:05:50');
        expect(current.gaps.single.start, '2026-01-01T10:00:00Z');
        expect(current.gaps.single.end, isNull);
        expect(current.gapCount, 1);
      } finally {
        await recorder.dispose();
      }
    });
  }
}
