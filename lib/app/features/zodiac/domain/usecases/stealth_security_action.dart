import 'dart:async';

import '../../../../core/entities/user_location.dart';
import '../../../../core/managers/audio_record_services.dart';
import '../../../../core/managers/location_services.dart';
import '../../../../shared/logger/log.dart';
import '../../../../shared/widgets/request_location_permission_content_widget.dart';
import '../../../help_center/data/repositories/guardian_repository.dart';

class StealthSecurityAction {
  StealthSecurityAction({
    required ILocationServices locationService,
    required IAudioRecordServices audioServices,
    required IGuardianRepository guardianRepository,
  })  : _audioServices = audioServices,
        _locationService = locationService,
        _guardianRepository = guardianRepository;

  final ILocationServices _locationService;
  final IAudioRecordServices _audioServices;
  final IGuardianRepository _guardianRepository;
  StreamController<bool>? _streamController = StreamController.broadcast();
  StreamSubscription<AudioActivity>? _nativeStateSubscription;

  Stream<bool> get isRunning => _streamController!.stream;

  Future<void> start() async {
    _streamController ??= StreamController.broadcast();

    return await _getCurrentLocation()
        .then((location) => _triggerGuardian(location))
        .then((_) => _startAudioRecord())
        .then((_) => _streamController!.add(true));
  }

  Future<void> stop() async {
    await _audioServices.stop();
    _streamController!.add(false);
  }

  Future<void> dispose() async {
    await stop();
    await _nativeStateSubscription?.cancel();
    await _audioServices.dispose();

    try {
      if (_streamController != null) {
        _streamController!.close();
        _streamController = null;
      }
    } catch (e, stack) {
      logError(e, stack);
    }
  }

  Future<UserLocationEntity> _getCurrentLocation() async {
    final hasPermission = await _hasLocationPermission();

    if (hasPermission) {
      return _parseCurrentLocation();
    }

    return const UserLocationEntity();
  }

  Future<UserLocationEntity> _parseCurrentLocation() async {
    final location = await _locationService.currentLocation();

    return location.fold((l) {
      logError(l);
      return const UserLocationEntity();
    }, (r) => _formatCoordinates(r));
  }

  Future<void> _triggerGuardian(UserLocationEntity location) async {
    await _guardianRepository.alert(location);
  }

  Future<void> _startAudioRecord() async {
    _nativeStateSubscription ??= _audioServices.onProgress.listen((activity) {
      if ([
        'stopped',
        'error',
        'failed',
        'needs_user_action',
        'interrupted',
        'paused'
      ].contains(activity.status)) {
        _streamController?.add(false);
      } else if (activity.status == 'recording') {
        _streamController?.add(true);
      }
    });
    return _audioServices.start();
  }

  Future<bool> _hasLocationPermission() async {
    await _locationService.requestPermission(
      title: 'O guardião precisa da sua localização',
      description: const RequestLocationPermissionContentWidget(),
    );

    return _locationService.isPermissionGranted();
  }

  UserLocationEntity _formatCoordinates(UserLocationEntity? location) {
    if (location != null) {
      return UserLocationEntity(
          accuracy: location.accuracy,
          latitude: double.parse(location.latitude.toStringAsFixed(7)),
          longitude: double.parse(location.longitude.toStringAsFixed(7)));
    }
    return const UserLocationEntity();
  }
}
