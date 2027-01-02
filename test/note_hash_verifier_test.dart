import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:scripta/core/database/note_hash_verifier.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/database/sync_meta_dao.dart';
import 'package:scripta/core/events/note_activity_events.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:scripta/shell/note_hash_verification.dart';
import 'package:shared_preferences/shared_preferences.dart';

NoteRow _note(String id, {String content = '', int updatedAt = 1000}) =>
    NoteRow(
      id: id,
      title: 't-$id',
      content: content,
      folderId: null,
      isFavorite: false,
      isPinned: false,
      orderIndex: 0,
      createdAt: 1,
      updatedAt: updatedAt,
      deletedAt: null,
    );

/// DAO finto minimo per esercitare NotesNotifier senza SQLite vero:
/// solo le letture/scritture usate da create/update/move.
class _FakeNotesDao implements NotesDao {
  final Map<String, NoteRow> rows = {};

  @override
  Future<List<NoteRow>> getActive() async =>
      rows.values.where((r) => !r.isDeleted).toList();

  @override
  Future<NoteRow?> getById(String id) async => rows[id];

  @override
  Future<List<NoteRow>> getByIds(Iterable<String> ids) async => [
    for (final id in ids)
      if (rows[id] != null) rows[id]!,
  ];

  @override
  Future<void> upsert(NoteRow row) async => rows[row.id] = row;

  @override
  Future<void> updateMetadataOnly(NoteRow row) => upsert(row);

