import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'app_database.dart';
import 'note_content_hash.dart';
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

  /// Impronta persistita del contenuto (colonne `content_hash`/
  /// `content_bytes`, schema v6), se la riga la porta. È un dato DERIVATO:
  /// il DAO la ricalcola sempre dal contenuto a ogni scrittura e ignora
  /// questi valori in ingresso, quindi possono essere assenti o stantii
  /// senza conseguenze. [toMap] NON li include di proposito: chi scrive
  /// fuori dal DAO non deve poter persistire un'impronta non verificata.
  final String? contentHash;
  final int? contentBytes;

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
    this.contentHash,
    this.contentBytes,
  });

  bool get isDeleted => deletedAt != null;

  /// Impronta persistita, solo se ben formata; altrimenti null, che per
  /// contratto significa "in dubbio: ricalcola, non saltare la nota".
  NoteContentFingerprint? get fingerprint =>
      isValidNoteFingerprint(contentHash, contentBytes)
      ? NoteContentFingerprint(hash: contentHash!, bytes: contentBytes!)
      : null;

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
    // Lettura difensiva: colonna assente (query parziale/schema pre-v6) o
    // tipo inatteso => null, cioè fallback al ricalcolo, mai un crash.
    contentHash: m[noteContentHashColumn] is String
        ? m[noteContentHashColumn] as String
        : null,
    contentBytes: m[noteContentBytesColumn] is int
        ? m[noteContentBytesColumn] as int
        : null,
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

  /// Copia con i campi indicati sostituiti.
  ///
  /// L'impronta è derivata dal contenuto, quindi non deve mai sopravvivere
  /// a un cambio di contenuto come valore ben formato ma stantio: se
  /// [content] differisce dal contenuto attuale, [contentHash] e
  /// [contentBytes] non passati esplicitamente diventano null ("in dubbio:
  /// ricalcola"), ciascuno per conto proprio — passare solo uno dei due
  /// non conserva l'altro dal vecchio contenuto. Se il contenuto è
  /// invariato (non passato, o passato con lo stesso valore) l'impronta
  /// attuale si conserva; un valore passato esplicitamente, incluso null,
  /// vince sempre, anche con contenuto cambiato: è il chiamante a
  /// dichiarare che quell'impronta corrisponde al nuovo contenuto.
  NoteRow copyWith({
    String? title,
    String? content,
    Object? folderId = _unset,
    bool? isFavorite,
    bool? isPinned,
    int? orderIndex,
    int? createdAt,
    int? updatedAt,
    Object? deletedAt = _unset,
    Object? contentHash = _unset,
    Object? contentBytes = _unset,
  }) {
    final contentChanged = content != null && content != this.content;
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
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: identical(deletedAt, _unset)
          ? this.deletedAt
          : deletedAt as int?,
      contentHash: identical(contentHash, _unset)
          ? (contentChanged ? null : this.contentHash)
          : contentHash as String?,
      contentBytes: identical(contentBytes, _unset)
          ? (contentChanged ? null : this.contentBytes)
          : contentBytes as int?,
    );
  }
}

const Object _unset = Object();

/// Metadati di una nota SENZA contenuto, per la sync (manifest/confronto):
/// tipo distinto da [NoteRow] proprio perché qui il contenuto non è stato
/// caricato — un `NoteRow` con `content = ''` sarebbe indistinguibile da
/// una nota vuota e potrebbe far saltare o svuotare una nota vera.
/// [fingerprint] è l'impronta persistita se ben formata, altrimenti null
/// ("in dubbio": la sync deve caricare il contenuto e confrontarlo).
class NoteMetaRow {
  final String id;
  final String title;
  final String? folderId;
  final bool isFavorite;
  final bool isPinned;
  final int orderIndex;
  final int createdAt;
  final int updatedAt;
  final int? deletedAt;
  final bool dirty;
  final String? contentHash;
  final int? contentBytes;

