import 'package:flutter_modular/flutter_modular.dart';

import '../../features/help_center/domain/usecases/security_mode_action_feature.dart';
import '../network/api_server_configure.dart';
import 'audio_record_services.dart';
import 'native_audio_record_services.dart';

Bind<IAudioRecordServices> nativeAudioRecordBinding() =>
    Bind.factory<IAudioRecordServices>((i) => NativeAudioRecordServices(
          configuration: i.get<IApiServerConfigure>(),
          durations: () async {
            final value =
                await i.get<SecurityModeActionFeature>().audioDuration;
            return (value.audioEachDuration, value.audioFullDuration);
          },
        ));
