import 'package:sqflite/sqflite.dart';

import 'app_database.dart';
import 'sql_helpers.dart';

/// Riga grezza della tabella `notes`. `createdAt` è un metadato sincronizzato
/// come gli altri campi (serve anche per l'ordinamento "data di creazione" in
/// UI) ed è presente nello schema del server (vedi `models.NoteDTO`).
class NoteRow {
  final String id;
  final String title;
  final String content;
  final String? folderId;
  final bool isFavorite;
  final bool isPinned;
  final int orderIndex;
  final int createdAt;
  final int updatedAt;
  final int? deletedAt;

  const NoteRow({
    required this.id,
    required this.title,
    required this.content,
    required this.folderId,
    required this.isFavorite,
    required this.isPinned,
    required this.orderIndex,
    required this.createdAt,
    required this.updatedAt,
    required this.deletedAt,
  });

  bool get isDeleted => deletedAt != null;

  factory NoteRow.fromMap(Map<String, Object?> m) => NoteRow(
    id: m['id'] as String,
    title: m['title'] as String,
    content: m['content'] as String,
    folderId: m['folder_id'] as String?,
    isFavorite: (m['is_favorite'] as int) != 0,
    isPinned: (m['is_pinned'] as int) != 0,
    orderIndex: m['order_index'] as int,
    createdAt: m['created_at'] as int,
    updatedAt: m['updated_at'] as int,
    deletedAt: m['deleted_at'] as int?,
  );

  Map<String, Object?> toMap() => {
    'id': id,
    'title': title,
    'content': content,
    'folder_id': folderId,
    'is_favorite': isFavorite ? 1 : 0,
    'is_pinned': isPinned ? 1 : 0,
    'order_index': orderIndex,
    'created_at': createdAt,
    'updated_at': updatedAt,
    'deleted_at': deletedAt,
  };

  NoteRow copyWith({
    String? title,
    String? content,
    Object? folderId = _unset,
    bool? isFavorite,
    bool? isPinned,
    int? orderIndex,
    int? updatedAt,
    Object? deletedAt = _unset,
  }) {
    return NoteRow(
      id: id,
      title: title ?? this.title,
      content: content ?? this.content,
      folderId: identical(folderId, _unset)
          ? this.folderId
          : folderId as String?,
      isFavorite: isFavorite ?? this.isFavorite,
      isPinned: isPinned ?? this.isPinned,
      orderIndex: orderIndex ?? this.orderIndex,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: identical(deletedAt, _unset)
          ? this.deletedAt
          : deletedAt as int?,
    );
  }
}

const Object _unset = Object();

/// Metadati minimi di una riga locale necessari a decidere la risoluzione
/// LWW in [NotesDao.applyRemoteLWWBatch]: si leggono SOLO queste colonne,
/// senza caricare `content` (che per note lunghe pesa molto di più del resto).
typedef _LocalNoteMeta = ({int createdAt, int updatedAt, bool dirty});

/// Data Access Object per le note. Ogni mutazione locale imposta `updated_at`
/// (per la risoluzione LWW) e `dirty = 1` (per decidere cosa spingere al
/// server); le righe applicate dalla pull sono scritte con `dirty = 0`.
class NotesDao {
  Future<Database> get _db => AppDatabase.instance.db;

  /// Tutte le note attive (non cancellate). È la SINGOLA query da cui
  /// derivano sia la vista "Tutte le note" sia le viste per cartella (che
  /// sono un semplice filtro applicato in memoria da filteredNotesProvider):
  /// nessuna delle due interroga mai il DB con criteri diversi da questo.
  Future<List<NoteRow>> getActive() async {
    final db = await _db;
    final rows = await db.query(
      'notes',
      where: 'deleted_at IS NULL',
      orderBy: 'updated_at DESC',
    );
    return rows.map(NoteRow.fromMap).toList();
  }

  /// Vero se esiste almeno una riga (anche tombstone). Serve al login per
  /// distinguere un'installazione davvero vuota da una libreria locale che
  /// non ha un'identità account associata (vedi SyncNotifier.login).
  Future<bool> hasAny() async {
    final db = await _db;
    final rows = await db.query('notes', columns: ['id'], limit: 1);
    return rows.isNotEmpty;
  }

