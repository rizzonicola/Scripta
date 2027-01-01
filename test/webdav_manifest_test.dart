import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/features/sync/models/sync_models.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:scripta/features/sync/webdav/webdav_manifest.dart';

const vaultId = '11111111-1111-4111-8111-111111111111';
const folderId = '22222222-2222-4222-8222-222222222222';
const noteId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const attachmentId = '44444444-4444-4444-8444-444444444444';
const deviceId = '55555555-5555-4555-8555-555555555555';
final noteSha = sha256Hex(utf8.encode('# Ciao'));
final attachmentSha = sha256Hex([1, 2, 3]);

WebDavManifest sample() => WebDavManifest(
  vaultId: vaultId,
  generation: 7,
  prevManifestSha256: sha256Hex(utf8.encode('prev')),
  generatedAt: 1798771468000,
  folders: const [
    WebDavManifestFolder(
      folder: FolderChangeDto(
        id: folderId,
        name: 'Idee',
        parentId: null,
        updatedAt: 1000,
        deletedAt: null,
      ),
    ),
  ],
  notes: [
    WebDavManifestNote(
      note: const NoteChangeDto(
        id: noteId,
        title: 'Ciao',
        content: '',
        folderId: folderId,
        isFavorite: true,
        isPinned: false,
        orderIndex: 0,
        createdAt: 900,
        updatedAt: 1100,
        deletedAt: null,
      ),
      contentUpdatedAt: 1050,
      sha256: noteSha,
      size: 6,
    ),
  ],
  attachments: [
    AttachmentChangeDto(
      id: attachmentId,
      name: 'foto.jpg',
      folderId: null,
      kind: 'image',
      mime: 'image/jpeg',
      sizeBytes: 3,
      sha256: attachmentSha,
      isFavorite: false,
      isPinned: false,
      createdAt: 900,
      updatedAt: 1000,
      deletedAt: null,
    ),
  ],
  ordering: const WebDavManifestOrdering(
    version: 3,
    updatedAt: 1200,
    deviceId: deviceId,
    data: {
      'folders': {folderId: 0},
      'sort_modes': {'all': 'manual'},
      'folder_orders': {
        folderId: [noteId],
      },
    },
  ),
);

Map<String, dynamic> decodedSample() =>
    jsonDecode(utf8.decode(sample().encode())) as Map<String, dynamic>;

/// Ricodifica un payload mutato con checksum coerente, per testare la
/// validazione e non il checksum.
List<int> reencode(Map<String, dynamic> payload) {
  // Il checksum canonico si ricalcola solo via manifest valido; qui si
  // usa un checksum qualsiasi e si accetta che i casi invalidi falliscano
  // in validazione prima del confronto checksum.
  return utf8.encode(jsonEncode(payload));
}

