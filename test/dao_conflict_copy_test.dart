// DATA-02/DATA-16/DATA-21: copia di conflitto per le note che perdono in
// LWW, riparazione orfani e replaceId completo, su SQLite vero.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';

NoteRow _note(
  String id, {
  String title = 'titolo',
  String content = 'contenuto',
  String? folderId,
  bool isPinned = false,
  int updatedAt = 1000,
  int? deletedAt,
}) => NoteRow(
  id: id,
  title: title,
  content: content,
  folderId: folderId,
  isFavorite: false,
  isPinned: isPinned,
  orderIndex: 0,
  createdAt: 1,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

FolderRow _folder(
  String id, {
  String? parentId,
  int updatedAt = 1000,
  int? deletedAt,
}) => FolderRow(
  id: id,
  name: id,
  parentId: parentId,
  isExpanded: true,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

AttachmentRow _attachment(String id, {String? folderId}) => AttachmentRow(
  id: id,
  name: id,
  folderId: folderId,
  kind: 'file',
  mime: 'application/octet-stream',
  sizeBytes: 1,
  sha256: 'abc',
  isFavorite: false,
  isPinned: false,
  createdAt: 1,
  updatedAt: 1000,
  deletedAt: null,
  uploadState: 0,
);

void main() {
  late String dbPath;
  var conflictSeq = 0;

  NotesDao notesDao() => NotesDao(
    conflictIdGenerator: () => 'conflict-${conflictSeq++}',
    nowMillis: () => 9000,
  );

  setUp(() async {
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    dbPath = p.join(
      Directory.systemTemp.path,
      'scripta_conflict_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    AppDatabase.debugDatabasePathOverride = dbPath;
    conflictSeq = 0;
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  group('DATA-02 copia di conflitto note', () {
    test('dirty locale che perde contro remoto più recente: copia preservata, '
        'main remota pulita, retry senza duplicati', () async {
      final dao = notesDao();
      await dao.upsert(
        _note(
          'a',
          title: 'Locale',
          content: 'testo locale mai inviato',
          folderId: 'f1',
          updatedAt: 1000,
        ),
      );

      final remote = _note(
        'a',
        title: 'Remota',
        content: 'testo remoto',
        folderId: 'f1',
        updatedAt: 2000,
      );
      await dao.applyRemoteLWWBatch([remote]);

      final main = await dao.getById('a');
      expect(main!.title, 'Remota');
      expect(main.content, 'testo remoto');

      final active = await dao.getActive();
      final copies = active
          .where((r) => r.title.contains('(conflitto'))
          .toList();
      expect(copies, hasLength(1));
      expect(copies.single.title, startsWith('Locale (conflitto '));
      expect(copies.single.content, 'testo locale mai inviato');
      expect(copies.single.folderId, 'f1');
      // La copia è dirty: verrà sincronizzata come nota ordinaria.
      expect(
        (await dao.listDirty()).map((r) => r.id),
        contains(copies.single.id),
      );
      expect((await dao.listDirty()).map((r) => r.id), isNot(contains('a')));

      // Retry della stessa pull: nessuna seconda copia.
      await dao.applyRemoteLWWBatch([remote]);
      expect(
        (await dao.getActive())
            .where((r) => r.title.contains('(conflitto'))
            .length,
        1,
      );

      // Anche se la riga locale tornasse dirty identica (retry dopo un
      // crash a metà), la copia identica esistente impedisce il duplicato.
      await dao.upsert(
        _note(
          'a',
          title: 'Locale',
          content: 'testo locale mai inviato',
          folderId: 'f1',
          updatedAt: 1000,
        ),
      );
      await dao.applyRemoteLWWBatch([remote]);
      expect(
        (await dao.getActive())
            .where((r) => r.title.contains('(conflitto'))
            .length,
        1,
      );
    });

    test('tombstone remoto più recente: il contenuto locale sopravvive '
        'come copia', () async {
      final dao = notesDao();
      await dao.upsert(_note('a', content: 'da non perdere', updatedAt: 1000));

      await dao.applyRemoteLWWBatch([
        _note('a', updatedAt: 2000, deletedAt: 2000),
      ]);

      expect((await dao.getById('a'))!.isDeleted, isTrue);
      final copies = (await dao.getActive())
          .where((r) => r.title.contains('(conflitto'))
          .toList();
      expect(copies, hasLength(1));
      expect(copies.single.content, 'da non perdere');
    });

    test('solo metadati diversi: nessuna copia di rumore', () async {
      final dao = notesDao();
      await dao.upsert(_note('a', isPinned: true, updatedAt: 1000));

      await dao.applyRemoteLWWBatch([
        _note('a', isPinned: false, updatedAt: 2000),
      ]);

      expect((await dao.getById('a'))!.isPinned, isFalse);
      expect(await dao.getActive(), hasLength(1));
    });

    test(
      'dirty locale più recente o pari: nessuna copia, locale resta',
      () async {
        final dao = notesDao();
        await dao.upsert(_note('a', content: 'locale', updatedAt: 5000));

        await dao.applyRemoteLWWBatch([
          _note('a', content: 'remoto vecchio', updatedAt: 4000),
          _note('a', content: 'remoto pari', updatedAt: 5000),
        ]);

        expect((await dao.getById('a'))!.content, 'locale');
        expect(await dao.getActive(), hasLength(1));
      },
    );
  });

  group('DATA-21 replaceId', () {
    test(
      'notes replaceId con nuovo id esistente non sovrascrive nulla',
      () async {
        final dao = notesDao();
        await dao.upsert(_note('old', content: 'vecchia'));
        await dao.upsert(_note('new', content: 'esistente'));

        await expectLater(dao.replaceId('old', 'new'), throwsA(anything));

        expect((await dao.getById('old'))!.content, 'vecchia');
        expect((await dao.getById('new'))!.content, 'esistente');
      },
    );

    test(
      'folders replaceId rimappa figli/note/allegati anche tombstone',
      () async {
        final folders = FoldersDao();
        final notes = notesDao();
        final attachments = AttachmentsDao();
        await folders.upsert(_folder('old'));
        await folders.upsert(_folder('child', parentId: 'old'));
        await folders.upsert(
          _folder('dead-child', parentId: 'old', deletedAt: 10),
        );
        await notes.upsert(_note('n1', folderId: 'old'));
        await notes.upsert(_note('n2', folderId: 'old', deletedAt: 10));
        await attachments.insert(_attachment('att1', folderId: 'old'));

        await folders.replaceId('old', 'new', 5000);

        expect(await folders.getById('old'), isNull);
        expect((await folders.getById('child'))!.parentId, 'new');
        expect((await folders.getById('dead-child'))!.parentId, 'new');
        expect((await notes.getById('n1'))!.folderId, 'new');
        expect((await notes.getById('n2'))!.folderId, 'new');
        expect((await attachments.getById('att1'))!.folderId, 'new');
      },
    );
  });

  group('DATA-16/STAB-18 riparazione orfani', () {
    test('cartella orfana, nota e allegato con folder_id pendente: radice, '
        'contenuto intatto, riparazione dirty', () async {
      final folders = FoldersDao();
      final notes = notesDao();
      final attachments = AttachmentsDao();
      await folders.upsert(_folder('orphan', parentId: 'missing'));
      await folders.upsert(_folder('dead-parent', deletedAt: 10));
      await folders.upsert(_folder('child-of-dead', parentId: 'dead-parent'));
      await notes.upsert(
        _note('n1', content: 'testo', folderId: 'missing-folder'),
      );
      await attachments.insert(_attachment('att1', folderId: 'dead-parent'));

      await folders.repairCycles(5000);

      expect((await folders.getById('orphan'))!.parentId, isNull);
      expect((await folders.getById('orphan'))!.updatedAt, 5000);
      expect((await folders.getById('child-of-dead'))!.parentId, isNull);
      final note = await notes.getById('n1');
      expect(note!.folderId, isNull);
      expect(note.content, 'testo');
      expect((await attachments.getById('att1'))!.folderId, isNull);
      expect(
        (await folders.listDirty()).map((r) => r.id),
        containsAll(['orphan', 'child-of-dead']),
      );
      expect((await notes.listDirty()).map((r) => r.id), contains('n1'));
    });

    test('albero valido intatto', () async {
      final folders = FoldersDao();
      final notes = notesDao();
      await folders.upsert(_folder('parent'));
      await folders.upsert(_folder('child', parentId: 'parent'));
      await notes.upsert(_note('n1', folderId: 'child'));

      await folders.repairCycles(5000);

      expect((await folders.getById('child'))!.parentId, 'parent');
      expect((await folders.getById('child'))!.updatedAt, 1000);
      expect((await notes.getById('n1'))!.folderId, 'child');
      expect((await notes.getById('n1'))!.updatedAt, 1000);
    });
  });
}
