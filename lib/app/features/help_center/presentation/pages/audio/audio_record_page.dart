import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../../core/managers/audio_record_services.dart';
import '../../../../../shared/design_system/colors.dart';
import '../../../../authentication/presentation/shared/snack_bar_handler.dart';
import 'audio_record_controller.dart';
import 'audio_record_controls.dart';
import 'sound_record_widget.dart';

class AudioRecordPage extends StatefulWidget {
  const AudioRecordPage({
    super.key,
    required this.controller,
  });

  final AudioRecordController controller;

  @override
  State<AudioRecordPage> createState() => _AudioRecordState();
}

class _AudioRecordState extends State<AudioRecordPage> with SnackBarHandler {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  AudioActivity? _audioActivity;
  bool _changingRecording = false;
  StreamSubscription? _streamSubscription;
  AudioRecordController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((timeStamp) async {
      try {
        await controller.startAudioRecord();
      } catch (_) {
        if (!mounted) return;
        setState(() => _audioActivity = AudioActivity('', 0, status: 'error'));
        showSnackBar(
            scaffoldKey: _scaffoldKey,
            message: 'Não foi possível iniciar a gravação.');
      }
    });

    _streamSubscription = controller.audioActivity.listen((event) {
      if (!mounted) return;
      setState(() {
        _audioActivity = event;
      });
    }, onError: (_) {
      if (!mounted) return;
      setState(() => _audioActivity = AudioActivity('', 0, status: 'error'));
    });
  }

  @override
  void dispose() {
    _streamSubscription?.cancel();
    _streamSubscription = null;

    super.dispose();
  }

  Future<void> _changeRecording(Future<void> Function() action) async {
    if (_changingRecording) return;
    setState(() => _changingRecording = true);
    try {
      await action();
    } catch (_) {
      if (mounted) {
        showSnackBar(
          scaffoldKey: _scaffoldKey,
          message:
              'Não foi possível alterar a gravação. Confira o estado exibido.',
        );
      }
    } finally {
      if (mounted) setState(() => _changingRecording = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        controller.stopAudioRecord();
      },
      child: Scaffold(
        key: _scaffoldKey,
        appBar: AppBar(
          backgroundColor: DesignSystemColors.ligthPurple,
          foregroundColor: DesignSystemColors.white,
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              SizedBox(
                height: 280,
                child: SoundRecordWidget(
                  audioActivity: _audioActivity,
                  onPressed: () async => controller.stopAudioRecord(),
                ),
              ),
              AudioRecordControls(
                activity: _audioActivity,
                busy: _changingRecording,
                onPause: controller.supportsPause
                    ? () => _changeRecording(controller.pauseAudioRecord)
                    : null,
                onResume: controller.supportsPause
                    ? () => _changeRecording(controller.resumeAudioRecord)
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
