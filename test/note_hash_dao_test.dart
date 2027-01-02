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

/// Impronta salvata letta dalle colonne (NoteRow non espone più un
/// getter: in produzione la legge solo NoteMetaRow).
NoteContentFingerprint? _storedFingerprint(NoteRow row) =>
    isValidNoteFingerprint(row.contentHash, row.contentBytes)
    ? NoteContentFingerprint(hash: row.contentHash!, bytes: row.contentBytes!)
    : null;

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
      expect(_storedFingerprint(row), fp);

      // Contenuto cambiato senza impronta esplicita: niente valore ben
      // formato ma stantio del vecchio contenuto.
      final changed = row.copyWith(content: 'nuovo contenuto');
      expect(changed.content, 'nuovo contenuto');
      expect(changed.contentHash, isNull);
      expect(changed.contentBytes, isNull);
      expect(_storedFingerprint(changed), isNull);

      // Contenuto invariato (metadati soli, o stesso valore esplicito):
      // l'impronta attuale si conserva.
      expect(_storedFingerprint(row.copyWith(title: 'altro')), fp);
      expect(_storedFingerprint(row.copyWith(content: 'vecchio')), fp);

      // Impronta esplicita con contenuto cambiato: vince quella passata.
      final fpNew = computeNoteContentFingerprint('nuovo contenuto');
      final explicit = row.copyWith(
        content: 'nuovo contenuto',
        contentHash: fpNew.hash,
        contentBytes: fpNew.bytes,
      );
      expect(_storedFingerprint(explicit), fpNew);

      // Solo metà impronta esplicita: l'altra metà non sopravvive dal
      // vecchio contenuto, quindi fingerprint resta null.
      final halfHash = row.copyWith(
        content: 'nuovo contenuto',
        contentHash: fpNew.hash,
      );
      expect(halfHash.contentHash, fpNew.hash);
      expect(halfHash.contentBytes, isNull);
      expect(_storedFingerprint(halfHash), isNull);
      final halfBytes = row.copyWith(
        content: 'nuovo contenuto',
        contentBytes: fpNew.bytes,
      );
      expect(halfBytes.contentHash, isNull);
      expect(halfBytes.contentBytes, fpNew.bytes);
      expect(_storedFingerprint(halfBytes), isNull);

      // Null esplicito azzera anche a contenuto invariato.
      final cleared = row.copyWith(contentHash: null, contentBytes: null);
      expect(_storedFingerprint(cleared), isNull);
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
        expect(_storedFingerprint(withHash), isNotNull);

        final missing = NoteRow.fromMap(base);
        expect(missing.contentHash, isNull);
        expect(missing.contentBytes, isNull);
        expect(_storedFingerprint(missing), isNull);

        final malformed = NoteRow.fromMap({
          ...base,
          noteContentHashColumn: 42,
          noteContentBytesColumn: 'uno',
        });
        expect(malformed.contentHash, isNull);
        expect(malformed.contentBytes, isNull);
        expect(_storedFingerprint(malformed), isNull);

        final invalid = _note('a', contentHash: 'XYZ', contentBytes: -1);
        expect(_storedFingerprint(invalid), isNull);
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
        _storedFingerprint(row!),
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
      final before = _storedFingerprint((await dao.getById('a'))!);
      await dao.upsert(
        _note('a', title: 'nuovo', content: 'testo', updatedAt: 2000),
      );
      expect(_storedFingerprint((await dao.getById('a'))!), before);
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
        final fpA = _storedFingerprint((await dao.getById('a'))!);
        final fpB = _storedFingerprint((await dao.getById('b'))!);

        await dao.markSynced([
          _note('a', content: 'in cartella', folderId: 'f1'),
          _note('b', content: 'fuori'),
        ]);
        expect(await dao.dirtyIds(), isEmpty);
        expect(_storedFingerprint((await dao.getById('a'))!), fpA);
        expect(_storedFingerprint((await dao.getById('b'))!), fpB);

        final db = await AppDatabase.instance.db;
        await db.transaction(
          (txn) => dao.softDeleteByFoldersInTransaction(txn, ['f1'], 5000),
        );
        final deleted = await dao.getById('a');
        expect(deleted!.deletedAt, 5000);
        expect(_storedFingerprint(deleted), fpA);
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
      final meta = (await dao.getAllMetaIncludingDeleted()).single;
      expect(meta.fingerprint, isNull);
      expect(_storedFingerprint((await dao.getById('legacy'))!), isNull);

      final chunk = await dao.noteHashCheckChunk();
      expect(chunk.rows.single.storedFingerprint, isNull);
      expect(chunk.hasMore, isFalse);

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
        expect(first.rows.map((r) => r.id), ['a', 'b']);
        expect(first.hasMore, isTrue);
        expect(first.rows[1].storedHash, 'stantia');
        expect(first.rows[1].storedFingerprint, isNull);
        expect(
          first.rows[0].storedFingerprint,
          computeNoteContentFingerprint('contenuto a'),
        );

        final second = await dao.noteHashCheckChunk(
          afterId: first.rows.last.id,
          limit: 2,
        );
        expect(second.rows.map((r) => r.id), ['c', 'd']);
        final third = await dao.noteHashCheckChunk(
          afterId: second.rows.last.id,
          limit: 2,
        );
        expect(third.rows.map((r) => r.id), ['e']);
        expect(third.hasMore, isFalse);
        final empty = await dao.noteHashCheckChunk(afterId: 'e', limit: 2);
        expect(empty.rows, isEmpty);
        expect(empty.hasMore, isFalse);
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

    test('chunk verificatore limitato in byte: prima riga sempre, '
        'hasMore sul taglio, ripresa senza ricaricare la coda', () async {
      await dao.upsertBatch([
        _note('a', content: 'x' * 100),
        _note('b', content: 'y' * 100),
        _note('c', content: 'z' * 50),
      ]);
      // Budget stretto 150 byte: a (100) entra, b no (100+100 > 150)
      // anche se il cumulativo prima di b è sotto budget; al blocco
      // dopo b+c rientrano esatti nel budget (100+50 = 150).
      final first = await dao.noteHashCheckChunk(limit: 200, maxBytes: 150);
      expect(first.rows.map((r) => r.id), ['a']);
      expect(first.hasMore, isTrue);
      final second = await dao.noteHashCheckChunk(
        afterId: first.rows.last.id,
        limit: 200,
        maxBytes: 150,
      );
      expect(second.rows.map((r) => r.id), ['b', 'c']);
      expect(second.hasMore, isFalse);
      // Nota enorme oltre budget da sola: entra comunque.
      final huge = await dao.noteHashCheckChunk(limit: 200, maxBytes: 10);
      expect(huge.rows.map((r) => r.id), ['a']);
      expect(huge.hasMore, isTrue);
      await expectLater(
        dao.noteHashCheckChunk(maxBytes: 0),
        throwsArgumentError,
      );
    });

    test('chunk verificatore: nota enorme dopo una piccola non '
        'sfora il budget, da sola entra sempre', () async {
      await dao.upsertBatch([
        _note('a', content: 'x' * 10),
        _note('b', content: 'y' * 10000),
        _note('c', content: 'z' * 10),
      ]);
      final first = await dao.noteHashCheckChunk(limit: 200, maxBytes: 150);
      expect(first.rows.map((r) => r.id), ['a']);
      expect(first.hasMore, isTrue);
      // Enorme come prima riga: entra da sola oltre budget, la
      // piccola successiva resta al blocco dopo.
      final second = await dao.noteHashCheckChunk(
        afterId: 'a',
        limit: 200,
        maxBytes: 150,
      );
      expect(second.rows.map((r) => r.id), ['b']);
      expect(second.hasMore, isTrue);
      final third = await dao.noteHashCheckChunk(
        afterId: 'b',
        limit: 200,
        maxBytes: 150,
      );
      expect(third.rows.map((r) => r.id), ['c']);
      expect(third.hasMore, isFalse);
    });

    test('updateMetadataOnly: metadati aggiornati senza toccare '
        'contenuto/impronta, fallback completo se contenuto diverso', () async {
      await dao.upsert(_note('a', content: 'testo', updatedAt: 1000));
      await dao.markSynced([_note('a', content: 'testo')]);
      // Impronta stantia fuori dal DAO: la scrittura metadati non
      // deve né ripararla in silenzio né dichiararla corretta.
      final stale = computeNoteContentFingerprint('altro');
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = ?, '
        '$noteContentBytesColumn = ? WHERE id = ?',
        [stale.hash, stale.bytes, 'a'],
      );

      await dao.updateMetadataOnly(
        _note('a', content: 'testo', updatedAt: 2000).copyWith(
          title: 'nuovo titolo',
          isPinned: true,
          isFavorite: true,
          orderIndex: 7,
        ),
      );
      var row = (await dao.getById('a'))!;
      expect(row.title, 'nuovo titolo');
      expect(row.isPinned, isTrue);
      expect(row.isFavorite, isTrue);
      expect(row.orderIndex, 7);
      expect(row.content, 'testo');
      expect(row.contentHash, stale.hash);
      expect(await dao.dirtyIds(), contains('a'));
      expect(await dao.countDirty(), 1);

      // Tombstone soli metadati.
      await dao.updateMetadataOnly(
        row.copyWith(updatedAt: 3000, deletedAt: 3000),
      );
      row = (await dao.getById('a'))!;
      expect(row.isDeleted, isTrue);
      expect(row.content, 'testo');
      expect(row.contentHash, stale.hash);

      // Contenuto diverso da quello salvato: fallback upsert
      // completo, impronta ricalcolata sul nuovo contenuto.
      await dao.updateMetadataOnly(
        _note('a', content: 'testo nuovo', updatedAt: 4000),
      );
      await expectFingerprint('a', 'testo nuovo');

      // Batch riordino + riga assente in fallback.
      await dao.upsert(_note('b', content: 'bee', updatedAt: 1000));
      await dao.updateMetadataOnlyBatch([
        _note('b', content: 'bee', updatedAt: 5000).copyWith(orderIndex: 1),
        _note('c', content: 'cee', updatedAt: 5000),
      ]);
      expect((await dao.getById('b'))!.orderIndex, 1);
      expect((await dao.getById('c'))!.content, 'cee');
      await expectFingerprint('c', 'cee');
    });
  });
}