  Future<NoteRow?> getById(String id) async {
    final db = await _db;
    final rows = await db.query(
      'notes',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return NoteRow.fromMap(rows.first);
  }

  /// Legge più note con una sola query (a blocchi, per restare sotto il
  /// limite di parametri SQLite). Una sync che tocca N note non deve fare N
  /// round-trip sul database.
  Future<List<NoteRow>> getByIds(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return const [];

    final db = await _db;
    final rows = <NoteRow>[];
    const chunkSize = 500;
    for (var start = 0; start < list.length; start += chunkSize) {
      final end = start + chunkSize < list.length
          ? start + chunkSize
          : list.length;
      final chunk = list.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final part = await db.query(
        'notes',
        where: 'id IN ($placeholders)',
        whereArgs: chunk,
      );
      rows.addAll(part.map(NoteRow.fromMap));
    }
    return rows;
  }

  /// Scrittura LOCALE (mutazione dell'utente): la riga viene marcata
  /// `dirty = 1`, cioè "da inviare al server". Il flag è la sola fonte di
  /// verità per la selezione del push: NON si confronta più `updated_at`
  /// (orologio del client) con il cursore di sync (orologio del server),
  /// perché con clock skew si perdevano modifiche o si rispedivano righe
  /// inutilmente.
  Future<void> upsert(NoteRow row) async {
    final db = await _db;
    await db.insert('notes', {
      ...row.toMap(),
      'dirty': 1,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static int _normalizeCreatedAt(int createdAt, int updatedAt) {
    if (createdAt <= 0 || createdAt > updatedAt) return updatedAt;
    return createdAt;
  }

  /// Applica una riga ricevuta dal server (vedi [applyRemoteLWWBatch]).
  Future<void> applyRemoteLWW(NoteRow remote) => applyRemoteLWWBatch([remote]);

  /// Applica righe ricevute dal server in un'UNICA transazione.
  ///
  /// Regola: la copia remota sostituisce quella locale se
  ///  - la riga locale non esiste, oppure
  ///  - la riga locale è PULITA (`dirty = 0`, nessuna modifica in attesa di
  ///    invio): il server è autoritativo (include il caso in cui il server
  ///    ha corretto un timestamp con clock skew o ha risolto un conflitto), oppure
  ///  - la copia remota è più recente (`updated_at`, LWW).
  /// Una riga locale SPORCA e più recente O con lo stesso timestamp resta
  /// intatta (e dirty): la modifica non ancora inviata non viene mai
  /// cancellata da una pull. A parità di timestamp vince il locale, che verrà
  /// inviato al giro successivo; il server applica il push con `>=`.
  /// Le righe applicate diventano pulite (`dirty = 0`).
  ///
  /// `createdAt` è sincronizzato come gli altri metadati: quando la versione
  /// remota vince il confronto LWW, si applica il suo valore (normalizzato per
  /// rispettare `created_at <= updated_at`).
  ///
  /// Costo: una SELECT per blocco di 500 id (solo i metadati, non il
  /// contenuto) più UN batch di scritture, invece di due round-trip verso il
  /// motore SQLite per ogni nota ricevuta. Su una prima sync con migliaia di
  /// note la differenza è di ordini di grandezza (su Android ogni chiamata
  /// attraversa un platform channel). Se lo stesso id compare più volte nella
  /// risposta, lo stato locale tenuto in memoria viene aggiornato a ogni
  /// scrittura, così il risultato è identico a quello di un'applicazione
  /// sequenziale riga per riga.
  Future<void> applyRemoteLWWBatch(List<NoteRow> remotes) async {
    if (remotes.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final local = <String, _LocalNoteMeta>{};
      for (final ids in chunked([for (final r in remotes) r.id])) {
        final rows = await txn.rawQuery(
          'SELECT id, created_at, updated_at, dirty FROM notes WHERE id IN (${sqlPlaceholders(ids.length)})',
          ids,
        );
        for (final row in rows) {
          local[row['id'] as String] = (
            createdAt: row['created_at'] as int,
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
        // La creazione non può essere posteriore a una modifica conosciuta:
        // se il remoto manca del campo (server vecchio) o ha una data
        // incoerente, si usa updated_at come stima migliore.
        final createdAt = _normalizeCreatedAt(
          remote.createdAt,
          remote.updatedAt,
        );
        batch.insert('notes', {
          ...remote.toMap(),
          'created_at': createdAt,
          'dirty': 0,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        local[remote.id] = (
          createdAt: createdAt,
          updatedAt: remote.updatedAt,
          dirty: false,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Scrive più righe in un'unica transazione (usato da
  /// `NotesNotifier.reorderNotes` e dall'importazione in blocco): un solo
  /// batch atomico invece di N scritture sequenziali separate, una per nota.
  Future<void> upsertBatch(List<NoteRow> rows) async {
    if (rows.isEmpty) return;
    final db = await _db;
    final batch = db.batch();
    for (final row in rows) {
      batch.insert('notes', {
        ...row.toMap(),
        'dirty': 1,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  /// Righe con modifiche locali non ancora confermate dal server.
  Future<List<NoteRow>> listDirty() async {
    final db = await _db;
    final rows = await db.query('notes', where: 'dirty = 1');
    return rows.map(NoteRow.fromMap).toList();
  }

  /// Segna come pulite le righe appena inviate, MA solo se sono ancora
  /// identiche alla copia spedita. Il confronto sull'intera riga, non sul solo
  /// `updated_at`, copre anche una seconda modifica avvenuta nello stesso
  /// millisecondo durante il round-trip: un timestamp uguale non basta a
  /// dimostrare che il contenuto non sia cambiato.
  Future<void> markSynced(Iterable<NoteRow> pushed) async {
    final sent = {for (final row in pushed) row.id: row};
    if (sent.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final toClear = <String>[];
      for (final ids in chunked(sent.keys.toList())) {
        final rows = await txn.query(
          'notes',
          where: 'id IN (${sqlPlaceholders(ids.length)})',
          whereArgs: ids,
        );
        for (final map in rows) {
          final current = NoteRow.fromMap(map);
          final expected = sent[current.id];
          if (expected != null && _sameSyncedNote(current, expected)) {
            toClear.add(current.id);
          }
        }
      }
      if (toClear.isEmpty) return;
      final batch = txn.batch();
      for (final ids in chunked(toClear)) {
        batch.rawUpdate(
          'UPDATE notes SET dirty = 0 WHERE id IN (${sqlPlaceholders(ids.length)})',
          ids,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Elimina fisicamente i tombstone già confermati dal server
  /// (`deleted_at` valorizzato e `dirty = 0`): non servono più a nessuno,
  /// gli altri dispositivi li ricevono dal server.
  ///
  /// La sotto-query isola il solo predicato `deleted_at IS NOT NULL`, così il
  /// planner può risolverlo con l'indice parziale `idx_notes_tombstones`
  /// (covering: poche righe). Nella forma piatta `deleted_at IS NOT NULL AND
  /// dirty = 0` SQLite, senza statistiche, tende a considerare `dirty = 0`
  /// molto selettivo e a scegliere `idx_notes_dirty`, anche se quel valore
  /// riguarda quasi tutte le righe: lavoro proporzionale alla dimensione
  /// dell'archivio ad ogni sync. Il risultato è identico.
  Future<void> purgeCleanTombstones() async {
    final db = await _db;
    await db.rawDelete(
      'DELETE FROM notes WHERE dirty = 0 AND id IN '
      '(SELECT id FROM notes WHERE deleted_at IS NOT NULL)',
    );
  }

  /// Dopo un `full_resync` (il server ha risposto con lo stato completo):
  /// elimina le righe PULITE che il server non conosce più (es. tombstone
  /// purgati mentre il dispositivo era offline). Le righe sporche restano:
  /// la DELETE ripete `dirty = 0`, quindi una nota modificata dall'utente
  /// mentre la sync era in corso non viene eliminata.
  Future<void> deleteCleanNotIn(Set<String> serverIds) async {
    final db = await _db;
    final rows = await db.query('notes', columns: ['id'], where: 'dirty = 0');
    final stale = [for (final r in rows) r['id'] as String]
      ..removeWhere(serverIds.contains);
    await deleteByIds(db, 'notes', stale, onlyClean: true);
  }

  /// Soft-delete di tutte le note attive appartenenti alle cartelle indicate.
  /// Il chiamante passa la transaction che comprende anche l'aggiornamento
  /// delle cartelle: note e cartelle diventano tombstone nello stesso commit.
  Future<void> softDeleteByFoldersInTransaction(
    Transaction txn,
    List<String> folderIds,
    int now,
  ) async {
    for (final ids in chunked(folderIds)) {
      await txn.rawUpdate(
        'UPDATE notes SET updated_at = ?, deleted_at = ?, dirty = 1 '
        'WHERE deleted_at IS NULL '
        'AND folder_id IN (${sqlPlaceholders(ids.length)})',
        [now, now, ...ids],
      );
    }
  }

  /// Sostituisce l'id di una nota rifiutata dal server con `invalid_id`.
  /// La riga nuova resta `dirty = 1`, così il prossimo giro la invia.
  Future<void> replaceId(String oldId, String newId) async {
    final db = await _db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'notes',
        where: 'id = ?',
        whereArgs: [oldId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final map = {...rows.first, 'id': newId, 'dirty': 1};
      await txn.insert(
        'notes',
        map,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.delete('notes', where: 'id = ?', whereArgs: [oldId]);
    });
  }

  Future<void> hardDeleteAll() async {
    final db = await _db;
    await db.delete('notes');
  }
}

/// Campi che viaggiano nel DTO della nota. Esclusi `dirty` (stato locale) e
/// l'id, già usato come chiave della mappa delle righe inviate.
bool _sameSyncedNote(NoteRow a, NoteRow b) =>
    a.title == b.title &&
    a.content == b.content &&
    a.folderId == b.folderId &&
    a.isFavorite == b.isFavorite &&
    a.isPinned == b.isPinned &&
    a.orderIndex == b.orderIndex &&
    a.createdAt == b.createdAt &&
    a.updatedAt == b.updatedAt &&
    a.deletedAt == b.deletedAt;
