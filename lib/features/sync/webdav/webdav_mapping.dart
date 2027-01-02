import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../../../core/database/attachments_dao.dart';
import '../../../core/database/folders_dao.dart';
import '../../../core/database/note_content_hash.dart';
import '../../../core/database/notes_dao.dart';
import '../models/sync_models.dart';
import 'webdav_etag.dart';
import 'webdav_manifest.dart';
import 'webdav_merge.dart';
import 'webdav_state_store.dart';

/// Mapping tra righe locali / manifest / stato base persistito e i tipi
/// puri del planner ([WebDavMergeInput]/[WebDavMergePlan]).
///
/// Nessun IO qui: il runner legge DB e rete, questo file converte.
/// Le regole di derivazione (contentUpdatedAt dalla base, discendenti
/// dei tombstone cartella, fingerprint) vivono in un solo posto così
/// provider, runner e test vedono lo stesso merge.

FolderChangeDto folderRowToDto(FolderRow r) => FolderChangeDto(
  id: r.id,
  name: r.name,
  parentId: r.parentId,
  updatedAt: r.updatedAt,
  deletedAt: r.deletedAt,
);

NoteChangeDto noteRowToDto(NoteRow r, {bool includeContent = true}) =>
    NoteChangeDto(
      id: r.id,
      title: r.title,
      content: includeContent ? r.content : '',
      folderId: r.folderId,
      isFavorite: r.isFavorite,
      isPinned: r.isPinned,
      orderIndex: r.orderIndex,
      createdAt: r.createdAt,
      updatedAt: r.updatedAt,
      deletedAt: r.deletedAt,
    );

/// Metadati nota -> DTO planner SENZA contenuto: `content` è vuoto e
/// il planner non deve decidere su di esso (fanno fede hash/dimensione
/// dell'impronta persistita o ricalcolata nel fallback per-nota).
/// Il contenuto vero si carica pigro solo per le note che il piano
/// deve caricare/applicare/preservare/marcare pulite.
NoteChangeDto noteMetaToDto(NoteMetaRow r) => NoteChangeDto(
  id: r.id,
  title: r.title,
  content: '',
  folderId: r.folderId,
  isFavorite: r.isFavorite,
  isPinned: r.isPinned,
  orderIndex: r.orderIndex,
  createdAt: r.createdAt,
  updatedAt: r.updatedAt,
  deletedAt: r.deletedAt,
);

AttachmentChangeDto attachmentRowToDto(AttachmentRow r) => AttachmentChangeDto(
  id: r.id,
  name: r.name,
  folderId: r.folderId,
  kind: r.kind,
  mime: r.mime,
  sizeBytes: r.sizeBytes,
  sha256: r.sha256,
  isFavorite: r.isFavorite,
  isPinned: r.isPinned,
  createdAt: r.createdAt,
  updatedAt: r.updatedAt,
  deletedAt: r.deletedAt,
);

FolderRow folderDtoToRow(FolderChangeDto d) => FolderRow(
  id: d.id,
  name: d.name,
  parentId: d.parentId,
  isExpanded: true,
  updatedAt: d.updatedAt,
  deletedAt: d.deletedAt,
);

NoteRow noteDtoToRow(NoteChangeDto d, String content) => NoteRow(
  id: d.id,
  title: d.title,
  content: content,
  folderId: d.folderId,
  isFavorite: d.isFavorite,
  isPinned: d.isPinned,
  orderIndex: d.orderIndex,
  createdAt: d.createdAt > 0 ? d.createdAt : d.updatedAt,
  updatedAt: d.updatedAt,
  deletedAt: d.deletedAt,
);

AttachmentRow attachmentDtoToRow(
  AttachmentChangeDto d, {
  required int uploadState,
}) => AttachmentRow(
  id: d.id,
  name: d.name,
  folderId: d.folderId,
  kind: d.kind,
  mime: d.mime,
  sizeBytes: d.sizeBytes,
  sha256: d.sha256,
  isFavorite: d.isFavorite,
  isPinned: d.isPinned,
  createdAt: d.createdAt > 0 ? d.createdAt : d.updatedAt,
  updatedAt: d.updatedAt,
  deletedAt: d.deletedAt,
  uploadState: uploadState,
);

