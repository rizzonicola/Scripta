import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/utils/app_commands.dart';
import '../../../core/utils/markdown_toolbar_actions.dart';
import '../../notes/providers/notes_provider.dart';
import '../models/editor_state_model.dart';
import '../models/search_highlighting_text_controller.dart';
import '../providers/editor_provider.dart';
import '../providers/note_search_provider.dart';
import 'focus_mode_exit_button.dart';
import 'markdown_editor_field.dart';
import 'markdown_rendered_view.dart';
import 'markdown_toolbar.dart';
import 'note_search_bar.dart';
import 'reading_meta_footer.dart';
import '../../sync/providers/sync_provider.dart';

class NoteEditorPane extends ConsumerStatefulWidget {
  const NoteEditorPane({super.key});

  @override
  ConsumerState<NoteEditorPane> createState() => _NoteEditorPaneState();
}

class _NoteEditorPaneState extends ConsumerState<NoteEditorPane> {
  late final TextEditingController _titleController;

  // Tipizzato sul sottotipo (non sulla classe base `TextEditingController`)
  // così da poter chiamare `.setMatches(...)` qui sotto senza cast: resta
  // comunque un `TextEditingController` a tutti gli effetti per
  // `MarkdownToolbar`/`MarkdownEditorField`/`UndoHistoryController`, che
  // continuano a riceverlo tipizzato sulla classe base (vedi doc di
  // [SearchHighlightingTextEditingController] per il razionale completo).
  late final SearchHighlightingTextEditingController _contentController;
  late final UndoHistoryController _undoController;
  final FocusNode _contentFocusNode = FocusNode();

  /// Totale della ricerca nel testo RESO, posseduto da questo pannello perché
  /// è l'unico punto in cui barra e vista di lettura convivono. Prima era un
  /// provider globale scritto dalla vista e letto dalla barra.
  final ValueNotifier<int> _renderedSearchTotal = ValueNotifier<int>(0);

  String? _currentNoteId;

  /// Vero quando una sincronizzazione controller post-frame è già in coda
  /// (STAB-01: mai mutare i controller durante il build).
  bool _controllerSyncScheduled = false;

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController();
    _contentController = SearchHighlightingTextEditingController();
    _undoController = UndoHistoryController();

    // Initial note load
    final activeNote = ref.read(activeNoteProvider);
    if (activeNote != null) {
      _currentNoteId = activeNote.id;
      _titleController.text = activeNote.title;
      _contentController.text = activeNote.content;
    }

