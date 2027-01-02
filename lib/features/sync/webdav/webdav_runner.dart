import 'dart:async';
import 'dart:convert';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import 'package:uuid/uuid.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/attachments_dao.dart';
import '../../../core/database/folders_dao.dart';
import '../../../core/database/note_content_hash.dart';
import '../../../core/database/notes_dao.dart';
import '../../../core/database/sync_meta_dao.dart';
import '../../../core/services/secure_storage_service.dart'
    show StoredWebDavCredentials;
import '../../../features/attachments/services/attachment_store.dart';
import 'webdav_attachment_adapter.dart';
import 'webdav_client.dart';
import 'webdav_errors.dart';
import 'webdav_manifest.dart';
import 'webdav_mapping.dart';
import 'webdav_merge.dart';
import 'webdav_state_store.dart';

/// Hook del provider verso il runner: conferme, ordering e orologio.
/// Il runner non conosce Riverpod né la UI; i test a due dispositivi lo
/// guidano direttamente con hook minimi.
class WebDavRoundHooks {
  const WebDavRoundHooks({
    this.confirmMassDeletion,
    this.exportOrdering,
    this.applyOrdering,
    this.syncOrdering = true,
    this.deviceId = '',
    this.nowMillis,
    this.faultHook,
    this.isCurrent,
    this.onAttachmentProgress,
  });

  /// Guardia massa: null = nessuna conferma necessaria (il provider
  /// decide anche sulla finestra cumulativa), true/false = decisione.
  /// False blocca il giro senza applicare nulla.
  final Future<bool?> Function(WebDavMassDeletionGuard guard)?
  confirmMassDeletion;

  final Future<Map<String, dynamic>> Function()? exportOrdering;
  final Future<bool> Function(Map<String, dynamic> data)? applyOrdering;
  final bool syncOrdering;

  /// ID dispositivo ruotabile per l'ordering (solo lì, §8).
  final String deviceId;

  final int Function()? nowMillis;

  /// Iniezione interruzioni per i test: chiamato ai passi chiave
  /// (`afterDownloads`, `afterApply`, `afterUploads`,
  /// `beforeManifestWrite`, `afterManifestWrite`, `afterDeletions`).
  /// Lanciare simula un crash: il giro successivo deve riparare.
  final FutureOr<void> Function(String step)? faultHook;

  /// False quando la sessione/identità che ha avviato il giro non è più
  /// quella attiva (disconnessione, login, cambio trasporto durante il
  /// giro): il runner si ferma prima di applicare/scrivere altro, così
  /// un giro vecchio non contamina la nuova identità. Null = sempre
  /// corrente (test diretti sul runner).
  final bool Function()? isCurrent;

  final void Function(String attachmentId, int done, int total)?
  onAttachmentProgress;

  int get now =>
      nowMillis?.call() ?? DateTime.now().toUtc().millisecondsSinceEpoch;
}

class WebDavRoundResult {
  const WebDavRoundResult({
    required this.uploaded,
    required this.downloaded,
    required this.applied,
    required this.conflictCopyIds,
    required this.pendingAttachmentIds,
    required this.blockedNoteIds,
    required this.blockedAttachmentIds,
    required this.warnings,
    required this.guard,
    required this.noOp,
    required this.manifestGeneration,
    required this.quotaKnown,
    required this.quotaUsedBytes,
    required this.quotaAvailableBytes,
    required this.quotaExceeded,
    required this.orphanFilesReported,
  });

  final int uploaded;
  final int downloaded;
  final int applied;
  final List<String> conflictCopyIds;
  final List<String> pendingAttachmentIds;
  final List<String> blockedNoteIds;
  final List<String> blockedAttachmentIds;
  final List<WebDavWarning> warnings;
  final WebDavMassDeletionGuard guard;
  final bool noOp;
  final int manifestGeneration;
  final bool quotaKnown;
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;

  /// Un upload allegato è stato rimandato per quota (507 o preflight):
  /// successo parziale, note e manifest sono comunque andati avanti.
  final bool quotaExceeded;
  final int orphanFilesReported;
}

/// Giro cancellazione di massa bloccato in attesa di conferma: il
/// provider lo traduce nel pattern FullResync esistente.
/// Giro interrotto perché l'identità attiva è cambiata durante il giro
/// (switch/disconnessione): niente retry automatico, niente stato UI
/// toccato dal giro vecchio.
class WebDavRoundCancelled implements Exception {
  const WebDavRoundCancelled();
  @override
  String toString() => 'WebDavRoundCancelled';
}

class WebDavMassDeletionBlocked implements Exception {
  const WebDavMassDeletionBlocked(this.guard);
  final WebDavMassDeletionGuard guard;
  @override
  String toString() => 'WebDavMassDeletionBlocked(${guard.totalToDelete})';
}

typedef _NoteVerifyOutcome = ({
  bool blocked,
  String? content,
  String? hash,
  int? size,
  bool hadBom,
  MapEntry<String, WebDavRemoteFile>? pending,
});

typedef _NoteDownloadOutcome = ({
  int count,
  bool blocked,
  ({String hash, int size, String content, bool hadBom})? mismatch,
  String? content,
  bool conflict,
  MapEntry<String, WebDavRemoteFile>? pending,

  /// Hash/dimensione già verificati sui byte scaricati: seminano la
  /// memoizzazione così il testo decodificato non si ri-hasha
  /// (mai con BOM iniziale: vedi _seedFingerprint).
  String? hash,
  int? size,
  bool hadBom,
});

/// Snapshot locale di un giro.
///
/// Percorso normale ([metaPath] true): solo metadati + impronta
/// salvata per nota, nessun contenuto caricato in partenza; il
/// planner riceve hash/byte salvati e `dto.content` vuoto. Il
/// contenuto si carica pigro ([contentCache]) solo per le note che
/// il piano deve caricare/applicare/preservare/marcare pulite, e
/// solo se la sua impronta ricalcolata coincide con quella dello
/// snapshot: se la nota è cambiata durante il giro finisce in
/// [changedNoteIds] e non viene mai sovrascritta né marcata pulita
/// con byte non suoi (upload pianificato su contenuto cambiato =
/// giro abortito ripianificabile, mai byte sbagliati sul server).
///
/// Fallback per-giro ([metaPath] false, errore Exception/Error
/// della query metadati o dei contenuti fallback per-nota):
/// percorso storico intero, righe complete in [fullNotes] e
/// contenuti tutti in cache. Snapshot non atomico dichiarato in
/// `_loadLocal`, con le reti a valle che lo rendono innocuo.
class _LocalSnapshot {
  _LocalSnapshot({
    required this.folders,
    required this.attachments,
    required this.noteMeta,
    required this.fullNotes,
    required this.dirtyFolderIds,
    required this.dirtyNoteIds,
    required this.dirtyAttachmentIds,
    required this.blobPresent,
    required this.noteFingerprints,
    required this.descendants,
    required this.metaPath,
    required this.contentCache,
  }) : notesById = {for (final r in noteMeta) r.id: r},
       foldersById = {for (final r in folders) r.id: r},
       attachmentsById = {for (final r in attachments) r.id: r};

  final List<FolderRow> folders;
  final List<AttachmentRow> attachments;
  final List<NoteMetaRow> noteMeta;

  /// Righe complete: solo fallback per-giro, vuota nel percorso
  /// metadati.
  final List<NoteRow> fullNotes;
  final Set<String> dirtyFolderIds;
  final Set<String> dirtyNoteIds;
  final Set<String> dirtyAttachmentIds;
  final Set<String> blobPresent;
  final Map<String, NoteMetaRow> notesById;
  final Map<String, FolderRow> foldersById;
  final Map<String, AttachmentRow> attachmentsById;

  /// Impronta per nota dello snapshot: salvata ben formata, oppure
  /// ricalcolata dal contenuto nel fallback per-nota/per-giro.
  final Map<String, NoteContentFingerprint> noteFingerprints;
  final TombstoneDescendants descendants;
  final bool metaPath;

  /// Contenuti snapshot verificati contro l'impronta (fallback
  /// per-nota/per-giro e caricamenti pigri riusciti).
  final Map<String, String> contentCache;

  /// Note il cui contenuto corrente non è più quello snapshot al
  /// momento del caricamento pigro (modifica utente durante il giro
  /// o riga sparita): mai sovrascrivere, mai marcare pulite.
  final Set<String> changedNoteIds = {};

  /// Note il cui contenuto vero non coincide con l'impronta
  /// snapshot (impronta ben formata ma stantia): scoperte al preload
  /// o alla verifica in transazione dell'apply, riparate protette e
  /// marcate dirty. Per quelle con apply pianificato la base NON
  /// avanza a fine giro (vedi salvataggio stato): il giro dopo il
  /// planner confronta locale e remoto contro la base vecchia e
  /// vede la divergenza da entrambi i lati, cioè un conflitto vero
  /// con copia, invece di un upload locale che cancella l'edit
  /// remoto o di un no-op che ignora tutto.
  final Set<String> fingerprintMismatchIds = {};
}

class _ManifestFetch {
  WebDavManifest? manifest;
  String? etag;
  List<int>? rawBytes;
  String? rawHash;

  /// Hash/ETag del principale così com'è sul server (anche corrotto):
  /// la rilettura pre-scrittura e If-Match confrontano questo, mentre
  /// [rawHash] è la base logica (prev valido in caso di fallback).
  String? mainRawHash;
  String? mainEtag;
  bool recoveredFromPrev = false;
  bool mainUnreadable = false;
  bool absent = false;
  bool mainAbsent = false;
  bool notModified = false;
}

/// Esegue un giro WebDAV completo (design §6) per una identità.
///
/// Ordine rigido: discovery/stato -> manifest (prev fallback, guardie
/// anti-regressione/vault) -> PROPFIND esterni -> piano (verifica
/// esterna + ripianificazione, guardia massa) -> download con verifica
/// hash -> upload allegati con successo parziale (ri-piano escludendo i
/// pending) -> applicazione locale transazionale con upsert pulito ->
/// upload note (max 3 paralleli, atomici) -> rilettura manifest ->
/// prev ruotato -> manifest per ultimo -> cancellazioni post-manifest
/// -> fingerprint post-upload -> stato base + markClean/purge solo a
/// successo, solo su righe identiche a quelle pianificate.
///
/// Lo stato base si persiste SOLO a giro riuscito (non nella transazione
/// di applicazione): un crash tra applicazione e manifest lascia base
/// vecchia e manifest vecchio, e il giro dopo converge senza perdite
/// (copie di conflitto deduplicate per titolo+contenuto+cartella).
class WebDavSyncRunner {
  WebDavSyncRunner({
    required this.client,
    required this.credentials,
    required this.hooks,
    FoldersDao? foldersDao,
    NotesDao? notesDao,
    AttachmentsDao? attachmentsDao,
    SyncMetaDao? syncMetaDao,
    AttachmentStore? attachmentStore,
  }) : _foldersDao = foldersDao ?? FoldersDao(),
       _notesDao = notesDao ?? NotesDao(),
       _attachmentsDao = attachmentsDao ?? AttachmentsDao(),
       _syncMetaDao = syncMetaDao ?? SyncMetaDao(),
       _store = attachmentStore ?? AttachmentStore.defaultRoot();

  final WebDavClient client;
  final StoredWebDavCredentials credentials;
  final WebDavRoundHooks hooks;
  final FoldersDao _foldersDao;
  final NotesDao _notesDao;
  final AttachmentsDao _attachmentsDao;
  final SyncMetaDao _syncMetaDao;
  final AttachmentStore _store;
  final _uuid = const Uuid();

  /// Memoizzazione per-giro delle impronte, per identità della
  /// stringa: lo stesso oggetto contenuto (cache snapshot, download,
  /// copia di conflitto) viene hashata una sola volta nel giro anche
  /// se preload, scelta byte, apply e DAO lo ricontrollano. Le
  /// stringhe sono immutabili, quindi l'identità è una chiave
  /// esatta; la mappa vive quanto il runner (un giro) e si svuota a
  /// ogni [run]. I download verificati la seminano con l'hash già
  /// calcolato sui byte, senza ri-hashare il testo decodificato,
  /// salvo BOM iniziale (vedi [_seedFingerprint]).
  final Map<String, NoteContentFingerprint> _fingerprintMemo = Map.identity();

  NoteContentFingerprint _fingerprintOf(String content) =>
      _fingerprintMemo[content] ??= computeNoteContentFingerprint(content);

  String _hashOf(String content) => _fingerprintOf(content).hash;

  static bool _hasUtf8Bom(List<int> bytes) =>
      bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF;

  /// Semina l'impronta dai byte scaricati già hashate. Con BOM UTF-8
  /// iniziale NON si semina: [utf8.decode] lo rimuove, quindi hash e
  /// dimensione dei byte grezzi non sono l'impronta del [content]
  /// decodificato e persisterli la renderebbe stantia (contenuto
  /// senza BOM, impronta col BOM). Senza semina, [_fingerprintOf]
  /// ricalcola l'impronta vera del testo; hash/dimensione grezzi
  /// restano quelli verificati per planner e manifest, e i controlli
  /// di coerenza accettano l'equivalenza BOM
  /// ([_contentHashMatches]). La nota applicata resta dirty (vedi
  /// _applyPlan): al giro dopo la divergenza impronta
  /// locale/manifest carica il testo normalizzato senza BOM,
  /// invece di restare nascosta dal no-op a manifest invariato.
  void _seedFingerprint(
    String content,
    String hash,
    int bytes, {
    required bool hadBom,
  }) {
    if (hadBom) return;
    _fingerprintMemo[content] = NoteContentFingerprint(
      hash: hash,
      bytes: bytes,
    );
  }

  /// True se [expectedHash] è l'hash del [content] decodificato o
  /// dei suoi byte con BOM UTF-8 iniziale (file esterno/manifest con
  /// BOM: il decode lo ha rimosso, ma l'hash atteso resta quello dei
  /// byte grezzi). Il secondo hash si calcola solo al mismatch.
  bool _contentHashMatches(String content, String expectedHash) =>
      _hashOf(content) == expectedHash ||
      sha256Hex([0xEF, 0xBB, 0xBF, ...utf8.encode(content)]) == expectedHash;

  WebDavAttachmentAdapter get _adapter =>
      WebDavAttachmentAdapter(client: client, store: _store);

  void _checkCurrent() {
    if (hooks.isCurrent != null && !hooks.isCurrent!()) {
      throw const WebDavRoundCancelled();
    }
  }

