import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../utils/perf_marks.dart';
import '../utils/platform_utils.dart';
import 'note_content_hash.dart';

/// Punto di accesso unico al database locale SQLite: la SINGOLA fonte di
/// verità che la UI legge tramite i provider Riverpod (mai direttamente).
///
/// SCHEMA — interamente ID-based, coerente 1:1 con lo schema del server
/// (vedi backend `internal/db/db.go`): nessuna colonna rappresenta un
/// percorso testuale, e il contenuto Markdown vive nella colonna `content`
/// della tabella `notes` (non più su file separati).
///
///   folders(id TEXT PK, name, parent_id NULLABLE, is_expanded (solo UI,
///           MAI inviato al server), order_index (persistito localmente,
///           sincronizzato solo nel blob OrderingPush se abilitato),
///           updated_at, deleted_at NULLABLE)
///   notes(id TEXT PK, title, content, folder_id NULLABLE, is_favorite,
///         is_pinned, order_index, created_at (metadato sincronizzato),
///         updated_at, deleted_at NULLABLE, content_hash NULLABLE,
///         content_bytes NULLABLE — impronta del solo contenuto, vedi
///         note_content_hash.dart; NULL = non ancora calcolata)
///
/// `deleted_at` NULL = riga attiva; valorizzato = tombstone (soft delete),
/// propagato dalla sync e infine rimosso fisicamente da [purgeSyncedTombstone]
/// una volta che la sync ha confermato che il server lo ha ricevuto.
class AppDatabase {
  AppDatabase._();

  /// Versione dello schema locale. OGNI modifica allo schema richiede di
  /// incrementarla e di aggiungere il relativo blocco in `_onUpgrade`
  /// (sqflite chiama `onUpgrade` solo se la versione salvata è minore).
  ///   1 -> schema iniziale
  ///   2 -> colonna `dirty` su folders/notes (selezione del push indipendente
  ///        dall'orologio del client, vedi NotesDao.upsert)
  ///   3 -> indici PARZIALI sui tombstone (`deleted_at IS NOT NULL`) di
  ///        folders/notes. La purge dei tombstone confermati gira dopo OGNI
  ///        sync e, essendo `dirty = 0` vero per quasi tutte le righe,
  ///        l'unico indice disponibile non la aiutava: scansionava l'intera
  ///        tabella note (contenuto incluso). L'indice parziale contiene solo
  ///        le righe cancellate (poche), quindi non costa spazio né scritture
  ///        sulle note attive.
  ///   4 -> colonna `order_index` su folders: ordine manuale tra fratelli.
  ///        Non entra nel DTO della riga FolderChangeDto né nel dirty push;
  ///        viene sincronizzato separatamente nel blob OrderingPush se
  ///        `syncOrdering` è attivo. `is_expanded` resta solo locale.
  ///   5 -> tabella `attachments` (allegati PDF/immagini come entità separata
  ///        dalle note: metadati + `upload_state`; i byte vivono nello store
  ///        su file system, mai nel database). Additiva e idempotente.
  ///   6 -> colonne `content_hash`/`content_bytes` su `notes`: impronta
  ///        persistita del contenuto (contratto in note_content_hash.dart).
  ///        Solo colonne nullable, NESSUN backfill in migrazione: le note
  ///        esistenti restano NULL (= impronta sconosciuta, mai "uguale") e
  ///        vengono riempite fuori dall'avvio, così l'upgrade non hasha
  ///        l'intera libreria e non blocca mai il primo avvio.
  static const int _schemaVersion = 6;
  static final AppDatabase instance = AppDatabase._();

  Database? _db;

  /// Solo per i test: se valorizzato, il database viene aperto a QUESTO
  /// percorso invece di interrogare `path_provider` (che richiede un
  /// platform channel non disponibile nell'ambiente `flutter test` puro,
  /// a differenza di `sqflite_common_ffi`, che invece funziona lì senza
  /// bisogno di alcun device/emulatore). Vedi test/widget_test.dart.
  @visibleForTesting
  static String? debugDatabasePathOverride;

  static bool _factoryInitialized = false;