/// Delega al contratto core dell'impronta: la sync non reimplementa
/// mai il calcolo, così hash persistito e hash ricalcolato non possono
/// divergere per formula.
String noteContentHash(String content) =>
    computeNoteContentFingerprint(content).hash;

/// Hash+dimensione con UNA sola codifica UTF-8 (contratto core): il
/// runner li calcola una volta per giro e li riusa in ogni
/// ri-pianificazione (memoizzazione), invece di ri-hashare ogni nota
/// a ogni piano. Nel percorso a metadati arriva dall'impronta salvata
/// e questo calcolo resta solo per il fallback per-nota/per-giro.
({String hash, int size}) noteContentHashAndSize(String content) {
  final fingerprint = computeNoteContentFingerprint(content);
  return (hash: fingerprint.hash, size: fingerprint.bytes);
}

/// Hash canonico di un blob ordering (stessa forma sanificata del
/// manifest): solo uguaglianza/divergenza, non sicurezza.
String orderingDataHash(Map<String, dynamic> data) {
  final sanitized = OrderingState.fromJson({'version': 0, 'data': data}).data;
  return sha256.convert(utf8.encode(_canonicalJson(sanitized))).toString();
}

Map<String, dynamic> sanitizeOrderingData(Map<String, dynamic> data) =>
    OrderingState.fromJson({'version': 0, 'data': data}).data;

String _canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${_canonicalJson(value[k])}').join(',')}}';
  }
  if (value is List) return '[${value.map(_canonicalJson).join(',')}]';
  return jsonEncode(value);
}

/// Discendenti noti di ogni cartella tombstone, dai legami locali
/// correnti (parent_id/folder_id, tombstone inclusi). È l'approssimazione
/// onesta di "contenuti noti a chi cancella" (§6.6) senza una colonna
/// dedicata: la cascata locale ha già tombstonato i discendenti dirty,
/// qui si registra l'insieme perché il merge forzi anche quelli remoti.
typedef TombstoneDescendants =
    Map<
      String,
      ({List<String> folders, List<String> notes, List<String> attachments})
    >;

TombstoneDescendants tombstoneDescendants({
  required List<FolderRow> folders,
  required List<NoteRow> notes,
  required List<AttachmentRow> attachments,
}) => _tombstoneDescendants(
  folders: folders,
  noteLinks: [for (final n in notes) (id: n.id, folderId: n.folderId)],
  attachments: attachments,
);

/// Come [tombstoneDescendants], dai soli metadati nota (percorso
/// impronta: nessun contenuto caricato per la cascata).
TombstoneDescendants tombstoneDescendantsFromMeta({
  required List<FolderRow> folders,
  required List<NoteMetaRow> notes,
  required List<AttachmentRow> attachments,
}) => _tombstoneDescendants(
  folders: folders,
  noteLinks: [for (final n in notes) (id: n.id, folderId: n.folderId)],
  attachments: attachments,
);

TombstoneDescendants _tombstoneDescendants({
  required List<FolderRow> folders,
  required List<({String id, String? folderId})> noteLinks,
  required List<AttachmentRow> attachments,
}) {
  final childrenOf = <String, List<String>>{};
  for (final f in folders) {
    final parent = f.parentId;
    if (parent != null) (childrenOf[parent] ??= []).add(f.id);
  }
  final notesOf = <String, List<String>>{};
  for (final n in noteLinks) {
    final folder = n.folderId;
    if (folder != null) (notesOf[folder] ??= []).add(n.id);
  }
  final attachmentsOf = <String, List<String>>{};
  for (final a in attachments) {
    final folder = a.folderId;
    if (folder != null) (attachmentsOf[folder] ??= []).add(a.id);
  }
  final result =
      <
        String,
        ({List<String> folders, List<String> notes, List<String> attachments})
      >{};
  for (final root in folders) {
    if (root.deletedAt == null) continue;
    final seenFolders = <String>{};
    final stack = [...?childrenOf[root.id]];
    final descNotes = <String>[...?notesOf[root.id]];
    final descAttachments = <String>[...?attachmentsOf[root.id]];
    while (stack.isNotEmpty) {
      final id = stack.removeLast();
      if (!seenFolders.add(id)) continue;
      stack.addAll(childrenOf[id] ?? const []);
      descNotes.addAll(notesOf[id] ?? const []);
      descAttachments.addAll(attachmentsOf[id] ?? const []);
    }
    result[root.id] = (
      folders: seenFolders.toList()..sort(),
      notes: descNotes..sort(),
      attachments: descAttachments..sort(),
    );
  }
  return result;
}