  Future<WebDavRoundResult> run({bool allowVaultAdoption = false}) async {
    _fingerprintMemo.clear();
    final stateStore = WebDavStateStore.forCredentials(
      credentials,
      dao: _syncMetaDao,
    );
    final WebDavSyncState state;
    try {
      state = await stateStore.load();
    } on FormatException {
      // Stato locale corrotto/futuro: stop senza toccare nulla, mai
      // trattarlo come vuoto (perderebbe vault e anti-regressione) e
      // mai sovrascriverlo (un downgrade non deve distruggere lo
      // stato di una versione più recente). Errore tipizzato con via
      // di recupero esplicita: reset confermato del solo stato base.
      throw const WebDavConnectException(
        WebDavConnectError.localStateUnreadable,
      );
    }
    if (state.hasPartialHistory) {
      // Storia di sync parziale (vault/hash manifest mancanti ma
      // generation/base/file/ordering presenti): un sync riuscito li
      // scrive sempre insieme e un primo sync interrotto non scrive
      // nulla, quindi non è una ripresa legittima. Adottare il vault
      // remoto o ricreare cartella/manifest in silenzio
      // mescolerebbe/forkerebbe la libreria. Blocco con recupero
      // esplicito, prima di riparazioni locali o richieste di rete.
      // Nessuna storia = normale primo sync/ripresa.
      throw const WebDavConnectException(
        WebDavConnectError.localStateInconsistent,
      );
    }

    _checkCurrent();
    await _repairInvalidLocalIds();
    _checkCurrent();

    // No-op economico VERO (§3): prima di caricare righe/contenuti o
    // hashare alcunché, solo query id/dirty. Niente dirty locale,
    // manifest invariato (ETag forte -> 304, altrimenti hash del corpo
    // riusato come fetch) e fingerprint file invariati => stop con
    // 3 richieste totali (GET manifest condizionale + 2 PROPFIND file:
    // senza i PROPFIND una modifica esterna a un .md non verrebbe mai
    // vista finché il manifest non cambia). Niente PROPFIND radice,
    // quota, capacità o caricamento DB completo in questo percorso.
    // Ordering disabilitato: niente export/sanitize/hash a ogni
    // giro, il planner lo tratta già come disabled.
    final orderingLocal = hooks.syncOrdering
        ? await _localOrdering(state)
        : null;
    final dirtyFolderIds = await _foldersDao.dirtyIds();
    final dirtyNoteIds = await _notesDao.dirtyIds();
    final dirtyAttachmentIds = await _attachmentsDao.dirtyIds();
    final pendingUploadIds = await _attachmentsDao.pendingUploadIds();
    final hasLocalChanges =
        dirtyFolderIds.isNotEmpty ||
        dirtyNoteIds.isNotEmpty ||
        dirtyAttachmentIds.isNotEmpty ||
        pendingUploadIds.isNotEmpty ||
        (hooks.syncOrdering &&
            orderingLocal != null &&
            // Prima pubblicazione: ordering locale mai pubblicato
            // (base assente) è una modifica, altrimenti il no-op lo
            // rimanderebbe per sempre.
            (state.ordering == null ||
                orderingLocal.dataHash != state.ordering!.dataHash));
    _ManifestFetch? prefetched;
    List<WebDavRemoteFile>? prefetchedFiles;
    if (!hasLocalChanges &&
        state.manifestHash != null &&
        state.vaultId != null &&
        !allowVaultAdoption) {
      // prevHash mancante (stato vecchio, generation > 1): niente
      // If-None-Match, serve il corpo una volta per il backfill.
      final needsPrevBackfill =
          state.manifestGeneration == null ||
          (state.manifestGeneration! > 1 && state.manifestPrevHash == null);
      final manifestEtag = state.files['manifest.json']?.etag;
      final strongEtag = needsPrevBackfill
          ? null
          : strongETagOrNull(manifestEtag);
      final check = await _fetchManifestRaw(ifNoneMatch: strongEtag);
      _checkCurrent();
      final manifestUnchanged =
          check.notModified ||
          (check.rawHash != null && check.rawHash == state.manifestHash);
      if (manifestUnchanged) {
        final files = await _listRemoteFiles();
        _checkCurrent();
        // manifest.json non è tra i file notes/attachments: escluderlo
        // dal confronto, altrimenti noMissing è sempre falso e il
        // no-op non scatta mai (giro completo a ogni trigger).
        // Diretti dallo stato persistito: baseStateFromPersisted
        // costruirebbe anche mappe entità e ordering sanificato,
        // inutili nel no-op che confronta solo fingerprint file.
        final baseFiles = <String, WebDavRemoteFileFingerprint>{
          for (final e in state.files.entries)
            if (e.key != 'manifest.json' && e.key != 'manifest.prev.json')
              e.key: WebDavRemoteFileFingerprint(
                etag: normalizeETag(e.value.etag),
                sizeBytes: e.value.size,
                mtimeMillis: e.value.mtimeMillis,
              ),
        };
        final unchanged = files.every((f) {
          final base = baseFiles[f.path];
          return base != null && !f.fingerprint.differsFrom(base);
        });
        final knownPaths = files.map((f) => f.path).toSet();
        final noMissing = baseFiles.keys.every(knownPaths.contains);
        if (unchanged && noMissing) {
          // Backfill prevHash per stati vecchi senza il campo: il
          // corpo del manifest è già qui e il suo hash coincide con
          // quello visto, quindi prev/generation sono affidabili.
          // Senza backfill il recovery da prev di un peer non sarebbe
          // riconoscibile. Solo locale, nessuna richiesta in più.
          if (check.rawBytes != null && needsPrevBackfill) {
            try {
              final seen = WebDavManifest.decode(check.rawBytes!);
              if (seen.vaultId == state.vaultId) {
                state.manifestPrevHash = seen.prevManifestSha256;
                state.manifestGeneration = seen.generation;
                state.manifestGeneratedAt = seen.generatedAt;
                await stateStore.save(state);
              }
            } catch (_) {
              // Best effort: il prossimo giro completo lo ripopola.
            }
          }
          return WebDavRoundResult(
            uploaded: 0,
            downloaded: 0,
            applied: 0,
            conflictCopyIds: const [],
            pendingAttachmentIds: const [],
            blockedNoteIds: const [],
            blockedAttachmentIds: const [],
            warnings: const [],
            guard: const WebDavMassDeletionGuard(
              notesToDelete: 0,
              cleanActiveNotes: 0,
              foldersToDelete: 0,
              cleanActiveFolders: 0,
              attachmentsToDelete: 0,
              cleanActiveAttachments: 0,
              triggered: false,
            ),
            noOp: true,
            manifestGeneration: state.manifestGeneration ?? 0,
            quotaKnown: state.capabilities?.quotaKnown ?? false,
            quotaUsedBytes: state.capabilities?.quotaUsedBytes,
            quotaAvailableBytes: state.capabilities?.quotaAvailableBytes,
            quotaExceeded: false,
            orphanFilesReported: 0,
          );
        }
        prefetchedFiles = files;
      }
      // Corpo già scaricato (200) o assenza già accertata (404): il
      // fetch completo lo riusa, mai un secondo GET del manifest.
      if (!check.notModified) prefetched = check;
    }

    final local = await _loadLocal(state);
    _checkCurrent();

    // --- Cartella e manifest -------------------------------------------
    final root = await _propfindRoot();
    _checkCurrent();
    final folderExists = root != null;
    if (!folderExists && state.hasSyncHistory) {
      // Cartella sparita dopo un sync riuscito (ripristino server da
      // backup, cartella cancellata): regressione, non primo sync.
      // Blocco PRIMA di ricreare le collection: nessuna scrittura
      // remota finché l'utente non conferma il recupero.
      throw const WebDavConnectException(
        WebDavConnectError.remoteStateRegressed,
      );
    }
    // Niente MKCOL qui: manifest/vault/anti-regressione devono poter
    // bloccare con zero scritture remote (anche da trigger
    // automatici). _listRemoteFiles tollera le sottocartelle assenti
    // (404); le collection si creano dopo le guardie, sotto.
    final fetch = await _fetchManifest(prefetched: prefetched);
    final remoteFiles = prefetchedFiles ?? await _listRemoteFiles();
    _checkCurrent();
    final manifest = fetch.manifest;
    final manifestCreated = manifest == null;
    if (manifestCreated && !fetch.mainUnreadable && state.hasSyncHistory) {
      // Manifest (e prev) spariti dopo un sync riuscito: la libreria
      // remota è regredita a prima del primo sync. Ricreare il
      // manifest in silenzio azzererebbe generation e catena prev
      // per ogni altro dispositivo: blocco con recupero esplicito.
      // La ripresa di un primo sync interrotto ha stato base vuoto e
      // nessun manifest visto, quindi non passa di qui. Manifest
      // presente ma illeggibile resta manifestUnreadable sotto: il
      // reset locale non riparerebbe un manifest remoto corrotto.
      throw const WebDavConnectException(
        WebDavConnectError.remoteStateRegressed,
      );
    }
    if (manifestCreated && remoteFiles.isNotEmpty) {
      // Manifest assente ma file presenti: stop (§6.2), mai automatico.
      // Unica eccezione: ripresa di un primo sync interrotto dopo gli
      // upload ma prima del manifest — ogni file presente corrisponde
      // esattamente (id+hash) a una riga locale, quindi non si adotta
      // nulla di estraneo, si completa solo la scrittura del manifest.
      final resumable = await _isResumableFirstSync(remoteFiles, local);
      if (!resumable) {
        throw const WebDavConnectException(
          WebDavConnectError.manifestMissingWithFiles,
        );
      }
    }
    if (fetch.mainUnreadable && manifest == null) {
      throw const WebDavConnectException(WebDavConnectError.manifestUnreadable);
    }

    // Vault e anti-regressione (§5/§6.3).
    var vaultId = state.vaultId;
    if (manifest != null) {
      if (vaultId != null && vaultId != manifest.vaultId) {
        if (!allowVaultAdoption) {
          throw const WebDavConnectException(WebDavConnectError.vaultMismatch);
        }
        // Fusione confermata esplicitamente: la base del vecchio vault
        // non vale per il nuovo, si riparte senza base (conflitti con
        // copia, mai propagazione silenziosa).
        state.base.clear();
        state.files.clear();
        state.ordering = null;
        state.manifestHash = null;
        state.manifestPrevHash = null;
        state.manifestGeneration = null;
        state.manifestGeneratedAt = null;
      }
      vaultId = manifest.vaultId;
      await _guardAntiRegression(state, fetch);
    }
    vaultId ??= _uuid.v4();

    // Collection solo ora, dopo guardie manifest/vault/
    // anti-regressione: un blocco non deve aver scritto nulla sul
    // server, MKCOL inclusi. Nel percorso normale le sottocartelle
    // mancanti (o l'intera cartella al primo sync) vengono create
    // prima di capacità/upload, che le richiedono.
    _checkCurrent();
    if (!folderExists) {
      await client.ensureCollection(const ['notes']);
      await client.ensureCollection(const ['attachments']);
    } else {
      final names = {for (final e in root) e.name};
      if (!names.contains('notes')) {
        await client.ensureCollection(const ['notes']);
      }
      if (!names.contains('attachments')) {
        await client.ensureCollection(const ['attachments']);
      }
    }
    _checkCurrent();

    // Capacità/quota/precondizioni (§10): rilevate una volta e
    // memorizzate; la quota si rinfresca a ogni giro non no-op.
    final capabilities = await _refreshCapabilities(state, folderExists);

    // --- Piano ----------------------------------------------------------
    final base = baseStateFromPersisted(state);
    final snapshot = manifest == null
        ? const WebDavManifestSnapshot()
        : manifestSnapshot(manifest);
    // Orfani noti = SOLO path del manifest precedente/stato base.
    // Includere tutti i file remoti visti renderebbe "noto" (e quindi
    // cancellabile dopo la grazia) anche un file sconosciuto mai
    // referenziato da Scripta: vietato da §6.12.
    final previousPaths = {
      for (final path in base.files.keys)
        if (path != 'manifest.json' && path != 'manifest.prev.json') path,
      for (final n in snapshot.notes) webDavNoteRemotePath(n.dto.id),
      for (final a in snapshot.attachments)
        ?attachmentRemotePath(a.dto.id, a.dto.mime),
    };

    // Guardia anti-race sugli upload: subito prima del MOVE si
    // ricontrolla la destinazione contro il piano (remoteFiles del
    // PROPFIND iniziale). Se nel frattempo il file è apparso,
    // sparito o cambiato (etag/size/mtime), il MOVE non atterra:
    // 412, giro abortito e ripianificato, mai sovrascrittura di
    // byte ignoti arrivati dopo il piano. Include _checkCurrent:
    // uno switch di identità durante l'upload ferma il MOVE.
    final plannedFiles = {for (final f in remoteFiles) f.path: f};
    Future<void> guardDestination(String path) async {
      _checkCurrent();
      final expected = plannedFiles[path];
      final stat = await client.stat(pathSegments(path));
      _checkCurrent();
      final diverged = expected == null
          ? stat != null
          : stat == null ||
                WebDavRemoteFileFingerprint(
                  etag: stat.etag,
                  sizeBytes: stat.size,
                  mtimeMillis: stat.lastModified?.millisecondsSinceEpoch,
                ).differsFrom(expected.fingerprint);
      if (diverged) {
        throw const WebDavException(
          WebDavErrorKind.preconditionFailed,
          statusCode: 412,
          retryable: true,
        );
      }
    }

    final verifiedHashes = <String, String>{};
    final verifiedSizes = <String, int>{};
    // Entità con contenuto remoto incoerente (blob non conservabile
    // o MIME sniffato diverso, nota non UTF-8): bloccate nel piano,
    // hash mai adottato, resto del giro libero.
    final blockedExternalNoteIds = <String>{};
    final blockedExternalAttachmentIds = <String>{};
    final downloadedNoteContent = <String, String>{};
    // Note scaricate con BOM iniziale: se applicate, restano dirty
    // per normalizzare file/manifest al giro dopo (vedi sopra).
    final bomDownloadedNoteIds = <String>{};
    // Contenuti perdenti da preservare: separati dai contenuti vincenti,
    // altrimenti l'upload finale prenderebbe la versione sbagliata.
    final conflictNoteContent = <String, String>{};
    var downloadedCount = 0;

    // Esclusioni allegati falliti: stato del GIRO, non del singolo
    // piano. Ogni ri-pianificazione (download mismatch, verifica
    // esterna, esclusione) deve conservarle, altrimenti un blob già
    // fallito rientra nel manifest o viene ricaricato.
    final excludedAttachmentIds = <String>{};
    var massConfirmed = false;
    WebDavMergePlan plan() {
      // Percorso metadati: planner su hash/byte salvati, dto.content
      // vuoto. Fallback per-giro: input storico dalle righe complete.
      final input = local.metaPath
          ? localMergeInputFromMeta(
              folders: local.folders,
              notes: local.noteMeta,
              attachments: local.attachments,
              dirtyFolderIds: local.dirtyFolderIds,
              dirtyAttachmentIds: local.dirtyAttachmentIds,
              hasLocalBlob: (row) =>
                  !excludedAttachmentIds.contains(row.id) &&
                  local.blobPresent.contains(row.id),
              base: base,
              noteFingerprints: local.noteFingerprints,
              precomputedDescendants: local.descendants,
            )
          : localMergeInput(
              folders: local.folders,
              notes: local.fullNotes,
              attachments: local.attachments,
              dirtyFolderIds: local.dirtyFolderIds,
              dirtyNoteIds: local.dirtyNoteIds,
              dirtyAttachmentIds: local.dirtyAttachmentIds,
              hasLocalBlob: (row) =>
                  !excludedAttachmentIds.contains(row.id) &&
                  local.blobPresent.contains(row.id),
              base: base,
              noteContentHashes: {
                for (final e in local.noteFingerprints.entries)
                  e.key: (hash: e.value.hash, size: e.value.bytes),
              },
              precomputedDescendants: local.descendants,
            );
      return const WebDavMergePlanner().plan(
        WebDavMergeInput(
          localFolders: input.folders,
          localNotes: input.notes,
          localAttachments: input.attachments,
          remoteManifest: snapshot,
          base: base,
          remoteFiles: remoteFiles,
          nowMillis: hooks.now,
          localOrdering: hooks.syncOrdering ? orderingLocal : null,
          syncOrdering: hooks.syncOrdering,
          massDeletionConfirmed: massConfirmed,
          manifestCreatedOrRebuilt: manifestCreated,
          previousManifestPaths: previousPaths,
          verifiedExternalContentHashes: verifiedHashes,
          verifiedExternalContentSizes: verifiedSizes,
          blockedExternalNoteIds: blockedExternalNoteIds,
          blockedExternalAttachmentIds: blockedExternalAttachmentIds,
        ),
      );
    }

    // Fingerprint dei file verificati, fissati AL MOMENTO della
    // verifica (vedi _pinVerifiedFingerprint) e in attesa di
    // riallineare la guardia destinazione. Mai uno stat fresco al
    // refresh: un edit esterno arrivato dopo la verifica verrebbe
    // adottato come pianificato e la guardia pre-MOVE lascerebbe
    // sovrascrivere byte mai verificati. Il refresh drena solo i
    // fingerprint appena verificati, sul path realmente scaricato.
    final pendingVerifiedFingerprints = <String, WebDavRemoteFile>{};
    void refreshPlannedFiles() {
      plannedFiles.addAll(pendingVerifiedFingerprints);
      pendingVerifiedFingerprints.clear();
    }

    var currentPlan = plan();

    // Contenuto pigro delle sole note necessarie al piano corrente
    // (upload/apply/copie/markClean), caricato appena il piano si
    // stabilizza e a ogni ri-pianificazione: così una modifica
    // utente durante download/upload allegati trova i byte snapshot
    // già in cache (comportamento storico) e resta dirty per il giro
    // di recupero, invece di far abortire il giro. Se la modifica è
    // arrivata PRIMA del caricamento, l'impronta non coincide: la
    // nota è marcata cambiata (apply saltato, markClean escluso) e
    // un upload pianificato su quei byte aborta ripianificabile.
    Future<void> preloadPlannedContents() => _preloadPlannedNoteContents(
      currentPlan,
      local: local,
      downloadedNoteContent: downloadedNoteContent,
      conflictNoteContent: conflictNoteContent,
    );

    // Dry-run e scrittura finale dello stesso piano condividono
    // l'encode (cache per identità piano, vedi mapping).
    final encodeCache = ResultingManifestEncodeCache();
    ({List<int> bytes, int generation}) encodeCurrent() {
      return encodeCache.encode(
        currentPlan.resultingManifest,
        vaultId: vaultId!,
        prevHash: fetch.rawHash,
        minGeneration: fetch.recoveredFromPrev
            ? (state.manifestGeneration ?? 0) + 1
            : 0,
        nowMillis: hooks.now,
      );
    }

    // Guardia massa rivalidata a OGNI ri-pianificazione: una conferma
    // copre solo le impronte mostrate; se un replan (verifica esterna,
    // mismatch download, esclusione allegati) aggiunge o modifica
    // righe da eliminare, si richiede una nuova conferma/blocco.
    WebDavMassDeletionGuard? confirmedGuard;
    bool guardCovered(WebDavMassDeletionGuard guard) {
      final confirmed = confirmedGuard;
      if (confirmed == null) return false;
      bool subset(Map<String, String> a, Map<String, String> b) =>
          b.entries.every((e) => a[e.key] == e.value);
      return subset(confirmed.noteDeletions, guard.noteDeletions) &&
          subset(confirmed.folderDeletions, guard.folderDeletions) &&
          subset(confirmed.attachmentDeletions, guard.attachmentDeletions);
    }

    Future<void> ensureMassConfirmed([int depth = 0]) async {
      _checkCurrent();
      if (guardCovered(currentPlan.massDeletionGuard)) {
        if (currentPlan.requiresMassDeletionConfirmation) {
          massConfirmed = true;
          currentPlan = plan();
        }
        return;
      }
      final confirm = hooks.confirmMassDeletion;
      if (confirm == null) {
        if (currentPlan.requiresMassDeletionConfirmation) {
          throw WebDavMassDeletionBlocked(currentPlan.massDeletionGuard);
        }
        return;
      }
      final guard = currentPlan.massDeletionGuard;
      final decision = await confirm(guard);
      _checkCurrent();
      if (decision == false) throw WebDavMassDeletionBlocked(guard);
      if (decision == true) {
        massConfirmed = true;
        confirmedGuard = guard;
        if (currentPlan.requiresMassDeletionConfirmation) {
          currentPlan = plan();
          if (depth < 3) await ensureMassConfirmed(depth + 1);
        }
      } else if (currentPlan.requiresMassDeletionConfirmation) {
        throw WebDavMassDeletionBlocked(guard);
      }
    }

    // Pre-pass verifica esterna (contratto planner punto 1).
    // Note in parallelo max 3 (segmenti consecutivi, esiti applicati
    // in ordine di piano, primo errore in ordine di piano);
    // allegati sequenziali: verifyExternal ingerisce nello store e
    // la race sha/store resta fuori dal parallelismo.
    for (
      var pass = 0;
      pass < 3 && currentPlan.requiresExternalVerification;
      pass++
    ) {
      final verifyDownloads = currentPlan.downloads
          .where((d) => d.reason == WebDavDownloadReason.externalVerification)
          .toList();
      var index = 0;
      while (index < verifyDownloads.length) {
        final download = verifyDownloads[index];
        if (download.kind == WebDavMergeEntityKind.note) {
          var end = index;
          while (end < verifyDownloads.length &&
              verifyDownloads[end].kind == WebDavMergeEntityKind.note) {
            end++;
          }
          final segment = verifyDownloads.sublist(index, end);
          final outcomes =
              await _runParallelGrouped<WebDavDownload, _NoteVerifyOutcome>(
                segment,
                (d) => d.entityId,
                (d) async {
                  _checkCurrent();
                  final got = await _downloadNoteBytes(d);
                  final bytes = got.bytes;
                  // Hash prima del decode: nota non UTF-8 = entità
                  // bloccata, non giro abortito e mai decode lossy.
                  final String content;
                  try {
                    content = _decodeNote(bytes);
                  } on WebDavException {
                    return (
                      blocked: true,
                      content: null,
                      hash: null,
                      size: null,
                      hadBom: false,
                      pending: null,
                    );
                  }
                  final pending = <String, WebDavRemoteFile>{};
                  await _pinVerifiedFingerprint(
                    pending,
                    d.path,
                    etag: got.etag,
                    sizeBytes: bytes.length,
                  );
                  return (
                    blocked: false,
                    content: content,
                    hash: sha256Hex(bytes),
                    size: bytes.length,
                    hadBom: _hasUtf8Bom(bytes),
                    pending: pending.entries.firstOrNull,
                  );
                },
              );
          _checkCurrent();
          for (var i = 0; i < segment.length; i++) {
            final outcome = outcomes[i];
            if (outcome.error != null) {
              Error.throwWithStackTrace(outcome.error!, outcome.trace!);
            }
            if (!outcome.ran) continue;
            final value = outcome.value!;
            downloadedCount++;
            if (value.blocked) {
              blockedExternalNoteIds.add(segment[i].entityId);
            } else {
              downloadedNoteContent[segment[i].entityId] = value.content!;
              _seedFingerprint(
                value.content!,
                value.hash!,
                value.size!,
                hadBom: value.hadBom,
              );
              if (value.hadBom) bomDownloadedNoteIds.add(segment[i].entityId);
              verifiedHashes[segment[i].entityId] = value.hash!;
              verifiedSizes[segment[i].entityId] = value.size!;
              if (value.pending != null) {
                pendingVerifiedFingerprints[value.pending!.key] =
                    value.pending!.value;
              }
            }
          }
          index = end;
        } else if (download.kind == WebDavMergeEntityKind.attachment) {
          _checkCurrent();
          final remote = snapshot.attachments
              .where((a) => a.dto.id == download.entityId)
              .firstOrNull;
          final expectedMime =
              remote?.dto.mime ??
              local.attachmentsById[download.entityId]?.mime ??
              '';
          final verified = await _adapter.verifyExternal(
            download.path,
            attachmentId: download.entityId,
            // Voce assente dal manifest (tombstone/assenti sospetti):
            // il mime noto è quello della riga locale, così i byte
            // esterni coerenti vengono preservati nello store.
            mime: expectedMime,
          );
          if (!verified.stored || verified.mime != expectedMime) {
            // Contenuto incoerente col tipo dichiarato: entità
            // bloccata, hash mai adottato, file preservato sul
            // server, resto del giro libero.
            blockedExternalAttachmentIds.add(download.entityId);
          } else {
            verifiedHashes[download.entityId] = verified.sha256;
            verifiedSizes[download.entityId] = verified.sizeBytes;
            await _pinVerifiedFingerprint(
              pendingVerifiedFingerprints,
              download.path,
              etag: verified.etag,
              sizeBytes: verified.sizeBytes,
            );
          }
          downloadedCount++;
          index++;
        } else {
          index++;
        }
      }
      currentPlan = plan();
    }
    if (currentPlan.requiresExternalVerification) {
      throw const WebDavException(WebDavErrorKind.invalidResponse);
    }
    refreshPlannedFiles();

    await ensureMassConfirmed();
    // Dry-run encode del manifest risultante PRIMA di applicare/caricare:
    // un manifest locale invalido non deve partire né lasciare il DB
    // applicato a metà giro.
    encodeCurrent();
    await preloadPlannedContents();

    // --- Download (hash verificato prima del DB) -----------------------
    // Un hash diverso dal manifest (file più nuovo del prev di fallback
    // o edit esterno a pari dimensione) non è un errore fatale: è una
    // modifica esterna verificata, si ri-pianifica con l'hash reale.
    Future<void> executeDownloadsWithReplan() async {
      for (var pass = 0; pass < 3; pass++) {
        _checkCurrent();
        final outcome = await _executeDownloads(
          currentPlan,
          local: local,
          snapshot: snapshot,
          downloadedNoteContent: downloadedNoteContent,
          conflictNoteContent: conflictNoteContent,
          blockedExternalNoteIds: blockedExternalNoteIds,
          blockedExternalAttachmentIds: blockedExternalAttachmentIds,
          verifiedHashes: verifiedHashes,
          verifiedSizes: verifiedSizes,
          pendingVerifiedFingerprints: pendingVerifiedFingerprints,
          bomDownloadedNoteIds: bomDownloadedNoteIds,
        );
        downloadedCount += outcome.count;
        if (outcome.mismatches.isEmpty && !outcome.replanNeeded) return;
        for (final entry in outcome.mismatches.entries) {
          if (entry.value.hadBom) bomDownloadedNoteIds.add(entry.key);
          verifiedHashes[entry.key] = entry.value.hash;
          verifiedSizes[entry.key] = entry.value.size;
          downloadedNoteContent[entry.key] = entry.value.content;
          _seedFingerprint(
            entry.value.content,
            entry.value.hash,
            entry.value.size,
            hadBom: entry.value.hadBom,
          );
        }
        refreshPlannedFiles();
        currentPlan = plan();
        await ensureMassConfirmed();
        encodeCurrent();
        await preloadPlannedContents();
      }
      throw const WebDavException(WebDavErrorKind.checksumMismatch);
    }

    await executeDownloadsWithReplan();
    await hooks.faultHook?.call('afterDownloads');

    // --- Upload allegati: successo parziale ----------------------------
    final uploadedAttachmentIds = <String>{};
    // ETag del MOVE e dimensione attesa per path: fingerprint
    // post-upload dai nostri byte, non dal listing (vedi
    // uploadedFileFingerprint).
    final uploadedMoveEtags = <String, String?>{};
    final uploadedSizes = <String, int>{};
    final failedAttachmentIds = <String>{};
    var quotaExceeded = false;
    var quotaSpent = 0;
    Future<void> attemptAttachmentUploads(WebDavMergePlan p) async {
      final uploads = p.uploads
          .where((u) => u.kind == WebDavMergeEntityKind.attachment)
          .toList();
      var remainingQuota = capabilities.quotaAvailableBytes == null
          ? null
          : capabilities.quotaAvailableBytes! - quotaSpent;
      // Paralleli max 3, come gli upload note (§3: Nextcloud 423 oltre).
      await _runParallel(uploads, 3, (upload) async {
        _checkCurrent();
        // Mai due volte lo stesso blob nello stesso giro: né dopo un
        // successo né dopo un fallimento già escluso dal piano.
        if (uploadedAttachmentIds.contains(upload.entityId) ||
            failedAttachmentIds.contains(upload.entityId)) {
          return;
        }
        final row = local.attachmentsById[upload.entityId];
        if (row == null) {
          failedAttachmentIds.add(upload.entityId);
          return;
        }
        if (remainingQuota != null && upload.sizeBytes > remainingQuota!) {
          failedAttachmentIds.add(upload.entityId);
          quotaExceeded = true;
          return;
        }
        final destPath = attachmentRemotePath(row.id, row.mime);
        try {
          final moveEtag = await _adapter.upload(
            row,
            onProgress: hooks.onAttachmentProgress == null
                ? null
                : (done, total) =>
                      hooks.onAttachmentProgress!(row.id, done, total),
            beforeMove: destPath == null
                ? () async => _checkCurrent()
                : () => guardDestination(destPath),
          );
          uploadedAttachmentIds.add(upload.entityId);
          if (destPath != null) {
            uploadedMoveEtags[destPath] = moveEtag;
            uploadedSizes[destPath] = upload.sizeBytes;
          }
          quotaSpent += upload.sizeBytes;
          if (remainingQuota != null) {
            remainingQuota = remainingQuota! - upload.sizeBytes;
          }
        } on WebDavException catch (e) {
          if (e.kind == WebDavErrorKind.authentication ||
              e.kind == WebDavErrorKind.forbidden ||
              e.kind == WebDavErrorKind.redirect ||
              e.kind == WebDavErrorKind.tls ||
              // 412 = destinazione cambiata dopo il piano: abortire
              // il giro e ripianificare, mai escludere l'allegato su
              // un piano stantio e proseguire sovrascrivendo altro.
              e.kind == WebDavErrorKind.preconditionFailed) {
            rethrow;
          }
          // Per-file: troppo grande/quota/rete => pending, note e
          // manifest vanno avanti senza i suoi metadati (§3).
          failedAttachmentIds.add(upload.entityId);
          if (e.kind == WebDavErrorKind.quotaExceeded) quotaExceeded = true;
          if (e.kind == WebDavErrorKind.tooLarge) {
            await _attachmentsDao.markRejectedIfCurrent(
              row.id,
              sha256: row.sha256,
            );
          }
        }
      });
    }

    // Successo parziale con ri-piano: i falliti restano esclusi in
    // OGNI piano successivo; nuovi upload emersi dal replan vengono
    // tentati una sola volta, i loro eventuali fallimenti esclusi a
    // loro volta. Il loop termina perché ogni pass aggiunge almeno un
    // id nuovo all'insieme dei falliti.
    while (true) {
      _checkCurrent();
      final failedBefore = failedAttachmentIds.length;
      await attemptAttachmentUploads(currentPlan);
      if (failedAttachmentIds.length == failedBefore) break;
      excludedAttachmentIds.addAll(failedAttachmentIds);
      currentPlan = plan();
      await ensureMassConfirmed();
      encodeCurrent();
      await preloadPlannedContents();
      await executeDownloadsWithReplan();
    }

    // --- Applicazione locale transazionale -----------------------------
    _checkCurrent();
    final applied = await _applyPlan(
      currentPlan,
      local: local,
      downloadedNoteContent: downloadedNoteContent,
      conflictNoteContent: conflictNoteContent,
      uploadedAttachmentIds: uploadedAttachmentIds,
      bomDownloadedNoteIds: bomDownloadedNoteIds,
    );
    final conflictCopyIds = applied.conflictCopyIds;
    await hooks.faultHook?.call('afterApply');

    // Ordering remoto: dopo l'applicazione righe, prima degli upload.
    if (currentPlan.orderingDecision.kind ==
            WebDavOrderingDecisionKind.applyRemote &&
        currentPlan.orderingDecision.snapshot != null) {
      _checkCurrent();
      // Ordering locale cambiato durante il giro: non sovrascriverlo
      // con lo snapshot remoto pianificato; resta divergente dalla
      // base e partirà al giro di recupero.
      final currentOrdering = await _localOrdering(state);
      _checkCurrent();
      if (currentOrdering?.dataHash == orderingLocal?.dataHash) {
        await hooks.applyOrdering?.call(
          currentPlan.orderingDecision.snapshot!.data,
        );
      }
    }

    // --- Upload note (atomici, max 3 paralleli) -------------------------
    // Rete di sicurezza: contenuti necessari non ancora in cache
    // (piano cambiato dopo l'ultimo precarico) si caricano ora,
    // verificati contro l'impronta snapshot.
    await preloadPlannedContents();
    final noteUploads = currentPlan.uploads
        .where((u) => u.kind == WebDavMergeEntityKind.note)
        .toList();
    await _runParallel(noteUploads, 3, (upload) async {
      _checkCurrent();
      final content = _finalNoteContent(
        upload.entityId,
        expectedSha256: upload.sha256,
        local: local,
        downloadedNoteContent: downloadedNoteContent,
        conflictNoteContent: conflictNoteContent,
      );
      final bytes = utf8.encode(content);
      // _finalNoteContent ha già scelto per hash atteso: la verifica
      // riusa l'impronta memoizzata dello stesso oggetto stringa
      // invece di ri-hashare i byte appena codificati.
      if (!_contentHashMatches(content, upload.sha256)) {
        throw const WebDavException(WebDavErrorKind.localError);
      }
      final destPath = upload.path ?? webDavNoteRemotePath(upload.entityId);
      final moveEtag = await client.putBytesAtomically(
        pathSegments(destPath),
        bytes,
        contentType: 'text/markdown; charset=utf-8',
        beforeMove: () => guardDestination(destPath),
      );
      uploadedMoveEtags[destPath] = moveEtag;
      uploadedSizes[destPath] = bytes.length;
    });
    await hooks.faultHook?.call('afterUploads');

    // --- Rilettura manifest + scrittura per ultimo ----------------------
    final manifestWriteNeeded =
        currentPlan.manifestWriteNeeded ||
        manifestCreated ||
        fetch.recoveredFromPrev;
    var resultingGeneration = currentPlan.resultingManifest.generation;
    String? writtenManifestHash = fetch.rawHash;
    String? writtenManifestEtag = fetch.etag;
    if (manifestWriteNeeded) {
      _checkCurrent();
      await hooks.faultHook?.call('beforeManifestWrite');
      _checkCurrent();
      final reread = await _fetchManifestRaw();
      final changed = manifestCreated
          ? reread.mainRawHash != null
          : reread.mainRawHash != fetch.mainRawHash;
      if (changed) {
        // Concorrenza: abortire e riprovare l'intero giro (§6.9).
        throw const WebDavException(
          WebDavErrorKind.preconditionFailed,
          statusCode: 412,
          retryable: true,
        );
      }
      final encodedResult = encodeCurrent();
      final encoded = encodedResult.bytes;
      // Prev ruotato prima del manifest (§6.10), solo se il principale
      // corrente è leggibile: mai sovrascrivere un prev valido con un
      // principale corrotto.
      if (fetch.rawBytes != null && !fetch.mainUnreadable) {
        _checkCurrent();
        await client.putBytesAtomically(
          WebDavClient.manifestPrevSegments,
          fetch.rawBytes!,
          contentType: 'application/json',
          beforeMove: _checkCurrent,
        );
      }
      final usePreconditions = capabilities.preconditionsSupported == true;
      _checkCurrent();
      writtenManifestEtag = await client.putBytesAtomically(
        WebDavClient.manifestSegments,
        encoded,
        contentType: 'application/json',
        ifMatch: usePreconditions ? fetch.mainEtag : null,
        ifNoneMatchStar:
            (manifestCreated || fetch.mainAbsent) && usePreconditions,
        beforeMove: _checkCurrent,
      );
      writtenManifestHash = sha256Hex(encoded);
      resultingGeneration = encodedResult.generation;
      await hooks.faultHook?.call('afterManifestWrite');
    }

    // --- Cancellazioni post-manifest + temporanei -----------------------
    // Parallele max 3, stesso path sequenziale nel suo gruppo (un
    // duplicato post+temp resta un secondo tentativo dopo un
    // fallimento, come nel percorso sequenziale). Fallimenti
    // non-auth contati tutti (successo parziale invariato);
    // auth/forbidden: primo in ordine di piano, niente nuove
    // cancellazioni dopo un errore fatale osservato.
    var deletionFailures = 0;
    final deletions = [
      ...currentPlan.postManifestFileDeletions,
      ...currentPlan.tempFileDeletions,
    ];
    final deletionOutcomes = await _runParallelGrouped<WebDavFileDeletion, int>(
      deletions,
      (d) => d.path,
      (d) async {
        _checkCurrent();
        try {
          await client.deleteIfExists(pathSegments(d.path));
          return 0;
        } on WebDavException catch (e) {
          if (e.kind == WebDavErrorKind.authentication ||
              e.kind == WebDavErrorKind.forbidden) {
            rethrow;
          }
          // Il manifest è già scritto: una cancellazione fallita
          // lascia un orfano noto, riprovata al giro dopo. Non
          // annulla il giro.
          return 1;
        }
      },
    );
    _checkCurrent();
    for (final outcome in deletionOutcomes) {
      if (outcome.error != null) {
        Error.throwWithStackTrace(outcome.error!, outcome.trace!);
      }
      if (outcome.ran) deletionFailures += outcome.value!;
    }
    await hooks.faultHook?.call('afterDeletions');

    // --- Fingerprint post-upload ----------------------------------------
    final fingerprintPaths = <String>{
      ...currentPlan.baseFileFingerprintsPendingUpload,
      for (final id in uploadedAttachmentIds)
        ?attachmentRemotePath(id, local.attachmentsById[id]?.mime ?? ''),
      for (final u in noteUploads) u.path ?? webDavNoteRemotePath(u.entityId),
    };
    final fingerprints = <String, WebDavRemoteFileFingerprint>{};
    if (fingerprintPaths.isNotEmpty) {
      // Pochi path: stat mirati in parallelo invece del listing
      // intero di notes/attachments (corpo e parse O(libreria) per
      // 1-3 file). Oltre, il listing in 1-2 richieste vince.
      // Semantica identica: assente/collection = nessuna entry,
      // errori non-404 propagati.
      final Map<String, WebDavRemoteFile> listing;
      if (fingerprintPaths.length <= 3) {
        final paths = fingerprintPaths.toList();
        final outcomes = await _runParallelGrouped<String, WebDavRemoteFile?>(
          paths,
          (path) => path,
          (path) async {
            _checkCurrent();
            final stat = await client.stat(pathSegments(path));
            if (stat == null || stat.isCollection) return null;
            return WebDavRemoteFile(
              path: path,
              etag: stat.etag,
              sizeBytes: stat.size,
              mtimeMillis: stat.lastModified?.millisecondsSinceEpoch,
            );
          },
        );
        _checkCurrent();
        listing = {};
        for (var i = 0; i < paths.length; i++) {
          final outcome = outcomes[i];
          if (outcome.error != null) {
            Error.throwWithStackTrace(outcome.error!, outcome.trace!);
          }
          if (outcome.ran && outcome.value != null) {
            listing[paths[i]] = outcome.value!;
          }
        }
      } else {
        final subs = {
          for (final path in fingerprintPaths) path.split('/').first,
        };
        listing = {
          for (final file in await _listRemoteFiles(onlySubs: subs))
            if (fingerprintPaths.contains(file.path)) file.path: file,
        };
      }
      for (final path in fingerprintPaths) {
        final expectedSize = uploadedSizes[path];
        if (expectedSize != null) {
          // Caricato in questo giro: fingerprint dai nostri byte
          // (ETag MOVE + dimensione attesa), listing validato per
          // dimensione. Mai omesso senza ETag MOVE: cecità
          // permanente della rilevazione esterna.
          fingerprints[path] = uploadedFileFingerprint(
            moveEtag: uploadedMoveEtags[path],
            listing: listing[path],
            expectedSizeBytes: expectedSize,
          );
        } else if (listing[path] != null) {
          fingerprints[path] = listing[path]!.fingerprint;
        }
      }
    }
    if (writtenManifestHash != null) {
      var etag = writtenManifestEtag;
      if (etag == null) {
        try {
          etag = (await client.stat(WebDavClient.manifestSegments))?.etag;
        } on WebDavException {
          // Best effort: senza ETag il no-op confronta l'hash del
          // manifest; un errore qui non deve annullare un giro già
          // scritto sul server.
          etag = null;
        }
      }
      fingerprints['manifest.json'] = WebDavRemoteFileFingerprint(
        // Forma canonica anche se arriva da header/stat misti.
        etag: normalizeETag(etag),
        sizeBytes: null,
        mtimeMillis: null,
      );
    }

    // --- Stato base + markClean/purge solo a successo -------------------
    // Apply saltati per impronta stantia: la loro base resta quella
    // vecchia (o assente), così il giro dopo è un conflitto vero e
    // non un upload/no-op silenzioso (vedi fingerprintMismatchIds).
    final skippedApplyIds = {
      for (final apply in currentPlan.applyNotes)
        if (local.fingerprintMismatchIds.contains(apply.dto.id)) apply.dto.id,
    };
    final previousBaseEntries = {
      for (final id in skippedApplyIds)
        id: state.base[WebDavSyncState.baseKey(WebDavEntityKind.note, id)],
    };
    applyNextBaseToPersisted(
      state,
      currentPlan.nextBaseState,
      fileFingerprints: fingerprints,
    );
    for (final id in skippedApplyIds) {
      final key = WebDavSyncState.baseKey(WebDavEntityKind.note, id);
      final previous = previousBaseEntries[id];
      if (previous == null) {
        state.base.remove(key);
      } else {
        state.base[key] = previous;
      }
    }
    state.vaultId = vaultId;
    state.manifestHash = writtenManifestHash;
    state.manifestPrevHash = manifestWriteNeeded
        ? (resultingGeneration <= 1 ? null : fetch.rawHash)
        : manifest.prevManifestSha256;
    state.manifestGeneration = resultingGeneration;
    state.manifestGeneratedAt = currentPlan.resultingManifest.generatedAt;
    state.capabilities = WebDavServerCapabilities(
      preconditionsSupported: capabilities.preconditionsSupported,
      quotaUsedBytes: capabilities.quotaUsedBytes,
      quotaAvailableBytes: capabilities.quotaAvailableBytes,
      checkedAtMillis: hooks.now,
    );

    // Contenuti per markSynced PRIMA della transazione (query DAO
    // dentro la transazione sul db globale deadlockerebbe).
    await preloadPlannedContents();
    _checkCurrent();
    final db = await AppDatabase.instance.db;
    await db.transaction((txn) async {
      _checkCurrent();
      await stateStore.save(state, executor: txn);
      await _markCleanAndPurge(
        currentPlan,
        local: local,
        downloadedNoteContent: downloadedNoteContent,
        conflictNoteContent: conflictNoteContent,
        uploadedAttachmentIds: uploadedAttachmentIds,
        keepDirtyNoteIds: applied.bomAppliedNoteIds,
        executor: txn,
      );
    });

    // Blob caricati in questo giro: upload_state coerente per
    // UI/pump, ma SOLO sulla riga ancora identica a quella caricata
    // (sha + pending) e senza rimettere dirty: il manifest è già
    // scritto, un dirty qui forzerebbe un giro extra a vuoto. Se la
    // riga è cambiata durante il giro resta com'è: la sua versione
    // nuova non è stata caricata da questi byte.
    _checkCurrent();
    await _attachmentsDao.markUploadedIfCurrentBatch({
      for (final id in uploadedAttachmentIds)
        if (local.attachmentsById[id] case final row?) id: row.sha256,
    }, markDirty: false);

    final warnings = [...currentPlan.warnings];
    if (deletionFailures > 0) {
      warnings.add(
        WebDavWarning(
          code: WebDavWarningCode.orphanFileReported,
          value: deletionFailures,
        ),
      );
    }
    return WebDavRoundResult(
      uploaded: noteUploads.length + uploadedAttachmentIds.length,
      downloaded: downloadedCount,
      applied:
          currentPlan.applyFolders.length +
          currentPlan.applyNotes.length +
          currentPlan.applyAttachments.length,
      conflictCopyIds: conflictCopyIds,
      pendingAttachmentIds: {
        ...currentPlan.pendingAttachmentIds,
        ...failedAttachmentIds,
      }.toList()..sort(),
      blockedNoteIds: currentPlan.blockedNoteIds,
      blockedAttachmentIds: currentPlan.blockedAttachmentIds,
      warnings: warnings,
      guard: currentPlan.massDeletionGuard,
      noOp: currentPlan.isNoOp && !manifestWriteNeeded,
      manifestGeneration: resultingGeneration,
      quotaKnown: capabilities.quotaKnown,
      quotaUsedBytes: capabilities.quotaUsedBytes,
      quotaAvailableBytes: capabilities.quotaAvailableBytes,
      quotaExceeded: quotaExceeded,
      orphanFilesReported: currentPlan.orphanFilesToReport.length,
    );
  }

