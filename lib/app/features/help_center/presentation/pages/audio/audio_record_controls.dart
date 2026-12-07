import 'package:flutter/material.dart';

import '../../../../../core/managers/audio_record_services.dart';
import '../../../../../shared/utils/date_time_format.dart';

class AudioRecordControls extends StatelessWidget {
  const AudioRecordControls({
    super.key,
    this.activity,
    this.onPause,
    this.onResume,
    this.busy = false,
  });

  final AudioActivity? activity;
  final VoidCallback? onPause;
  final VoidCallback? onResume;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final paused = activity?.status == 'paused';
    final canPause =
        ['recording', 'interrupted', 'resuming'].contains(activity?.status);
    final gaps = activity?.gaps ?? const <AudioGap>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (activity?.recoveryWarnings.isNotEmpty ?? false)
          Semantics(
            container: true,
            identifier: 'audio-recovery-warning',
            child: const Text(
              'Há áudio preservado que precisa de verificação. O envio dos trechos incertos está bloqueado.',
            ),
          ),
        if ((paused && onResume != null) || (canPause && onPause != null))
          Semantics(
            // One node carrying identifier, label and the tap: without the
            // container the identifier merges with the next siblings and the
            // flows end up tapping the gap section instead of this button.
            container: true,
            identifier: paused ? 'audio-resume' : 'audio-pause',
            label: paused ? 'Retomar gravação' : 'Pausar gravação',
            button: true,
            enabled: !busy,
            onTap: busy ? null : (paused ? onResume : onPause),
            excludeSemantics: true,
            child: OutlinedButton.icon(
              onPressed: busy ? null : (paused ? onResume : onPause),
              icon: Icon(paused ? Icons.mic : Icons.pause),
              label: Text(paused ? 'Retomar gravação' : 'Pausar gravação'),
            ),
          ),
        if (gaps.isNotEmpty) ...[
          const SizedBox(height: 24),
          Text('Trechos sem áudio',
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text(
            'Horários declarados pelo aparelho. Limites estimados não comprovam o instante exato da interrupção.',
          ),
          for (var index = 0; index < gaps.length; index++)
            Semantics(
              container: true,
              identifier: 'audio-gap-${index + 1}',
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Lacuna ${index + 1} — limites ${gaps[index].bounds == 'observed' ? 'observados' : 'estimados'}',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                        'Início declarado: ${formatDeclaredInstant(gaps[index].start)}'),
                    Text(gaps[index].end == null
                        ? 'Ainda sem áudio retomado'
                        : 'Fim declarado: ${formatDeclaredInstant(gaps[index].end!)}'),
                    const Divider(),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }
}