/// Input locale per il planner. [hasLocalBlob] decide per allegato se i
/// byte sono nello store (il runner lo verifica su disco).
({
  List<WebDavLocalFolder> folders,
  List<WebDavLocalNote> notes,
  List<WebDavLocalAttachment> attachments,
})
localMergeInput({
  required List<FolderRow> folders,
  required List<NoteRow> notes,
  required List<AttachmentRow> attachments,
  required Set<String> dirtyFolderIds,
  required Set<String> dirtyNoteIds,
  required Set<String> dirtyAttachmentIds,
  required bool Function(AttachmentRow row) hasLocalBlob,
  required WebDavBaseState base,

  /// Hash/dimensioni precalcolati per id nota (memo del giro): senza,
  /// ogni ri-pianificazione ri-codifica e ri-hasha tutti i contenuti.
  Map<String, ({String hash, int size})>? noteContentHashes,

  /// Discendenti tombstone precalcolati sullo stesso snapshot locale
  /// (cache del giro): senza, ogni ri-pianificazione ripete la DFS
  /// per ogni cartella tombstone. Lo snapshot è immutabile per il
  /// giro, quindi il riuso è esatto, semantica completa invariata.
  TombstoneDescendants? precomputedDescendants,
}) {
  final descendants =
      precomputedDescendants ??
      tombstoneDescendants(
        folders: folders,
        notes: notes,
        attachments: attachments,
      );
  return _localMergeInput(
    folders: folders,
    notes: [
      for (final r in notes)
        () {
          final memo =
              noteContentHashes?[r.id] ?? noteContentHashAndSize(r.content);
          return (
            dto: noteRowToDto(r),
            dirty: dirtyNoteIds.contains(r.id),
            hash: memo.hash,
            size: memo.size,
            updatedAt: r.updatedAt,
          );
        }(),
    ],
    attachments: attachments,
    dirtyFolderIds: dirtyFolderIds,
    dirtyAttachmentIds: dirtyAttachmentIds,
    hasLocalBlob: hasLocalBlob,
    base: base,
    descendants: descendants,
  );
}

/// Input locale per il planner dai soli metadati + impronta salvata:
/// nessun contenuto caricato, `dto.content` vuoto per ogni nota e il
/// planner decide su [WebDavLocalNote.contentHash]/
/// [WebDavLocalNote.contentSizeBytes] (impronta persistita, o
/// ricalcolata dal runner nel fallback per-nota quando l'impronta è
/// assente/malformata e passata in [noteFingerprints]).
///
/// Ogni nota DEVE avere un'impronta nota (salvata ben formata o in
/// [noteFingerprints]): senza, si lancia invece di inventare un hash
/// (un hash del vuoto farebbe saltare/svuotare una nota vera). In
/// dubbio il chiamante carica il contenuto e ricalcola, mai salta.
/// Ben formata non vuol dire vera: un'impronta stantia passa di qui
/// e il planner pianifica su di essa; è il runner a verificarla al
/// caricamento pigro del contenuto e a ripararla protetta prima
/// dell'eventuale 412, così il retry converge (contratto planner
/// punto 8).
({
  List<WebDavLocalFolder> folders,
  List<WebDavLocalNote> notes,
  List<WebDavLocalAttachment> attachments,
})
localMergeInputFromMeta({
  required List<FolderRow> folders,
  required List<NoteMetaRow> notes,
  required List<AttachmentRow> attachments,
  required Set<String> dirtyFolderIds,
  required Set<String> dirtyAttachmentIds,
  required bool Function(AttachmentRow row) hasLocalBlob,
  required WebDavBaseState base,

  /// Impronte ricalcolate dal contenuto per le note la cui impronta
  /// salvata era assente/malformata (fallback per-nota del runner).
  Map<String, NoteContentFingerprint> noteFingerprints = const {},

  /// Discendenti tombstone precalcolati sullo stesso snapshot locale
  /// (cache del giro), come in [localMergeInput].
  TombstoneDescendants? precomputedDescendants,
}) {
  final descendants =
      precomputedDescendants ??
      tombstoneDescendantsFromMeta(
        folders: folders,
        notes: notes,
        attachments: attachments,
      );
  return _localMergeInput(
    folders: folders,
    notes: [
      for (final r in notes)
        () {
          final fingerprint = noteFingerprints[r.id] ?? r.fingerprint;
          if (fingerprint == null) {
            throw StateError(
              'impronta nota assente/malformata senza fallback: ${r.id}',
            );
          }
          return (
            dto: noteMetaToDto(r),
            dirty: r.dirty,
            hash: fingerprint.hash,
            size: fingerprint.bytes,
            updatedAt: r.updatedAt,
          );
        }(),
    ],
    attachments: attachments,
    dirtyFolderIds: dirtyFolderIds,
    dirtyAttachmentIds: dirtyAttachmentIds,
    hasLocalBlob: hasLocalBlob,
    base: base,
    descendants: descendants,
  );
}

