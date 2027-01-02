import 'package:sqflite/sqflite.dart';

import 'app_database.dart';
import 'sql_helpers.dart';

/// Riga grezza della tabella `folders`, senza alcuna logica di business:
/// la conversione verso il modello di dominio [FolderNode] (che aggiunge la
/// struttura ad albero con i figli) avviene nel provider, non qui.
class FolderRow {
  final String id;
  final String name;
  final String? parentId;
  final bool isExpanded;

  /// Posizione manuale tra i fratelli (stesso `parent_id`). È persistita nel
  /// DB locale ma non fa parte di `FolderChangeDto` e non tocca `updated_at`
  /// né `dirty`; viene sincronizzata separatamente nel blob `OrderingPush`
  /// quando `syncOrdering` è attivo.
  final int orderIndex;

  final int updatedAt;
  final int? deletedAt;

  const FolderRow({
    required this.id,
    required this.name,
    required this.parentId,
    required this.isExpanded,
    this.orderIndex = 0,
    required this.updatedAt,
    required this.deletedAt,
  });

  bool get isDeleted => deletedAt != null;

  factory FolderRow.fromMap(Map<String, Object?> m) => FolderRow(
    id: m['id'] as String,
    name: m['name'] as String,
    parentId: m['parent_id'] as String?,
    isExpanded: (m['is_expanded'] as int) != 0,
    // Le righe lette da un database precedente alla v4 non hanno la colonna;
    // il default 0 le fa ricadere sull'ordinamento alfabetico.
    orderIndex: (m['order_index'] as int?) ?? 0,
    updatedAt: m['updated_at'] as int,
    deletedAt: m['deleted_at'] as int?,
  );

  Map<String, Object?> toMap() => {
    'id': id,
    'name': name,
    'parent_id': parentId,
    'is_expanded': isExpanded ? 1 : 0,
    'order_index': orderIndex,
    'updated_at': updatedAt,
    'deleted_at': deletedAt,
  };

  FolderRow copyWith({
    String? name,
    Object? parentId = _unset,
    bool? isExpanded,
    int? orderIndex,
    int? updatedAt,
    Object? deletedAt = _unset,
  }) {
    return FolderRow(
      id: id,
      name: name ?? this.name,
      parentId: identical(parentId, _unset)
          ? this.parentId
          : parentId as String?,
      isExpanded: isExpanded ?? this.isExpanded,
      orderIndex: orderIndex ?? this.orderIndex,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: identical(deletedAt, _unset)
          ? this.deletedAt
          : deletedAt as int?,
    );
  }
}

const Object _unset = Object();

/// Ordina le cartelle in modo che ogni genitore presente nell'elenco preceda i
/// suoi figli. Stabile: un elenco già ordinato resta identico; si spostano
/// solo i figli che compaiono PRIMA del proprio genitore (vengono emessi
/// subito dopo di lui, insieme ai loro discendenti, nell'ordine originale).
/// Tempo lineare e nessuna ricorsione, quindi nessun limite di profondità.
///
/// I residui non ordinabili (un ciclo A→B→A, o chi ne dipende) sono accodati
/// nell'ordine originale: non si perde nulla, il server li rifiuterà con un
/// 422 e il client li ripara come per ogni altro `parent_id` non valido.
List<FolderRow> sortFoldersParentsFirst(List<FolderRow> rows) {
  if (rows.length < 2) return rows;
  final ids = <String>{for (final r in rows) r.id};
  final emitted = <String>{};
  final out = <FolderRow>[];
  final waiting = <String, List<FolderRow>>{};
  final stack = <FolderRow>[];

  void emitWithDescendants(FolderRow first) {
    stack.add(first);
    while (stack.isNotEmpty) {
      final row = stack.removeLast();
      out.add(row);
      emitted.add(row.id);
      final children = waiting.remove(row.id);
      if (children != null) {
        // Pila LIFO: si inseriscono al contrario per riemetterli in ordine.
        for (var i = children.length - 1; i >= 0; i--) {
          stack.add(children[i]);
        }
      }
    }
  }

  for (final row in rows) {
    final parent = row.parentId;
    if (parent != null &&
        parent != row.id &&
        ids.contains(parent) &&
        !emitted.contains(parent)) {
      (waiting[parent] ??= <FolderRow>[]).add(row);
    } else {
      emitWithDescendants(row);
    }
  }

  if (waiting.isNotEmpty) {
    final pending = <FolderRow>{for (final list in waiting.values) ...list};
    for (final row in rows) {
      if (pending.contains(row)) out.add(row);
    }
  }
  return out;
}

