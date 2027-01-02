// Sync WebDAV su metadati + impronta salvata (opzione A): il planner
// riceve hash/byte salvati con dto.content vuoto, il contenuto si
// carica pigro solo per le note necessarie, e ogni dubbio
// (impronta assente/malformata, errore query metadati, modifica
// durante il giro) ricade sul percorso completo senza mai
// sovrascrivere una modifica utente.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;
import 'package:scripta/features/attachments/services/attachment_store.dart';
import 'package:scripta/features/sync/webdav/webdav_client.dart';
import 'package:scripta/features/sync/webdav/webdav_errors.dart';
import 'package:scripta/features/sync/webdav/webdav_mapping.dart';
import 'package:scripta/features/sync/webdav/webdav_merge.dart';
import 'package:scripta/features/sync/webdav/webdav_runner.dart';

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
  int createdAt = 1000,
  int updatedAt = 2000,
}) => NoteRow(
  id: uuid(id),
  title: title,
  content: content,
  folderId: null,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: createdAt,
  updatedAt: updatedAt,
  deletedAt: null,
);

/// DAO con query metadati rotta con un Error (non Exception, es.
/// cast di una riga malformata): forza il fallback per-giro.
class _BrokenMetaDao extends NotesDao {
  @override
  Future<List<NoteMetaRow>> getAllMetaIncludingDeleted() async {
    throw StateError('query metadati simulata rotta');
  }
}

/// DAO con caricamento contenuti fallback per-nota rotto con un
/// Error: il giro ricade sul percorso storico intero.
class _BrokenContentsDao extends NotesDao {
  @override
  Future<Map<String, String>> getContentsByIds(Iterable<String> ids) async {
    throw StateError('contenuti simulati rotti');
  }
}

/// DAO rotto anche sul percorso storico: il suo errore deve
/// propagarsi, mai mascherato dal fallback per-giro.
class _BrokenMetaAndFullDao extends _BrokenMetaDao {
  @override
  Future<List<NoteRow>> getAllIncludingDeleted() async {
    throw StateError('percorso storico rotto davvero');
  }
}

class Device {
  Device(this.name, this.root);

  final String name;
  final Directory root;
  int now = 100000;

  String get dbPath => p.join(root.path, '$name.db');

  Future<T> on<T>(Future<T> Function() body) async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = dbPath;
    return body();
  }

  Future<WebDavRoundResult> sync(
    FakeWebDavServer server, {
    Future<void> Function(String step)? faultHook,
    NotesDao? notesDao,

    /// Eseguito alla conferma guardia massa, cioè dopo il piano e
    /// PRIMA del preload pigro dei contenuti: è il punto per
    /// simulare una modifica utente arrivata prima del preload.
    Future<void> Function()? onConfirmMassDeletion,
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
        return await WebDavSyncRunner(
          client: client,
          credentials: credentials,
          notesDao: notesDao,
          attachmentStore: AttachmentStore(
            rootProvider: () async =>
                Directory(p.join(root.path, '$name-store')),
          ),
          hooks: WebDavRoundHooks(
            confirmMassDeletion: (_) async {
              await onConfirmMassDeletion?.call();
              return true;
            },
            syncOrdering: false,
            deviceId: uuid(900),
            nowMillis: () => now,
            faultHook: faultHook,
          ),
        ).run();
      } finally {
        client.close();
      }
    });
  }
}

/// Corrompe l'impronta salvata bypassando il DAO (come una riga
/// pre-migrazione o scritta fuori dal DAO).
Future<void> corruptFingerprint(
  String id, {
  required String? hash,
  required int? bytes,
}) async {
  final db = await AppDatabase.instance.db;
  await db.rawUpdate(
    'UPDATE notes SET $noteContentHashColumn = ?, '
    '$noteContentBytesColumn = ? WHERE id = ?',
    [hash, bytes, id],
  );
}

Future<NoteMetaRow> metaOf(String id) async {
  final rows = await NotesDao().getAllMetaIncludingDeleted();
  return rows.singleWhere((r) => r.id == id);
}

