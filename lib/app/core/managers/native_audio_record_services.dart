import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:penhas_native_audio/penhas_native_audio.dart';
import 'package:uuid/uuid.dart';

import '../network/api_server_configure.dart';
import 'audio_record_services.dart';

/// Opt in only on builds pointed at the native-v1-capable Python backend.
const nativeAudioEnabled = bool.fromEnvironment('PENHAS_NATIVE_AUDIO');

Future<Map<String, dynamic>> nativeRecoveryHistory(
    IApiServerConfigure configuration) async {
  final identity = await _recordingIdentity(configuration);
  return PenhasNativeAudio().recoveryHistory(owner: identity.owner);
}

Future<({String token, String endpoint, String owner})> _recordingIdentity(
    IApiServerConfigure configuration,
    {http.Client? client,
    bool allowNetwork = true}) async {
  final token = await configuration.apiToken;
  if (token == null || token.isEmpty) {
    throw StateError('No authenticated recording account');
  }
  final endpoint = configuration.baseUri.replace(path: '/me/audios').toString();
  final owner = await PenhasNativeAudio()
      .configuredOwner(endpoint: endpoint, token: token);
  if (await configuration.apiToken != token) {
    throw StateError('Recording account changed');
  }
  if (owner != null && owner.isNotEmpty) {
    return (token: token, endpoint: endpoint, owner: owner);
  }
  if (!allowNetwork) {
    throw StateError('Recording account must be prepared during sign-in');
  }
  final connection = client ?? http.Client();
  try {
    final request = http.Request(
        'GET',
        configuration.baseUri.replace(
            path: '/me/audio-capture/v1/identity', query: '', fragment: ''))
      ..followRedirects = false
      ..headers['x-api-key'] = token;
    final response = await http.Response.fromStream(
            await connection.send(request).timeout(const Duration(seconds: 15)))
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw StateError('Recording identity requires authentication');
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final issuer = data['issuer'] as String;
    final subject = data['subject'] as String;
    final authority = Uri.parse(issuer);
    if (authority.scheme != 'https' ||
        authority.host.isEmpty ||
        authority.userInfo.isNotEmpty ||
        authority.hasQuery ||
        authority.hasFragment ||
        subject.isEmpty ||
        issuer.contains('\n') ||
        subject.contains('\n')) {
      throw StateError('Invalid recording identity');
    }
    final owner = sha256.convert(utf8.encode('$issuer\n$subject')).toString();
    if (data['owner'] != owner || await configuration.apiToken != token) {
      throw StateError('Recording identity changed during authentication');
    }
    return (token: token, endpoint: endpoint, owner: owner);
  } finally {
    if (client == null) connection.close();
  }
}

Future<void> configureNativeAudio(IApiServerConfigure configuration,
    {http.Client? client}) async {
  final identity = await _recordingIdentity(configuration, client: client);
  await PenhasNativeAudio().configure(
      endpoint: identity.endpoint,
      token: identity.token,
      owner: identity.owner);
}

class NativeAudioRecordServices extends AudioPermissionServices
    implements IAudioRecordServices {
  NativeAudioRecordServices(
      {required this.configuration, required this.durations, this.client});
  final IApiServerConfigure configuration;
  final http.Client? client;
  final Future<(int, int)> Function() durations;
  final _native = PenhasNativeAudio();
  final _progress = StreamController<AudioActivity>.broadcast();
  StreamSubscription<Map<String, dynamic>>? _subscription;
  String _time = '00:00:00';

  @override
  Stream<AudioActivity> get onProgress => _progress.stream;
  Future<void> pause() => _native.pause();
  Future<void> resume() => _native.resume();

  @override
  Future<void> start() async {
    // Capture uses only the account already validated at sign-in/app setup.
    // A changed token or endpoint must never reuse another account's owner.
    final identity = await _recordingIdentity(configuration,
        client: client, allowNetwork: false);
    final current = await _native.getState();
    if (['recording', 'starting', 'interrupted', 'resuming', 'paused']
        .contains(current['state'])) {
      _listen();
      _onEvent(current);
      return;
    }
    final permission = await requestPermission();
    if (!permission.maybeWhen(granted: () => true, orElse: () => false)) {
      throw StateError('Microphone permission was not granted');
    }
    _listen();
    final recovered = await _native.getState();
    if ((recovered['recoveryWarnings'] as List? ?? const []).isNotEmpty ||
        recovered['state'] == 'needs_user_action') {
      _onEvent(recovered);
      return;
    }
    final (_, maximum) = await durations();
    await _native.start(
        session: const Uuid().v4(),
        chunkSeconds: 5,
        maxSeconds: maximum,
        owner: identity.owner,
        endpoint: identity.endpoint,
        token: identity.token);
  }

  void _listen() {
    _subscription ??=
        _native.events.listen(_onEvent, onError: _progress.addError);
  }

  void _onEvent(Map<String, dynamic> event) {
    if (event['type'] != 'progress' && event['type'] != 'state') return;
    final ms = (event['elapsedMs'] as num?)?.toInt();
    if (ms != null) {
      _time = '${(ms ~/ 60000).toString().padLeft(2, '0')}:'
          '${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}:'
          '${(ms ~/ 10 % 100).toString().padLeft(2, '0')}';
    }
    _progress.add(AudioActivity(
      _time,
      (event['decibels'] as num?)?.toDouble() ?? 0,
      status: event['state'] as String? ?? 'recording',
      recoveryWarnings:
          List<String>.from(event['recoveryWarnings'] as List? ?? const []),
      gaps: (event['gaps'] as List? ?? [])
          .map((gap) => AudioGap(
                start: gap['start'] as String,
                end: gap['end'] as String?,
                bounds: gap['bounds'] as String,
              ))
          .toList(growable: false),
    ));
  }

  @override
  Future<void> rotate() async {} // Native sample count controls segmentation.
  @override
  Future<void> stop() => _native.stop();
  @override
  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
    await _progress.close();
  }
}