  // --- Locale ------------------------------------------------------------

  Future<void> _repairInvalidLocalIds() async {
    final now = hooks.now;
    for (final id in await _foldersDao.allIds()) {
      if (!isValidWebDavId(id)) {
        await _foldersDao.replaceId(id, _uuid.v4(), now);
      }
    }
    for (final id in await _notesDao.allIds()) {
      if (!isValidWebDavId(id)) {
        await _notesDao.replaceId(id, _uuid.v4());
      }
    }
    for (final id in await _attachmentsDao.allIds()) {
      if (!isValidWebDavId(id)) {
        await _attachmentsDao.replaceId(id, _uuid.v4());
      }
    }
  }

  /// Snapshot locale: metadati + impronta salvata, senza contenuti.
  ///
  /// Fallback per-nota: impronta assente/malformata = in dubbio, si
  /// carica il contenuto di quella sola nota, si calcola l'impronta
  /// come nel percorso storico e si scrive indietro protetta
  /// (solo se il contenuto è ancora quello letto: una modifica
  /// intervenuta non viene coperta). Il contenuto resta in cache
  /// per il giro, verificato per costruzione.
  ///
  /// Fallback per-giro: errore (Exception o Error, es. cast di una
  /// riga malformata) della query metadati o del caricamento
  /// contenuti del fallback per-nota = percorso storico intero
  /// (righe complete, hash ricalcolati, stale-check sul contenuto),
  /// mai un giro a metà tra i due percorsi. Il catch è scoped a
  /// quelle due sole query: se anche il percorso storico fallisce,
  /// il suo errore si propaga, mai mascherato.
  ///
  /// Snapshot NON atomico, dichiarato: cartelle/allegati/metadati
  /// note/contenuti fallback sono query separate e una modifica
  /// utente può cadere tra l'una e l'altra (metadati vecchi con
  /// contenuto nuovo o viceversa). Renderlo atomico richiederebbe
  /// una query DAO transazionale unica, sproporzionata qui; le
  /// reti a valle rendono la finestra innocua: il preload verifica
  /// il contenuto contro l'impronta snapshot (mismatch = nota
  /// cambiata, upload pianificato aborta 412, impronta riparata
  /// protetta), l'apply rilegge le righe correnti in transazione
  /// e salta le stale, il markClean confronta la riga intera ed
  /// esclude le cambiate. Esito peggiore: 412/skip e convergenza
  /// al giro dopo, mai sovrascrittura di una modifica utente.
  Future<_LocalSnapshot> _loadLocal(WebDavSyncState state) async {
    final folders = await _foldersDao.getAllIncludingDeleted();
    final attachments = await _attachmentsDao.getAllIncludingDeleted();
    final blobPresent = await _blobPresent(attachments);
    final dirtyFolderIds = await _foldersDao.dirtyIds();
    final dirtyAttachmentIds = await _attachmentsDao.dirtyIds();

    final List<NoteMetaRow> meta;
    try {
      meta = await _notesDao.getAllMetaIncludingDeleted();
    } catch (_) {
      // Exception o Error della sola query metadati: percorso
      // storico. Se fallisce anche quello, il suo errore si
      // propaga (vedi doc sopra), niente mascheramento oltre.
      return _loadLocalFull(
        folders: folders,
        attachments: attachments,
        blobPresent: blobPresent,
        dirtyFolderIds: dirtyFolderIds,
        dirtyAttachmentIds: dirtyAttachmentIds,
      );
    }

    final fingerprints = <String, NoteContentFingerprint>{};
    final contentCache = <String, String>{};
    final kept = <NoteMetaRow>[];
    final missingIds = <String>[];
    for (final row in meta) {
      final fingerprint = row.fingerprint;
      if (fingerprint != null) {
        fingerprints[row.id] = fingerprint;
        kept.add(row);
      } else {
        missingIds.add(row.id);
      }
    }
    if (missingIds.isNotEmpty) {
      final Map<String, String> contents;
      try {
        contents = await _notesDao.getContentsByIds(missingIds);
      } catch (_) {
        // Come la query metadati: Exception o Error di questa sola
        // query ricade sul percorso storico intero, mai un giro a
        // metà; un fallimento anche lì si propaga.
        return _loadLocalFull(
          folders: folders,
          attachments: attachments,
          blobPresent: blobPresent,
          dirtyFolderIds: dirtyFolderIds,
          dirtyAttachmentIds: dirtyAttachmentIds,
        );
      }
      final repairs =
          <({String id, String content, NoteContentFingerprint fingerprint})>[];
      for (final row in meta) {
        if (row.fingerprint != null) continue;
        final content = contents[row.id];
        // Sparita tra le due query: fuori dallo snapshot, il piano
        // non deve agire su una riga che non esiste più.
        if (content == null) continue;
        final fingerprint = _fingerprintOf(content);
        fingerprints[row.id] = fingerprint;
        contentCache[row.id] = content;
        kept.add(row);
        repairs.add((id: row.id, content: content, fingerprint: fingerprint));
      }
      // Write-back protetto in batch, best effort: se fallisce o il
      // contenuto è cambiato nel frattempo, l'impronta in memoria
      // resta corretta per questo giro e il prossimo riprova.
      try {
        await _notesDao.repairFingerprintsBatch(repairs);
      } catch (_) {
        // Best effort dichiarato sopra (Exception o Error):
        // l'impronta in memoria è corretta per questo giro,
        // un DB davvero rotto fallisce visibile più avanti.
      }
    }
    // Ordine snapshot = ordine query metadati, fallback inclusi.
    final keptIds = {for (final row in kept) row.id};
    final noteMeta = [
      for (final row in meta)
        if (keptIds.contains(row.id)) row,
    ];
    return _LocalSnapshot(
      folders: folders,
      attachments: attachments,
      noteMeta: noteMeta,
      fullNotes: const [],
      dirtyFolderIds: dirtyFolderIds,
      dirtyNoteIds: {
        for (final row in noteMeta)
          if (row.dirty) row.id,
      },
      dirtyAttachmentIds: dirtyAttachmentIds,
      blobPresent: blobPresent,
      noteFingerprints: fingerprints,
      // Discendenti tombstone una volta per giro sullo snapshot
      // locale: ogni ri-pianificazione li riusa.
      descendants: tombstoneDescendantsFromMeta(
        folders: folders,
        notes: noteMeta,
        attachments: attachments,
      ),
      metaPath: true,
      contentCache: contentCache,
    );
  }