({
  List<WebDavLocalFolder> folders,
  List<WebDavLocalNote> notes,
  List<WebDavLocalAttachment> attachments,
})
_localMergeInput({
  required List<FolderRow> folders,
  required List<
    ({NoteChangeDto dto, bool dirty, String hash, int size, int updatedAt})
  >
  notes,
  required List<AttachmentRow> attachments,
  required Set<String> dirtyFolderIds,
  required Set<String> dirtyAttachmentIds,
  required bool Function(AttachmentRow row) hasLocalBlob,
  required WebDavBaseState base,
  required TombstoneDescendants descendants,
}) {
  return (
    folders: [
      for (final r in folders)
        WebDavLocalFolder(
          dto: folderRowToDto(r),
          dirty: dirtyFolderIds.contains(r.id),
          descendantFolderIds: descendants[r.id]?.folders ?? const [],
          descendantNoteIds: descendants[r.id]?.notes ?? const [],
          descendantAttachmentIds: descendants[r.id]?.attachments ?? const [],
        ),
    ],
    notes: [
      for (final r in notes)
        () {
          final baseNote = base.notes[r.dto.id];
          // contentUpdatedAt derivato (§5, contratto planner): se il
          // contenuto è quello base, il timestamp di testo è quello base
          // (un pin non lo sposta); altrimenti è l'updatedAt della riga.
          final contentUpdatedAt =
              baseNote != null && baseNote.contentHash == r.hash
              ? baseNote.contentUpdatedAt
              : r.updatedAt;
          return WebDavLocalNote(
            dto: r.dto,
            dirty: r.dirty,
            contentHash: r.hash,
            contentUpdatedAt: contentUpdatedAt,
            contentSizeBytes: r.size,
          );
        }(),
    ],
    attachments: [
      for (final r in attachments)
        WebDavLocalAttachment(
          dto: attachmentRowToDto(r),
          dirty: dirtyAttachmentIds.contains(r.id),
          hasLocalBlob: hasLocalBlob(r),
          // upload_state 2 = rifiutato permanente (413) o import
          // solo-metadati non verificato: escluso dal piano runner,
          // pending dichiarato, retry manuale resta.
          blobUploadExcluded: r.uploadState == 2,
        ),
    ],
  );
}

