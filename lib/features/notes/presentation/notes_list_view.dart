import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/app_localizations.dart';
import '../../../core/l10n/attachment_strings.dart';
import '../../../core/utils/app_commands.dart';
import '../../../core/utils/focus_requests.dart';
import '../../../core/utils/platform_utils.dart';
import '../../../core/widgets/context_menu.dart';
import '../../folders/presentation/folder_dialogs.dart'
    show showAddFolderDialog;
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/color_schemes.dart';
import '../../attachments/presentation/attachment_card.dart';
import '../../attachments/providers/attachments_provider.dart';
import '../../editor/providers/note_search_provider.dart';
import '../../folders/providers/folder_provider.dart';
import '../../sync/providers/sync_provider.dart';
import '../../workspace/providers/filtered_notes_provider.dart';
import '../../workspace/providers/workspace_items_provider.dart';
import '../models/note_model.dart';
import '../providers/notes_provider.dart';
import 'note_card.dart';

/// Inset orizzontale condiviso da ricerca e barra azioni: il bordo destro dei
/// pulsanti deve restare allineato a quello del campo di ricerca.
const double _listHorizontalInset = 12;

class NotesListView extends ConsumerStatefulWidget {
  final void Function(NoteModel note)? onNoteSelected;

  const NotesListView({super.key, this.onNoteSelected});

  @override
  ConsumerState<NotesListView> createState() => _NotesListViewState();
}

