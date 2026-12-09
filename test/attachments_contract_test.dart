// Fixture di contratto `attachments-v1` (§2.2, §3, §4): decodifica STRICT nei
// DTO dell'app. Se un lato cambia un campo, questi test falliscono.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:scripta/features/attachments/services/blob_api_service.dart';
import 'package:scripta/features/sync/models/sync_models.dart';

String _text(String name) => File('test/fixtures/contract/$name').readAsStringSync();

Map<String, dynamic> _json(String name) =>
    json.decode(_text(name)) as Map<String, dynamic>;

const _base = 'https://notes.example.com';

void main() {
  test('sync_request_attachments: i DTO riproducono la richiesta campo per campo', () {
    final fixture = _json('sync_request_attachments.json');
    final attachments = (fixture['attachments'] as List)
        .map((e) => AttachmentChangeDto.fromJson(e as Map<String, dynamic>))
        .toList();
    final rebuilt = SyncRequest(
      lastSyncedAt: fixture['last_synced_at'] as int,
      folders: const [],
      notes: const [],
      attachments: attachments,
    ).toJson();
    expect(json.decode(json.encode(rebuilt)), fixture);
  });

  test('sync_response_attachments_200: parsing completo della risposta', () {
    final r = SyncResponse.fromJson(_json('sync_response_attachments_200.json'));
    expect(r.caps?.has('attachments'), isTrue);
    final a = r.attachments!.single;
    expect(a.id, 'a-9');
    expect(a.kind, 'image');
    expect(a.mime, 'image/webp');
    expect(a.sizeBytes, 1024);
    expect(a.sha256, '1' * 64);
    expect(a.deletedAt, isNull);
  });

  test('blob_config_200: BlobConfig legge tutti i campi del contratto', () async {
    final api = BlobApiService(
      MockClient((_) async => http.Response(_text('blob_config_200.json'), 200)),
    );
    final cfg = await api.getConfig(baseUrl: _base, token: 't');
    expect(cfg.enabled, isTrue);
    expect(cfg.maxFileBytes, 104857600);
    expect(cfg.chunkBytes, 4194304);
    expect(cfg.minChunkBytes, 262144);
    expect(cfg.maxChunkBytes, 16777216);
    expect(cfg.uploadTtlSeconds, 86400);
    expect(cfg.allowedMime, contains('image/gif'));
  });

  test('blob_upload_created_201: sessione creata', () async {
    final api = BlobApiService(
      MockClient((_) async => http.Response(_text('blob_upload_created_201.json'), 201)),
    );
    final s = await api.createUpload(
      baseUrl: _base, token: 't', sha256: 'a' * 64, size: 10,
    );
    expect(s.status, BlobUploadStatus.created);
    expect(s.uploadId, '0123456789abcdef0123456789abcdef');
    expect(s.offset, 0);
    expect(s.chunkBytes, 4194304);
  });

  test('blob_upload_complete_200: l\'ultimo PATCH risulta completo', () async {
    final api = BlobApiService(
      MockClient((_) async => http.Response(_text('blob_upload_complete_200.json'), 200)),
    );
    final r = await api.patchChunk(
      baseUrl: _base, token: 't', uploadId: 'u', offset: 0, bytes: [1, 2, 3],
    );
    expect(r.complete, isTrue);
  });
}
