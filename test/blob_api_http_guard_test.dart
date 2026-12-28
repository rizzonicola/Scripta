import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';

const String _base = 'https://notes.example.com';
final String _sha = 'a' * 64;

http.StreamedResponse _streamed(
  int status,
  List<List<int>> chunks, {
  Map<String, String> headers = const {},
  int? contentLength,
}) {
  return http.StreamedResponse(
    Stream.fromIterable(chunks),
    status,
    headers: headers,
    contentLength: contentLength,
  );
}

void main() {
  group('SEC-01 redirect mai seguiti (blob)', () {
    for (final status in [301, 302, 303, 307]) {
      for (final location in [
        'https://attacker.example/collect',
        'https://evil.notes.example.com/collect',
        'http://notes.example.com/collect',
      ]) {
        test('getConfig $status -> $location', () async {
          final requests = <http.BaseRequest>[];
          final api = BlobApiService(
            MockClient.streaming((request, _) async {
              requests.add(request);
              return _streamed(
                status,
                const [],
                headers: {'location': location},
              );
            }),
          );
          await expectLater(
            api.getConfig(baseUrl: _base, token: 'tok'),
            throwsA(
              isA<BlobApiException>()
                  .having((e) => e.statusCode, 'status', status)
                  .having((e) => e.code, 'code', 'redirect_refused'),
            ),
          );
          expect(requests, hasLength(1));
          expect(requests.single.followRedirects, isFalse);
          expect(requests.single.headers['Authorization'], 'Bearer tok');
        });
      }
    }

    test('download e patchChunk rifiutano il redirect', () async {
      var count = 0;
      final api = BlobApiService(
        MockClient.streaming((request, _) async {
          count++;
          expect(request.followRedirects, isFalse);
          return _streamed(
            307,
            const [],
            headers: {'location': 'https://attacker.example/'},
          );
        }),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'redirect_refused',
          ),
        ),
      );
      await expectLater(
        api.patchChunk(
          baseUrl: _base,
          token: 't',
          uploadId: 'u1',
          offset: 0,
          bytes: [1, 2, 3],
        ),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'redirect_refused',
          ),
        ),
      );
      expect(count, 2);
    });
  });

  group('SEC-02 tetti sui corpi blob', () {
    test('config 200 oltre 256 KiB: 502 response_too_large', () async {
      final api = BlobApiService(
        MockClient.streaming(
          (_, _) async => _streamed(200, [List<int>.filled(300 * 1024, 65)]),
        ),
      );
      await expectLater(
        api.getConfig(baseUrl: _base, token: 't'),
        throwsA(
          isA<BlobApiException>()
              .having((e) => e.statusCode, 'status', 502)
              .having((e) => e.code, 'code', 'response_too_large'),
        ),
      );
    });

    test('createUpload 200 oltre il tetto: 502', () async {
      final api = BlobApiService(
        MockClient.streaming(
          (_, _) async => _streamed(201, [List<int>.filled(300 * 1024, 65)]),
        ),
      );
      await expectLater(
        api.createUpload(baseUrl: _base, token: 't', sha256: _sha, size: 10),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'response_too_large',
          ),
        ),
      );
    });

    test('errore patch enorme: troncato, offset_mismatch preservato', () async {
      final body = utf8.encode(
        '${jsonEncode({'error': 'x', 'code': 'offset_mismatch'})}'
        '${' ' * (200 * 1024)}',
      );
      final api = BlobApiService(
        MockClient.streaming(
          (_, _) async =>
              _streamed(409, [body], headers: {'upload-offset': '77'}),
        ),
      );
      await expectLater(
        api.patchChunk(
          baseUrl: _base,
          token: 't',
          uploadId: 'u',
          offset: 0,
          bytes: [1],
        ),
        throwsA(
          isA<BlobOffsetMismatch>().having((e) => e.serverOffset, 'offset', 77),
        ),
      );
    });

    test('errore download enorme: troncato, codice preservato', () async {
      final body = utf8.encode(
        '${jsonEncode({'error': 'n', 'code': 'blob_not_found'})}'
        '${' ' * (200 * 1024)}',
      );
      final api = BlobApiService(
        MockClient.streaming((_, _) async => _streamed(404, [body])),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'blob_not_found',
          ),
        ),
      );
    });
  });

  group('SEC-08 download: tetto assoluto e scadenze', () {
    BlobApiService limited(
      MockClient client, {
      int maxBytes = 10,
      Duration total = const Duration(seconds: 5),
      Duration idle = const Duration(seconds: 5),
    }) {
      return BlobApiService.withDownloadLimits(
        client: client,
        downloadMaxBytes: maxBytes,
        downloadTotalTimeout: total,
        downloadIdleTimeout: idle,
      );
    }

    test('Content-Length oltre il tetto: rifiuto prima dello stream', () async {
      final api = limited(
        MockClient.streaming(
          (_, _) async => _streamed(200, const [], contentLength: 11),
        ),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha),
        throwsA(
          isA<BlobApiException>()
              .having((e) => e.statusCode, 'status', 413)
              .having((e) => e.code, 'code', 'file_too_large'),
        ),
      );
    });

    test('stream oltre il tetto: interrotto con 413', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add([1, 2, 3, 4, 5, 6]);
      controller.add([7, 8, 9, 10, 11, 12]);
      final api = limited(
        MockClient.streaming(
          (_, _) async => http.StreamedResponse(controller.stream, 200),
        ),
      );
      final download = await api.download(
        baseUrl: _base,
        token: 't',
        sha256: _sha,
      );
      await expectLater(
        download.stream.toList(),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'file_too_large',
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('scadenza totale: gocciolamento interrotto', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add([1]);
      final api = limited(
        MockClient.streaming(
          (_, _) async => http.StreamedResponse(controller.stream, 200),
        ),
        total: const Duration(milliseconds: 60),
      );
      final download = await api.download(
        baseUrl: _base,
        token: 't',
        sha256: _sha,
      );
      await expectLater(
        download.stream.toList(),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('timeout di inattività: stream fermo interrotto', () async {
      final controller = StreamController<List<int>>();
      controller.add([1]);
      final api = limited(
        MockClient.streaming(
          (_, _) async => http.StreamedResponse(controller.stream, 200),
        ),
        idle: const Duration(milliseconds: 60),
      );
      final download = await api.download(
        baseUrl: _base,
        token: 't',
        sha256: _sha,
      );
      await expectLater(
        download.stream.toList(),
        throwsA(isA<TimeoutException>()),
      );
      await controller.close();
    });

    test('206 con Content-Range incoerente: rifiutato', () async {
      final api = limited(
        MockClient.streaming(
          (_, _) async => _streamed(
            206,
            [
              [6, 7, 8],
            ],
            headers: {'content-range': 'bytes 0-2/8'},
            contentLength: 3,
          ),
        ),
        maxBytes: 1024,
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha, rangeStart: 5),
        throwsA(
          isA<BlobApiException>().having((e) => e.statusCode, 'status', 206),
        ),
      );
    });

    test('206 coerente: byte consegnati come prima', () async {
      final api = limited(
        MockClient.streaming(
          (_, _) async => _streamed(
            206,
            [
              [6, 7, 8],
            ],
            headers: {'content-range': 'bytes 5-7/8'},
            contentLength: 3,
          ),
        ),
        maxBytes: 1024,
      );
      final download = await api.download(
        baseUrl: _base,
        token: 't',
        sha256: _sha,
        rangeStart: 5,
      );
      expect(download.isPartial, isTrue);
      expect(await download.stream.expand((c) => c).toList(), [6, 7, 8]);
    });
  });

  group('SEC-07 validazione parametri blob', () {
    test('parametri impossibili: nessuna richiesta parte', () async {
      var count = 0;
      final api = BlobApiService(
        MockClient((_) async {
          count++;
          return http.Response('{}', 200);
        }),
      );
      await expectLater(
        api.createUpload(baseUrl: _base, token: 't', sha256: 'xyz', size: 10),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'invalid_sha256',
          ),
        ),
      );
      await expectLater(
        api.createUpload(baseUrl: _base, token: 't', sha256: _sha, size: 0),
        throwsA(
          isA<BlobApiException>().having((e) => e.code, 'code', 'invalid_size'),
        ),
      );
      await expectLater(
        api.createUpload(
          baseUrl: _base,
          token: 't',
          sha256: _sha,
          size: blobAbsoluteMaxBytes + 1,
        ),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'file_too_large',
          ),
        ),
      );
      await expectLater(
        api.createUpload(
          baseUrl: _base,
          token: 't',
          sha256: _sha,
          size: 10,
          mime: 'image/svg+xml',
        ),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'unsupported_media_type',
          ),
        ),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: '../etc'),
        throwsA(isA<BlobApiException>()),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha, rangeStart: -1),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'invalid_range',
          ),
        ),
      );
      await expectLater(
        api.patchChunk(
          baseUrl: _base,
          token: 't',
          uploadId: 'u',
          offset: -1,
          bytes: [1],
        ),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'invalid_offset',
          ),
        ),
      );
      await expectLater(
        api.headUpload(baseUrl: _base, token: 't', uploadId: ''),
        throwsA(isA<BlobApiException>()),
      );
      await expectLater(
        api.getConfig(baseUrl: _base, token: ''),
        throwsA(isA<BlobApiException>()),
      );
      expect(count, 0);
    });

    test('BlobConfig: valori abnormi clampati, mime ripuliti', () {
      final cfg = BlobConfig.fromJson({
        'enabled': true,
        'max_file_bytes': 999999999999,
        'chunk_bytes': 999999999,
        'min_chunk_bytes': -5,
        'max_chunk_bytes': 999999999,
        'allowed_mime': ['IMAGE/PNG', 'non un mime', 42, 'application/pdf'],
        'upload_ttl_seconds': 999999999,
      });
      expect(cfg.maxFileBytes, blobAbsoluteMaxBytes);
      expect(cfg.chunkBytes, 16 * 1024 * 1024);
      expect(cfg.maxChunkBytes, 16 * 1024 * 1024);
      expect(cfg.allowedMime, ['image/png', 'application/pdf']);
      expect(cfg.uploadTtlSeconds, 30 * 86400);
    });

    test(
      'createUpload: offset oltre la dimensione è risposta invalida',
      () async {
        final api = BlobApiService(
          MockClient(
            (_) async => http.Response(
              jsonEncode({
                'status': 'resumed',
                'upload_id': 'u1',
                'offset': 999,
                'chunk_bytes': 1000,
              }),
              200,
            ),
          ),
        );
        await expectLater(
          api.createUpload(baseUrl: _base, token: 't', sha256: _sha, size: 10),
          throwsA(isA<BlobApiException>()),
        );
      },
    );

    test('patchChunk: offset che regredisce è risposta invalida', () async {
      final api = BlobApiService(
        MockClient(
          (_) async => http.Response('', 204, headers: {'upload-offset': '2'}),
        ),
      );
      await expectLater(
        api.patchChunk(
          baseUrl: _base,
          token: 't',
          uploadId: 'u',
          offset: 5,
          bytes: [1, 2, 3],
        ),
        throwsA(isA<BlobApiException>()),
      );
    });

    test('patchChunk: ack a progresso zero è risposta invalida (R-01)', () async {
      final api = BlobApiService(
        MockClient(
          (_) async => http.Response('', 204, headers: {'upload-offset': '5'}),
        ),
      );
      await expectLater(
        api.patchChunk(
          baseUrl: _base,
          token: 't',
          uploadId: 'u',
          offset: 5,
          bytes: [1, 2, 3],
        ),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'invalid_response',
          ),
        ),
      );
    });

    test('BlobConfig: frazionari sotto 1 = fallback, mime oltre le prime '
        '32 voci spazzatura non si perdono (R-16)', () {
      final cfg = BlobConfig.fromJson({
        'max_file_bytes': 0.5,
        'chunk_bytes': 0.5,
        'allowed_mime': [
          for (var i = 0; i < 40; i++) 'non un mime $i',
          'image/png',
        ],
      });
      expect(cfg.maxFileBytes, greaterThan(0));
      expect(cfg.chunkBytes, greaterThan(0));
      expect(cfg.allowedMime, ['image/png']);
    });

    test('createUpload: upload_id con spazi rifiutato subito (R-17)', () async {
      final api = BlobApiService(
        MockClient(
          (_) async => http.Response(
            jsonEncode({
              'status': 'created',
              'upload_id': 'id con spazi',
              'offset': 0,
              'chunk_bytes': 1000,
            }),
            201,
          ),
        ),
      );
      await expectLater(
        api.createUpload(baseUrl: _base, token: 't', sha256: _sha, size: 10),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'invalid_upload_id',
          ),
        ),
      );
    });

    test('304 non è un redirect rifiutato (R-14)', () async {
      final api = BlobApiService(
        MockClient.streaming((_, _) async => _streamed(304, const [])),
      );
      await expectLater(
        api.getConfig(baseUrl: _base, token: 't'),
        throwsA(
          isA<BlobApiException>()
              .having((e) => e.statusCode, 'status', 304)
              .having((e) => e.code, 'code', isNot('redirect_refused')),
        ),
      );
    });
  });

  group('R-05 corpo errore download e attesa header', () {
    test('corpo errore a gocciolamento: scadenza totale, annullato', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add([0x7B]); // '{' e poi silenzio lungo ma sotto idle
      final api = BlobApiService.withDownloadLimits(
        client: MockClient.streaming(
          (_, _) async => http.StreamedResponse(controller.stream, 404),
        ),
        downloadMaxBytes: 1024,
        downloadTotalTimeout: const Duration(seconds: 5),
        downloadIdleTimeout: const Duration(seconds: 5),
        errorBodyTimeout: const Duration(milliseconds: 60),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha),
        throwsA(isA<TimeoutException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('header tardivi oltre la scadenza: corpo annullato (race R-05)',
        () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      controller.add([1, 2, 3]);
      final api = BlobApiService.withDownloadLimits(
        client: MockClient.streaming((_, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          return http.StreamedResponse(controller.stream, 200);
        }),
        downloadMaxBytes: 1024,
        downloadTotalTimeout: const Duration(seconds: 5),
        downloadIdleTimeout: const Duration(milliseconds: 50),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha),
        throwsA(isA<TimeoutException>()),
      );
      // Gli header arrivano dopo la scadenza: il corpo va annullato.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(cancelled, isTrue);
      await controller.close();
    });

    test('corpo errore enorme con JSON grande: codice dal prefisso (R-15)',
        () async {
      // Padding DENTRO la stringa error: il troncamento a 64 KiB cade a
      // metà JSON, ma il codice (prima del padding) resta leggibile.
      final body = utf8.encode(
        '{"code":"blob_not_found","error":"${'x' * (200 * 1024)}"}',
      );
      final api = BlobApiService(
        MockClient.streaming((_, _) async => _streamed(404, [body])),
      );
      await expectLater(
        api.download(baseUrl: _base, token: 't', sha256: _sha),
        throwsA(
          isA<BlobApiException>().having(
            (e) => e.code,
            'code',
            'blob_not_found',
          ),
        ),
      );
    });
  });
}