/// Manifest validato -> snapshot planner. I descendant_ids (lista unica)
/// restano non classificati: li classifica il planner per lookup.
WebDavManifestSnapshot manifestSnapshot(WebDavManifest manifest) =>
    WebDavManifestSnapshot(
      generation: manifest.generation,
      generatedAt: manifest.generatedAt,
      folders: [
        for (final f in manifest.folders)
          WebDavRemoteFolder(dto: f.folder, descendantIds: f.descendantIds),
      ],
      notes: [
        for (final n in manifest.notes)
          WebDavRemoteNote(
            dto: n.note,
            contentUpdatedAt: n.contentUpdatedAt,
            sha256: n.sha256,
            sizeBytes: n.size,
          ),
      ],
      attachments: [
        for (final a in manifest.attachments) WebDavRemoteAttachment(dto: a),
      ],
      ordering: manifest.ordering == null
          ? null
          : WebDavOrderingSnapshot(
              version: manifest.ordering!.version,
              updatedAt: manifest.ordering!.updatedAt,
              deviceId: manifest.ordering!.deviceId,
              data: manifest.ordering!.data,
              dataHash: orderingDataHash(manifest.ordering!.data),
            ),
    );

/// Snapshot planner -> manifest da scrivere. Vault/generation/prev sono
/// dell'integratore (§5): qui si assembla e basta; [WebDavManifest.encode]
/// valida tutto prima che un byte parta.
WebDavManifest resultingManifest({
  required WebDavManifestSnapshot snapshot,
  required String vaultId,
  required String? prevManifestSha256,
}) => WebDavManifest(
  vaultId: vaultId,
  generation: snapshot.generation,
  prevManifestSha256: prevManifestSha256,
  generatedAt: snapshot.generatedAt,
  folders: [
    for (final f in snapshot.folders)
      WebDavManifestFolder(
        folder: f.dto,
        descendantIds: {
          ...f.descendantIds,
          ...f.descendantFolderIds,
          ...f.descendantNoteIds,
          ...f.descendantAttachmentIds,
        }.toList(),
      ),
  ],
  notes: [
    for (final n in snapshot.notes)
      WebDavManifestNote(
        note: noteDtoWithoutContent(n.dto),
        contentUpdatedAt: n.contentUpdatedAt,
        sha256: n.sha256,
        size: n.sizeBytes,
      ),
  ],
  attachments: [for (final a in snapshot.attachments) a.dto],
  ordering: snapshot.ordering == null
      ? null
      : WebDavManifestOrdering(
          version: snapshot.ordering!.version,
          updatedAt: snapshot.ordering!.updatedAt,
          deviceId: snapshot.ordering!.deviceId,
          data: sanitizeOrderingData(snapshot.ordering!.data),
        ),
);

/// Encode del manifest risultante con riuso per piano identico: il
/// dry-run pre-applicazione e la scrittura finale dello stesso piano
/// condividono byte e generation, senza ri-validare/ri-codificare/
/// ri-hashare l'intero manifest. La chiave è l'identità dello
/// snapshot del piano più vault/prev/generation/generatedAt
/// effettivi: un piano ri-pianificato è un altro snapshot e
/// ri-codifica. Con `generatedAt == 0` l'encode usa l'orologio del
/// momento, quindi non è deterministico e non si riusa mai.
class ResultingManifestEncodeCache {
  WebDavManifestSnapshot? _snapshot;
  String? _vaultId;
  String? _prevHash;
  int? _generation;
  int? _generatedAt;
  List<int>? _bytes;

  ({List<int> bytes, int generation}) encode(
    WebDavManifestSnapshot snapshot, {
    required String vaultId,
    required String? prevHash,
    required int minGeneration,
    required int nowMillis,
  }) {
    // Generation 0 = primo manifest: la forma valida è generation 1
    // senza prev. Il planner incrementa da 0 a 1 se scrive; se il
    // piano è no-op su cartella vuota si scrive comunque il
    // manifest iniziale.
    var generation = snapshot.generation < 1 ? 1 : snapshot.generation;
    if (generation < minGeneration) generation = minGeneration;
    final generatedAt = snapshot.generatedAt > 0
        ? snapshot.generatedAt
        : nowMillis;
    final cached = _bytes;
    if (cached != null &&
        snapshot.generatedAt > 0 &&
        identical(_snapshot, snapshot) &&
        _vaultId == vaultId &&
        _prevHash == prevHash &&
        _generation == generation &&
        _generatedAt == generatedAt) {
      return (bytes: cached, generation: generation);
    }
    final adjusted = WebDavManifestSnapshot(
      generation: generation,
      generatedAt: generatedAt,
      folders: snapshot.folders,
      notes: snapshot.notes,
      attachments: snapshot.attachments,
      ordering: snapshot.ordering,
    );
    final bytes = resultingManifest(
      snapshot: adjusted,
      vaultId: vaultId,
      prevManifestSha256: generation == 1 ? null : prevHash,
    ).encode();
    if (snapshot.generatedAt > 0) {
      _snapshot = snapshot;
      _vaultId = vaultId;
      _prevHash = prevHash;
      _generation = generation;
      _generatedAt = generatedAt;
      _bytes = bytes;
    }
    return (bytes: bytes, generation: generation);
  }
}

