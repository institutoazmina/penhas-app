import 'dart:convert';

import 'dart:io';

import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:penhas_native_audio/penhas_native_audio.dart';
import 'package:http/http.dart' as http;
import 'native_audio_record_services.dart';

import '../../features/appstate/domain/entities/app_state_entity.dart';
import '../../shared/logger/log.dart';
import '../data/authorization_status.dart';
import '../storage/i_local_storage.dart';
import '../network/api_server_configure.dart';

const String _apiBaseUrl = String.fromEnvironment(
  'PENHAS_BASE_URL',
  defaultValue: 'https://api.penhas.com.br',
);

abstract class IAppConfiguration {
  Future<String> get apiToken;

  Future<String> get offlineHash;

  Future<void> saveApiToken({required String? token});

  Future<void> saveHash({required String? hash});

  Future<void> saveAppModes(AppStateModeEntity appMode);

  Future<void> logout();

  Uri get penhasServer;

  Future<AuthorizationStatus> get authorizationStatus;

  Future<AppStateModeEntity> get appMode;
}

class AppConfiguration implements IAppConfiguration {
  AppConfiguration({
    String apiBaseUrl = _apiBaseUrl,
    required ILocalStorage storage,
    HiveInterface? hive,
    FlutterBackgroundService? flutterBackgroundService,
    http.Client? nativeAudioClient,
  })  : penhasServer = Uri.parse(apiBaseUrl),
        _storage = storage,
        _hive = hive ?? Hive,
        _nativeAudioClient = nativeAudioClient,
        _flutterBackgroundService =
            flutterBackgroundService ?? FlutterBackgroundService();

  final _tokenKey = 'br.com.penhas.tokenServer';
  final _appModes = 'br.com.penhas.appConfigurationModes';
  final _offlineHash = 'br.com.penhas.offlineHash';

  final ILocalStorage _storage;
  final HiveInterface _hive;
  final FlutterBackgroundService _flutterBackgroundService;
  final http.Client? _nativeAudioClient;

  @override
  Future<String> get apiToken =>
      _storage.get(_tokenKey).then((data) => data ?? '');

  @override
  Future<String> get offlineHash =>
      _storage.get(_offlineHash).then((data) => data ?? '');

  @override
  Future<AuthorizationStatus> get authorizationStatus async {
    var value = '';
    try {
      value = await apiToken;
    } catch (e, stack) {
      logError(e, stack);
    }
    return value.isEmpty
        ? AuthorizationStatus.anonymous
        : AuthorizationStatus.authenticated;
  }

  @override
  final Uri penhasServer;

  @override
  Future<void> saveApiToken({required String? token}) async {
    if (nativeAudioEnabled && token != await apiToken) {
      await PenhasNativeAudio().suspend();
      await _storage.delete(_offlineHash);
    }
    await _storage.put(_tokenKey, token);
    if (nativeAudioEnabled && token != null && token.isNotEmpty) {
      // Prepare while login has connectivity, rather than when capture starts.
      // Inactive/restricted accounts can still log in; capture reports missing
      // preparation, and the mainboard retries after account activation.
      try {
        await configureNativeAudio(ApiServerConfigure(appConfiguration: this),
            client: _nativeAudioClient);
      } catch (e, stack) {
        logError(e, stack);
      }
    }
    return;
  }

  @override
  Future<void> saveHash({required String? hash}) async {
    await _storage.put(_offlineHash, hash);
    return;
  }

  @override
  Future<void> logout() async {
    if (nativeAudioEnabled) {
      await PenhasNativeAudio().suspend();
    }
    await Future.wait([
      _storage.delete(_tokenKey),
      _storage.delete(_offlineHash),
      _hive.deleteFromDisk(),
    ]);
    _flutterBackgroundService.invoke('stopService');

    await _clearUserData();
  }

  @override
  Future<void> saveAppModes(AppStateModeEntity appMode) async {
    final value = jsonEncode(appMode.toJson());
    await _storage.put(_appModes, value);
    return;
  }

  @override
  Future<AppStateModeEntity> get appMode => _storage
      .get(_appModes)
      .then((value) => jsonDecode(value!))
      .then((value) => _buildAppStateMode(value))
      .catchError((error) => const AppStateModeEntity());

  AppStateModeEntity _buildAppStateMode(Map<String, dynamic> data) {
    return AppStateModeEntity(
      hasActivedGuardian: data['hasActivedGuardian'],
    );
  }

  Future<void> _clearUserData() async {
    await Future.wait([
      _clearCacheDir(),
      _clearAppDir(),
    ]);
  }

  Future<void> _clearCacheDir() async {
    final cacheDir = await getTemporaryDirectory();

    if (cacheDir.existsSync() && (Platform.isIOS || Platform.isAndroid)) {
      cacheDir.deleteSync(recursive: true);
    }
  }

  Future<void> _clearAppDir() async {
    final appDir = await getApplicationSupportDirectory();

    if (appDir.existsSync()) {
      appDir.deleteSync(recursive: true);
    }
  }
}
