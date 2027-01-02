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
/// validazione e non il checksum (che ora viene verificato prima).
List<int> reencode(Map<String, dynamic> payload) {
  final copy = Map<String, dynamic>.of(payload)..remove('checksum');
  // Le liste nel payload canonico sono ordinate per id e i
  // descendant_ids ordinati: replica minima per i casi di test.
  for (final key in ['folders', 'notes', 'attachments']) {
    final list = copy[key];
    if (list is List) {
      list.sort(
        (a, b) => '${(a as Map)['id']}'.compareTo('${(b as Map)['id']}'),
      );
    }
  }
  payload['checksum'] = sha256Hex(utf8.encode(canonicalJson(copy)));
  return utf8.encode(jsonEncode(payload));
}

String canonicalJson(Object? value) => switch (value) {
  null => 'null',
  bool b => b ? 'true' : 'false',
  int i => '$i',
  String s => jsonEncode(s),
  List list => '[${list.map(canonicalJson).join(',')}]',
  Map map => () {
    final keys = map.keys.map((k) => k as String).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(map[k])}').join(',')}}';
  }(),
  _ => jsonEncode(value),
};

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
        () => WebDavManifest.decode(utf8.encode(jsonEncode(payload))),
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

  group('review P1/P2', () {
    test('catena cartelle 10k: validazione lineare con budget', () {
      String id(int i) =>
          '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';
      final manifest = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 1000,
        folders: [
          for (var i = 0; i < 10000; i++)
            WebDavManifestFolder(
              folder: FolderChangeDto(
                id: id(i),
                name: 'f$i',
                parentId: i == 0 ? null : id(i - 1),
                updatedAt: 1,
                deletedAt: null,
              ),
            ),
        ],
      );
      final watch = Stopwatch()..start();
      final decoded = WebDavManifest.decode(manifest.encode());
      watch.stop();
      expect(decoded.folders, hasLength(10000));
      // O(n^2) su 10k catena costerebbe secondi; budget largo ma
      // discriminante.
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('ciclo cartelle rifiutato', () {
      final payload = decodedSample();
      (payload['folders'] as List).add({
        'id': deviceId,
        'name': 'B',
        'parent_id': folderId,
        'updated_at': 1,
        'deleted_at': null,
      });
      (payload['folders'] as List).first['parent_id'] = deviceId;
      expect(
        () => WebDavManifest.decode(reencode(payload)),
        throwsA(isA<WebDavException>()),
      );
    });

    test('JSON annidato profondo: validation, non StackOverflow', () {
      final deep =
          '{"format":1,"ordering":{"data":${'{"a":' * 200}1${'}' * 200}}}';
      expect(
        () => WebDavManifest.decode(utf8.encode(deep)),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.validation,
          ),
        ),
      );
      // Encode con ordering annidato localmente.
      Object nested = 1;
      for (var i = 0; i < 100; i++) {
        nested = {'a': nested};
      }
      final manifest = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 0,
        ordering: WebDavManifestOrdering(
          version: 1,
          updatedAt: 0,
          deviceId: deviceId,
          data: {'folders': nested as Map<String, dynamic>},
        ),
      );
      expect(() => manifest.encode(), throwsA(isA<WebDavException>()));
    });

    test('format futuro con chiavi nuove = unsupportedFormat', () {
      final payload = decodedSample()
        ..['format'] = 99
        ..['campo_futuro'] = {'x': 1};
      expect(
        () => WebDavManifest.decode(utf8.encode(jsonEncode(payload))),
        throwsA(isA<WebDavUnsupportedFormatException>()),
      );
    });

    test('chiavi JSON duplicate rifiutate', () {
      final text = utf8.decode(sample().encode());
      final dup = text.replaceFirst(
        '"generation":7',
        '"generation":7,"generation":7',
      );
      expect(dup, isNot(text));
      expect(
        () => WebDavManifest.decode(utf8.encode(dup)),
        throwsA(isA<WebDavException>()),
      );
    });

    test('unicità ID globale, descendant noti, deleted>=created, catena', () {
      final cases = <void Function(Map<String, dynamic>)>[
        // nota con id uguale a cartella
        (p) => (p['notes'] as List).first['id'] = folderId,
        // descendant sconosciuto
        (p) {
          final f = (p['folders'] as List).first;
          f['deleted_at'] = 2000;
          f['descendant_ids'] = [deviceId];
        },
        // descendant = sé stessa
        (p) {
          final f = (p['folders'] as List).first;
          f['deleted_at'] = 2000;
          f['descendant_ids'] = [folderId];
        },
        // descendant = vaultId: il vault non è una vittima
        (p) {
          final f = (p['folders'] as List).first;
          f['deleted_at'] = 2000;
          f['descendant_ids'] = [vaultId];
        },
        (p) => (p['notes'] as List).first['deleted_at'] = 1,
        (p) => p['generation'] = 1, // prev presente con generation 1
        (p) => p['prev_manifest_sha256'] = null, // generation 7 senza prev
        // ordering: id duplicato in folder_orders
        (p) => ((p['ordering'] as Map)['data'] as Map)['folder_orders'] = {
          folderId: [noteId, noteId],
        },
        // ordering: chiave folders non UUID
        (p) => ((p['ordering'] as Map)['data'] as Map)['folders'] = {
          'non-uuid': 0,
        },
        // nome allegato con slash / bidi
        (p) => (p['attachments'] as List).first['name'] = 'a/b.jpg',
        (p) => (p['attachments'] as List).first['name'] = 'foto\u202egpj.jpg',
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

    test('encode oltre tetto 32MiB rifiutato', () {
      final title = 'x' * 10000;
      String id(int i) =>
          '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';
      final manifest = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 0,
        notes: [
          for (var i = 0; i < 3500; i++)
            WebDavManifestNote(
              note: NoteChangeDto(
                id: id(i),
                title: title,
                content: '',
                folderId: null,
                isFavorite: false,
                isPinned: false,
                orderIndex: 0,
                createdAt: 0,
                updatedAt: 0,
                deletedAt: null,
              ),
              contentUpdatedAt: 0,
              sha256: noteSha,
              size: 1,
            ),
        ],
      );
      expect(() => manifest.encode(), throwsA(isA<WebDavException>()));
    });
  });

  group('review della review', () {
    test('format futuro riconoscibile: 2.0, stringa, oltre int64', () {
      for (final text in [
        '{"format":2.0}',
        '{"format":"2"}',
        '{"format":"2.0"}',
        '{"format":2e0}',
      ]) {
        expect(
          () => WebDavManifest.decode(utf8.encode(text)),
          throwsA(
            isA<WebDavUnsupportedFormatException>().having(
              (e) => e.format,
              'format',
              2,
            ),
          ),
          reason: text,
        );
      }
      // Oltre int64: jsonDecode lo rende double, format saturato.
      expect(
        () => WebDavManifest.decode(
          utf8.encode('{"format":99999999999999999999999}'),
        ),
        throwsA(
          isA<WebDavUnsupportedFormatException>().having(
            (e) => e.format,
            'format',
            9223372036854775807,
          ),
        ),
      );
      expect(
        () => WebDavManifest.decode(
          utf8.encode('{"format":"99999999999999999999999"}'),
        ),
        throwsA(isA<WebDavUnsupportedFormatException>()),
      );
    });

    test('format futuro con nesting profondo o troncato', () {
      final deep = '${'{"a":' * 200}1${'}' * 200}';
      for (final text in [
        '{"format":2,"x":$deep}',
        '{"x":$deep,"format":3}',
        '{"format":2,', // troncato dopo il format
        '{"format":2,"format":2}', // duplicato: ambiguo, non riconosciuto
      ]) {
        final matcher = text.contains('"format":2,"format"')
            ? throwsA(
                isA<WebDavException>().having(
                  (e) => e.kind,
                  'kind',
                  WebDavErrorKind.validation,
                ),
              )
            : throwsA(isA<WebDavUnsupportedFormatException>());
        expect(
          () => WebDavManifest.decode(utf8.encode(text)),
          matcher,
          reason: text.length < 30 ? text : text.substring(0, 30),
        );
      }
      // Format corrente con nesting profondo: resta validation.
      expect(
        () => WebDavManifest.decode(utf8.encode('{"format":1,"x":$deep}')),
        throwsA(
          isA<WebDavException>().having(
            (e) => e.kind,
            'kind',
            WebDavErrorKind.validation,
          ),
        ),
      );
    });

    test('format 1 in forma sbagliata o non integrale = validation', () {
      for (final text in [
        '{"format":1.0}',
        '{"format":"1"}',
        '{"format":2.5}',
        '{"format":0}',
        '{"format":-2}',
        '{"format":true}',
      ]) {
        expect(
          () => WebDavManifest.decode(utf8.encode(text)),
          throwsA(
            isA<WebDavException>().having(
              (e) => e.kind,
              'kind',
              WebDavErrorKind.validation,
            ),
          ),
          reason: text,
        );
      }
    });

    String id(int i) =>
        '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';

    WebDavManifest withTitles(int count, String title) => WebDavManifest(
      vaultId: vaultId,
      generation: 1,
      prevManifestSha256: null,
      generatedAt: 0,
      notes: [
        for (var i = 0; i < count; i++)
          WebDavManifestNote(
            note: NoteChangeDto(
              id: id(i),
              title: title,
              content: '',
              folderId: null,
              isFavorite: false,
              isPinned: false,
              orderIndex: 0,
              createdAt: 0,
              updatedAt: 0,
              deletedAt: null,
            ),
            contentUpdatedAt: 0,
            sha256: noteSha,
            size: 1,
          ),
      ],
    );

    test('cap encode preventivo: titolo condiviso 50k x 10k rifiutato', () {
      // 500M di JSON logico da una sola stringa condivisa: la stima
      // sulle lunghezze rifiuta senza materializzare il canonical.
      final manifest = withTitles(50000, 'x' * 10000);
      expect(() => manifest.encode(), throwsA(isA<WebDavException>()));
      expect(() => manifest.checksum, throwsA(isA<WebDavException>()));
    });

    test('cap encode: multibyte oltre tetto, ASCII entro tetto ok', () {
      // 2000 x 10000 '€' = 20M code unit ma 60M byte UTF-8: rifiutato
      // dalla stima esatta in zona grigia, prima del canonical.
      expect(
        () => withTitles(2000, '€' * 10000).encode(),
        throwsA(isA<WebDavException>()),
      );
      // 1500 x 10000 ASCII = ~15MB veri, sotto il tetto: nessun falso
      // rifiuto dalla stima per eccesso.
      final bytes = withTitles(1500, 'x' * 10000).encode();
      expect(bytes.length, lessThan(kWebDavManifestMaxBytes));
      expect(WebDavManifest.decode(bytes).notes, hasLength(1500));
    });

    test('ordering DAG condiviso e ciclo: tetto nodi espansi', () {
      // Ramificazione 20, profondità 9, nodi distinti 10: espanso
      // sarebbe 20^9. Il tetto nodi deve fermarlo subito.
      Map<String, dynamic> node = {'x': 1};
      for (var i = 0; i < 9; i++) {
        node = {for (var j = 0; j < 20; j++) 'k$j': node};
      }
      final dag = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 0,
        ordering: WebDavManifestOrdering(
          version: 1,
          updatedAt: 0,
          deviceId: deviceId,
          data: {'folders': node},
        ),
      );
      expect(() => dag.encode(), throwsA(isA<WebDavException>()));

      final cyclic = <String, dynamic>{};
      cyclic['folders'] = cyclic;
      final cycle = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 0,
        ordering: WebDavManifestOrdering(
          version: 1,
          updatedAt: 0,
          deviceId: deviceId,
          data: cyclic,
        ),
      );
      expect(() => cycle.encode(), throwsA(isA<WebDavException>()));
    });

    test('ordering oltre tetti strutturali rifiutato', () {
      final manifest = WebDavManifest(
        vaultId: vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: 0,
        ordering: WebDavManifestOrdering(
          version: 1,
          updatedAt: 0,
          deviceId: deviceId,
          data: {
            'folders': {for (var i = 0; i < 20000; i++) id(i): 0},
          },
        ),
      );
      expect(() => manifest.encode(), throwsA(isA<WebDavException>()));
    });
  });
}
