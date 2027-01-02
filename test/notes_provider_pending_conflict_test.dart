// DATA-03/DATA-14/DATA-15/STAB-01/STAB-05/STAB-06: pending dell'editor mai
// sovrascritto/scartato in silenzio, refresh con generation, rollback
// chirurgici.

import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/features/notes/models/note_model.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

NoteRow _row(
  String id, {
  String title = 'titolo',
  String content = 'contenuto',
  String? folderId,
  int orderIndex = 0,
  int updatedAt = 1000,
  int? deletedAt,
}) => NoteRow(
  id: id,
  title: title,
  content: content,
  folderId: folderId,
  isFavorite: false,
  isPinned: false,
  orderIndex: orderIndex,
  createdAt: 1,
  updatedAt: updatedAt,
  deletedAt: deletedAt,
);

class _FakeNotesDao implements NotesDao {
  final Map<String, NoteRow> rows = {};
  Duration getActiveDelay = Duration.zero;
  Duration upsertDelay = Duration.zero;
  Duration upsertBatchDelay = Duration.zero;
  bool failUpserts = false;
  bool failBatches = false;

  @override
  Future<List<NoteRow>> getActive() async {
    // Fotografia catturata all'inizio della lettura, come una query lenta.
    final snapshot = rows.values.where((r) => !r.isDeleted).toList();
    if (getActiveDelay > Duration.zero) {
      await Future<void>.delayed(getActiveDelay);
    }
    return snapshot;
  }

  @override
  Future<List<NoteRow>> getByIds(Iterable<String> ids) async => [
    for (final id in ids)
      if (rows[id] != null) rows[id]!,
  ];

  @override
  Future<NoteRow?> getById(String id) async => rows[id];

  @override
  Future<void> upsert(NoteRow row) async {
    if (upsertDelay > Duration.zero) {
      await Future<void>.delayed(upsertDelay);
    }
    if (failUpserts) throw StateError('disco pieno');
    rows[row.id] = row;
  }

  @override
  Future<void> upsertBatch(List<NoteRow> batch) async {
    if (upsertBatchDelay > Duration.zero) {
      await Future<void>.delayed(upsertBatchDelay);
    }
    if (failBatches) throw StateError('disco pieno');
    for (final row in batch) {
      rows[row.id] = row;
    }
  }

  @override
  Future<void> updateMetadataOnly(NoteRow row) async {
    if (upsertDelay > Duration.zero) {
      await Future<void>.delayed(upsertDelay);
    }
    if (failUpserts) throw StateError('disco pieno');
    final existing = rows[row.id];
    rows[row.id] = existing != null && existing.content == row.content
        ? row.copyWith(
            contentHash: existing.contentHash,
            contentBytes: existing.contentBytes,
          )
        : row;
  }

