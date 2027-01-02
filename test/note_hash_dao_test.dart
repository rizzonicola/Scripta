import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:scripta/core/database/notes_dao.dart';

NoteRow _note(
  String id, {
  String title = 't',
  String content = '',
  String? folderId,
  int createdAt = 1,
  int updatedAt = 1000,
  int? deletedAt,
  String? contentHash,
  int? contentBytes,
}) => NoteRow(
  id: id,
  title: title,
  content: content,
  folderId: folderId,
  isFavorite: false,
  isPinned: false,
  orderIndex: 0,
  createdAt: createdAt,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
  contentHash: contentHash,
  contentBytes: contentBytes,
);

void main() {
  group('NoteRow impronta', () {
    test('toMap non include mai le colonne impronta', () {
      final row = _note(
        'a',
        content: 'x',
        contentHash: 'f' * 64,
        contentBytes: 1,
      );
      expect(row.toMap(), isNot(contains(noteContentHashColumn)));
      expect(row.toMap(), isNot(contains(noteContentBytesColumn)));
    });

    test('copyWith: cambio contenuto azzera impronta non esplicita', () {
      final fp = computeNoteContentFingerprint('vecchio');
      final row = _note(
        'a',
        content: 'vecchio',
        contentHash: fp.hash,
        contentBytes: fp.bytes,
      );
      expect(row.fingerprint, fp);

      // Contenuto cambiato senza impronta esplicita: niente valore ben
      // formato ma stantio del vecchio contenuto.
      final changed = row.copyWith(content: 'nuovo contenuto');
      expect(changed.content, 'nuovo contenuto');
      expect(changed.contentHash, isNull);
      expect(changed.contentBytes, isNull);
      expect(changed.fingerprint, isNull);

      // Contenuto invariato (metadati soli, o stesso valore esplicito):
      // l'impronta attuale si conserva.
      expect(row.copyWith(title: 'altro').fingerprint, fp);
      expect(row.copyWith(content: 'vecchio').fingerprint, fp);

      // Impronta esplicita con contenuto cambiato: vince quella passata.
      final fpNew = computeNoteContentFingerprint('nuovo contenuto');
      final explicit = row.copyWith(
        content: 'nuovo contenuto',
        contentHash: fpNew.hash,
        contentBytes: fpNew.bytes,
      );
      expect(explicit.fingerprint, fpNew);

      // Solo metà impronta esplicita: l'altra metà non sopravvive dal
      // vecchio contenuto, quindi fingerprint resta null.
      final halfHash = row.copyWith(
        content: 'nuovo contenuto',
        contentHash: fpNew.hash,
      );
      expect(halfHash.contentHash, fpNew.hash);
      expect(halfHash.contentBytes, isNull);
      expect(halfHash.fingerprint, isNull);
      final halfBytes = row.copyWith(
        content: 'nuovo contenuto',
        contentBytes: fpNew.bytes,
      );
      expect(halfBytes.contentHash, isNull);
      expect(halfBytes.contentBytes, fpNew.bytes);
      expect(halfBytes.fingerprint, isNull);

      // Null esplicito azzera anche a contenuto invariato.
      final cleared = row.copyWith(contentHash: null, contentBytes: null);
      expect(cleared.fingerprint, isNull);
    });

    test(
      'fromMap legge le colonne se presenti, null se assenti o malformate',
      () {
        final base = _note('a', content: 'x').toMap();
        final withHash = NoteRow.fromMap({
          ...base,
          noteContentHashColumn: 'a' * 64,
          noteContentBytesColumn: 1,
        });
        expect(withHash.contentHash, 'a' * 64);
        expect(withHash.contentBytes, 1);
        expect(withHash.fingerprint, isNotNull);

        final missing = NoteRow.fromMap(base);
        expect(missing.contentHash, isNull);
        expect(missing.contentBytes, isNull);
        expect(missing.fingerprint, isNull);

        final malformed = NoteRow.fromMap({
          ...base,
          noteContentHashColumn: 42,
          noteContentBytesColumn: 'uno',
        });
        expect(malformed.contentHash, isNull);
        expect(malformed.contentBytes, isNull);
        expect(malformed.fingerprint, isNull);

        final invalid = _note('a', contentHash: 'XYZ', contentBytes: -1);
        expect(invalid.fingerprint, isNull);
      },
    );
  });

  group('NotesDao impronta', () {
    late NotesDao dao;

    setUp(() async {
      AppDatabase.ensureFactoryInitialized();
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = p.join(
        Directory.systemTemp.path,
        'scripta_note_hash_${DateTime.now().microsecondsSinceEpoch}.db',
      );
      dao = NotesDao(
        conflictIdGenerator: () => 'conflict-copy',
        nowMillis: () => 9000,
      );
      // Schema v6 (area 1, in parallelo): qui le colonne si aggiungono solo
      // se mancano, così il test vale prima e dopo il merge dello schema.
      final db = await AppDatabase.instance.db;
      final cols = await db.rawQuery('PRAGMA table_info(notes)');
      final names = {for (final c in cols) c['name'] as String};
      if (!names.contains(noteContentHashColumn)) {
        await db.execute(
          'ALTER TABLE notes ADD COLUMN $noteContentHashColumn TEXT',
        );
      }
      if (!names.contains(noteContentBytesColumn)) {
        await db.execute(
          'ALTER TABLE notes ADD COLUMN $noteContentBytesColumn INTEGER',
        );
      }
    });

    tearDown(() async {
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = null;
    });

    Future<void> expectFingerprint(String id, String content) async {
      final row = await dao.getById(id);
      expect(row, isNotNull, reason: id);
      expect(
        row!.fingerprint,
        computeNoteContentFingerprint(content),
        reason: id,
      );
    }

    test('upsert ricalcola ignorando valori passati stantii', () async {
      await dao.upsert(
        _note(
          'a',
          content: 'città ☕',
          contentHash: 'f' * 64,
          contentBytes: 999,
        ),
      );
      await expectFingerprint('a', 'città ☕');
      final row = await dao.getById('a');
      expect(row!.contentBytes, 10); // byte UTF-8, non caratteri
    });

    test('upsert di soli metadati lascia la stessa impronta', () async {
      await dao.upsert(_note('a', content: 'testo'));
      final before = (await dao.getById('a'))!.fingerprint;
      await dao.upsert(
        _note('a', title: 'nuovo', content: 'testo', updatedAt: 2000),
      );
      expect((await dao.getById('a'))!.fingerprint, before);
    });

    test('upsertBatch e upsertCleanBatch ricalcolano ogni riga', () async {
      await dao.upsertBatch([
        _note('a', content: 'uno', contentHash: 'f' * 64, contentBytes: 1),
        _note('b', content: ''),
      ]);
      await dao.upsertCleanBatch(
        [_note('c', content: 'tre'), _note('d', content: 'quattro')],
        dirtyIds: {'d'},
      );
      await expectFingerprint('a', 'uno');
      await expectFingerprint('b', '');
      await expectFingerprint('c', 'tre');
      await expectFingerprint('d', 'quattro');
      expect((await dao.dirtyIds()), {'a', 'b', 'd'});
    });

    test('applyRemoteLWWBatch ricalcola remoto e copia di conflitto', () async {
      await dao.upsert(_note('a', title: 'locale', content: 'versione locale'));
      await dao.applyRemoteLWWBatch([
        _note(
          'a',
          title: 'remoto',
          content: 'versione remota',
          updatedAt: 2000,
        ),
        _note('nuova', content: 'dal server', updatedAt: 2000),
      ]);
      await expectFingerprint('a', 'versione remota');
      await expectFingerprint('nuova', 'dal server');
      // Copia di conflitto: contenuto locale preservato, impronta sua.
      await expectFingerprint('conflict-copy', 'versione locale');
      expect(await dao.dirtyIds(), {'conflict-copy'});
    });

    test('replaceId include e ricalcola le colonne', () async {
      await dao.upsert(_note('old', content: 'contenuto'));
      final db = await AppDatabase.instance.db;
      // Simula impronta assente/stantia sulla riga vecchia.
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = NULL, '
        '$noteContentBytesColumn = NULL WHERE id = ?',
        ['old'],
      );
      await dao.replaceId('old', 'new');
      expect(await dao.getById('old'), isNull);
      await expectFingerprint('new', 'contenuto');
      expect(await dao.dirtyIds(), {'new'});
    });

    test(
      'softDeleteByFolders e markSynced non toccano impronta valida',
      () async {
        await dao.upsertBatch([
          _note('a', content: 'in cartella', folderId: 'f1'),
          _note('b', content: 'fuori'),
        ]);
        final fpA = (await dao.getById('a'))!.fingerprint;
        final fpB = (await dao.getById('b'))!.fingerprint;

        await dao.markSynced([
          _note('a', content: 'in cartella', folderId: 'f1'),
          _note('b', content: 'fuori'),
        ]);
        expect(await dao.dirtyIds(), isEmpty);
        expect((await dao.getById('a'))!.fingerprint, fpA);
        expect((await dao.getById('b'))!.fingerprint, fpB);

        final db = await AppDatabase.instance.db;
        await db.transaction(
          (txn) => dao.softDeleteByFoldersInTransaction(txn, ['f1'], 5000),
        );
        final deleted = await dao.getById('a');
        expect(deleted!.deletedAt, 5000);
        expect(deleted.fingerprint, fpA);
        expect(await dao.dirtyIds(), {'a'});
      },
    );

    test(
      'metadati senza contenuto: tutte le righe, tombstone inclusi',
      () async {
        await dao.upsertBatch([
          _note('a', content: 'x'),
          _note('gone', content: 'y', deletedAt: 10),
        ]);
        await dao.markSynced([_note('a', content: 'x')]);

        final meta = await dao.getAllMetaIncludingDeleted();
        expect(meta.map((m) => m.id).toSet(), {'a', 'gone'});
        final a = meta.singleWhere((m) => m.id == 'a');
        expect(a.dirty, isFalse);
        expect(a.fingerprint, computeNoteContentFingerprint('x'));
        final gone = meta.singleWhere((m) => m.id == 'gone');
        expect(gone.isDeleted, isTrue);
        expect(gone.dirty, isTrue);

        final subset = await dao.getMetaByIds(['gone', 'inesistente']);
        expect(subset.map((m) => m.id), ['gone']);
        expect(await dao.getMetaByIds(const []), isEmpty);
      },
    );

    test(
      'contenuti per insieme id: vuota presente, inesistente assente',
      () async {
        await dao.upsertBatch([
          _note('a', content: 'testo'),
          _note('vuota', content: ''),
        ]);
        final contents = await dao.getContentsByIds(['a', 'vuota', 'nope']);
        expect(contents, {'a': 'testo', 'vuota': ''});
        expect(await dao.getContentsByIds(const []), isEmpty);
      },
    );

    test('fallback dati mancanti: impronta null, poi riparata', () async {
      final db = await AppDatabase.instance.db;
      // Riga pre-v6 / mai verificata: colonne NULL.
      await db.insert('notes', {
        ..._note('legacy', content: 'vecchio').toMap(),
        'dirty': 0,
      });
      final meta = (await dao.getMetaByIds(['legacy'])).single;
      expect(meta.fingerprint, isNull);
      expect((await dao.getById('legacy'))!.fingerprint, isNull);

      final chunk = await dao.noteHashCheckChunk();
      expect(chunk.single.storedFingerprint, isNull);

      expect(
        await dao.repairFingerprintIfContentUnchanged('legacy', 'vecchio'),
        isTrue,
      );
      await expectFingerprint('legacy', 'vecchio');
      expect(await dao.dirtyIds(), isEmpty); // riparazione non sporca
    });

    test(
      'write-back protetto: contenuto cambiato => nessuna scrittura',
      () async {
        await dao.upsert(_note('a', content: 'letto', updatedAt: 1000));
        await dao.markSynced([_note('a', content: 'letto')]);
        // L'utente modifica dopo la lettura del sync/verificatore.
        await dao.upsert(_note('a', content: 'modificato', updatedAt: 2000));

        expect(
          await dao.repairFingerprintIfContentUnchanged('a', 'letto'),
          isFalse,
        );
        // Impronta resta quella del contenuto corrente, dirty/updated intatti.
        await expectFingerprint('a', 'modificato');
        expect((await dao.getById('a'))!.updatedAt, 2000);
        expect(await dao.dirtyIds(), {'a'});

        expect(
          await dao.repairFingerprintIfContentUnchanged('inesistente', 'x'),
          isFalse,
        );
      },
    );

    test(
      'chunk verificatore keyset: ordine, paginazione, valori salvati',
      () async {
        await dao.upsertBatch([
          for (final id in ['c', 'a', 'e', 'b', 'd'])
            _note(id, content: 'contenuto $id'),
        ]);
        final db = await AppDatabase.instance.db;
        await db.rawUpdate(
          'UPDATE notes SET $noteContentHashColumn = ?, '
          '$noteContentBytesColumn = ? WHERE id = ?',
          ['stantia', -3, 'b'],
        );

        final first = await dao.noteHashCheckChunk(limit: 2);
        expect(first.map((r) => r.id), ['a', 'b']);
        expect(first[1].storedHash, 'stantia');
        expect(first[1].storedFingerprint, isNull);
        expect(
          first[0].storedFingerprint,
          computeNoteContentFingerprint('contenuto a'),
        );

        final second = await dao.noteHashCheckChunk(
          afterId: first.last.id,
          limit: 2,
        );
        expect(second.map((r) => r.id), ['c', 'd']);
        final third = await dao.noteHashCheckChunk(
          afterId: second.last.id,
          limit: 2,
        );
        expect(third.map((r) => r.id), ['e']);
        expect(await dao.noteHashCheckChunk(afterId: 'e', limit: 2), isEmpty);
        await expectLater(
          dao.noteHashCheckChunk(limit: 0),
          throwsArgumentError,
        );

        // Riparazione della riga stantia senza toccare dirty/updated_at.
        await dao.markSynced([_note('b', content: 'contenuto b')]);
        expect(
          await dao.repairFingerprintIfContentUnchanged('b', 'contenuto b'),
          isTrue,
        );
        await expectFingerprint('b', 'contenuto b');
        expect((await dao.getById('b'))!.updatedAt, 1000);
        expect(await dao.dirtyIds(), isNot(contains('b')));
      },
    );
  });
}
