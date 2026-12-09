import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/features/attachments/models/attachment_model.dart';
import 'package:scripta/features/sync/models/sync_models.dart';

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

  test('timestamp fuori scala viene limitato, non blocca il parsing', () {
    final dto = AttachmentChangeDto.fromJson({
      'id': 'a1',
      'name': 'x',
      'kind': 'pdf',
      'mime': 'application/pdf',
      'size_bytes': 1,
      'sha256': 'ff',
      'created_at': 9223372036854775807,
      'updated_at': 9223372036854775807,
      'deleted_at': 9223372036854775807,
    });
    const maxMillis = 8640000000000000;
    expect(dto.createdAt, maxMillis);
    expect(dto.updatedAt, maxMillis);
    expect(dto.deletedAt, maxMillis);
  });

  test('AttachmentModel.fromRow limita timestamp fuori scala', () {
    final model = AttachmentModel.fromRow(const AttachmentRow(
      id: 'a1',
      name: 'x',
      folderId: null,
      kind: 'pdf',
      mime: 'application/pdf',
      sizeBytes: 1,
      sha256: 'ff',
      isFavorite: false,
      isPinned: false,
      createdAt: 9223372036854775807,
      updatedAt: 9223372036854775807,
      deletedAt: 9223372036854775807,
      uploadState: 0,
    ))!;
    const maxMillis = 8640000000000000;
    expect(model.createdAt.millisecondsSinceEpoch, maxMillis);
    expect(model.updatedAt.millisecondsSinceEpoch, maxMillis);
    expect(model.deletedAt!.millisecondsSinceEpoch, maxMillis);
  });
}