  /// Inizializza una sola volta il [DatabaseFactory] corretto per la
  /// piattaforma corrente. Su Android/iOS il plugin `sqflite` usa il proprio
  /// engine nativo automaticamente; su desktop (Linux/Windows/macOS) serve
  /// invece esplicitamente `sqflite_common_ffi`, che usa sqlite3 nativo via
  /// FFI. È chiamato da [_open], quindi nessun chiamante deve ricordarsi di
  /// farlo prima di usare [db]; resta pubblico per i test.
  static void ensureFactoryInitialized() {
    if (_factoryInitialized) return;
    if (isDesktopPlatform) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    // Android/iOS: il databaseFactory di default del plugin sqflite va già bene.
    _factoryInitialized = true;
  }

  /// Apertura in corso, condivisa tra i chiamanti: `folderProvider`,
  /// `notesProvider` e `syncProvider` leggono `db` quasi simultaneamente al
  /// primo avvio. Memorizzare il FUTURE (e non solo il risultato) garantisce
  /// che [_open] venga eseguita UNA sola volta anche con chiamanti
  /// concorrenti, invece di lanciare più `openDatabase` in parallelo sullo
  /// stesso file (con PRAGMA/onCreate/onUpgrade ripetuti).
  Future<Database>? _opening;

  Future<Database> get db {
    final open = _db;
    if (open != null) return Future<Database>.value(open);
    return _opening ??= _openOnce();
  }

  /// Avvia l'apertura del database e NON propaga mai l'errore.
  ///
  /// PERCHÉ: `main()` lo chiama prima di `runApp`, senza attenderlo, così
  /// l'apertura (cartella dati + `openDatabase` + 4 PRAGMA, ognuno un viaggio
  /// su platform channel) si sovrappone alla lettura delle SharedPreferences e
  /// al primo frame invece di partire solo al primo build dei provider. Il
  /// lavoro è identico (stesse `onCreate`/`onUpgrade`), solo anticipato; non
  /// scrive nulla di suo.
  ///
  /// Se l'apertura fallisce qui, l'errore non va perso né diventare
  /// un'eccezione non gestita all'avvio: [_openOnce] azzera `_opening`, quindi
  /// il primo chiamante vero di [db] riprova da capo e vede il SUO errore.
  Future<void> warmUp() async {
    try {
      await db;
    } catch (e) {
      // Vedi sopra: il chiamante successivo di `db` riprova e lo riceve. Qui
      // basta una traccia per chi guarda il log all'avvio.
      debugPrint(
        'AppDatabase.warmUp: apertura anticipata fallita ($e); riproverà il primo chiamante di db.',
      );
    }
  }

  Future<Database> _openOnce() async {
    try {
      final database = await PerfMarks.timeAsync('db.open', _open);
      _db = database;
      return database;
    } finally {
      // Anche in caso di errore: il chiamante successivo riprova da capo.
      _opening = null;
    }
  }