/// Abort ripianificabile del preload: upload pianificato su
/// contenuto non più snapshot.
Matcher throwsPreconditionFailed() => throwsA(
  isA<WebDavException>()
      .having((e) => e.kind, 'kind', WebDavErrorKind.preconditionFailed)
      .having((e) => e.statusCode, 'statusCode', 412)
      .having((e) => e.retryable, 'retryable', isTrue),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late Device a;
  late Device b;
  late FakeWebDavServer server;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    tmp = await Directory.systemTemp.createTemp('scripta_note_hash_wd_');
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

  test('mapping metadati: dto.content vuoto, hash dall\'impronta, '
      'senza impronta si lancia invece di inventare', () {
    final meta = NoteMetaRow(
      id: uuid(2),
      title: 'Nota',
      folderId: null,
      isFavorite: false,
      isPinned: false,
      orderIndex: 0,
      createdAt: 1000,
      updatedAt: 2000,
      deletedAt: null,
      dirty: true,
      contentHash: computeNoteContentFingerprint('ciao').hash,
      contentBytes: 4,
    );
    final input = localMergeInputFromMeta(
      folders: const [],
      notes: [meta],
      attachments: const [],
      dirtyFolderIds: const {},
      dirtyAttachmentIds: const {},
      hasLocalBlob: (_) => false,
      base: const WebDavBaseState(),
    );
    expect(input.notes.single.dto.content, isEmpty);
    expect(
      input.notes.single.contentHash,
      computeNoteContentFingerprint('ciao').hash,
    );
    expect(input.notes.single.contentSizeBytes, 4);
    expect(input.notes.single.dirty, isTrue);

    final broken = NoteMetaRow(
      id: uuid(3),
      title: 'Nota',
      folderId: null,
      isFavorite: false,
      isPinned: false,
      orderIndex: 0,
      createdAt: 1000,
      updatedAt: 2000,
      deletedAt: null,
      dirty: false,
      contentHash: 'non-un-hash',
      contentBytes: -1,
    );
    expect(
      () => localMergeInputFromMeta(
        folders: const [],
        notes: [broken],
        attachments: const [],
        dirtyFolderIds: const {},
        dirtyAttachmentIds: const {},
        hasLocalBlob: (_) => false,
        base: const WebDavBaseState(),
      ),
      throwsStateError,
    );
  });

  test('impronta mancante/corrotto: fallback per-nota, upload solo '
      'della modificata, write-back riparato', () async {
    await a.on(() async {
      await NotesDao().upsert(note(2, content: 'prima v1'));
      await NotesDao().upsert(note(3, content: 'seconda v1'));
    });
    await a.sync(server);

    await a.on(() async {
      // Modifica locale della prima, poi impronte distrutte fuori
      // dal DAO: assente sulla modificata, malformata sull'altra.
      await NotesDao().upsert(note(2, content: 'prima v2', updatedAt: 5000));
      await corruptFingerprint(uuid(2), hash: null, bytes: null);
      await corruptFingerprint(uuid(3), hash: 'xyz', bytes: -1);
    });
    final result = await a.sync(server);
    // Solo la modificata parte: la seconda, ricalcolata dal
    // contenuto, risulta uguale alla base e non viene ricaricata.
    expect(result.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'prima v2',
    );
    await a.on(() async {
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('prima v2'),
      );
      expect(
        (await metaOf(uuid(3))).fingerprint,
        computeNoteContentFingerprint('seconda v1'),
      );
      expect(await NotesDao().dirtyIds(), isEmpty);
    });
  });

  test('modifica locale rilevata dall\'impronta e caricata', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await b.sync(server);

    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2 locale', updatedAt: 5000)),
    );
    final result = await a.sync(server);
    expect(result.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v2 locale',
    );

    // Modifica remota via manifest: B scarica la v2 senza averla
    // mai vista in locale.
    final downloaded = await b.sync(server);
    expect(downloaded.downloaded, 1);
    await b.on(() async {
      final rows = await NotesDao().getActive();
      expect(rows.single.content, 'v2 locale');
      expect(await NotesDao().dirtyIds(), isEmpty);
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('v2 locale'),
      );
    });
  });

  test('conflitto invariato: vince il più recente, copia preservata '
      'dal contenuto pigro', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'base')));
    await a.sync(server);
    await b.sync(server);

    await a.on(
      () => NotesDao().upsert(note(2, content: 'versione A', updatedAt: 5000)),
    );
    await b.on(
      () => NotesDao().upsert(note(2, content: 'versione B', updatedAt: 6000)),
    );
    await a.sync(server);
    final result = await b.sync(server);
    expect(result.conflictCopyIds, hasLength(1));
    await b.on(() async {
      final notes = await NotesDao().getActive();
      expect(
        notes.map((n) => n.content).toSet(),
        containsAll(['versione B', 'versione A']),
      );
      final copy = notes.firstWhere((n) => n.content == 'versione A');
      expect(copy.title, contains('conflitto'));
      expect(await NotesDao().dirtyIds(), contains(copy.id));
    });
    await b.sync(server);
    await a.sync(server);
    await a.on(() async {
      expect(
        (await NotesDao().getActive()).map((n) => n.content).toSet(),
        containsAll(['versione B', 'versione A']),
      );
    });
  });

  test('stale durante apply: edit con impronta distrutta non viene '
      'sovrascritto (fallback confronto contenuto)', () async {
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
          // Edit fuori dal DAO: contenuto e dirty cambiano, ma
          // updated_at resta e l'impronta viene distrutta. Lo
          // stale-check non può fidarsi dell'impronta: deve
          // confrontare il contenuto e saltare l'apply.
          final db = await AppDatabase.instance.db;
          await db.rawUpdate(
            'UPDATE notes SET content = ?, dirty = 1, '
            '$noteContentHashColumn = NULL, '
            '$noteContentBytesColumn = NULL WHERE id = ?',
            ['edit durante il giro', uuid(2)],
          );
        }
      },
    );
    await b.on(() async {
      final rows = await NotesDao().getActive();
      expect(rows.single.content, 'edit durante il giro');
      expect(await NotesDao().dirtyIds(), contains(uuid(2)));
    });
    // Giro di recupero: la base della nota saltata non è avanzata,
    // quindi è un conflitto vero (vince il remoto più recente) e
    // l'edit locale resta come copia, invece di partire in upload
    // cancellando l'edit remoto. Entrambe le versioni arrivano ad A.
    final recovery = await b.sync(server);
    expect(recovery.conflictCopyIds, hasLength(1));
    await b.on(() async {
      expect(
        (await NotesDao().getActive()).map((n) => n.content).toSet(),
        containsAll(['v2 remota', 'edit durante il giro']),
      );
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('v2 remota'),
      );
    });
    await b.sync(server);
    await a.sync(server);
    await a.on(() async {
      expect(
        (await NotesDao().getActive()).map((n) => n.content).toSet(),
        containsAll(['v2 remota', 'edit durante il giro']),
      );
    });
  });

  test('stale durante apply: edit via DAO (impronta aggiornata) non '
      'viene sovrascritto', () async {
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
  });

  test('fallback per-giro: Error query metadati, percorso storico '
      'intero carica e scarica', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'ciao')));
    final first = await a.sync(server, notesDao: _BrokenMetaDao());
    expect(first.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'ciao',
    );

    await a.on(
      () => NotesDao().upsert(note(2, content: 'ciao v2', updatedAt: 5000)),
    );
    final second = await a.sync(server, notesDao: _BrokenMetaDao());
    expect(second.uploaded, 1);
    await b.sync(server);
    await b.on(() async {
      expect((await NotesDao().getActive()).single.content, 'ciao v2');
    });
  });

  test('fallback per-giro: Error contenuti fallback per-nota, '
      'percorso storico intero', () async {
    await a.on(() async {
      await NotesDao().upsert(note(2, content: 'ciao'));
      // Impronta assente: il percorso metadati dovrebbe caricare il
      // contenuto per-nota, ma quella query esplode con un Error.
      await corruptFingerprint(uuid(2), hash: null, bytes: null);
    });
    final result = await a.sync(server, notesDao: _BrokenContentsDao());
    expect(result.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'ciao',
    );
    await a.on(() async {
      expect(await NotesDao().dirtyIds(), isEmpty);
    });
  });

  test('fallback per-giro: errore anche sul percorso storico si '
      'propaga, non mascherato', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'ciao')));
    await expectLater(
      a.sync(server, notesDao: _BrokenMetaAndFullDao()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'percorso storico rotto davvero',
        ),
      ),
    );
  });

  test('edit prima del preload su upload pianificato: 412, '
      'modifica preservata, retry converge', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2', updatedAt: 5000)),
    );

    var edited = false;
    await expectLater(
      a.sync(
        server,
        onConfirmMassDeletion: () async {
          if (edited) return;
          edited = true;
          // Modifica utente dopo il piano (upload v2 pianificato)
          // ma prima del preload pigro: il contenuto corrente non
          // è più quello snapshot.
          await NotesDao().upsert(
            note(2, content: 'v3 durante il giro', updatedAt: 6000),
          );
        },
      ),
      throwsPreconditionFailed(),
    );
    // Niente byte sbagliati sul server, modifica intatta e dirty.
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v1',
    );
    await a.on(() async {
      expect(
        (await NotesDao().getActive()).single.content,
        'v3 durante il giro',
      );
      expect(await NotesDao().dirtyIds(), contains(uuid(2)));
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('v3 durante il giro'),
      );
    });

    final retry = await a.sync(server);
    expect(retry.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v3 durante il giro',
    );
    await a.on(() async {
      expect(await NotesDao().dirtyIds(), isEmpty);
    });
  });

  test('impronta ben formata ma stantia: riparata al preload prima '
      'del 412, retry converge subito', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await a.on(() async {
      // Scrittura fuori dal DAO: contenuto e dirty nuovi, impronta
      // ben formata di un contenuto mai esistito. Il planner
      // pianifica l'upload di quell'hash, il preload trova il
      // contenuto vero diverso: senza riparazione ogni giro
      // abortirebbe 412 identico fino al verificatore periodico.
      final stale = computeNoteContentFingerprint('mai esistito');
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET content = ?, dirty = 1, updated_at = ?, '
        '$noteContentHashColumn = ?, $noteContentBytesColumn = ? '
        'WHERE id = ?',
        ['v2 fuori dal DAO', 5000, stale.hash, stale.bytes, uuid(2)],
      );
    });

    await expectLater(a.sync(server), throwsPreconditionFailed());
    // Impronta già riparata sul contenuto vero nonostante il 412.
    await a.on(() async {
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('v2 fuori dal DAO'),
      );
      expect(await NotesDao().dirtyIds(), contains(uuid(2)));
    });
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v1',
    );

    final retry = await a.sync(server);
    expect(retry.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v2 fuori dal DAO',
    );
    await a.on(() async {
      expect(await NotesDao().dirtyIds(), isEmpty);
    });
  });

  test('nota vuota: upload vuoto, impronta stantia riparata '
      'sul vuoto e retry convergente', () async {
    await a.on(() => NotesDao().upsert(note(2, content: '')));
    final first = await a.sync(server);
    expect(first.uploaded, 1);
    expect(
      server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md']),
      isEmpty,
    );

    await a.on(() async {
      final stale = computeNoteContentFingerprint('non vuota');
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET dirty = 1, $noteContentHashColumn = ?, '
        '$noteContentBytesColumn = ? WHERE id = ?',
        [stale.hash, stale.bytes, uuid(2)],
      );
    });
    await expectLater(a.sync(server), throwsPreconditionFailed());
    await a.on(() async {
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint(''),
      );
    });

    final retry = await a.sync(server);
    expect(retry.uploaded, 0);
    await a.on(() async {
      expect(await NotesDao().dirtyIds(), isEmpty);
      expect((await NotesDao().getActive()).single.content, isEmpty);
    });
  });

  test('markClean su nota cambiata prima del preload: resta dirty, '
      'retry carica la modifica', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    // Solo metadati: niente upload contenuto pianificato, la nota
    // è nel piano per il markClean a successo.
    await a.on(
      () => NotesDao().upsert(
        note(2, title: 'Nuovo titolo', content: 'v1', updatedAt: 5000),
      ),
    );

    var edited = false;
    final result = await a.sync(
      server,
      onConfirmMassDeletion: () async {
        if (edited) return;
        edited = true;
        await NotesDao().upsert(
          note(
            2,
            title: 'Nuovo titolo',
            content: 'v2 durante il giro',
            updatedAt: 6000,
          ),
        );
      },
    );
    // Nessun upload pianificato da abortire: il giro va avanti ma
    // la nota cambiata non viene marcata pulita con byte non suoi.
    expect(result.uploaded, 0);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v1',
    );
    await a.on(() async {
      expect(
        (await NotesDao().getActive()).single.content,
        'v2 durante il giro',
      );
      expect(await NotesDao().dirtyIds(), contains(uuid(2)));
    });

    final retry = await a.sync(server);
    expect(retry.uploaded, 1);
    expect(
      utf8.decode(
        server.fileBytes([...baseSegments, 'notes', '${uuid(2)}.md'])!,
      ),
      'v2 durante il giro',
    );
    await a.on(() async {
      expect(await NotesDao().dirtyIds(), isEmpty);
    });
  });

  test('impronta stantia pre-giro + edit remoto: apply saltato, '
      'contenuto locale preservato, giro dopo conflitto vero', () async {
    await a.on(() => NotesDao().upsert(note(2, content: 'v1')));
    await a.sync(server);
    await b.sync(server);
    await a.on(
      () => NotesDao().upsert(note(2, content: 'v2 remota', updatedAt: 5000)),
    );
    await a.sync(server);

    await b.on(() async {
      // Edit fuori dal DAO prima del giro: solo il contenuto cambia,
      // impronta ben formata ma stantia (ancora quella di v1, uguale
      // alla base), dirty e updated_at intatti. Il planner crede la
      // nota locale invariata e pianifica l'apply remoto: senza
      // verifica del contenuto locale l'edit sparirebbe in silenzio.
      final db = await AppDatabase.instance.db;
      await db.rawUpdate('UPDATE notes SET content = ? WHERE id = ?', [
        'edit locale fuori dal DAO',
        uuid(2),
      ]);
    });
    await b.sync(server);
    await b.on(() async {
      expect(
        (await NotesDao().getActive()).single.content,
        'edit locale fuori dal DAO',
      );
      // Impronta riparata protetta sul contenuto vero.
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('edit locale fuori dal DAO'),
      );
    });

    // Giro dopo: divergenza vera da entrambi i lati, vince il più
    // recente e la versione locale resta come copia di conflitto.
    final result = await b.sync(server);
    expect(result.conflictCopyIds, hasLength(1));
    await b.on(() async {
      expect(
        (await NotesDao().getActive()).map((n) => n.content).toSet(),
        containsAll(['v2 remota', 'edit locale fuori dal DAO']),
      );
    });
  });

  test('edit fuori dal DAO dopo il download: apply saltato, '
      'contenuto preservato, giro dopo conflitto vero', () async {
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
          // Solo contenuto, fuori dal DAO: metadati, dirty e impronta
          // (ben formata, di v1) restano quelli snapshot. Lo
          // stale-check su metadati+impronta da solo non lo vede.
          final db = await AppDatabase.instance.db;
          await db.rawUpdate('UPDATE notes SET content = ? WHERE id = ?', [
            'edit durante il giro',
            uuid(2),
          ]);
        }
      },
    );
    await b.on(() async {
      expect(
        (await NotesDao().getActive()).single.content,
        'edit durante il giro',
      );
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('edit durante il giro'),
      );
    });

    final result = await b.sync(server);
    expect(result.conflictCopyIds, hasLength(1));
    await b.on(() async {
      expect(
        (await NotesDao().getActive()).map((n) => n.content).toSet(),
        containsAll(['v2 remota', 'edit durante il giro']),
      );
    });
  });
}