  const NoteMetaRow({
    required this.id,
    required this.title,
    required this.folderId,
    required this.isFavorite,
    required this.isPinned,
    required this.orderIndex,
    required this.createdAt,
    required this.updatedAt,
    required this.deletedAt,
    required this.dirty,
    required this.contentHash,
    required this.contentBytes,
  });

  bool get isDeleted => deletedAt != null;

  NoteContentFingerprint? get fingerprint =>
      isValidNoteFingerprint(contentHash, contentBytes)
      ? NoteContentFingerprint(hash: contentHash!, bytes: contentBytes!)
      : null;

  factory NoteMetaRow.fromMap(Map<String, Object?> m) => NoteMetaRow(
    id: m['id'] as String,
    title: m['title'] as String,
    folderId: m['folder_id'] as String?,
    isFavorite: (m['is_favorite'] as int) != 0,
    isPinned: (m['is_pinned'] as int) != 0,
    orderIndex: m['order_index'] as int,
    createdAt: m['created_at'] as int,
    updatedAt: m['updated_at'] as int,
    deletedAt: m['deleted_at'] as int?,
    dirty: (m['dirty'] as int? ?? 1) != 0,
    contentHash: m[noteContentHashColumn] is String
        ? m[noteContentHashColumn] as String
        : null,
    contentBytes: m[noteContentBytesColumn] is int
        ? m[noteContentBytesColumn] as int
        : null,
  );
}

/// Riga di verifica per il verificatore in background dell'impronta:
/// contenuto e impronta SALVATA (grezza, anche assente o malformata: è
/// esattamente ciò che il verificatore deve confrontare e riparare).
class NoteHashCheckRow {
  final String id;
  final String content;
  final String? storedHash;
  final int? storedBytes;

  const NoteHashCheckRow({
    required this.id,
    required this.content,
    required this.storedHash,
    required this.storedBytes,
  });

  /// Impronta salvata, solo se ben formata; altrimenti null.
  NoteContentFingerprint? get storedFingerprint =>
      isValidNoteFingerprint(storedHash, storedBytes)
      ? NoteContentFingerprint(hash: storedHash!, bytes: storedBytes!)
      : null;
}

/// Metadati minimi di una riga locale necessari a decidere la risoluzione
/// LWW in [NotesDao.applyRemoteLWWBatch]: si leggono SOLO queste colonne,
/// senza caricare `content` (che per note lunghe pesa molto di più del resto).
typedef _LocalNoteMeta = ({int createdAt, int updatedAt, bool dirty});

/// Data Access Object per le note. Ogni mutazione locale imposta `updated_at`
/// (per la risoluzione LWW) e `dirty = 1` (per decidere cosa spingere al
/// server); le righe applicate dalla pull sono scritte con `dirty = 0`.
class NotesDao {
  /// Generatori iniettabili solo per rendere deterministici i test della
  /// copia di conflitto (DATA-02); in produzione valgono UUIDv4 e orologio
  /// di sistema.
  NotesDao({String Function()? conflictIdGenerator, int Function()? nowMillis})
    : _conflictIdGenerator = conflictIdGenerator ?? (() => const Uuid().v4()),
      _nowMillis =
          nowMillis ?? (() => DateTime.now().toUtc().millisecondsSinceEpoch);

  final String Function() _conflictIdGenerator;
  final int Function() _nowMillis;

  Future<Database> get _db => AppDatabase.instance.db;

  /// Aggiunge a [map] l'impronta ricalcolata da [content], ignorando
  /// qualunque valore il chiamante avesse in mano: è l'UNICO modo in cui
  /// le colonne dell'impronta vengono scritte, nella stessa transazione
  /// (o batch) della riga, così contenuto e impronta non divergono mai.
  static Map<String, Object?> _withFingerprint(
    Map<String, Object?> map,
    String content,
  ) {
    final fp = computeNoteContentFingerprint(content);
    return {
      ...map,
      noteContentHashColumn: fp.hash,
      noteContentBytesColumn: fp.bytes,
    };
  }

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

