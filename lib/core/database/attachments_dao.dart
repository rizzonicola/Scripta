import 'package:sqflite/sqflite.dart';

import 'app_database.dart';
import 'sql_helpers.dart';

/// Riga grezza della tabella `attachments` (schema v5). Come [NoteRow], non
/// porta `dirty` (stato locale gestito dal DAO). `uploadState`: 0 = blob sul
/// server (confermato), 1 = da caricare, 2 = rifiutato in modo permanente
/// oppure non verificato (import solo-metadati da backup, review-02 P2-4:
/// in stato 2 la riga attiva non entra nel push, vedi `getDirtyForPush`).
class AttachmentRow {
  final String id;
  final String name;
  final String? folderId;
  final String kind;
  final String mime;
  final int sizeBytes;
  final String sha256;
  final bool isFavorite;
  final bool isPinned;
  final int createdAt;
  final int updatedAt;
  final int? deletedAt;
  final int uploadState;

  const AttachmentRow({
    required this.id,
    required this.name,
    required this.folderId,
    required this.kind,
    required this.mime,
    required this.sizeBytes,
    required this.sha256,
    required this.isFavorite,
    required this.isPinned,
    required this.createdAt,
    required this.updatedAt,
    required this.deletedAt,
    required this.uploadState,
  });

  bool get isDeleted => deletedAt != null;

  factory AttachmentRow.fromMap(Map<String, Object?> m) => AttachmentRow(
    id: m['id'] as String,
    name: m['name'] as String,
    folderId: m['folder_id'] as String?,
    kind: m['kind'] as String,
    mime: m['mime'] as String,
    sizeBytes: m['size_bytes'] as int,
    sha256: m['sha256'] as String,
    isFavorite: (m['is_favorite'] as int) != 0,
    isPinned: (m['is_pinned'] as int) != 0,
    createdAt: m['created_at'] as int,
    updatedAt: m['updated_at'] as int,
    deletedAt: m['deleted_at'] as int?,
    uploadState: (m['upload_state'] as int?) ?? 0,
  );

  Map<String, Object?> toMap() => {
    'id': id,
    'name': name,
    'folder_id': folderId,
    'kind': kind,
    'mime': mime,
    'size_bytes': sizeBytes,
    'sha256': sha256,
    'is_favorite': isFavorite ? 1 : 0,
    'is_pinned': isPinned ? 1 : 0,
    'created_at': createdAt,
    'updated_at': updatedAt,
    'deleted_at': deletedAt,
    'upload_state': uploadState,
  };

  AttachmentRow copyWith({
    String? name,
    Object? folderId = _unset,
    bool? isFavorite,
    bool? isPinned,
    int? createdAt,
    int? updatedAt,
    Object? deletedAt = _unset,
    int? uploadState,
  }) {
    return AttachmentRow(
      id: id,
      name: name ?? this.name,
      folderId: identical(folderId, _unset)
          ? this.folderId
          : folderId as String?,
      kind: kind,
      mime: mime,
      sizeBytes: sizeBytes,
      sha256: sha256,
      isFavorite: isFavorite ?? this.isFavorite,
      isPinned: isPinned ?? this.isPinned,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: identical(deletedAt, _unset)
          ? this.deletedAt
          : deletedAt as int?,
      uploadState: uploadState ?? this.uploadState,
    );
  }
}

const Object _unset = Object();

/// Metadati minimi di una riga locale per la risoluzione LWW.
typedef _LocalAttachmentMeta = ({int updatedAt, bool dirty});

/// Data Access Object degli allegati. Stesse regole di [NotesDao]: ogni
/// mutazione locale imposta `updated_at` (LWW) e `dirty = 1`; le righe
/// applicate dalla pull sono scritte con `dirty = 0`.
class AttachmentsDao {
  Future<Database> get _db => AppDatabase.instance.db;