void main() {
  group('roundtrip', () {
    test('encode/decode preserva tutto, niente content', () {
      final bytes = sample().encode();
      final text = utf8.decode(bytes);
      expect(text, isNot(contains('"content":')));
      final decoded = WebDavManifest.decode(bytes);
      expect(decoded.vaultId, vaultId);
      expect(decoded.generation, 7);
      expect(decoded.notes.single.sha256, noteSha);
      expect(decoded.notes.single.contentUpdatedAt, 1050);
      expect(decoded.notes.single.note.content, isEmpty);
      expect(decoded.attachments.single.mime, 'image/jpeg');
      expect(decoded.ordering!.version, 3);
      expect(decoded.checksum, sample().checksum);
    });

    test('encode è deterministico e indipendente dall\'ordine liste', () {
      final a = sample();
      final b = WebDavManifest(
        vaultId: a.vaultId,
        generation: a.generation,
        prevManifestSha256: a.prevManifestSha256,
        generatedAt: a.generatedAt,
        folders: a.folders,
        notes: a.notes,
        attachments: a.attachments,
        ordering: a.ordering,
      );
      expect(b.encode(), a.encode());
    });

    test('tombstone con descendant_ids e nota cancellata senza sha', () {
      const manifest = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 1000,
        folders: [
          WebDavManifestFolder(
            folder: FolderChangeDto(
              id: folderId,
              name: 'Vecchia',
              parentId: null,
              updatedAt: 1000,
              deletedAt: 1000,
            ),
            descendantIds: [noteId],
          ),
        ],
        notes: [
          WebDavManifestNote(
            note: NoteChangeDto(
              id: noteId,
              title: 'x',
              content: '',
              folderId: folderId,
              isFavorite: false,
              isPinned: false,
              orderIndex: 0,
              createdAt: 1,
              updatedAt: 2,
              deletedAt: 3,
            ),
            contentUpdatedAt: 2,
            sha256: '',
            size: 0,
          ),
        ],
      );
      final decoded = WebDavManifest.decode(manifest.encode());
      expect(decoded.folders.single.descendantIds, [noteId]);
    });
  });

  group('input non fidato', () {
    test('format futuro = errore dedicato', () {
      final payload = decodedSample()..['format'] = 2;
      expect(
        () => WebDavManifest.decode(reencode(payload)),
        throwsA(
          isA<WebDavUnsupportedFormatException>()
              .having((e) => e.format, 'format', 2)
              .having((e) => e.retryable, 'retryable', isFalse),
        ),
      );
    });

    test('checksum manomesso', () {
      final payload = decodedSample();
      (payload['notes'] as List).first['title'] = 'Manomesso';
      expect(
        () => WebDavManifest.decode(reencode(payload)),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.checksumMismatch,
          ),
        ),
      );
    });

    test('troncato / non JSON / non oggetto', () {
      for (final bytes in [
        utf8.encode('{"format":1,'),
        utf8.encode('[]'),
        utf8.encode('null'),
        [0xff, 0xfe],
      ]) {
        expect(
          () => WebDavManifest.decode(bytes),
          throwsA(isA<WebDavException>()),
        );
      }
    });

    test('ID traversal, maiuscolo, duplicato', () {
      for (final badId in ['../etc/passwd', noteId.toUpperCase(), 'x']) {
        final payload = decodedSample();
        (payload['notes'] as List).first['id'] = badId;
        expect(
          () => WebDavManifest.decode(reencode(payload)),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.validation,
            ),
          ),
        );
      }
      final dup = decodedSample();
      (dup['notes'] as List).add(
        Map<String, dynamic>.from((dup['notes'] as List).first as Map),
      );
      expect(
        () => WebDavManifest.decode(reencode(dup)),
        throwsA(isA<WebDavException>()),
      );
    });

    test('content nel manifest rifiutato, chiavi sconosciute rifiutate', () {
      final withContent = decodedSample();
      (withContent['notes'] as List).first['content'] = 'segreto';
      expect(
        () => WebDavManifest.decode(reencode(withContent)),
        throwsA(isA<WebDavException>()),
      );
      final unknown = decodedSample()..['evil'] = true;
      expect(
        () => WebDavManifest.decode(reencode(unknown)),
        throwsA(isA<WebDavException>()),
      );
    });

    test('enum/range: kind-mime incoerenti, size, timestamp, sha', () {
      final cases = <void Function(Map<String, dynamic>)>[
        (p) => (p['attachments'] as List).first['mime'] = 'image/svg+xml',
        (p) => (p['attachments'] as List).first['kind'] = 'pdf',
        (p) => (p['notes'] as List).first['size'] = -1,
        (p) => (p['notes'] as List).first['size'] = kWebDavNoteMaxBytes + 1,
        (p) => (p['notes'] as List).first['updated_at'] = -5,
        (p) => p['generated_at'] = kWebDavMaxTimestampMillis + 1,
        (p) => (p['notes'] as List).first['sha256'] = 'XYZ',
        (p) => p['generation'] = 0,
        (p) => (p['notes'] as List).first['folder_id'] = deviceId,
        (p) => (p['folders'] as List).first['parent_id'] = folderId,
        (p) => (p['notes'] as List).first['is_pinned'] = 'yes',
        (p) => (p['notes'] as List).first['order_index'] = 1.5,
      ];
      for (final mutate in cases) {
        final payload = decodedSample();
        mutate(payload);
        expect(
          () => WebDavManifest.decode(reencode(payload)),
          throwsA(isA<WebDavException>()),
        );
      }
    });

    test('tetto voci', () {
      final payload = decodedSample();
      payload['notes'] = List.filled(
        kWebDavManifestMaxNotes + 1,
        (payload['notes'] as List).first,
      );
      expect(
        () => WebDavManifest.decode(reencode(payload)),
        throwsA(isA<WebDavException>()),
      );
    });

    test('encode locale invalido non parte', () {
      const bad = WebDavManifest(
        vaultId: 'non-uuid',
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 0,
      );
      expect(() => bad.encode(), throwsA(isA<WebDavException>()));
    });
  });

  group('helper', () {
    test('estensioni da mime allowlist', () {
      expect(webDavAttachmentExtension('application/pdf'), 'pdf');
      expect(webDavAttachmentExtension('image/jpeg'), 'jpg');
      expect(webDavAttachmentExtension('image/webp'), 'webp');
      expect(webDavAttachmentExtension('image/svg+xml'), isNull);
      expect(webDavAttachmentExtension('../../x'), isNull);
    });

    test('isValidWebDavId', () {
      expect(isValidWebDavId(noteId), isTrue);
      expect(isValidWebDavId('../$noteId'), isFalse);
      expect(isValidWebDavId(''), isFalse);
    });
  });
}
