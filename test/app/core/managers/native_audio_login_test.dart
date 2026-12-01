import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:penhas/app/core/managers/app_configuration.dart';
import 'package:penhas/app/core/managers/native_audio_record_services.dart';
import 'package:penhas/app/core/network/api_server_configure.dart';
import 'package:penhas/app/core/states/audio_permission_state.dart';
import 'package:penhas/app/core/storage/i_local_storage.dart';

class _Storage extends Fake implements ILocalStorage {
  final values = <String, String?>{};
  @override
  Future<String?> get(String key) async => values[key];
  @override
  Future<void> put(String key, String? value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _Recorder extends NativeAudioRecordServices {
  _Recorder(IApiServerConfigure configuration)
      : super(configuration: configuration, durations: () async => (30, 900));
  @override
  Future<AudioPermissionState> requestPermission() async =>
      const AudioPermissionState.granted();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('login prepares offline capture; restart, token and server isolation',
      () async {
    final storage = _Storage();
    Map<String, dynamic>? persisted;
    final owners = <String>[];
    var online = true;
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      if (!online) throw http.ClientException('Offline');
      const issuer = 'https://backend.example.test';
      final subject = request.headers['x-api-key'] == 'account-b' ? '2' : '1';
      return http.Response(
          jsonEncode({
            'issuer': issuer,
            'subject': subject,
            'owner':
                sha256.convert(utf8.encode('$issuer\n$subject')).toString(),
          }),
          200);
    });
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const methods = MethodChannel('penhas/evidence');
    const events = MethodChannel('penhas/evidence/events');
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'suspend':
          persisted = null;
        case 'configure':
          persisted = Map<String, dynamic>.from(args!);
        case 'configuredOwner':
          if (persisted?['token'] == args?['token'] &&
              persisted?['endpoint'] == args?['endpoint']) {
            return persisted?['owner'];
          }
          return null;
        case 'getState':
          return {'state': 'stopped'};
        case 'start':
          owners.add(persisted!['owner'] as String);
      }
      return null;
    });
    addTearDown(() {
      client.close();
      messenger.setMockMethodCallHandler(methods, null);
      messenger.setMockMethodCallHandler(events, null);
    });
    AppConfiguration app() => AppConfiguration(
        storage: storage,
        apiBaseUrl: 'https://backend.example.test',
        nativeAudioClient: client);
    Future<void> record(AppConfiguration config) async {
      final recorder = _Recorder(ApiServerConfigure(appConfiguration: config));
      try {
        await recorder.start();
        await recorder.stop();
      } finally {
        await recorder.dispose();
      }
    }

    await app().saveApiToken(token: 'account-a');
    expect(requests, 1);
    online = false;
    await app()
        .saveApiToken(token: 'account-a'); // Offline sign-in, same session.
    await record(app()); // Newly reconstructed Dart services, same native disk.
    await record(app()); // A second new session, not resuming an active one.
    expect(requests, 1);
    expect(owners, hasLength(2));
    expect(owners[0], owners[1]);
    await expectLater(
        record(AppConfiguration(
            storage: storage, apiBaseUrl: 'https://another-server.test')),
        throwsStateError);
    online = true;
    await app().saveHash(hash: 'old-account-offline-hash');
    await app().saveApiToken(token: 'account-b');
    expect(await app().offlineHash, isEmpty);
    online = false;
    await record(app());
    expect(owners.last, isNot(owners.first));
    await app().saveApiToken(token: null);
    expect(persisted, isNull);
    await expectLater(record(app()), throwsStateError);
    await app().saveApiToken(token: 'unprepared-account');
    expect(persisted, isNull);
    await expectLater(record(app()), throwsStateError);
  }, skip: !nativeAudioEnabled);
}