NoteChangeDto noteDtoWithoutContent(NoteChangeDto d) => NoteChangeDto(
  id: d.id,
  title: d.title,
  content: '',
  folderId: d.folderId,
  isFavorite: d.isFavorite,
  isPinned: d.isPinned,
  orderIndex: d.orderIndex,
  createdAt: d.createdAt,
  updatedAt: d.updatedAt,
  deletedAt: d.deletedAt,
);

/// Stato base persistito -> stato base planner. Gli stati vecchi senza
/// fingerprint ricadono in modo conservativo: cartelle hash=fingerprint,
/// note/allegati fingerprint assente = divergenza (conflitto con copia,
/// mai propagazione silenziosa).
WebDavBaseState baseStateFromPersisted(WebDavSyncState state) {
  final folders = <String, WebDavBaseFolder>{};
  final notes = <String, WebDavBaseNote>{};
  final attachments = <String, WebDavBaseAttachment>{};
  for (final entry in state.base.entries) {
    final sep = entry.key.indexOf(':');
    if (sep <= 0) continue;
    final kind = entry.key.substring(0, sep);
    final id = entry.key.substring(sep + 1);
    final base = entry.value;
    switch (kind) {
      case 'folder':
        folders[id] = WebDavBaseFolder(
          metadataFingerprint: base.fingerprint ?? base.hash,
          updatedAt: base.updatedAt,
          deleted: base.deleted,
        );
      case 'note':
        notes[id] = WebDavBaseNote(
          contentHash: base.hash,
          contentUpdatedAt: base.contentUpdatedAt,
          metadataFingerprint: base.fingerprint ?? '',
          metadataUpdatedAt: base.updatedAt,
          deleted: base.deleted,
        );
      case 'attachment':
        attachments[id] = WebDavBaseAttachment(
          metadataFingerprint: base.fingerprint ?? '',
          metaFingerprint: base.metaFingerprint ?? '',
          updatedAt: base.updatedAt,
          deleted: base.deleted,
          sha256: base.hash,
        );
    }
  }
  return WebDavBaseState(
    folders: folders,
    notes: notes,
    attachments: attachments,
    ordering: state.ordering == null
        ? null
        : WebDavOrderingSnapshot(
            version: state.ordering!.version,
            updatedAt: state.ordering!.updatedAt,
            deviceId: state.ordering!.deviceId,
            data: sanitizeOrderingData(state.ordering!.data),
            dataHash: state.ordering!.dataHash,
          ),
    files: {
      for (final e in state.files.entries)
        e.key: WebDavRemoteFileFingerprint(
          etag: normalizeETag(e.value.etag),
          sizeBytes: e.value.size,
          mtimeMillis: e.value.mtimeMillis,
        ),
    },
  );
}