  /// Numero di note attive, senza caricare righe e contenuti: i conteggi
  /// per le conferme (pre-wipe, anteprima WebDAV) non devono leggere
  /// l'intera libreria solo per sapere quante note ci sono.
  Future<int> countActive() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM notes WHERE deleted_at IS NULL',
    );
    return (rows.first['c'] as num).toInt();
  }

  /// Numero di righe `dirty = 1`, in SQL senza caricare gli id.
  Future<int> countDirty() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM notes WHERE dirty = 1',
    );
    return (rows.first['c'] as num).toInt();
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

  /// Tutte le righe, tombstone inclusi (sync WebDAV: il manifest è lo
  /// stato completo e i tombstone locali vanno propagati, non nascosti).
  Future<List<NoteRow>> getAllIncludingDeleted() async {
    final db = await _db;
    final rows = await db.query('notes');
    return rows.map(NoteRow.fromMap).toList();
  }

  /// Id delle righe `dirty = 1` (una query, solo id).
  Future<Set<String>> dirtyIds() async {
    final db = await _db;
    final rows = await db.rawQuery('SELECT id FROM notes WHERE dirty = 1');
    return {for (final r in rows) r['id'] as String};
  }

  /// Solo id (tombstone inclusi): controllo economico senza caricare
  /// contenuti/metadati, es. validazione id prima del no-op WebDAV.
  Future<List<String>> allIds() async {
    final db = await _db;
    final rows = await db.rawQuery('SELECT id FROM notes');
    return [for (final r in rows) r['id'] as String];
  }

  /// Upsert "pulito" dedicato al merge WebDAV (design §6.5): scrive le
  /// righe finali già decise dal planner con `dirty = 0`, senza la
  /// logica LWW/copia di conflitto di [applyRemoteLWWBatch] (che creerebbe
  /// una seconda copia). [dirtyIds] marca invece `dirty = 1` (copie di
  /// conflitto da caricare al giro successivo). [executor] permette di
  /// scrivere nella transazione del chiamante insieme a cartelle/allegati.
  Future<void> upsertCleanBatch(
    List<NoteRow> rows, {
    DatabaseExecutor? executor,
    Set<String> dirtyIds = const {},

    /// Impronte GIÀ verificate dal chiamante contro il contenuto
    /// esatto della riga (sync WebDAV: hash scaricato/verificato o
    /// contenuto locale verificato contro l'impronta snapshot).
    /// Solo per queste righe il DAO non ricalcola l'hash: il
    /// chiamante dichiara che [NoteContentFingerprint] è l'impronta
    /// di `row.content`. Righe assenti dalla mappa: ricalcolo
    /// completo come sempre.
    Map<String, NoteContentFingerprint> verifiedFingerprints = const {},
  }) async {
    if (rows.isEmpty) return;
    final db = executor ?? await _db;
    final batch = db.batch();
    for (final row in rows) {
      final map = {
        ...row.toMap(),
        'created_at': _normalizeCreatedAt(row.createdAt, row.updatedAt),
        'dirty': dirtyIds.contains(row.id) ? 1 : 0,
      };
      final verified = verifiedFingerprints[row.id];
      batch.insert(
        'notes',
        verified == null
            ? _withFingerprint(map, row.content)
            : {
                ...map,
                noteContentHashColumn: verified.hash,
                noteContentBytesColumn: verified.bytes,
              },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  /// Purge mirata di tombstone: cancella solo gli [ids] ancora tombstone
  /// E puliti nello stesso statement (una riga ri-modificata durante il
  /// giro resta). A differenza di [purgeCleanTombstones] non tocca
  /// tombstone che questo giro non ha confermato.
  Future<void> purgeTombstonesByIds(
    Iterable<String> ids, {
    DatabaseExecutor? executor,
  }) async {
    final list = ids.toList();
    if (list.isEmpty) return;
    final db = executor ?? await _db;
    for (final chunk in chunked(list)) {
      await db.rawDelete(
        'DELETE FROM notes WHERE deleted_at IS NOT NULL AND dirty = 0 '
        'AND id IN (${sqlPlaceholders(chunk.length)})',
        chunk,
      );
    }
  }

  /// Scrittura LOCALE (mutazione dell'utente): la riga viene marcata
  /// `dirty = 1`, cioè "da inviare al server". Il flag è la sola fonte di
  /// verità per la selezione del push: NON si confronta più `updated_at`
  /// (orologio del client) con il cursore di sync (orologio del server),
  /// perché con clock skew si perdevano modifiche o si rispedivano righe
  /// inutilmente.
  Future<void> upsert(NoteRow row) async {
    final db = await _db;
    await db.insert(
      'notes',
      _withFingerprint({...row.toMap(), 'dirty': 1}, row.content),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Scrittura LOCALE di soli metadati (pin, preferito, spostamento,
  /// riordino, tombstone, metadati dialog): aggiorna le colonne
  /// metadati e `dirty = 1` SOLO se il contenuto salvato è già
  /// esattamente [NoteRow.content] (`WHERE id = ? AND content = ?`).
  /// Niente riscrittura del contenuto e niente ri-hash: le colonne
  /// dell'impronta restano quelle esistenti, valide o stantie che
  /// siano — questa scrittura non le dichiara corrette, le lascia
  /// al verificatore/preload come prima. Se la riga non esiste o il
  /// contenuto differisce (nota nuova o edit di testo in coda), si
  /// ricade sull'[upsert] completo con impronta ricalcolata.
  Future<void> updateMetadataOnly(NoteRow row) async {
    final db = await _db;
    final updated = await db.rawUpdate(_metadataUpdateSql, [
      ..._metadataUpdateArgs(row),
      row.id,
      row.content,
    ]);
    if (updated == 0) await upsert(row);
  }

  /// Come [updateMetadataOnly] per un batch (riordino): un solo
  /// batch di UPDATE in transazione; le righe non aggiornate (assenti
  /// o contenuto diverso) ricadono sull'insert completo con
  /// impronta ricalcolata, nella stessa transazione.
  Future<void> updateMetadataOnlyBatch(List<NoteRow> rows) async {
    if (rows.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final row in rows) {
        batch.rawUpdate(_metadataUpdateSql, [
          ..._metadataUpdateArgs(row),
          row.id,
          row.content,
        ]);
      }
      final results = await batch.commit();
      final fallback = txn.batch();
      var fallbacks = 0;
      for (var i = 0; i < rows.length; i++) {
        if (results[i] == 0) {
          fallback.insert(
            'notes',
            _withFingerprint({...rows[i].toMap(), 'dirty': 1}, rows[i].content),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          fallbacks++;
        }
      }
      if (fallbacks > 0) await fallback.commit(noResult: true);
    });
  }

  static const String _metadataUpdateSql =
      'UPDATE notes SET title = ?, folder_id = ?, is_favorite = ?, '
      'is_pinned = ?, order_index = ?, created_at = ?, updated_at = ?, '
      'deleted_at = ?, dirty = 1 WHERE id = ? AND content = ?';

  static List<Object?> _metadataUpdateArgs(NoteRow row) => [
    row.title,
    row.folderId,
    row.isFavorite ? 1 : 0,
    row.isPinned ? 1 : 0,
    row.orderIndex,
    row.createdAt,
    row.updatedAt,
    row.deletedAt,
  ];

  static int _normalizeCreatedAt(int createdAt, int updatedAt) {
    if (createdAt <= 0 || createdAt > updatedAt) return updatedAt;
    return createdAt;
  }

  /// Data leggibile della versione locale preservata, nel fuso locale:
  /// `AAAA-MM-GG HH:MM`. Deterministica a parità di versione locale, è ciò
  /// che rende idempotente la copia di conflitto tra retry della stessa pull.
  static String _conflictDate(int updatedAtMillis) {
    final d = DateTime.fromMillisecondsSinceEpoch(updatedAtMillis);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }

  /// Applica una riga ricevuta dal server (vedi [applyRemoteLWWBatch]).
  Future<void> applyRemoteLWW(NoteRow remote) => applyRemoteLWWBatch([remote]);

  /// Come [applyRemoteLWWBatch], ma restituisce gli id delle copie di
  /// conflitto DATA-02 create (o già esistenti) durante l'applicazione.
  /// Il chiamante (sync) deve includerli nel refresh delta: senza, la copia
  /// esiste nel DB ma non compare in lista né fa scattare l'avviso finché
  /// non avviene un refresh completo (review-02 P1-1).
  Future<List<String>> applyRemoteLWWBatchWithConflictCopyIds(
    List<NoteRow> remotes,
  ) => _applyRemoteLWWBatch(remotes);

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
  /// DATA-02: se una riga locale SPORCA e attiva perde contro una remota più
  /// recente con titolo/contenuto diversi (incluso un tombstone remoto), la
  /// versione locale non sparisce in silenzio. ATTENZIONE all'ordine nel
  /// chiamante: «sporca» include la riga appena pushata e scartata dal
  /// server in LWW, quindi la sync deve applicare la risposta PRIMA di
  /// `markSynced` sulle note, altrimenti il flag è già azzerato e la copia
  /// non nasce (review-02 P1-1). Prima di applicare il remoto, nella stessa
  /// transazione, la versione locale viene salvata come copia di conflitto
  /// con un
  /// nuovo UUID, titolo + " (conflitto <data locale>)", stessa cartella e
  /// `dirty = 1`, così verrà sincronizzata come nota ordinaria. La copia è
  /// idempotente: titolo deterministico (derivato dalla data della versione
  /// locale) + contenuto + cartella vengono cercati prima di inserirla, così
  /// un retry della stessa pull non ne crea una seconda. Se cambia solo un
  /// metadato (pin/preferito/cartella/ordine) non si crea alcuna copia: il
  /// contenuto non è a rischio e una copia sarebbe solo rumore.
  /// TODO(l10n): il suffisso "conflitto" è per ora una stringa fissa nel DAO
  /// (nessuna chiave ARB dedicata); va localizzato quando esisterà una chiave.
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
    await _applyRemoteLWWBatch(remotes);
  }

  Future<List<String>> _applyRemoteLWWBatch(List<NoteRow> remotes) async {
    if (remotes.isEmpty) return const [];
    final conflictCopyIds = <String>[];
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

      // DATA-02: individua le righe locali sporche che PERDONO contro un
      // remoto più recente e per quelle (poche, per costruzione) carica la
      // riga intera: serve il contenuto per la copia di conflitto. Le altre
      // righe continuano a costare solo i metadati letti sopra.
      final losingIds = <String>{
        for (final remote in remotes)
          if (local[remote.id] case final existing?)
            if (existing.dirty && remote.updatedAt > existing.updatedAt)
              remote.id,
      };
      final losingRows = <String, NoteRow>{};
      for (final ids in chunked(losingIds.toList())) {
        final rows = await txn.query(
          'notes',
          where: 'id IN (${sqlPlaceholders(ids.length)})',
          whereArgs: ids,
        );
        for (final row in rows) {
          final parsed = NoteRow.fromMap(row);
          losingRows[parsed.id] = parsed;
        }
      }
      // Firme delle copie già create in questo batch: lo stesso id può
      // comparire più volte nella risposta e la copia va creata una volta.
      final conflictCopyIdBySignature = <String, String>{};

      final batch = txn.batch();
      for (final remote in remotes) {
        final existing = local[remote.id];
        if (existing != null &&
            existing.dirty &&
            remote.updatedAt <= existing.updatedAt) {
          continue; // modifica locale non ancora inviata: resta anche a pari data
        }
        if (existing != null && existing.dirty) {
          // La versione locale sporca perde: preservala come copia di
          // conflitto prima che il batch la sovrascriva.
          final localRow = losingRows[remote.id];
          if (localRow != null &&
              !localRow.isDeleted &&
              (remote.isDeleted ||
                  localRow.title != remote.title ||
                  localRow.content != remote.content)) {
            final copyTitle =
                '${localRow.title} (conflitto ${_conflictDate(localRow.updatedAt)})';
            final signature =
                '$copyTitle\u0000${localRow.content}\u0000${localRow.folderId}';
            if (!conflictCopyIdBySignature.containsKey(signature)) {
              // Idempotenza tra retry: se una copia identica esiste già
              // (pull ripetuta, batch riapplicato), non duplicarla, ma
              // restituirne comunque l'id: potrebbe non essere ancora
              // visibile nello stato in memoria del chiamante.
              final already = await txn.rawQuery(
                'SELECT id FROM notes WHERE deleted_at IS NULL '
                'AND title = ? AND content = ? '
                'AND folder_id IS ? LIMIT 1',
                [copyTitle, localRow.content, localRow.folderId],
              );
              if (already.isNotEmpty) {
                final existingId = already.first['id'] as String;
                conflictCopyIdBySignature[signature] = existingId;
                conflictCopyIds.add(existingId);
              } else {
                final now = _nowMillis();
                final copyId = _conflictIdGenerator();
                conflictCopyIdBySignature[signature] = copyId;
                conflictCopyIds.add(copyId);
                batch.insert(
                  'notes',
                  _withFingerprint({
                    'id': copyId,
                    'title': copyTitle,
                    'content': localRow.content,
                    'folder_id': localRow.folderId,
                    'is_favorite': localRow.isFavorite ? 1 : 0,
                    'is_pinned': localRow.isPinned ? 1 : 0,
                    'order_index': localRow.orderIndex,
                    'created_at': localRow.createdAt,
                    // Mai anteriore alla versione preservata: l'ordinamento per
                    // ultima modifica non deve nasconderla in fondo alla lista.
                    'updated_at': now > localRow.updatedAt
                        ? now
                        : localRow.updatedAt,
                    'deleted_at': null,
                    'dirty': 1,
                  }, localRow.content),
                  conflictAlgorithm: ConflictAlgorithm.abort,
                );
              }
            }
          }
        }
        // La creazione non può essere posteriore a una modifica conosciuta:
        // se il remoto manca del campo (server vecchio) o ha una data
        // incoerente, si usa updated_at come stima migliore.
        final createdAt = _normalizeCreatedAt(
          remote.createdAt,
          remote.updatedAt,
        );
        batch.insert(
          'notes',
          _withFingerprint({
            ...remote.toMap(),
            'created_at': createdAt,
            'dirty': 0,
          }, remote.content),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        local[remote.id] = (
          createdAt: createdAt,
          updatedAt: remote.updatedAt,
          dirty: false,
        );
      }
      await batch.commit(noResult: true);
    });
    return conflictCopyIds;
  }

  /// Scrive più righe in un'unica transazione (usato da
  /// `NotesNotifier.reorderNotes` e dall'importazione in blocco): un solo
  /// batch atomico invece di N scritture sequenziali separate, una per nota.
  Future<void> upsertBatch(List<NoteRow> rows) async {
    if (rows.isEmpty) return;
    final db = await _db;
    final batch = db.batch();
    for (final row in rows) {
      batch.insert(
        'notes',
        _withFingerprint({...row.toMap(), 'dirty': 1}, row.content),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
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
  Future<void> markSynced(
    Iterable<NoteRow> pushed, {
    DatabaseExecutor? executor,
  }) async {
    final sent = {for (final row in pushed) row.id: row};
    if (sent.isEmpty) return;
    Future<void> run(DatabaseExecutor txn) async {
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
    }

    if (executor != null) {
      await run(executor);
    } else {
      final db = await _db;
      await db.transaction(run);
    }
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
      // Impronta ricalcolata dal contenuto (non copiata dalla riga vecchia:
      // se era assente o stantia, la riga nuova nasce già corretta).
      final map = _withFingerprint({
        ...rows.first,
        'id': newId,
        'dirty': 1,
      }, rows.first['content'] as String);
      // DATA-21: abort, non replace — se il nuovo id esistesse già, la
      // transazione si annulla invece di sovrascrivere in silenzio quella
      // riga (e la vecchia resta intatta per un retry).
      await txn.insert(
        'notes',
        map,
        conflictAlgorithm: ConflictAlgorithm.abort,
      );
      await txn.delete('notes', where: 'id = ?', whereArgs: [oldId]);
    });
  }

  static const String _metaColumns =
      'id, title, folder_id, is_favorite, is_pinned, order_index, '
      'created_at, updated_at, deleted_at, dirty, '
      '$noteContentHashColumn, $noteContentBytesColumn';

  /// Metadati di TUTTE le righe (tombstone inclusi) senza caricare alcun
  /// contenuto: è la query del manifest di sync. Chi trova
  /// [NoteMetaRow.fingerprint] null deve trattare la nota come da
  /// controllare e caricarne il contenuto con [getContentsByIds].
  Future<List<NoteMetaRow>> getAllMetaIncludingDeleted() async {
    final db = await _db;
    final rows = await db.rawQuery('SELECT $_metaColumns FROM notes');
    return rows.map(NoteMetaRow.fromMap).toList();
  }

  /// Come [getAllMetaIncludingDeleted], per un insieme di id (a blocchi).
  /// Gli id inesistenti sono semplicemente assenti dal risultato.
  Future<List<NoteMetaRow>> getMetaByIds(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return const [];
    final db = await _db;
    final result = <NoteMetaRow>[];
    for (final chunk in chunked(list)) {
      final rows = await db.rawQuery(
        'SELECT $_metaColumns FROM notes '
        'WHERE id IN (${sqlPlaceholders(chunk.length)})',
        chunk,
      );
      result.addAll(rows.map(NoteMetaRow.fromMap));
    }
    return result;
  }

  /// Contenuti per un insieme di id (a blocchi): id -> contenuto.
  /// Gli id inesistenti sono assenti dalla mappa; una nota vuota è
  /// presente con valore ''.
  Future<Map<String, String>> getContentsByIds(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return const {};
    final db = await _db;
    final result = <String, String>{};
    for (final chunk in chunked(list)) {
      final rows = await db.rawQuery(
        'SELECT id, content FROM notes '
        'WHERE id IN (${sqlPlaceholders(chunk.length)})',
        chunk,
      );
      for (final row in rows) {
        result[row['id'] as String] = row['content'] as String;
      }
    }
    return result;
  }

  /// Write-back/riparazione protetta dell'impronta: la ricalcola da
  /// [expectedContent] e la persiste SOLO se il contenuto salvato è
  /// ancora esattamente quello (`WHERE id = ? AND content = ?`), così una
  /// modifica intervenuta tra lettura e scrittura non viene mai coperta
  /// da un'impronta del contenuto precedente. Tocca esclusivamente le due
  /// colonne dell'impronta: mai `dirty`, `updated_at` né `content`,
  /// quindi non genera traffico di sync. Restituisce true se la riga è
  /// stata aggiornata, false se id assente o contenuto cambiato (il
  /// chiamante la ricontrollerà al giro successivo).
  Future<bool> repairFingerprintIfContentUnchanged(
    String id,
    String expectedContent, {

    /// Impronta già calcolata dal chiamante su [expectedContent]
    /// (verificatore/preload): evita il secondo hash dello stesso
    /// contenuto. Assente: ricalcolo come sempre.
    NoteContentFingerprint? fingerprint,
  }) async {
    final db = await _db;
    final fp = fingerprint ?? computeNoteContentFingerprint(expectedContent);
    final updated = await db.rawUpdate(
      'UPDATE notes SET $noteContentHashColumn = ?, '
      '$noteContentBytesColumn = ? WHERE id = ? AND content = ?',
      [fp.hash, fp.bytes, id, expectedContent],
    );
    return updated > 0;
  }

  /// Riparazione protetta in batch di [repairFingerprintIfContentUnchanged]:
  /// una sola transazione e un solo batch di UPDATE, ciascuno con la
  /// stessa guardia `WHERE id = ? AND content = ?` e l'impronta già
  /// calcolata dal chiamante sul contenuto atteso (niente secondo
  /// hash, niente N round-trip al primo giro con impronte NULL).
  /// Restituisce quante righe sono state davvero riparate.
  Future<int> repairFingerprintsBatch(
    List<({String id, String content, NoteContentFingerprint fingerprint})>
    repairs, {

    /// True quando la riparazione nasce da un mismatch scoperto in
    /// sync (contenuto vero diverso dall'impronta snapshot): la riga
    /// è una divergenza locale non sincronizzata e va marcata
    /// `dirty = 1`, altrimenti un giro no-op successivo la
    /// ignorerebbe per sempre. Il verificatore di manutenzione non
    /// lo usa mai: lì la sola impronta si ripara, senza traffico.
    bool markDirty = false,
  }) async {
    if (repairs.isEmpty) return 0;
    final db = await _db;
    var repaired = 0;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final repair in repairs) {
        batch.rawUpdate(
          'UPDATE notes SET $noteContentHashColumn = ?, '
          '$noteContentBytesColumn = ?'
          '${markDirty ? ', dirty = 1' : ''} '
          'WHERE id = ? AND content = ?',
          [
            repair.fingerprint.hash,
            repair.fingerprint.bytes,
            repair.id,
            repair.content,
          ],
        );
      }
      final results = await batch.commit();
      repaired = results.whereType<int>().fold(0, (sum, n) => sum + n);
    });
    return repaired;
  }

  /// Chunk keyset per il verificatore in background: righe (tombstone
  /// inclusi) con `id > afterId`, `ORDER BY id`, limitato per
  /// conteggio ([limit]) E per byte di contenuto ([maxBytes], byte
  /// UTF-8): la prima riga entra sempre (progresso garantito anche
  /// con una nota enorme), le successive finché il cumulativo prima
  /// della riga resta sotto budget. Prima si leggono solo id e
  /// lunghezze, poi i contenuti delle sole righe selezionate: un
  /// blocco fermato dal tetto di tempo non ricarica a ogni tick la
  /// coda intera del chunk. [hasMore] dice se restano righe oltre
  /// il chunk (taglio per byte/conteggio o righe sparite tra le due
  /// query): passata completa solo con `hasMore` falso e chunk
  /// processato per intero.
  Future<({List<NoteHashCheckRow> rows, bool hasMore})> noteHashCheckChunk({
    String? afterId,
    int limit = 200,
    int maxBytes = 512 * 1024,
  }) async {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'deve essere positivo');
    }
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'deve essere positivo');
    }
    final db = await _db;
    final candidates = await db.rawQuery(
      'SELECT id, LENGTH(CAST(content AS BLOB)) AS len FROM notes '
      '${afterId == null ? '' : 'WHERE id > ? '}ORDER BY id LIMIT ?',
      [?afterId, limit],
    );
    final selectedIds = <String>[];
    var cumulativeBytes = 0;
    for (final candidate in candidates) {
      if (selectedIds.isNotEmpty && cumulativeBytes >= maxBytes) break;
      selectedIds.add(candidate['id'] as String);
      cumulativeBytes += (candidate['len'] as num).toInt();
    }
    if (selectedIds.isEmpty) {
      return (rows: const <NoteHashCheckRow>[], hasMore: false);
    }
    final rows = await db.rawQuery(
      'SELECT id, content, $noteContentHashColumn, '
      '$noteContentBytesColumn FROM notes '
      'WHERE id IN (${sqlPlaceholders(selectedIds.length)}) ORDER BY id',
      selectedIds,
    );
    return (
      rows: [
        for (final row in rows)
          NoteHashCheckRow(
            id: row['id'] as String,
            content: row['content'] as String,
            storedHash: row[noteContentHashColumn] is String
                ? row[noteContentHashColumn] as String
                : null,
            storedBytes: row[noteContentBytesColumn] is int
                ? row[noteContentBytesColumn] as int
                : null,
          ),
      ],
      hasMore:
          selectedIds.length < candidates.length ||
          candidates.length >= limit ||
          rows.length < selectedIds.length,
    );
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
