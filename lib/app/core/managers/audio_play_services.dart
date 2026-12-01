import 'dart:async';
import 'dart:io';

import 'package:dartz/dartz.dart';
import 'package:just_audio/just_audio.dart';

import '../../features/help_center/domain/entities/audio_entity.dart';
import '../../shared/logger/log.dart';
import '../error/failures.dart';
import 'audio_sync_manager.dart';

typedef OnFinished = void Function();

abstract class IAudioPlayServices {
  Future<Either<Failure, AudioEntity>> start(
    AudioEntity audio, {
    OnFinished? onFinished,
  });
  Future<void> dispose();
}

class AudioPlayServices implements IAudioPlayServices {
  AudioPlayServices(
      {required IAudioSyncManager audioSyncManager, AudioPlayer? player})
      : _audioSyncManager = audioSyncManager,
        _player = player ?? AudioPlayer();

  final IAudioSyncManager _audioSyncManager;
  final AudioPlayer _player;
  final _staging = <Directory>{};
  int _generation = 0;
  bool _disposed = false;

  @override
  Future<Either<Failure, AudioEntity>> start(AudioEntity audio,
      {OnFinished? onFinished}) async {
    if (_disposed) return left(FileSystemFailure());
    final generation = ++_generation;
    final cached = await _audioSyncManager.cache(audio);
    return cached.fold((failure) => left(failure), (file) async {
      Directory? directory;
      try {
        if (_disposed || generation != _generation) {
          return left(FileSystemFailure());
        }
        await _player.stop();
        if (_disposed || generation != _generation) {
          return left(FileSystemFailure());
        }
        await _clearStaging();
        // iOS selects a decoder by suffix. Historical .aac/.cached files can
        // contain MP4, so give only the disposable playback copy a true suffix.
        final handle = await file.open();
        final List<int> header;
        try {
          header = await handle.read(12);
        } finally {
          await handle.close();
        }
        final extension = header.length >= 8 &&
                String.fromCharCodes(header.sublist(4, 8)) == 'ftyp'
            ? 'm4a'
            : header.length >= 12 &&
                    String.fromCharCodes(header.sublist(0, 4)) == 'RIFF' &&
                    String.fromCharCodes(header.sublist(8, 12)) == 'WAVE'
                ? 'wav'
                : 'aac';
        directory = await file.parent.createTemp('playback-');
        _staging.add(directory);
        final copy = await file.copy('${directory.path}/audio.$extension');
        if (_disposed || generation != _generation) {
          return left(FileSystemFailure());
        }
        await _player.setFilePath(copy.path);
        if (_disposed || generation != _generation) {
          return left(FileSystemFailure());
        }
        unawaited(_player.play().then((_) {
          if (!_disposed && generation == _generation) onFinished?.call();
        }).catchError((Object error, StackTrace stack) {
          logError(error, stack);
          if (!_disposed && generation == _generation) onFinished?.call();
        }));
        directory = null; // Retained until the player releases the source.
        return right(audio);
      } catch (error, stack) {
        logError(error, stack);
        return left(FileSystemFailure());
      } finally {
        if (directory != null) {
          _staging.remove(directory);
          if (await directory.exists()) await directory.delete(recursive: true);
        }
      }
    });
  }

  Future<void> _clearStaging() async {
    for (final directory in _staging.toList()) {
      if (await directory.exists()) await directory.delete(recursive: true);
      _staging.remove(directory);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    ++_generation;
    await _player.dispose();
    await _clearStaging();
  }
}
