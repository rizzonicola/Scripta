import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:sqflite/sqflite.dart';

final String _sha = 'a' * 64;

AttachmentRow _att(
  String id, {
  int updatedAt = 1000,
  int? deletedAt,
  int uploadState = 0,
  String? folderId,
  String? sha,
  String name = 'doc.pdf',
}) => AttachmentRow(
  id: id,
  name: name,
  folderId: folderId,
  kind: 'pdf',
  mime: 'application/pdf',
  sizeBytes: 10,
  sha256: sha ?? _sha,
  isFavorite: false,
  isPinned: false,
  createdAt: 1,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
  uploadState: uploadState,
);

void main() {
  late String dbPath;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    dbPath = p.join(
      Directory.systemTemp.path,
      'scripta_att_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    AppDatabase.debugDatabasePathOverride = dbPath;
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  test('insert e getById / getAllActive', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a'));
    await dao.insert(_att('b', deletedAt: 5));
    final got = await dao.getById('a');
    expect(got, isNotNull);
    expect(got!.name, 'doc.pdf');
    expect((await dao.getAllActive()).map((r) => r.id), ['a']);
    expect((await dao.getAllIncludingDeleted()).length, 2);
  });

  test('applyRemoteLWWBatch: remoto più vecchio ignorato se locale sporca', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a', updatedAt: 2000, name: 'locale.pdf'));
    await dao.applyRemoteLWWBatch([_att('a', updatedAt: 1000, name: 'remoto.pdf')]);
    expect((await dao.getById('a'))!.name, 'locale.pdf');
  });

  test('applyRemoteLWWBatch: remoto più recente applicato e riga pulita', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a', updatedAt: 1000, name: 'locale.pdf'));
    await dao.applyRemoteLWWBatch([_att('a', updatedAt: 3000, name: 'remoto.pdf')]);
    final row = (await dao.getById('a'))!;
    expect(row.name, 'remoto.pdf');
    expect(await dao.getDirtyForPush(), isEmpty);
  });

  test('applyRemoteLWWBatch: locale pulita sovrascritta anche se più recente', () async {
    final dao = AttachmentsDao();
    await dao.applyRemoteLWWBatch([_att('a', updatedAt: 5000, name: 'v1.pdf')]);
    await dao.applyRemoteLWWBatch([_att('a', updatedAt: 4000, name: 'v2.pdf')]);
    expect((await dao.getById('a'))!.name, 'v2.pdf');
  });

  test('getDirtyForPush rispetta la regola del contratto §7.2', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('synced', uploadState: 0));
    await dao.insert(_att('pending', uploadState: 1));
    await dao.insert(_att('rejected', uploadState: 2));
    await dao.insert(_att('tomb-pending', uploadState: 1, deletedAt: 9));
    final ids = (await dao.getDirtyForPush()).map((r) => r.id).toSet();
    expect(ids, {'synced', 'tomb-pending'});
    expect((await dao.getPendingUploads()).map((r) => r.id), ['pending']);
  });

  test('markUploaded rende la riga inviabile e lascia dirty', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a', uploadState: 1));
    expect(await dao.getDirtyForPush(), isEmpty);
    await dao.markUploaded('a');
    expect((await dao.getDirtyForPush()).map((r) => r.id), ['a']);
    await dao.markRejected('a');
    expect(await dao.getDirtyForPush(), isEmpty);
    await dao.markUploadPending('a');
    expect((await dao.getPendingUploads()).length, 1);
  });

  test('markUploadedIfCurrent: solo sha+pending, variante pulita', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a', uploadState: 1));
    final sha = (await dao.getById('a'))!.sha256;
    expect(await dao.markUploadedIfCurrent('a', sha256: 'f' * 64), isFalse);
    expect((await dao.getById('a'))!.uploadState, 1);
    await dao.markSynced([(await dao.getById('a'))!]);
    expect(
      await dao.markUploadedIfCurrent('a', sha256: sha, markDirty: false),
      isTrue,
    );
    expect((await dao.getById('a'))!.uploadState, 0);
    expect(await dao.dirtyIds(), isNot(contains('a')));
    expect(await dao.markUploadedIfCurrent('a', sha256: sha), isFalse);
    await dao.insert(_att('b', uploadState: 1));
    final shaB = (await dao.getById('b'))!.sha256;
    expect(await dao.markUploadedIfCurrent('b', sha256: shaB), isTrue);
    expect(await dao.dirtyIds(), contains('b'));
  });

  test('markUploadedIfCurrentBatch: condizionale per riga, un commit', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a', uploadState: 1));
    await dao.insert(_att('b', uploadState: 1, sha: 'b' * 64));
    await dao.insert(_att('c', uploadState: 1, sha: 'c' * 64));
    await dao.markSynced([(await dao.getById('a'))!]);
    final marked = await dao.markUploadedIfCurrentBatch(
      {'a': _sha, 'b': 'f' * 64, 'c': 'c' * 64, 'missing': _sha},
      markDirty: false,
    );
    // b ha sha diverso (versione nuova): intatta. missing: no-op.
    expect(marked, 2);
    expect((await dao.getById('a'))!.uploadState, 0);
    expect((await dao.getById('b'))!.uploadState, 1);
    expect((await dao.getById('c'))!.uploadState, 0);
    // markDirty false: a resta pulita, c resta com'era (dirty da insert).
    expect(await dao.dirtyIds(), containsAll(['b', 'c']));
    expect(await dao.dirtyIds(), isNot(contains('a')));
    expect(await dao.markUploadedIfCurrentBatch(const {}), 0);
  });

  test('markSynced non azzera una riga modificata durante il round-trip', () async {
    final dao = AttachmentsDao();
    await dao.insert(_att('a', updatedAt: 1000));
    await dao.insert(_att('b', updatedAt: 1000));
    final sent = await dao.getDirtyForPush();
    await dao.insert(_att('a', updatedAt: 2000)); // modificata nel frattempo
    await dao.markSynced(sent);
    final dirty = (await dao.getDirtyForPush()).map((r) => r.id).toSet();
    expect(dirty, {'a'});
  });

  test('softDelete crea un tombstone dirty con nome invariato', () async {
    final dao = AttachmentsDao();
    await dao.applyRemoteLWWBatch([_att('a', name: 'Nome.pdf')]);
    await dao.softDelete('a', 7000);
    final row = (await dao.getById('a'))!;
    expect(row.deletedAt, 7000);
    expect(row.updatedAt, 7000);
    expect(row.name, 'Nome.pdf');
    expect((await dao.getDirtyForPush()).map((r) => r.id), ['a']);
    expect(await dao.getAllActive(), isEmpty);
  });

  test('purgeCleanTombstones elimina solo i tombstone puliti', () async {
    final dao = AttachmentsDao();
    await dao.applyRemoteLWWBatch([_att('clean', deletedAt: 10)]);
    await dao.insert(_att('dirty', deletedAt: 10));
    await dao.purgeCleanTombstones();
    final ids = (await dao.getAllIncludingDeleted()).map((r) => r.id).toSet();
    expect(ids, {'dirty'});
  });

  test('deleteCleanNotIn rimuove solo le righe pulite sconosciute al server', () async {
    final dao = AttachmentsDao();
    await dao.applyRemoteLWWBatch([_att('keep'), _att('gone')]);
    await dao.insert(_att('local'));
    await dao.deleteCleanNotIn({'keep'});
    final ids = (await dao.getAllIncludingDeleted()).map((r) => r.id).toSet();
    expect(ids, {'keep', 'local'});
  });

  test('shasInUse include attive e tombstone ancora dirty', () async {
    final dao = AttachmentsDao();
    final a = 'a' * 64, b = 'b' * 64, c = 'c' * 64;
    await dao.applyRemoteLWWBatch([
      _att('active', sha: a),
      _att('cleanTomb', sha: b, deletedAt: 5),
    ]);
    await dao.insert(_att('dirtyTomb', sha: c, deletedAt: 5));
    expect(await dao.shasInUse(), {a, c});
  });

  test('replaceId e moveToRoot', () async {
    final dao = AttachmentsDao();
    await dao.applyRemoteLWWBatch([_att('old', folderId: 'f1')]);
    await dao.moveToRoot('old', 9000);
    expect((await dao.getById('old'))!.folderId, isNull);
    await dao.replaceId('old', 'new');
    expect(await dao.getById('old'), isNull);
    expect(await dao.getById('new'), isNotNull);
    expect((await dao.getDirtyForPush()).map((r) => r.id), ['new']);
  });

  test('cascata cartelle: allegati e note in tombstone nello stesso commit', () async {
    final folders = FoldersDao();
    final notes = NotesDao();
    final dao = AttachmentsDao();
    final db = await AppDatabase.instance.db;
    await db.insert('folders', {
      'id': 'f1',
      'name': 'F1',
      'parent_id': null,
      'is_expanded': 1,
      'order_index': 0,
      'updated_at': 1,
      'deleted_at': null,
      'dirty': 0,
    });
    await db.insert('folders', {
      'id': 'f2',
      'name': 'F2',
      'parent_id': 'f1',
      'is_expanded': 1,
      'order_index': 0,
      'updated_at': 1,
      'deleted_at': null,
      'dirty': 0,
    });
    await notes.upsert(
      const NoteRow(
        id: 'n1',
        title: 't',
        content: '',
        folderId: 'f2',
        isFavorite: false,
        isPinned: false,
        orderIndex: 0,
        createdAt: 1,
        updatedAt: 1,
        deletedAt: null,
      ),
    );
    await dao.applyRemoteLWWBatch([
      _att('a1', folderId: 'f1'),
      _att('a2', folderId: 'f2'),
      _att('a3'),
    ]);
    await folders.cascadeSoftDelete(
      'f1',
      5000,
      deleteNotesInFolders: notes.softDeleteByFoldersInTransaction,
      deleteAttachmentsInFolders: dao.softDeleteInFoldersTxn,
    );
    expect((await dao.getById('a1'))!.deletedAt, 5000);
    expect((await dao.getById('a2'))!.deletedAt, 5000);
    expect((await dao.getById('a3'))!.deletedAt, isNull);
    expect((await notes.getById('n1'))!.deletedAt, 5000);
    expect((await dao.getDirtyForPush()).map((r) => r.id).toSet(), {'a1', 'a2'});
  });

  test('migrazione 4 -> 5 crea la tabella attachments senza toccare i dati', () async {
    // Crea un database alla versione 4 con una nota e riaprilo con AppDatabase.
    final v4 = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 4,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE folders (id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT, is_expanded INTEGER NOT NULL DEFAULT 1, order_index INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL, deleted_at INTEGER, dirty INTEGER NOT NULL DEFAULT 1)',
          );
          await db.execute(
            "CREATE TABLE notes (id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', content TEXT NOT NULL DEFAULT '', folder_id TEXT, is_favorite INTEGER NOT NULL DEFAULT 0, is_pinned INTEGER NOT NULL DEFAULT 0, order_index INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, deleted_at INTEGER, dirty INTEGER NOT NULL DEFAULT 1)",
          );
          await db.execute(
            'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
          );
          await db.insert('notes', {
            'id': 'n',
            'title': 'vecchia',
            'content': 'x',
            'created_at': 1,
            'updated_at': 1,
          });
        },
      ),
    );
    await v4.close();

    final dao = AttachmentsDao();
    await dao.insert(_att('a'));
    expect(await dao.getById('a'), isNotNull);
    expect((await NotesDao().getById('n'))!.title, 'vecchia');
  });
}