  /// Inserisce o sostituisce una riga come scrittura LOCALE (`dirty = 1`).
  Future<void> insert(AttachmentRow row) async {
    final db = await _db;
    await db.insert('attachments', {
      ...row.toMap(),
      'dirty': 1,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Aggiorna una riga esistente come scrittura LOCALE: `dirty = 1`.
  /// Il chiamante imposta già `updatedAt` nella riga passata.
  Future<void> update(AttachmentRow row) => insert(row);

  Future<AttachmentRow?> getById(String id) async {
    final db = await _db;
    final rows = await db.query(
      'attachments',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return AttachmentRow.fromMap(rows.first);
  }

  /// Allegati attivi (non cancellati): unica query da cui derivano tutte le
  /// viste (il filtro per cartella/ricerca avviene in memoria).
  Future<List<AttachmentRow>> getAllActive() async {
    final db = await _db;
    final rows = await db.query(
      'attachments',
      where: 'deleted_at IS NULL',
      orderBy: 'updated_at DESC',
    );
    return rows.map(AttachmentRow.fromMap).toList();
  }

  Future<List<AttachmentRow>> getAllIncludingDeleted() async {
    final db = await _db;
    final rows = await db.query('attachments');
    return rows.map(AttachmentRow.fromMap).toList();
  }

  /// Numero di allegati attivi, in SQL senza caricare le righe.
  Future<int> countActive() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM attachments WHERE deleted_at IS NULL',
    );
    return (rows.first['c'] as num).toInt();
  }

  /// Numero di allegati non sincronizzati: unione (deduplicata in
  /// SQL) di dirty-da-push e blob in attesa di upload, la stessa
  /// definizione dei conteggi pre-wipe.
  Future<int> countUnsynced() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM attachments WHERE '
      '(dirty = 1 AND (deleted_at IS NOT NULL OR upload_state = 0)) '
      'OR (deleted_at IS NULL AND upload_state = 1)',
    );
    return (rows.first['c'] as num).toInt();
  }