  /// Percorso storico intero (fallback per-giro): righe complete e
  /// hash ricalcolati una volta per giro, come prima dell'impronta.
  Future<_LocalSnapshot> _loadLocalFull({
    required List<FolderRow> folders,
    required List<AttachmentRow> attachments,
    required Set<String> blobPresent,
    required Set<String> dirtyFolderIds,
    required Set<String> dirtyAttachmentIds,
  }) async {
    final notes = await _notesDao.getAllIncludingDeleted();
    final dirtyNoteIds = await _notesDao.dirtyIds();
    final fingerprints = {
      for (final r in notes) r.id: _fingerprintOf(r.content),
    };
    return _LocalSnapshot(
      folders: folders,
      attachments: attachments,
      noteMeta: [
        for (final r in notes)
          NoteMetaRow(
            id: r.id,
            title: r.title,
            folderId: r.folderId,
            isFavorite: r.isFavorite,
            isPinned: r.isPinned,
            orderIndex: r.orderIndex,
            createdAt: r.createdAt,
            updatedAt: r.updatedAt,
            deletedAt: r.deletedAt,
            dirty: dirtyNoteIds.contains(r.id),
            contentHash: fingerprints[r.id]!.hash,
            contentBytes: fingerprints[r.id]!.bytes,
          ),
      ],
      fullNotes: notes,
      dirtyFolderIds: dirtyFolderIds,
      dirtyNoteIds: dirtyNoteIds,
      dirtyAttachmentIds: dirtyAttachmentIds,
      blobPresent: blobPresent,
      noteFingerprints: fingerprints,
      descendants: tombstoneDescendants(
        folders: folders,
        notes: notes,
        attachments: attachments,
      ),
      metaPath: false,
      contentCache: {for (final r in notes) r.id: r.content},
    );
  }

