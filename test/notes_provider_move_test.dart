import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:scripta/core/database/note_content_hash.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';

/// Fake in-memory di [NotesDao]: evita di aprire un vero database SQLite nei
/// test unitari (che richiederebbe sqflite_common_ffi), pur esercitando
/// esattamente la stessa interfaccia usata da [NotesNotifier].
class FakeNotesDao implements NotesDao {
  final Map<String, NoteRow> _rows = {};
  bool failUpserts = false;

  @override
  Future<List<String>> allIds() async => _rows.keys.toList();

  @override
  Future<Set<String>> dirtyIds() async => {};

  @override
  Future<List<NoteRow>> getAllIncludingDeleted() async => _rows.values.toList();

  @override
  Future<void> purgeTombstonesByIds(
    Iterable<String> ids, {
    DatabaseExecutor? executor,
  }) async {
    for (final id in ids) {
      _rows.remove(id);
    }
  }

  @override
  Future<void> upsertCleanBatch(
    List<NoteRow> rows, {
    DatabaseExecutor? executor,
    Set<String> dirtyIds = const {},
    Map<String, NoteContentFingerprint> verifiedFingerprints = const {},
  }) async {
    for (final row in rows) {
      _rows[row.id] = row;
    }
  }

  @override
  Future<bool> hasAny() async => _rows.isNotEmpty;

  @override
  Future<List<NoteRow>> getActive() async =>
      _rows.values.where((r) => !r.isDeleted).toList();

  @override
  Future<int> countActive() async =>
      _rows.values.where((r) => !r.isDeleted).length;

  @override
  Future<int> countDirty() async => 0;

  @override
  Future<NoteRow?> getById(String id) async => _rows[id];

  @override
  Future<List<NoteRow>> getByIds(Iterable<String> ids) async => [
    for (final id in ids)
      if (_rows[id] != null) _rows[id]!,
  ];

  @override
  Future<void> upsert(NoteRow row) async {
    if (failUpserts) throw StateError('disco pieno');
    _rows[row.id] = row;
  }

  @override
  Future<void> applyRemoteLWW(NoteRow remote) async {
    final local = _rows[remote.id];
    if (local == null || remote.updatedAt >= local.updatedAt) {
      _rows[remote.id] = remote;
    }
  }

  @override
  Future<void> applyRemoteLWWBatch(List<NoteRow> remotes) async {
    for (final remote in remotes) {
      await applyRemoteLWW(remote);
    }
  }

  @override
  Future<List<String>> applyRemoteLWWBatchWithConflictCopyIds(
    List<NoteRow> remotes,
  ) async {
    await applyRemoteLWWBatch(remotes);
    return const [];
  }

  @override
  Future<void> upsertBatch(List<NoteRow> rows) async {
    for (final row in rows) {
      _rows[row.id] = row;
    }
  }

  @override
  Future<void> updateMetadataOnly(NoteRow row) async {
    if (failUpserts) throw StateError('disco pieno');
    final existing = _rows[row.id];
    if (existing == null || existing.content != row.content) {
      await upsert(row);
    } else {
      _rows[row.id] = row.copyWith(
        contentHash: existing.contentHash,
        contentBytes: existing.contentBytes,
      );
    }
  }

  @override
  Future<void> updateMetadataOnlyBatch(List<NoteRow> list) async {
    for (final row in list) {
      await updateMetadataOnly(row);
    }
  }

  @override
  Future<List<NoteRow>> listDirty() async => _rows.values.toList();

  @override
  Future<void> markSynced(
    Iterable<NoteRow> pushed, {
    DatabaseExecutor? executor,
  }) async {}

  @override
  Future<void> purgeCleanTombstones() async {}

  @override
  Future<void> deleteCleanNotIn(Set<String> serverIds) async {}

  @override
  Future<void> softDeleteByFoldersInTransaction(
    Transaction txn,
    List<String> folderIds,
    int now,
  ) async {
    for (final id in _rows.keys.toList()) {
      final r = _rows[id]!;
      if (folderIds.contains(r.folderId) && !r.isDeleted) {
        _rows[id] = r.copyWith(updatedAt: now, deletedAt: now);
      }
    }
  }

  @override
  Future<void> replaceId(String oldId, String newId) async {
    final row = _rows.remove(oldId);
    if (row == null) return;
    _rows[newId] = NoteRow(
      id: newId,
      title: row.title,
      content: row.content,
      folderId: row.folderId,
      isFavorite: row.isFavorite,
      isPinned: row.isPinned,
      orderIndex: row.orderIndex,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
      deletedAt: row.deletedAt,
    );
  }

  NoteMetaRow _metaOf(NoteRow r) => NoteMetaRow(
    id: r.id,
    title: r.title,
    folderId: r.folderId,
    isFavorite: r.isFavorite,
    isPinned: r.isPinned,
    orderIndex: r.orderIndex,
    createdAt: r.createdAt,
    updatedAt: r.updatedAt,
    deletedAt: r.deletedAt,
    // Il fake non traccia lo stato dirty (dirtyIds() è sempre vuoto).
    dirty: false,
    contentHash: r.contentHash,
    contentBytes: r.contentBytes,
  );

  @override
  Future<List<NoteMetaRow>> getAllMetaIncludingDeleted() async =>
      _rows.values.map(_metaOf).toList();

