import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/webdav/webdav_attachment_adapter.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:scripta/features/sync/webdav/webdav_manifest.dart';
import 'package:scripta/features/sync/webdav/webdav_runner.dart';
import 'package:scripta/features/sync/webdav/webdav_state_store.dart';

import 'support/fake_webdav_server.dart';

const baseSegments = ['remote.php', 'dav', 'files', 'user', 'Scripta'];
const baseUrl = 'https://cloud.example.com/remote.php/dav/files/user/Scripta';
const credentials = StoredWebDavCredentials(
  url: baseUrl,
  username: 'user',
  appPassword: 'app-password',
  folder: 'Scripta',
);

String uuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

NoteRow note(
  int id, {
  String title = 'Nota',
  String content = 'contenuto',
  String? folderId,
  int createdAt = 1000,
  int updatedAt = 2000,
  int? deletedAt,
}) => NoteRow(
  id: uuid(id),
  title: title,
  content: content,
  folderId: folderId,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: createdAt,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

FolderRow folder(
  int id, {
  String name = 'Cartella',
  String? parentId,
  int updatedAt = 2000,
  int? deletedAt,
}) => FolderRow(
  id: uuid(id),
  name: name,
  parentId: parentId,
  isExpanded: true,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

Uint8List pdfBytes([int extra = 0]) => Uint8List.fromList([
  ...'%PDF-1.4\n'.codeUnits,
  ...List<int>.filled(extra, 0x20),
  ...'%%EOF'.codeUnits,
]);

/// Un dispositivo: DB e store allegati propri. Il DB è un singleton
/// globale, quindi i dispositivi si attivano a turno (i giri sono
/// sequenziali, come nella realtà offline/online).
class Device {
  Device(this.name, this.root);

  final String name;
  final Directory root;
  int now = 100000;

  String get dbPath => p.join(root.path, '$name.db');
  AttachmentStore get store => AttachmentStore(
    rootProvider: () async => Directory(p.join(root.path, '$name-store')),
  );

  Future<T> on<T>(Future<T> Function() body) async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = dbPath;
    return body();
  }

  Future<WebDavRoundResult> sync(
    FakeWebDavServer server, {
    Future<bool?> Function(dynamic guard)? confirmMass,
    Future<void> Function(String step)? faultHook,
    bool allowVaultAdoption = false,
    bool Function()? isCurrent,
    bool syncOrdering = true,
    Map<String, dynamic>? orderingData,
  }) {
    return on(() async {
      now += 1000;
      final client = WebDavClient(
        baseUrl: baseUrl,
        username: 'user',
        password: 'app-password',
        httpClient: server.client,
      );
      try {
        final runner = WebDavSyncRunner(
          client: client,
          credentials: credentials,
          attachmentStore: store,
          hooks: WebDavRoundHooks(
            confirmMassDeletion: confirmMass == null
                ? null
                : (guard) => confirmMass(guard),
            exportOrdering: () async =>
                orderingData ??
                {
                  'folders': <String, int>{},
                  'sort_modes': <String, String>{},
                  'folder_orders': <String, List<String>>{},
                },
            applyOrdering: (_) async => false,
            syncOrdering: syncOrdering,
            deviceId: uuid(900),
            nowMillis: () => now,
            faultHook: faultHook,
            isCurrent: isCurrent,
          ),
        );
        return await runner.run(allowVaultAdoption: allowVaultAdoption);
      } finally {
        client.close();
      }
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late Device a;
  late Device b;
  late FakeWebDavServer server;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    tmp = await Directory.systemTemp.createTemp('scripta_webdav_it_');
    a = Device('a', tmp);
    b = Device('b', tmp);
    server = FakeWebDavServer(
      quotaUsedBytes: 100,
      quotaAvailableBytes: 1000000,
    );
    server.seedCollection(baseSegments);
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('primo sync: carica, secondo dispositivo scarica, poi no-op', () async {
    await a.on(() async {
      await FoldersDao().upsert(folder(1));
      await NotesDao().upsert(note(2, folderId: uuid(1), content: 'ciao'));
    });
    final first = await a.sync(server);
    expect(first.uploaded, 1);
    expect(server.exists([...baseSegments, 'manifest.json']), isTrue);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'ciao',
    );

    final downloaded = await b.sync(server);
    expect(downloaded.downloaded, 1);
    await b.on(() async {
      final notes = await NotesDao().getActive();
      expect(notes.single.content, 'ciao');
      expect(notes.single.folderId, uuid(1));
      expect(await NotesDao().dirtyIds(), isEmpty);
    });

    server.requests.clear();
    final noop = await b.sync(server);
    expect(noop.noOp, isTrue);
    expect(noop.uploaded, 0);
    // No-op vero: GET manifest condizionale + 2 PROPFIND file, basta.
    expect(server.requests, hasLength(3));
    expect(server.requests.map((r) => r.method), [
      'GET',
      'PROPFIND',
      'PROPFIND',
    ]);
  });

  test('getetag senza virgolette (WsgiDAV): secondo sync con scrittura '
      'manifest condizionata riesce, poi no-op', () async {
    // Regressione E2E reale: header ETag virgolettato, getetag
    // PROPFIND nudo. Senza normalizzazione il primo sync passava e
    // dal secondo la scrittura atomica del manifest falliva 412
    // retryable per sempre.
    server = FakeWebDavServer(unquotedPropfindETags: true);
    server.seedCollection(baseSegments);
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    final first = await a.sync(server);
    expect(first.uploaded, 1);

    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    final second = await a.sync(server);
    expect(second.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v2',
    );

    final downloaded = await b.sync(server);
    expect(downloaded.downloaded, 1);
    final noop = await b.sync(server);
    expect(noop.noOp, isTrue);
  });

  test(
    'conflitto entrambi i lati: vince il più recente, copia preservata',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'base')));
      await a.sync(server);
      await b.sync(server);

      await a.on(
        () =>
            NotesDao().upsert(note(2, content: 'versione A', updatedAt: 5000)),
      );
      await b.on(
        () =>
            NotesDao().upsert(note(2, content: 'versione B', updatedAt: 6000)),
      );
      await a.sync(server);
      final result = await b.sync(server);
      expect(result.conflictCopyIds, hasLength(1));
      await b.on(() async {
        final notes = await NotesDao().getActive();
        final contents = notes.map((n) => n.content).toSet();
        expect(contents, containsAll(['versione B', 'versione A']));
        final copy = notes.firstWhere((n) => n.content == 'versione A');
        expect(copy.title, contains('conflitto'));
        expect(await NotesDao().dirtyIds(), contains(copy.id));
      });
      // La copia parte al giro dopo e arriva sull'altro dispositivo.
      await b.sync(server);
      await a.sync(server);
      await a.on(() async {
        final contents = (await NotesDao().getActive())
            .map((n) => n.content)
            .toSet();
        expect(contents, containsAll(['versione B', 'versione A']));
      });
    },
  );

  test(
    'cascata: discendente noto cancellato, nota nuova salvata in radice',
    () async {
      await a.on(() async {
        await FoldersDao().upsert(folder(1));
        await NotesDao().upsert(note(2, folderId: uuid(1)));
      });
      await a.sync(server);
      await b.sync(server);

      // B crea una nota nella cartella mentre A la cancella (cascata).
      await b.on(
        () => NotesDao().upsert(
          note(3, title: 'Nuova', folderId: uuid(1), updatedAt: 7000),
        ),
      );
      await a.on(() async {
        await NotesDao().upsert(
          note(2, folderId: uuid(1), updatedAt: 8000, deletedAt: 8000),
        );
        await FoldersDao().upsert(folder(1, updatedAt: 8000, deletedAt: 8000));
      });
      await a.sync(server);
      await b.sync(server);
      await b.on(() async {
        final notes = await NotesDao().getActive();
        expect(notes.map((n) => n.id), [uuid(3)]);
        expect(notes.single.folderId, isNull);
        expect(await FoldersDao().getActive(), isEmpty);
      });
    },
  );

  test(
    'cancellazione di massa: blocco senza conferma, poi applicata',
    () async {
      await a.on(() async {
        for (var i = 0; i < 12; i++) {
          await NotesDao().upsert(note(100 + i, title: 'N$i'));
        }
      });
      await a.sync(server);
      await b.sync(server);
      await a.on(() async {
        for (var i = 0; i < 12; i++) {
          await NotesDao().upsert(
            note(100 + i, title: 'N$i', updatedAt: 9000, deletedAt: 9000),
          );
        }
      });
      await a.sync(server);

      await expectLater(
        b.sync(server, confirmMass: (_) async => false),
        throwsA(isA<WebDavMassDeletionBlocked>()),
      );
      await b.on(() async {
        expect(await NotesDao().getActive(), hasLength(12));
      });
      await b.sync(server, confirmMass: (_) async => true);
      await b.on(() async {
        expect(await NotesDao().getActive(), isEmpty);
      });
    },
  );

  test('manifest assente con file presenti: stop, dati intatti', () async {
    server.seedFile([
      ...baseSegments,
      'notes',
      '${uuid(2)}.md',
    ], utf8.encode('orfano'));
    await a.on(() => NotesDao().upsert(note(3, content: 'locale')));
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.manifestMissingWithFiles,
        ),
      ),
    );
    await a.on(() async {
      expect((await NotesDao().getActive()).single.content, 'locale');
    });
  });

  test('ripresa primo sync: blob estraneo stessa size rifiutato', () async {
    final local = pdfBytes(4000);
    final foreign = pdfBytes(4000)..[100] = 0x21;
    expect(foreign.length, local.length);
    expect(foreign, isNot(local));
    await a.on(() async {
      await a.store.ingestStream(
        source: Stream.value(local),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(
        AttachmentRow(
          id: uuid(7),
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: local.length,
          sha256: sha256.convert(local).toString(),
          isFavorite: false,
          isPinned: false,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
          uploadState: 1,
        ),
      );
    });
    server.seedFile(
      [...baseSegments, 'attachments', '${uuid(7)}.pdf'],
      foreign,
    );
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.manifestMissingWithFiles,
        ),
      ),
    );
    expect(server.exists([...baseSegments, 'manifest.json']), isFalse);
    expect(
      server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
      foreign,
    );
  });

  test('ripresa primo sync: nota estranea rifiutata', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'locale')));
    server.seedFile([
      ...baseSegments,
      'notes',
      '${uuid(2)}.md',
    ], utf8.encode('estraneo'));
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.manifestMissingWithFiles,
        ),
      ),
    );
    expect(server.exists([...baseSegments, 'manifest.json']), isFalse);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'estraneo',
    );
  });

  test('mutazione dopo la verifica esterna, prima del refresh: 412, '
      'byte mai verificati non sovrascritti', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'base')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(
        note(2, content: 'locale nuovo', updatedAt: 1800000000000),
      ),
    );
    // Edit esterno presente al listing: verrà verificato nel pre-pass.
    server.seedFile([
      ...baseSegments,
      'notes',
      '${uuid(2)}.md',
    ], utf8.encode('esterno uno!'));
    var mutated = false;
    server.intercept = (request) {
      if (!mutated &&
          request.method == 'GET' &&
          request.url.path.endsWith('/notes/${uuid(2)}.md')) {
        mutated = true;
        // Il GET di verifica legge 'esterno uno!' (risposta qui
        // sotto), ma sul server atterra subito un secondo edit mai
        // verificato, stessa dimensione. Il vecchio refresh con stat
        // fresco lo adottava come pianificato e l'upload locale lo
        // sovrascriveva; ora il fingerprint è fissato alla verifica
        // e la divergenza abortisce 412.
        server.seedFile([
          ...baseSegments,
          'notes',
          '${uuid(2)}.md',
        ], utf8.encode('esterno due!'));
        return http.Response.bytes(
          utf8.encode('esterno uno!'),
          200,
          headers: {'etag': '"verificato-1"'},
        );
      }
      return null;
    };
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.preconditionFailed,
        ),
      ),
    );
    expect(mutated, isTrue);
    server.intercept = null;
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'esterno due!',
    );
    // Giro di recupero: verifica il secondo edit, copia di conflitto,
    // locale (più recente) vince senza perdere l'esterno.
    final result = await a.sync(server);
    expect(result.conflictCopyIds, hasLength(1));
    await a.on(() async {
      final contents = (await NotesDao().getActive())
          .map((n) => n.content)
          .toSet();
      expect(contents, containsAll(['locale nuovo', 'esterno due!']));
    });
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'locale nuovo',
    );
  });

  test('manifest corrotto: fallback prev valido', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server);
    // Principale troncato: il prev (v1) è la base di recupero, il file
    // .md più nuovo (v2) viene verificato e adottato come esterno.
    server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('{rotto'));
    await b.sync(server);
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'v2');
    });
    // Manifest principale riscritto valido.
    final manifest = utf8.decode(
      server.fileBytes([...baseSegments, 'manifest.json'])!,
    );
    expect(manifest, contains('"generation"'));
  });

  test('vault mismatch: stop senza adozione confermata', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'vault uno')));
    await a.sync(server);
    await b.sync(server);

    final other = FakeWebDavServer();
    other.seedCollection(baseSegments);
    final c = Device('c', tmp);
    await c.on(() => NotesDao().upsert(note(5, content: 'vault due')));
    await c.sync(other);

    await expectLater(
      b.sync(other),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.vaultMismatch,
        ),
      ),
    );
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'vault uno');
    });
  });

  test(
    'interruzione dopo upload e dopo manifest: il giro dopo ripara',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'durevole')));
      var crashed = false;
      await expectLater(
        a.sync(
          server,
          faultHook: (step) async {
            if (step == 'afterUploads' && !crashed) {
              crashed = true;
              throw StateError('crash simulato');
            }
          },
        ),
        throwsStateError,
      );
      await a.sync(server);
      await b.sync(server);
      await b.on(() async {
        expect((await NotesDao().getActive()).single.content, 'durevole');
      });

      await a.on(
        () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 9000)),
      );
      crashed = false;
      await expectLater(
        a.sync(
          server,
          faultHook: (step) async {
            if (step == 'afterManifestWrite' && !crashed) {
              crashed = true;
              throw StateError('crash simulato');
            }
          },
        ),
        throwsStateError,
      );
      await a.sync(server);
      await b.sync(server);
      await b.on(() async {
        final notes = await NotesDao().getActive();
        expect(notes, hasLength(1));
        expect(notes.single.content, 'v2');
      });
    },
  );

  test(
    'modifica esterna a .md: adottata, con edit locale copia conflitto',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'base')));
      await a.sync(server);
      await b.sync(server);

      server.seedFile([
        ...baseSegments,
        'notes',
        '${uuid(2)}.md',
      ], utf8.encode('edit esterno'));
      await b.sync(server);
      await b.on(() async {
        expect((await NotesDao().getActive()).single.content, 'edit esterno');
      });

      await b.on(
        () => NotesDao().upsert(
          note(2, content: 'edit locale', updatedAt: 20000),
        ),
      );
      server.seedFile([
        ...baseSegments,
        'notes',
        '${uuid(2)}.md',
      ], utf8.encode('altro esterno'));
      await b.sync(server);
      await b.on(() async {
        final contents = (await NotesDao().getActive())
            .map((n) => n.content)
            .toSet();
        expect(contents, containsAll(['edit locale', 'altro esterno']));
      });
    },
  );

  test(
    'file esterno con BOM UTF-8: adottato senza BOM, impronta '
    'persistita sul testo decodificato, poi normalizzato',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'base')));
      await a.sync(server);
      await b.sync(server);

      // Editor esterno (es. Blocco Note): BOM EF BB BF + testo. Il
      // decode rimuove il BOM, quindi l'hash dei byte grezzi NON è
      // l'impronta del contenuto salvato e non va seminato come tale.
      final bomBytes = [0xEF, 0xBB, 0xBF, ...utf8.encode('edit esterno')];
      server.seedFile([...baseSegments, 'notes', '${uuid(2)}.md'], bomBytes);
      await b.sync(server);
      await b.on(() async {
        final row = (await NotesDao().getActive()).single;
        expect(row.content, 'edit esterno');
        final fingerprint = computeNoteContentFingerprint('edit esterno');
        expect(row.contentHash, fingerprint.hash);
        expect(row.contentBytes, fingerprint.bytes);
        expect(row.contentHash, isNot(sha256.convert(bomBytes).toString()));
        // Dirty: manifest/file restano col BOM, il giro dopo deve
        // normalizzarli invece di cadere nel no-op.
        expect(await NotesDao().dirtyIds(), {uuid(2)});
      });

      // Giro successivo: la divergenza impronta locale/manifest
      // (hash grezzo col BOM) si risolve caricando il testo
      // normalizzato, senza copia di conflitto; poi è un no-op.
      await b.sync(server);
      expect(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md']),
        utf8.encode('edit esterno'),
      );
      final manifest = WebDavManifest.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      final entry = manifest.notes.singleWhere((n) => n.note.id == uuid(2));
      expect(
        entry.sha256,
        computeNoteContentFingerprint('edit esterno').hash,
      );
      expect(entry.size, utf8.encode('edit esterno').length);
      await b.on(() async {
        expect(await NotesDao().getActive(), hasLength(1));
        expect(await NotesDao().dirtyIds(), isEmpty);
      });
      final noop = await b.sync(server);
      expect(noop.noOp, isTrue);
    },
  );

  test(
    'allegato: metadati solo a blob caricato, placeholder e download',
    () async {
      final bytes = pdfBytes(2000);
      final sha = sha256.convert(bytes).toString();
      await a.on(() async {
        await a.store.ingestStream(
          source: Stream.value(bytes),
          fileName: 'doc.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(
          AttachmentRow(
            id: uuid(7),
            name: 'doc.pdf',
            folderId: null,
            kind: 'pdf',
            mime: 'application/pdf',
            sizeBytes: bytes.length,
            sha256: sha,
            isFavorite: false,
            isPinned: false,
            createdAt: 1000,
            updatedAt: 2000,
            deletedAt: null,
            uploadState: 1,
          ),
        );
        await NotesDao().upsert(note(2, content: 'con allegato'));
      });
      final result = await a.sync(server);
      expect(result.pendingAttachmentIds, isEmpty);
      expect(
        server.exists([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
        isTrue,
      );

      await b.sync(server);
      await b.on(() async {
        final rows = await AttachmentsDao().getAllActive();
        expect(rows.single.sha256, sha);
        expect(await b.store.exists(sha), isFalse); // placeholder
        final client = WebDavClient(
          baseUrl: baseUrl,
          username: 'user',
          password: 'app-password',
          httpClient: server.client,
        );
        try {
          final adapter = WebDavAttachmentAdapter(
            client: client,
            store: b.store,
          );
          await adapter.download(rows.single);
        } finally {
          client.close();
        }
        expect(await b.store.exists(sha), isTrue);
        expect(await b.store.length(sha), bytes.length);
      });
    },
  );

  test(
    'allegato troppo grande: pending per-file, note e manifest avanti',
    () async {
      final bytes = pdfBytes(5000);
      final sha = sha256.convert(bytes).toString();
      var rejectAttachments = true;
      var attachmentPuts = 0;
      // 413 solo sugli upload allegati.
      server.intercept = (request) {
        if (request.method == 'PUT' &&
            request.url.path.contains('/attachments/')) {
          attachmentPuts++;
          if (rejectAttachments) return http.Response('', 413);
        }
        return null;
      };
      await a.on(() async {
        await a.store.ingestStream(
          source: Stream.value(bytes),
          fileName: 'grande.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(
          AttachmentRow(
            id: uuid(7),
            name: 'grande.pdf',
            folderId: null,
            kind: 'pdf',
            mime: 'application/pdf',
            sizeBytes: bytes.length,
            sha256: sha,
            isFavorite: false,
            isPinned: false,
            createdAt: 1000,
            updatedAt: 2000,
            deletedAt: null,
            uploadState: 1,
          ),
        );
        await NotesDao().upsert(note(2, content: 'nota ok'));
      });
      final result = await a.sync(server);
      expect(result.pendingAttachmentIds, contains(uuid(7)));
      // Esclusione persistente nei replan: un solo tentativo di upload.
      expect(attachmentPuts, 1);
      final manifestText = utf8.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      expect(manifestText, isNot(contains(uuid(7))));
      expect(manifestText, contains(uuid(2)));

      // Giro successivo senza retry manuale: upload_state 2 escluso
      // dal piano, nessun nuovo PUT, pending dichiarato.
      final again = await a.sync(server);
      expect(again.pendingAttachmentIds, contains(uuid(7)));
      expect(attachmentPuts, 1);

      rejectAttachments = false;
      await a.on(() => AttachmentsDao().markUploadPending(uuid(7)));
      final retry = await a.sync(server);
      expect(retry.pendingAttachmentIds, isEmpty);
      expect(
        utf8.decode(server.fileBytes([...baseSegments, 'manifest.json'])!),
        contains(uuid(7)),
      );
    },
  );

  test('orfano sconosciuto vecchio: segnalato, mai cancellato', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'nota')));
    await a.sync(server);
    server.seedFile([
      ...baseSegments,
      'notes',
      'sconosciuto.md',
    ], utf8.encode('non di Scripta'));
    // Oltre la grazia orfani noti (30 giorni dal mtime del fake).
    a.now = DateTime.utc(2027, 3, 1).millisecondsSinceEpoch;
    final result = await a.sync(server);
    expect(server.exists([...baseSegments, 'notes', 'sconosciuto.md']), isTrue);
    expect(result.orphanFilesReported, greaterThanOrEqualTo(1));
  });

  test(
    'apply stale: edit locale durante il giro non viene sovrascritto',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);
      await b.sync(server);
      await a.on(
        () => NotesDao().upsert(note(2, content: 'v2 remota', updatedAt: 5000)),
      );
      await a.sync(server);

      await b.sync(
        server,
        faultHook: (step) async {
          if (step == 'afterDownloads') {
            await NotesDao().upsert(
              note(2, content: 'edit durante il giro', updatedAt: 999999),
            );
          }
        },
      );
      await b.on(() async {
        final rows = await NotesDao().getActive();
        expect(rows.single.content, 'edit durante il giro');
        expect(await NotesDao().dirtyIds(), contains(uuid(2)));
      });
      // Giro di recupero: l'edit locale parte e arriva ad A.
      await b.sync(server);
      await a.sync(server);
      await a.on(() async {
        final contents = (await NotesDao().getActive())
            .map((n) => n.content)
            .toSet();
        expect(contents, contains('edit durante il giro'));
      });
    },
  );

  test('switch durante il giro: cancellato prima di apply/manifest', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await b.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server);
    final manifestBefore = server.fileBytes([...baseSegments, 'manifest.json']);

    var current = true;
    await expectLater(
      b.sync(
        server,
        isCurrent: () => current,
        faultHook: (step) async {
          if (step == 'afterDownloads') current = false;
        },
      ),
      throwsA(isA<WebDavRoundCancelled>()),
    );
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'v1');
    });
    expect(
      server.fileBytes([...baseSegments, 'manifest.json']),
      manifestBefore,
    );
  });

  test('recovery prev di un peer: catena accettata dagli altri', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await b.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server);
    await b.sync(server); // B ha visto generation 2 (prev = gen 1)

    server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('{rotto'));
    await a.sync(server); // A recupera da prev e riscrive il main
    final result = await b.sync(server); // prev = gen1, non il main visto
    expect(result.noOp, isFalse);
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'v2');
    });
  });

  test(
    'prev peer indietro: recovery + seconda scrittura, terzo converge',
    () async {
      final c = Device('c', tmp);
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server); // gen 1
      await b.sync(server);
      await c.sync(server);
      await a.on(
        () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
      );
      await a.sync(server); // gen 2, prev = gen 1
      await c.sync(server); // C ha visto gen 2 (prev = gen 1)
      // B è rimasto a gen 1: è il peer indietro.

      server.seedFile([
        ...baseSegments,
        'manifest.json',
      ], utf8.encode('{rotto'));
      await b.sync(server); // B recupera da prev e riscrive (gen 2')
      await a.sync(server); // A accetta il recovery e scrive ancora (gen 3)
      // C ha visto solo gen 2 originale: gen 3 ha prev = recovery,
      // riconoscibile solo verificando la catena sul prev file.
      final result = await c.sync(server);
      expect(result.noOp, isFalse);
      await c.on(() async {
        expect((await NotesDao().getActive()).single.content, 'v2');
      });
      // Convergenza stabile: giro successivo senza errori.
      await c.sync(server);
      await a.sync(server);
      await b.sync(server);
    },
  );

  test('recovery pari generazione con clock indietro converge', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await b.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server);
    await b.sync(server); // B ha visto gen 2 con generatedAt alto

    server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('{rotto'));
    a.now = 1000; // orologio di A indietro rispetto al main visto da B
    await a.sync(server); // recovery: stessa generazione, generatedAt basso
    final result = await b.sync(server);
    expect(result.noOp, isFalse);
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'v2');
    });
  });

  test(
    'fork gen 2 da gen 1 riscritto rifiutato (prevHash null normale)',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server); // gen 1
      await b.sync(server); // B ha visto gen 1, prevHash null
      final seen = WebDavManifest.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      // Fork: gen 1 riscritto (stesso vault/contenuto, altro hash) e
      // gen 2 costruito su quello, prev file coerente col fork.
      final forkGen1 = WebDavManifest(
        vaultId: seen.vaultId,
        generation: 1,
        prevManifestSha256: null,
        generatedAt: seen.generatedAt + 999999,
        folders: seen.folders,
        notes: seen.notes,
        attachments: seen.attachments,
        ordering: seen.ordering,
      );
      final forkGen1Bytes = forkGen1.encode();
      final forkGen2 = WebDavManifest(
        vaultId: seen.vaultId,
        generation: 2,
        prevManifestSha256: sha256Hex(forkGen1Bytes),
        generatedAt: seen.generatedAt + 1000000,
        folders: seen.folders,
        notes: seen.notes,
        attachments: seen.attachments,
        ordering: seen.ordering,
      );
      server.seedFile([...baseSegments, 'manifest.prev.json'], forkGen1Bytes);
      server.seedFile([...baseSegments, 'manifest.json'], forkGen2.encode());
      // Fork = blocco di integrità con recupero esplicito, non un
      // checksum generico senza via d'uscita.
      await expectLater(
        b.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.remoteStateRegressed,
          ),
        ),
      );
    },
  );

  test('recovery legittimo da prev gen 1 accettato', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server); // gen 1
    await b.sync(server); // B ha visto gen 1
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server); // gen 2, prev = gen 1; B non l'ha visto
    server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('{rotto'));
    // B recupera il prev gen 1 (quello visto): non è una regressione
    // né un fork, il giro converge riscrivendo il main.
    final result = await b.sync(server);
    expect(result.manifestGeneration, greaterThanOrEqualTo(1));
    await b.on(() async {
      // Il file nota sul server è già v2: verifica external lo adotta.
      expect((await NotesDao().getActive()).single.content, 'v2');
    });
    final rewritten = WebDavManifest.decode(
      server.fileBytes([...baseSegments, 'manifest.json'])!,
    );
    expect(rewritten.vaultId, isNotEmpty);
  });

  test('prev fallback 503: errore vero, non mascherato', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server);
    server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('{rotto'));
    server.intercept = (request) =>
        request.url.path.endsWith('/manifest.prev.json')
        ? http.Response('', 503)
        : null;
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.serverError,
        ),
      ),
    );
    server.intercept = null;
  });

  test('catena prev con 401: auth non mascherata da checksum', () async {
    final c = Device('c', tmp);
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await b.sync(server);
    await c.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server);
    await c.sync(server);
    server.seedFile([...baseSegments, 'manifest.json'], utf8.encode('{rotto'));
    await b.sync(server); // recovery gen 2'
    await a.sync(server); // gen 3, prev = recovery
    server.intercept = (request) =>
        request.method == 'GET' &&
            request.url.path.endsWith('/manifest.prev.json')
        ? http.Response('', 401)
        : null;
    await expectLater(
      c.sync(server),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.authentication,
        ),
      ),
    );
    server.intercept = null;
  });

  test('ordering prima pubblicazione: niente no-op eterno', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    // Primo sync con ordering disattivato: manifest senza ordering.
    await a.sync(server, syncOrdering: false);
    await b.sync(server, syncOrdering: false);
    final ordering = {
      'folders': <String, int>{},
      'sort_modes': <String, String>{},
      'folder_orders': <String, List<String>>{
        'root': [uuid(2)],
      },
    };
    // Ordering attivato dopo: base assente = prima pubblicazione,
    // il giro non deve chiudersi in no-op.
    final result = await b.sync(server, orderingData: ordering);
    expect(result.noOp, isFalse);
    final manifest = WebDavManifest.decode(
      server.fileBytes([...baseSegments, 'manifest.json'])!,
    );
    expect(manifest.ordering, isNotNull);
    // E il giro dopo torna no-op.
    final noop = await b.sync(server, orderingData: ordering);
    expect(noop.noOp, isTrue);
  });

  test('no-op: backfill prevHash per stato vecchio', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server); // gen 2
    await b.sync(server);
    // Simula stato vecchio senza prevHash.
    await b.on(() async {
      final store = WebDavStateStore.forCredentials(credentials);
      final state = await store.load();
      expect(state.manifestPrevHash, isNotNull);
      state.manifestPrevHash = null;
      await store.save(state);
    });
    final noop = await b.sync(server);
    expect(noop.noOp, isTrue);
    await b.on(() async {
      final state = await WebDavStateStore.forCredentials(credentials).load();
      expect(state.manifestPrevHash, isNotNull);
      expect(state.manifestGeneration, 2);
    });
  });

  test(
    'checkCurrent prima di PUT prev/manifest: switch a rilettura ferma tutto',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);
      await b.sync(server);
      await a.on(
        () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
      );
      await a.sync(server);
      final manifestBefore = server.fileBytes([
        ...baseSegments,
        'manifest.json',
      ]);
      final prevBefore = server.fileBytes([
        ...baseSegments,
        'manifest.prev.json',
      ]);

      // B deve scrivere (nota locale nuova): lo switch scatta alla
      // rilettura del manifest prima della scrittura.
      await b.on(() => NotesDao().upsert(note(3, content: 'locale B')));
      var current = true;
      var manifestGets = 0;
      server.intercept = (request) {
        if (request.method == 'GET' &&
            request.url.path.endsWith('/manifest.json')) {
          manifestGets++;
          if (manifestGets >= 2) current = false;
        }
        return null;
      };
      await expectLater(
        b.sync(server, isCurrent: () => current),
        throwsA(isA<WebDavRoundCancelled>()),
      );
      server.intercept = null;
      expect(
        server.fileBytes([...baseSegments, 'manifest.json']),
        manifestBefore,
      );
      expect(
        server.fileBytes([...baseSegments, 'manifest.prev.json']),
        prevBefore,
      );
    },
  );

  test('race upload nota: destinazione mutata dopo il piano, MOVE abortito '
      '412 e replan con copia external', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(
        note(2, content: 'locale nuovo', updatedAt: 1800000000000),
      ),
    );
    var mutated = false;
    server.intercept = (request) {
      if (!mutated &&
          request.method == 'PUT' &&
          request.url.path.contains('/notes/') &&
          request.url.path.contains('.scripta-tmp-')) {
        mutated = true;
        // Edit esterno arrivato DOPO il piano, prima del MOVE.
        server.seedFile([
          ...baseSegments,
          'notes',
          '${uuid(2)}.md',
        ], utf8.encode('esterno dopo il piano'));
      }
      return null;
    };
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.preconditionFailed,
        ),
      ),
    );
    server.intercept = null;
    // Nessuna sovrascrittura: sul server resta l'esterno.
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'esterno dopo il piano',
    );
    // Replan: verifica esterna, copia dell'esterno, locale vince.
    final result = await a.sync(server);
    expect(result.conflictCopyIds, hasLength(1));
    await a.on(() async {
      final contents = (await NotesDao().getActive())
          .map((n) => n.content)
          .toSet();
      expect(contents, containsAll(['locale nuovo', 'esterno dopo il piano']));
    });
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'locale nuovo',
    );
  });

  test('race upload allegato: 412 abortisce il giro (non esclusione su '
      'piano stantio), replan con copia external', () async {
    final v1 = pdfBytes(100);
    final v2 = pdfBytes(200);
    final external = pdfBytes(300);
    AttachmentRow att(List<int> bytes, int updatedAt) => AttachmentRow(
      id: uuid(7),
      name: 'doc.pdf',
      folderId: null,
      kind: 'pdf',
      mime: 'application/pdf',
      sizeBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      isFavorite: false,
      isPinned: false,
      createdAt: 1000,
      updatedAt: updatedAt,
      deletedAt: null,
      uploadState: 1,
    );
    await a.on(() async {
      await a.store.ingestStream(
        source: Stream.value(v1),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(att(v1, 2000));
    });
    await a.sync(server);
    await a.on(() async {
      await a.store.ingestStream(
        source: Stream.value(v2),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(att(v2, 1800000000000));
    });
    var mutated = false;
    server.intercept = (request) {
      if (!mutated &&
          request.method == 'PUT' &&
          request.url.path.contains('/attachments/') &&
          request.url.path.contains('.scripta-tmp-')) {
        mutated = true;
        server.seedFile([
          ...baseSegments,
          'attachments',
          '${uuid(7)}.pdf',
        ], external);
      }
      return null;
    };
    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavException>().having(
          (e) => e.kind,
          'kind',
          WebDavErrorKind.preconditionFailed,
        ),
      ),
    );
    server.intercept = null;
    expect(
      server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
      external,
    );
    final result = await a.sync(server);
    expect(result.pendingAttachmentIds, isEmpty);
    await a.on(() async {
      final shas = (await AttachmentsDao().getAllActive())
          .map((r) => r.sha256)
          .toSet();
      expect(
        shas,
        containsAll([
          sha256.convert(v2).toString(),
          sha256.convert(external).toString(),
        ]),
      );
    });
    expect(
      server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
      v2,
    );
  });

  test('switch durante upload nota/allegato: MOVE non atterra', () async {
    final bytes = pdfBytes(100);
    await a.on(() async {
      await NotesDao().upsert(note(2, content: 'v1'));
      await a.store.ingestStream(
        source: Stream.value(bytes),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(
        AttachmentRow(
          id: uuid(7),
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: bytes.length,
          sha256: sha256.convert(bytes).toString(),
          isFavorite: false,
          isPinned: false,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
          uploadState: 1,
        ),
      );
    });
    await a.sync(server);
    final v2 = pdfBytes(200);
    await a.on(() async {
      await NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000));
      await a.store.ingestStream(
        source: Stream.value(v2),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(
        AttachmentRow(
          id: uuid(7),
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: v2.length,
          sha256: sha256.convert(v2).toString(),
          isFavorite: false,
          isPinned: false,
          createdAt: 1000,
          updatedAt: 5000,
          deletedAt: null,
          uploadState: 1,
        ),
      );
    });
    var current = true;
    server.intercept = (request) {
      // Switch appena parte un upload temporaneo (allegato o nota).
      if (request.method == 'PUT' &&
          request.url.path.contains('.scripta-tmp-')) {
        current = false;
      }
      return null;
    };
    await expectLater(
      a.sync(server, isCurrent: () => current),
      throwsA(isA<WebDavRoundCancelled>()),
    );
    server.intercept = null;
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v1',
    );
    expect(
      server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
      bytes,
    );
    expect(
      server.allPaths.where((path) => path.contains('.scripta-tmp-')),
      isEmpty,
    );
  });

  test('fingerprint da ETag MOVE: listing divergente a pari dimensione '
      'non viene adottato, giro dopo verifica external', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1!!')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2!!', updatedAt: 5000)),
    );
    var manifestMoved = false;
    var mutated = false;
    server.intercept = (request) {
      if (request.method == 'MOVE' &&
          (request.headers['destination'] ?? '').endsWith('/manifest.json')) {
        manifestMoved = true;
      }
      if (manifestMoved &&
          !mutated &&
          request.method == 'PROPFIND' &&
          request.url.path.contains('/notes')) {
        mutated = true;
        // Sostituzione estranea tra MOVE nota e rilevazione
        // fingerprint (stat mirato per pochi path): stessa
        // dimensione, byte diversi.
        server.seedFile([
          ...baseSegments,
          'notes',
          '${uuid(2)}.md',
        ], utf8.encode('evil'));
      }
      return null;
    };
    await a.sync(server);
    server.intercept = null;
    expect(mutated, isTrue);
    // Giro dopo: fingerprint base = ETag del MOVE (nostri byte),
    // quindi la divergenza scatta e l'esterno viene verificato e
    // applicato, non ignorato come no-op cieco.
    final result = await a.sync(server);
    expect(result.noOp, isFalse);
    await a.on(() async {
      expect((await NotesDao().getActive()).single.content, 'evil');
    });
  });

  test('upload allegato runner: niente giro extra post-upload', () async {
    final bytes = pdfBytes(100);
    await a.on(() async {
      await a.store.ingestStream(
        source: Stream.value(bytes),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(
        AttachmentRow(
          id: uuid(7),
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: bytes.length,
          sha256: sha256.convert(bytes).toString(),
          isFavorite: false,
          isPinned: false,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
          uploadState: 1,
        ),
      );
    });
    await a.sync(server);
    await a.on(() async {
      final row = (await AttachmentsDao().getAllActive()).single;
      expect(row.uploadState, 0);
      expect(await AttachmentsDao().dirtyIds(), isEmpty);
    });
    server.requests.clear();
    final noop = await a.sync(server);
    expect(noop.noOp, isTrue);
    expect(server.requests, hasLength(3));
  });


  test(
    'delete-vs-edit esterno nota: tombstone remoto + file editato '
    'fuori app, copia external e cancellazione procede',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);
      await b.sync(server);
      await b.on(
        () => NotesDao().upsert(
          note(2, content: 'v1', updatedAt: 5000, deletedAt: 5000),
        ),
      );
      await b.sync(server);
      expect(
        server.exists([...baseSegments, 'notes', '${uuid(2)}.md']),
        isFalse,
      );
      // Edit esterno dopo la cancellazione: il file ricompare diverso.
      server.seedFile(
        [...baseSegments, 'notes', '${uuid(2)}.md'],
        utf8.encode('edit esterno post delete'),
      );
      final result = await a.sync(server);
      expect(result.conflictCopyIds, hasLength(1));
      await a.on(() async {
        final contents = (await NotesDao().getActive())
            .map((n) => n.content)
            .toList();
        expect(contents, ['edit esterno post delete']);
      });
      expect(
        server.exists([...baseSegments, 'notes', '${uuid(2)}.md']),
        isFalse,
      );
    },
  );

  test(
    'delete-vs-edit esterno allegato: tombstone remoto + blob '
    'editato fuori app, copia external e cancellazione procede',
    () async {
      final v1 = pdfBytes(100);
      final external = pdfBytes(300);
      AttachmentRow att(List<int> bytes, int updatedAt, {int? deletedAt}) =>
          AttachmentRow(
            id: uuid(7),
            name: 'doc.pdf',
            folderId: null,
            kind: 'pdf',
            mime: 'application/pdf',
            sizeBytes: bytes.length,
            sha256: sha256.convert(bytes).toString(),
            isFavorite: false,
            isPinned: false,
            createdAt: 1000,
            updatedAt: updatedAt,
            deletedAt: deletedAt,
            uploadState: 1,
          );
      await a.on(() async {
        await a.store.ingestStream(
          source: Stream.value(v1),
          fileName: 'doc.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(att(v1, 2000));
      });
      await a.sync(server);
      await b.sync(server);
      await b.on(() => AttachmentsDao().softDelete(uuid(7), 5000));
      await b.sync(server);
      expect(
        server.exists([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
        isFalse,
      );
      server.seedFile(
        [...baseSegments, 'attachments', '${uuid(7)}.pdf'],
        external,
      );
      await a.sync(server);
      await a.on(() async {
        final rows = await AttachmentsDao().getAllActive();
        expect(rows, hasLength(1));
        expect(rows.single.id, isNot(uuid(7)));
        expect(rows.single.sha256, sha256.convert(external).toString());
        expect(await a.store.exists(rows.single.sha256), isTrue);
      });
      expect(
        server.exists([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
        isFalse,
      );
    },
  );


  test(
    'allegato PDF sostituito da PNG esterno: entità bloccata, '
    'manifest invariato, resto libero, file preservato',
    () async {
      final bytes = pdfBytes(100);
      final png = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        ...List<int>.filled(200, 0),
      ]);
      await a.on(() async {
        await a.store.ingestStream(
          source: Stream.value(bytes),
          fileName: 'doc.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(
          AttachmentRow(
            id: uuid(7),
            name: 'doc.pdf',
            folderId: null,
            kind: 'pdf',
            mime: 'application/pdf',
            sizeBytes: bytes.length,
            sha256: sha256.convert(bytes).toString(),
            isFavorite: false,
            isPinned: false,
            createdAt: 1000,
            updatedAt: 2000,
            deletedAt: null,
            uploadState: 1,
          ),
        );
      });
      await a.sync(server);
      server.seedFile(
        [...baseSegments, 'attachments', '${uuid(7)}.pdf'],
        png,
      );
      await a.on(() => NotesDao().upsert(note(2, content: 'nota libera')));
      final result = await a.sync(server);
      expect(result.blockedAttachmentIds, [uuid(7)]);
      expect(result.pendingAttachmentIds, isEmpty);
      final manifest = WebDavManifest.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      expect(
        manifest.attachments.single.sha256,
        sha256.convert(bytes).toString(),
      );
      expect(manifest.notes.map((n) => n.note.id), contains(uuid(2)));
      expect(
        server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
        png,
      );
      await a.on(() async {
        final row = (await AttachmentsDao().getAllActive()).single;
        expect(row.sha256, sha256.convert(bytes).toString());
      });
      // Giro dopo: ancora bloccata, file ancora preservato.
      final again = await a.sync(server);
      expect(again.blockedAttachmentIds, [uuid(7)]);
      expect(
        server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
        png,
      );
    },
  );

  test(
    'download copia checksum divergente: verifyExternal hash reale, '
    'replan converge con copia external',
    () async {
      final v1 = pdfBytes(100);
      final v2 = pdfBytes(200);
      final v3 = pdfBytes(300);
      final v4 = Uint8List.fromList(v2)..[20] = 0x21;
      AttachmentRow att(List<int> bytes, int updatedAt) => AttachmentRow(
        id: uuid(7),
        name: 'doc.pdf',
        folderId: null,
        kind: 'pdf',
        mime: 'application/pdf',
        sizeBytes: bytes.length,
        sha256: sha256.convert(bytes).toString(),
        isFavorite: false,
        isPinned: false,
        createdAt: 1000,
        updatedAt: updatedAt,
        deletedAt: null,
        uploadState: 1,
      );
      await a.on(() async {
        await a.store.ingestStream(
          source: Stream.value(v1),
          fileName: 'doc.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(att(v1, 2000));
      });
      await a.sync(server);
      await b.sync(server);
      await a.on(() async {
        await a.store.ingestStream(
          source: Stream.value(v2),
          fileName: 'doc.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(att(v2, 1800000000000));
      });
      await a.sync(server);
      await b.on(() async {
        await b.store.ingestStream(
          source: Stream.value(v3),
          fileName: 'doc.pdf',
          maxBytes: 100000,
        );
        await AttachmentsDao().insert(att(v3, 1800000001000));
      });
      var mutated = false;
      server.intercept = (request) {
        if (!mutated &&
            request.method == 'GET' &&
            request.url.path.contains('/attachments/')) {
          mutated = true;
          // Il blob cambia tra piano e download della copia.
          server.seedFile(
            [...baseSegments, 'attachments', '${uuid(7)}.pdf'],
            v4,
          );
        }
        return null;
      };
      final result = await b.sync(server);
      server.intercept = null;
      expect(mutated, isTrue);
      expect(result.blockedAttachmentIds, isEmpty);
      expect(result.pendingAttachmentIds, isEmpty);
      await b.on(() async {
        final shas = (await AttachmentsDao().getAllActive())
            .map((r) => r.sha256)
            .toSet();
        expect(
          shas,
          containsAll([
            sha256.convert(v3).toString(),
            sha256.convert(v4).toString(),
          ]),
        );
      });
      expect(
        server.fileBytes([...baseSegments, 'attachments', '${uuid(7)}.pdf']),
        v3,
      );
      // Convergenza: copia caricata al giro dopo, poi no-op.
      await b.sync(server);
      final noop = await b.sync(server);
      expect(noop.noOp, isTrue);
    },
  );

  test(
    'nota Latin-1 esterna: blocco entità non giro, mai lossy, '
    'resto libero',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);
      final latin1 = [0x63, 0x61, 0x66, 0xe9]; // café in Latin-1
      server.seedFile([...baseSegments, 'notes', '${uuid(2)}.md'], latin1);
      await a.on(() => NotesDao().upsert(note(3, content: 'nota libera')));
      final result = await a.sync(server);
      expect(result.blockedNoteIds, [uuid(2)]);
      await a.on(() async {
        final byId = {
          for (final n in await NotesDao().getActive()) n.id: n.content,
        };
        expect(byId[uuid(2)], 'v1');
        expect(byId[uuid(3)], 'nota libera');
      });
      expect(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md']),
        latin1,
      );
      final manifest = WebDavManifest.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      expect(manifest.notes.map((n) => n.note.id), contains(uuid(3)));
      final again = await a.sync(server);
      expect(again.blockedNoteIds, [uuid(2)]);
      expect(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md']),
        latin1,
      );
    },
  );

  test(
    'nota Latin-1 da manifest: blocco entità al primo download, '
    'resto libero',
    () async {
      await a.on(() async {
        await NotesDao().upsert(note(2, content: 'v1'));
        await NotesDao().upsert(note(3, content: 'altra'));
      });
      await a.sync(server);
      final latin1 = [0x63, 0x61, 0x66, 0xe9];
      server.seedFile([...baseSegments, 'notes', '${uuid(2)}.md'], latin1);
      final manifest = WebDavManifest.decode(
        server.fileBytes([...baseSegments, 'manifest.json'])!,
      );
      final rewritten = WebDavManifest(
        vaultId: manifest.vaultId,
        generation: manifest.generation,
        prevManifestSha256: manifest.prevManifestSha256,
        generatedAt: manifest.generatedAt,
        folders: manifest.folders,
        notes: [
          for (final n in manifest.notes)
            if (n.note.id == uuid(2))
              WebDavManifestNote(
                note: n.note,
                contentUpdatedAt: n.contentUpdatedAt,
                sha256: sha256.convert(latin1).toString(),
                size: latin1.length,
              )
            else
              n,
        ],
        attachments: manifest.attachments,
        ordering: manifest.ordering,
      );
      server.seedFile(
        [...baseSegments, 'manifest.json'],
        rewritten.encode(),
      );
      final result = await b.sync(server);
      expect(result.blockedNoteIds, [uuid(2)]);
      await b.on(() async {
        final contents = (await NotesDao().getActive())
            .map((n) => n.content)
            .toList();
        expect(contents, ['altra']);
      });
      expect(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md']),
        latin1,
      );
    },
  );

  test('401: errore tipizzato senza credenziali né URL', () async {
    final bad = FakeWebDavServer(password: 'altra-password');
    bad.seedCollection(baseSegments);
    await a.on(() => NotesDao().upsert(note(2)));
    try {
      await a.sync(bad);
      fail('doveva lanciare');
    } on WebDavException catch (e) {
      expect(e.kind, WebDavErrorKind.authentication);
      expect(e.retryable, isFalse);
      // L'errore tipizzato non trasporta credenziali né URL: la UI
      // mostra solo il testo l10n mappato dal kind.
      expect(e.toString(), isNot(contains('app-password')));
      expect(e.toString(), isNot(contains('cloud.example.com')));
    }
  });

  // --- Recupero stato (batch 5) -------------------------------------
  // Blocco tipizzato senza scritture distruttive + reset esplicito
  // del solo stato base come unica via d'uscita.

  Future<void> replaceRawState(Device device, String raw) {
    return device.on(() async {
      final db = await AppDatabase.instance.db;
      final rows = await db.query('sync_meta');
      final row = rows.firstWhere(
        (r) => (r['key'] as String).endsWith(':state'),
      );
      await db.update(
        'sync_meta',
        {'value': raw},
        where: 'key = ?',
        whereArgs: [row['key']],
      );
    });
  }

  Future<String?> rawState(Device device) {
    return device.on(() async {
      final db = await AppDatabase.instance.db;
      final rows = await db.query('sync_meta');
      for (final row in rows) {
        if ((row['key'] as String).endsWith(':state')) {
          return row['value'] as String;
        }
      }
      return null;
    });
  }

  bool hasRemoteWrites() => server.requests.any(
    (r) => const {'PUT', 'DELETE', 'MOVE', 'MKCOL'}.contains(r.method),
  );

  test('stato futuro v:2: blocco tipizzato, nessuna scrittura', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    final manifestBefore = server.fileBytes([...baseSegments, 'manifest.json']);
    await replaceRawState(a, '{"v":2,"vault_id":"vault-futuro"}');
    server.requests.clear();

    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.localStateUnreadable,
        ),
      ),
    );
    // Né rete né sovrascrittura dello stato futuro, note intatte.
    expect(server.requests, isEmpty);
    expect(await rawState(a), '{"v":2,"vault_id":"vault-futuro"}');
    expect(
      server.fileBytes([...baseSegments, 'manifest.json']),
      manifestBefore,
    );
    await a.on(() async {
      expect((await NotesDao().getActive()).single.content, 'v1');
    });
  });

  test(
    'stato corrotto: blocco tipizzato, recupero esplicito sblocca',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);
      await replaceRawState(a, '{rotto');
      server.requests.clear();

      await expectLater(
        a.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateUnreadable,
          ),
        ),
      );
      expect(server.requests, isEmpty);
      expect(await rawState(a), '{rotto');

      // Reset esplicito del solo stato base: il giro riparte come
      // primo sync verso l'identità remota corrente e converge.
      await a.on(() => WebDavStateStore.forCredentials(credentials).reset());
      await a.sync(server);
      await a.on(() async {
        expect((await NotesDao().getActive()).single.content, 'v1');
        final state = await WebDavStateStore.forCredentials(credentials).load();
        expect(state.vaultId, isNotNull);
        expect(state.base, isNotEmpty);
      });
    },
  );

  test('generation regredita (backup): bloccata, recupero sblocca', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server); // gen 1
    final gen1Manifest = server.fileBytes([...baseSegments, 'manifest.json'])!;
    final gen1Note = server.fileBytes([
      ...baseSegments,
      'notes',
      '${uuid(2)}.md',
    ])!;
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );
    await a.sync(server); // gen 2
    await b.sync(server); // B ha visto gen 2 / v2

    // Ripristino server da backup: manifest e nota tornano a gen 1.
    server.seedFile([...baseSegments, 'manifest.json'], gen1Manifest);
    server.seedFile([...baseSegments, 'notes', '${uuid(2)}.md'], gen1Note);
    server.removePath([...baseSegments, 'manifest.prev.json']);
    server.requests.clear();

    await expectLater(
      b.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.remoteStateRegressed,
        ),
      ),
    );
    // Nessuna scrittura remota, base locale non rollbackata, v2 intatta.
    expect(hasRemoteWrites(), isFalse);
    expect(server.fileBytes([...baseSegments, 'manifest.json']), gen1Manifest);
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'v2');
      final state = await WebDavStateStore.forCredentials(credentials).load();
      expect(state.manifestGeneration, 2);
    });

    // Recupero esplicito: primo sync verso la libreria ripristinata;
    // la versione locale diversa non viene persa in silenzio.
    await b.on(() => WebDavStateStore.forCredentials(credentials).reset());
    await b.sync(server);
    await b.on(() async {
      final contents = (await NotesDao().getActive())
          .map((n) => n.content)
          .toSet();
      expect(contents, containsAll(<String>['v1', 'v2']));
    });
  });

  test('manifest sparito dopo sync: regressione, non primo sync', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    server.removePath([...baseSegments, 'manifest.json']);
    server.removePath([...baseSegments, 'manifest.prev.json']);
    server.requests.clear();

    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.remoteStateRegressed,
        ),
      ),
    );
    expect(hasRemoteWrites(), isFalse);
    expect(server.exists([...baseSegments, 'manifest.json']), isFalse);
  });

  test('cartella sparita dopo sync: regressione senza ricrearla', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    server.removePath(baseSegments, tree: true);
    server.requests.clear();

    await expectLater(
      a.sync(server),
      throwsA(
        isA<WebDavConnectException>().having(
          (e) => e.error,
          'error',
          WebDavConnectError.remoteStateRegressed,
        ),
      ),
    );
    expect(hasRemoteWrites(), isFalse);
    expect(server.exists(baseSegments), isFalse);
  });

  test(
    'vaultId null con base non vuota: bloccato; base vuota normale',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);
      // Stato incoerente: base presente, identità libreria rimossa.
      await a.on(() async {
        final store = WebDavStateStore.forCredentials(credentials);
        final state = await store.load();
        expect(state.base, isNotEmpty);
        state.vaultId = null;
        await store.save(state);
      });
      server.requests.clear();
      await expectLater(
        a.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateInconsistent,
          ),
        ),
      );
      expect(server.requests, isEmpty);

      // Base vuota senza vault = primo sync normale (dispositivo nuovo).
      final downloaded = await b.sync(server);
      expect(downloaded.downloaded, 1);
    },
  );

  test('reset recupero: note/allegati intatti, guardia massa attiva', () async {
    // Libreria con 12 note + allegato sincronizzati da A, visti da B.
    final bytes = pdfBytes(100);
    await a.on(() async {
      for (var i = 0; i < 12; i++) {
        await NotesDao().upsert(note(100 + i, title: 'N$i'));
      }
      await a.store.ingestStream(
        source: Stream.value(bytes),
        fileName: 'doc.pdf',
        maxBytes: 100000,
      );
      await AttachmentsDao().insert(
        AttachmentRow(
          id: uuid(7),
          name: 'doc.pdf',
          folderId: null,
          kind: 'pdf',
          mime: 'application/pdf',
          sizeBytes: bytes.length,
          sha256: sha256.convert(bytes).toString(),
          isFavorite: false,
          isPinned: false,
          createdAt: 1000,
          updatedAt: 2000,
          deletedAt: null,
          uploadState: 1,
        ),
      );
    });
    await a.sync(server);
    await b.sync(server);

    // A cancella tutte le note e sincronizza: manifest con tombstone.
    await a.on(() async {
      for (var i = 0; i < 12; i++) {
        await NotesDao().upsert(
          note(100 + i, title: 'N$i', updatedAt: 9000, deletedAt: 9000),
        );
      }
    });
    await a.sync(server);

    // Reset di recupero su B: solo stato base azzerato, dati intatti.
    await b.on(() async {
      await WebDavStateStore.forCredentials(credentials).reset();
      expect(await NotesDao().getActive(), hasLength(12));
      expect(await AttachmentsDao().getAllActive(), hasLength(1));
      final state = await WebDavStateStore.forCredentials(credentials).load();
      expect(state.isEmpty, isTrue);
    });

    // Guardia massa attiva al giro successivo: senza conferma il
    // giro si blocca e nulla viene cancellato in locale.
    await expectLater(
      b.sync(server, confirmMass: (_) async => false),
      throwsA(isA<WebDavMassDeletionBlocked>()),
    );
    await b.on(() async {
      expect(await NotesDao().getActive(), hasLength(12));
      expect(await AttachmentsDao().getAllActive(), hasLength(1));
    });
  });

  test(
    'storia parziale senza vault: niente adozione silenziosa, reset sblocca',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'remota')));
      await a.sync(server);
      await b.sync(server);
      final manifestBefore = server.fileBytes([
        ...baseSegments,
        'manifest.json',
      ]);

      // Hash+generation presenti, vault assente, base vuota: prima
      // adottava il vault remoto in silenzio.
      await replaceRawState(
        b,
        '{"v":1,"manifest_hash":"deadbeef","manifest_generation":5,'
        '"base":{},"files":{}}',
      );
      server.requests.clear();
      await expectLater(
        b.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateInconsistent,
          ),
        ),
      );
      expect(server.requests, isEmpty);
      expect(
        server.fileBytes([...baseSegments, 'manifest.json']),
        manifestBefore,
      );

      // Idem con soli file/ordering presenti e base vuota.
      await replaceRawState(
        b,
        '{"v":1,"base":{},"files":{"notes/x.md":{"s":3}},'
        '"ordering":{"version":1,"updated_at":1,"device_id":"d1",'
        '"data":{},"data_hash":"oh"}}',
      );
      server.requests.clear();
      await expectLater(
        b.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateInconsistent,
          ),
        ),
      );
      expect(server.requests, isEmpty);

      // Recupero esplicito: reset del solo stato, giro normale.
      await b.on(() => WebDavStateStore.forCredentials(credentials).reset());
      await b.sync(server);
      await b.on(() async {
        expect((await NotesDao().getActive()).single.content, 'remota');
        final state = await WebDavStateStore.forCredentials(
          credentials,
        ).load();
        expect(state.hasPartialHistory, isFalse);
        expect(state.vaultId, isNotNull);
      });
    },
  );

  test(
    'vault-only/generation-only con cartella o manifest spariti: '
    'niente ricreazione silenziosa',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server);

      // Solo vault_id + cartella sparita: prima ricreava cartella e
      // manifest generation 1 con lo stesso vault (fork).
      server.removePath(baseSegments, tree: true);
      await replaceRawState(a, '{"v":1,"vault_id":"vault-solo"}');
      server.requests.clear();
      await expectLater(
        a.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateInconsistent,
          ),
        ),
      );
      expect(server.requests, isEmpty);
      expect(server.exists(baseSegments), isFalse);

      // Reset esplicito: primo sync normale, cartella ricreata.
      await a.on(() => WebDavStateStore.forCredentials(credentials).reset());
      await a.sync(server);
      expect(server.exists([...baseSegments, 'manifest.json']), isTrue);

      // Solo manifest_generation + manifest sparito: niente
      // ricreazione generation 1.
      server.removePath([...baseSegments, 'manifest.json']);
      server.removePath([...baseSegments, 'manifest.prev.json']);
      await replaceRawState(a, '{"v":1,"manifest_generation":7}');
      server.requests.clear();
      await expectLater(
        a.sync(server),
        throwsA(
          isA<WebDavConnectException>().having(
            (e) => e.error,
            'error',
            WebDavConnectError.localStateInconsistent,
          ),
        ),
      );
      expect(server.requests, isEmpty);
      expect(server.exists([...baseSegments, 'manifest.json']), isFalse);

      await a.on(() => WebDavStateStore.forCredentials(credentials).reset());
      await a.sync(server);
      expect(server.exists([...baseSegments, 'manifest.json']), isTrue);
      await a.on(() async {
        expect((await NotesDao().getActive()).single.content, 'v1');
      });
    },
  );

  test(
    'primo sync e ripresa interrotto senza storia: normali, '
    'cartella nuova creata',
    () async {
      // Ripresa di un primo sync interrotto prima del manifest:
      // nessuna riga di stato scritta, file già caricati identici.
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await expectLater(
        a.sync(
          server,
          faultHook: (step) async {
            if (step == 'beforeManifestWrite') {
              throw StateError('crash simulato');
            }
          },
        ),
        throwsStateError,
      );
      expect(server.exists([...baseSegments, 'manifest.json']), isFalse);
      await a.on(() async {
        final state = await WebDavStateStore.forCredentials(
          credentials,
        ).load();
        expect(state.hasSyncHistory, isFalse);
      });
      await a.sync(server);
      expect(server.exists([...baseSegments, 'manifest.json']), isTrue);

      // Cartella nuova/vuota per un dispositivo senza storia.
      server.removePath(baseSegments, tree: true);
      await b.on(() => NotesDao().upsert(note(3, content: 'nuova')));
      await b.sync(server);
      expect(server.exists([...baseSegments, 'notes']), isTrue);
      expect(server.exists([...baseSegments, 'attachments']), isTrue);
      expect(server.exists([...baseSegments, 'manifest.json']), isTrue);
    },
  );

  test(
    'blocchi guardie con sottocartella assente: zero scritture remote '
    'inclusi MKCOL, percorso normale la ricrea',
    () async {
      await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
      await a.sync(server); // gen 1
      final gen1Manifest = server.fileBytes([
        ...baseSegments,
        'manifest.json',
      ])!;
      await a.on(
        () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
      );
      await a.sync(server); // gen 2
      final gen2Manifest = server.fileBytes([
        ...baseSegments,
        'manifest.json',
      ])!;
      final gen2Prev = server.fileBytes([
        ...baseSegments,
        'manifest.prev.json',
      ])!;

      Future<void> expectBlockedNoWrites(
        WebDavConnectError error,
      ) async {
        server.removePath([...baseSegments, 'attachments'], tree: true);
        server.requests.clear();
        await expectLater(
          a.sync(server),
          throwsA(
            isA<WebDavConnectException>().having((e) => e.error, 'error', error),
          ),
        );
        expect(hasRemoteWrites(), isFalse);
        expect(server.exists([...baseSegments, 'attachments']), isFalse);
      }

      // Generation regredita (backup) + sottocartella assente.
      server.seedFile([...baseSegments, 'manifest.json'], gen1Manifest);
      server.removePath([...baseSegments, 'manifest.prev.json']);
      await expectBlockedNoWrites(WebDavConnectError.remoteStateRegressed);

      // Vault diverso + sottocartella assente.
      final decoded = WebDavManifest.decode(gen2Manifest);
      final foreign = WebDavManifest(
        vaultId: uuid(999),
        generation: decoded.generation,
        prevManifestSha256: decoded.prevManifestSha256,
        generatedAt: decoded.generatedAt,
        folders: decoded.folders,
        notes: decoded.notes,
        attachments: decoded.attachments,
        ordering: decoded.ordering,
      );
      server.seedFile([...baseSegments, 'manifest.json'], foreign.encode());
      server.seedFile([...baseSegments, 'manifest.prev.json'], gen2Prev);
      await expectBlockedNoWrites(WebDavConnectError.vaultMismatch);

      // Manifest sparito + sottocartella assente.
      server.removePath([...baseSegments, 'manifest.json']);
      server.removePath([...baseSegments, 'manifest.prev.json']);
      await expectBlockedNoWrites(WebDavConnectError.remoteStateRegressed);

      // Percorso normale: manifest ripristinato e modifica locale
      // (un giro no-op non scrive nulla, MKCOL inclusi): la
      // sottocartella mancante viene creata dal giro vero.
      server.seedFile([...baseSegments, 'manifest.json'], gen2Manifest);
      server.seedFile([...baseSegments, 'manifest.prev.json'], gen2Prev);
      await a.on(
        () => NotesDao().upsert(note(2, content: 'v3', updatedAt: 9000)),
      );
      await a.sync(server);
      expect(server.exists([...baseSegments, 'attachments']), isTrue);
      await a.on(() async {
        expect((await NotesDao().getActive()).single.content, 'v3');
      });
    },
  );
}