    // Seed iniziale dell'evidenziazione: `ref.listen` in `build()` (vedi
    // sotto) propaga solo i CAMBIAMENTI successivi alla sua registrazione,
    // non lo stato già presente al momento del mount. Se questo pannello
    // viene montato per la prima volta con una ricerca già attiva (es.
    // navigazione da un risultato della ricerca globale, che imposta
    // `noteSearchProvider` PRIMA che questo widget venga inserito
    // nell'albero — vedi `notes_list_view.dart`), senza questo seed
    // esplicito l'evidenziazione comparirebbe solo al successivo cambio di
    // occorrenza attiva, non subito all'apertura.
    final initialHighlight = ref.read(noteSearchHighlightDataProvider);
    _contentController.setMatches(initialHighlight.$1, initialHighlight.$2);
  }

  @override
  void dispose() {
    _titleController.dispose();
    _contentController.dispose();
    _undoController.dispose();
    _contentFocusNode.dispose();
    _renderedSearchTotal.dispose();
    super.dispose();
  }

  /// Scrive [text] nel [controller] solo se è davvero diverso: evita di
  /// azzerare inutilmente selezione/composizione e di notificare i listener
  /// (TextField, haptics, undo) quando titolo/contenuto sono già allineati.
  ///
  /// Con [preserveSelection] (aggiornamento esterno della STESSA nota, es.
  /// sync) selezione e composizione vengono mantenute, clampate alla nuova
  /// lunghezza, invece di saltare a inizio/fine testo (STAB-01).
  void _setControllerText(
    TextEditingController controller,
    String text, {
    bool preserveSelection = false,
  }) {
    if (controller.text == text) return;
    if (!preserveSelection) {
      controller.text = text;
      return;
    }
    final selection = controller.selection;
    int clampOffset(int offset) =>
        offset < 0 ? 0 : (offset > text.length ? text.length : offset);
    final composing = controller.value.composing;
    controller.value = TextEditingValue(
      text: text,
      selection: selection.isValid
          ? TextSelection(
              baseOffset: clampOffset(selection.baseOffset),
              extentOffset: clampOffset(selection.extentOffset),
              affinity: selection.affinity,
              isDirectional: selection.isDirectional,
            )
          : TextSelection.collapsed(offset: text.length),
      composing:
          composing.isValid &&
              composing.start <= text.length &&
              composing.end <= text.length
          ? composing
          : TextRange.empty,
    );
  }

  /// STAB-01: programma l'allineamento dei controller DOPO il frame corrente
  /// invece di mutarli sincronicamente in build (rischio setState-during-build
  /// nel TextField e azzeramento selezione/composizione). Durante una
  /// composizione IME attiva l'allineamento viene rimandato al frame
  /// successivo finché la composizione non termina: il testo in composizione
  /// non viene mai sovrascritto da un aggiornamento esterno.
  void _scheduleControllerSync() {
    if (_controllerSyncScheduled) return;
    _controllerSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _controllerSyncScheduled = false;
      if (!mounted) return;
      final composing = _contentController.value.composing;
      if (composing.isValid && !composing.isCollapsed) {
        _scheduleControllerSync();
        return;
      }
      _syncControllersToNoteId(
        ref.read(notesProvider).activeNoteId,
        preserveSelection: true,
      );
    });
  }

  /// Riallinea SOLO i controller di testo (titolo/contenuto) alla nota
  /// indicata da [nextId].
  ///
  /// Deliberatamente priva di qualunque side-effect su provider (niente
  /// `flushPendingSaves`/`onNoteChangedOrClosed`). Va invocata fuori dal
  /// build (listener di cambio nota o post-frame, vedi
  /// [_scheduleControllerSync]): mutare un TextEditingController durante il
  /// build notifica il TextField a build in corso (STAB-01).
  ///
  /// IMPORTANTE: [_currentNoteId] viene aggiornato SOLO se i controller sono
  /// stati effettivamente scritti con i dati di [nextId]. In passato veniva
  /// aggiornato in ogni caso: se la lettura di `activeNoteProvider` non
  /// corrispondeva (ancora) a [nextId], i controller restavano con il testo
  /// della nota PRECEDENTE ma il pannello li considerava già allineati, e
  /// nessun build successivo li correggeva più (sintomo: passando da "Sola
  /// lettura" a "Modifica" appariva la nota A al posto della B, finché un
  /// cambio di layout — es. schermo intero — ricreava il pannello da zero).
  void _syncControllersToNoteId(
    String? nextId, {
    bool preserveSelection = false,
  }) {
    if (nextId == null) {
      _setControllerText(_titleController, '');
      _setControllerText(_contentController, '');
      _currentNoteId = null;
      return;
    }

    final activeNote = ref.read(activeNoteProvider);
    // Se l'id richiesto non è (ancora) in lista, `activeNoteProvider` è null
    // (STAB-16, niente fallback sulla prima nota): NON si scrive nulla e si
    // lascia `_currentNoteId` invariato, così il prossimo allineamento riprova.
    if (activeNote == null || activeNote.id != nextId) return;

    // La selezione si preserva solo per aggiornamenti della stessa nota;
    // a un cambio nota gli offset della nota precedente non hanno senso.
    final preserve = preserveSelection && _currentNoteId == nextId;
    _setControllerText(
      _titleController,
      activeNote.title,
      preserveSelection: preserve,
    );
    _setControllerText(
      _contentController,
      activeNote.content,
      preserveSelection: preserve,
    );
    _currentNoteId = nextId;
  }

  void _onActiveNoteIdChanged(String? prevId, String? nextId) {
    if (nextId == _currentNoteId) return;

    if (_currentNoteId != null) {
      // La sync del cambio nota è centralizzata nella shell (unico osservatore
      // di activeNoteId, incluse le transizioni da/verso null). Qui resta solo
      // il flush locale prima di considerare chiusa la nota precedente.
      ref.read(notesProvider.notifier).flushPendingSavesInBackground();
    }

    _syncControllersToNoteId(nextId);
  }

  @override
  Widget build(BuildContext context) {
    // Listen to note switching without causing builds on note content changes
    ref.listen<String?>(
      notesProvider.select((s) => s.activeNoteId),
      _onActiveNoteIdChanged,
    );

    // Propaga occorrenze + indice attivo della ricerca interna al
    // controller custom del campo di contenuto (vedi
    // `SearchHighlightingTextEditingController`), che se ne occupa per
    // disegnare l'evidenziazione. Fatto tramite `ref.listen` (non
    // `ref.watch` + chiamata diretta durante `build`): `setMatches`
    // notifica i propri listener (il `TextField` sottostante), e farlo
    // sincronamente DURANTE il build di questo widget rischierebbe un
    // "setState durante il build" in quel campo — `ref.listen` esegue
    // invece il callback subito DOPO che il build corrente è completato.
    ref.listen<NoteSearchHighlightData>(noteSearchHighlightDataProvider, (
      previous,
      next,
    ) {
      _contentController.setMatches(next.$1, next.$2);
    });

    final activeNoteId = ref.watch(notesProvider.select((s) => s.activeNoteId));
    final editorMode = ref.watch(editorProvider.select((s) => s.mode));

    // STAB-01: MAI mutare i controller in build. In condizioni normali è
    // `_onActiveNoteIdChanged` (fuori dal build) ad allinearli al cambio
    // nota. Restano due finestre, coperte da un allineamento post-frame che
    // preserva selezione/composizione:
    // - il cambio di nota avviene in "Sola lettura", con il campo di testo
    //   fuori dall'albero: il listener potrebbe non aver ancora propagato;
    // - la STESSA nota viene aggiornata da fuori (sync): l'id non cambia,
    //   quindi serve il confronto col contenuto. Durante la digitazione lo
    //   stato è già uguale ai controller (updateNote a ogni battitura) e il
    //   pending locale vince in provider, quindi non si programma nulla.
    // `listen`, non `watch`: un aggiornamento esterno deve allineare i
    // controller, ma la digitazione locale non deve ricostruire il pannello
    // a ogni battitura.
    ref.listen(
      activeNoteProvider.select(
        (n) => n == null ? null : (n.id, n.title, n.content),
      ),
      (previous, next) {
        if (next != null &&
            next.$1 == ref.read(notesProvider).activeNoteId &&
            (next.$2 != _titleController.text ||
                next.$3 != _contentController.text)) {
          _scheduleControllerSync();
        }
      },
    );
    if (activeNoteId != _currentNoteId) {
      _scheduleControllerSync();
    }
    final isFocusMode = ref.watch(editorProvider.select((s) => s.isFocusMode));
    final isNoteSearchActive = ref.watch(
      noteSearchProvider.select((s) => s.isActive),
    );
    final activeSearchMatch = ref.watch(activeNoteSearchMatchProvider);

    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    if (activeNoteId == null) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.draw_outlined,
              size: 56,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.25),
            ),
            const SizedBox(height: 16),
            Text(
              l10n.noNotes,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: () {
                ref.read(notesProvider.notifier).createNote();
              },
              child: Text(l10n.newNote),
            ),
          ],
        ),
      );
    }

    // Condivisa tra il campo di editing e la toolbar: entrambi i percorsi
    // devono salvare esattamente allo stesso modo (vedi doc di
    // `MarkdownToolbar.onContentChanged` per il perché è indispensabile
    // anche per i pulsanti della toolbar, non solo per la digitazione).
    void handleContentChanged(String val) {
      // Finestra transitoria (review-02 P2-10): nota attiva non ancora in
      // lista/controller non allineati — il testo nei controller è quello
      // della nota precedente e NON va scritto sopra l'id attivo. Le
      // battiture in questa finestra si perdono, ma non corrompono
      // un'altra nota; l'allineamento post-frame la chiude subito.
      if (_currentNoteId != activeNoteId) return;
      ref.read(notesProvider.notifier).updateNote(activeNoteId, content: val);
      ref.read(syncProvider.notifier).notifyEditorActivity();
    }

    // Formattazione da tastiera (Ctrl/Cmd + B, I, K, 1-3): stessa logica e
    // stesso salvataggio dei pulsanti della toolbar (`handleContentChanged`).
    // Legata al focus del campo di testo, quindi attiva solo mentre si
    // scrive nell'editor in modalità Modifica.
    void formatShortcut(VoidCallback action) {
      // Solo se si sta scrivendo nel corpo: nel titolo non ha senso
      // inserire markup nel contenuto.
      if (!_contentFocusNode.hasFocus) return;
      action();
      handleContentChanged(_contentController.text);
    }

    final formattingBindings = <ShortcutActivator, VoidCallback>{
      if (editorMode == EditorMode.edit) ...{
        editorActivatorFor(EditorCommand.bold): () => formatShortcut(
          () => MarkdownToolbarActions.wrapSelection(
            _contentController,
            '**',
            '**',
            defaultText: 'bold text',
          ),
        ),
        editorActivatorFor(EditorCommand.italic): () => formatShortcut(
          () => MarkdownToolbarActions.wrapSelection(
            _contentController,
            '*',
            '*',
            defaultText: 'italic text',
          ),
        ),
        editorActivatorFor(EditorCommand.link): () => formatShortcut(
          () => MarkdownToolbarActions.insertLink(_contentController),
        ),
        editorActivatorFor(EditorCommand.heading1): () => formatShortcut(
          () => MarkdownToolbarActions.prependLine(_contentController, '# '),
        ),
        editorActivatorFor(EditorCommand.heading2): () => formatShortcut(
          () => MarkdownToolbarActions.prependLine(_contentController, '## '),
        ),
        editorActivatorFor(EditorCommand.heading3): () => formatShortcut(
          () => MarkdownToolbarActions.prependLine(_contentController, '### '),
        ),
      },
    };

    return CallbackShortcuts(
      bindings: formattingBindings,
      child: Stack(
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Barra di ricerca interna alla nota (vedi note_search_bar.dart):
              // funziona identicamente sopra a entrambe le modalità sotto,
              // quindi vive qui, fuori dal ramo Modifica/Lettura.
              if (isNoteSearchActive)
                NoteSearchBar(renderedTotal: _renderedSearchTotal),

              // Toolbar (visible only in Edit Mode when NOT in Focus Mode)
              if (editorMode == EditorMode.edit && !isFocusMode) ...[
                MarkdownToolbar(
                  contentController: _contentController,
                  undoController: _undoController,
                  onContentChanged: handleContentChanged,
                ),
              ],

              // Content Area: Either Rendered View (Read-Only) or Editable Text Field (Edit)
              Expanded(
                child: editorMode == EditorMode.readOnly
                    ? _ReadOnlyNoteView(
                        onSearchTotalChanged: (total) =>
                            _renderedSearchTotal.value = total,
                      )
                    : MarkdownEditorField(
                        key: ValueKey('editor-$activeNoteId'),
                        noteId: activeNoteId,
                        titleController: _titleController,
                        contentController: _contentController,
                        undoController: _undoController,
                        contentFocusNode: _contentFocusNode,
                        activeSearchMatch: activeSearchMatch,
                        onTitleChanged: (val) {
                          // Vedi handleContentChanged (P2-10).
                          if (_currentNoteId != activeNoteId) return;
                          ref
                              .read(notesProvider.notifier)
                              .updateNote(activeNoteId, title: val);
                          ref
                              .read(syncProvider.notifier)
                              .notifyEditorActivity();
                        },
                        onContentChanged: handleContentChanged,
                      ),
              ),
            ],
          ),

          // Discrete Floating Exit Button when in Focus Mode
          if (isFocusMode)
            const Positioned(top: 12, right: 12, child: FocusModeExitButton()),
        ],
      ),
    );
  }
}

