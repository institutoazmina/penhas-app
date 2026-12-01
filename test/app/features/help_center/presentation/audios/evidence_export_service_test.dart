import 'dart:io';
import 'dart:ui';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:penhas/app/core/network/api_server_configure.dart';
import 'package:penhas/app/features/help_center/data/services/evidence_export_service.dart';

class Configuration implements IApiServerConfigure {
  String? token = 'account-token';
  @override
  Uri get baseUri => Uri.parse('https://api.test');
  @override
  Future<String?> get apiToken async => token;
  @override
  Future<String> get userAgent async => 'test';
}

void main() {
  const session = '12345678-1234-4234-8234-123456789abc';
  late Directory directory;
  setUp(() async =>
      directory = await Directory.systemTemp.createTemp('export-test-'));
  tearDown(() async => directory.delete(recursive: true));

  test(
      'authenticated POST hands exact downloaded bytes to share and removes staging',
      () async {
    final bytes = [0x50, 0x4b, 3, 4, 1, 2, 3];
    String? shared;
    final service = EvidenceExportService(
      configuration: Configuration(),
      client: MockClient((request) async {
        expect(request.method, 'POST');
        expect(
            request.url.path, '/me/audio-capture/v1/sessions/$session/export');
        expect(request.headers['x-api-key'], 'account-token');
        expect(request.followRedirects, isFalse);
        return http.Response.bytes(bytes, 200,
            headers: {'content-type': 'application/zip'});
      }),
      temporaryDirectory: () async => directory,
      share: (file, origin) async {
        shared = file.path;
        expect(await file.readAsBytes(), bytes);
        return EvidenceExportOutcome.selected;
      },
    );
    expect(await service.export(session, const Rect.fromLTWH(0, 0, 40, 40)),
        EvidenceExportOutcome.selected);
    expect(shared, isNotNull);
    expect(await File(shared!).exists(), isFalse);
  });

  test('denied, redirected and invalid responses never reach share', () async {
    for (final status in [400, 401, 403, 302, 409, 500, 200]) {
      final service = EvidenceExportService(
        configuration: Configuration(),
        client: MockClient((_) async => http.Response('not a zip', status)),
        temporaryDirectory: () async => directory,
        share: (_, __) async => fail('Must not share invalid responses'),
      );
      await expectLater(service.export(session, Rect.zero),
          throwsA(isA<EvidenceExportException>()));
      expect(await directory.list().length, 0);
    }
  });

  test('account change while downloading prevents sharing and removes staging',
      () async {
    final configuration = Configuration();
    final service = EvidenceExportService(
      configuration: configuration,
      client: MockClient((_) async {
        configuration.token = 'other-account';
        return http.Response.bytes([0x50, 0x4b, 3, 4], 200,
            headers: {'content-type': 'application/zip'});
      }),
      temporaryDirectory: () async => directory,
      share: (_, __) async => fail('Account changed'),
    );
    await expectLater(service.export(session, Rect.zero),
        throwsA(isA<EvidenceExportException>()));
    expect(await directory.list().length, 0);
  });

  test('missing authentication makes no request', () async {
    final configuration = Configuration()..token = null;
    final service = EvidenceExportService(
      configuration: configuration,
      client: MockClient((_) async => fail('Must authenticate before request')),
      temporaryDirectory: () async => directory,
      share: (_, __) async => fail('Must authenticate before sharing'),
    );
    await expectLater(service.export(session, Rect.zero),
        throwsA(isA<EvidenceExportException>()));
  });

  test('share platform failure removes the downloaded staging file', () async {
    final service = EvidenceExportService(
      configuration: Configuration(),
      client: MockClient((_) async => http.Response.bytes(
          [0x50, 0x4b, 3, 4], 200,
          headers: {'content-type': 'application/zip'})),
      temporaryDirectory: () async => directory,
      share: (_, __) async => throw StateError('share unavailable'),
    );
    await expectLater(service.export(session, Rect.zero),
        throwsA(isA<EvidenceExportException>()));
    expect(await directory.list().length, 0);
  });
}