  Future<Set<String>> _blobPresent(List<AttachmentRow> attachments) async {
    final blobPresent = <String>{};
    final activeAttachments = [
      for (final row in attachments)
        if (row.deletedAt == null) row,
    ];
    // Presenza blob in parallelo a blocchi: sequenziale era 2 IO per
    // allegato a ogni giro non no-op.
    for (var i = 0; i < activeAttachments.length; i += 16) {
      final chunk = activeAttachments.skip(i).take(16);
      final present = await Future.wait([
        for (final row in chunk) _adapter.hasLocalBlob(row),
      ]);
      var j = 0;
      for (final row in chunk) {
        if (present[j++]) blobPresent.add(row.id);
      }
    }
    return blobPresent;
  }

  /// Id nota il cui contenuto LOCALE snapshot serve davvero al piano:
  /// upload a contenuto locale, apply che sostituiscono una riga
  /// esistente (qualunque sorgente: il contenuto locale va caricato
  /// e verificato contro l'impronta snapshot prima di sovrascriverlo,
  /// perché un'impronta ben formata ma stantia — scrittura fuori dal
  /// DAO — farebbe credere invariata una nota editata e l'apply
  /// remoto/esterno la cancellerebbe in silenzio), copie di
  /// conflitto con perdente locale, markClean (confronto riga intera
  /// del DAO). Per upload/markClean, se i byte giusti sono già in
  /// cache download/conflitto (stesso hash = stessi byte) il
  /// contenuto locale non serve; per gli apply serve sempre come
  /// verifica, anche con i byte vincenti già scaricati.
  Set<String> _neededLocalContentIds(
    WebDavMergePlan plan, {
    required _LocalSnapshot local,
    required Map<String, String> downloadedNoteContent,
    required Map<String, String> conflictNoteContent,
  }) {
    bool cachedBytesMatch(String id, String sha256) {
      final downloaded = downloadedNoteContent[id];
      if (downloaded != null && _contentHashMatches(downloaded, sha256)) {
        return true;
      }
      final conflict = conflictNoteContent[id];
      return conflict != null && _contentHashMatches(conflict, sha256);
    }

    final ids = <String>{};
    for (final upload in plan.uploads) {
      if (upload.kind != WebDavMergeEntityKind.note) continue;
      if (local.noteFingerprints[upload.entityId]?.hash == upload.sha256 &&
          !cachedBytesMatch(upload.entityId, upload.sha256)) {
        ids.add(upload.entityId);
      }
    }
    for (final apply in plan.applyNotes) {
      // Ogni apply su riga esistente verifica il contenuto locale
      // contro l'impronta snapshot (vedi doc): mismatch al preload =
      // nota cambiata, apply saltato, impronta riparata protetta e
      // al giro dopo il planner vede la divergenza vera.
      if (local.notesById.containsKey(apply.dto.id)) {
        ids.add(apply.dto.id);
      }
    }
    for (final copy in plan.conflictCopies) {
      if (copy.contentAvailable && copy.loserSide == WebDavSide.local) {
        ids.add(copy.noteId);
      }
    }
    final resultingNotes = {
      for (final n in plan.resultingManifest.notes) n.dto.id: n,
    };
    for (final id in plan.markCleanAfterSuccess.noteIds) {
      final resulting = resultingNotes[id];
      if (resulting == null) continue;
      if (resulting.dto.deletedAt != null) {
        if (local.notesById.containsKey(id)) ids.add(id);
      } else if (local.noteFingerprints[id]?.hash == resulting.sha256 &&
          !cachedBytesMatch(id, resulting.sha256)) {
        ids.add(id);
      }
    }
    return ids;
  }

  /// Carica pigro i contenuti necessari al piano, verificati contro
  /// l'impronta snapshot. Contenuto cambiato/sparito: nota marcata
  /// cambiata, byte mai in cache; se un upload pianificato dipende
  /// da quei byte il giro aborta ripianificabile (412) invece di
  /// caricare byte diversi da quelli pianificati o sovrascrivere la
  /// modifica utente. Apply/markClean di note cambiate si saltano
  /// nei rispettivi passi, senza abortire il resto del giro.
  ///
  /// Al mismatch l'impronta salvata si ripara PRIMA del 412,
  /// protetta col contenuto corrente appena letto
  /// (`WHERE content = ?` nel DAO): un'impronta ben formata ma
  /// stantia (scrittura fuori dal DAO) altrimenti farebbe abortire
  /// ogni giro allo stesso modo fino al verificatore periodico,
  /// mentre così il retry ripianifica sull'impronta vera e
  /// converge subito. Sicuro anche per una modifica utente vera
  /// arrivata prima del preload: la riparazione scrive l'impronta
  /// del suo contenuto (o non scrive nulla se il contenuto si è
  /// mosso ancora tra lettura e riparazione), e la nota resta
  /// marcata cambiata per questo giro, mai caricata/marcata
  /// pulita con byte non pianificati.
  Future<void> _preloadPlannedNoteContents(
    WebDavMergePlan plan, {
    required _LocalSnapshot local,
    required Map<String, String> downloadedNoteContent,
    required Map<String, String> conflictNoteContent,
  }) async {
    if (!local.metaPath) return;
    final needed = _neededLocalContentIds(
      plan,
      local: local,
      downloadedNoteContent: downloadedNoteContent,
      conflictNoteContent: conflictNoteContent,
    );
    final wanted = [
      for (final id in needed)
        if (!local.contentCache.containsKey(id) &&
            !local.changedNoteIds.contains(id) &&
            local.notesById.containsKey(id))
          id,
    ];
    if (wanted.isNotEmpty) {
      final contents = await _notesDao.getContentsByIds(wanted);
      final repairs =
          <({String id, String content, NoteContentFingerprint fingerprint})>[];
      for (final id in wanted) {
        final content = contents[id];
        if (content == null) {
          local.changedNoteIds.add(id);
        } else {
          final fingerprint = _fingerprintOf(content);
          if (fingerprint != local.noteFingerprints[id]) {
            local.changedNoteIds.add(id);
            local.fingerprintMismatchIds.add(id);
            repairs.add((id: id, content: content, fingerprint: fingerprint));
          } else {
            local.contentCache[id] = content;
          }
        }
      }
      // Riparazione protetta in batch prima dell'eventuale 412 sotto
      // (vedi doc): best effort, un suo fallimento non cambia
      // l'esito del giro (nota cambiata / 412 ripianificabile) e
      // il prossimo giro riprova.
      try {
        await _notesDao.repairFingerprintsBatch(repairs, markDirty: true);
      } catch (_) {
        // Best effort dichiarato sopra.
      }
    }
    for (final upload in plan.uploads) {
      if (upload.kind == WebDavMergeEntityKind.note &&
          needed.contains(upload.entityId) &&
          local.changedNoteIds.contains(upload.entityId)) {
        throw const WebDavException(
          WebDavErrorKind.preconditionFailed,
          statusCode: 412,
          retryable: true,
        );
      }
    }
  }

  Future<WebDavOrderingSnapshot?> _localOrdering(WebDavSyncState state) async {
    final export = hooks.exportOrdering;
    if (export == null) return null;
    final data = sanitizeOrderingData(await export());
    final hash = orderingDataHash(data);
    final base = state.ordering;
    final unchanged = base != null && base.dataHash == hash;
    return WebDavOrderingSnapshot(
      version: base?.version ?? 0,
      updatedAt: unchanged ? base.updatedAt : hooks.now,
      deviceId: hooks.deviceId,
      data: data,
      dataHash: hash,
    );
  }

  // --- Remoto --------------------------------------------------------------

  Future<List<WebDavEntry>?> _propfindRoot() async {
    try {
      return await client.propfind(const [], depth: 1);
    } on WebDavException catch (e) {
      if (e.isNotFound) return null;
      rethrow;
    }
  }

