import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../attachments/models/attachment_model.dart';
import '../../attachments/providers/attachments_provider.dart';
import '../../folders/models/folder_node.dart';
import '../../folders/providers/folder_provider.dart';
import '../../notes/models/note_model.dart';
import '../../notes/providers/notes_provider.dart';
import '../../../core/utils/natural_compare.dart';
import 'filtered_notes_provider.dart';

/// Riferimento a un elemento della lista unificata (nota o allegato).
/// Costante e con uguaglianza per valore: la lista osserva SOLO riferimenti,
/// ogni card legge poi il proprio elemento con `select` (come per le note).
final class WorkspaceItemRef {
  const WorkspaceItemRef.note(this.id) : isAttachment = false;
  const WorkspaceItemRef.attachment(this.id) : isAttachment = true;

  final String id;
  final bool isAttachment;

  @override
  bool operator ==(Object other) =>
      other is WorkspaceItemRef &&
      other.id == id &&
      other.isAttachment == isAttachment;

  @override
  int get hashCode => Object.hash(id, isAttachment);
}

/// Elenco dei riferimenti, con uguaglianza per valore (`listEquals`).
final class WorkspaceItemRefs {
  const WorkspaceItemRefs(this.refs);

  final List<WorkspaceItemRef> refs;

  @override
  bool operator ==(Object other) =>
      other is WorkspaceItemRefs && listEquals(refs, other.refs);

  @override
  int get hashCode => Object.hashAll(refs);
}

/// Allegati attivi visibili nella vista corrente (cartella + ricerca).
///
/// Stessa regola di `filteredNotesProvider`: con una cartella selezionata si
/// includono i soli allegati nel suo SOTTOALBERO (un allegato senza cartella
/// NON appartiene a una cartella selezionata); la ricerca è una sottostringa
/// sul nome.
final filteredAttachmentsProvider = Provider<List<AttachmentModel>>((ref) {
  final items = ref.watch(attachmentsProvider.select((s) => s.items));
  if (items.isEmpty) return const [];
  final selectedFolderId = ref.watch(
    folderProvider.select((s) => s.selectedFolderId),
  );
  final searchQuery = ref.watch(notesProvider.select((s) => s.searchQuery));

  var filtered = items;
  if (selectedFolderId != null) {
    final rootFolders = ref.watch(folderProvider.select((s) => s.rootFolders));
    final scopeIds = FolderNode.collectSubtreeIds(rootFolders, selectedFolderId);
    filtered = filtered
        .where((a) => a.folderId != null && scopeIds.contains(a.folderId))
        .toList();
  }
  final q = searchQuery.trim().toLowerCase();
  if (q.isNotEmpty) {
    filtered = filtered.where((a) => a.nameLower.contains(q)).toList();
  }
  return filtered;
});

/// Confronto fra due elementi per i criteri AUTOMATICI. Restituisce < 0 se
/// [a] deve precedere [b]. I titoli si confrontano in minuscolo con lo stesso
/// confronto "naturale" delle note ("Nota 2" prima di "Nota 10").
int _compareKeys(
  _SortKey a,
  _SortKey b,
  NoteSortOrder order,
) {
  if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
  return switch (order) {
    NoteSortOrder.updatedDesc => b.updatedAt.compareTo(a.updatedAt),
    NoteSortOrder.updatedAsc => a.updatedAt.compareTo(b.updatedAt),
    NoteSortOrder.createdDesc => b.createdAt.compareTo(a.createdAt),
    NoteSortOrder.createdAsc => a.createdAt.compareTo(b.createdAt),
    NoteSortOrder.titleAsc => compareNaturalTitles(a.titleLower, b.titleLower),
    NoteSortOrder.titleDesc => compareNaturalTitles(b.titleLower, a.titleLower),
    NoteSortOrder.custom => 0,
  };
}

class _SortKey {
  const _SortKey({
    required this.isPinned,
    required this.updatedAt,
    required this.createdAt,
    required this.titleLower,
  });

  final bool isPinned;
  final DateTime updatedAt;
  final DateTime createdAt;
  final String titleLower;
}

_SortKey _keyOfNote(NoteModel n) => _SortKey(
  isPinned: n.isPinned,
  updatedAt: n.updatedAt,
  createdAt: n.createdAt,
  titleLower: n.titleLower,
);

_SortKey _keyOfAttachment(AttachmentModel a) => _SortKey(
  isPinned: a.isPinned,
  updatedAt: a.updatedAt,
  createdAt: a.createdAt,
  titleLower: a.nameLower,
);

/// Fonde note (GIÀ ordinate da `NotesNotifier`) e allegati in un'unica lista.
///
/// - Criteri automatici (aggiornamento, creazione, titolo; asc/desc): merge
///   STABILE a due code con lo stesso comparatore per entrambi (fissati
///   prima, poi criterio). A parità prevalgono le note.
/// - Ordine personalizzato: tutte le note nell'ordine corrente, poi gli
///   allegati (fissati prima, poi `updatedAt` decrescente) in un blocco
///   finale NON riordinabile.
///
/// Funzione pura: nessuna dipendenza da Riverpod, testabile da sola.
List<WorkspaceItemRef> mergeWorkspaceItems({
  required List<NoteModel> notes,
  required List<AttachmentModel> attachments,
  required NoteSortOrder order,
}) {
  final noteRefs = [for (final n in notes) WorkspaceItemRef.note(n.id)];
  if (attachments.isEmpty) return noteRefs;

  final sortedAttachments = List<AttachmentModel>.of(attachments);
  if (order == NoteSortOrder.custom) {
    sortedAttachments.sort((a, b) {
      if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
      final byUpdated = b.updatedAt.compareTo(a.updatedAt);
      return byUpdated != 0 ? byUpdated : a.id.compareTo(b.id);
    });
    return [
      ...noteRefs,
      for (final a in sortedAttachments) WorkspaceItemRef.attachment(a.id),
    ];
  }

  sortedAttachments.sort((a, b) {
    final c = _compareKeys(_keyOfAttachment(a), _keyOfAttachment(b), order);
    return c != 0 ? c : a.id.compareTo(b.id);
  });

  final result = <WorkspaceItemRef>[];
  var i = 0;
  var j = 0;
  while (i < notes.length && j < sortedAttachments.length) {
    final c = _compareKeys(
      _keyOfNote(notes[i]),
      _keyOfAttachment(sortedAttachments[j]),
      order,
    );
    if (c <= 0) {
      result.add(WorkspaceItemRef.note(notes[i].id));
      i++;
    } else {
      result.add(WorkspaceItemRef.attachment(sortedAttachments[j].id));
      j++;
    }
  }
  for (; i < notes.length; i++) {
    result.add(WorkspaceItemRef.note(notes[i].id));
  }
  for (; j < sortedAttachments.length; j++) {
    result.add(WorkspaceItemRef.attachment(sortedAttachments[j].id));
  }
  return result;
}

/// Lista unificata (note + allegati) osservata da `NotesListView`.
///
/// Scorciatoia: senza allegati restituisce i soli riferimenti alle note, senza
/// alcun merge e con lo stesso costo di prima.
final workspaceItemRefsProvider = Provider<WorkspaceItemRefs>((ref) {
  final notes = ref.watch(filteredNotesProvider);
  final attachments = ref.watch(filteredAttachmentsProvider);
  final order = ref.watch(notesProvider.select((s) => s.sortOrder));
  return WorkspaceItemRefs(
    mergeWorkspaceItems(notes: notes, attachments: attachments, order: order),
  );
});