class _NotesListViewState extends ConsumerState<NotesListView> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();

  /// Controller dedicato alla lista in modalità "ordine personalizzato":
  /// serve a far scorrere la lista con la rotella anche mentre un elemento è
  /// in trascinamento (vedi [_handlePointerSignal]).
  final ScrollController _reorderScrollController = ScrollController();

  bool _isReordering = false;
  int? _dragPointer;
  Offset? _dragPosition;
  PointerDeviceKind? _dragPointerKind;
  int _dragDevice = 0;
  int _dragButtons = 0;
  Duration _dragTimeStamp = Duration.zero;
  bool _dragSyncScheduled = false;

  // Debounce della ricerca: il filtro (filteredNotesProvider) è in-memory e
  // quindi economico anche per singolo carattere, ma su liste di note molto
  // grandi ricalcolarlo e ricostruire l'intera ListView ad OGNI keystroke
  // resta lavoro superfluo se l'utente sta ancora digitando. 200ms sono
  // impercettibili per l'utente ma raggruppano i keystroke di un burst di
  // digitazione in un solo aggiornamento di stato/rebuild.
  Timer? _searchDebounceTimer;

  @override
  void initState() {
    super.initState();
    // La query vive nel provider e sopravvive alla distruzione di questa
    // vista (mobile: lista ↔ editor). Il controller no: senza questo seeding
    // il campo tornava vuoto mentre il filtro restava attivo.
    _searchController.text = ref.read(notesProvider).searchQuery;
  }

  @override
  void dispose() {
    _searchDebounceTimer?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _reorderScrollController.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------
  // Rotella durante il riordino.
  //
  // ReorderableListView aggiorna l'indice di inserimento solo quando arriva
  // un PointerMoveEvent: la rotella, di per sé, cambia la posizione di
  // scorrimento ma non muove il puntatore, quindi l'elemento trascinato
  // resterebbe "agganciato" all'indice vecchio. Qui si intercettano gli
  // eventi della rotella e, dopo che la lista ha scorso, si inietta un move
  // sintetico alla stessa posizione: il proxy ricalcola l'indice sulle nuove
  // geometrie, come se l'utente avesse spostato di poco il mouse.
  // ---------------------------------------------------------------------
  void _handlePointerDown(PointerDownEvent event) {
    _dragPointer = event.pointer;
    _dragPosition = event.position;
    _dragPointerKind = event.kind;
    _dragDevice = event.device;
    _dragButtons = event.buttons;
    _dragTimeStamp = event.timeStamp;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _dragPointer) return;
    _dragPosition = event.position;
    _dragTimeStamp = event.timeStamp;
  }

  void _handlePointerEnd(PointerEvent event) {
    if (event.pointer != _dragPointer) return;
    _dragPointer = null;
    _dragPosition = null;
    _dragPointerKind = null;
    _dragButtons = 0;
    _dragTimeStamp = Duration.zero;
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (!_isReordering || event is! PointerScrollEvent) return;
    final delta = event.scrollDelta.dy;
    if (delta == 0) return;
    _dragTimeStamp = event.timeStamp;

    final before = _reorderScrollController.hasClients
        ? _reorderScrollController.position.pixels
        : null;

    // Il resolver della PointerSignal è sincrono: quando questo callback
    // post-frame gira, l'eventuale scroll gestito dalla Scrollable è già
    // avvenuto (e il layout del prossimo frame lo rifletterà).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isReordering) return;
      if (!_reorderScrollController.hasClients) return;
      final position = _reorderScrollController.position;
      if (before != null && (position.pixels - before).abs() < 0.5) {
        // La Scrollable non ha applicato la rotella (il drag tiene il
        // gesto): la applichiamo noi.
        final target = (position.pixels + delta).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
        if (target != position.pixels) {
          _reorderScrollController.jumpTo(target);
        }
      }
      _scheduleDragSync();
    });
  }

  void _scheduleDragSync() {
    if (_dragSyncScheduled) return;
    _dragSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _dragSyncScheduled = false;
      if (!mounted || !_isReordering) return;
      final pointer = _dragPointer;
      final position = _dragPosition;
      if (pointer == null || position == null) return;
      GestureBinding.instance.handlePointerEvent(
        PointerMoveEvent(
          pointer: pointer,
          position: position,
          delta: Offset.zero,
          kind: _dragPointerKind ?? PointerDeviceKind.mouse,
          device: _dragDevice,
          buttons: _dragButtons,
          timeStamp: _dragTimeStamp,
        ),
      );
    });
  }

  void _onSearchChanged(String value) {
    // Rebuild locale immediato (leggero: aggiorna solo questo widget, es.
    // la visibilità dell'icona "cancella") separato dall'aggiornamento del
    // provider (pesante: ricalcola filteredNotesProvider e ricostruisce
    // l'intera lista), che viene invece debounced.
    setState(() {});
    _searchDebounceTimer?.cancel();
    _searchDebounceTimer = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      ref.read(notesProvider.notifier).setSearchQuery(value);
    });
  }

  /// Apre [note], propagando l'eventuale termine di ricerca globale/per
  /// cartella attualmente digitato (vedi `NotesState.searchQuery`) alla
  /// ricerca interna alla nota: le occorrenze risultano così già
  /// evidenziate non appena l'editor si apre, invece di richiedere
  /// all'utente di riscrivere lo stesso termine una seconda volta.
  ///
  /// Se non c'è alcuna ricerca globale in corso, si limita a selezionare la
  /// nota: un eventuale pannello di ricerca interna già aperto in
  /// precedenza (su un'altra nota) resta semplicemente invariato — si
  /// comporta come un "Trova" persistente, vedi `NoteSearchNotifier.open`.
  void _openNote(NoteModel note) {
    ref.read(notesProvider.notifier).selectNote(note.id);

    final globalQuery = ref.read(notesProvider).searchQuery.trim();
    if (globalQuery.isNotEmpty) {
      ref.read(noteSearchProvider.notifier).open(initialQuery: globalQuery);
    }

    widget.onNoteSelected?.call(note);
  }

  List<({String label, NoteSortOrder order})> _sortEntries(
    AppLocalizations l10n,
  ) {
    return [
      (label: l10n.sortUpdatedDesc, order: NoteSortOrder.updatedDesc),
      (label: l10n.sortUpdatedAsc, order: NoteSortOrder.updatedAsc),
      (label: l10n.sortCreatedDesc, order: NoteSortOrder.createdDesc),
      (label: l10n.sortCreatedAsc, order: NoteSortOrder.createdAsc),
      (label: l10n.sortTitleAsc, order: NoteSortOrder.titleAsc),
      (label: l10n.sortTitleDesc, order: NoteSortOrder.titleDesc),
      (label: l10n.sortCustom, order: NoteSortOrder.custom),
    ];
  }

  IconData _sortIcon(NoteSortOrder order) {
    switch (order) {
      case NoteSortOrder.updatedDesc:
        return Icons.history_rounded;
      case NoteSortOrder.updatedAsc:
        return Icons.update_rounded;
      case NoteSortOrder.createdDesc:
        return Icons.calendar_today_rounded;
      case NoteSortOrder.createdAsc:
        return Icons.event_note_rounded;
      case NoteSortOrder.titleAsc:
      case NoteSortOrder.titleDesc:
        return Icons.sort_by_alpha_rounded;
      case NoteSortOrder.custom:
        return Icons.drag_indicator_rounded;
    }
  }

  Widget _buildSortMenu(
    AppLocalizations l10n,
    ThemeData theme,
    NoteSortOrder activeSort,
  ) {
    final entries = _sortEntries(l10n);

    ContextMenuEntry sortEntry(
      String label,
      IconData icon,
      NoteSortOrder order, {
      String? description,
    }) {
      return ContextMenuEntry(
        label: label,
        icon: icon,
        description: description,
        isChecked: activeSort == order,
        onSelected: () {
          ref.read(notesProvider.notifier).setSortOrder(order);
          ref.read(syncProvider.notifier).onOrderingChanged();
        },
      );
    }

    return Builder(
      builder: (buttonContext) => IconButton(
        tooltip: l10n.sortBy,
        visualDensity: VisualDensity.compact,
        icon: Icon(
          Icons.sort_rounded,
          size: 20,
          color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
        ),
        onPressed: () {
          final box = buttonContext.findRenderObject() as RenderBox;
          showContextMenu(
            buttonContext,
            box.localToGlobal(Offset(0, box.size.height + 4)),
            [
              ...entries
                  .where((entry) => entry.order != NoteSortOrder.custom)
                  .map(
                    (entry) => sortEntry(
                      entry.label,
                      _sortIcon(entry.order),
                      entry.order,
                    ),
                  ),
              const ContextMenuEntry.divider(),
              sortEntry(
                l10n.sortCustom,
                Icons.drag_indicator_rounded,
                NoteSortOrder.custom,
                description: 'Tieni premuto e trascina per riordinare',
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    // Il provider è la fonte di verità: se la query viene cambiata altrove
    // (es. "cancella ricerca" da un'altra vista), il campo visibile resta
    // allineato invece di mostrare testo vuoto con la lista ancora filtrata.
    ref.listen<String>(notesProvider.select((s) => s.searchQuery), (_, next) {
      if (_searchController.text == next) return;
      _searchController.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    });

    // Ctrl+Shift+F: porta il focus sul campo di ricerca e seleziona il testo
    // già presente, così si può riscrivere subito.
    ref.listen<int>(globalSearchFocusRequestProvider, (_, _) {
      _searchFocusNode.requestFocus();
      _searchController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _searchController.text.length,
      );
    });

    // Fine-grained Riverpod selectors
    // Lista unificata (note + allegati). `noteIds` resta l'elenco delle sole
    // note: il riordino manuale e il contatore lavorano su quelle.
    final itemRefs = ref.watch(workspaceItemRefsProvider).refs;
    final noteIds = [
      for (final r in itemRefs)
        if (!r.isAttachment) r.id,
    ];
    final sortOrder = ref.watch(notesProvider.select((s) => s.sortOrder));
    final activeNoteId = ref.watch(notesProvider.select((s) => s.activeNoteId));
    final selectedFolderId = ref.watch(
      folderProvider.select((s) => s.selectedFolderId),
    );
    final searchQueryEmpty = ref.watch(
      notesProvider.select((s) => s.searchQuery.trim().isEmpty),
    );

    // Con soli allegati (nessuna nota) il riordino non ha senso: lista normale.
    final isCustomReorderActive =
        sortOrder == NoteSortOrder.custom &&
        searchQueryEmpty &&
        noteIds.isNotEmpty;

    final attachmentCount = itemRefs.length - noteIds.length;
    final countLabel =
        '${noteIds.length} ${noteIds.length == 1 ? "nota" : "note"}'
        '${attachmentCount > 0 ? " · ${AttachmentStrings.of(context).filesCount(attachmentCount)}" : ""}';

    // Stile condiviso: i due pulsanti devono mantenere la stessa altezza
    // anche quando il testo di sistema viene ingrandito.
    final actionButtonStyle = FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 12),
    );

    return Container(
      decoration: BoxDecoration(
        color: theme.scaffoldBackgroundColor,
        border: Border(
          right: BorderSide(color: theme.colorScheme.outlineVariant, width: 1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Search Bar
          Padding(
            padding: const EdgeInsets.fromLTRB(
              _listHorizontalInset,
              12,
              _listHorizontalInset,
              8,
            ),
            child: TextField(
              controller: _searchController,
              focusNode: _searchFocusNode,
              onChanged: _onSearchChanged,
              decoration: InputDecoration(
                hintText: l10n.searchNotes,
                hintStyle: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.subtleTextColor,
                ),
                prefixIcon: Icon(
                  Icons.search_rounded,
                  size: 18,
                  color: theme.subtleTextColor,
                ),
                suffixIcon: _searchController.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 16),
                        onPressed: () {
                          // Azione esplicita dell'utente: applica subito,
                          // senza aspettare il debounce del typing.
                          _searchDebounceTimer?.cancel();
                          _searchController.clear();
                          ref.read(notesProvider.notifier).setSearchQuery('');
                        },
                      )
                    : null,
              ),
            ),
          ),

          // Header action bar with Note count, Sort menu, and New Note button
          // (tasto destro: stesso menu dello spazio vuoto della lista)
          ContextMenuRegion(
            enabled: isDesktopPlatform,
            behavior: HitTestBehavior.opaque,
            entriesBuilder: (ctx) =>
                _listMenuEntries(ctx, l10n, sortOrder, selectedFolderId),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                16,
                4,
                _listHorizontalInset,
                8,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Contatore e ordinamento a sinistra; il Flexible esterno
                  // lascia al testo lo spazio residuo e lo fa ellissizzare sui
                  // pannelli stretti senza spostare i pulsanti dal bordo.
                  Flexible(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            countLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: theme.mutedTextColor,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        _buildSortMenu(l10n, theme, sortOrder),
                      ],
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Solo icona: non toglie spazio al pulsante "Nuova nota".
                      // Lo stile condiviso mantiene le due altezze identiche
                      // anche con il testo ingrandito dal sistema.
                      Tooltip(
                        message: AttachmentStrings.of(context).addFile,
                        child: FilledButton.tonal(
                          key: const ValueKey('attachFileButton'),
                          style: actionButtonStyle,
                          child: const Icon(
                            Icons.attach_file_rounded,
                            size: 18,
                          ),
                          onPressed: () => ref
                              .read(attachmentsProvider.notifier)
                              .pickAndAdd(context, folderId: selectedFolderId),
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilledButton.tonalIcon(
                        key: const ValueKey('newNoteButton'),
                        style: actionButtonStyle,
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: Text(l10n.newNote),
                        onPressed: () {
                          final newNote = ref
                              .read(notesProvider.notifier)
                              .createNote(folderId: selectedFolderId);
                          widget.onNoteSelected?.call(newNote);
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          const Divider(height: 1),

          // Notes List: ReorderableListView in custom mode, regular ListView otherwise
          Expanded(
            // Tasto destro sullo spazio vuoto della lista (o sullo stato
            // "nessuna nota"): nuova nota / nuova cartella / ordinamento.
            // Ogni NoteCard ha il proprio menu (regione più interna).
            child: ContextMenuRegion(
              enabled: isDesktopPlatform,
              behavior: HitTestBehavior.opaque,
              entriesBuilder: (ctx) =>
                  _listMenuEntries(ctx, l10n, sortOrder, selectedFolderId),
              child: itemRefs.isEmpty
                  ? _buildEmptyState(context, l10n, theme)
                  : isCustomReorderActive
                  ? Listener(
                      onPointerDown: _handlePointerDown,
                      onPointerMove: _handlePointerMove,
                      onPointerUp: _handlePointerEnd,
                      onPointerCancel: _handlePointerEnd,
                      onPointerSignal: _handlePointerSignal,
                      child: ReorderableListView.builder(
                        scrollController: _reorderScrollController,
                        // La card intera è la superficie di drag: niente
                        // maniglia predefinita.
                        buildDefaultDragHandles: false,
                        onReorderStart: (_) => _isReordering = true,
                        onReorderEnd: (_) {
                          _isReordering = false;
                          _dragSyncScheduled = false;
                        },
                        proxyDecorator: (child, index, animation) {
                          // Il proxy vive nell'Overlay, sopra la lista: senza
                          // IgnorePointer intercetterebbe la rotella (il
                          // puntatore è sopra la card trascinata) e la lista
                          // sotto non scorrerebbe. Il trascinamento non ne
                          // risente: i move arrivano al gesto già attivo,
                          // non passano da un nuovo hit test.
                          return IgnorePointer(
                            child: AnimatedBuilder(
                              animation: animation,
                              builder: (context, child) {
                                final lift = Curves.easeOutCubic.transform(
                                  animation.value,
                                );
                                return Transform.scale(
                                  scale: 1 + (0.02 * lift),
                                  child: Material(
                                    color: Colors.transparent,
                                    elevation: 10 * lift,
                                    borderRadius: BorderRadius.circular(
                                      AppTheme.radiusMedium,
                                    ),
                                    shadowColor: Colors.black.withValues(
                                      alpha: 0.3,
                                    ),
                                    child: child,
                                  ),
                                );
                              },
                              child: child,
                            ),
                          );
                        },
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        itemCount: itemRefs.length,
                        onReorderItem: (oldIndex, newIndex) {
                          // onReorderItem fornisce newIndex già corretto per
                          // la rimozione dell'elemento; reorderNotes usa la
                          // semantica classica di onReorder (la correzione
                          // avviene al suo interno), quindi la si ripristina.
                          var legacyNewIndex = newIndex > oldIndex
                              ? newIndex + 1
                              : newIndex;
                          // Gli allegati stanno in coda e non si riordinano:
                          // un rilascio oltre l'ultima nota vale "in fondo".
                          if (legacyNewIndex > noteIds.length) {
                            legacyNewIndex = noteIds.length;
                          }
                          // Gli indici si riferiscono alla lista MOSTRATA
                          // (filtrata per cartella): si passano anche gli id
                          // visibili, così il provider sposta la nota giusta.
                          ref
                              .read(notesProvider.notifier)
                              .reorderNotes(
                                oldIndex,
                                legacyNewIndex,
                                visibleIds: noteIds.toList(),
                              );
                          ref.read(syncProvider.notifier).onOrderingChanged();
                        },
                        itemBuilder: (context, index) {
                          final itemRef = itemRefs[index];
                          if (itemRef.isAttachment) {
                            return ReorderableDelayedDragStartListener(
                              key: ValueKey('att:${itemRef.id}'),
                              index: index,
                              enabled: false,
                              child: AttachmentListItem(
                                attachmentId: itemRef.id,
                              ),
                            );
                          }
                          final noteId = itemRef.id;

                          // Long-press (touch) e long-click (mouse) sull'intera
                          // card: il tap breve resta all'InkWell della nota.
                          return ReorderableDelayedDragStartListener(
                            key: ValueKey(noteId),
                            index: index,
                            child: _NoteListItem(
                              noteId: noteId,
                              isSelected: activeNoteId == noteId,
                              onTap: _openNote,
                            ),
                          );
                        },
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: itemRefs.length,
                      itemBuilder: (context, index) {
                        final itemRef = itemRefs[index];
                        if (itemRef.isAttachment) {
                          return AttachmentListItem(
                            key: ValueKey('att:${itemRef.id}'),
                            attachmentId: itemRef.id,
                          );
                        }
                        final noteId = itemRef.id;

                        return _NoteListItem(
                          key: ValueKey(noteId),
                          noteId: noteId,
                          isSelected: activeNoteId == noteId,
                          onTap: _openNote,
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }

  /// Menu contestuale dello spazio vuoto della lista note.
  List<ContextMenuEntry> _listMenuEntries(
    BuildContext context,
    AppLocalizations l10n,
    NoteSortOrder activeSort,
    String? selectedFolderId,
  ) {
    ContextMenuEntry sortEntry(String label, NoteSortOrder order) {
      return ContextMenuEntry(
        label: label,
        isChecked: activeSort == order,
        onSelected: () {
          ref.read(notesProvider.notifier).setSortOrder(order);
          ref.read(syncProvider.notifier).onOrderingChanged();
        },
      );
    }

    final entries = _sortEntries(l10n);

    return [
      ContextMenuEntry(
        label: l10n.newNote,
        icon: Icons.note_add_outlined,
        shortcut: commandShortcutLabel(AppCommand.newNote),
        onSelected: () {
          final newNote = ref
              .read(notesProvider.notifier)
              .createNote(folderId: selectedFolderId);
          widget.onNoteSelected?.call(newNote);
        },
      ),
      ContextMenuEntry(
        label: AttachmentStrings.of(context).addFile,
        icon: Icons.attach_file_rounded,
        onSelected: () => ref
            .read(attachmentsProvider.notifier)
            .pickAndAdd(context, folderId: selectedFolderId),
      ),
      ContextMenuEntry(
        // Con una cartella selezionata la nuova cartella nasce al suo
        // interno, come sottocartella.
        label: selectedFolderId == null ? l10n.newFolder : l10n.newSubfolder,
        icon: Icons.create_new_folder_outlined,
        // La scorciatoia crea sempre una cartella al livello principale.
        shortcut: selectedFolderId == null
            ? commandShortcutLabel(AppCommand.newFolder)
            : null,
        onSelected: () =>
            showAddFolderDialog(context, ref, parentId: selectedFolderId),
      ),
      const ContextMenuEntry.divider(),
      ContextMenuEntry.header(l10n.sortBy),
      ...entries.map((entry) => sortEntry(entry.label, entry.order)),
    ];
  }

  Widget _buildEmptyState(
    BuildContext context,
    AppLocalizations l10n,
    ThemeData theme,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.note_alt_outlined,
                size: 28,
                color: theme.colorScheme.primary.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _searchController.text.isNotEmpty
                  ? l10n.noNotesFound
                  : l10n.noNotes,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: Text(
                l10n.createFirstNote,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.mutedTextColor,
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Legge solo la nota che questa card rappresenta.
///
/// `NotesListView` osserva gli id della lista (stabili durante la digitazione);
/// questa sottoscrizione separata fa ricostruire soltanto la card della nota
/// modificata, non tutte quelle visibili.
class _NoteListItem extends ConsumerWidget {
  const _NoteListItem({
    super.key,
    required this.noteId,
    required this.isSelected,
    required this.onTap,
  });

  final String noteId;
  final bool isSelected;
  final void Function(NoteModel note) onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final note = ref.watch(notesByIdProvider.select((notes) => notes[noteId]));
    if (note == null) return const SizedBox.shrink();

    return NoteCard(
      note: note,
      isSelected: isSelected,
      onTap: () => onTap(note),
    );
  }
}