  Future<List<WebDavRemoteFile>> _listRemoteFiles({
    Set<String>? onlySubs,
  }) async {
    final files = <WebDavRemoteFile>[];
    for (final sub in const ['notes', 'attachments']) {
      if (onlySubs != null && !onlySubs.contains(sub)) continue;
      try {
        final entries = await client.propfind([sub], depth: 1);
        for (final entry in entries) {
          if (entry.isCollection || entry.segments.length < 2) continue;
          files.add(
            WebDavRemoteFile(
              path: entry.segments.join('/'),
              etag: entry.etag,
              sizeBytes: entry.size,
              mtimeMillis: entry.lastModified?.millisecondsSinceEpoch,
            ),
          );
        }
      } on WebDavException catch (e) {
        if (!e.isNotFound) rethrow;
      }
    }
    return files;
  }

  Future<_ManifestFetch> _fetchManifestRaw({String? ifNoneMatch}) async {
    final fetch = _ManifestFetch();
    try {
      final download = await client.getBytes(
        WebDavClient.manifestSegments,
        maxBytes: kWebDavManifestMaxBytes,
        ifNoneMatch: ifNoneMatch,
      );
      if (download.notModified) {
        fetch.notModified = true;
        fetch.etag = download.etag;
        fetch.mainEtag = download.etag;
        return fetch;
      }
      fetch.rawBytes = download.bytes;
      fetch.rawHash = sha256Hex(download.bytes);
      fetch.etag = download.etag;
      fetch.mainRawHash = fetch.rawHash;
      fetch.mainEtag = download.etag;
    } on WebDavException catch (e) {
      if (e.isNotFound) {
        fetch.absent = true;
        fetch.mainAbsent = true;
        return fetch;
      }
      rethrow;
    }
    return fetch;
  }

  Future<_ManifestFetch> _fetchManifest({_ManifestFetch? prefetched}) async {
    final fetch = prefetched ?? await _fetchManifestRaw();
    if (fetch.rawBytes != null) {
      try {
        fetch.manifest = WebDavManifest.decode(fetch.rawBytes!);
        return fetch;
      } on WebDavException catch (e) {
        if (e.kind == WebDavErrorKind.unsupportedFormat) rethrow;
        fetch.mainUnreadable = true;
      }
    }
    // Fallback prev (§5): principale assente o illeggibile.
    try {
      final prev = await client.getBytes(
        WebDavClient.manifestPrevSegments,
        maxBytes: kWebDavManifestMaxBytes,
      );
      fetch.manifest = WebDavManifest.decode(prev.bytes);
      fetch.recoveredFromPrev = true;
      // rawHash resta quello del principale (o null se assente): la
      // rilettura pre-scrittura confronta il principale, e la catena
      // prev del nuovo manifest punta al prev usato come base logica
      // solo se il principale manca; se il principale è corrotto, il
      // nuovo manifest lo sostituisce con prev = hash del prev valido.
      if (fetch.absent) {
        fetch.rawBytes = prev.bytes;
        fetch.rawHash = sha256Hex(prev.bytes);
        fetch.etag = prev.etag;
        fetch.absent = false;
      } else {
        fetch.rawHash = sha256Hex(prev.bytes);
      }
    } on WebDavException catch (e) {
      // Solo assenza o contenuto illeggibile giustificano il fallback:
      // auth/rete/timeout/TLS/redirect/quota del prev NON vanno
      // mascherati da "manifest illeggibile/assente" (il giro deve
      // fermarsi con l'errore vero, e l'auth-blocked deve scattare).
      if (!e.isNotFound && !_isManifestDecodeError(e.kind)) rethrow;
      if (!e.isNotFound) fetch.mainUnreadable = true;
    }
    return fetch;
  }

  /// Errori di contenuto del manifest (decode/validazione/checksum):
  /// gli unici, con l'assenza, che il fallback prev può assorbire.
  static bool _isManifestDecodeError(WebDavErrorKind kind) =>
      kind == WebDavErrorKind.invalidResponse ||
      kind == WebDavErrorKind.checksumMismatch ||
      kind == WebDavErrorKind.validation;

  /// Guardia anti-regressione/fork: ogni rifiuto è
  /// [WebDavConnectError.remoteStateRegressed], così la UI offre il
  /// recupero esplicito (reset confermato dello stato base) invece
  /// di un errore generico senza via d'uscita. Mai rollback
  /// silenzioso dello stato base per far passare il giro.
  Future<void> _guardAntiRegression(
    WebDavSyncState state,
    _ManifestFetch fetch,
  ) async {
    final manifest = fetch.manifest!;
    final seenGeneration = state.manifestGeneration;
    if (seenGeneration == null) return;
    if (manifest.generation < seenGeneration &&
        !(fetch.recoveredFromPrev &&
            manifest.generation == seenGeneration - 1)) {
      // Il prev è per costruzione una generazione indietro: recuperarlo
      // quando il principale è illeggibile non è una regressione.
      throw const WebDavConnectException(
        WebDavConnectError.remoteStateRegressed,
      );
    }
    // Recovery da prev fatto da un peer: il nuovo main ha
    // prev = prev del main corrotto (che questo dispositivo aveva
    // visto), non prev = main visto. È riconoscibile in modo preciso
    // dall'hash prev memorizzato; senza quel dato (stati vecchi) una
    // generation più alta non è un rollback e la guardia massa resta
    // a protezione delle cancellazioni.
    final peerRecovery =
        state.manifestPrevHash != null &&
        manifest.prevManifestSha256 == state.manifestPrevHash;
    if (manifest.generation == seenGeneration) {
      final seenHash = state.manifestHash;
      if (seenHash != null &&
          !fetch.recoveredFromPrev &&
          fetch.rawHash != seenHash &&
          !peerRecovery) {
        // Stessa generazione, contenuto diverso e catena non da
        // recovery: fork o riscrittura.
        throw const WebDavConnectException(
          WebDavConnectError.remoteStateRegressed,
        );
      }
      final seenGeneratedAt = state.manifestGeneratedAt;
      if (seenGeneratedAt != null &&
          manifest.generatedAt < seenGeneratedAt &&
          !peerRecovery &&
          !fetch.recoveredFromPrev) {
        // Recovery a pari generazione: chi ha recuperato dal prev
        // riscrive la stessa generazione con il PROPRIO orologio, che
        // può essere indietro rispetto a chi aveva visto il main
        // corrotto. La catena prev già verificata è la prova, il
        // timestamp non deve bloccare la convergenza per sempre.
        throw const WebDavConnectException(
          WebDavConnectError.remoteStateRegressed,
        );
      }
    }
    // Solo +1: +2 è anche la normale progressione di un peer che ha
    // scritto due volte, e non va bloccata (salti >+1 non verificati).
    // prevHash null con generation vista > 1 è uno stato legacy senza
    // il campo: invariato, niente verifica (guardia massa a protezione).
    // Ma con generation vista == 1 prevHash null è la forma normale
    // (il primo manifest non ha prev), non un legacy: senza questa
    // condizione un fork gen 2 costruito su un gen 1 riscritto
    // passava senza verifica.
    if (manifest.generation == seenGeneration + 1 &&
        state.manifestHash != null &&
        manifest.prevManifestSha256 != state.manifestHash &&
        !fetch.recoveredFromPrev &&
        !peerRecovery &&
        (state.manifestPrevHash != null || seenGeneration == 1)) {
      // Seconda scrittura dopo un recovery da prev di un peer
      // indietro: il recovery riscrive il main con prev = prev del
      // main visto (riconosciuto sopra), poi un altro dispositivo
      // sincronizza e scrive ancora. Per chi ha visto solo il main
      // originale, questa generazione+1 ha prev ignoto e sembra un
      // fork. Si verifica la catena sul prev file: deve essere
      // esattamente il manifest puntato da prevManifestSha256, dello
      // stesso vault, generazione precedente, e ancorato al prev del
      // main visto (è il recovery). Solo allora si converge.
      if (!await _isPeerRecoveryChain(state, manifest)) {
        throw const WebDavConnectException(
          WebDavConnectError.remoteStateRegressed,
        );
      }
    }
  }

  Future<bool> _isPeerRecoveryChain(
    WebDavSyncState state,
    WebDavManifest manifest,
  ) async {
    // Senza prevHash visto (generation 1: il primo manifest non ha
    // prev) non esiste ancoraggio per una catena di recovery: un prev
    // file gen 1 con prev null coinciderebbe con qualunque gen 1
    // riscritto, cioè esattamente il fork da rifiutare.
    if (state.manifestPrevHash == null) return false;
    try {
      final prev = await client.getBytes(
        WebDavClient.manifestPrevSegments,
        maxBytes: kWebDavManifestMaxBytes,
      );
      if (sha256Hex(prev.bytes) != manifest.prevManifestSha256) {
        return false;
      }
      final prevManifest = WebDavManifest.decode(prev.bytes);
      return prevManifest.vaultId == manifest.vaultId &&
          prevManifest.generation == manifest.generation - 1 &&
          prevManifest.prevManifestSha256 == state.manifestPrevHash;
    } on WebDavException catch (e) {
      // Catena non verificabile per assenza/contenuto = fork; ma
      // auth/rete/timeout non vanno mascherati da checksumMismatch.
      if (!e.isNotFound && !_isManifestDecodeError(e.kind)) rethrow;
      return false;
    }
  }

  Future<WebDavServerCapabilities> _refreshCapabilities(
    WebDavSyncState state,
    bool folderExists,
  ) async {
    final previous = state.capabilities;
    int? quotaUsed = previous?.quotaUsedBytes;
    int? quotaAvailable = previous?.quotaAvailableBytes;
    try {
      final quota = await client.quota();
      quotaUsed = quota.usedBytes ?? quotaUsed;
      quotaAvailable = quota.availableBytes ?? quotaAvailable;
    } on WebDavException catch (e) {
      if (e.kind == WebDavErrorKind.authentication ||
          e.kind == WebDavErrorKind.forbidden) {
        rethrow;
      }
    }
    // Test reale una volta (§10); su server in sola lettura fallisce
    // con forbidden e il giro si ferma con errore chiaro.
    final preconditions =
        previous?.preconditionsSupported ?? await client.verifyPreconditions();
    return WebDavServerCapabilities(
      preconditionsSupported: preconditions,
      quotaUsedBytes: quotaUsed,
      quotaAvailableBytes: quotaAvailable,
      checkedAtMillis: hooks.now,
    );
  }

  // --- Download/applicazione ----------------------------------------------

  Future<({List<int> bytes, String? etag})> _downloadNoteBytes(
    WebDavDownload download,
  ) async {
    final got = await client.getBytes(
      pathSegments(download.path),
      maxBytes: kWebDavNoteMaxBytes,
    );
    return (bytes: got.bytes, etag: got.etag);
  }

  /// Fissa il fingerprint dei byte appena verificati per la guardia
  /// pre-MOVE: stat immediato, validato contro ETag e dimensione del
  /// GET di verifica. Se il file è già cambiato (sparito, dimensione
  /// diversa, ETag diverso da quello scaricato) è una mutazione
  /// successiva alla verifica: 412 e giro ripianificato, mai
  /// adottare il nuovo stato come pianificato. Lo stat immediato
  /// (invece del solo ETag GET) tiene il fingerprint nella forma
  /// PROPFIND che la guardia confronterà, e copre i server senza
  /// ETag nel GET con dimensione verificata + mtime.
  Future<void> _pinVerifiedFingerprint(
    Map<String, WebDavRemoteFile> pending,
    String path, {
    required String? etag,
    required int sizeBytes,
  }) async {
    final stat = await client.stat(pathSegments(path));
    final diverged =
        stat == null ||
        (stat.size != null && stat.size != sizeBytes) ||
        (etag != null && stat.etag != null && !sameETag(etag, stat.etag));
    if (diverged) {
      throw const WebDavException(
        WebDavErrorKind.preconditionFailed,
        statusCode: 412,
        retryable: true,
      );
    }
    pending[path] = WebDavRemoteFile(
      path: path,
      etag: stat.etag ?? etag,
      sizeBytes: sizeBytes,
      mtimeMillis: stat.lastModified?.millisecondsSinceEpoch,
    );
  }

