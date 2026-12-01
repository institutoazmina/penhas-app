import 'dart:async';

import 'package:flutter_modular/flutter_modular.dart';
import 'package:mobx/mobx.dart';

import '../../../../../core/managers/audio_record_services.dart';
import '../../../../../core/managers/native_audio_record_services.dart';
import '../../../../authentication/presentation/shared/map_failure_message.dart';

part 'audio_record_controller.g.dart';

class AudioRecordController extends _AudioRecordController
    with _$AudioRecordController {
  AudioRecordController({
    required IAudioRecordServices audioServices,
  }) : super(audioServices);
}

abstract class _AudioRecordController with Store, MapFailureMessage {
  _AudioRecordController(this._audioServices);

  final IAudioRecordServices _audioServices;

  @action
  Future<void> startAudioRecord() async {
    return _audioServices.start();
  }

  @action
  Future<void> stopAudioRecord() async {
    await dispose();
    Modular.to.pop(true);
  }

  Stream<AudioActivity> get audioActivity => _audioServices.onProgress;
  bool get supportsPause => _audioServices is NativeAudioRecordServices;
  Future<void> pauseAudioRecord() async {
    final service = _audioServices;
    if (service is NativeAudioRecordServices) await service.pause();
  }

  Future<void> resumeAudioRecord() async {
    final service = _audioServices;
    if (service is NativeAudioRecordServices) await service.resume();
  }

  Future<void> dispose() async {
    await _audioServices.stop();
    await _audioServices.dispose();
  }
}
