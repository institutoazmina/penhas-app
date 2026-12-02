import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:penhas_native_audio/penhas_native_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('penhas/evidence');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('start does not report success when native capture fails', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'microphone_unavailable');
    });
    await expectLater(
      PenhasNativeAudio().start(
        session: 'test',
        owner: 'test-owner',
        endpoint: 'https://api.example.test/me/audios',
        token: 'test-session-token',
        chunkSeconds: 30,
        maxSeconds: 900,
      ),
      throwsA(isA<PlatformException>()),
    );
  });
}