  @override
  Future<void> updateMetadataOnlyBatch(List<NoteRow> batch) async {
    if (upsertBatchDelay > Duration.zero) {
      await Future<void>.delayed(upsertBatchDelay);
    }
    if (failBatches) throw StateError('disco pieno');
    for (final row in batch) {
      final existing = rows[row.id];
      rows[row.id] = existing != null && existing.content == row.content
          ? row.copyWith(
              contentHash: existing.contentHash,
              contentBytes: existing.contentBytes,
            )
          : row;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

Future<NotesNotifier> _notifier(_FakeNotesDao dao) async {
  final notifier = NotesNotifier(dao: dao);
  for (var i = 0; i < 100 && !notifier.initialLoadComplete; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return notifier;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('STAB-01/DATA-03 pending editor', () {
    test('refresh con remoto dal futuro non sovrascrive il pending; al flush '
        'entrambe le versioni sopravvivono (copia di conflitto)', () async {
      final dao = _FakeNotesDao()..rows['a'] = _row('a', content: 'base');
      final notifier = await _notifier(dao);

      notifier.updateNote('a', content: 'testo digitato');
      // La sync applica al DB una versione remota con orologio avanti.
      final future = DateTime.now()
          .add(const Duration(days: 1))
          .millisecondsSinceEpoch;
      dao.rows['a'] = _row('a', content: 'remoto', updatedAt: future);

      await notifier.refreshFromDb();
      expect(notifier.state.notes.single.content, 'testo digitato');

      await notifier.flushPendingSaves();
      // Main = testo digitato; remoto preservato come copia; avviso visibile.
      expect(dao.rows['a']!.content, 'testo digitato');
      // P2-2: il timestamp della principale deve superare quello remoto,
      // altrimenti il push successivo perderebbe in LWW e il testo
      // digitato sparirebbe al sync dopo.
      expect(dao.rows['a']!.updatedAt, greaterThan(future));
      final copies = notifier.state.notes
          .where((n) => n.title.contains('(conflitto'))
          .toList();
      expect(copies, hasLength(1));
      expect(copies.single.content, 'remoto');
      expect(notifier.state.lastWriteError, isNotNull);
      notifier.dispose();
    });

    test('applyRemoteChanges con tombstone remoto non fa sparire il pending; '
        'al flush il testo sopravvive come copia', () async {
      final dao = _FakeNotesDao()..rows['a'] = _row('a', content: 'base');
      final notifier = await _notifier(dao);

      notifier.updateNote('a', content: 'testo digitato');
      dao.rows['a'] = _row('a', updatedAt: 2000, deletedAt: 2000);

      await notifier.applyRemoteChanges(['a']);
      expect(notifier.state.notes.single.content, 'testo digitato');

      await notifier.flushPendingSaves();
      expect(dao.rows['a']!.isDeleted, isTrue);
      final copies = notifier.state.notes
          .where((n) => n.title.contains('(conflitto'))
          .toList();
      expect(copies, hasLength(1));
      expect(copies.single.content, 'testo digitato');
      notifier.dispose();
    });

    test(
      'DATA-15: pending di due note entro il debounce: entrambe scritte',
      () async {
        final dao = _FakeNotesDao()
          ..rows['a'] = _row('a')
          ..rows['b'] = _row('b');
        final notifier = await _notifier(dao);

        notifier.updateNote('a', content: 'A nuovo');
        notifier.updateNote('b', content: 'B nuovo');
        await notifier.flushPendingSaves();

        expect(dao.rows['a']!.content, 'A nuovo');
        expect(dao.rows['b']!.content, 'B nuovo');
        notifier.dispose();
      },
    );

    test(
      'flush fonde i metadati DB più recenti senza revertire il testo',
      () async {
        final dao = _FakeNotesDao()
          ..rows['a'] = _row('a', content: 'base', folderId: 'vecchia');
        final notifier = await _notifier(dao);

        notifier.updateNote('a', content: 'testo digitato');
        // Spostamento/riordino atterrato sul DB mentre si digitava: stesso
        // testo base, metadati nuovi.
        dao.rows['a'] = _row(
          'a',
          content: 'base',
          folderId: 'nuova',
          orderIndex: 7,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );

        await notifier.flushPendingSaves();
        expect(dao.rows['a']!.content, 'testo digitato');
        expect(dao.rows['a']!.folderId, 'nuova');
        expect(dao.rows['a']!.orderIndex, 7);
        notifier.dispose();
      },
    );
  });

  group('STAB-05 refresh con generation', () {
    test('scrittura partita durante la lettura: la fotografia vecchia non '
        'viene applicata', () async {
      final dao = _FakeNotesDao()
        ..rows['a'] = _row('a', content: 'base')
        ..rows['b'] = _row('b', content: 'b base');
      final notifier = await _notifier(dao);

      dao.getActiveDelay = const Duration(milliseconds: 60);
      final refresh = notifier.refreshFromDb();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // Digitazione + cambiamento remoto su un'altra nota durante la lettura.
      notifier.updateNote('a', content: 'digitato durante refresh');
      dao.rows['b'] = _row('b', content: 'b remoto', updatedAt: 2000);
      await refresh;

      final byId = {for (final n in notifier.state.notes) n.id: n};
      expect(byId['a']!.content, 'digitato durante refresh');
      expect(byId['b']!.content, 'b remoto');
      await notifier.flushPendingSaves();
      notifier.dispose();
    });

    test('stato che cambia di continuo: refresh riprogrammato, non rinuncia '
        'silenziosa', () async {
      final dao = _FakeNotesDao()
        ..rows['a'] = _row('a', content: 'base')
        ..rows['b'] = _row('b', content: 'b base');
      final notifier = await _notifier(dao);

      dao.rows['b'] = _row('b', content: 'b remoto', updatedAt: 2000);
      dao.getActiveDelay = const Duration(milliseconds: 40);
      final refresh = notifier.refreshFromDb();
      // Mutazioni continue oltre i tentativi immediati.
      var i = 0;
      while (i < 30) {
        notifier.updateNote('a', content: 'digitato $i');
        i++;
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      await refresh;
      dao.getActiveDelay = Duration.zero;

      // Il retry differito deve riallineare la UI senza altri trigger.
      var applied = false;
      for (var attempt = 0; attempt < 60 && !applied; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        applied = notifier.state.notes.any(
          (n) => n.id == 'b' && n.content == 'b remoto',
        );
      }
      expect(applied, isTrue);
      await notifier.flushPendingSaves();
      notifier.dispose();
    });
  });

  group('STAB-06 rollback chirurgici', () {
    test(
      'import bulk fallito non cancella una nota creata nel frattempo',
      () async {
        final dao = _FakeNotesDao()..rows['a'] = _row('a');
        final notifier = await _notifier(dao);

        dao.upsertBatchDelay = const Duration(milliseconds: 60);
        dao.failBatches = true;
        final import = notifier.importNotesBulkDetailed(const [
          ImportedNote(title: 'imp', content: 'x', folderId: null),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        final created = notifier.createNote();

        await expectLater(import, throwsStateError);
        final ids = notifier.state.notes.map((n) => n.id).toSet();
        expect(ids, containsAll(['a', created.id]));
        expect(notifier.state.notes.any((n) => n.title == 'imp'), isFalse);
        notifier.dispose();
      },
    );

    test('delete fallita reinserisce la nota senza rubare la selezione '
        'intervenuta', () async {
      final dao = _FakeNotesDao()
        ..rows['a'] = _row('a')
        ..rows['b'] = _row('b')
        ..rows['c'] = _row('c');
      final notifier = await _notifier(dao);
      notifier.selectNote('a');

      dao.upsertDelay = const Duration(milliseconds: 60);
      dao.failUpserts = true;
      final deletion = notifier.deleteNote('a');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      notifier.selectNote('c');

      await expectLater(deletion, throwsStateError);
      expect(notifier.state.notes.map((n) => n.id), contains('a'));
      expect(notifier.state.activeNoteId, 'c');
      notifier.dispose();
    });

    test(
      'move fallita con edit intervenuto: edit e destinazione restano',
      () async {
        final dao = _FakeNotesDao()
          ..rows['a'] = _row('a', content: 'base', folderId: 'origine');
        final notifier = await _notifier(dao);

        dao.upsertDelay = const Duration(milliseconds: 60);
        dao.failUpserts = true;
        final move = notifier.moveNote('a', 'destinazione');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        notifier.updateNote('a', content: 'edit durante move');

        await expectLater(move, throwsStateError);
        final note = notifier.state.notes.single;
        expect(note.content, 'edit durante move');
        expect(note.folderId, 'destinazione');

        dao.failUpserts = false;
        dao.upsertDelay = Duration.zero;
        await notifier.flushPendingSaves();
        expect(dao.rows['a']!.content, 'edit durante move');
        expect(dao.rows['a']!.folderId, 'destinazione');
        notifier.dispose();
      },
    );
  });

  group('DATA-14 riordino', () {
    test(
      'riordino con pending in debounce: testo e ordine persistiti',
      () async {
        final dao = _FakeNotesDao()
          ..rows['a'] = _row('a', content: 'base', orderIndex: 0)
          ..rows['b'] = _row('b', orderIndex: 1)
          ..rows['c'] = _row('c', orderIndex: 2);
        final notifier = await _notifier(dao);
        await notifier.setSortOrder(NoteSortOrder.custom);

        notifier.updateNote('a', content: 'testo digitato');
        notifier.reorderNotes(0, 3);
        await notifier.flushPendingSaves();
        // Lascia atterrare anche il batch del riordino.
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(dao.rows['a']!.content, 'testo digitato');
        expect(dao.rows['a']!.orderIndex, 2);
        notifier.dispose();
      },
    );

    test(
      'batch di riordino fallito alimenta banner/retry, non silenzio',
      () async {
        final dao = _FakeNotesDao()
          ..rows['a'] = _row('a', orderIndex: 0)
          ..rows['b'] = _row('b', orderIndex: 1);
        final notifier = await _notifier(dao);
        await notifier.setSortOrder(NoteSortOrder.custom);

        dao.failBatches = true;
        notifier.reorderNotes(0, 2);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(notifier.state.lastWriteError, isNotNull);
        notifier.dispose();
      },
    );

    test(
      'P2-2: retry batch senza base non sovrascrive un remoto divergente',
      () async {
        final dao = _FakeNotesDao()
          ..rows['a'] = _row('a', content: 'base a', orderIndex: 0)
          ..rows['b'] = _row('b', content: 'base b', orderIndex: 1);
        final notifier = await _notifier(dao);
        await notifier.setSortOrder(NoteSortOrder.custom);

        dao.failBatches = true;
        notifier.reorderNotes(0, 2);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(notifier.state.lastWriteError, isNotNull);

        // Nel frattempo arriva una versione remota divergente di 'a' con
        // timestamp più recente della fotografia di riordino fallita.
        final future = DateTime.now()
            .add(const Duration(days: 1))
            .millisecondsSinceEpoch;
        dao.rows['a'] = _row('a', content: 'remoto a', updatedAt: future);
        dao.failBatches = false;
        await notifier.retryFailedWrites();

        // Principale = remoto (non revertito dalla fotografia vecchia);
        // la fotografia locale sopravvive come copia di conflitto.
        expect(dao.rows['a']!.content, 'remoto a');
        final copies = notifier.state.notes
            .where((n) => n.title.contains('(conflitto'))
            .toList();
        expect(copies, hasLength(1));
        expect(copies.single.content, 'base a');
        expect(notifier.state.lastWriteError, contains('Conflitto'));
        // L'altra nota del batch viene comunque scritta.
        expect(dao.rows['b']!.orderIndex, 0);
        notifier.dispose();
      },
    );
  });
}
