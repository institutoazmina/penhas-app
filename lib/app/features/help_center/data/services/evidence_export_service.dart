import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/network/api_server_configure.dart';

enum EvidenceExportOutcome { selected, dismissed, unavailable }

class EvidenceExportException implements Exception {
  const EvidenceExportException(this.message);
  final String message;
}

class EvidenceExportService {
  EvidenceExportService({
    required this.configuration,
    this.client,
    this.temporaryDirectory = getTemporaryDirectory,
    this.share = _share,
  });

  final IApiServerConfigure configuration;
  final http.Client? client;
  final Future<Directory> Function() temporaryDirectory;
  final Future<EvidenceExportOutcome> Function(File, Rect) share;

  static Future<EvidenceExportOutcome> _share(File file, Rect origin) async {
    final result = await Share.shareXFiles(
      [XFile(file.path, mimeType: 'application/zip')],
      sharePositionOrigin: origin,
    );
    return switch (result.status) {
      ShareResultStatus.success => EvidenceExportOutcome.selected,
      ShareResultStatus.dismissed => EvidenceExportOutcome.dismissed,
      ShareResultStatus.unavailable => EvidenceExportOutcome.unavailable,
    };
  }

  Future<EvidenceExportOutcome> export(String session, Rect origin) async {
    if (!RegExp(r'^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$')
        .hasMatch(session)) {
      throw const EvidenceExportException(
          'Esta gravação não possui uma sessão exportável.');
    }
    final appToken = await configuration.apiToken;
    final token = appToken;
    if (token == null || token.isEmpty) {
      throw const EvidenceExportException(
          'Entre novamente na sua conta para exportar.');
    }
    final connection = client ?? http.Client();
    Directory? staging;
    try {
      final request = http.Request(
          'POST',
          configuration.baseUri.replace(
            path: '/me/audio-capture/v1/sessions/$session/export',
            query: '',
            fragment: '',
          ))
        ..followRedirects = false
        ..headers['x-api-key'] = token;
      final response =
          await connection.send(request).timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) {
        throw EvidenceExportException(switch (response.statusCode) {
          400 ||
          401 ||
          403 =>
            'Acesso não autorizado. Verifique sua conta e a liberação da gravação.',
          404 => 'Não há evidências assinadas disponíveis para esta gravação.',
          409 =>
            'A exportação precisa de reconciliação. Tente novamente após a sincronização.',
          413 => 'Esta sessão excede o limite de exportação.',
          _ => 'Não foi possível exportar. Tente novamente.',
        });
      }
      if (response.headers['content-type']?.split(';').first.trim() !=
          'application/zip') {
        throw const EvidenceExportException(
            'O servidor não retornou um pacote de evidências.');
      }
      staging = await (await temporaryDirectory())
          .createTemp('penhas-evidence-export-');
      final file = File('${staging.path}/evidence-$session.zip');
      final sink = file.openWrite();
      var size = 0;
      final prefix = <int>[];
      try {
        await for (final chunk
            in response.stream.timeout(const Duration(seconds: 60))) {
          size += chunk.length;
          if (size > 272 * 1024 * 1024) {
            throw const EvidenceExportException(
                'O pacote excede o limite de download.');
          }
          if (prefix.length < 4) prefix.addAll(chunk.take(4 - prefix.length));
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (prefix.length != 4 ||
          prefix[0] != 0x50 ||
          prefix[1] != 0x4b ||
          prefix[2] != 3 ||
          prefix[3] != 4 ||
          (response.contentLength != null && response.contentLength != size)) {
        throw const EvidenceExportException(
            'O download ficou incompleto. Tente novamente.');
      }
      if (await configuration.apiToken != appToken) {
        throw const EvidenceExportException(
            'A conta mudou. Entre novamente para exportar.');
      }
      return await share(file, origin);
    } on EvidenceExportException {
      rethrow;
    } catch (_) {
      throw const EvidenceExportException(
          'Não foi possível baixar ou compartilhar. Tente novamente.');
    } finally {
      if (client == null) connection.close();
      if (staging != null && await staging.exists()) {
        await staging.delete(recursive: true);
      }
    }
  }
}
