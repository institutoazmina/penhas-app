import 'dart:async';
import 'dart:io';

import 'package:dartz/dartz.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:penhas/app/core/error/failures.dart';
import 'package:penhas/app/core/managers/audio_play_services.dart';
import 'package:penhas/app/core/managers/audio_sync_manager.dart';
import 'package:penhas/app/features/help_center/domain/entities/audio_entity.dart';

class _Sync extends Mock implements IAudioSyncManager {}

class _Player extends Mock implements AudioPlayer {}

void main() {
  final audio = AudioEntity(
      id: 'audio',
      audioDuration: null,
      createdAt: DateTime(2026),
      canPlay: true,
      isRequested: false,
      isRequestGranted: false);
  late _Sync sync;
  late _Player nativePlayer;
  late AudioPlayServices player;
  late Directory directory;
  late File cached;
  late Completer<void> completion;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('penhas-playback-test');
    cached = await File('${directory.path}/audio.cached')
        .writeAsBytes([0xff, 0xf1, 0, 0]);
    sync = _Sync();
    nativePlayer = _Player();
    completion = Completer<void>();
    when(() => sync.cache(audio)).thenAnswer((_) async => right(cached));
    when(() => nativePlayer.stop()).thenAnswer((_) async {});
    when(() => nativePlayer.dispose()).thenAnswer((_) async {});
    when(() => nativePlayer.setFilePath(any()))
        .thenAnswer((_) async => const Duration(seconds: 1));
    when(() => nativePlayer.play()).thenAnswer((_) => completion.future);
    player = AudioPlayServices(audioSyncManager: sync, player: nativePlayer);
  });
  tearDown(() async {
    await player.dispose();
    await directory.delete(recursive: true);
  });

  test('reports decoder failure instead of playing success and retains cache',
      () async {
    when(() => nativePlayer.setFilePath(any()))
        .thenThrow(Exception('Invalid audio'));
    expect((await player.start(audio)).isLeft(), isTrue);
    verifyNever(() => nativePlayer.play());
    expect(await cached.readAsBytes(), [0xff, 0xf1, 0, 0]);
    expect(await directory.list().length, 1);
  });

  test('cache failure does not start playback', () async {
    when(() => sync.cache(audio))
        .thenAnswer((_) async => left(FileSystemFailure()));
    expect((await player.start(audio)).isLeft(), isTrue);
    verifyNever(() => nativePlayer.play());
  });

  for (final fixture in {
    'aac': [0xff, 0xf1, 0, 0],
    'm4a': [0, 0, 0, 20, ...'ftyp'.codeUnits, 0, 0, 0, 0],
    'wav': [...'RIFF'.codeUnits, 0, 0, 0, 0, ...'WAVE'.codeUnits],
  }.entries) {
    test(
        'uses ${fixture.key} suffix for extensionless cache and releases only copy',
        () async {
      await cached.writeAsBytes(fixture.value);
      var finished = false;
      expect(
          (await player.start(audio, onFinished: () => finished = true))
              .isRight(),
          isTrue);
      final path = verify(() => nativePlayer.setFilePath(captureAny()))
          .captured
          .single as String;
      expect(path, endsWith('.${fixture.key}'));
      expect(await File(path).readAsBytes(), fixture.value);
      expect(finished, isFalse);
      completion.complete();
      await Future<void>.delayed(Duration.zero);
      expect(finished, isTrue);
      await player.dispose();
      expect(await File(path).exists(), isFalse);
      expect(await cached.readAsBytes(), fixture.value);
    });
  }

  test(
      'dispose suppresses delayed completion and cannot restart disposed player',
      () async {
    var finished = false;
    await player.start(audio, onFinished: () => finished = true);
    await player.dispose();
    completion.complete();
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
    expect((await player.start(audio)).isLeft(), isTrue);
    verify(() => nativePlayer.dispose()).called(1);
  });
}