  Future<Database> _open() async {
    ensureFactoryInitialized();
    final path =
        debugDatabasePathOverride ??
        p.join((await getApplicationSupportDirectory()).path, 'scripta.db');

    return openDatabase(
      path,
      version: _schemaVersion,
      onConfigure: (db) async {
        // Integrità referenziale non necessaria lato client (nessuna FK
        // dichiarata nello schema locale), ma WAL migliora sensibilmente la
        // reattività della UI durante scritture frequenti (autosave a ogni
        // battitura, con debounce, mentre l'utente continua a leggere/
        // scorrere altre note).
        //
        // IMPORTANTE: "PRAGMA journal_mode = WAL" restituisce una riga con
        // il nome del journal mode effettivamente impostato. Su Android il
        // plugin sqflite instrada `execute()` verso
        // SQLiteDatabase.execSQL(), che accetta SOLO statement che non
        // producono un result set: per un PRAGMA che ne produce uno va
        // usato `rawQuery` (o `rawUpdate`), altrimenti si ottiene
        // "Queries can be performed using SQLiteDatabase query or
        // rawQuery methods only." e l'apertura del database fallisce ad
        // ogni avvio, portando con sé anche note/cartelle non salvate e
        // sync mai avviata.
        await db.rawQuery('PRAGMA journal_mode = WAL');
        // "PRAGMA foreign_keys = ON" non restituisce righe: execute() va bene.
        await db.execute('PRAGMA foreign_keys = ON');
        // Con WAL, `synchronous = NORMAL` è sicuro contro la corruzione (al
        // più si perde l'ultima transazione in caso di blackout, mai per un
        // semplice crash/kill dell'app) e riduce gli fsync a ogni commit:
        // l'autosave con debounce pesa meno sull'I/O. Come per journal_mode
        // si usa `rawQuery`, perché `execute()` su Android rifiuta gli
        // statement che possono produrre un result set.
        await db.rawQuery('PRAGMA synchronous = NORMAL');
        // Attende fino a 5 s invece di fallire subito con SQLITE_BUSY se
        // un'altra istanza dell'app (possibile su desktop) tiene per un
        // istante il lock di scrittura sullo stesso file.
        await db.rawQuery('PRAGMA busy_timeout = 5000');
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE folders (
            id          TEXT PRIMARY KEY,
            name        TEXT NOT NULL,
            parent_id   TEXT,
            is_expanded INTEGER NOT NULL DEFAULT 1,
            order_index INTEGER NOT NULL DEFAULT 0,
            updated_at  INTEGER NOT NULL,
            deleted_at  INTEGER,
            dirty       INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_folders_parent ON folders(parent_id)',
        );
        await db.execute(
          'CREATE INDEX idx_folders_updated ON folders(updated_at)',
        );

        await db.execute('''
          CREATE TABLE notes (
            id          TEXT PRIMARY KEY,
            title       TEXT NOT NULL DEFAULT '',
            content     TEXT NOT NULL DEFAULT '',
            folder_id   TEXT,
            is_favorite INTEGER NOT NULL DEFAULT 0,
            is_pinned   INTEGER NOT NULL DEFAULT 0,
            order_index INTEGER NOT NULL DEFAULT 0,
            created_at  INTEGER NOT NULL,
            updated_at  INTEGER NOT NULL,
            deleted_at  INTEGER,
            dirty       INTEGER NOT NULL DEFAULT 1,
            $noteContentHashColumn  TEXT,
            $noteContentBytesColumn INTEGER
          )
        ''');
        await db.execute('CREATE INDEX idx_notes_folder ON notes(folder_id)');
        await db.execute('CREATE INDEX idx_notes_updated ON notes(updated_at)');
        await db.execute('CREATE INDEX idx_notes_dirty ON notes(dirty)');
        await db.execute('CREATE INDEX idx_folders_dirty ON folders(dirty)');
        await _createTombstoneIndexes(db);
        await _createAttachmentsTable(db);

        // Coppia chiave/valore per lo stato della sync (cursore
        // last_synced_at, ecc.). Le preferenze utente "generiche" restano su
        // SharedPreferences (settings_provider.dart, non toccato da questo
        // refactor): questa tabella è dedicata al solo stato di sync, che è
        // intrinsecamente parte del layer dati/sync.
        await db.execute('''
          CREATE TABLE sync_meta (
            key   TEXT PRIMARY KEY,
            value TEXT NOT NULL
          )
        ''');
        // Marcatore di "libreria creata da questa versione": permette al
        // login di adottare note scritte offline prima del primo accesso su
        // un'installazione nuova, senza adottare una libreria legacy che non
        // ha alcuna identità account (vedi SyncNotifier.login).
        await db.insert('sync_meta', {'key': 'local_library_v1', 'value': '1'});
      },
      onUpgrade: _onUpgrade,
      // Fail-closed sul downgrade: senza callback sqflite aprirebbe un DB
      // creato da una versione più nuova e riscriverebbe `user_version`
      // verso il basso, facendo poi rigiocare le migrazioni al ritorno.
      // Questo callback lancia dentro la transazione di apertura, quindi
      // dati e versione salvata restano intatti per un'app abbastanza nuova.
      onDowngrade: onDatabaseVersionChangeError,
    );
  }

