import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scripta/core/database/app_database.dart';
import 'package:scripta/core/database/notes_dao.dart';
import 'package:scripta/core/l10n/app_localizations.dart';
import 'package:scripta/core/l10n/localization_delegates.dart';
import 'package:scripta/core/models/editor_mode.dart';
import 'package:scripta/core/theme/app_theme.dart';
import 'package:scripta/features/editor/presentation/note_editor_pane.dart';
import 'package:scripta/features/editor/providers/editor_provider.dart';
import 'package:scripta/features/notes/models/note_model.dart';
import 'package:scripta/features/notes/providers/notes_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/wait_until.dart';

// STAB-02 (verifica-02: refutato, residuo P3) — blocca con un widget test la
// proprietà su cui poggia il verdetto: lo stack undo vive nello State del
// campo, ricreato per nota tramite ValueKey('editor-$activeNoteId') in
// NoteEditorPane, nonostante l'UndoHistoryController sia condiviso. Quindi:
// edita A, passa a B, premi Undo -> B resta B (niente testo di A iniettato,
// niente salvataggio spurio). Se un refactor rimuove la key o sposta lo
// stack nel controller condiviso, questo test deve diventare rosso.
//
// Setup modellato su test/focus_mode_outline_test.dart (pannello vero +
// provider veri + DB temporaneo), in modalità Modifica.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppDatabase.ensureFactoryInitialized();
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = p.join(
      Directory.systemTemp.path,
      'scripta_undo_switch_${DateTime.now().microsecondsSinceEpoch}.db',
    );
  });

  tearDown(() async {
    await AppDatabase.instance.close();
    AppDatabase.debugDatabasePathOverride = null;
  });

  testWidgets('edita A, passa a B, undo: B resta invariata', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.runAsync(() async {
      final now = DateTime.now();
      await NotesDao().upsert(
        NoteModel(
          id: 'nota-a',
          title: 'Nota A',
          content: 'Testo originale di A.',
          createdAt: now,
          updatedAt: now,
        ).toRow(),
      );
      await NotesDao().upsert(
        NoteModel(
          id: 'nota-b',
          title: 'Nota B',
          content: 'Testo intatto di B.',
          createdAt: now,
          updatedAt: now,
        ).toRow(),
      );
      final notes = container.read(notesProvider.notifier);
      await waitUntil(() async => notes.initialLoadComplete);
      container.read(editorProvider.notifier).setMode(EditorMode.edit);
      notes.selectNote('nota-a');
    });

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.darkTheme(),
          localizationsDelegates: kAppLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: NoteEditorPane()),
        ),
      ),
    );
    await tester.pump();

    // Il campo di contenuto è il secondo TextField (titolo, poi corpo).
    Finder contentField() => find.byType(TextField).at(1);
    String contentText() =>
        tester.widget<TextField>(contentField()).controller!.text;

    expect(contentText(), 'Testo originale di A.');

    // Tocca il campo e lascia che il valore INIZIALE di A atterri sullo
    // stack undo prima di editare. UndoHistory registra i valori con un
    // throttle di ~500 ms, ma il push iniziale al mount viene scartato
    // (shouldChangeUndoStack richiede una selezione valida e il controller
    // popolato via `text =` ha selezione invalida): il primo valore
    // registrabile è quello al tap, che rende la selezione valida.
    // Editando dentro quella finestra di throttle, il push pendente
    // registrerebbe direttamente il testo già modificato (l'argomento del
    // throttle si aggiorna a ogni cambio), l'originale non entrerebbe mai
    // nello stack e l'undo sarebbe un no-op: è il comportamento del
    // framework per qualunque TextField (coalescing della prima
    // battitura), non un bug di isolamento tra note.
    await tester.tap(contentField());
    await tester.pump(const Duration(milliseconds: 700));

    // Edita A e lascia che lo stack undo registri la modifica.
    await tester.enterText(contentField(), 'Testo MODIFICATO di A.');
    await tester.pump(const Duration(milliseconds: 700));
    expect(contentText(), 'Testo MODIFICATO di A.');

    // Premessa: in A l'undo funziona davvero (altrimenti il test sotto non
    // proverebbe nulla: passerebbe anche con uno stack sempre vuoto).
    await tester.tap(find.byIcon(Icons.undo_rounded));
    await tester.pump(const Duration(milliseconds: 700));
    expect(
      contentText(),
      'Testo originale di A.',
      reason: 'premessa: lo stack undo di A deve contenere la modifica',
    );
    await tester.tap(find.byIcon(Icons.redo_rounded));
    await tester.pump(const Duration(milliseconds: 700));
    expect(contentText(), 'Testo MODIFICATO di A.');

    // Passa a B: il campo viene ricreato (ValueKey per nota), stack nuovo.
    container.read(notesProvider.notifier).selectNote('nota-b');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    expect(contentText(), 'Testo intatto di B.');

    // Undo in B prima di averla editata: no-op. B non deve ricevere né il
    // testo originale né quello modificato di A, né in UI né in provider.
    await tester.tap(find.byIcon(Icons.undo_rounded));
    await tester.pump(const Duration(milliseconds: 700));

    expect(
      contentText(),
      'Testo intatto di B.',
      reason: 'undo dopo il cambio nota non deve toccare la nota B',
    );
    final notesById = {
      for (final n in container.read(notesProvider).notes) n.id: n,
    };
    expect(notesById['nota-b']!.content, 'Testo intatto di B.');
    expect(
      notesById['nota-a']!.content,
      'Testo MODIFICATO di A.',
      reason: 'la modifica di A resta salvata su A, non si sposta su B',
    );

    // Anche Redo in B è un no-op simmetrico.
    await tester.tap(find.byIcon(Icons.redo_rounded));
    await tester.pump(const Duration(milliseconds: 700));
    expect(contentText(), 'Testo intatto di B.');
  });
}
