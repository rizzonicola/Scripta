// STAB-07: il refresh cartelle non sovrascrive mutazioni in memoria non
// ancora persistite (drain coda scritture + generation).

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scripta/core/database/attachments_dao.dart';
import 'package:scripta/core/database/folders_dao.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/features/folders/providers/folder_provider.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

FolderRow _row(String id, String name) => FolderRow(
  id: id,
  name: name,
  parentId: null,
  isExpanded: true,
  updatedAt: 1000,
  deletedAt: null,
);

class _FakeFoldersDao implements FoldersDao {
  final Map<String, FolderRow> rows = {};
  Duration getActiveDelay = Duration.zero;

  @override
  Future<List<FolderRow>> getActive() async {
    final snapshot = rows.values.where((r) => !r.isDeleted).toList();
    if (getActiveDelay > Duration.zero) {
      await Future<void>.delayed(getActiveDelay);
    }
    return snapshot;
  }

  @override
  Future<void> upsert(FolderRow row) async {
    rows[row.id] = row;
  }

  @override
  Future<void> repairCycles(int now) async {}

  @override
  Future<void> cascadeSoftDelete(
    String rootFolderId,
    int now, {
    required DeleteNotesInFolders deleteNotesInFolders,
    required DeleteNotesInFolders deleteAttachmentsInFolders,
  }) async {
    final row = rows[rootFolderId];
    if (row != null) {
      rows[rootFolderId] = row.copyWith(updatedAt: now, deletedAt: now);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _FakeNotesDao implements NotesDao {
  @override
  Future<List<NoteRow>> getActive() async => const [];

  @override
  Future<List<NoteRow>> getByIds(Iterable<String> ids) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _FakeAttachmentsDao implements AttachmentsDao {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

final Provider<Ref> _refProvider = Provider<Ref>((ref) => ref);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<(ProviderContainer, FolderNotifier)> setup(_FakeFoldersDao dao) async {
    final container = ProviderContainer(
      overrides: [
        notesProvider.overrideWith(
          (ref) => NotesNotifier(dao: _FakeNotesDao()),
        ),
      ],
    );
    final folders = FolderNotifier(
      container.read(_refProvider),
      foldersDao: dao,
      notesDao: _FakeNotesDao(),
      attachmentsDao: _FakeAttachmentsDao(),
    );
    for (var i = 0; i < 100 && !folders.initialLoadComplete; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return (container, folders);
  }

  test('rename durante refresh: il refresh non lo reverta', () async {
    final dao = _FakeFoldersDao()..rows['a'] = _row('a', 'Vecchio nome');
    final (container, folders) = await setup(dao);
    addTearDown(container.dispose);

    dao.getActiveDelay = const Duration(milliseconds: 60);
    final refresh = folders.refreshFromDb();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    folders.renameFolder('a', 'Nuovo nome');
    await refresh;

    expect(folders.state.rootFolders.single.name, 'Nuovo nome');
    await folders.flushPendingWrites();
  });

  test('add durante refresh: la cartella nuova non sparisce', () async {
    final dao = _FakeFoldersDao()..rows['a'] = _row('a', 'Alpha');
    final (container, folders) = await setup(dao);
    addTearDown(container.dispose);

    dao.getActiveDelay = const Duration(milliseconds: 60);
    final refresh = folders.refreshFromDb();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    folders.addFolder('Beta');
    await refresh;

    expect(
      folders.state.rootFolders.map((f) => f.name),
      containsAll(['Alpha', 'Beta']),
    );
    await folders.flushPendingWrites();
  });

  test('delete durante refresh: la cartella non risorge', () async {
    final dao = _FakeFoldersDao()
      ..rows['a'] = _row('a', 'Alpha')
      ..rows['b'] = _row('b', 'Beta');
    final (container, folders) = await setup(dao);
    addTearDown(container.dispose);

    dao.getActiveDelay = const Duration(milliseconds: 60);
    final refresh = folders.refreshFromDb();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    folders.deleteFolder('a');
    await refresh;
    await folders.flushPendingWrites();

    expect(folders.state.rootFolders.map((f) => f.name), ['Beta']);
  });
}
