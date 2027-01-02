import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:sqflite/sqflite.dart';

// Area 1 (schema/migrazione) dell'opzione A "impronta note": schema v6.
//
// La migrazione v5 -> v6 aggiunge SOLO le colonne nullable
// `content_hash`/`content_bytes` a `notes`, senza backfill: le note
// esistenti devono restare intatte campo per campo (dirty e updated_at
// inclusi, così la migrazione non genera traffico di sync) con impronta
// NULL, che per il contratto (note_content_hash.dart) significa
// "sconosciuta: ricalcola e controlla", mai "uguale, saltala". Hashare
// l'intera libreria in migrazione bloccherebbe l'avvio: il riempimento
// avviene fuori, in background.
//
// Copertura: DB v5 realistico con dati veri -> apertura AppDatabase;
// installazione nuova direttamente in v6; riapertura idempotente.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    tempDir = Directory.systemTemp.createTempSync('scripta_notehash_');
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

  /// Colonne di `notes` da PRAGMA table_info, indicizzate per nome.
  Future<Map<String, Map<String, Object?>>> noteColumns(Database db) async => {
    for (final r in await db.rawQuery('PRAGMA table_info(notes)'))
      r['name'] as String: r,
  };

  void expectFingerprintColumns(Map<String, Map<String, Object?>> columns) {
    final hash = columns[noteContentHashColumn];
    final bytes = columns[noteContentBytesColumn];
    expect(hash, isNotNull, reason: 'colonna content_hash assente');
    expect(bytes, isNotNull, reason: 'colonna content_bytes assente');
    expect((hash!['type'] as String).toUpperCase(), 'TEXT');
    expect((bytes!['type'] as String).toUpperCase(), 'INTEGER');
    // Nullable e senza DEFAULT: NULL è lo stato "impronta sconosciuta".
    expect(hash['notnull'], 0);
    expect(bytes['notnull'], 0);
    expect(hash['dflt_value'], isNull);
    expect(bytes['dflt_value'], isNull);
  }

  /// Schema v5 esatto dell'onCreate precedente (folders con order_index e
  /// dirty, notes con dirty, attachments, sync_meta, indici tombstone),
  /// popolato con dati realistici.
  Future<void> createV5WithData() async {
    final v5 = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 5,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE folders (
              id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT,
              is_expanded INTEGER NOT NULL DEFAULT 1,
              order_index INTEGER NOT NULL DEFAULT 0,
              updated_at INTEGER NOT NULL, deleted_at INTEGER,
              dirty INTEGER NOT NULL DEFAULT 1)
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
              deleted_at INTEGER, dirty INTEGER NOT NULL DEFAULT 1)
          ''');
          await db.execute('CREATE INDEX idx_notes_folder ON notes(folder_id)');
          await db.execute(
            'CREATE INDEX idx_notes_updated ON notes(updated_at)',
          );
          await db.execute('CREATE INDEX idx_notes_dirty ON notes(dirty)');
          await db.execute('CREATE INDEX idx_folders_dirty ON folders(dirty)');
          await db.execute(
            'CREATE INDEX idx_notes_tombstones ON notes(id) '
            'WHERE deleted_at IS NOT NULL',
          );
          await db.execute(
            'CREATE INDEX idx_folders_tombstones ON folders(id) '
            'WHERE deleted_at IS NOT NULL',
          );
          await db.execute('''
            CREATE TABLE attachments (
              id TEXT PRIMARY KEY, name TEXT NOT NULL, folder_id TEXT,
              kind TEXT NOT NULL, mime TEXT NOT NULL,
              size_bytes INTEGER NOT NULL, sha256 TEXT NOT NULL,
              is_favorite INTEGER NOT NULL DEFAULT 0,
              is_pinned INTEGER NOT NULL DEFAULT 0,
              created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
              deleted_at INTEGER, dirty INTEGER NOT NULL DEFAULT 1,
              upload_state INTEGER NOT NULL DEFAULT 0)
          ''');
          await db.execute('''
            CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)
          ''');
        },
      ),
    );
    await v5.insert('sync_meta', {'key': 'local_library_v1', 'value': '1'});
    await v5.insert('sync_meta', {'key': 'last_synced_at', 'value': '5000'});
    await v5.insert('folders', {
      'id': 'folder-1',
      'name': 'Lavoro',
      'parent_id': null,
      'is_expanded': 1,
      'order_index': 2,
      'updated_at': 4000,
      'deleted_at': null,
      'dirty': 0,
    });
    await v5.insert('notes', {
      'id': 'nota-pulita',
      'title': 'Già sincronizzata',
      'content': '# Titolo\n\nContenuto con unicode ✓ e àèéìòù.\n',
      'folder_id': 'folder-1',
      'is_favorite': 1,
      'is_pinned': 0,
      'order_index': 7,
      'created_at': 1000,
      'updated_at': 4000,
      'deleted_at': null,
      'dirty': 0,
    });
    await v5.insert('notes', {
      'id': 'nota-sporca',
      'title': 'Mai inviata',
      'content': 'bozza locale',
      'folder_id': null,
      'is_favorite': 0,
      'is_pinned': 1,
      'order_index': 3,
      'created_at': 5500,
      'updated_at': 6000,
      'deleted_at': null,
      'dirty': 1,
    });
    await v5.insert('notes', {
      'id': 'nota-vuota',
      'title': '',
      'content': '',
      'folder_id': null,
      'is_favorite': 0,
      'is_pinned': 0,
      'order_index': 0,
      'created_at': 2000,
      'updated_at': 2000,
      'deleted_at': null,
      'dirty': 0,
    });
    await v5.insert('notes', {
      'id': 'nota-tombstone',
      'title': 'Cancellata',
      'content': 'vecchio contenuto',
      'folder_id': 'folder-1',
      'is_favorite': 0,
      'is_pinned': 0,
      'order_index': 1,
      'created_at': 1000,
      'updated_at': 6500,
      'deleted_at': 6500,
      'dirty': 1,
    });
    await v5.insert('attachments', {
      'id': 'att-1',
      'name': 'doc.pdf',
      'folder_id': 'folder-1',
      'kind': 'pdf',
      'mime': 'application/pdf',
      'size_bytes': 12345,
      'sha256': 'a' * 64,
      'is_favorite': 0,
      'is_pinned': 0,
      'created_at': 3000,
      'updated_at': 3000,
      'deleted_at': null,
      'dirty': 0,
      'upload_state': 0,
    });
    await v5.close();
  }

  test(
    'v5 -> v6: colonne aggiunte NULL, nessun backfill, dati intatti',
    () async {
      await createV5WithData();

      final db = await AppDatabase.instance.db;

      expect(await pragma(db, 'user_version'), 6);
      expect(await pragma(db, 'integrity_check'), 'ok');
      expectFingerprintColumns(await noteColumns(db));

      final notes = {
        for (final r in await db.query('notes')) r['id'] as String: r,
      };
      expect(notes.keys.toSet(), {
        'nota-pulita',
        'nota-sporca',
        'nota-vuota',
        'nota-tombstone',
      });
      // Nessun backfill: ogni impronta resta NULL (sconosciuta), anche
      // quella della nota vuota e del tombstone.
      for (final note in notes.values) {
        expect(note[noteContentHashColumn], isNull, reason: '${note['id']}');
        expect(note[noteContentBytesColumn], isNull, reason: '${note['id']}');
        expect(
          isValidNoteFingerprint(
            note[noteContentHashColumn] as String?,
            note[noteContentBytesColumn] as int?,
          ),
          isFalse,
          reason: 'NULL deve risultare non valido: mai saltare la nota',
        );
      }
      // Campo per campo: la migrazione non tocca le righe esistenti.
      expect(notes['nota-pulita']!['title'], 'Già sincronizzata');
      expect(
        notes['nota-pulita']!['content'],
        '# Titolo\n\nContenuto con unicode ✓ e àèéìòù.\n',
      );
      expect(notes['nota-pulita']!['folder_id'], 'folder-1');
      expect(notes['nota-pulita']!['is_favorite'], 1);
      expect(notes['nota-pulita']!['order_index'], 7);
      expect(notes['nota-pulita']!['created_at'], 1000);
      expect(notes['nota-pulita']!['updated_at'], 4000);
      expect(notes['nota-pulita']!['dirty'], 0);
      expect(notes['nota-sporca']!['content'], 'bozza locale');
      expect(notes['nota-sporca']!['is_pinned'], 1);
      expect(notes['nota-sporca']!['updated_at'], 6000);
      expect(notes['nota-sporca']!['dirty'], 1);
      expect(notes['nota-vuota']!['content'], '');
      expect(notes['nota-tombstone']!['deleted_at'], 6500);
      expect(
        notes['nota-tombstone']!['dirty'],
        1,
        reason: 'la cancellazione non propagata deve restare da inviare',
      );

      // Il resto dello schema/dati v5 sopravvive invariato.
      final folder = (await db.query('folders')).single;
      expect(folder['name'], 'Lavoro');
      expect(folder['order_index'], 2);
      expect(folder['dirty'], 0);
      final attachment = (await db.query('attachments')).single;
      expect(attachment['sha256'], 'a' * 64);
      expect(attachment['size_bytes'], 12345);
      final meta = {
        for (final r in await db.query('sync_meta'))
          r['key'] as String: r['value'],
      };
      expect(meta, {'local_library_v1': '1', 'last_synced_at': '5000'});
    },
  );

  test('installazione nuova: nasce v6 con le colonne impronta', () async {
    final db = await AppDatabase.instance.db;

    expect(await pragma(db, 'user_version'), 6);
    expect(await pragma(db, 'integrity_check'), 'ok');
    expectFingerprintColumns(await noteColumns(db));
    expect(await db.query('notes'), isEmpty);

    // Una nota inserita senza impronta resta NULL (sconosciuta); una con
    // impronta da contratto si rilegge identica e valida.
    await db.insert('notes', {
      'id': 'senza-impronta',
      'title': 'x',
      'content': 'ciao',
      'created_at': 1,
      'updated_at': 2,
    });
    const content = 'contenuto ✓ con unicode';
    final fingerprint = computeNoteContentFingerprint(content);
    await db.insert('notes', {
      'id': 'con-impronta',
      'title': 'y',
      'content': content,
      'created_at': 1,
      'updated_at': 2,
      noteContentHashColumn: fingerprint.hash,
      noteContentBytesColumn: fingerprint.bytes,
    });

    final notes = {
      for (final r in await db.query('notes')) r['id'] as String: r,
    };
    expect(notes['senza-impronta']![noteContentHashColumn], isNull);
    expect(notes['senza-impronta']![noteContentBytesColumn], isNull);
    expect(notes['con-impronta']![noteContentHashColumn], fingerprint.hash);
    expect(notes['con-impronta']![noteContentBytesColumn], fingerprint.bytes);
    expect(
      isValidNoteFingerprint(
        notes['con-impronta']![noteContentHashColumn] as String?,
        notes['con-impronta']![noteContentBytesColumn] as int?,
      ),
      isTrue,
    );
  });

  test('riapertura v6: idempotente, impronte e dati conservati', () async {
    await createV5WithData();
    var db = await AppDatabase.instance.db;
    // Simula il riempimento fuori migrazione di una sola nota.
    final content =
        (await db.query(
              'notes',
              where: 'id = ?',
              whereArgs: ['nota-pulita'],
            )).single['content']
            as String;
    final fingerprint = computeNoteContentFingerprint(content);
    await db.update(
      'notes',
      {
        noteContentHashColumn: fingerprint.hash,
        noteContentBytesColumn: fingerprint.bytes,
      },
      where: 'id = ?',
      whereArgs: ['nota-pulita'],
    );
    await AppDatabase.instance.close();

    db = await AppDatabase.instance.db;
    expect(await pragma(db, 'user_version'), 6);
    expectFingerprintColumns(await noteColumns(db));
    final notes = {
      for (final r in await db.query('notes')) r['id'] as String: r,
    };
    expect(notes.length, 4);
    expect(notes['nota-pulita']![noteContentHashColumn], fingerprint.hash);
    expect(notes['nota-pulita']![noteContentBytesColumn], fingerprint.bytes);
    expect(notes['nota-sporca']![noteContentHashColumn], isNull);
    expect(notes['nota-sporca']!['dirty'], 1);
  });
}
