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

/// DAO con query metadati rotta: forza il fallback per-giro.
class _BrokenMetaDao extends NotesDao {
  @override
  Future<List<NoteMetaRow>> getAllMetaIncludingDeleted() async {
    throw Exception('query metadati simulata rotta');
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
            confirmMassDeletion: (_) async => true,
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
    // Giro di recupero: l'edit locale parte (fallback per-nota
    // ricalcola e ripara l'impronta) e arriva ad A.
    await b.sync(server);
    await b.on(() async {
      expect(
        (await metaOf(uuid(2))).fingerprint,
        computeNoteContentFingerprint('edit durante il giro'),
      );
    });
    await a.sync(server);
    await a.on(() async {
      expect(
        (await NotesDao().getActive()).map((n) => n.content),
        contains('edit durante il giro'),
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

  test('fallback per-giro: errore query metadati, percorso storico '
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
}
