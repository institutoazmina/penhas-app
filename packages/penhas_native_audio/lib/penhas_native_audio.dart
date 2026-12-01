import 'package:flutter/services.dart';

/// Native owns recording and upload lifetimes. Disposing a UI listener does not
/// stop capture or delete retained originals. [suspend] stops and removes auth.
class PenhasNativeAudio {
  Future<Map<String, dynamic>> recoveryHistory({required String owner}) async =>
      Map<String, dynamic>.from(await _channel
          .invokeMethod('recoveryHistory', {'owner': owner}) as Map);
  static const _channel = MethodChannel('penhas/evidence');
  static const _events = EventChannel('penhas/evidence/events');
  static final Stream<Map<String, dynamic>> _stream = _events
      .receiveBroadcastStream()
      .map((event) => Map<String, dynamic>.from(event as Map));

  Stream<Map<String, dynamic>> get events => _stream;

  /// Resolves only a previously validated, device-persisted account.
  /// Never returns credentials and never makes a network request.
  Future<String?> configuredOwner(
          {required String endpoint, required String token}) =>
      _channel.invokeMethod<String>(
          'configuredOwner', {'endpoint': endpoint, 'token': token});

  Future<void> configure(
          {required String endpoint,
          required String token,
          required String owner}) =>
      _channel.invokeMethod('configure', {
        'endpoint': endpoint,
        'token': token,
        'owner': owner,
      });

  Future<void> start(
          {required String session,
          required String owner,
          required String endpoint,
          required String token,
          required int chunkSeconds,
          required int maxSeconds}) =>
      _channel.invokeMethod('start', {
        'session': session,
        'owner': owner,
        'endpoint': endpoint,
        'token': token,
        'chunkSeconds': chunkSeconds,
        'maxSeconds': maxSeconds
      });

  Future<void> stop() => _channel.invokeMethod('stop');
  Future<void> pause() => _channel.invokeMethod('pause');
  Future<void> resume() => _channel.invokeMethod('resume');
  Future<void> suspend() => _channel.invokeMethod('suspend');
  Future<void> retry() => _channel.invokeMethod('retry');
  Future<Map<String, dynamic>> getState() async => Map<String, dynamic>.from(
      await _channel.invokeMapMethod('getState') ?? {});
  Future<List<Map<String, dynamic>>> recordings() async =>
      (await _channel.invokeListMethod<Map>('list') ?? [])
          .map((r) => Map<String, dynamic>.from(r))
          .toList();
}