  String _decodeNote(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const WebDavException(WebDavErrorKind.validation);
    }
  }

  Future<
    ({
      int count,
      Map<String, ({String hash, int size, String content, bool hadBom})>
      mismatches,
      bool replanNeeded,
    })
  >
  _executeDownloads(
    WebDavMergePlan plan, {
    required _LocalSnapshot local,
    required WebDavManifestSnapshot snapshot,
    required Map<String, String> downloadedNoteContent,
    required Map<String, String> conflictNoteContent,
    required Set<String> blockedExternalNoteIds,
    required Set<String> blockedExternalAttachmentIds,
    required Map<String, String> verifiedHashes,
    required Map<String, int> verifiedSizes,
    required Map<String, WebDavRemoteFile> pendingVerifiedFingerprints,
    required Set<String> bomDownloadedNoteIds,
  }) async {
    var count = 0;
    var replanNeeded = false;
    final mismatches =
        <String, ({String hash, int size, String content, bool hadBom})>{};
    bool isNoteDownload(WebDavDownload d) =>
        d.kind == WebDavMergeEntityKind.note &&
        (d.reason == WebDavDownloadReason.remoteContent ||
            d.reason == WebDavDownloadReason.remoteConflictCopy);
    var index = 0;
    while (index < plan.downloads.length) {
      final download = plan.downloads[index];
      if (isNoteDownload(download)) {
        // Segmento consecutivo di note: parallelo max 3, stesso id
        // sequenziale nel suo gruppo, esiti applicati in ordine di
        // piano e primo errore in ordine di piano. Memoria limitata
        // a 3 corpi nota (tetto per nota invariato), niente copie
        // oltre quelle già previste dal percorso sequenziale.
        var end = index;
        while (end < plan.downloads.length &&
            isNoteDownload(plan.downloads[end])) {
          end++;
        }
        final segment = plan.downloads.sublist(index, end);
        // Overlay dei contenuti già scaricati: un duplicato stesso
        // id nel segmento vede l'esito del primo come nel percorso
        // sequenziale, senza toccare la mappa vera prima dell'apply
        // ordinato (switch/errore = esiti scartati).
        final knownContent = {...downloadedNoteContent};
        final outcomes =
            await _runParallelGrouped<WebDavDownload, _NoteDownloadOutcome>(
              segment,
              (d) => d.entityId,
              (d) async {
                _checkCurrent();
                if (knownContent.containsKey(d.entityId) &&
                    d.reason == WebDavDownloadReason.remoteContent) {
                  return (
                    count: 0,
                    blocked: false,
                    mismatch: null,
                    content: null,
                    conflict: false,
                    pending: null,
                    hash: null,
                    size: null,
                    hadBom: false,
                  );
                }
                final got = await _downloadNoteBytes(d);
                final bytes = got.bytes;
                final hash = sha256Hex(bytes);
                final String content;
                try {
                  content = _decodeNote(bytes);
                } on WebDavException {
                  // Non UTF-8 (esterna o da manifest): blocco entità
                  // e replan, mai lossy né aborto del giro.
                  return (
                    count: 1,
                    blocked: true,
                    mismatch: null,
                    content: null,
                    conflict: false,
                    pending: null,
                    hash: null,
                    size: null,
                    hadBom: false,
                  );
                }
                if (d.expectedSha256 != null && hash != d.expectedSha256) {
                  final pending = <String, WebDavRemoteFile>{};
                  await _pinVerifiedFingerprint(
                    pending,
                    d.path,
                    etag: got.etag,
                    sizeBytes: bytes.length,
                  );
                  knownContent[d.entityId] = content;
                  return (
                    count: 1,
                    blocked: false,
                    mismatch: (
                      hash: hash,
                      size: bytes.length,
                      content: content,
                      hadBom: _hasUtf8Bom(bytes),
                    ),
                    content: null,
                    conflict: false,
                    pending: pending.entries.firstOrNull,
                    hash: hash,
                    size: bytes.length,
                    hadBom: _hasUtf8Bom(bytes),
                  );
                }
                if (d.reason == WebDavDownloadReason.remoteContent) {
                  knownContent[d.entityId] = content;
                }
                return (
                  count: 1,
                  blocked: false,
                  mismatch: null,
                  content: content,
                  conflict: d.reason == WebDavDownloadReason.remoteConflictCopy,
                  pending: null,
                  hash: hash,
                  size: bytes.length,
                  hadBom: _hasUtf8Bom(bytes),
                );
              },
            );
        _checkCurrent();
        for (var i = 0; i < segment.length; i++) {
          final outcome = outcomes[i];
          if (outcome.error != null) {
            Error.throwWithStackTrace(outcome.error!, outcome.trace!);
          }
          if (!outcome.ran) continue;
          final value = outcome.value!;
          count += value.count;
          if (value.blocked &&
              blockedExternalNoteIds.add(segment[i].entityId)) {
            replanNeeded = true;
          }
          if (value.mismatch != null) {
            mismatches[segment[i].entityId] = value.mismatch!;
          }
          if (value.pending != null) {
            pendingVerifiedFingerprints[value.pending!.key] =
                value.pending!.value;
          }
          if (value.content != null) {
            if (value.hash != null && value.size != null) {
              _seedFingerprint(
                value.content!,
                value.hash!,
                value.size!,
                hadBom: value.hadBom,
              );
            }
            if (value.conflict) {
              conflictNoteContent[segment[i].entityId] = value.content!;
            } else {
              if (value.hadBom) {
                bomDownloadedNoteIds.add(segment[i].entityId);
              }
              downloadedNoteContent[segment[i].entityId] = value.content!;
            }
          }
        }
        index = end;
        continue;
      }
      index++;
      switch (download.reason) {
        case WebDavDownloadReason.externalVerification:
          break; // già fatto nel pre-pass
        case WebDavDownloadReason.remoteAttachment:
          // Placeholder: i byte arrivano da auto-download/manuale via
          // transfer service, non bloccano il giro (§6.7).
          break;
        case WebDavDownloadReason.remoteContent:
        case WebDavDownloadReason.remoteConflictCopy:
          if (download.kind == WebDavMergeEntityKind.attachment) {
            // Allegati sequenziali in posizione: download/verify
            // ingeriscono nello store, race sha/store fuori dal
            // parallelismo.
            _checkCurrent();
            // Blob perdente da preservare: scaricato e verificato
            // nello store prima di qualsiasi sovrascrittura (§7).
            final copy = plan.attachmentConflictCopies
                .where((c) => c.attachmentId == download.entityId)
                .firstOrNull;
            final remote = snapshot.attachments
                .where((a) => a.dto.id == download.entityId)
                .firstOrNull;
            final template = copy != null
                ? AttachmentRow(
                    id: copy.attachmentId,
                    name: copy.name,
                    folderId: copy.folderId,
                    kind: copy.kind,
                    mime: copy.mime,
                    sizeBytes: copy.sizeBytes,
                    sha256: copy.sha256,
                    isFavorite: false,
                    isPinned: false,
                    createdAt: hooks.now,
                    updatedAt: hooks.now,
                    deletedAt: null,
                    uploadState: 0,
                  )
                : remote == null
                ? null
                : attachmentDtoToRow(remote.dto, uploadState: 0);
            if (template == null) {
              throw const WebDavException(WebDavErrorKind.validation);
            }
            if (!await _store.exists(template.sha256)) {
              try {
                await _adapter.download(template, remotePath: download.path);
              } on WebDavException catch (e) {
                if (e.kind != WebDavErrorKind.checksumMismatch &&
                    e.kind != WebDavErrorKind.validation) {
                  rethrow;
                }
                // Checksum diverso dal manifest: hash reale via
                // verifyExternal e replan (tetto 3 pass come le
                // note); incoerente col MIME = blocco entità.
                final verified = await _adapter.verifyExternal(
                  download.path,
                  attachmentId: download.entityId,
                  mime: template.mime,
                );
                if (!verified.stored || verified.mime != template.mime) {
                  if (blockedExternalAttachmentIds.add(download.entityId)) {
                    replanNeeded = true;
                  }
                } else {
                  verifiedHashes[download.entityId] = verified.sha256;
                  verifiedSizes[download.entityId] = verified.sizeBytes;
                  await _pinVerifiedFingerprint(
                    pendingVerifiedFingerprints,
                    download.path,
                    etag: verified.etag,
                    sizeBytes: verified.sizeBytes,
                  );
                  replanNeeded = true;
                }
              }
              count++;
            }
          }
      }
    }
    return (count: count, mismatches: mismatches, replanNeeded: replanNeeded);
  }

  /// Ripresa primo sync interrotto: ogni file remoto è temp oppure
  /// corrisponde a una riga locale attiva con stesso hash/dimensione.
  /// Per le note basta l'impronta snapshot: nessun contenuto locale
  /// caricato per confrontare i byte remoti.
  Future<bool> _isResumableFirstSync(
    List<WebDavRemoteFile> remoteFiles,
    _LocalSnapshot local,
  ) async {
    final notesById = local.notesById;
    final attachmentsById = local.attachmentsById;
    for (final file in remoteFiles) {
      if (file.path.contains('.scripta-tmp-')) continue;
      final segments = file.path.split('/');
      if (segments.length != 2) return false;
      final dot = segments[1].lastIndexOf('.');
      if (dot <= 0) return false;
      final id = segments[1].substring(0, dot);
      if (segments[0] == 'notes') {
        final row = notesById[id];
        if (row == null || row.deletedAt != null) return false;
        final bytes = await client
            .getBytes(pathSegments(file.path), maxBytes: kWebDavNoteMaxBytes)
            .then((d) => d.bytes);
        if (sha256Hex(bytes) != local.noteFingerprints[row.id]?.hash) {
          return false;
        }
      } else if (segments[0] == 'attachments') {
        final row = attachmentsById[id];
        if (row == null || row.deletedAt != null) return false;
        if (file.sizeBytes != null && file.sizeBytes != row.sizeBytes) {
          return false;
        }
        // Dimensione uguale non basta: un blob estraneo a pari
        // dimensione non deve essere adottato come nostro nella
        // ripresa. Hash verificato via verifyExternal, come le note.
        final verified = await _adapter.verifyExternal(
          file.path,
          attachmentId: row.id,
          mime: row.mime,
        );
        if (!verified.stored ||
            verified.mime != row.mime ||
            verified.sha256 != row.sha256 ||
            verified.sizeBytes != row.sizeBytes) {
          return false;
        }
      } else {
        return false;
      }
    }
    return true;
  }

  String _finalNoteContent(
    String noteId, {
    required String? expectedSha256,
    required _LocalSnapshot local,
    required Map<String, String> downloadedNoteContent,
    required Map<String, String> conflictNoteContent,
  }) {
    // Scelta per hash atteso dal piano: in cache possono coesistere
    // contenuto locale snapshot (caricato pigro e verificato contro
    // l'impronta), vincente scaricato e perdente da preservare.
    final snapshotContent = local.contentCache[noteId];
    if (snapshotContent != null &&
        (expectedSha256 == null ||
            local.noteFingerprints[noteId]?.hash == expectedSha256)) {
      return snapshotContent;
    }
    final candidates = <String?>[
      snapshotContent,
      downloadedNoteContent[noteId],
      conflictNoteContent[noteId],
    ];
    for (final candidate in candidates) {
      if (candidate == null) continue;
      if (expectedSha256 == null ||
          _contentHashMatches(candidate, expectedSha256)) {
        return candidate;
      }
    }
    throw const WebDavException(WebDavErrorKind.localError);
  }

  Future<({List<String> conflictCopyIds, Set<String> bomAppliedNoteIds})>
  _applyPlan(
    WebDavMergePlan plan, {
    required _LocalSnapshot local,
    required Map<String, String> downloadedNoteContent,
    required Map<String, String> conflictNoteContent,
    required Set<String> uploadedAttachmentIds,
    required Set<String> bomDownloadedNoteIds,
  }) async {
    final localNotes = local.notesById;
    final localFolders = local.foldersById;
    final localAttachments = local.attachmentsById;
    // Contenuti necessari verificati PRIMA della transazione.
    await _preloadPlannedNoteContents(
      plan,
      local: local,
      downloadedNoteContent: downloadedNoteContent,
      conflictNoteContent: conflictNoteContent,
    );
    final db = await AppDatabase.instance.db;
    final conflictCopyIds = <String>[];
    final bomAppliedNoteIds = <String>{};
    await db.transaction((txn) async {
      _checkCurrent();
      // Apply stale (P0): il piano è calcolato su uno snapshot; una
      // modifica utente arrivata DURANTE il giro (download/upload
      // allegati) non deve essere sovrascritta pulita dall'apply.
      // Dentro la transazione si rileggono le righe correnti: se
      // differiscono dallo snapshot (o sono apparse/sparite), quell'
      // apply si salta e la riga resta dirty: la base avanza al
      // manifest, quindi il giro di recupero la tratta come
      // divergenza locale e la propaga/confligge correttamente.
      Future<Map<String, Map<String, Object?>>> currentRows(
        String table,
        Iterable<String> ids,
      ) async {
        final list = ids.toSet().toList();
        final result = <String, Map<String, Object?>>{};
        for (var i = 0; i < list.length; i += 400) {
          final chunk = list.skip(i).take(400).toList();
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await txn.rawQuery(
            'SELECT * FROM $table WHERE id IN ($placeholders)',
            chunk,
          );
          for (final row in rows) {
            result[row['id'] as String] = row;
          }
        }
        return result;
      }

      bool stale(
        Map<String, Object?>? snapshot,
        Map<String, Object?>? current, {
        Set<String> ignore = const {'dirty'},
      }) {
        if (snapshot == null || current == null) {
          return snapshot != null || current != null;
        }
        for (final key in snapshot.keys) {
          if (ignore.contains(key)) continue;
          if (snapshot[key] != current[key]) return true;
        }
        return false;
      }

      final currentFolders = await currentRows('folders', [
        for (final dto in plan.applyFolders) dto.id,
      ]);
      final noteIdsToCheck = [
        for (final apply in plan.applyNotes) apply.dto.id,
        for (final copy in plan.conflictCopies) copy.noteId,
      ];
      // Stale-check note su metadati + contenuto verificato: nel
      // percorso metadati si rileggono metadati, impronta E contenuto
      // delle righe esistenti che l'apply sostituirebbe (o di cui si
      // preserva la copia locale), e l'impronta ricalcolata dal
      // contenuto corrente deve coincidere con quella snapshot. La
      // sola impronta salvata non basta: ben formata ma stantia
      // (scrittura fuori dal DAO, prima del giro o dopo il download)
      // nasconderebbe un edit locale che l'apply remoto/esterno
      // sovrascriverebbe in silenzio. Mismatch = apply saltato e
      // impronta riparata protetta qui in transazione, così il giro
      // dopo il planner vede la divergenza vera e confligge. Nel
      // fallback per-giro resta il confronto storico riga intera.
      final currentNoteMeta = <String, NoteMetaRow>{};
      final currentNoteContents = <String, String>{};
      final contentMismatchIds = <String>{};
      Map<String, Map<String, Object?>> currentNotes = const {};
      if (local.metaPath) {
        final list = noteIdsToCheck.toSet().toList();
        for (var i = 0; i < list.length; i += 400) {
          final chunk = list.skip(i).take(400).toList();
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await txn.rawQuery(
            'SELECT id, title, folder_id, is_favorite, is_pinned, '
            'order_index, created_at, updated_at, deleted_at, dirty, '
            '$noteContentHashColumn, $noteContentBytesColumn '
            'FROM notes WHERE id IN ($placeholders)',
            chunk,
          );
          for (final row in rows) {
            final meta = NoteMetaRow.fromMap(row);
            currentNoteMeta[meta.id] = meta;
          }
        }
        final existingIds = [
          for (final id in list)
            if (localNotes[id] != null && currentNoteMeta[id] != null) id,
        ];
        for (var i = 0; i < existingIds.length; i += 400) {
          final chunk = existingIds.skip(i).take(400).toList();
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await txn.rawQuery(
            'SELECT id, content FROM notes WHERE id IN ($placeholders)',
            chunk,
          );
          for (final row in rows) {
            currentNoteContents[row['id'] as String] = row['content'] as String;
          }
        }
        // Verifica contenuto + riparazione protetta dei mismatch,
        // nella stessa transazione dell'apply: la guardia
        // `content = ?` impedisce di coprire un edit ulteriore, e
        // la nota resta marcata cambiata per markClean/upload.
        final repairBatch = txn.batch();
        var repairs = 0;
        for (final id in existingIds) {
          final currentContent = currentNoteContents[id];
          if (currentContent == null) continue;
          final fingerprint = _fingerprintOf(currentContent);
          if (fingerprint != local.noteFingerprints[id]) {
            contentMismatchIds.add(id);
            local.changedNoteIds.add(id);
            local.fingerprintMismatchIds.add(id);
            repairBatch.rawUpdate(
              'UPDATE notes SET $noteContentHashColumn = ?, '
              '$noteContentBytesColumn = ?, dirty = 1 '
              'WHERE id = ? AND content = ?',
              [fingerprint.hash, fingerprint.bytes, id, currentContent],
            );
            repairs++;
          }
        }
        if (repairs > 0) await repairBatch.commit(noResult: true);
      } else {
        currentNotes = await currentRows('notes', noteIdsToCheck);
      }
      final currentAttachments = await currentRows('attachments', [
        for (final apply in plan.applyAttachments) apply.dto.id,
      ]);
      bool folderStale(String id) => stale(
        localFolders[id]?.toMap(),
        currentFolders[id],
        ignore: const {'dirty', 'is_expanded', 'order_index'},
      );
      final fullNotesById = {for (final r in local.fullNotes) r.id: r};
      bool noteStale(String id) {
        // Contenuto cambiato al caricamento pigro o alla verifica
        // in transazione (impronta stantia): stale a prescindere da
        // cosa dicono metadati e impronta salvata.
        if (local.changedNoteIds.contains(id) ||
            contentMismatchIds.contains(id)) {
          return true;
        }
        if (!local.metaPath) {
          return stale(fullNotesById[id]?.toMap(), currentNotes[id]);
        }
        final snapshot = localNotes[id];
        final current = currentNoteMeta[id];
        if (snapshot == null || current == null) {
          return snapshot != null || current != null;
        }
        // Metadati: tutti tranne dirty (come il confronto storico,
        // che ignorava dirty: una modifica utente muove anche
        // updated_at/contenuto, quindi resta rilevata).
        if (snapshot.title != current.title ||
            snapshot.folderId != current.folderId ||
            snapshot.isFavorite != current.isFavorite ||
            snapshot.isPinned != current.isPinned ||
            snapshot.orderIndex != current.orderIndex ||
            snapshot.createdAt != current.createdAt ||
            snapshot.updatedAt != current.updatedAt ||
            snapshot.deletedAt != current.deletedAt) {
          return true;
        }
        final snapshotFingerprint = local.noteFingerprints[id];
        // Contenuto corrente già verificato sopra contro l'impronta
        // snapshot (mismatch già stale): resta da confrontare
        // l'impronta salvata corrente, che un edit via DAO durante
        // il giro avrebbe aggiornato insieme al contenuto.
        final currentContent = currentNoteContents[id];
        if (currentContent == null || snapshotFingerprint == null) {
          return true;
        }
        if (_fingerprintOf(currentContent) != snapshotFingerprint) {
          return true;
        }
        final currentFingerprint = current.fingerprint;
        return currentFingerprint != null &&
            currentFingerprint != snapshotFingerprint;
      }

      bool attachmentStale(String id) => stale(
        localAttachments[id]?.toMap(),
        currentAttachments[id],
        ignore: const {'dirty', 'upload_state'},
      );

      await _foldersDao.upsertCleanBatch([
        for (final dto in plan.applyFolders)
          if (!folderStale(dto.id)) folderDtoToRow(dto),
      ], executor: txn);

      final noteRows = <NoteRow>[];
      final noteRowFingerprints = <String, NoteContentFingerprint>{};
      for (final apply in plan.applyNotes) {
        if (noteStale(apply.dto.id)) continue;
        // Contenuto locale solo dalla cache snapshot verificata
        // (dto.content del piano può essere vuoto nel percorso
        // metadati e non fa mai fede).
        final content = switch (apply.contentSource) {
          WebDavContentSource.local =>
            local.contentCache[apply.dto.id] ??
                (throw const WebDavException(WebDavErrorKind.checksumMismatch)),
          WebDavContentSource.remoteManifest ||
          WebDavContentSource.externalFile =>
            downloadedNoteContent[apply.dto.id] ??
                // Contenuto già locale con lo stesso hash (es. manifest
                // riscritto da recovery prev): nessun download era
                // necessario, il contenuto locale è quello giusto.
                (local.noteFingerprints[apply.dto.id]?.hash ==
                            apply.contentHash &&
                        local.contentCache[apply.dto.id] != null
                    ? local.contentCache[apply.dto.id]!
                    : throw const WebDavException(
                        WebDavErrorKind.checksumMismatch,
                      )),
          WebDavContentSource.tombstone =>
            local.contentCache[apply.dto.id] ??
                // Nota locale esistente senza contenuto snapshot in
                // cache: mai tombstonare svuotandola, meglio abortire.
                (localNotes.containsKey(apply.dto.id)
                    ? throw const WebDavException(
                        WebDavErrorKind.checksumMismatch,
                      )
                    : ''),
          WebDavContentSource.none => throw const WebDavException(
            WebDavErrorKind.checksumMismatch,
          ),
        };
        final fingerprint = _fingerprintOf(content);
        // Hash atteso grezzo col BOM accettato se il contenuto è il
        // suo decode senza BOM: l'impronta persistita resta quella
        // del testo salvato, mai quella dei byte grezzi.
        if (apply.dto.deletedAt == null &&
            !_contentHashMatches(content, apply.contentHash)) {
          throw const WebDavException(WebDavErrorKind.checksumMismatch);
        }
        noteRows.add(noteDtoToRow(apply.dto, content));
        // Contenuto scaricato con BOM applicato come vincente:
        // manifest/base restano sull'hash grezzo col BOM, impronta
        // locale sul testo senza BOM. La riga resta dirty così il
        // giro dopo carica il testo normalizzato; pulita, il no-op
        // a manifest invariato nasconderebbe la divergenza e un
        // edit remoto successivo la tratterebbe come divergenza
        // locale vera (copia di conflitto spuria).
        if (apply.dto.deletedAt == null &&
            apply.contentSource != WebDavContentSource.local &&
            apply.contentSource != WebDavContentSource.tombstone &&
            bomDownloadedNoteIds.contains(apply.dto.id) &&
            downloadedNoteContent[apply.dto.id] == content) {
          bomAppliedNoteIds.add(apply.dto.id);
        }
        // Impronta già verificata qui: il DAO non ri-hasha il
        // contenuto applicato. Per un tombstone il contenuto è
        // quello locale preservato e l'impronta è la sua.
        noteRowFingerprints[apply.dto.id] = fingerprint;
      }

      // Copie di conflitto note: dirty, deduplicate, mai doppie.
      final copyRows = <NoteRow>[];
      final copyRowFingerprints = <String, NoteContentFingerprint>{};
      for (final copy in plan.conflictCopies) {
        if (!copy.contentAvailable) continue;
        // Perdente locale cambiata durante il giro: l'apply è saltato
        // e la versione corrente è preservata; la copia dello snapshot
        // vecchio sarebbe rumore, il replan la rivaluta.
        if (copy.loserSide == WebDavSide.local && noteStale(copy.noteId)) {
          continue;
        }
        final content = switch (copy.loserSide) {
          WebDavSide.local => local.contentCache[copy.noteId],
          WebDavSide.remote =>
            conflictNoteContent[copy.noteId] ??
                downloadedNoteContent[copy.noteId],
          WebDavSide.external =>
            downloadedNoteContent[copy.noteId] ??
                conflictNoteContent[copy.noteId],
        };
        if (content == null ||
            !_contentHashMatches(content, copy.contentHash)) {
          throw const WebDavException(WebDavErrorKind.checksumMismatch);
        }
        final title =
            '${copy.title} (conflitto ${_conflictDate(copy.contentUpdatedAt)})';
        final existing = await txn.rawQuery(
          'SELECT id FROM notes WHERE deleted_at IS NULL AND title = ? '
          'AND content = ? AND folder_id IS ? LIMIT 1',
          [title, content, copy.folderId],
        );
        if (existing.isNotEmpty) {
          conflictCopyIds.add(existing.first['id'] as String);
          continue;
        }
        final id = _uuid.v4();
        conflictCopyIds.add(id);
        copyRows.add(
          NoteRow(
            id: id,
            title: title,
            content: content,
            folderId: copy.folderId,
            isFavorite: false,
            isPinned: false,
            orderIndex: 0,
            createdAt: copy.contentUpdatedAt,
            updatedAt: hooks.now,
            deletedAt: null,
          ),
        );
        copyRowFingerprints[id] = _fingerprintOf(content);
      }
      await _notesDao.upsertCleanBatch(
        noteRows,
        executor: txn,
        dirtyIds: bomAppliedNoteIds,
        verifiedFingerprints: noteRowFingerprints,
      );
      await _notesDao.upsertCleanBatch(
        copyRows,
        executor: txn,
        dirtyIds: {for (final r in copyRows) r.id},
        verifiedFingerprints: copyRowFingerprints,
      );

      final attachmentRows = <AttachmentRow>[];
      for (final apply in plan.applyAttachments) {
        if (attachmentStale(apply.dto.id)) continue;
        final existing = localAttachments[apply.dto.id];
        // Solo length: null per assente/symlink come exists, metà IO
        // dentro la transazione di applicazione.
        final blobHere =
            await _store.length(apply.dto.sha256) == apply.dto.sizeBytes;
        attachmentRows.add(
          attachmentDtoToRow(
            apply.dto,
            // 0 = blob sul server (placeholder scaricabile) o già locale;
            // 1 solo se il blob locale deve ancora partire e non è
            // stato caricato in questo giro.
            uploadState:
                blobHere &&
                    existing != null &&
                    existing.uploadState == 1 &&
                    !uploadedAttachmentIds.contains(apply.dto.id) &&
                    apply.blobMissing
                ? 1
                : 0,
          ),
        );
      }
      final attachmentCopyRows = <AttachmentRow>[];
      for (final copy in plan.attachmentConflictCopies) {
        if (!copy.contentAvailable) continue;
        if (!await _store.exists(copy.sha256)) {
          throw const WebDavException(WebDavErrorKind.checksumMismatch);
        }
        final existing = await txn.rawQuery(
          'SELECT id FROM attachments WHERE deleted_at IS NULL '
          'AND sha256 = ? AND name = ? AND folder_id IS ? AND id != ? '
          'LIMIT 1',
          [copy.sha256, copy.name, copy.folderId, copy.attachmentId],
        );
        if (existing.isNotEmpty) continue;
        attachmentCopyRows.add(
          AttachmentRow(
            id: _uuid.v4(),
            name: copy.name,
            folderId: copy.folderId,
            kind: copy.kind,
            mime: copy.mime,
            sizeBytes: copy.sizeBytes,
            sha256: copy.sha256,
            isFavorite: false,
            isPinned: false,
            createdAt: hooks.now,
            updatedAt: hooks.now,
            deletedAt: null,
            uploadState: 1,
          ),
        );
      }
      await _attachmentsDao.upsertCleanBatch(attachmentRows, executor: txn);
      await _attachmentsDao.upsertCleanBatch(
        attachmentCopyRows,
        executor: txn,
        dirtyIds: {for (final r in attachmentCopyRows) r.id},
      );
    });
    return (
      conflictCopyIds: conflictCopyIds,
      bomAppliedNoteIds: bomAppliedNoteIds,
    );
  }

  static String _conflictDate(int millis) {
    final d = DateTime.fromMillisecondsSinceEpoch(millis);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} '
        '${two(d.hour)}:${two(d.minute)}';
  }

  Future<void> _markCleanAndPurge(
    WebDavMergePlan plan, {
    required _LocalSnapshot local,
    required Map<String, String> downloadedNoteContent,
    required Map<String, String> conflictNoteContent,
    required Set<String> uploadedAttachmentIds,
    required Set<String> keepDirtyNoteIds,
    required DatabaseExecutor executor,
  }) async {
    final localAttachments = local.attachmentsById;
    final resultingNotes = {
      for (final n in plan.resultingManifest.notes) n.dto.id: n,
    };
    final resultingFolders = {
      for (final f in plan.resultingManifest.folders) f.dto.id: f.dto,
    };
    final resultingAttachments = {
      for (final a in plan.resultingManifest.attachments) a.dto.id: a.dto,
    };

    // Solo righe ancora identiche a quelle pianificate: markSynced dei
    // DAO confronta l'intera riga, una modifica durante il giro resta
    // dirty e parte al giro di recupero.
    await _foldersDao.markSynced([
      for (final id in plan.markCleanAfterSuccess.folderIds)
        if (resultingFolders[id] case final dto?) folderDtoToRow(dto),
    ], executor: executor);
    await _notesDao.markSynced([
      for (final id in plan.markCleanAfterSuccess.noteIds)
        // Nota cambiata durante il giro prima del caricamento pigro:
        // resta dirty e parte al giro di recupero, mai marcata
        // pulita con contenuto non suo. (Cambiata dopo il
        // caricamento: la protegge il confronto riga intera DAO.)
        // Note BOM applicate in questo giro: restano dirty per la
        // normalizzazione al giro dopo, mai marcate pulite qui.
        if (!local.changedNoteIds.contains(id) &&
            !keepDirtyNoteIds.contains(id))
          if (resultingNotes[id] case final n?)
            noteDtoToRow(
              n.dto,
              n.dto.deletedAt != null
                  ? (local.contentCache[id] ?? '')
                  : _finalNoteContent(
                      id,
                      expectedSha256: n.sha256,
                      local: local,
                      downloadedNoteContent: downloadedNoteContent,
                      conflictNoteContent: conflictNoteContent,
                    ),
            ),
    ], executor: executor);
    await _attachmentsDao.markSynced([
      for (final id in plan.markCleanAfterSuccess.attachmentIds)
        if (resultingAttachments[id] case final dto?)
          attachmentDtoToRow(
            dto,
            uploadState: localAttachments[id]?.uploadState ?? 0,
          ),
    ], executor: executor);

    await _foldersDao.purgeTombstonesByIds(
      plan.purgeLocalTombstonesAfterSuccess.folderIds,
      executor: executor,
    );
    await _notesDao.purgeTombstonesByIds(
      plan.purgeLocalTombstonesAfterSuccess.noteIds,
      executor: executor,
    );
    await _attachmentsDao.purgeTombstonesByIds(
      plan.purgeLocalTombstonesAfterSuccess.attachmentIds,
      executor: executor,
    );
  }

  Future<void> _runParallel<T>(
    List<T> items,
    int maxParallel,
    Future<void> Function(T item) action,
  ) async {
    if (items.isEmpty) return;
    // Indice invece di removeAt(0): niente shift O(n) per elemento.
    var next = 0;
    Object? firstError;
    StackTrace? firstTrace;
    Future<void> worker() async {
      while (next < items.length && firstError == null) {
        final item = items[next++];
        try {
          await action(item);
        } catch (e, st) {
          firstError ??= e;
          firstTrace ??= st;
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < maxParallel && i < items.length; i++) worker(),
    ]);
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstTrace!);
    }
  }

  /// Parallelo max [maxParallel] con esiti in ordine di input:
  /// elementi con la stessa chiave girano sequenziali nel loro
  /// gruppo (stesso id nota / stesso path DELETE: nessuna race
  /// intra-entità), gruppi diversi in parallelo. Al primo errore
  /// osservato non si schedulano nuovi gruppi né nuovi elementi;
  /// gli in-flight si chiudono e il chiamante rilancia il primo
  /// errore in ordine di piano, applicando gli esiti in ordine.
  /// Backpressure: al massimo [maxParallel] azioni (e corpi) vive.
  Future<List<({R? value, Object? error, StackTrace? trace, bool ran})>>
  _runParallelGrouped<T, R>(
    List<T> items,
    String Function(T item) keyOf,
    Future<R> Function(T item) action, {
    int maxParallel = 3,
  }) async {
    final results =
        List<({R? value, Object? error, StackTrace? trace, bool ran})>.filled(
          items.length,
          (value: null, error: null, trace: null, ran: false),
        );
    if (items.isEmpty) return results;
    final groups = <String, List<int>>{};
    for (var i = 0; i < items.length; i++) {
      (groups[keyOf(items[i])] ??= []).add(i);
    }
    final groupList = groups.values.toList();
    var nextGroup = 0;
    var failed = false;
    Future<void> worker() async {
      while (!failed && nextGroup < groupList.length) {
        final indices = groupList[nextGroup++];
        for (final i in indices) {
          if (failed) return;
          try {
            results[i] = (
              value: await action(items[i]),
              error: null,
              trace: null,
              ran: true,
            );
          } catch (e, st) {
            results[i] = (value: null, error: e, trace: st, ran: true);
            failed = true;
            return;
          }
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < maxParallel && i < groupList.length; i++) worker(),
    ]);
    return results;
  }
}