class _ReadOnlyNoteView extends ConsumerWidget {
  const _ReadOnlyNoteView({required this.onSearchTotalChanged});

  final ValueChanged<int> onSearchTotalChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // `.select` su (titolo, contenuto, metadati) invece dell'intero
    // `NoteModel`: `activeNoteProvider` restituisce una nuova istanza di
    // `NoteModel` ad OGNI aggiornamento della nota attiva (`NoteModel` non ha
    // `==` per valore, vedi note_model.dart), incluse modifiche a campi che
    // questo widget non usa affatto per il rendering (pin, cartella, ordine,
    // preferito...). Un record ha invece uguaglianza strutturale nativa in
    // Dart: questa vista si ricostruisce quindi solo quando uno dei valori
    // mostrati cambia davvero.
    final activeNoteTitleContent = ref.watch(
      activeNoteProvider.select(
        (n) => n == null
            ? null
            : (
                n.id,
                n.title,
                n.content,
                ReadingMetadata(
                  wordCount: n.wordCount,
                  readingTimeMinutes: n.readingTimeMinutes,
                  updatedAt: n.updatedAt,
                ),
              ),
      ),
    );
    if (activeNoteTitleContent == null) return const SizedBox.shrink();
    final (noteId, title, content, metadata) = activeNoteTitleContent;
    final isFocusMode = ref.watch(editorProvider.select((s) => s.isFocusMode));

    // La ricerca interna non cambia più vista: `MarkdownRenderedView` legge
    // `noteSearchProvider` e evidenzia l'occorrenza attiva con la selezione
    // ancorata al modello, mantenendo il rendering formattato.
    return MarkdownRenderedView(
      // La key resetta scroll/selezione quando si cambia nota: la posizione
      // di lettura viene comunque ripristinata dalla memoria per nota.
      key: ValueKey('read-$noteId'),
      noteId: noteId,
      title: title,
      content: content,
      metadata: metadata,
      showOutline: !isFocusMode,
      onEdit: () => ref.read(editorProvider.notifier).setMode(EditorMode.edit),
      onSearchTotalChanged: onSearchTotalChanged,
    );
  }
}