  /// Id delle righe `dirty = 1`.
  Future<Set<String>> dirtyIds() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT id FROM attachments WHERE dirty = 1',
    );
    return {for (final r in rows) r['id'] as String};
  }

  /// Solo id (tombstone inclusi): controllo economico senza caricare
  /// contenuti/metadati, es. validazione id prima del no-op WebDAV.
  Future<List<String>> allIds() async {
    final db = await _db;
    final rows = await db.rawQuery('SELECT id FROM attachments');
    return [for (final r in rows) r['id'] as String];
  }

  /// Upsert "pulito" del merge WebDAV: righe finali del planner con
  /// `dirty = 0` (o 1 per [dirtyIds]: copie di conflitto blob). Lo
  /// `upload_state` è quello della riga passata (0 = blob sul server /
  /// placeholder scaricabile, 1 = da caricare): decide il chiamante,
  /// che conosce esito upload e presenza locale del blob.
  Future<void> upsertCleanBatch(
    List<AttachmentRow> rows, {
    DatabaseExecutor? executor,
    Set<String> dirtyIds = const {},
  }) async {
    if (rows.isEmpty) return;
    final db = executor ?? await _db;
    final batch = db.batch();
    for (final row in rows) {
      batch.insert('attachments', {
        ...row.toMap(),
        'created_at': _normalizeCreatedAt(row.createdAt, row.updatedAt),
        'dirty': dirtyIds.contains(row.id) ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  /// Purge mirata: solo tombstone puliti tra [ids] (vedi NotesDao).
  Future<void> purgeTombstonesByIds(
    Iterable<String> ids, {
    DatabaseExecutor? executor,
  }) async {
    final list = ids.toList();
    if (list.isEmpty) return;
    final db = executor ?? await _db;
    for (final chunk in chunked(list)) {
      await db.rawDelete(
        'DELETE FROM attachments WHERE deleted_at IS NOT NULL AND dirty = 0 '
        'AND id IN (${sqlPlaceholders(chunk.length)})',
        chunk,
      );
    }
  }

  /// Tombstone locale: `deleted_at` e `updated_at` = [now], `dirty = 1`.
  /// Il nome resta invariato (il server salva comunque `""` per i tombstone).
  Future<void> softDelete(String id, int now) async {
    final db = await _db;
    await db.rawUpdate(
      'UPDATE attachments SET updated_at = ?, deleted_at = ?, dirty = 1 '
      'WHERE id = ? AND deleted_at IS NULL',
      [now, now, id],
    );
  }

  /// Soft-delete degli allegati attivi nelle cartelle indicate. Usa la
  /// [Transaction] del chiamante (la cascata delle cartelle), così note,
  /// allegati e cartelle diventano tombstone nello stesso commit. Ha la
  /// stessa firma di `DeleteNotesInFolders`.
  Future<void> softDeleteInFoldersTxn(
    Transaction txn,
    List<String> folderIds,
    int now,
  ) async {
    for (final ids in chunked(folderIds)) {
      await txn.rawUpdate(
        'UPDATE attachments SET updated_at = ?, deleted_at = ?, dirty = 1 '
        'WHERE deleted_at IS NULL '
        'AND folder_id IN (${sqlPlaceholders(ids.length)})',
        [now, now, ...ids],
      );
    }
  }

  /// Righe da inviare nel push di sync (contratto §7.2): `dirty = 1` E
  /// (tombstone OPPURE blob già sul server, `upload_state = 0`). Le righe
  /// attive con `upload_state` 1 o 2 restano `dirty = 1` ma non partono.
  Future<List<AttachmentRow>> getDirtyForPush() async {
    final db = await _db;
    final rows = await db.query(
      'attachments',
      where: 'dirty = 1 AND (deleted_at IS NOT NULL OR upload_state = 0)',
    );
    return rows.map(AttachmentRow.fromMap).toList();
  }

  /// Righe attive il cui blob va ancora caricato (`upload_state = 1`).
  /// Solo id degli upload in attesa (check no-op senza righe intere).
  Future<Set<String>> pendingUploadIds() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT id FROM attachments '
      'WHERE deleted_at IS NULL AND upload_state = 1',
    );
    return {for (final r in rows) r['id'] as String};
  }

  Future<List<AttachmentRow>> getPendingUploads() async {
    final db = await _db;
    final rows = await db.query(
      'attachments',
      where: 'deleted_at IS NULL AND upload_state = 1',
      orderBy: 'created_at ASC',
    );
    return rows.map(AttachmentRow.fromMap).toList();
  }

  /// Blob caricato: `upload_state = 0`. La riga resta `dirty = 1`, così il
  /// prossimo giro di sync la invia.
  Future<void> markUploaded(String id) => _setUploadState(id, 0);

  Future<void> markRejected(String id) => _setUploadState(id, 2);

  /// Come [markUploaded] ma SOLO se la riga è ancora quella caricata:
  /// stesso sha256 e ancora `upload_state = 1`. Se nel frattempo il
  /// runner ha applicato una versione nuova (sha diverso o stato già
  /// 0) o l'utente l'ha sostituita, non si marca nulla: la nuova
  /// versione non deve risultare caricata dai byte della vecchia.
  /// [markDirty] vero (pump): la riga resta dirty per pubblicare i
  /// metadati al prossimo giro. Falso (runner, manifest già scritto):
  /// dirty invariato, niente giro extra per un upload già registrato.
  Future<bool> markUploadedIfCurrent(
    String id, {
    required String sha256,
    bool markDirty = true,
  }) async {
    final db = await _db;
    final changed = await db.rawUpdate(
      'UPDATE attachments SET upload_state = 0'
      '${markDirty ? ', dirty = 1' : ''} '
      'WHERE id = ? AND sha256 = ? AND upload_state = 1',
      [id, sha256],
    );
    return changed > 0;
  }

  /// Variante batch di [markUploadedIfCurrent]: stessa condizione per
  /// riga (id + sha256 + ancora pending), ma un solo commit per tutto
  /// l'insieme invece di un await/transazione per allegato (fine giro
  /// WebDAV con molti blob caricati). Restituisce quante righe sono
  /// state marcate; le righe cambiate nel frattempo restano intatte,
  /// esattamente come nella variante singola.
  Future<int> markUploadedIfCurrentBatch(
    Map<String, String> sha256ById, {
    bool markDirty = true,
  }) async {
    if (sha256ById.isEmpty) return 0;
    final db = await _db;
    final batch = db.batch();
    for (final entry in sha256ById.entries) {
      batch.rawUpdate(
        'UPDATE attachments SET upload_state = 0'
        '${markDirty ? ', dirty = 1' : ''} '
        'WHERE id = ? AND sha256 = ? AND upload_state = 1',
        [entry.key, entry.value],
      );
    }
    final results = await batch.commit();
    var marked = 0;
    for (final result in results) {
      if (result is int) marked += result;
    }
    return marked;
  }

  /// Come [markRejected] ma solo sulla riga ancora identica a quella
  /// rifiutata (stesso sha, ancora pending): un rifiuto permanente
  /// della vecchia versione non deve condannare la nuova.
  Future<bool> markRejectedIfCurrent(
    String id, {
    required String sha256,
  }) async {
    final db = await _db;
    final changed = await db.rawUpdate(
      'UPDATE attachments SET upload_state = 2, dirty = 1 '
      'WHERE id = ? AND sha256 = ? AND upload_state = 1',
      [id, sha256],
    );
    return changed > 0;
  }

  /// Torna a "da caricare" (riparazione `blob_missing`, ritenta manuale).
  Future<void> markUploadPending(String id) => _setUploadState(id, 1);

  Future<void> _setUploadState(String id, int state) async {
    final db = await _db;
    await db.rawUpdate(
      'UPDATE attachments SET upload_state = ?, dirty = 1 WHERE id = ?',
      [state, id],
    );
  }

  /// Segna come pulite le righe appena inviate, MA solo se sono ancora
  /// identiche alla copia spedita (stessa guardia anti-race di
  /// [NotesDao.markSynced]: una modifica avvenuta durante il round-trip,
  /// anche nello stesso millisecondo, lascia la riga `dirty = 1`).
  Future<void> markSynced(
    Iterable<AttachmentRow> pushed, {
    DatabaseExecutor? executor,
  }) async {
    final sent = {for (final row in pushed) row.id: row};
    if (sent.isEmpty) return;
    Future<void> run(DatabaseExecutor txn) async {
      final toClear = <String>[];
      for (final ids in chunked(sent.keys.toList())) {
        final rows = await txn.query(
          'attachments',
          where: 'id IN (${sqlPlaceholders(ids.length)})',
          whereArgs: ids,
        );
        for (final map in rows) {
          final current = AttachmentRow.fromMap(map);
          final expected = sent[current.id];
          if (expected != null && _sameSyncedAttachment(current, expected)) {
            toClear.add(current.id);
          }
        }
      }
      if (toClear.isEmpty) return;
      final batch = txn.batch();
      for (final ids in chunked(toClear)) {
        batch.rawUpdate(
          'UPDATE attachments SET dirty = 0 WHERE id IN (${sqlPlaceholders(ids.length)})',
          ids,
        );
      }
      await batch.commit(noResult: true);
    }

    if (executor != null) {
      await run(executor);
    } else {
      final db = await _db;
      await db.transaction(run);
    }
  }

  static int _normalizeCreatedAt(int createdAt, int updatedAt) {
    if (createdAt <= 0 || createdAt > updatedAt) return updatedAt;
    return createdAt;
  }

  /// Applica righe ricevute dal server in UNA transazione, con la stessa
  /// logica LWW di [NotesDao.applyRemoteLWWBatch]: la remota vince se la
  /// locale non esiste, è pulita (`dirty = 0`) o è più vecchia; una locale
  /// sporca e più recente (o con lo stesso timestamp) resta intatta. Le righe
  /// applicate sono pulite e con `upload_state = 0` (il blob è sul server).
  /// DATA-02 (residuo dichiarato): nessuna copia di conflitto per gli
  /// allegati — duplicare la riga duplicherebbe il riferimento al blob e il
  /// suo stato di upload; una rinomina/spostamento locale sporco che perde
  /// contro un remoto più recente non viene preservato (il blob in sé resta
  /// nello store finché una riga lo referenzia).
  Future<void> applyRemoteLWWBatch(List<AttachmentRow> remotes) async {
    if (remotes.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final local = <String, _LocalAttachmentMeta>{};
      for (final ids in chunked([for (final r in remotes) r.id])) {
        final rows = await txn.rawQuery(
          'SELECT id, updated_at, dirty FROM attachments '
          'WHERE id IN (${sqlPlaceholders(ids.length)})',
          ids,
        );
        for (final row in rows) {
          local[row['id'] as String] = (
            updatedAt: row['updated_at'] as int,
            dirty: (row['dirty'] as int? ?? 1) != 0,
          );
        }
      }

      final batch = txn.batch();
      for (final remote in remotes) {
        final existing = local[remote.id];
        if (existing != null &&
            existing.dirty &&
            remote.updatedAt <= existing.updatedAt) {
          continue; // modifica locale non ancora inviata: resta anche a pari data
        }
        final createdAt = _normalizeCreatedAt(
          remote.createdAt,
          remote.updatedAt,
        );
        batch.insert('attachments', {
          ...remote.toMap(),
          'created_at': createdAt,
          'upload_state': 0,
          'dirty': 0,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        local[remote.id] = (updatedAt: remote.updatedAt, dirty: false);
      }
      await batch.commit(noResult: true);
    });
  }

  /// Dopo un `full_resync`: elimina le righe PULITE che il server non conosce
  /// più. Le sporche restano (la DELETE ripete `dirty = 0`).
  Future<void> deleteCleanNotIn(Set<String> serverIds) async {
    final db = await _db;
    final rows = await db.query(
      'attachments',
      columns: ['id'],
      where: 'dirty = 0',
    );
    final stale = [for (final r in rows) r['id'] as String]
      ..removeWhere(serverIds.contains);
    await deleteByIds(db, 'attachments', stale, onlyClean: true);
  }

  /// Elimina fisicamente i tombstone già confermati dal server.
  Future<void> purgeCleanTombstones() async {
    final db = await _db;
    await db.rawDelete(
      'DELETE FROM attachments WHERE dirty = 0 AND deleted_at IS NOT NULL',
    );
  }

  /// Sostituisce l'id di una riga rifiutata con `invalid_id` (stessa tecnica
  /// di [NotesDao.replaceId]). La riga nuova resta `dirty = 1`.
  Future<void> replaceId(String oldId, String newId) async {
    final db = await _db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'attachments',
        where: 'id = ?',
        whereArgs: [oldId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final map = {...rows.first, 'id': newId, 'dirty': 1};
      // DATA-21: abort, non replace — vedi NotesDao.replaceId.
      await txn.insert(
        'attachments',
        map,
        conflictAlgorithm: ConflictAlgorithm.abort,
      );
      await txn.delete('attachments', where: 'id = ?', whereArgs: [oldId]);
    });
  }

  /// Sposta una riga alla radice marcandola da inviare (riparazione
  /// `invalid_folder_id`).
  Future<void> moveToRoot(String id, int now) async {
    final db = await _db;
    await db.rawUpdate(
      'UPDATE attachments SET folder_id = NULL, updated_at = ?, dirty = 1 '
      'WHERE id = ?',
      [now, id],
    );
  }

  /// Hash dei file ancora necessari: righe non cancellate E tombstone ancora
  /// `dirty = 1` (non confermati dal server). Serve al GC dello store.
  Future<Set<String>> shasInUse() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT DISTINCT sha256 FROM attachments '
      'WHERE deleted_at IS NULL OR dirty = 1',
    );
    return {for (final r in rows) r['sha256'] as String};
  }

  Future<void> hardDeleteAll() async {
    final db = await _db;
    await db.delete('attachments');
  }
}

/// Campi che viaggiano nel DTO. Esclusi `dirty` e `uploadState` (stato
/// locale: una riparazione può cambiarlo senza alterare ciò che è stato
/// inviato).
bool _sameSyncedAttachment(AttachmentRow a, AttachmentRow b) =>
    a.name == b.name &&
    a.folderId == b.folderId &&
    a.kind == b.kind &&
    a.mime == b.mime &&
    a.sizeBytes == b.sizeBytes &&
    a.sha256 == b.sha256 &&
    a.isFavorite == b.isFavorite &&
    a.isPinned == b.isPinned &&
    a.createdAt == b.createdAt &&
    a.updatedAt == b.updatedAt &&
    a.deletedAt == b.deletedAt;