/// Stato base planner (nextBaseState) -> forma persistita, fondendolo
/// nello [state] esistente (vault/manifest/capacità li aggiorna il
/// runner). [fileFingerprints] sono i fingerprint post-upload rilevati
/// dal runner per i path in `baseFileFingerprintsPendingUpload` e per
/// gli allegati nuovi: senza, la rilevazione modifiche esterne per quei
/// file resterebbe cieca fino al giro dopo (contratto planner punto 5).
void applyNextBaseToPersisted(
  WebDavSyncState state,
  WebDavBaseState next, {
  Map<String, WebDavRemoteFileFingerprint> fileFingerprints = const {},
}) {
  state.base
    ..clear()
    ..addEntries([
      for (final e in next.folders.entries)
        MapEntry(
          WebDavSyncState.baseKey(WebDavEntityKind.folder, e.key),
          WebDavEntityBase(
            hash: e.value.metadataFingerprint,
            updatedAt: e.value.updatedAt,
            contentUpdatedAt: e.value.updatedAt,
            fingerprint: e.value.metadataFingerprint,
            deleted: e.value.deleted,
          ),
        ),
      for (final e in next.notes.entries)
        MapEntry(
          WebDavSyncState.baseKey(WebDavEntityKind.note, e.key),
          WebDavEntityBase(
            hash: e.value.contentHash,
            updatedAt: e.value.metadataUpdatedAt,
            contentUpdatedAt: e.value.contentUpdatedAt,
            fingerprint: e.value.metadataFingerprint,
            deleted: e.value.deleted,
          ),
        ),
      for (final e in next.attachments.entries)
        MapEntry(
          WebDavSyncState.baseKey(WebDavEntityKind.attachment, e.key),
          WebDavEntityBase(
            hash: e.value.sha256,
            updatedAt: e.value.updatedAt,
            contentUpdatedAt: e.value.updatedAt,
            fingerprint: e.value.metadataFingerprint,
            metaFingerprint: e.value.metaFingerprint,
            deleted: e.value.deleted,
          ),
        ),
    ]);
  state.files
    ..clear()
    ..addEntries([
      for (final e in next.files.entries)
        MapEntry(
          e.key,
          WebDavRemoteFileState(
            etag: normalizeETag(e.value.etag),
            size: e.value.sizeBytes,
            mtimeMillis: e.value.mtimeMillis,
          ),
        ),
      for (final e in fileFingerprints.entries)
        MapEntry(
          e.key,
          WebDavRemoteFileState(
            etag: normalizeETag(e.value.etag),
            size: e.value.sizeBytes,
            mtimeMillis: e.value.mtimeMillis,
          ),
        ),
    ]);
  final ordering = next.ordering;
  state.ordering = ordering == null
      ? null
      : WebDavOrderingBase(
          version: ordering.version,
          updatedAt: ordering.updatedAt,
          deviceId: ordering.deviceId,
          data: sanitizeOrderingData(ordering.data),
          dataHash: ordering.dataHash,
        );
}

/// Path remoto canonico di un allegato: estensione dal mime con
/// allowlist (§4), mai dal nome originale. Null se mime non ammesso.
String? attachmentRemotePath(String id, String mime) {
  final ext = webDavAttachmentExtension(mime);
  if (ext == null || !isValidWebDavId(id)) return null;
  return 'attachments/$id.$ext';
}

List<String> pathSegments(String path) => path.split('/');

/// Fingerprint base di un file appena caricato in questo giro.
///
/// L'ETag del MOVE vince sul listing post-upload: se tra MOVE e
/// listing qualcuno ha sostituito il file, il fingerprint deve
/// descrivere i NOSTRI byte (ETag del MOVE, dimensione attesa), così
/// al giro dopo la divergenza scatta e la verifica esterna preserva
/// la versione estranea invece di adottarla in silenzio. Senza ETag
/// del MOVE si adotta quello del listing: omettere il fingerprint
/// lascerebbe la rilevazione esterna cieca in permanenza per quel
/// file (nessuna base = nessuna divergenza rilevabile a pari
/// dimensione), mentre adottarlo rileva almeno le modifiche
/// successive. La dimensione è sempre quella attesa: un listing con
/// dimensione diversa è un file diverso, e il suo mtime non va
/// adottato.
WebDavRemoteFileFingerprint uploadedFileFingerprint({
  String? moveEtag,
  WebDavRemoteFile? listing,
  required int expectedSizeBytes,
}) => WebDavRemoteFileFingerprint(
  etag: normalizeETag(moveEtag ?? listing?.etag),
  sizeBytes: expectedSizeBytes,
  mtimeMillis: listing != null && listing.sizeBytes == expectedSizeBytes
      ? listing.mtimeMillis
      : null,
);
