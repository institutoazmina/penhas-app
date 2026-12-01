import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../shared/design_system/buttons/styles.dart';
import '../../shared/design_system/colors.dart';
import '../../shared/design_system/text_styles.dart';
import '../../shared/design_system/widgets/buttons/penhas_button.dart';
import '../../shared/logger/log.dart';
import '../extension/asuka.dart';
import '../states/audio_permission_state.dart';

class AudioGap {
  const AudioGap({required this.start, this.end, required this.bounds});
  final String start;
  final String? end;
  final String bounds;
}

class AudioActivity {
  AudioActivity(this.time, this.decibels,
      {this.status = 'recording',
      int? gapCount,
      this.gaps = const [],
      this.recoveryWarnings = const []})
      : gapCount = gapCount ?? gaps.length;

  final String time;
  final double decibels;
  final String status;
  final int gapCount;
  final List<AudioGap> gaps;
  final List<String> recoveryWarnings;
}

abstract class IAudioRecordServices {
  Future<AudioPermissionState> requestPermission();

  Future<AudioPermissionState> permissionStatus();

  Future<void> start();

  Future<void> stop();

  Stream<AudioActivity> get onProgress;

  Future<void> dispose();
}

/// Microphone permission UX for native capture.
abstract class AudioPermissionServices implements IAudioRecordServices {
  @override
  Future<AudioPermissionState> permissionStatus() async {
    final status = await Permission.microphone.status;
    final mapper = status.mapFrom();

    return mapper;
  }

  @override
  Future<AudioPermissionState> requestPermission() {
    return permissionStatus().then(
      (p) => p.when(
        granted: () => const AudioPermissionState.granted(),
        denied: () => _askForPermission(),
        permanentlyDenied: () => _askWhenPermissionIsDenied(),
        restricted: () => const AudioPermissionState.restricted(),
        undefined: () => _askForPermission(),
      ),
    );
  }
}

extension _PermissionStatusMap on PermissionStatus {
  AudioPermissionState mapFrom() {
    switch (this) {
      case PermissionStatus.denied:
        return const AudioPermissionState.denied();
      case PermissionStatus.granted:
        return const AudioPermissionState.granted();
      case PermissionStatus.restricted:
        return const AudioPermissionState.restricted();
      case PermissionStatus.permanentlyDenied:
        return const AudioPermissionState.permanentlyDenied();
      case PermissionStatus.limited:
        return const AudioPermissionState.undefined();
      case PermissionStatus.provisional:
        return const AudioPermissionState.granted();
    }
  }
}

extension _AudioPermissionServices on AudioPermissionServices {
  Future<AudioPermissionState> _askForPermissionIfNeeded(
    AudioPermissionState state,
  ) async {
    return state.maybeWhen(
      permanentlyDenied: () => _askWhenPermissionIsDenied(),
      orElse: () => state,
    );
  }

  Future<AudioPermissionState> _askForPermission() {
    return Modular.to
        .showDialog(
          barrierDismissible: false,
          builder: (context) {
            return AlertDialog(
              title: const Column(
                children: <Widget>[
                  Icon(
                    Icons.mic_none,
                    color: DesignSystemColors.easterPurple,
                    size: 48,
                  ),
                  Padding(
                    padding: EdgeInsets.only(top: 12.0),
                    child: Text(
                      'Acesso ao microfone',
                      style: kTextStyleAlertDialogTitle,
                    ),
                  ),
                ],
              ),
              content: RichText(
                text: const TextSpan(
                  text: 'PenhaS precisa ter acesso ao microfone para ',
                  style: kTextStyleAlertDialogDescription,
                  children: [
                    TextSpan(
                      text: 'gravar o áudio',
                      style: kTextStyleAlertDialogDescriptionBold,
                    ),
                    TextSpan(
                      text: '. Você ',
                      style: kTextStyleAlertDialogDescription,
                    ),
                    TextSpan(
                      text: 'autoriza o acesso ao microfone ',
                      style: kTextStyleAlertDialogDescriptionBold,
                    ),
                    TextSpan(
                      text: 'deste aparelho?',
                      style: kTextStyleAlertDialogDescription,
                    ),
                  ],
                ),
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10.0),
              ),
              actions: <Widget>[
                TextButton(
                  style: TextButtonStyle.flat(),
                  onPressed: () async {
                    Navigator.of(context)
                        .pop(const AudioPermissionState.denied());
                  },
                  child: const Text('Agora não'),
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 120),
                  child: PenhasButton(
                    style: FilledButtonStyle.raised(
                      color: DesignSystemColors.easterPurple,
                    ),
                    child: const Text(
                      'Sim claro!',
                      style: TextStyle(color: Colors.white),
                    ),
                    onPressed: () async {
                      final permissionStatus =
                          await Permission.microphone.request();
                      final mappedValue = permissionStatus.mapFrom();
                      final finalValue =
                          await _askForPermissionIfNeeded(mappedValue);

                      if (!context.mounted) return;

                      Navigator.of(context).pop(finalValue);
                    },
                  ),
                ),
              ],
            );
          },
        )
        .then((value) => value as AudioPermissionState)
        .catchError(
      (e, stack) {
        logError(e, stack);
        return const AudioPermissionState.undefined();
      },
    );
  }

  Future<AudioPermissionState> _askWhenPermissionIsDenied() {
    return Modular.to
        .showDialog(
          barrierDismissible: false,
          builder: (context) {
            return AlertDialog(
              title: const Column(
                children: <Widget>[
                  Icon(
                    Icons.mic_off,
                    color: DesignSystemColors.easterPurple,
                    size: 48,
                  ),
                  Padding(
                    padding: EdgeInsets.only(top: 12.0),
                    child: Text(
                      'Microfone bloqueado',
                      style: kTextStyleAlertDialogTitle,
                    ),
                  ),
                ],
              ),
              content: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  RichText(
                    text: const TextSpan(
                      text: 'O acesso ao ',
                      style: kTextStyleAlertDialogDescription,
                      children: [
                        TextSpan(
                          text: 'microfone está bloqueado',
                          style: kTextStyleAlertDialogDescriptionBold,
                        ),
                        TextSpan(
                          text:
                              '. Agora a autorização precisa ser realizada manualmente.',
                          style: kTextStyleAlertDialogDescription,
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 12.0),
                    child: RichText(
                      text: const TextSpan(
                        text: 'Você quer liberar o acesso agora?',
                        style: kTextStyleAlertDialogDescriptionBold,
                      ),
                    ),
                  ),
                ],
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10.0),
              ),
              actions: <Widget>[
                TextButton(
                  style: TextButtonStyle.flat(),
                  onPressed: () async {
                    Navigator.of(context)
                        .pop(const AudioPermissionState.denied());
                  },
                  child: const Text('Não'),
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 120),
                  child: PenhasButton(
                    style: FilledButtonStyle.raised(
                      color: DesignSystemColors.easterPurple,
                    ),
                    child: const Text(
                      'Sim',
                      style: TextStyle(color: Colors.white),
                    ),
                    onPressed: () async {
                      openAppSettings().then((value) {
                        if (context.mounted) {
                          Navigator.of(context)
                              .pop(const AudioPermissionState.undefined());
                        }
                      });
                    },
                  ),
                ),
              ],
            );
          },
        )
        .then((value) => value as AudioPermissionState)
        .catchError(
      (e, stack) {
        logError(e, stack);
        return const AudioPermissionState.undefined();
      },
    );
  }
}