/// Metadati minimi di una riga locale per la risoluzione LWW in
/// [FoldersDao.applyRemoteLWWBatch]. `isExpanded` è solo locale;
/// `orderIndex` viene preservato dal dato locale e sincronizzato a parte
/// tramite il flusso `OrderingPush` (non nel DTO per-riga).
typedef _LocalFolderMeta = ({
  bool isExpanded,
  int orderIndex,
  int updatedAt,
  bool dirty,
});

/// Soft-delete delle note del sottoalbero durante una cascade. DEVE usare la
/// [Transaction] ricevuta, così note e cartelle diventano tombstone nello
/// stesso commit.
typedef DeleteNotesInFolders = Future<void> Function(
  Transaction txn,
  List<String> folderIds,
  int now,
);

/// Data Access Object per le cartelle. Ogni mutazione locale imposta
/// `updated_at` (LWW) e `dirty = 1` (cosa inviare al server); le righe
/// applicate dalla pull sono scritte con `dirty = 0`.
class FoldersDao {
  Future<Database> get _db => AppDatabase.instance.db;

  /// Aggiorna SOLO il flag di espansione (stato UI locale, mai inviato al
  /// server): a differenza di [upsert], NON tocca `updated_at`, per non far
  /// rientrare la cartella nel prossimo batch di push solo per un
  /// espandi/comprimi dell'albero in UI.
  Future<void> setExpanded(String id, bool isExpanded) async {
    final db = await _db;
    await db.update(
      'folders',
      {'is_expanded': isExpanded ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Scrive le posizioni manuali tra fratelli in un'unica transazione.
  /// Come [setExpanded], non tocca `updated_at` né `dirty`: resta fuori dal
  /// push delle righe. Il flusso separato `OrderingPush` può esportare queste
  /// posizioni quando `syncOrdering` è attivo.
  Future<void> setOrderIndexes(Map<String, int> indexes) async {
    if (indexes.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final entry in indexes.entries) {
        batch.update(
          'folders',
          {'order_index': entry.value},
          where: 'id = ?',
          whereArgs: [entry.key],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<FolderRow>> getActive() async {
    final db = await _db;
    final rows = await db.query(
      'folders',
      where: 'deleted_at IS NULL',
      // 0 = "nessun ordine manuale": in coda, in ordine alfabetico.
      orderBy:
          'CASE WHEN order_index = 0 THEN 1 ELSE 0 END, '
          'order_index ASC, name COLLATE NOCASE ASC',
    );
    return rows.map(FolderRow.fromMap).toList();
  }

  /// Numero di cartelle attive, senza caricare le righe. Vedi
  /// NotesDao.countActive.
  Future<int> countActive() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM folders WHERE deleted_at IS NULL',
    );
    return (rows.first['c'] as num).toInt();
  }

  /// Vero se esiste almeno una riga (anche tombstone). Vedi
  /// NotesDao.hasAny: è il segnale usato dal login per non adottare una
  /// libreria locale senza identità sotto un account diverso.
  Future<bool> hasAny() async {
    final db = await _db;
    final rows = await db.query('folders', columns: ['id'], limit: 1);
    return rows.isNotEmpty;
  }

  Future<FolderRow?> getById(String id) async {
    final db = await _db;
    final rows = await db.query(
      'folders',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return FolderRow.fromMap(rows.first);
  }

  /// Tutte le righe, tombstone inclusi (sync WebDAV).
  Future<List<FolderRow>> getAllIncludingDeleted() async {
    final db = await _db;
    final rows = await db.query('folders');
    return rows.map(FolderRow.fromMap).toList();
  }

  /// Numero di righe `dirty = 1`, in SQL senza caricare gli id.
  Future<int> countDirty() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM folders WHERE dirty = 1',
    );
    return (rows.first['c'] as num).toInt();
  }

  /// Id delle righe `dirty = 1`.
  Future<Set<String>> dirtyIds() async {
    final db = await _db;
    final rows = await db.rawQuery('SELECT id FROM folders WHERE dirty = 1');
    return {for (final r in rows) r['id'] as String};
  }

  /// Solo id (tombstone inclusi): controllo economico senza caricare
  /// contenuti/metadati, es. validazione id prima del no-op WebDAV.
  Future<List<String>> allIds() async {
    final db = await _db;
    final rows = await db.rawQuery('SELECT id FROM folders');
    return [for (final r in rows) r['id'] as String];
  }

  /// Upsert "pulito" del merge WebDAV: righe finali del planner con
  /// `dirty = 0` (o 1 per [dirtyIds]), preservando `is_expanded` e
  /// `order_index` locali esistenti (non viaggiano nel DTO per-riga).
  Future<void> upsertCleanBatch(
    List<FolderRow> rows, {
    DatabaseExecutor? executor,
    Set<String> dirtyIds = const {},
  }) async {
    if (rows.isEmpty) return;
    final db = executor ?? await _db;
    final local = <String, ({bool isExpanded, int orderIndex})>{};
    for (final ids in chunked([for (final r in rows) r.id])) {
      final found = await db.rawQuery(
        'SELECT id, is_expanded, order_index FROM folders '
        'WHERE id IN (${sqlPlaceholders(ids.length)})',
        ids,
      );
      for (final row in found) {
        local[row['id'] as String] = (
          isExpanded: (row['is_expanded'] as int) != 0,
          orderIndex: (row['order_index'] as int?) ?? 0,
        );
      }
    }
    final batch = db.batch();
    for (final row in rows) {
      final existing = local[row.id];
      batch.insert('folders', {
        ...row
            .copyWith(
              isExpanded: existing?.isExpanded ?? row.isExpanded,
              orderIndex: existing?.orderIndex ?? row.orderIndex,
            )
            .toMap(),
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
        'DELETE FROM folders WHERE deleted_at IS NOT NULL AND dirty = 0 '
        'AND id IN (${sqlPlaceholders(chunk.length)})',
        chunk,
      );
    }
  }

  /// Inserisce o sovrascrive integralmente una riga (usato sia per le
  /// mutazioni locali sia per applicare le entità ricevute dal server).
  /// Scrittura LOCALE: marca la riga `dirty = 1` (da inviare al server).
  Future<void> upsert(FolderRow row) async {
    final db = await _db;
    await db.insert('folders', {
      ...row.toMap(),
      'dirty': 1,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Applica una riga ricevuta dal server (vedi [applyRemoteLWWBatch]).
  Future<void> applyRemoteLWW(FolderRow remote) =>
      applyRemoteLWWBatch([remote]);

  /// Applica righe remote in un'unica transazione. Stessa regola di
  /// `NotesDao.applyRemoteLWWBatch`: la copia remota vince se la riga locale
  /// non esiste, è pulita (`dirty = 0`) o è meno recente; una modifica locale
  /// sporca e più recente o con lo stesso timestamp non viene mai
  /// sovrascritta. Le righe applicate
  /// diventano pulite. `isExpanded` e `orderIndex` non fanno parte del DTO
  /// della riga e vengono sempre preservati qui; `orderIndex` è sincronizzato
  /// separatamente tramite `OrderingPush`.
  /// DATA-02 (residuo dichiarato): a differenza delle note, qui NON si crea
  /// una copia di conflitto quando una rinomina/spostamento locale sporco
  /// perde contro un remoto più recente: duplicare una cartella trascinerebbe
  /// con sé l'intero sottoalbero e le note che la referenziano, quindi non è
  /// un'operazione banale né sicura senza una decisione di prodotto. Il nome/
  /// genitore locale perdente resta l'unico dato non preservato.
  /// Stesso schema di costo: letture raggruppate per blocco di id + un solo
  /// batch di scritture.
  Future<void> applyRemoteLWWBatch(List<FolderRow> remotes) async {
    if (remotes.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final local = <String, _LocalFolderMeta>{};
      for (final ids in chunked([for (final r in remotes) r.id])) {
        final rows = await txn.rawQuery(
          'SELECT id, is_expanded, order_index, updated_at, dirty FROM folders WHERE id IN (${sqlPlaceholders(ids.length)})',
          ids,
        );
        for (final row in rows) {
          local[row['id'] as String] = (
            isExpanded: (row['is_expanded'] as int) != 0,
            orderIndex: (row['order_index'] as int?) ?? 0,
            updatedAt: row['updated_at'] as int,
            dirty: (row['dirty'] as int? ?? 1) != 0,
          );
        }
      }

      final batch = txn.batch();
      for (final remote in remotes) {
        final existing = local[remote.id];
        final bool isExpanded;
        final int orderIndex;
        if (existing == null) {
          isExpanded = remote.isExpanded;
          orderIndex = remote.orderIndex;
        } else if (existing.dirty && remote.updatedAt <= existing.updatedAt) {
          continue; // modifica locale non ancora inviata: resta anche a pari data
        } else {
          isExpanded = existing.isExpanded;
          orderIndex = existing.orderIndex;
        }
        batch.insert('folders', {
          ...remote
              .copyWith(isExpanded: isExpanded, orderIndex: orderIndex)
              .toMap(),
          'dirty': 0,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        local[remote.id] = (
          isExpanded: isExpanded,
          orderIndex: orderIndex,
          updatedAt: remote.updatedAt,
          dirty: false,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Righe con modifiche locali non ancora confermate dal server, con i
  /// genitori PRIMA dei figli (vedi [sortFoldersParentsFirst]): la query non ha
  /// un ORDER BY e l'ordine delle righe dipende da come sono state scritte
  /// (un `upsert` con REPLACE cambia il rowid). Un figlio davanti a un
  /// genitore nuovo faceva rifiutare il batch con 422 `invalid_parent_id`,
  /// e la riparazione appiattiva la gerarchia.
  Future<List<FolderRow>> listDirty() async {
    final db = await _db;
    final rows = await db.query('folders', where: 'dirty = 1');
    return sortFoldersParentsFirst(rows.map(FolderRow.fromMap).toList());
  }

  /// Vedi `NotesDao.markSynced`: azzera `dirty` solo se la riga è ancora
  /// identica a quella inviata. `isExpanded` e `orderIndex` restano fuori dal
  /// confronto perché non fanno parte del push per-riga.
  Future<void> markSynced(
    Iterable<FolderRow> pushed, {
    DatabaseExecutor? executor,
  }) async {
    final sent = {for (final row in pushed) row.id: row};
    if (sent.isEmpty) return;
    Future<void> run(DatabaseExecutor txn) async {
      final toClear = <String>[];
      for (final ids in chunked(sent.keys.toList())) {
        final rows = await txn.query(
          'folders',
          where: 'id IN (${sqlPlaceholders(ids.length)})',
          whereArgs: ids,
        );
        for (final map in rows) {
          final current = FolderRow.fromMap(map);
          final expected = sent[current.id];
          if (expected != null && _sameSyncedFolder(current, expected)) {
            toClear.add(current.id);
          }
        }
      }
      if (toClear.isEmpty) return;
      final batch = txn.batch();
      for (final ids in chunked(toClear)) {
        batch.rawUpdate(
          'UPDATE folders SET dirty = 0 WHERE id IN (${sqlPlaceholders(ids.length)})',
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

  /// Elimina i tombstone già confermati dal server (`dirty = 0`). Stessa
  /// forma a sotto-query di `NotesDao.purgeCleanTombstones` (usa l'indice
  /// parziale `idx_folders_tombstones`).
  Future<void> purgeCleanTombstones() async {
    final db = await _db;
    await db.rawDelete(
      'DELETE FROM folders WHERE dirty = 0 AND id IN '
      '(SELECT id FROM folders WHERE deleted_at IS NOT NULL)',
    );
  }

  /// Dopo un `full_resync`: elimina le righe pulite sconosciute al server
  /// (la DELETE ripete `dirty = 0`, vedi `NotesDao.deleteCleanNotIn`).
  Future<void> deleteCleanNotIn(Set<String> serverIds) async {
    final db = await _db;
    final rows = await db.query('folders', columns: ['id'], where: 'dirty = 0');
    final stale = [for (final r in rows) r['id'] as String]
      ..removeWhere(serverIds.contains);
    await deleteByIds(db, 'folders', stale, onlyClean: true);
  }

  /// Ripara i riferimenti strutturali che renderebbero dati invisibili
  /// (DATA-16/STAB-18), in un'unica transazione:
  ///  - cicli fra cartelle ATTIVE: azzera un solo `parent_id` per ciclo (un
  ///    ciclo non è raggiungibile da una radice e sparirebbe dall'albero);
  ///  - cartelle attive ORFANE (genitore inesistente o tombstone): ricollocate
  ///    in radice invece di sparire dalla sidebar col loro sottoalbero;
  ///  - note/allegati attivi con `folder_id` pendente (cartella inesistente o
  ///    tombstone): ricollocati in radice, contenuto intatto.
  /// Ogni riga riparata viene marcata `dirty` con `updated_at = now`, così il
  /// prossimo push propaga la riparazione anche al server. Il nome resta
  /// `repairCycles` per compatibilità con i chiamanti esistenti.
  Future<void> repairCycles(int now) async {
    final db = await _db;
    await db.transaction((txn) async {
      // Note/allegati con cartella pendente: radice, mai cancellazione.
      for (final table in const ['notes', 'attachments']) {
        await txn.rawUpdate(
          'UPDATE $table SET folder_id = NULL, updated_at = ?, dirty = 1 '
          'WHERE deleted_at IS NULL AND folder_id IS NOT NULL '
          'AND NOT EXISTS (SELECT 1 FROM folders '
          'WHERE folders.id = $table.folder_id '
          'AND folders.deleted_at IS NULL)',
          [now],
        );
      }

      final rows = await txn.query(
        'folders',
        columns: ['id', 'parent_id'],
        where: 'deleted_at IS NULL AND parent_id IS NOT NULL',
      );
      if (rows.isEmpty) return;

      final activeIds = <String>{
        for (final row in await txn.query(
          'folders',
          columns: ['id'],
          where: 'deleted_at IS NULL',
        ))
          row['id'] as String,
      };

      final parents = <String, String>{};
      final orphans = <String>{};
      for (final row in rows) {
        final id = row['id'] as String;
        final parent = row['parent_id'] as String;
        if (activeIds.contains(parent)) {
          parents[id] = parent;
        } else {
          orphans.add(id);
        }
      }
      final done = <String>{};
      final detach = <String>{...orphans};
      for (final start in parents.keys.toList()) {
        if (done.contains(start)) continue;
        final path = <String>[];
        final index = <String, int>{};
        var cur = start;
        while (true) {
          if (done.contains(cur)) break;
          if (index.containsKey(cur)) {
            detach.add(cur);
            parents.remove(cur);
            break;
          }
          final parent = parents[cur];
          if (parent == null) break;
          index[cur] = path.length;
          path.add(cur);
          cur = parent;
        }
        done.addAll(path);
      }
      if (detach.isEmpty) return;

      final batch = txn.batch();
      for (final id in detach) {
        batch.update(
          'folders',
          {'parent_id': null, 'updated_at': now, 'dirty': 1},
          where: 'id = ?',
          whereArgs: [id],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Propaga la cancellazione di una cartella a tutte le sottocartelle e
  /// note ancora attive al suo interno, usando lo stesso timestamp per
  /// l'intero sottoalbero. Speculare alla cascade server-side in
  /// `internal/handlers/api_sync.go`, così che anche in assenza di
  /// connettività l'utente veda immediatamente sparire l'intero sottoalbero,
  /// senza dover attendere la prossima sync.
  ///
  /// Atomicità della cascade: la lettura del sottoalbero, il soft-delete
  /// delle note e quello delle cartelle avvengono nella stessa transaction.
  /// Un errore o la chiusura del processo prima del commit lascia quindi
  /// entrambe le tabelle nello stato precedente, senza una cascade parziale.
  ///
  /// La radice viene sempre inclusa, anche se non compare fra le righe
  /// attive lette dal sottoalbero: conserva la semantica preesistente per
  /// chiamate ripetute o radici già tombstone. I discendenti, invece, sono
  /// raccolti soltanto se attivi.
  Future<void> cascadeSoftDelete(
    String rootFolderId,
    int now, {
    required DeleteNotesInFolders deleteNotesInFolders,
    // Allegati del sottoalbero: stessa firma del callback delle note e STESSA
    // transazione. Obbligatorio: dimenticarlo lascerebbe allegati orfani.
    required DeleteNotesInFolders deleteAttachmentsInFolders,
  }) async {
    final db = await _db;
    await db.transaction((txn) async {
      final subtree = await _collectActiveSubtreeIds(txn, rootFolderId);
      await deleteNotesInFolders(txn, subtree, now);
      await deleteAttachmentsInFolders(txn, subtree, now);

      for (final ids in chunked(subtree)) {
        await txn.rawUpdate(
          'UPDATE folders SET updated_at = ?, deleted_at = ?, dirty = 1 '
          'WHERE id IN (${sqlPlaceholders(ids.length)})',
          [now, now, ...ids],
        );
      }
    });
  }

  /// ID della cartella [rootId] (sempre incluso, per primo) e di tutte le sue
  /// discendenti ATTIVE, in ampiezza. Una sola query sulle cartelle attive
  /// (poche, per natura) e visita in memoria; il set `seen` rende la visita
  /// sicura anche con riferimenti `parent_id` ciclici in un database
  /// corrotto.
  Future<List<String>> _collectActiveSubtreeIds(
    DatabaseExecutor db,
    String rootId,
  ) async {
    final rows = await db.query(
      'folders',
      columns: ['id', 'parent_id'],
      where: 'deleted_at IS NULL',
    );
    final childrenByParent = <String, List<String>>{};
    for (final r in rows) {
      final parent = r['parent_id'] as String?;
      if (parent == null) continue;
      (childrenByParent[parent] ??= <String>[]).add(r['id'] as String);
    }

    final result = <String>[rootId];
    final seen = <String>{rootId};
    for (var i = 0; i < result.length; i++) {
      for (final child in childrenByParent[result[i]] ?? const <String>[]) {
        if (seen.add(child)) result.add(child);
      }
    }
    return result;
  }

  /// Sostituisce l'id di una cartella rifiutata dal server con `invalid_id`,
  /// rimappando figli e note: il batch è stato annullato, quindi il vecchio
  /// id non esiste sul server e va ritirato fuori dall'intero albero locale.
  Future<void> replaceId(String oldId, String newId, int now) async {
    final db = await _db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'folders',
        where: 'id = ?',
        whereArgs: [oldId],
        limit: 1,
      );
      if (rows.isEmpty) return;

      // DATA-21: abort, non replace — un nuovo id già esistente annulla la
      // transazione invece di sovrascrivere in silenzio quella cartella.
      await txn.insert('folders', {
        ...rows.first,
        'id': newId,
        'dirty': 1,
      }, conflictAlgorithm: ConflictAlgorithm.abort);
      // DATA-21: rimappa TUTTI i riferimenti al vecchio id — figli, note e
      // allegati, attivi E tombstone. Lasciare indietro tombstone/allegati
      // produceva riferimenti pendenti e riparazioni distruttive al giro dopo.
      await txn.update(
        'folders',
        {'parent_id': newId, 'updated_at': now, 'dirty': 1},
        where: 'parent_id = ?',
        whereArgs: [oldId],
      );
      await txn.update(
        'notes',
        {'folder_id': newId, 'updated_at': now, 'dirty': 1},
        where: 'folder_id = ?',
        whereArgs: [oldId],
      );
      await txn.update(
        'attachments',
        {'folder_id': newId, 'updated_at': now, 'dirty': 1},
        where: 'folder_id = ?',
        whereArgs: [oldId],
      );
      await txn.delete('folders', where: 'id = ?', whereArgs: [oldId]);
    });
  }

  Future<void> hardDeleteAll() async {
    final db = await _db;
    await db.delete('folders');
  }
}

/// Campi che viaggiano nel DTO della cartella. `isExpanded` e `orderIndex`
/// sono esclusi: il primo è solo UI locale, il secondo viaggia nel blob
/// `OrderingPush` separato.
bool _sameSyncedFolder(FolderRow a, FolderRow b) =>
    a.name == b.name &&
    a.parentId == b.parentId &&
    a.updatedAt == b.updatedAt &&
    a.deletedAt == b.deletedAt;
