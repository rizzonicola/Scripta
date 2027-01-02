import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:sqflite/sqflite.dart';

// TEST-01 — catena di migrazioni completa e casi di bordo.
//
// I test esistenti coprono singoli salti con schemi vecchi parziali
// (dirty_sync_dao: v1->v2, folder_order_dao: v3->v4, attachments_dao:
// v4->v5). Qui si parte da un DB v1 COMPLETO e realistico (gerarchia di
// cartelle, tombstone, sync_meta con cursore) e si verifica l'apertura con
// AppDatabase fino alla versione corrente: dati intatti, dirty ricalcolato
// dal cursore, indici (inclusi i parziali tombstone v2->v3), tabella
// attachments vuota, PRAGMA effettivamente applicati (WAL, foreign_keys:
// finora asseriti solo synchronous/busy_timeout in dao_batch_test).
// In più: salto v2->v3 esplicito e downgrade controllato (DB più nuovo
// dell'app: deve fallire senza toccare i dati, non aprirsi in silenzio).

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tempDir = Directory.systemTemp.createTempSync('scripta_migration_');
    dbPath = p.join(tempDir.path, 'scripta.db');
    AppDatabase.debugDatabasePathOverride = dbPath;
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {
      // Su Windows il file può restare bloccato un istante: è un temporaneo.
    }
  });

  Future<Object?> pragma(Database db, String name) async =>
      (await db.rawQuery('PRAGMA $name')).first.values.first;

  Future<Set<String>> columnNames(Database db, String table) async =>
      (await db.rawQuery('PRAGMA table_info($table)'))
          .map((r) => r['name'] as String)
          .toSet();

  /// Schema v1 completo: niente `dirty` (v2), niente indici tombstone (v3),
  /// niente `order_index` su folders (v4), niente attachments (v5).
  Future<void> createV1() async {
    final v1 = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE folders (
              id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT,
              is_expanded INTEGER NOT NULL DEFAULT 1,
              updated_at INTEGER NOT NULL, deleted_at INTEGER)
          ''');
          await db.execute(
            'CREATE INDEX idx_folders_parent ON folders(parent_id)',
          );
          await db.execute(
            'CREATE INDEX idx_folders_updated ON folders(updated_at)',
          );
          await db.execute('''
            CREATE TABLE notes (
              id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '',
              content TEXT NOT NULL DEFAULT '', folder_id TEXT,
              is_favorite INTEGER NOT NULL DEFAULT 0,
              is_pinned INTEGER NOT NULL DEFAULT 0,
              order_index INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              deleted_at INTEGER)
          ''');
          await db.execute('CREATE INDEX idx_notes_folder ON notes(folder_id)');
          await db.execute(
            'CREATE INDEX idx_notes_updated ON notes(updated_at)',
          );
          await db.execute('''
            CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)
          ''');
        },
      ),
    );
    // Cursore di sync: tutto ciò che ha updated_at <= 5000 è già sul server.
    await v1.insert('sync_meta', {'key': 'last_synced_at', 'value': '5000'});
    await v1.insert('sync_meta', {'key': 'altro_stato', 'value': 'conservami'});
    // Gerarchia root > figlia, più una cartella tombstone già sincronizzata.
    await v1.insert('folders', {
      'id': 'root',
      'name': 'Radice',
      'parent_id': null,
      'is_expanded': 0,
      'updated_at': 4000,
      'deleted_at': null,
    });
    await v1.insert('folders', {
      'id': 'child',
      'name': 'Figlia',
      'parent_id': 'root',
      'is_expanded': 1,
      'updated_at': 6000, // dopo il cursore: da inviare
      'deleted_at': null,
    });
    await v1.insert('folders', {
      'id': 'gone-folder',
      'name': 'Cancellata',
      'parent_id': null,
      'is_expanded': 1,
      'updated_at': 3000,
      'deleted_at': 3500,
    });
    await v1.insert('notes', {
      'id': 'old-note',
      'title': 'Vecchia',
      'content': 'già sul server',
      'folder_id': 'child',
      'is_favorite': 1,
      'is_pinned': 0,
      'order_index': 7,
      'created_at': 1000,
      'updated_at': 4000,
      'deleted_at': null,
    });
    await v1.insert('notes', {
      'id': 'new-note',
      'title': 'Nuova',
      'content': 'mai inviata — con unicode ✓',
      'folder_id': null,
      'is_favorite': 0,
      'is_pinned': 1,
      'order_index': 3,
      'created_at': 5500,
      'updated_at': 6000,
      'deleted_at': null,
    });
    await v1.insert('notes', {
      'id': 'gone-note',
      'title': 'Tombstone',
      'content': '',
      'folder_id': 'root',
      'is_favorite': 0,
      'is_pinned': 0,
      'order_index': 0,
      'created_at': 1000,
      'updated_at': 6500, // cancellazione non ancora propagata
      'deleted_at': 6500,
    });
    await v1.close();
  }

  test('catena v1 -> corrente: dati, dirty, indici, PRAGMA', () async {
    await createV1();

    final db = await AppDatabase.instance.db;

    expect(await pragma(db, 'user_version'), 6);
    expect(
      (await pragma(db, 'journal_mode') as String).toLowerCase(),
      'wal',
      reason: 'WAL deve essere davvero attivo, non solo richiesto',
    );
    expect(await pragma(db, 'foreign_keys'), 1);
    expect(await pragma(db, 'synchronous'), 1); // NORMAL
    expect(await pragma(db, 'busy_timeout'), 5000);
    expect(await pragma(db, 'integrity_check'), 'ok');
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);

    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%'",
    )).map((r) => r['name']).toSet();
    expect(tables, {'folders', 'notes', 'sync_meta', 'attachments'});

    final indexes = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    )).map((r) => r['name']).toSet();
    expect(
      indexes,
      containsAll(<String>{
        'idx_folders_parent',
        'idx_folders_updated',
        'idx_notes_folder',
        'idx_notes_updated',
        'idx_notes_dirty',
        'idx_folders_dirty',
        'idx_notes_tombstones',
        'idx_folders_tombstones',
        'idx_attachments_folder',
        'idx_attachments_dirty',
        'idx_attachments_sha',
      }),
    );

    expect(
      await columnNames(db, 'folders'),
      containsAll(<String>{'dirty', 'order_index'}),
    );
    expect(
      await columnNames(db, 'notes'),
      containsAll(<String>{'dirty', 'content_hash', 'content_bytes'}),
    );
    expect(
      await columnNames(db, 'attachments'),
      containsAll(<String>{'sha256', 'upload_state', 'dirty'}),
    );
    // La tabella allegati nasce vuota: nessuna riga inventata dalla migrazione.
    expect(await db.query('attachments'), isEmpty);

    // Dati intatti, gerarchia e tombstone compresi.
    final folders = {
      for (final r in await db.query('folders')) r['id'] as String: r,
    };
    expect(folders.keys.toSet(), {'root', 'child', 'gone-folder'});
    expect(folders['child']!['parent_id'], 'root');
    expect(folders['root']!['is_expanded'], 0);
    expect(folders['gone-folder']!['deleted_at'], 3500);
    // order_index (v4) parte da 0 per le cartelle esistenti.
    expect(folders.values.every((r) => r['order_index'] == 0), isTrue);
    // dirty (v2) ricalcolato dal cursore: solo updated_at > 5000.
    expect(folders['root']!['dirty'], 0);
    expect(folders['child']!['dirty'], 1);
    expect(folders['gone-folder']!['dirty'], 0);

    final notes = {for (final r in await db.query('notes')) r['id'] as String: r};
    expect(notes.keys.toSet(), {'old-note', 'new-note', 'gone-note'});
    expect(notes['old-note']!['content'], 'già sul server');
    expect(notes['old-note']!['is_favorite'], 1);
    expect(notes['old-note']!['order_index'], 7);
    expect(notes['new-note']!['content'], 'mai inviata — con unicode ✓');
    expect(notes['new-note']!['is_pinned'], 1);
    expect(notes['gone-note']!['deleted_at'], 6500);
    expect(notes['old-note']!['dirty'], 0);
    expect(notes['new-note']!['dirty'], 1);
    expect(
      notes['gone-note']!['dirty'],
      1,
      reason: 'la cancellazione non propagata deve restare da inviare',
    );

    // Impronta (v6): la catena non fa backfill, resta NULL per tutte
    // (sconosciuta, mai "uguale, saltala": vedi note_content_hash.dart).
    expect(
      notes.values.every(
        (r) => r['content_hash'] == null && r['content_bytes'] == null,
      ),
      isTrue,
    );

    // sync_meta sopravvive alla catena, cursore incluso.
    final meta = {
      for (final r in await db.query('sync_meta'))
        r['key'] as String: r['value'],
    };
    expect(meta['last_synced_at'], '5000');
    expect(meta['altro_stato'], 'conservami');
  });

  test('salto v2 -> v3: indici parziali tombstone creati, dati intatti',
      () async {
    final v2 = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE folders (
              id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT,
              is_expanded INTEGER NOT NULL DEFAULT 1,
              updated_at INTEGER NOT NULL, deleted_at INTEGER,
              dirty INTEGER NOT NULL DEFAULT 1)
          ''');
          await db.execute('''
            CREATE TABLE notes (
              id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '',
              content TEXT NOT NULL DEFAULT '', folder_id TEXT,
              is_favorite INTEGER NOT NULL DEFAULT 0,
              is_pinned INTEGER NOT NULL DEFAULT 0,
              order_index INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              deleted_at INTEGER, dirty INTEGER NOT NULL DEFAULT 1)
          ''');
          await db.execute('''
            CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)
          ''');
          await db.insert('notes', {
            'id': 'tomb',
            'title': 'x',
            'content': '',
            'created_at': 1,
            'updated_at': 2,
            'deleted_at': 3,
            'dirty': 0,
          });
        },
      ),
    );
    await v2.close();

    final db = await AppDatabase.instance.db;
    expect(await pragma(db, 'user_version'), 6);

    final tombstoneIndexes = await db.rawQuery(
      "SELECT name, sql FROM sqlite_master WHERE type = 'index' "
      "AND name LIKE '%tombstones'",
    );
    expect(tombstoneIndexes.map((r) => r['name']).toSet(), {
      'idx_notes_tombstones',
      'idx_folders_tombstones',
    });
    for (final row in tombstoneIndexes) {
      expect(
        (row['sql'] as String).toUpperCase(),
        contains('WHERE DELETED_AT IS NOT NULL'),
        reason: 'gli indici tombstone devono restare parziali (v3)',
      );
    }
    final note = (await db.query('notes')).single;
    expect(note['id'], 'tomb');
    expect(note['deleted_at'], 3);
    expect(note['dirty'], 0, reason: 'il dirty esistente non va ricalcolato');
  });

  test('downgrade: DB più nuovo dell\'app fallisce senza toccare i dati',
      () async {
    // Un DB "del futuro" (versione 7) con una nota: aprirlo con l'app
    // (versione 6) non deve riuscire in silenzio né azzerare user_version.
    final future = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 7,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE notes (
              id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '',
              content TEXT NOT NULL DEFAULT '', folder_id TEXT,
              is_favorite INTEGER NOT NULL DEFAULT 0,
              is_pinned INTEGER NOT NULL DEFAULT 0,
              order_index INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              deleted_at INTEGER, dirty INTEGER NOT NULL DEFAULT 1)
          ''');
          await db.insert('notes', {
            'id': 'futura',
            'title': 'Dal futuro',
            'content': 'non perdere',
            'created_at': 1,
            'updated_at': 2,
          });
        },
      ),
    );
    await future.close();

    await expectLater(
      AppDatabase.instance.db,
      // `onDatabaseVersionChangeError` di sqflite lancia ArgumentError:
      // DatabaseException è riservata agli errori nativi SQLite.
      throwsA(isA<ArgumentError>()),
      reason: 'il downgrade deve essere un errore esplicito e controllato',
    );

    // I dati sono ancora lì e la versione non è stata riscritta: una
    // versione dell'app abbastanza nuova potrà ancora aprirlo.
    final reopened = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(version: 7),
    );
    expect(await pragma(reopened, 'user_version'), 7);
    final rows = await reopened.query('notes');
    expect(rows.single['content'], 'non perdere');
    await reopened.close();
  });
}