  /// Migrazioni incrementali: ogni blocco `if (oldVersion < N)` porta lo
  /// schema dalla versione N-1 alla N, in ordine, dentro la transazione di
  /// upgrade di sqflite (se un blocco lancia, l'upgrade viene annullato).
  static Future<void> _onUpgrade(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      await db.execute(
        'ALTER TABLE folders ADD COLUMN dirty INTEGER NOT NULL DEFAULT 1',
      );
      await db.execute(
        'ALTER TABLE notes ADD COLUMN dirty INTEGER NOT NULL DEFAULT 1',
      );

      // Stessa semantica della versione precedente: era "da inviare" ciò che
      // aveva updated_at > cursore. Le righe più vecchie del cursore sono già
      // sul server: pulite. Nessun re-upload di massa.
      final cursorRows = await db.query(
        'sync_meta',
        where: 'key = ?',
        whereArgs: ['last_synced_at'],
        limit: 1,
      );
      final cursor = cursorRows.isEmpty
          ? 0
          : (int.tryParse(cursorRows.first['value'] as String) ?? 0);
      await db.rawUpdate(
        'UPDATE folders SET dirty = CASE WHEN updated_at > ? THEN 1 ELSE 0 END',
        [cursor],
      );
      await db.rawUpdate(
        'UPDATE notes SET dirty = CASE WHEN updated_at > ? THEN 1 ELSE 0 END',
        [cursor],
      );

      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_notes_dirty ON notes(dirty)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_folders_dirty ON folders(dirty)',
      );
    }

    if (oldVersion < 3) {
      await _createTombstoneIndexes(db);
    }

    if (oldVersion < 4) {
      await db.execute(
        'ALTER TABLE folders ADD COLUMN order_index INTEGER NOT NULL DEFAULT 0',
      );
    }

    if (oldVersion < 5) {
      await _createAttachmentsTable(db);
    }

    if (oldVersion < 6) {
      // Solo colonne nullable, senza DEFAULT e senza backfill: ogni nota
      // esistente (tombstone inclusi) resta con impronta NULL, che per il
      // contratto significa "sconosciuta: ricalcola e controlla", mai
      // "uguale, saltala". Hashare qui l'intera libreria bloccherebbe
      // l'avvio sulle librerie grandi; il riempimento avviene fuori dalla
      // migrazione. Nessuna riga viene toccata: dirty/updated_at/content
      // restano esattamente com'erano.
      await db.execute(
        'ALTER TABLE notes ADD COLUMN $noteContentHashColumn TEXT',
      );
      await db.execute(
        'ALTER TABLE notes ADD COLUMN $noteContentBytesColumn INTEGER',
      );
    }
  }

  /// Tabella degli allegati (versione 5). Stesse convenzioni di `notes`:
  /// timestamp in millisecondi, booleani 0/1, nessuna FOREIGN KEY (`notes`
  /// non ne dichiara), `dirty` per la selezione del push. `upload_state`:
  /// 0 = blob sul server, 1 = da caricare, 2 = rifiutato in modo permanente.
  /// `IF NOT EXISTS` rende la funzione idempotente (creazione e migrazione
  /// condividono lo stesso codice).
  static Future<void> _createAttachmentsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS attachments (
        id           TEXT PRIMARY KEY,
        name         TEXT NOT NULL,
        folder_id    TEXT,
        kind         TEXT NOT NULL,
        mime         TEXT NOT NULL,
        size_bytes   INTEGER NOT NULL,
        sha256       TEXT NOT NULL,
        is_favorite  INTEGER NOT NULL DEFAULT 0,
        is_pinned    INTEGER NOT NULL DEFAULT 0,
        created_at   INTEGER NOT NULL,
        updated_at   INTEGER NOT NULL,
        deleted_at   INTEGER,
        dirty        INTEGER NOT NULL DEFAULT 1,
        upload_state INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_attachments_folder ON attachments(folder_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_attachments_dirty ON attachments(dirty)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_attachments_sha ON attachments(sha256)',
    );
  }

  /// Indici parziali per `purgeCleanTombstones`
  /// (`WHERE deleted_at IS NOT NULL AND dirty = 0`): il planner di SQLite può
  /// usarli perché la condizione dell'indice compare tra i termini AND della
  /// query. `IF NOT EXISTS` rende la funzione idempotente (creazione e
  /// migrazione condividono lo stesso codice).
  static Future<void> _createTombstoneIndexes(Database db) async {
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_notes_tombstones ON notes(id) WHERE deleted_at IS NOT NULL',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_folders_tombstones ON folders(id) WHERE deleted_at IS NOT NULL',
    );
  }

  /// Chiude la connessione (usato solo nei test, per garantire isolamento
  /// tra un test e l'altro).
  Future<void> close() async {
    // Un'apertura ancora in volo scriverebbe `_db` DOPO questa chiusura,
    // lasciando una connessione orfana: la si attende prima.
    final pending = _opening;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {
        // L'apertura è fallita: non c'è nulla da chiudere.
      }
    }
    final d = _db;
    _db = null;
    await d?.close();
  }
}
