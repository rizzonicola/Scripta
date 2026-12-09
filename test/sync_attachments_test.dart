import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/sync/models/sync_models.dart';

AttachmentChangeDto _dto() => const AttachmentChangeDto(
  id: 'a1',
  name: 'Doc.pdf',
  folderId: null,
  kind: 'pdf',
  mime: 'application/pdf',
  sizeBytes: 123,
  sha256: 'abc',
  isFavorite: true,
  isPinned: false,
  createdAt: 1000,
  updatedAt: 2000,
  deletedAt: null,
);

void main() {
  test('SyncRequest senza allegati NON serializza la chiave (compatibilità)', () {
    const req = SyncRequest(lastSyncedAt: 0, folders: [], notes: []);
    expect(req.toJson().containsKey('attachments'), isFalse);
  });

  test('SyncRequest con lista vuota serializza attachments: []', () {
    const req = SyncRequest(lastSyncedAt: 0, folders: [], notes: [], attachments: []);
    final json = req.toJson();
    expect(json.containsKey('attachments'), isTrue);
    expect(json['attachments'], isEmpty);
  });

  test('il DTO viaggia con i nomi di campo del contratto, senza byte del file', () {
    final req = SyncRequest(
      lastSyncedAt: 5,
      folders: const [],
      notes: const [],
      attachments: [_dto()],
    );
    final att = (jsonDecode(jsonEncode(req.toJson()))['attachments'] as List).single
        as Map<String, dynamic>;
    expect(att.keys.toSet(), {
      'id', 'name', 'folder_id', 'kind', 'mime', 'size_bytes', 'sha256',
      'is_favorite', 'is_pinned', 'created_at', 'updated_at', 'deleted_at',
    });
    expect(att['size_bytes'], 123);
    expect(att['is_favorite'], true);
    expect(att['folder_id'], isNull);
  });

  test('SyncResponse: chiave assente => null (non lista vuota)', () {
    final r = SyncResponse.fromJson({'server_time': 10});
    expect(r.attachments, isNull);
  });

  test('SyncResponse: lista vuota resta lista vuota', () {
    final r = SyncResponse.fromJson({'server_time': 10, 'attachments': []});
    expect(r.attachments, isEmpty);
  });

  test('SyncResponse: parsing tollerante di campi mancanti e sconosciuti', () {
    final r = SyncResponse.fromJson({
      'server_time': 10,
      'attachments': [
        {
          'id': 'a1',
          'name': 'x',
          'kind': 'pdf',
          'mime': 'application/pdf',
          'size_bytes': 5,
          'sha256': 'ff',
          'updated_at': 700,
          'campo_futuro': {'x': 1},
        },
      ],
    });
    final a = r.attachments!.single;
    expect(a.createdAt, 700); // ripiego su updated_at
    expect(a.isFavorite, isFalse);
    expect(a.deletedAt, isNull);
    expect(a.folderId, isNull);
  });
}
