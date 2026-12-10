import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/core/theme/app_theme.dart';
import 'package:scripta/features/folders/providers/folder_provider.dart';
import 'package:scripta/features/notes/presentation/note_card.dart';
import 'package:scripta/features/notes/presentation/notes_list_view.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:scripta/features/workspace/providers/filtered_notes_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/wait_until.dart';

NoteCard _card(WidgetTester tester, String id) => tester
    .widgetList<NoteCard>(find.byType(NoteCard))
    .firstWhere((card) => card.note.id == id);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = p.join(
      Directory.systemTemp.path,
      'scripta_list_rebuild_${DateTime.now().microsecondsSinceEpoch}.db',
    );
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  test('aggiornare il contenuto non notifica la lista degli id', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notes = container.read(notesProvider.notifier);
    final folders = container.read(folderProvider.notifier);
    await waitUntil(
      () async => notes.initialLoadComplete && folders.initialLoadComplete,
    );

    final first = notes.createNote();
    notes.createNote();
    await notes.flushPendingSaves();

    final notifications = <FilteredNoteIds>[];
    container.listen(
      filteredNoteIdsProvider,
      (_, next) => notifications.add(next),
      fireImmediately: true,
    );
    notifications.clear();

    notes.updateNote(first.id, content: 'contenuto aggiornato');

    expect(notifications, isEmpty);
    expect(
      container.read(notesByIdProvider)[first.id]!.content,
      'contenuto aggiornato',
    );
  });

  testWidgets('solo la card della nota modificata viene ricostruita', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    // I notifier vanno creati dentro runAsync: se nascono nel fake-async del
    // test, il caricamento dal DB resta in attesa del clock finto e non
    // completa mai dentro runAsync.
    late final NotesNotifier notes;
    late final FolderNotifier folders;
    await tester.runAsync(() async {
      notes = container.read(notesProvider.notifier);
      folders = container.read(folderProvider.notifier);
      await waitUntil(
        () async => notes.initialLoadComplete && folders.initialLoadComplete,
      );
    });

    final first = notes.createNote();
    final second = notes.createNote();
    await tester.runAsync(notes.flushPendingSaves);
    addTearDown(notes.flushPendingSaves);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme(),
          localizationsDelegates: kAppLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: SizedBox(width: 380, child: NotesListView()),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final firstBefore = _card(tester, first.id);
    final secondBefore = _card(tester, second.id);

    notes.updateNote(first.id, content: 'contenuto aggiornato');
    await tester.pump();

    final firstAfter = _card(tester, first.id);
    final secondAfter = _card(tester, second.id);

    expect(identical(firstBefore, firstAfter), isFalse);
    expect(identical(secondBefore, secondAfter), isTrue);
    expect(firstAfter.note.content, 'contenuto aggiornato');

    await tester.runAsync(notes.flushPendingSaves);
  });

  testWidgets('allega e nuova nota sono allineati alla ricerca', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    late final NotesNotifier notes;
    late final FolderNotifier folders;
    await tester.runAsync(() async {
      notes = container.read(notesProvider.notifier);
      folders = container.read(folderProvider.notifier);
      await waitUntil(
        () async => notes.initialLoadComplete && folders.initialLoadComplete,
      );
    });
    notes.createNote();
    await tester.runAsync(notes.flushPendingSaves);
    addTearDown(notes.flushPendingSaves);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.lightTheme(),
          localizationsDelegates: kAppLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(
            body: SizedBox(width: 465, child: NotesListView()),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final search = find.byType(TextField);
    final attach = find.byKey(const ValueKey('attachFileButton'));
    final newNote = find.byKey(const ValueKey('newNoteButton'));

    // Il bordo destro dei pulsanti di azione deve coincidere con quello della
    // ricerca: senza questo, il Flexible del contatore lasciava uno spazio
    // variabile dopo i pulsanti sui telefoni larghi.
    expect(
      tester.getRect(newNote).right,
      moreOrLessEquals(tester.getRect(search).right, epsilon: 0.01),
    );

    // Altezza del riquadro colorato, non del tap target invisibile attorno.
    double visualHeight(Finder button) => tester
        .getSize(
          find.descendant(of: button, matching: find.byType(Material)).first,
        )
        .height;

    expect(visualHeight(attach), visualHeight(newNote));
  });
}
