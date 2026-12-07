import 'package:flutter/material.dart';

import '../../../../../core/managers/audio_record_services.dart';
import '../../../../../shared/design_system/colors.dart';

class SoundRecordWidget extends StatefulWidget {
  const SoundRecordWidget({super.key, this.audioActivity, this.onPressed});

  final AudioActivity? audioActivity;
  final VoidCallback? onPressed;

  @override
  State<SoundRecordWidget> createState() => _SoundRecordWidgetState();
}

class _SoundRecordWidgetState extends State<SoundRecordWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animationController =
      AnimationController(vsync: this, duration: const Duration(seconds: 2));
  late Animation _animation;

  @override
  void initState() {
    _animation = Tween(begin: 0.0, end: 12.0).animate(
      CurvedAnimation(parent: _animationController, curve: Curves.easeInOut),
    );
    _updateAnimation();
    super.initState();
  }

  void _updateAnimation() {
    if (widget.audioActivity?.status == 'recording') {
      _animationController.repeat(reverse: true);
    } else {
      _animationController.stop();
    }
  }

  @override
  void didUpdateWidget(covariant SoundRecordWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.audioActivity?.status != widget.audioActivity?.status) {
      _updateAnimation();
    }
  }

  @override
  void dispose() {
    _animationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = widget.audioActivity?.status ?? 'starting';
    final label = switch (status) {
      'recording' => 'Gravando',
      'paused' => 'Gravação pausada',
      'stopped' => 'Salvo neste aparelho',
      'needs_user_action' => 'Gravação interrompida. Inicie uma nova gravação.',
      'interrupted' => 'Gravação interrompida',
      'resuming' => 'Retomando gravação',
      'failed' || 'error' => 'Falha na gravação',
      'idle' => 'Gravação não iniciada',
      _ => 'Iniciando gravação',
    };
    return Center(
      child: Semantics(
        identifier: 'audio-stop',
        label: status == 'recording' ? 'Encerrar gravação' : 'Fechar gravação',
        button: true,
        // The tap lives here, and InkWell is kept out of the semantics tree:
        // its own node would absorb the duration/state children and the
        // `e2e/maestro` flows would only see this label.
        onTap: () => widget.onPressed?.call(),
        explicitChildNodes: true,
        child: InkWell(
          excludeFromSemantics: true,
          onTap: () => widget.onPressed?.call(),
          child: Ink(
            width: 200,
            height: 200,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: DesignSystemColors.easterPurple,
              boxShadow: status != 'recording'
                  ? []
                  : [
                      for (int i = 1; i <= 5; i++)
                        BoxShadow(
                          color: DesignSystemColors.easterPurple.withValues(
                              alpha: _animationController.value / 2),
                          spreadRadius: i * _animation.value as double,
                        )
                    ],
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                const Icon(
                  Icons.mic,
                  color: Colors.white,
                  size: 42,
                ),
                Semantics(
                  container: true,
                  identifier: 'audio-duration',
                  child: Text(
                    widget.audioActivity?.time ?? '',
                    style: const TextStyle(
                      fontFamily: 'Lato',
                      fontSize: 35.0,
                      color: Colors.white,
                      fontWeight: FontWeight.normal,
                    ),
                  ),
                ),
                Semantics(
                  container: true,
                  identifier: 'audio-state-$status',
                  liveRegion: true,
                  child: Text(label,
                      textAlign: TextAlign.center,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 14)),
                ),
                if ((widget.audioActivity?.gapCount ?? 0) > 0)
                  Text(
                    widget.audioActivity!.gapCount == 1
                        ? '1 lacuna na gravação'
                        : '${widget.audioActivity!.gapCount} lacunas na gravação',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