  @override
  Future<List<NoteMetaRow>> getMetaByIds(Iterable<String> ids) async => [
    for (final id in ids)
      if (_rows[id] != null) _metaOf(_rows[id]!),
  ];

  @override
  Future<Map<String, String>> getContentsByIds(Iterable<String> ids) async => {
    for (final id in ids)
      if (_rows[id] != null) id: _rows[id]!.content,
  };

  @override
  Future<bool> repairFingerprintIfContentUnchanged(
    String id,
    String expectedContent, {
    NoteContentFingerprint? fingerprint,
  }) async {
    final row = _rows[id];
    if (row == null || row.content != expectedContent) return false;
    final fp = fingerprint ?? computeNoteContentFingerprint(expectedContent);
    _rows[id] = row.copyWith(contentHash: fp.hash, contentBytes: fp.bytes);
    return true;
  }

  @override
  Future<int> repairFingerprintsBatch(
    List<({String id, String content, NoteContentFingerprint fingerprint})>
    repairs, {
    bool markDirty = false,
  }) async {
    var repaired = 0;
    for (final repair in repairs) {
      if (await repairFingerprintIfContentUnchanged(
        repair.id,
        repair.content,
        fingerprint: repair.fingerprint,
      )) {
        repaired++;
      }
    }
    return repaired;
  }

  @override
  Future<({List<NoteHashCheckRow> rows, bool hasMore})> noteHashCheckChunk({
    String? afterId,
    int limit = 200,
    int maxBytes = 512 * 1024,
  }) async {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'deve essere positivo');
    }
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'deve essere positivo');
    }
    final sorted = _rows.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    final all = [
      for (final r in sorted)
        if (afterId == null || r.id.compareTo(afterId) > 0)
          NoteHashCheckRow(
            id: r.id,
            content: r.content,
            storedHash: r.contentHash,
            storedBytes: r.contentBytes,
          ),
    ];
    final selected = <NoteHashCheckRow>[];
    var bytes = 0;
    for (final row in all.take(limit)) {
      if (selected.isNotEmpty && bytes >= maxBytes) break;
      selected.add(row);
      bytes += computeNoteContentFingerprint(row.content).bytes;
    }
    return (rows: selected, hasMore: selected.length < all.length);
  }

  @override
  Future<void> hardDeleteAll() async => _rows.clear();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('NotesNotifier.moveNote', () {
    test('updates folderId and bumps updatedAt on move', () async {
      final notifier = NotesNotifier(dao: FakeNotesDao());
      // Nessuna nota preesistente: il DB locale è vuoto al primo avvio
      // (zero seeding), quindi non serve attendere alcun caricamento.
      await Future<void>.delayed(Duration.zero);

      final note = notifier.createNote(folderId: 'personal-folder-id');
      final beforeMove = notifier.state.notes.firstWhere(
        (n) => n.id == note.id,
      );
      expect(beforeMove.folderId, 'personal-folder-id');

      await notifier.moveNote(note.id, 'work-folder-id');

      final afterMove = notifier.state.notes.firstWhere((n) => n.id == note.id);
      expect(afterMove.folderId, 'work-folder-id');
      expect(
        afterMove.updatedAt.isAfter(beforeMove.updatedAt) ||
            afterMove.updatedAt.isAtSameMomentAs(beforeMove.updatedAt),
        isTrue,
      );
    });

    test('moving to null (root) clears the folder', () async {
      final notifier = NotesNotifier(dao: FakeNotesDao());
      await Future<void>.delayed(Duration.zero);

      final note = notifier.createNote(folderId: 'folder-a');
      await notifier.moveNote(note.id, null);

      final updated = notifier.state.notes.firstWhere((n) => n.id == note.id);
      expect(updated.folderId, isNull);
    });

    test('moving to the same folder is a no-op', () async {
      final notifier = NotesNotifier(dao: FakeNotesDao());
      await Future<void>.delayed(Duration.zero);

      final note = notifier.createNote(folderId: 'folder-a');
      final before = notifier.state.notes.firstWhere((n) => n.id == note.id);

      await notifier.moveNote(note.id, 'folder-a');

      final after = notifier.state.notes.firstWhere((n) => n.id == note.id);
      expect(after.updatedAt, before.updatedAt);
      expect(after.folderId, 'folder-a');
    });

    test(
      'se il DB rifiuta la scrittura lo spostamento viene annullato',
      () async {
        final dao = FakeNotesDao();
        final notifier = NotesNotifier(dao: dao);
        await Future<void>.delayed(Duration.zero);

        final note = notifier.createNote(folderId: 'folder-a');
        await Future<void>.delayed(Duration.zero);

        dao.failUpserts = true;
        await expectLater(
          notifier.moveNote(note.id, 'folder-b'),
          throwsStateError,
        );

        final after = notifier.state.notes.firstWhere((n) => n.id == note.id);
        expect(after.folderId, 'folder-a');
        expect((await dao.getById(note.id))!.folderId, 'folder-a');
      },
    );

    test(
      'deleteNote removes it from the active list and persists a tombstone',
      () async {
        final dao = FakeNotesDao();
        final notifier = NotesNotifier(dao: dao);
        await Future<void>.delayed(Duration.zero);

        final note = notifier.createNote();
        await notifier.deleteNote(note.id);

        expect(notifier.state.notes.any((n) => n.id == note.id), isFalse);

        final stored = await dao.getById(note.id);
        expect(stored, isNotNull);
        expect(stored!.isDeleted, isTrue);
      },
    );
  });
}
