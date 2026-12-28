import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';

const String _base = 'https://notes.example.com';
final String _sha = 'a' * 64;

http.Response _json(int status, Object body, {Map<String, String>? headers}) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json', ...?headers},
    );

void main() {
  test('getConfig: legge i campi e ripiega sui default', () async {
    final api = BlobApiService(
      MockClient((req) async {
        expect(req.url.path, '/api/v1/blobs/config');
        expect(req.headers['Authorization'], 'Bearer tok');
        return _json(200, {'enabled': true, 'max_file_bytes': 1234});
      }),
    );
    final cfg = await api.getConfig(baseUrl: _base, token: 'tok');
    expect(cfg.maxFileBytes, 1234);
    expect(cfg.chunkBytes, 4 * 1024 * 1024);
    expect(cfg.enabled, isTrue);
  });

  test('getConfig: 404 attachments_disabled', () async {
    final api = BlobApiService(
      MockClient(
        (_) async =>
            _json(404, {'error': 'off', 'code': 'attachments_disabled'}),
      ),
    );
    await expectLater(
      api.getConfig(baseUrl: _base, token: 't'),
      throwsA(
        isA<BlobApiException>().having(
          (e) => e.code,
          'code',
          'attachments_disabled',
        ),
      ),
    );
  });

  test('createUpload: exists / created / resumed', () async {
    var n = 0;
    final api = BlobApiService(
      MockClient((req) async {
        expect(req.method, 'POST');
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect(body['sha256'], _sha);
        expect(body['size'], 1000);
        n++;
        if (n == 1) return _json(200, {'status': 'exists'});
        if (n == 2) {
          return _json(201, {
            'status': 'created',
            'upload_id': 'u1',
            'offset': 0,
            'chunk_bytes': 1000,
          });
        }
        return _json(200, {
          'status': 'resumed',
          'upload_id': 'u1',
          'offset': 500,
          'chunk_bytes': 1000,
        });
      }),
    );
    final a = await api.createUpload(
      baseUrl: _base,
      token: 't',
      sha256: _sha,
      size: 1000,
    );
    expect(a.status, BlobUploadStatus.exists);
    final b = await api.createUpload(
      baseUrl: _base,
      token: 't',
      sha256: _sha,
      size: 1000,
    );
    expect(b.status, BlobUploadStatus.created);
    expect(b.uploadId, 'u1');
    expect(b.chunkBytes, 1000);
    final c = await api.createUpload(
      baseUrl: _base,
      token: 't',
      sha256: _sha,
      size: 1000,
    );
    expect(c.status, BlobUploadStatus.resumed);
    expect(c.offset, 500);
  });

  test('createUpload: quota esaurita e file troppo grande', () async {
    var n = 0;
    final api = BlobApiService(
      MockClient((_) async {
        n++;
        return n == 1
            ? _json(409, {'error': 'q', 'code': 'quota_exceeded'})
            : _json(413, {'error': 'big', 'code': 'file_too_large'});
      }),
    );
    await expectLater(
      api.createUpload(baseUrl: _base, token: 't', sha256: _sha, size: 1),
      throwsA(
        isA<BlobApiException>().having((e) => e.code, 'code', 'quota_exceeded'),
      ),
    );
    await expectLater(
      api.createUpload(baseUrl: _base, token: 't', sha256: _sha, size: 1),
      throwsA(
        isA<BlobApiException>().having((e) => e.statusCode, 'status', 413),
      ),
    );
  });

  test('headUpload legge Upload-Offset; 404 => upload_not_found', () async {
    var n = 0;
    final api = BlobApiService(
      MockClient((req) async {
        expect(req.method, 'HEAD');
        expect(req.url.queryParameters['id'], 'u1');
        n++;
        if (n == 1) {
          return http.Response('', 200, headers: {'upload-offset': '42'});
        }
        return http.Response('', 404);
      }),
    );
    expect(
      await api.headUpload(baseUrl: _base, token: 't', uploadId: 'u1'),
      42,
    );
    await expectLater(
      api.headUpload(baseUrl: _base, token: 't', uploadId: 'u1'),
      throwsA(
        isA<BlobApiException>().having(
          (e) => e.code,
          'code',
          'upload_not_found',
        ),
      ),
    );
  });

  test('patchChunk: 204, 200 complete e header corretti', () async {
    var n = 0;
    final api = BlobApiService(
      MockClient((req) async {
        expect(req.method, 'PATCH');
        expect(req.headers['Upload-Offset'], n == 0 ? '0' : '3');
        expect(req.headers['Content-Type'], 'application/offset+octet-stream');
        expect(req.bodyBytes.length, 3);
        n++;
        if (n == 1) {
          return http.Response('', 204, headers: {'upload-offset': '3'});
        }
        return _json(200, {'status': 'complete'});
      }),
    );
    final a = await api.patchChunk(
      baseUrl: _base,
      token: 't',
      uploadId: 'u1',
      offset: 0,
      bytes: Uint8List.fromList([1, 2, 3]),
    );
    expect(a.complete, isFalse);
    expect(a.newOffset, 3);
    final b = await api.patchChunk(
      baseUrl: _base,
      token: 't',
      uploadId: 'u1',
      offset: 3,
      bytes: [4, 5, 6],
    );
    expect(b.complete, isTrue);
  });

  test('patchChunk: 409 offset_mismatch espone l\'offset del server', () async {
    final api = BlobApiService(
      MockClient(
        (_) async => _json(
          409,
          {'error': 'x', 'code': 'offset_mismatch'},
          headers: {'upload-offset': '77'},
        ),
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

  test('patchChunk: 429 con Retry-After', () async {
    final api = BlobApiService(
      MockClient(
        (_) async => _json(
          429,
          {'error': 'slow', 'code': 'rate_limited'},
          headers: {'retry-after': '7'},
        ),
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
        isA<BlobApiException>().having(
          (e) => e.retryAfter,
          'retryAfter',
          const Duration(seconds: 7),
        ),
      ),
    );
  });

  test('download: Range e flusso di byte', () async {
    final api = BlobApiService(
      MockClient.streaming((req, _) async {
        expect(req.url.path, '/api/v1/blobs/download');
        expect(req.url.queryParameters['sha256'], _sha);
        expect(req.headers['Range'], 'bytes=5-');
        return http.StreamedResponse(
          Stream.value([6, 7, 8]),
          206,
          contentLength: 3,
          headers: {'content-range': 'bytes 5-7/8'},
        );
      }),
    );
    final d = await api.download(
      baseUrl: _base,
      token: 't',
      sha256: _sha,
      rangeStart: 5,
    );
    expect(d.isPartial, isTrue);
    final bytes = <int>[];
    await for (final c in d.stream) {
      bytes.addAll(c);
    }
    expect(bytes, [6, 7, 8]);
  });

  test('download: 404 blob_not_found', () async {
    final api = BlobApiService(
      MockClient.streaming((req, _) async {
        final body = utf8.encode(
          jsonEncode({'error': 'n', 'code': 'blob_not_found'}),
        );
        return http.StreamedResponse(Stream.value(body), 404);
      }),
    );
    await expectLater(
      api.download(baseUrl: _base, token: 't', sha256: _sha),
      throwsA(
        isA<BlobApiException>().having((e) => e.code, 'code', 'blob_not_found'),
      ),
    );
  });

  test('http in chiaro verso host non loopback è rifiutato', () async {
    final api = BlobApiService(MockClient((_) async => _json(200, {})));
    await expectLater(
      api.getConfig(baseUrl: 'http://notes.example.com', token: 't'),
      throwsA(isA<BlobApiException>()),
    );
  });
}