  @override
  Future<void> updateMetadataOnlyBatch(List<NoteRow> batch) async {
    for (final row in batch) {
      rows[row.id] = row;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

/// DAO con chunk in coda: esercita il verificatore su esiti che il
/// DAO reale produce solo in race (chunk vuoto con hasMore, righe
/// sparite tra le due query) o che non deve produrre (chunk più
/// largo del budget byte, guardia del loop).
class _QueuedChunkDao extends NotesDao {
  _QueuedChunkDao(this.results);

  final List<({List<NoteHashCheckRow> rows, bool hasMore})> results;
  final List<String> repairedIds = [];

  @override
  Future<({List<NoteHashCheckRow> rows, bool hasMore})> noteHashCheckChunk({
    String? afterId,
    int limit = 200,
    int maxBytes = 512 * 1024,
  }) async => results.removeAt(0);

  @override
  Future<bool> repairFingerprintIfContentUnchanged(
    String id,
    String expectedContent, {
    NoteContentFingerprint? fingerprint,
  }) async {
    repairedIds.add(id);
    return true;
  }
}

NoteHashCheckRow _checkRow(String id, String content) =>
    NoteHashCheckRow(id: id, content: content, storedHash: null, storedBytes: null);

/// Impronta salvata letta dalle colonne (NoteRow non espone più un
/// getter: in produzione la legge solo NoteMetaRow).
NoteContentFingerprint? _storedFingerprint(NoteRow row) =>
    isValidNoteFingerprint(row.contentHash, row.contentBytes)
    ? NoteContentFingerprint(hash: row.contentHash!, bytes: row.contentBytes!)
    : null;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('NoteHashVerifier', () {
    late NotesDao dao;
    late SyncMetaDao meta;
    final fixedNow = DateTime.utc(2027, 1, 2, 12);

    setUp(() async {
      AppDatabase.ensureFactoryInitialized();
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = p.join(
        Directory.systemTemp.path,
        'scripta_note_hash_verifier_'
        '${DateTime.now().microsecondsSinceEpoch}.db',
      );
      dao = NotesDao();
      meta = SyncMetaDao();
      await AppDatabase.instance.db;
    });

    tearDown(() async {
      await AppDatabase.instance.close();
      AppDatabase.debugDatabasePathOverride = null;
    });

    NoteHashVerifier verifier({
      int maxNotesPerBlock = 200,
      int maxBytesPerBlock = NoteHashVerifier.defaultMaxBytesPerBlock,
      Duration maxHashTime = const Duration(milliseconds: 8),
      int Function()? monotonicMicros,
      DateTime Function()? now,
    }) => NoteHashVerifier(
      notesDao: dao,
      syncMetaDao: meta,
      now: now ?? () => fixedNow,
      monotonicMicros: monotonicMicros,
      maxNotesPerBlock: maxNotesPerBlock,
      maxBytesPerBlock: maxBytesPerBlock,
      maxHashTime: maxHashTime,
    );

    /// Inserisce note con impronta corretta dal DAO, poi la azzera o la
    /// rende stantia via SQL grezzo (stato legacy/pre-migrazione).
    Future<void> seed(
      List<String> ids, {
      bool missing = true,
      bool stale = false,
    }) async {
      await dao.upsertBatch([
        for (final id in ids) _note(id, content: 'contenuto $id'),
      ]);
      final db = await AppDatabase.instance.db;
      if (missing) {
        await db.rawUpdate(
          'UPDATE notes SET $noteContentHashColumn = NULL, '
          '$noteContentBytesColumn = NULL',
        );
      } else if (stale) {
        await db.rawUpdate(
          'UPDATE notes SET $noteContentHashColumn = ?, '
          '$noteContentBytesColumn = ?',
          ['f' * 64, 999],
        );
      }
    }

    Future<void> expectRepaired(String id) async {
      final row = await dao.getById(id);
      expect(
        _storedFingerprint(row!),
        computeNoteContentFingerprint('contenuto $id'),
        reason: id,
      );
    }

    test('default: blocco 200 note / 8 ms, passata ogni 7 giorni', () {
      expect(NoteHashVerifier.defaultMaxNotesPerBlock, 200);
      expect(NoteHashVerifier.defaultMaxBytesPerBlock, 512 * 1024);
      expect(
        NoteHashVerifier.defaultMaxHashTime,
        const Duration(milliseconds: 8),
      );
      expect(NoteHashVerifier.defaultFullPassInterval, const Duration(days: 7));
      expect(noteHashTickInterval.inSeconds, inInclusiveRange(20, 30));
      expect(noteHashBackfillTickInterval, lessThan(noteHashTickInterval));
    });

    test('blocco limitato per conteggio, checkpoint riprendibile', () async {
      await seed(['a', 'b', 'c', 'd', 'e']);
      final v = verifier(maxNotesPerBlock: 2);

      final first = await v.runBlock();
      expect(first.status, NoteHashBlockStatus.progressed);
      expect(first.checked, 2);
      expect(first.repaired, 2);
      expect(first.needsBackfill, isTrue);
      await expectRepaired('a');
      await expectRepaired('b');

      // Formato checkpoint documentato: JSON v1 con cursore keyset.
      final raw = await meta.getMetaValue(noteHashCheckpointKey);
      expect(jsonDecode(raw!), {
        'v': 1,
        'after': 'b',
        'checked': 2,
        'repairs': 2,
      });

      final second = await v.runBlock();
      expect(second.checked, 2);
      expect(second.passChecked, 4);

      final third = await v.runBlock();
      expect(third.status, NoteHashBlockStatus.completed);
      expect(third.checked, 1);
      expect(third.passChecked, 5);
      expect(third.passRepairs, 5);
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        await expectRepaired(id);
      }
      // Passata completa: checkpoint rimosso, completed_at = millis UTC.
      expect(await meta.getMetaValue(noteHashCheckpointKey), isNull);
      expect(
        await meta.getMetaValue(noteHashCompletedAtKey),
        fixedNow.millisecondsSinceEpoch.toString(),
      );
    });

    test('blocco limitato per tempo di hash, almeno una nota', () async {
      await seed(['a', 'b', 'c', 'd', 'e']);
      // Orologio monotono finto: ogni lettura avanza di 5 ms, budget 8 ms
      // -> si ferma dopo la seconda nota nonostante il tetto di conteggio.
      var micros = 0;
      final v = verifier(monotonicMicros: () => micros += 5000);
      final result = await v.runBlock();
      expect(result.status, NoteHashBlockStatus.progressed);
      expect(result.checked, 2);
      expect(result.repaired, 2);
    });

    test('ripresa dopo interruzione con nuova istanza (riavvio)', () async {
      await seed(['a', 'b', 'c', 'd']);
      final first = await verifier(maxNotesPerBlock: 3).runBlock();
      expect(first.checked, 3);

      // "Riavvio": nuova istanza, riprende dal checkpoint senza rifare a-c.
      final resumed = await verifier(maxNotesPerBlock: 3).runBlock();
      expect(resumed.status, NoteHashBlockStatus.completed);
      expect(resumed.checked, 1);
      expect(resumed.passChecked, 4);
      expect(resumed.passRepairs, 4);
      for (final id in ['a', 'b', 'c', 'd']) {
        await expectRepaired(id);
      }
    });

    test('checkpoint corrotto: ricomincia da capo senza danni', () async {
      await seed(['a', 'b']);
      for (final corrupt in [
        'non-json',
        '{"v":2,"after":"a","checked":1,"repairs":1}',
        '{"v":1,"after":"","checked":0,"repairs":0}',
        '{"v":1,"after":"a","checked":-1,"repairs":0}',
        '["a"]',
      ]) {
        await meta.setMetaValue(noteHashCheckpointKey, corrupt);
        await meta.deleteMetaValue(noteHashCompletedAtKey);
        final db = await AppDatabase.instance.db;
        await db.rawUpdate(
          'UPDATE notes SET $noteContentHashColumn = NULL, '
          '$noteContentBytesColumn = NULL',
        );
        final result = await verifier().runBlock();
        expect(result.status, NoteHashBlockStatus.completed, reason: corrupt);
        expect(result.checked, 2, reason: corrupt);
        expect(result.repaired, 2, reason: corrupt);
      }
    });

    test('completed_at corrotto o futuro: passata dovuta subito', () async {
      await seed(['a']);
      for (final corrupt in [
        'ieri',
        '-5',
        // Enorme ma parsabile: senza confronto in millisecondi prima del
        // DateTime, fromMillisecondsSinceEpoch lancerebbe RangeError a
        // ogni tick e il verificatore resterebbe bloccato per sempre.
        '9223372036854775807',
        '9999999999999999',
        fixedNow
            .add(const Duration(days: 30))
            .millisecondsSinceEpoch
            .toString(),
      ]) {
        await meta.setMetaValue(noteHashCompletedAtKey, corrupt);
        final result = await verifier().runBlock();
        expect(result.status, NoteHashBlockStatus.completed, reason: corrupt);
        expect(result.checked, 1, reason: corrupt);
      }
    });

    test('passata recente non dovuta; dopo 7 giorni riparte', () async {
      await seed(['a'], missing: false);
      await meta.setMetaValue(
        noteHashCompletedAtKey,
        fixedNow
            .subtract(const Duration(days: 6))
            .millisecondsSinceEpoch
            .toString(),
      );
      final notDue = await verifier().runBlock();
      expect(notDue.status, NoteHashBlockStatus.notDue);
      expect(notDue.checked, 0);
      expect(notDue.nextPassDueAt, fixedNow.add(const Duration(days: 1)));

      await meta.setMetaValue(
        noteHashCompletedAtKey,
        fixedNow
            .subtract(const Duration(days: 8))
            .millisecondsSinceEpoch
            .toString(),
      );
      final due = await verifier().runBlock();
      expect(due.status, NoteHashBlockStatus.completed);
      expect(due.checked, 1);
      expect(due.repaired, 0); // impronta già corretta: idempotente
      expect(due.needsBackfill, isFalse);
    });

    test(
      'checkpoint presente: riprende subito anche se passata recente',
      () async {
        await seed(['a', 'b', 'c']);
        await verifier(maxNotesPerBlock: 1).runBlock();
        // Simula: completed_at recente ma passata in corso (impronte
        // mancanti da finire) -> nessuna attesa dei 7 giorni.
        await meta.setMetaValue(
          noteHashCompletedAtKey,
          fixedNow.millisecondsSinceEpoch.toString(),
        );
        final resumed = await verifier(maxNotesPerBlock: 1).runBlock();
        expect(resumed.status, NoteHashBlockStatus.progressed);
        expect(resumed.checked, 1);
      },
    );

    test('pausa prima del blocco: nulla verificato né persistito', () async {
      await seed(['a', 'b']);
      final result = await verifier().runBlock(shouldPause: () => true);
      expect(result.status, NoteHashBlockStatus.paused);
      expect(result.checked, 0);
      expect(await meta.getMetaValue(noteHashCheckpointKey), isNull);
      final row = await dao.getById('a');
      expect(_storedFingerprint(row!), isNull);
    });

    test('pausa arrivata durante gli await iniziali: nessuna nota', () async {
      await seed(['a', 'b']);
      var calls = 0;
      // Libero al controllo iniziale, in pausa al ricontrollo dopo le
      // letture di checkpoint/chunk: nemmeno la prima nota si processa.
      final result = await verifier().runBlock(shouldPause: () => ++calls > 1);
      expect(result.status, NoteHashBlockStatus.paused);
      expect(result.checked, 0);
      expect(await meta.getMetaValue(noteHashCheckpointKey), isNull);
      final row = await dao.getById('a');
      expect(_storedFingerprint(row!), isNull);
    });

    test('pausa a metà blocco: checkpoint su quanto già fatto', () async {
      await seed(['a', 'b', 'c', 'd']);
      var calls = 0;
      // Falso per controllo iniziale, ricontrollo post-await e prima nota,
      // poi pausa (sync partita in corsa): fermo dopo due note.
      final result = await verifier().runBlock(shouldPause: () => ++calls > 3);
      expect(result.status, NoteHashBlockStatus.paused);
      expect(result.checked, 2);
      await expectRepaired('a');
      await expectRepaired('b');

      final resumed = await verifier().runBlock();
      expect(resumed.status, NoteHashBlockStatus.completed);
      expect(resumed.checked, 2);
      expect(resumed.passChecked, 4);
    });

    test('mai dirty, updated_at o content toccati', () async {
      await seed(['a', 'b'], stale: true);
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET dirty = 1, updated_at = 424242 WHERE id = ?',
        ['a'],
      );
      await db.rawUpdate(
        'UPDATE notes SET dirty = 0, updated_at = 777 WHERE id = ?',
        ['b'],
      );

      final result = await verifier().runBlock();
      expect(result.repaired, 2);

      final rows = await db.rawQuery(
        'SELECT id, content, dirty, updated_at FROM notes ORDER BY id',
      );
      expect(rows[0]['dirty'], 1);
      expect(rows[0]['updated_at'], 424242);
      expect(rows[0]['content'], 'contenuto a');
      expect(rows[1]['dirty'], 0);
      expect(rows[1]['updated_at'], 777);
      expect(rows[1]['content'], 'contenuto b');
      expect(await dao.dirtyIds(), {'a'});
    });

    test('ripara mancante, stantia e malformata; corretta intatta', () async {
      await dao.upsertBatch([
        _note('a', content: 'contenuto a'),
        _note('b', content: 'contenuto b'),
        _note('c', content: 'contenuto c'),
        _note('d', content: 'contenuto d'),
      ]);
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = NULL, '
        '$noteContentBytesColumn = NULL WHERE id = ?',
        ['a'],
      );
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = ?, '
        '$noteContentBytesColumn = ? WHERE id = ?',
        ['f' * 64, 999, 'b'],
      );
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = ?, '
        '$noteContentBytesColumn = ? WHERE id = ?',
        ['NON-HEX', -3, 'c'],
      );
      // d resta con impronta corretta dal DAO.

      final result = await verifier().runBlock();
      expect(result.checked, 4);
      expect(result.repaired, 3);
      for (final id in ['a', 'b', 'c', 'd']) {
        await expectRepaired(id);
      }
    });

    test('blocco limitato in byte: checkpoint avanza, passata '
        'completa solo a coda finita', () async {
      await dao.upsertBatch([
        _note('a', content: 'x' * 100),
        _note('b', content: 'y' * 100),
        _note('c', content: 'z' * 50),
      ]);
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = NULL, '
        '$noteContentBytesColumn = NULL',
      );
      // Budget stretto 150 byte: primo blocco solo a (100+100 > 150),
      // non completo nonostante il conteggio (200) non sia
      // raggiunto; secondo blocco b+c esatti nel budget.
      final v = verifier(maxBytesPerBlock: 150);
      final first = await v.runBlock();
      expect(first.status, NoteHashBlockStatus.progressed);
      expect(first.checked, 1);
      expect(first.repaired, 1);
      final second = await v.runBlock();
      expect(second.status, NoteHashBlockStatus.completed);
      expect(second.checked, 2);
      expect(second.passChecked, 3);
      for (final id in ['a', 'b', 'c']) {
        final row = await dao.getById(id);
        expect(
          row!.contentHash,
          computeNoteContentFingerprint(row.content).hash,
          reason: id,
        );
      }
    });

    test('nota enorme dopo una piccola: budget byte stretto, '
        'enorme da sola al blocco dopo', () async {
      await dao.upsertBatch([
        _note('a', content: 'x' * 10),
        _note('b', content: 'y' * 10000),
      ]);
      final db = await AppDatabase.instance.db;
      await db.rawUpdate(
        'UPDATE notes SET $noteContentHashColumn = NULL, '
        '$noteContentBytesColumn = NULL',
      );
      final v = verifier(maxBytesPerBlock: 150);
      final first = await v.runBlock();
      expect(first.status, NoteHashBlockStatus.progressed);
      expect(first.checked, 1);
      expect(first.repaired, 1);
      final second = await v.runBlock();
      expect(second.status, NoteHashBlockStatus.completed);
      expect(second.checked, 1);
      expect(second.passChecked, 2);
    });

    test('chunk vuoto con hasMore: passata non completa, '
        'checkpoint intatto o assente senza crash', () async {
      final fake = _QueuedChunkDao([
        (rows: const <NoteHashCheckRow>[], hasMore: true),
        (rows: [_checkRow('a', 'contenuto a')], hasMore: false),
        (rows: const <NoteHashCheckRow>[], hasMore: true),
        (rows: [_checkRow('b', 'contenuto b')], hasMore: false),
      ]);
      final v = NoteHashVerifier(
        notesDao: fake,
        syncMetaDao: meta,
        now: () => fixedNow,
      );
      // Senza checkpoint: niente completamento, niente checkpoint
      // inventato, completed_at non scritto; il tick dopo riprova.
      final first = await v.runBlock();
      expect(first.status, NoteHashBlockStatus.progressed);
      expect(first.checked, 0);
      expect(await meta.getMetaValue(noteHashCheckpointKey), isNull);
      expect(await meta.getMetaValue(noteHashCompletedAtKey), isNull);
      final second = await v.runBlock();
      expect(second.status, NoteHashBlockStatus.completed);
      expect(second.checked, 1);
      expect(second.passChecked, 1);

      // Con checkpoint in corso: resta quello, totali invariati.
      await meta.deleteMetaValue(noteHashCompletedAtKey);
      await meta.setMetaValue(
        noteHashCheckpointKey,
        '{"v":1,"after":"x","checked":5,"repairs":2}',
      );
      final third = await v.runBlock();
      expect(third.status, NoteHashBlockStatus.progressed);
      expect(third.checked, 0);
      expect(third.passChecked, 5);
      expect(third.passRepairs, 2);
      expect(
        await meta.getMetaValue(noteHashCheckpointKey),
        '{"v":1,"after":"x","checked":5,"repairs":2}',
      );
      expect(await meta.getMetaValue(noteHashCompletedAtKey), isNull);
      final fourth = await v.runBlock();
      expect(fourth.status, NoteHashBlockStatus.completed);
      expect(fourth.passChecked, 6);
      expect(fake.repairedIds, ['a', 'b']);
    });

    test('chunk più largo del budget: guardia loop stretta, '
        'prima riga sempre', () async {
      final fake = _QueuedChunkDao([
        (
          rows: [
            _checkRow('a', 'x' * 10),
            _checkRow('b', 'y' * 10000),
            _checkRow('c', 'z' * 10),
          ],
          hasMore: false,
        ),
        (
          rows: [_checkRow('b', 'y' * 10000), _checkRow('c', 'z' * 10)],
          hasMore: false,
        ),
        (rows: [_checkRow('c', 'z' * 10)], hasMore: false),
      ]);
      final v = NoteHashVerifier(
        notesDao: fake,
        syncMetaDao: meta,
        now: () => fixedNow,
        maxBytesPerBlock: 150,
      );
      // Piccola + enorme nello stesso chunk: l'enorme non entra nel
      // blocco e la passata non si dichiara completa.
      final first = await v.runBlock();
      expect(first.status, NoteHashBlockStatus.progressed);
      expect(first.checked, 1);
      expect(fake.repairedIds, ['a']);
      // Enorme prima riga: processata da sola oltre budget.
      final second = await v.runBlock();
      expect(second.status, NoteHashBlockStatus.progressed);
      expect(second.checked, 1);
      expect(fake.repairedIds, ['a', 'b']);
      final third = await v.runBlock();
      expect(third.status, NoteHashBlockStatus.completed);
      expect(third.checked, 1);
      expect(third.passChecked, 3);
    });

    test('libreria vuota: passata completa immediata', () async {
      final result = await verifier().runBlock();
      expect(result.status, NoteHashBlockStatus.completed);
      expect(result.checked, 0);
      expect(
        await meta.getMetaValue(noteHashCompletedAtKey),
        fixedNow.millisecondsSinceEpoch.toString(),
      );
    });
  });

  group('NoteHashPauseGate e cadenza tick', () {
    final start = DateTime.utc(2027, 1, 2, 12);

    test('pausa per sync, background e mutazione recente', () {
      final gate = NoteHashPauseGate(startedAt: start);
      final idle = start.add(noteHashIdleWindow);
      // Appena avviato: finestra di inattività non ancora trascorsa.
      expect(gate.isPausedAt(start), isTrue);
      expect(gate.isPausedAt(idle), isFalse);

      gate.syncing = true;
      expect(gate.isPausedAt(idle), isTrue);
      gate.syncing = false;

      gate.foreground = false;
      expect(gate.isPausedAt(idle), isTrue);
      gate.foreground = true;

      gate.recordActivity(idle);
      expect(gate.isPausedAt(idle.add(const Duration(seconds: 30))), isTrue);
      expect(gate.isPausedAt(idle.add(noteHashIdleWindow)), isFalse);
    });

    test('backfill: tick frequente solo se il blocco ha riparato', () {
      const backfill = NoteHashBlockResult.forTest(
        status: NoteHashBlockStatus.progressed,
        checked: 200,
        repaired: 200,
      );
      expect(noteHashNextTickDelay(backfill), noteHashBackfillTickInterval);

      const clean = NoteHashBlockResult.forTest(
        status: NoteHashBlockStatus.progressed,
        checked: 200,
      );
      expect(noteHashNextTickDelay(clean), noteHashTickInterval);

      const paused = NoteHashBlockResult.forTest(
        status: NoteHashBlockStatus.paused,
      );
      expect(noteHashNextTickDelay(paused), noteHashTickInterval);

      // Passata dovuta tra 7 giorni: ricontrollo cappato, non un timer
      // di una settimana; scadenza vicina: attesa esatta.
      final far = NoteHashBlockResult.forTest(
        status: NoteHashBlockStatus.notDue,
        nextPassDueAt: start.add(const Duration(days: 7)),
      );
      expect(noteHashNextTickDelay(far, now: start), noteHashNotDueRecheckCap);
      final near = NoteHashBlockResult.forTest(
        status: NoteHashBlockStatus.notDue,
        nextPassDueAt: start.add(const Duration(minutes: 5)),
      );
      expect(
        noteHashNextTickDelay(near, now: start),
        const Duration(minutes: 5),
      );
    });

    test('attività editor: pausa il gate senza svegliare la sync', () async {
      SharedPreferences.setMockInitialValues({});
      final gate = NoteHashPauseGate(startedAt: start);
      final idle = start.add(noteHashIdleWindow);
      expect(gate.isPausedAt(idle), isFalse);

      // Stesso collegamento del controller: il segnale attività dedicato
      // aggiorna l'inattività del gate.
      final activity = NoteActivityEvents();
      var activityAt = idle;
      activity.addListener(() => gate.recordActivity(activityAt));

      var mutations = 0;
      final notes = NotesNotifier(
        dao: _FakeNotesDao(),
        onMutationCommitted: () => mutations++,
        onNoteActivity: activity.notifyActivity,
      );
      addTearDown(notes.dispose);
      while (!notes.initialLoadComplete) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }

      // Scrittura editor, creazione e spostamento: attività segnalata,
      // canale mutazioni (sync) mai toccato.
      final created = notes.createNote();
      expect(gate.isPausedAt(idle), isTrue);
      activityAt = idle.add(const Duration(seconds: 10));
      notes.updateNote(created.id, content: 'battitura');
      expect(
        gate.isPausedAt(activityAt.add(const Duration(seconds: 30))),
        isTrue,
      );
      activityAt = idle.add(const Duration(seconds: 20));
      await notes.moveNote(created.id, 'cartella');
      expect(gate.isPausedAt(activityAt.add(noteHashIdleWindow)), isFalse);
      expect(mutations, 0);

      // Modifica nulla e spostamento nullo: nessuna attività.
      activityAt = idle.add(const Duration(days: 1));
      notes.updateNote(created.id, content: 'battitura');
      await notes.moveNote(created.id, 'cartella');
      expect(gate.lastActivityAt, idle.add(const Duration(seconds: 20)));

      await notes.flushPendingSaves();
      activity.dispose();
    });
  });
}
