import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:scripta/app.dart';
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/utils/markdown_toolbar_actions.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:scripta/features/folders/providers/folder_provider.dart';
import 'package:material_ui/material_ui.dart';
import 'support/wait_until.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    final dbPath = p.join(
      Directory.systemTemp.path,
      'scripta_test_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    AppDatabase.debugDatabasePathOverride = dbPath;
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  test('MarkdownToolbarActions wraps selection with tags properly', () {
    final controller = TextEditingController(text: 'Hello World');
    controller.selection = const TextSelection(baseOffset: 6, extentOffset: 11);

    MarkdownToolbarActions.wrapSelection(controller, '**', '**');
    expect(controller.text, 'Hello **World**');
  });

  test('MarkdownToolbarActions prepends line properly', () {
    final controller = TextEditingController(text: 'First Line\nSecond Line');
    controller.selection = const TextSelection.collapsed(offset: 14);

    MarkdownToolbarActions.prependLine(controller, '# ');
    expect(controller.text, 'First Line\n# Second Line');
  });

  test('prependLine at offset zero stays before a leading newline', () {
    final controller = TextEditingController(text: '\nabc');
    controller.selection = const TextSelection.collapsed(offset: 0);

    MarkdownToolbarActions.prependLine(controller, '- ');

    expect(controller.text, '- \nabc');
    expect(controller.selection, const TextSelection.collapsed(offset: 2));
  });

  test('prependLine at offset zero works for an empty document', () {
    final controller = TextEditingController();
    controller.selection = const TextSelection.collapsed(offset: 0);

    MarkdownToolbarActions.prependLine(controller, '# ');

    expect(controller.text, '# ');
    expect(controller.selection, const TextSelection.collapsed(offset: 2));
  });

  test('AppLocalizations loads translations for it, en, fr', () async {
    final enL10n = await AppLocalizations.delegate.load(const Locale('en'));
    expect(enL10n.appName, 'Scripta');
    expect(enL10n.settings, 'Settings');

    final itL10n = await AppLocalizations.delegate.load(const Locale('it'));
    expect(itL10n.appName, 'Scripta');
    expect(itL10n.settings, 'Impostazioni');

    final frL10n = await AppLocalizations.delegate.load(const Locale('fr'));
    expect(frL10n.appName, 'Scripta');
    expect(frL10n.settings, 'Paramètres');
  });

  testWidgets(
    'Scripta app initial widget pump test — no fake welcome note/folders',
    (WidgetTester tester) async {
      // Su macOS la shell interroga il canale nativo all'avvio; nei widget test
      // il canale non esiste e il retry a 200 ms lascerebbe un timer pendente.
      const externalOpen = MethodChannel('io.github.scripta/external_open');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        externalOpen,
        (call) async => <Object?>[],
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          externalOpen,
          null,
        ),
      );

      // Solo il pump dell'app intera avvia letture SQLite non attese dal clock
      // finto: si lascia smaltire l'I/O prima del controllo dei timer pendenti
      // (che il framework esegue a fine corpo, prima dei tearDown). Le letture
      // serializzate (refresh allegati, poi la rilettura DAO del prune
      // posizioni PDF, non attesa) avanzano di uno stadio per pump: il
      // completamento in tempo reale si accoda nella zona finta e solo il
      // pump successivo emette la query seguente o cancella il timer di
      // lock-warning sqflite da 10 s di quella finita. Un singolo
      // runAsync+pump non basta: si interlacciano attesa reale e pump,
      // stesso budget totale di 1 s.
      await tester.pumpWidget(const ProviderScope(child: ScriptaApp()));
      await tester.pumpAndSettle();
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();
      }

      // Scripta title should be present
      expect(find.text('Scripta'), findsWidgets);
    },
  );

  test(
    'moveNote updates folderId and moves note between folders and root',
    () async {
      final container = ProviderContainer();
      final notesNotifier = container.read(notesProvider.notifier);
      addTearDown(() async {
        await notesNotifier.flushPendingSaves();
        container.dispose();
      });
      await waitUntil(() async => notesNotifier.initialLoadComplete);

      final note = notesNotifier.createNote(folderId: 'folder_a');
      expect(note.folderId, 'folder_a');

      await notesNotifier.moveNote(note.id, 'folder_b');
      final movedNote = container
          .read(notesProvider)
          .notes
          .firstWhere((n) => n.id == note.id);
      expect(movedNote.folderId, 'folder_b');

      await notesNotifier.moveNote(note.id, null);
      final rootNote = container
          .read(notesProvider)
          .notes
          .firstWhere((n) => n.id == note.id);
      expect(rootNote.folderId, isNull);
    },
  );

  test('moveFolder moves folder and prevents cyclic moves', () async {
    final container = ProviderContainer();
    final folderNotifier = container.read(folderProvider.notifier);
    addTearDown(() async {
      await folderNotifier.flushPendingWrites();
      container.dispose();
    });
    await waitUntil(() async => folderNotifier.initialLoadComplete);

    folderNotifier.addFolder('ParentFolder');
    final parent = container
        .read(folderProvider)
        .rootFolders
        .firstWhere((f) => f.name == 'ParentFolder');

    folderNotifier.addFolder('ChildFolder', parentId: parent.id);
    final updatedParent = container
        .read(folderProvider)
        .rootFolders
        .firstWhere((f) => f.id == parent.id);
    expect(updatedParent.children.length, 1);
    final child = updatedParent.children.first;

    // Moving parent into its child must fail (prevent cycle)
    final invalidMove = folderNotifier.moveFolder(parent.id, child.id);
    expect(invalidMove, isFalse);

    // Moving child to root must succeed
    final validMove = folderNotifier.moveFolder(child.id, null);
    expect(validMove, isTrue);

    final roots = container.read(folderProvider).rootFolders;
    expect(roots.any((f) => f.id == child.id), isTrue);
  });

  test('deleteFolder cascades to subfolders and notes inside them', () async {
    final container = ProviderContainer();
    final folderNotifier = container.read(folderProvider.notifier);
    final notesNotifier = container.read(notesProvider.notifier);
    addTearDown(() async {
      await notesNotifier.flushPendingSaves();
      await folderNotifier.flushPendingWrites();
      container.dispose();
    });
    await waitUntil(
      () async =>
          folderNotifier.initialLoadComplete &&
          notesNotifier.initialLoadComplete,
    );

    final parent = folderNotifier.addFolder('Progetti');
    final child = folderNotifier.addFolder(
      'Sotto-progetto',
      parentId: parent.id,
    );
    final noteInParent = notesNotifier.createNote(folderId: parent.id);
    final noteInChild = notesNotifier.createNote(folderId: child.id);

    // Attendere che le creazioni asincrone abbiano persistito su SQLite prima
    // di lanciare la cancellazione (polling sul DB, non un ritardo fisso).
    final dao = NotesDao();
    await waitUntil(
      () async =>
          await dao.getById(noteInParent.id) != null &&
          await dao.getById(noteInChild.id) != null,
    );

    folderNotifier.deleteFolder(parent.id);

    final roots = container.read(folderProvider).rootFolders;
    expect(roots.any((f) => f.id == parent.id), isFalse);
    expect(roots.any((f) => f.id == child.id), isFalse);

    // Attendiamo il completamento della cascade asincrona sul DB locale e il
    // conseguente refresh di notesProvider (vedi FolderNotifier.deleteFolder).
    await waitUntil(() async {
      final ids = container.read(notesProvider).notes.map((n) => n.id).toSet();
      return !ids.contains(noteInParent.id) && !ids.contains(noteInChild.id);
    });

    final activeNoteIds = container
        .read(notesProvider)
        .notes
        .map((n) => n.id)
        .toSet();
    expect(activeNoteIds.contains(noteInParent.id), isFalse);
    expect(activeNoteIds.contains(noteInChild.id), isFalse);
  });
}
