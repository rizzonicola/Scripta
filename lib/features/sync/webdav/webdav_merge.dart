/// Motore di merge WebDAV: planner PURO e deterministico (design §5-§7).
///
/// Nessun IO, nessun DB, nessun orologio di sistema: dati stato locale,
/// manifest remoto, stato base dell'ultimo sync riuscito ed elenco dei file
/// remoti, produce un piano esplicito ([WebDavMergePlan]) che l'integratore
/// esegue nell'ordine rigido del design §6: download (con verifica sha256)
/// -> applicazione locale + copie di conflitto -> upload file -> rilettura
/// manifest -> scrittura manifest -> cancellazioni file post-manifest.
///
/// Contratto per l'integratore (leggere prima di usare):
///
/// 1. **Pre-pass modifiche esterne.** Se [WebDavMergePlan.canExecute] è falso
///    per [WebDavMergePlan.requiresExternalVerification], eseguire SOLO i
///    download con reason `externalVerification` (note e allegati: la
///    fingerprint diversa dalla base richiede verifica anche se il
///    manifest è cambiato), calcolare lo sha256 dei byte scaricati
///    (conservandoli in cache per path+hash) e ri-pianificare passando
///    gli hash in [WebDavMergeInput.verifiedExternalContentHashes] e le
///    dimensioni in [WebDavMergeInput.verifiedExternalContentSizes].
///    Solo il secondo piano è eseguibile per intero. Se l'hash verificato
///    coincide con quello del manifest non era una modifica esterna. Il
///    piano provvisorio non contiene mai upload che sovrascrivano un
///    contenuto sospetto non verificato.
/// 2. **Guardia cancellazione di massa.** Se
///    [WebDavMergePlan.requiresMassDeletionConfirmation] è vero non eseguire
///    nulla finché l'utente non conferma; poi ri-pianificare con
///    [WebDavMergeInput.massDeletionConfirmed] = true (i conteggi vanno
///    rimostrati se il piano cambia, come la guardia full_resync esistente).
/// 3. **Applicazione locale.** Applicare [WebDavMergePlan.applyNotes] ecc.
///    con un upsert "pulito" dedicato, NON con `applyRemoteLWWBatch` dei DAO:
///    il merge è già stato deciso qui (pre-filtro §6.5) e il DAO creerebbe
///    una seconda copia di conflitto per le righe dirty perdenti. Le copie
///    di conflitto vanno create da [WebDavMergePlan.conflictCopies]
///    (idempotenti per titolo+contenuto+cartella, come DATA-02), marcate
///    dirty: verranno caricate al giro successivo come note ordinarie,
///    perché il planner non conosce l'id che l'integratore assegnerà loro.
///    Idem [WebDavMergePlan.attachmentConflictCopies] per i blob perdenti.
///    Copie con `contentAvailable=false` sono impossibili dichiarate:
///    l'entità è in `blockedNoteIds`/`blockedAttachmentIds`, manifest
///    invariato per lei, da riprovare — mai fingere la preservazione.
/// 4. **Verifica hash prima del DB** (§6.7): ogni download porta
///    `expectedSha256`; se i byte non corrispondono, quell'entità non va
///    applicata e il giro va considerato fallito/riparabile, mai applicato
///    a metà in silenzio.
/// 5. **Stato base.** [WebDavMergePlan.nextBaseState] va persistito SOLO a
///    giro interamente riuscito, nella stessa transazione dell'applicazione
///    locale (§6.7). I fingerprint dei file caricati in questo giro non sono
///    noti al planner (ETag/mtime li assegna il server): sono elencati in
///    [WebDavMergePlan.baseFileFingerprintsPendingUpload] e l'integratore
///    deve riempirli con un PROPFIND post-upload, altrimenti la rilevazione
///    di modifiche esterne per quei file resta cieca fino al giro dopo.
/// 6. **Manifest risultante.** [WebDavMergePlan.resultingManifest] è il
///    contenuto logico da scrivere se [WebDavMergePlan.manifestWriteNeeded];
///    vault_id, checksum e catena prev-hash restano dell'integratore (§5).
///    I tombstone non vengono mai potati (v1).
/// 7. **markClean / purge** ([WebDavMergePlan.markCleanAfterSuccess],
///    [WebDavMergePlan.purgeLocalTombstonesAfterSuccess]) valgono solo dopo
///    upload+manifest riusciti, e solo per righe ancora identiche a quelle
///    pianificate (guardia esistente "markSynced solo su righe identiche").
///
/// Complessità: O(n) con mappe per l'intero merge; l'unico costo
/// super-lineare è l'ordinamento finale delle liste di output (determinismo:
/// stesso input in qualsiasi ordine -> stesso piano).
library;

import '../models/sync_models.dart';

// ---------------------------------------------------------------------------
// Enum
// ---------------------------------------------------------------------------

enum WebDavMergeEntityKind { folder, note, attachment }

/// Lato da cui proviene una versione. `external` = file `.md` modificato
/// fuori dall'app a manifest invariato (§7).
enum WebDavSide { local, remote, external }

/// Da dove l'integratore prende i byte del contenuto finale di una nota.
enum WebDavContentSource {
  /// Dal DTO locale (contenuto già sul dispositivo).
  local,

  /// Dal download del file remoto referenziato dal manifest.
  remoteManifest,

  /// Dai byte scaricati nel pre-pass di verifica esterna (cache path+hash).
  externalFile,

  /// Nota tombstone: nessun contenuto da applicare.
  tombstone,

  /// Contenuto non disponibile (file remoto mancante): non applicare.
  none,
}

enum WebDavDownloadReason {
  /// Contenuto remoto vincente da applicare.
  remoteContent,

  /// Versione remota perdente da preservare come copia di conflitto:
  /// scaricare PRIMA di sovrascrivere/cancellare il file (§7).
  remoteConflictCopy,

  /// File sospetto di modifica esterna: scaricare solo per verificarne
  /// l'hash e ri-pianificare (vedi contratto punto 1).
  externalVerification,

  /// Blob allegato remoto da scaricare.
  remoteAttachment,
}

enum WebDavUploadReason {
  /// Contenuto locale vincente / nuovo.
  localContent,

  /// File remoto mancante o cancellato dall'esterno: ripristinare dalla
  /// copia locale. La cancellazione esterna NON è un tombstone (§7).
  restoreMissingRemoteFile,

  /// Blob allegato locale da caricare.
  localAttachment,
}

enum WebDavFileDeletionReason {
  /// File di un'entità tombstone nel manifest risultante: cancellare SOLO
  /// dopo la scrittura del manifest (§6.11).
  tombstone,

  /// File noto dal manifest precedente/stato base, non più referenziato,
  /// oltre il periodo di grazia (§6.12).
  knownOrphanGraceExpired,

  /// Temporaneo `.scripta-tmp-` proprio.
  ownTemp,

  /// Temporaneo altrui più vecchio di 24 h (§6.12).
  expiredTemp,
}

enum WebDavRescueReason {
  /// Nota/allegato/cartella apparsi in una cartella cancellata ma NON
  /// registrati nel tombstone: si salvano in radice con avviso (§6.6).
  folderTombstone,

  /// Riferimento a una cartella inesistente ovunque.
  danglingFolder,

  /// Ciclo nei parent delle cartelle: spezzato in radice.
  folderCycle,
}

enum WebDavOrderingDecisionKind { none, applyRemote, uploadLocal, disabled }

/// Codici avviso stabili: l'integratore li mappa su chiavi l10n, mai
/// stringhe grezze in UI (§10). I parametri viaggiano in [WebDavWarning].
enum WebDavWarningCode {
  clockSkewFuture,
  contentConflict,
  metadataConflict,
  deleteVsEdit,
  cascadeForcedTombstone,
  rescuedToRoot,
  externalNoteModifiedSuspected,
  externalNoteModified,
  externalNoteDeleted,
  externalAttachmentModifiedSuspected,
  externalAttachmentModified,
  missingRemoteNoteFile,
  missingRemoteAttachmentFile,
  remoteDeletionImpliedByAbsence,
  orphanFileReported,
  massDeletionGuard,
  orderingConflict,
  attachmentPendingBlob,
  attachmentConflictLoserDiscarded,
  duplicateEntityId,
  invalidEntityId,

  /// Conflitto blob allegato da entrambi i lati: perdente preservato in
  /// [WebDavMergePlan.attachmentConflictCopies], non scartato.
  attachmentBlobConflict,

  /// Entità attiva il cui stato base era un tombstone: resurrezione.
  resurrectedFromTombstone,

  /// Campi normalizzati perché il manifest risultante superi il
  /// validatore reale (riferimenti dangling, testo, timestamp).
  sanitizedForManifest,

  /// File remoto con entityId/kind incoerenti col path: trattato come
  /// sconosciuto, mai cancellato né usato come contenuto entità.
  incoherentRemoteFile,

  /// Copia di conflitto impossibile: contenuto perdente non disponibile
  /// (file remoto assente). Dichiarata in [WebDavConflictCopy] /
  /// [WebDavAttachmentConflictCopy] con `contentAvailable=false`; per i
  /// conflitti ordinari l'entità resta bloccata (manifest invariato).
  conflictCopyUnavailable,
}

// ---------------------------------------------------------------------------
// Input: stato locale
// ---------------------------------------------------------------------------

/// Cartella locale. [descendantFolderIds]/[descendantNoteIds]/
/// [descendantAttachmentIds] hanno senso solo se [dto] è un tombstone:
/// sono i discendenti NOTI a chi ha cancellato, registrati al momento della
/// cascata locale; il merge li forza a tombstone a prescindere da
/// `updatedAt` (§6.6). Chi appare dopo e non è registrato si salva in
/// radice. Se l'integratore non li ha registrati, passare liste vuote: la
/// cascata locale ha già tombstonato i discendenti dirty, che si propagano
/// singolarmente; si perde solo la forzatura sui discendenti remoti noti.
class WebDavLocalFolder {
  final FolderChangeDto dto;
  final bool dirty;
  final List<String> descendantFolderIds;
  final List<String> descendantNoteIds;
  final List<String> descendantAttachmentIds;

  /// Discendenti non classificati per tipo, come arrivano dal manifest
  /// (`descendant_ids` è una lista unica): il planner li classifica per
  /// lookup in locale/remoto/base; quelli irrisolvibili restano registrati
  /// nel tombstone risultante senza creare entità finte.
  final List<String> descendantIds;

  const WebDavLocalFolder({
    required this.dto,
    required this.dirty,
    this.descendantFolderIds = const [],
    this.descendantNoteIds = const [],
    this.descendantAttachmentIds = const [],
    this.descendantIds = const [],
  });
}

/// Nota locale. [dto.content] è il contenuto vero.
///
/// [contentHash] è lo sha256 esadecimale dei byte UTF-8 del contenuto,
/// calcolato dall'integratore (il planner non hasha: resta puro e O(n)
/// senza rileggere i contenuti). [contentSizeBytes] è la lunghezza UTF-8.
/// [contentUpdatedAt] è il timestamp dell'ultimo edit di TESTO, separato da
/// `dto.updatedAt` (metadati: pin/preferito/ordine/titolo/cartella) così un
/// pin non può uccidere un edit concorrente (§5). Finché il DB locale non
/// ha una colonna dedicata, l'integratore lo deriva: se [contentHash]
/// differisce da quello base è `dto.updatedAt`, altrimenti è il
/// `contentUpdatedAt` base.
class WebDavLocalNote {
  final NoteChangeDto dto;
  final bool dirty;
  final String contentHash;
  final int contentUpdatedAt;
  final int contentSizeBytes;

  const WebDavLocalNote({
    required this.dto,
    required this.dirty,
    required this.contentHash,
    required this.contentUpdatedAt,
    required this.contentSizeBytes,
  });
}

/// Allegato locale. [hasLocalBlob] = i byte sono nello store locale e
/// corrispondono a `dto.sha256`. Un allegato nuovo senza blob locale (o con
/// upload fallito) resta pending e non blocca note né manifest (§3).
class WebDavLocalAttachment {
  final AttachmentChangeDto dto;
  final bool dirty;
  final bool hasLocalBlob;

  const WebDavLocalAttachment({
    required this.dto,
    required this.dirty,
    required this.hasLocalBlob,
  });
}

// ---------------------------------------------------------------------------
// Input: manifest remoto
// ---------------------------------------------------------------------------

/// Voce cartella del manifest. Le liste discendenti sono presenti solo sui
/// tombstone (§5: `descendant_ids`, qui separati per tipo perché gli id non
/// sono garantiti univoci tra tipi diversi in input non fidato).
class WebDavRemoteFolder {
  final FolderChangeDto dto;
  final List<String> descendantFolderIds;
  final List<String> descendantNoteIds;
  final List<String> descendantAttachmentIds;

  /// Come [WebDavLocalFolder.descendantIds]: nel manifest risultante
  /// l'integratore unisce liste separate e non classificate in
  /// `descendant_ids`.
  final List<String> descendantIds;

  const WebDavRemoteFolder({
    required this.dto,
    this.descendantFolderIds = const [],
    this.descendantNoteIds = const [],
    this.descendantAttachmentIds = const [],
    this.descendantIds = const [],
  });
}

/// Voce nota del manifest: `dto.content` è VUOTO e va ignorato (il contenuto
/// vive in `notes/<id>.md`, §4); fanno fede [sha256], [sizeBytes] e
/// [contentUpdatedAt] (separato da `dto.updatedAt` metadati, §5).
class WebDavRemoteNote {
  final NoteChangeDto dto;
  final int contentUpdatedAt;
  final String sha256;
  final int sizeBytes;

  const WebDavRemoteNote({
    required this.dto,
    required this.contentUpdatedAt,
    required this.sha256,
    required this.sizeBytes,
  });
}

class WebDavRemoteAttachment {
  final AttachmentChangeDto dto;

  const WebDavRemoteAttachment({required this.dto});
}

/// Snapshot ordering (§5). [dataHash] è un fingerprint canonico di [data]
/// calcolato dall'integratore (o riusato dallo stato base): il planner lo
/// usa solo per uguaglianza/divergenza, mai per sicurezza. [version] è
/// incrementata da chi scrive; a parità di divergenza vince la versione
/// maggiore, poi [updatedAt], poi [deviceId] (deterministico tra
/// dispositivi: niente flip-flop del blob).
class WebDavOrderingSnapshot {
  final int version;
  final int updatedAt;
  final String deviceId;
  final Map<String, dynamic> data;
  final String dataHash;

  const WebDavOrderingSnapshot({
    required this.version,
    required this.updatedAt,
    required this.deviceId,
    required this.data,
    required this.dataHash,
  });
}

/// Contenuto logico del manifest remoto (§5), già validato dall'integratore
/// (vault_id, format, checksum, id/estensioni: §7 — il planner si difende
/// comunque da duplicati e id vuoti). Al primo sync: liste vuote,
/// [generation] 0.
class WebDavManifestSnapshot {
  final int generation;
  final int generatedAt;
  final List<WebDavRemoteFolder> folders;
  final List<WebDavRemoteNote> notes;
  final List<WebDavRemoteAttachment> attachments;
  final WebDavOrderingSnapshot? ordering;

  const WebDavManifestSnapshot({
    this.generation = 0,
    this.generatedAt = 0,
    this.folders = const [],
    this.notes = const [],
    this.attachments = const [],
    this.ordering,
  });
}

// ---------------------------------------------------------------------------
// Input: stato base (ultimo sync riuscito, §5)
// ---------------------------------------------------------------------------

/// Fingerprint metadati: stringhe opache prodotte dalle funzioni
/// `webDav*MetadataFingerprint` di questo file e persistite verbatim dallo
/// stato base restituito dal piano precedente. L'integratore non deve
/// calcolarle a mano se non per migrazioni/test.
class WebDavBaseFolder {
  final String metadataFingerprint;
  final int updatedAt;
  final bool deleted;

  const WebDavBaseFolder({
    required this.metadataFingerprint,
    required this.updatedAt,
    required this.deleted,
  });
}

class WebDavBaseNote {
  final String contentHash;
  final int contentUpdatedAt;
  final String metadataFingerprint;
  final int metadataUpdatedAt;
  final bool deleted;

  const WebDavBaseNote({
    required this.contentHash,
    required this.contentUpdatedAt,
    required this.metadataFingerprint,
    required this.metadataUpdatedAt,
    required this.deleted,
  });
}

class WebDavBaseAttachment {
  /// Fingerprint completo (metadati+blob), compatibilità con la prima
  /// versione del planner.
  final String metadataFingerprint;

  /// Fingerprint dei soli metadati (nome/cartella/pin/preferito), senza
  /// identità blob: separa divergenza blob da divergenza metadati, così un
  /// pin non confligge con un cambio blob. Vuoto = base vecchia: il
  /// planner ricade sul fingerprint completo (conservativo).
  final String metaFingerprint;
  final int updatedAt;
  final bool deleted;
  final String sha256;

  const WebDavBaseAttachment({
    required this.metadataFingerprint,
    this.metaFingerprint = '',
    required this.updatedAt,
    required this.deleted,
    required this.sha256,
  });
}

/// Fingerprint di un file remoto visto all'ultimo giro (§5/§6.4): confronto
/// ETag/size/mtime per rilevare modifiche esterne senza scaricare tutto.
/// Campi null = server non li espone; il confronto usa solo i campi presenti
/// da entrambi i lati (mtime ha granularità 1 s: mai criterio unico, §6.4 —
/// qui infatti fa scattare solo un download di verifica, mai un apply).
class WebDavRemoteFileFingerprint {
  final String? etag;
  final int? sizeBytes;
  final int? mtimeMillis;

  const WebDavRemoteFileFingerprint({
    this.etag,
    this.sizeBytes,
    this.mtimeMillis,
  });

  /// Vero se almeno un campo presente da entrambi i lati differisce.
  bool differsFrom(WebDavRemoteFileFingerprint other) =>
      (etag != null && other.etag != null && etag != other.etag) ||
      (sizeBytes != null &&
          other.sizeBytes != null &&
          sizeBytes != other.sizeBytes) ||
      (mtimeMillis != null &&
          other.mtimeMillis != null &&
          mtimeMillis != other.mtimeMillis);
}

/// Stato base per entità + fingerprint file + ordering base. Vuoto al primo
/// sync / cambio trasporto: senza base, due versioni diverse dello stesso
/// id sono trattate come divergenti da entrambi i lati (conflitto con copia
/// della perdente), mai come propagazione silenziosa.
class WebDavBaseState {
  final Map<String, WebDavBaseFolder> folders;
  final Map<String, WebDavBaseNote> notes;
  final Map<String, WebDavBaseAttachment> attachments;
  final WebDavOrderingSnapshot? ordering;

  /// path remoto (es. `notes/<id>.md`) -> fingerprint all'ultimo giro.
  final Map<String, WebDavRemoteFileFingerprint> files;

  const WebDavBaseState({
    this.folders = const {},
    this.notes = const {},
    this.attachments = const {},
    this.ordering,
    this.files = const {},
  });
}

// ---------------------------------------------------------------------------
// Input: file remoti e opzioni
// ---------------------------------------------------------------------------

/// Un file visto dal PROPFIND Depth:1 su `notes/` e `attachments/` (§6.4),
/// path relativo alla cartella Scripta (es. `notes/<id>.md`).
/// [entityId]/[entityKind] possono essere forniti dall'integratore (che ha
/// già validato id ed estensioni, §4); se assenti il planner li ricava dal
/// path (`notes/<id>.md`, `attachments/<id>.<ext>`). [isOwnTemp] marca i
/// temporanei `.scripta-tmp-` creati da questo dispositivo in questo giro.
class WebDavRemoteFile {
  final String path;
  final String? etag;
  final int? sizeBytes;
  final int? mtimeMillis;
  final String? entityId;
  final WebDavMergeEntityKind? entityKind;
  final bool isOwnTemp;

  const WebDavRemoteFile({
    required this.path,
    this.etag,
    this.sizeBytes,
    this.mtimeMillis,
    this.entityId,
    this.entityKind,
    this.isOwnTemp = false,
  });

  WebDavRemoteFileFingerprint get fingerprint => WebDavRemoteFileFingerprint(
    etag: etag,
    sizeBytes: sizeBytes,
    mtimeMillis: mtimeMillis,
  );
}

class WebDavMergeOptions {
  /// Guardia massa: frazione di righe pulite attive di una categoria oltre
  /// la quale serve conferma (riuso soglia full_resync esistente: >50%).
  final double massDeletionFraction;

  /// Guardia massa: numero assoluto totale oltre il quale serve conferma
  /// (riuso soglia esistente: >100).
  final int massDeletionAbsolute;

  /// Minimo di cancellazioni in categoria perché la regola percentuale
  /// scatti. La guardia esistente nasce per il full_resync anomalo, dove
  /// anche 1/1 è sospetto; su WebDAV i tombstone sono protocollo normale e
  /// cancellare l'unica nota da un altro dispositivo non deve chiedere
  /// conferma a ogni giro. Default 10; impostare 0 per riuso letterale.
  final int massDeletionFractionMinCount;

  /// Timestamp remoto oltre `now + clockSkewWarningMillis` = avviso skew
  /// (§7: ~24 h). Non blocca: LWW usa comunque il timestamp, la copia di
  /// conflitto preserva la perdente.
  final int clockSkewWarningMillis;

  /// Grazia orfani noti prima della cancellazione (§6.12: 30 giorni).
  final int knownOrphanGraceMillis;

  /// Grazia temporanei altrui (§6.12: 24 h).
  final int tempGraceMillis;

  const WebDavMergeOptions({
    this.massDeletionFraction = 0.5,
    this.massDeletionAbsolute = 100,
    this.massDeletionFractionMinCount = 10,
    this.clockSkewWarningMillis = 24 * 60 * 60 * 1000,
    this.knownOrphanGraceMillis = 30 * 24 * 60 * 60 * 1000,
    this.tempGraceMillis = 24 * 60 * 60 * 1000,
  });
}

class WebDavMergeInput {
  final List<WebDavLocalFolder> localFolders;
  final List<WebDavLocalNote> localNotes;
  final List<WebDavLocalAttachment> localAttachments;
  final WebDavManifestSnapshot remoteManifest;
  final WebDavBaseState base;
  final List<WebDavRemoteFile> remoteFiles;

  /// Orologio iniettato (millis UTC): il planner non legge mai l'orologio
  /// di sistema, così i test sono deterministici.
  final int nowMillis;

  /// Ordering locale corrente; null = nessuna modifica di posizionamento
  /// locale da considerare (o ordering mai inizializzato).
  final WebDavOrderingSnapshot? localOrdering;

  /// Interruttore `syncOrdering` (§5): spento = non applicare né
  /// sovrascrivere il blob altrui; il manifest risultante conserva
  /// l'ordering remoto così com'è.
  final bool syncOrdering;

  /// L'utente ha già confermato la cancellazione di massa per QUESTI
  /// conteggi (vedi contratto punto 2).
  final bool massDeletionConfirmed;

  /// Il manifest è stato creato/ricostruito in questo giro: nessuna pulizia
  /// orfani/temporanei altrui (§6.12).
  final bool manifestCreatedOrRebuilt;

  /// Path presenti nel manifest precedente: distinguono gli orfani NOTI
  /// (cancellabili dopo la grazia) dagli sconosciuti (mai cancellare, §6.12).
  /// In alternativa/aggiunta fanno fede anche i fingerprint in [base.files].
  final Set<String> previousManifestPaths;

  /// Hash verificati nel pre-pass esterno: noteId -> sha256 dei byte
  /// attualmente nel file remoto. Presente solo nella ri-pianificazione.
  final Map<String, String> verifiedExternalContentHashes;

  /// Dimensioni verificate nel pre-pass esterno (entityId -> byte), per
  /// note e allegati: aggiornano `size` nel manifest risultante anche se
  /// il PROPFIND non esponeva la size del file modificato.
  final Map<String, int> verifiedExternalContentSizes;

  final WebDavMergeOptions options;

  const WebDavMergeInput({
    this.localFolders = const [],
    this.localNotes = const [],
    this.localAttachments = const [],
    required this.remoteManifest,
    this.base = const WebDavBaseState(),
    this.remoteFiles = const [],
    required this.nowMillis,
    this.localOrdering,
    this.syncOrdering = true,
    this.massDeletionConfirmed = false,
    this.manifestCreatedOrRebuilt = false,
    this.previousManifestPaths = const {},
    this.verifiedExternalContentHashes = const {},
    this.verifiedExternalContentSizes = const {},
    this.options = const WebDavMergeOptions(),
  });
}

// ---------------------------------------------------------------------------
// Output: piano
// ---------------------------------------------------------------------------

class WebDavDownload {
  final WebDavMergeEntityKind kind;
  final String entityId;
  final String path;

  /// Hash atteso dei byte. Per `externalVerification` è l'hash del
  /// manifest: se i byte scaricati lo eguagliano non era una modifica
  /// esterna, altrimenti è l'hash verificato da passare alla
  /// ri-pianificazione. Verificare PRIMA di toccare il DB (§6.7).
  final String? expectedSha256;
  final WebDavDownloadReason reason;

  const WebDavDownload({
    required this.kind,
    required this.entityId,
    required this.path,
    required this.expectedSha256,
    required this.reason,
  });
}

class WebDavUpload {
  final WebDavMergeEntityKind kind;
  final String entityId;

  /// Path di destinazione. Per gli allegati è null: l'estensione deriva dal
  /// mime con allowlist (§4) e la decide l'integratore/client; per le note
  /// è sempre `notes/<id>.md`.
  final String? path;
  final String sha256;
  final int sizeBytes;
  final WebDavUploadReason reason;

  const WebDavUpload({
    required this.kind,
    required this.entityId,
    required this.path,
    required this.sha256,
    required this.sizeBytes,
    required this.reason,
  });
}

/// Nota finale da applicare localmente (già fusa contenuto+metadati).
/// Se [contentSource] è remoteManifest/externalFile, `dto.content` è vuoto
/// e i byte arrivano dal download/cache; se è local, `dto.content` è il
/// contenuto locale e cambiano solo i metadati.
class WebDavNoteApply {
  final NoteChangeDto dto;
  final WebDavContentSource contentSource;
  final String contentHash;
  final int contentUpdatedAt;

  const WebDavNoteApply({
    required this.dto,
    required this.contentSource,
    required this.contentHash,
    required this.contentUpdatedAt,
  });
}

class WebDavAttachmentApply {
  final AttachmentChangeDto dto;

  /// true = metadati da applicare come placeholder, blob non ancora
  /// presente (download mancante/fallito): retry al giro dopo (§6.7).
  final bool blobMissing;

  const WebDavAttachmentApply({required this.dto, required this.blobMissing});
}

/// Copia di conflitto da creare localmente (dirty, upload al giro dopo).
/// [loserSide] dice quale versione è preservata: local = contenuto nel DTO
/// locale; remote = scaricare prima (download `remoteConflictCopy`);
/// external = byte già in cache dal pre-pass di verifica.
/// Titolo/cartella sono quelli della versione perdente; se la cartella è
/// tombstone [folderId] è già riportato a null (radice). L'integratore
/// applica il suffisso titolo deterministico stile DATA-02 e deduplica.
class WebDavConflictCopy {
  final String noteId;
  final WebDavSide loserSide;
  final String title;
  final String? folderId;
  final String contentHash;
  final int contentUpdatedAt;
  final WebDavWarningCode reason;

  /// false = contenuto perdente non disponibile (file remoto assente):
  /// copia impossibile dichiarata, non fingere di averla creata. Nei
  /// conflitti ordinari l'entità è in [WebDavMergePlan.blockedNoteIds] e
  /// il manifest resta invariato per riprovare; in cascata il tombstone
  /// procede (il contenuto era già perso lato file).
  final bool contentAvailable;

  const WebDavConflictCopy({
    required this.noteId,
    required this.loserSide,
    required this.title,
    required this.folderId,
    required this.contentHash,
    required this.contentUpdatedAt,
    required this.reason,
    this.contentAvailable = true,
  });
}

/// Copia di preservazione per un blob allegato perdente (conflitto sha da
/// entrambi i lati, o cascata su blob dirty/divergente): l'integratore
/// crea una nuova riga allegato dirty in radice o nella cartella indicata,
/// con i byte da store locale (loserSide=local), dal download
/// `remoteConflictCopy` (remote) o dalla cache di verifica (external);
/// upload al giro successivo, come le copie nota.
class WebDavAttachmentConflictCopy {
  final String attachmentId;
  final WebDavSide loserSide;
  final String name;
  final String? folderId;
  final String kind;
  final String mime;
  final String sha256;
  final int sizeBytes;
  final WebDavWarningCode reason;
  final bool contentAvailable;

  const WebDavAttachmentConflictCopy({
    required this.attachmentId,
    required this.loserSide,
    required this.name,
    required this.folderId,
    required this.kind,
    required this.mime,
    required this.sha256,
    required this.sizeBytes,
    required this.reason,
    this.contentAvailable = true,
  });
}

/// Tombstone forzato dalla cascata di una cartella cancellata (§6.6):
/// vince a prescindere da `updatedAt` perché l'id era registrato nel
/// tombstone della cartella.
class WebDavForcedCascadeTombstone {
  final WebDavMergeEntityKind kind;
  final String entityId;
  final String sourceFolderId;

  /// Lato che ha cancellato la cartella (per guardia massa e avvisi).
  final WebDavSide sourceSide;

  const WebDavForcedCascadeTombstone({
    required this.kind,
    required this.entityId,
    required this.sourceFolderId,
    required this.sourceSide,
  });
}

class WebDavRescuedToRoot {
  final WebDavMergeEntityKind kind;
  final String entityId;
  final String fromFolderId;
  final WebDavRescueReason reason;

  const WebDavRescuedToRoot({
    required this.kind,
    required this.entityId,
    required this.fromFolderId,
    required this.reason,
  });
}

class WebDavFileDeletion {
  final String path;
  final WebDavMergeEntityKind? kind;
  final String? entityId;
  final WebDavFileDeletionReason reason;

  const WebDavFileDeletion({
    required this.path,
    required this.kind,
    required this.entityId,
    required this.reason,
  });
}

/// File remoto che il planner NON cancella: sconosciuto, orfano noto entro
/// la grazia, o temporaneo giovane. Solo segnalazione (§6.12).
class WebDavOrphanFile {
  final String path;
  final int? sizeBytes;
  final int? mtimeMillis;

  /// true = noto da manifest precedente/stato base ma entro la grazia o in
  /// giro di ricostruzione; false = mai visto: mai cancellare.
  final bool known;

  const WebDavOrphanFile({
    required this.path,
    required this.sizeBytes,
    required this.mtimeMillis,
    required this.known,
  });
}

class WebDavWarning {
  final WebDavWarningCode code;
  final WebDavMergeEntityKind? kind;
  final String? entityId;
  final String? path;

  /// Timestamp coinvolto (es. skew) o conteggio, secondo [code].
  final int? value;

  const WebDavWarning({
    required this.code,
    this.kind,
    this.entityId,
    this.path,
    this.value,
  });
}

/// Esito guardia cancellazione di massa (§6.3/§7): conteggi delle righe
/// locali pulite attive che il lato remoto farebbe sparire, per categoria,
/// sul totale pulito attivo. Le cancellazioni iniziate localmente (dirty)
/// non contano. L'integratore può mantenere sopra questi conteggi la
/// finestra cumulativa anti-rate-bypass esistente: il planner è per-giro.
class WebDavMassDeletionGuard {
  final int notesToDelete;
  final int cleanActiveNotes;
  final int foldersToDelete;
  final int cleanActiveFolders;
  final int attachmentsToDelete;
  final int cleanActiveAttachments;
  final bool triggered;

  const WebDavMassDeletionGuard({
    required this.notesToDelete,
    required this.cleanActiveNotes,
    required this.foldersToDelete,
    required this.cleanActiveFolders,
    required this.attachmentsToDelete,
    required this.cleanActiveAttachments,
    required this.triggered,
  });

  int get totalToDelete =>
      notesToDelete + foldersToDelete + attachmentsToDelete;
}

class WebDavOrderingDecision {
  final WebDavOrderingDecisionKind kind;

  /// Snapshot da applicare localmente (kind=applyRemote) o da scrivere nel
  /// manifest (kind=uploadLocal, versione già incrementata). Null altrimenti.
  final WebDavOrderingSnapshot? snapshot;

  const WebDavOrderingDecision({required this.kind, this.snapshot});
}

/// Id per categoria (markClean / purge tombstone).
class WebDavEntityIds {
  final List<String> folderIds;
  final List<String> noteIds;
  final List<String> attachmentIds;

  const WebDavEntityIds({
    this.folderIds = const [],
    this.noteIds = const [],
    this.attachmentIds = const [],
  });
}

class WebDavMergePlan {
  /// Download da eseguire per primi (verifica hash prima del DB). Include i
  /// download di verifica esterna quando [requiresExternalVerification].
  final List<WebDavDownload> downloads;

  /// Upload file (note `.md` e blob allegati), prima del manifest (§6.8).
  final List<WebDavUpload> uploads;

  /// Righe finali da applicare localmente (solo quelle che cambiano).
  final List<FolderChangeDto> applyFolders;
  final List<WebDavNoteApply> applyNotes;
  final List<WebDavAttachmentApply> applyAttachments;

  final List<WebDavConflictCopy> conflictCopies;
  final List<WebDavAttachmentConflictCopy> attachmentConflictCopies;

  /// Entità bloccate in modo riparabile (file vincitore assente, copia
  /// impossibile): manifest invariato per loro, base non avanzata, retry
  /// al giro dopo. Un piano con bloccati non è mai no-op.
  final List<String> blockedNoteIds;
  final List<String> blockedAttachmentIds;

  /// Allegati in attesa di blob locale/upload: fuori dal manifest o con
  /// voce precedente conservata, restano dirty.
  final List<String> pendingAttachmentIds;
  final List<WebDavForcedCascadeTombstone> forcedCascadeTombstones;
  final List<WebDavRescuedToRoot> rescuedToRoot;

  /// Cancellazioni file SOLO dopo la scrittura del manifest (§6.11),
  /// inclusi orfani noti oltre grazia. Mai sconosciuti.
  final List<WebDavFileDeletion> postManifestFileDeletions;

  /// Temporanei cancellabili (propri o >24 h); indipendenti dal manifest.
  final List<WebDavFileDeletion> tempFileDeletions;

  /// Orfani/sconosciuti da segnalare, mai cancellare.
  final List<WebDavOrphanFile> orphanFilesToReport;

  final List<WebDavWarning> warnings;
  final WebDavMassDeletionGuard massDeletionGuard;
  final WebDavOrderingDecision orderingDecision;

  /// Manifest logico risultante; scriverlo solo se [manifestWriteNeeded].
  final WebDavManifestSnapshot resultingManifest;
  final bool manifestWriteNeeded;

  /// Stato base da persistire a giro riuscito (vedi contratto punto 5).
  final WebDavBaseState nextBaseState;

  /// Path caricati in questo giro il cui fingerprint base va riempito con
  /// PROPFIND post-upload.
  final List<String> baseFileFingerprintsPendingUpload;

  /// Dirty locali che a giro riuscito diventano puliti.
  final WebDavEntityIds markCleanAfterSuccess;

  /// Tombstone locali da purgare a giro riuscito (la memoria è il
  /// manifest, §5).
  final WebDavEntityIds purgeLocalTombstonesAfterSuccess;

  /// Massimo timestamp remoto visto (entità/ordering/generated_at): per la
  /// guardia monotona al salvataggio locale
  /// `updatedAt = max(now, maxRemote + 1)` (§7).
  final int maxRemoteTimestampSeen;

  final bool requiresExternalVerification;
  final bool requiresMassDeletionConfirmation;

  const WebDavMergePlan({
    required this.downloads,
    required this.uploads,
    required this.applyFolders,
    required this.applyNotes,
    required this.applyAttachments,
    required this.conflictCopies,
    required this.attachmentConflictCopies,
    required this.blockedNoteIds,
    required this.blockedAttachmentIds,
    required this.pendingAttachmentIds,
    required this.forcedCascadeTombstones,
    required this.rescuedToRoot,
    required this.postManifestFileDeletions,
    required this.tempFileDeletions,
    required this.orphanFilesToReport,
    required this.warnings,
    required this.massDeletionGuard,
    required this.orderingDecision,
    required this.resultingManifest,
    required this.manifestWriteNeeded,
    required this.nextBaseState,
    required this.baseFileFingerprintsPendingUpload,
    required this.markCleanAfterSuccess,
    required this.purgeLocalTombstonesAfterSuccess,
    required this.maxRemoteTimestampSeen,
    required this.requiresExternalVerification,
    required this.requiresMassDeletionConfirmation,
  });

  /// Falso = eseguire solo i download di verifica esterna e/o chiedere
  /// conferma massa, poi ri-pianificare. Non eseguire il resto del piano.
  bool get canExecute =>
      !requiresExternalVerification && !requiresMassDeletionConfirmation;

  bool get isNoOp =>
      canExecute &&
      downloads.isEmpty &&
      uploads.isEmpty &&
      applyFolders.isEmpty &&
      applyNotes.isEmpty &&
      applyAttachments.isEmpty &&
      conflictCopies.isEmpty &&
      attachmentConflictCopies.isEmpty &&
      blockedNoteIds.isEmpty &&
      blockedAttachmentIds.isEmpty &&
      pendingAttachmentIds.isEmpty &&
      postManifestFileDeletions.isEmpty &&
      tempFileDeletions.isEmpty &&
      (orderingDecision.kind == WebDavOrderingDecisionKind.none ||
          orderingDecision.kind == WebDavOrderingDecisionKind.disabled) &&
      !manifestWriteNeeded;
}

// ---------------------------------------------------------------------------
// Fingerprint metadati (pubblici per seeding/migrazioni/test)
// ---------------------------------------------------------------------------

String _fp(List<Object?> fields) {
  final b = StringBuffer();
  for (final f in fields) {
    if (f == null) {
      b.write('-1:|');
    } else {
      final s = f.toString();
      b.write('${s.length}:$s|');
    }
  }
  return b.toString();
}

/// Metadati cartella: nome, genitore, stato cancellazione. `updatedAt` è
/// escluso di proposito: è il timestamp del confronto, non un contenuto.
String webDavFolderMetadataFingerprint(FolderChangeDto dto) =>
    _fp([dto.name, dto.parentId, dto.deletedAt]);

/// Metadati nota: tutto tranne contenuto (hash separato) e `updatedAt`.
String webDavNoteMetadataFingerprint(NoteChangeDto dto) => _fp([
  dto.title,
  dto.folderId,
  dto.isFavorite,
  dto.isPinned,
  dto.orderIndex,
  dto.createdAt,
  dto.deletedAt,
]);

/// Metadati allegato: include sha256/size (identità del blob: un cambio
/// blob è un cambio metadati ai fini della divergenza).
String webDavAttachmentMetadataFingerprint(AttachmentChangeDto dto) => _fp([
  dto.name,
  dto.folderId,
  dto.kind,
  dto.mime,
  dto.sizeBytes,
  dto.sha256,
  dto.isFavorite,
  dto.isPinned,
  dto.createdAt,
  dto.deletedAt,
]);

/// Soli metadati allegato, senza identità blob (sha/size/kind/mime):
/// divergenza metadati separata da divergenza blob.
String webDavAttachmentMetaFingerprint(AttachmentChangeDto dto) => _fp([
  dto.name,
  dto.folderId,
  dto.isFavorite,
  dto.isPinned,
  dto.createdAt,
  dto.deletedAt,
]);

/// Path remoto canonico del contenuto di una nota (§4).
String webDavNoteRemotePath(String noteId) => 'notes/$noteId.md';

// ---------------------------------------------------------------------------
// Planner
// ---------------------------------------------------------------------------

/// Punto di ingresso: `const WebDavMergePlanner().plan(input)`.
class WebDavMergePlanner {
  const WebDavMergePlanner();

  WebDavMergePlan plan(WebDavMergeInput input) => _MergeRun(input).run();
}

/// Scorciatoia funzionale equivalente a [WebDavMergePlanner.plan].
WebDavMergePlan planWebDavMerge(WebDavMergeInput input) =>
    const WebDavMergePlanner().plan(input);

class _FolderOutcome {
  FolderChangeDto dto;

  /// Set, non liste: classificazione/dedupe discendenti O(n) anche con
  /// decine di migliaia di discendenti registrati.
  final Set<String> descFolders;
  final Set<String> descNotes;
  final Set<String> descAttachments;
  Set<String> descUnclassified;
  bool remoteDrivenDeletion = false;
  _FolderOutcome(
    this.dto,
    this.descFolders,
    this.descNotes,
    this.descAttachments, [
    Set<String>? descUnclassified,
  ]) : descUnclassified = descUnclassified ?? <String>{};
}

class _NoteOutcome {
  NoteChangeDto dto;
  String hash;
  int contentUpdatedAt;
  int sizeBytes;
  WebDavContentSource source;
  bool blocked = false;
  bool keepBase = false;
  bool remoteDrivenDeletion = false;
  WebDavRemoteNote? manifestOverride;
  _NoteOutcome(
    this.dto,
    this.hash,
    this.contentUpdatedAt,
    this.sizeBytes,
    this.source,
  );
}

class _AttachmentOutcome {
  AttachmentChangeDto dto;
  bool blobMissing = false;
  bool pendingBlob = false;
  bool blocked = false;
  bool keepBase = false;
  bool omitFromManifest = false;
  bool remoteDrivenDeletion = false;
  WebDavRemoteAttachment? manifestOverride;
  _AttachmentOutcome(this.dto);
}

class _Copy {
  final String noteId;
  final WebDavSide loserSide;
  final String title;
  String? folderId;
  final String contentHash;
  final int contentUpdatedAt;
  final WebDavWarningCode reason;
  bool contentAvailable = true;
  _Copy(
    this.noteId,
    this.loserSide,
    this.title,
    this.folderId,
    this.contentHash,
    this.contentUpdatedAt,
    this.reason,
  );
}

int _max2(int a, int b) => a > b ? a : b;
int _max3(int a, int b, int c) => _max2(_max2(a, b), c);

class _MergeRun {
  final WebDavMergeInput input;
  _MergeRun(this.input);

  final warnings = <WebDavWarning>[];
  final downloads = <WebDavDownload>[];
  final uploads = <WebDavUpload>[];
  final copies = <_Copy>[];
  final _copyKeys = <String>{};
  final attachmentCopies = <WebDavAttachmentConflictCopy>[];
  final _attachmentCopyKeys = <String>{};
  final forced = <WebDavForcedCascadeTombstone>[];
  final rescued = <WebDavRescuedToRoot>[];

  late final Map<String, WebDavLocalFolder> localFolders;
  late final Map<String, WebDavRemoteFolder> remoteFolders;
  late final Map<String, WebDavLocalNote> localNotes;
  late final Map<String, WebDavRemoteNote> remoteNotes;
  late final Map<String, WebDavLocalAttachment> localAttachments;
  late final Map<String, WebDavRemoteAttachment> remoteAttachments;

  final fileByPath = <String, WebDavRemoteFile>{};
  final tempFiles = <WebDavRemoteFile>[];
  final noteFiles = <String, WebDavRemoteFile>{};
  final attachmentFiles = <String, List<WebDavRemoteFile>>{};

  /// Note con modifica esterna sospetta non ancora verificata.
  final externalSuspected = <String>{};

  /// Note con modifica esterna verificata (hash diverso dal manifest).
  final externalVerified = <String, String>{};
  final attachmentExternalSuspected = <String>{};
  final attachmentExternalVerified = <String, String>{};

  /// File di tombstone con fingerprint/size incoerenti: possibile edit
  /// esterno post-cancellazione, mai cancellare post-manifest.
  final tombExternalPaths = <String>{};

  final folderOutcomes = <String, _FolderOutcome>{};
  final noteOutcomes = <String, _NoteOutcome>{};
  final attachmentOutcomes = <String, _AttachmentOutcome>{};
  final forcedNotes = <String, ({String folderId, WebDavSide side})>{};
  final forcedAttachments = <String, ({String folderId, WebDavSide side})>{};

  int maxRemoteTimestampSeen = 0;

  WebDavMergePlan run() {
    _indexInputs();
    _indexFiles();
    _checkClockSkew();
    _detectExternalNotes();
    _detectExternalAttachments();
    _mergeFolders();
    _applyCascade();
    _mergeNotes();
    _mergeAttachments();
    _rescueFolders();
    _rescueChildren();
    _sanitizeOutcomes();
    final ordering = _mergeOrdering();
    return _assemble(ordering);
  }

  void _warn(
    WebDavWarningCode code, {
    WebDavMergeEntityKind? kind,
    String? entityId,
    String? path,
    int? value,
  }) => warnings.add(
    WebDavWarning(
      code: code,
      kind: kind,
      entityId: entityId,
      path: path,
      value: value,
    ),
  );

  Map<String, T> _index<T>(
    List<T> items,
    String Function(T) idOf,
    int Function(T) updatedAtOf,
    WebDavMergeEntityKind kind,
    String Function(T) tieKeyOf,
  ) {
    final map = <String, T>{};
    for (final item in items) {
      final id = idOf(item);
      if (id.isEmpty) {
        _warn(WebDavWarningCode.invalidEntityId, kind: kind);
        continue;
      }
      final existing = map[id];
      if (existing == null) {
        map[id] = item;
      } else {
        // Input non fidato/duplicato: deterministico indipendente
        // dall'ordine, vince updatedAt maggiore, a parità la chiave
        // canonica maggiore.
        _warn(WebDavWarningCode.duplicateEntityId, kind: kind, entityId: id);
        if (updatedAtOf(item) > updatedAtOf(existing) ||
            (updatedAtOf(item) == updatedAtOf(existing) &&
                tieKeyOf(item).compareTo(tieKeyOf(existing)) > 0)) {
          map[id] = item;
        }
      }
    }
    return map;
  }

  void _indexInputs() {
    localFolders = _index(
      input.localFolders,
      (e) => e.dto.id,
      (e) => e.dto.updatedAt,
      WebDavMergeEntityKind.folder,
      (e) => webDavFolderMetadataFingerprint(e.dto),
    );
    remoteFolders = _index(
      input.remoteManifest.folders,
      (e) => e.dto.id,
      (e) => e.dto.updatedAt,
      WebDavMergeEntityKind.folder,
      (e) =>
          '${webDavFolderMetadataFingerprint(e.dto)}|${e.descendantIds.join(',')}',
    );
    localNotes = _index(
      input.localNotes,
      (e) => e.dto.id,
      (e) => e.dto.updatedAt,
      WebDavMergeEntityKind.note,
      (e) => '${webDavNoteMetadataFingerprint(e.dto)}|${e.contentHash}',
    );
    remoteNotes = _index(
      input.remoteManifest.notes,
      (e) => e.dto.id,
      (e) => e.dto.updatedAt,
      WebDavMergeEntityKind.note,
      (e) => '${webDavNoteMetadataFingerprint(e.dto)}|${e.sha256}',
    );
    localAttachments = _index(
      input.localAttachments,
      (e) => e.dto.id,
      (e) => e.dto.updatedAt,
      WebDavMergeEntityKind.attachment,
      (e) => webDavAttachmentMetadataFingerprint(e.dto),
    );
    remoteAttachments = _index(
      input.remoteManifest.attachments,
      (e) => e.dto.id,
      (e) => e.dto.updatedAt,
      WebDavMergeEntityKind.attachment,
      (e) => webDavAttachmentMetadataFingerprint(e.dto),
    );
  }

  void _indexFiles() {
    for (final file in input.remoteFiles) {
      if (fileByPath.containsKey(file.path)) {
        _warn(WebDavWarningCode.duplicateEntityId, path: file.path);
        continue;
      }
      fileByPath[file.path] = file;
      final base = file.path.split('/').last;
      if (base.contains('.scripta-tmp-')) {
        tempFiles.add(file);
        continue;
      }
      // Derivazione dal path e coerenza con entityId/kind dichiarati:
      // un file incoerente è sconosciuto (mai cancellato, mai usato come
      // contenuto di un'entità diversa da quella nel path).
      WebDavMergeEntityKind? derivedKind;
      String? derivedId;
      if (file.path.startsWith('notes/') &&
          base.endsWith('.md') &&
          !file.path.substring(6).contains('/')) {
        derivedKind = WebDavMergeEntityKind.note;
        derivedId = base.substring(0, base.length - 3);
      } else if (file.path.startsWith('attachments/') &&
          base.contains('.') &&
          !file.path.substring(12).contains('/')) {
        derivedKind = WebDavMergeEntityKind.attachment;
        derivedId = base.substring(0, base.indexOf('.'));
      }
      if ((file.entityKind != null && file.entityKind != derivedKind) ||
          (file.entityId != null && file.entityId != derivedId)) {
        _warn(WebDavWarningCode.incoherentRemoteFile, path: file.path);
        continue;
      }
      final kind = derivedKind;
      final id = derivedId;
      if (kind == WebDavMergeEntityKind.note && id != null && id.isNotEmpty) {
        // Primario solo il path canonico; varianti restano orfane da
        // segnalare, mai cancellate come se fossero la nota.
        if (file.path == webDavNoteRemotePath(id)) noteFiles[id] = file;
      } else if (kind == WebDavMergeEntityKind.attachment &&
          id != null &&
          id.isNotEmpty) {
        (attachmentFiles[id] ??= []).add(file);
      }
    }
    for (final list in attachmentFiles.values) {
      list.sort((a, b) => a.path.compareTo(b.path));
    }
  }

  WebDavRemoteFile? _primaryAttachmentFile(String id) {
    final list = attachmentFiles[id];
    if (list == null || list.isEmpty) return null;
    final expectedSize =
        remoteAttachments[id]?.dto.sizeBytes ??
        localAttachments[id]?.dto.sizeBytes;
    for (final f in list) {
      if (expectedSize != null && f.sizeBytes == expectedSize) return f;
    }
    return list.first;
  }

  void _checkClockSkew() {
    final limit = input.nowMillis + input.options.clockSkewWarningMillis;
    void check(int ts, WebDavMergeEntityKind? kind, String? id) {
      if (ts > maxRemoteTimestampSeen) maxRemoteTimestampSeen = ts;
      if (ts > limit) {
        _warn(
          WebDavWarningCode.clockSkewFuture,
          kind: kind,
          entityId: id,
          value: ts,
        );
      }
    }

    check(input.remoteManifest.generatedAt, null, null);
    for (final f in remoteFolders.values) {
      check(f.dto.updatedAt, WebDavMergeEntityKind.folder, f.dto.id);
      if (f.dto.deletedAt != null) {
        check(f.dto.deletedAt!, WebDavMergeEntityKind.folder, f.dto.id);
      }
    }
    for (final n in remoteNotes.values) {
      check(n.dto.updatedAt, WebDavMergeEntityKind.note, n.dto.id);
      check(n.contentUpdatedAt, WebDavMergeEntityKind.note, n.dto.id);
      if (n.dto.deletedAt != null) {
        check(n.dto.deletedAt!, WebDavMergeEntityKind.note, n.dto.id);
      }
    }
    for (final a in remoteAttachments.values) {
      check(a.dto.updatedAt, WebDavMergeEntityKind.attachment, a.dto.id);
      if (a.dto.deletedAt != null) {
        check(a.dto.deletedAt!, WebDavMergeEntityKind.attachment, a.dto.id);
      }
    }
    final ordering = input.remoteManifest.ordering;
    if (ordering != null) check(ordering.updatedAt, null, null);
  }

  /// Modifica esterna a un `.md` (§7): fingerprint del file diversa dalla
  /// base — anche se il manifest è cambiato, perché un upload legittimo
  /// altrui e un edit esterno successivo sono indistinguibili dal solo
  /// PROPFIND — oppure size incoerente col manifest. Scatta solo un
  /// download di verifica: se l'hash verificato eguaglia il manifest era
  /// un upload legittimo e la ri-pianificazione procede normale; mai
  /// sovrascrivere un contenuto ignoto senza averlo verificato/preservato.
  void _detectExternalNotes() {
    for (final remote in remoteNotes.values) {
      final file = noteFiles[remote.dto.id];
      if (file == null) continue;
      final baseFile = input.base.files[file.path];
      final fingerprintChanged =
          baseFile != null && file.fingerprint.differsFrom(baseFile);
      final sizeMismatch =
          file.sizeBytes != null &&
          remote.sizeBytes > 0 &&
          file.sizeBytes != remote.sizeBytes;
      if (remote.dto.deletedAt != null) {
        if (fingerprintChanged || sizeMismatch) {
          tombExternalPaths.add(file.path);
          _warn(
            WebDavWarningCode.externalNoteModifiedSuspected,
            kind: WebDavMergeEntityKind.note,
            entityId: remote.dto.id,
            path: file.path,
            value: file.mtimeMillis,
          );
        }
        continue;
      }
      final verified = input.verifiedExternalContentHashes[remote.dto.id];
      if (verified != null) {
        if (verified != remote.sha256) {
          externalVerified[remote.dto.id] = verified;
          _warn(
            WebDavWarningCode.externalNoteModified,
            kind: WebDavMergeEntityKind.note,
            entityId: remote.dto.id,
            path: file.path,
            value: file.mtimeMillis,
          );
        }
        continue;
      }
      if (fingerprintChanged || sizeMismatch) {
        externalSuspected.add(remote.dto.id);
        _warn(
          WebDavWarningCode.externalNoteModifiedSuspected,
          kind: WebDavMergeEntityKind.note,
          entityId: remote.dto.id,
          path: file.path,
          value: file.mtimeMillis,
        );
        downloads.add(
          WebDavDownload(
            kind: WebDavMergeEntityKind.note,
            entityId: remote.dto.id,
            path: file.path,
            expectedSha256: remote.sha256,
            reason: WebDavDownloadReason.externalVerification,
          ),
        );
      }
    }
  }

  /// Stessa verifica per i blob allegato: fingerprint diversa dalla base
  /// o size incoerente col manifest = download di verifica, mai
  /// sovrascrittura di un blob ignoto. Hash verificato uguale al manifest
  /// = upload legittimo altrui, ri-pianificazione normale.
  void _detectExternalAttachments() {
    for (final remote in remoteAttachments.values) {
      final file = _primaryAttachmentFile(remote.dto.id);
      if (file == null) continue;
      final baseFile = input.base.files[file.path];
      final fingerprintChanged =
          baseFile != null && file.fingerprint.differsFrom(baseFile);
      final sizeMismatch =
          file.sizeBytes != null &&
          remote.dto.sizeBytes > 0 &&
          file.sizeBytes != remote.dto.sizeBytes;
      if (remote.dto.deletedAt != null) {
        if (fingerprintChanged || sizeMismatch) {
          tombExternalPaths.add(file.path);
          _warn(
            WebDavWarningCode.externalAttachmentModifiedSuspected,
            kind: WebDavMergeEntityKind.attachment,
            entityId: remote.dto.id,
            path: file.path,
            value: file.mtimeMillis,
          );
        }
        continue;
      }
      final verified = input.verifiedExternalContentHashes[remote.dto.id];
      if (verified != null) {
        if (verified != remote.dto.sha256) {
          attachmentExternalVerified[remote.dto.id] = verified;
          _warn(
            WebDavWarningCode.externalAttachmentModified,
            kind: WebDavMergeEntityKind.attachment,
            entityId: remote.dto.id,
            path: file.path,
            value: file.mtimeMillis,
          );
        }
        continue;
      }
      if (fingerprintChanged || sizeMismatch) {
        attachmentExternalSuspected.add(remote.dto.id);
        _warn(
          WebDavWarningCode.externalAttachmentModifiedSuspected,
          kind: WebDavMergeEntityKind.attachment,
          entityId: remote.dto.id,
          path: file.path,
          value: file.mtimeMillis,
        );
        downloads.add(
          WebDavDownload(
            kind: WebDavMergeEntityKind.attachment,
            entityId: remote.dto.id,
            path: file.path,
            expectedSha256: remote.dto.sha256,
            reason: WebDavDownloadReason.externalVerification,
          ),
        );
      }
    }
  }

  // --- Cartelle -----------------------------------------------------------

  FolderChangeDto _folderDto(
    FolderChangeDto t, {
    String? parentId,
    bool clearParent = false,
    int? updatedAt,
    int? deletedAt,
    bool clearDeleted = false,
  }) => FolderChangeDto(
    id: t.id,
    name: t.name,
    parentId: clearParent ? null : (parentId ?? t.parentId),
    updatedAt: updatedAt ?? t.updatedAt,
    deletedAt: clearDeleted ? null : (deletedAt ?? t.deletedAt),
  );

  void _mergeFolders() {
    final ids = {...localFolders.keys, ...remoteFolders.keys};
    for (final id in ids) {
      final local = localFolders[id];
      final remote = remoteFolders[id];
      final base = input.base.folders[id];
      // Mai se stessa tra i discendenti (validatore: descendant self
      // invalido) e mai id vuoti.
      final descF = <String>{
        ...?local?.descendantFolderIds,
        ...?remote?.descendantFolderIds,
      }..removeWhere((d) => d.isEmpty || d == id);
      final descN = <String>{
        ...?local?.descendantNoteIds,
        ...?remote?.descendantNoteIds,
      }..removeWhere((d) => d.isEmpty || d == id);
      final descA = <String>{
        ...?local?.descendantAttachmentIds,
        ...?remote?.descendantAttachmentIds,
      }..removeWhere((d) => d.isEmpty || d == id);

      FolderChangeDto finalDto;
      var remoteDrivenDeletion = false;

      if (remote == null) {
        final l = local!.dto;
        if (l.deletedAt == null &&
            base != null &&
            !base.deleted &&
            webDavFolderMetadataFingerprint(l) == base.metadataFingerprint) {
          // Pulita, nota alla base, assente dal manifest completo:
          // cancellata dall'altro lato (i tombstone non si potano, quindi
          // l'assenza è anomala ma va trattata come cancellazione remota
          // sotto guardia massa, mai come upload che la risuscita).
          final ts = _max2(l.updatedAt, input.remoteManifest.generatedAt);
          finalDto = _folderDto(l, updatedAt: ts, deletedAt: ts);
          remoteDrivenDeletion = true;
          _warn(
            WebDavWarningCode.remoteDeletionImpliedByAbsence,
            kind: WebDavMergeEntityKind.folder,
            entityId: id,
          );
        } else {
          finalDto = l;
        }
      } else if (local == null) {
        finalDto = remote.dto;
      } else {
        final l = local.dto;
        final r = remote.dto;
        final lFp = webDavFolderMetadataFingerprint(l);
        final rFp = webDavFolderMetadataFingerprint(r);
        final lDiv = base == null || lFp != base.metadataFingerprint;
        final rDiv = base == null || rFp != base.metadataFingerprint;
        if (l.deletedAt != null && r.deletedAt != null) {
          final ts = _max2(l.updatedAt, r.updatedAt);
          finalDto = _folderDto(
            l.updatedAt >= r.updatedAt ? l : r,
            updatedAt: ts,
            deletedAt: _max2(l.deletedAt!, r.deletedAt!),
          );
        } else if (l.deletedAt != null || r.deletedAt != null) {
          final tombIsLocal = l.deletedAt != null;
          final tomb = tombIsLocal ? l : r;
          final active = tombIsLocal ? r : l;
          final activeDiv = tombIsLocal ? rDiv : lDiv;
          final tombDiv = tombIsLocal ? lDiv : rDiv;
          final tombTime = tomb.deletedAt ?? tomb.updatedAt;
          if (!activeDiv) {
            finalDto = tomb;
            remoteDrivenDeletion = !tombIsLocal;
          } else if (!tombDiv) {
            finalDto = active;
          } else if (active.updatedAt > tombTime) {
            finalDto = active;
            _warn(
              WebDavWarningCode.deleteVsEdit,
              kind: WebDavMergeEntityKind.folder,
              entityId: id,
            );
          } else {
            // Parità delete-vs-edit: vince il tombstone (deterministico).
            finalDto = tomb;
            remoteDrivenDeletion = !tombIsLocal;
            _warn(
              WebDavWarningCode.deleteVsEdit,
              kind: WebDavMergeEntityKind.folder,
              entityId: id,
            );
          }
        } else if (lFp == rFp) {
          finalDto = l.updatedAt >= r.updatedAt ? l : r;
        } else if (lDiv && !rDiv) {
          finalDto = l;
        } else if (rDiv && !lDiv) {
          finalDto = r;
        } else {
          // Entrambi divergenti: LWW, parità -> fingerprint maggiore
          // (deterministico tra dispositivi, niente flip-flop).
          final winner = l.updatedAt != r.updatedAt
              ? (l.updatedAt > r.updatedAt ? l : r)
              : (lFp.compareTo(rFp) > 0 ? l : r);
          finalDto = _folderDto(
            winner,
            updatedAt: _max2(l.updatedAt, r.updatedAt),
          );
          _warn(
            WebDavWarningCode.metadataConflict,
            kind: WebDavMergeEntityKind.folder,
            entityId: id,
          );
        }
      }

      final classified = {...descF, ...descN, ...descA};
      final descU = <String>{
        ...?local?.descendantIds,
        ...?remote?.descendantIds,
      }.difference(classified)..removeWhere((d) => d.isEmpty || d == id);
      final outcome = _FolderOutcome(finalDto, descF, descN, descA, descU)
        ..remoteDrivenDeletion = remoteDrivenDeletion;
      folderOutcomes[id] = outcome;
    }
  }

  /// Cascata §6.6: i discendenti registrati nel tombstone di una cartella
  /// finale cancellata vengono forzati a tombstone a prescindere da
  /// `updatedAt`. BFS O(n): ogni cartella processata una volta.
  void _applyCascade() {
    final queue = <String>[
      for (final e in folderOutcomes.entries)
        if (e.value.dto.deletedAt != null) e.key,
    ]..sort();
    final processed = <String>{};
    for (var i = 0; i < queue.length; i++) {
      final folderId = queue[i];
      if (!processed.add(folderId)) continue;
      final outcome = folderOutcomes[folderId]!;
      final local = localFolders[folderId];
      final side = (local != null && local.dirty && local.dto.deletedAt != null)
          ? WebDavSide.local
          : (remoteFolders[folderId]?.dto.deletedAt != null
                ? WebDavSide.remote
                : WebDavSide.local);
      final tombTime = outcome.dto.deletedAt ?? outcome.dto.updatedAt;

      // Classifica i discendenti non tipizzati per lookup O(1) ciascuno;
      // gli irrisolvibili vengono filtrati dal manifest risultante (il
      // validatore reale ammette solo descendant_ids di entità presenti
      // nel manifest, mai ignoti o la cartella stessa).
      if (outcome.descUnclassified.isNotEmpty) {
        final unresolved = <String>{};
        for (final descId in outcome.descUnclassified) {
          if (folderOutcomes.containsKey(descId) ||
              input.base.folders.containsKey(descId)) {
            outcome.descFolders.add(descId);
          } else if (localNotes.containsKey(descId) ||
              remoteNotes.containsKey(descId) ||
              input.base.notes.containsKey(descId)) {
            outcome.descNotes.add(descId);
            forcedNotes.putIfAbsent(
              descId,
              () => (folderId: folderId, side: side),
            );
          } else if (localAttachments.containsKey(descId) ||
              remoteAttachments.containsKey(descId) ||
              input.base.attachments.containsKey(descId)) {
            outcome.descAttachments.add(descId);
            forcedAttachments.putIfAbsent(
              descId,
              () => (folderId: folderId, side: side),
            );
          } else {
            unresolved.add(descId);
          }
        }
        outcome.descUnclassified = unresolved;
      }

      for (final descId in outcome.descFolders.toList()..sort()) {
        final desc = folderOutcomes[descId];
        if (desc == null) {
          // Discendente noto a chi cancella ma assente ovunque: il
          // tombstone va comunque nel manifest, o risorge da un
          // dispositivo offline a lungo.
          folderOutcomes[descId] = _FolderOutcome(
            FolderChangeDto(
              id: descId,
              name: '',
              parentId: folderId,
              updatedAt: outcome.dto.updatedAt,
              deletedAt: tombTime,
            ),
            <String>{},
            <String>{},
            <String>{},
          )..remoteDrivenDeletion = side == WebDavSide.remote;
          forced.add(
            WebDavForcedCascadeTombstone(
              kind: WebDavMergeEntityKind.folder,
              entityId: descId,
              sourceFolderId: folderId,
              sourceSide: side,
            ),
          );
          queue.add(descId);
        } else if (desc.dto.deletedAt == null) {
          desc.dto = _folderDto(
            desc.dto,
            updatedAt: _max2(desc.dto.updatedAt, outcome.dto.updatedAt),
            deletedAt: tombTime,
          );
          // Provenienza per discendente: una riga locale pulita attiva
          // forzata a tombstone non è stata cancellata dall'utente su
          // questo dispositivo (la cascata locale l'avrebbe marcata
          // dirty): conta remote-driven per la guardia massa anche se
          // il tombstone cartella è locale dirty.
          final descLocal = localFolders[descId];
          desc.remoteDrivenDeletion =
              side == WebDavSide.remote ||
              (descLocal != null &&
                  descLocal.dto.deletedAt == null &&
                  !descLocal.dirty);
          forced.add(
            WebDavForcedCascadeTombstone(
              kind: WebDavMergeEntityKind.folder,
              entityId: descId,
              sourceFolderId: folderId,
              sourceSide: side,
            ),
          );
          _warn(
            WebDavWarningCode.cascadeForcedTombstone,
            kind: WebDavMergeEntityKind.folder,
            entityId: descId,
          );
          queue.add(descId);
        }
      }
      for (final descId in outcome.descNotes) {
        forcedNotes.putIfAbsent(descId, () => (folderId: folderId, side: side));
      }
      for (final descId in outcome.descAttachments) {
        forcedAttachments.putIfAbsent(
          descId,
          () => (folderId: folderId, side: side),
        );
      }
    }
  }

  // --- Note ---------------------------------------------------------------

  NoteChangeDto _noteDto(
    NoteChangeDto t, {
    String? content,
    String? folderId,
    bool clearFolder = false,
    int? updatedAt,
    int? deletedAt,
    bool clearDeleted = false,
  }) => NoteChangeDto(
    id: t.id,
    title: t.title,
    content: content ?? t.content,
    folderId: clearFolder ? null : (folderId ?? t.folderId),
    isFavorite: t.isFavorite,
    isPinned: t.isPinned,
    orderIndex: t.orderIndex,
    createdAt: t.createdAt,
    updatedAt: updatedAt ?? t.updatedAt,
    deletedAt: clearDeleted ? null : (deletedAt ?? t.deletedAt),
  );

  void _addNoteDownload(
    String id,
    String expectedSha,
    WebDavDownloadReason reason,
  ) {
    final file = noteFiles[id];
    if (file == null) return;
    downloads.add(
      WebDavDownload(
        kind: WebDavMergeEntityKind.note,
        entityId: id,
        path: file.path,
        expectedSha256: expectedSha,
        reason: reason,
      ),
    );
  }

  void _addNoteUpload(WebDavLocalNote local, WebDavUploadReason reason) {
    // Mai sovrascrivere un file sospetto di modifica esterna non ancora
    // verificato: il piano provvisorio non deve contenere l'upload.
    if (externalSuspected.contains(local.dto.id)) return;
    uploads.add(
      WebDavUpload(
        kind: WebDavMergeEntityKind.note,
        entityId: local.dto.id,
        path: webDavNoteRemotePath(local.dto.id),
        sha256: local.contentHash,
        sizeBytes: local.contentSizeBytes,
        reason: reason,
      ),
    );
  }

  /// Copia di conflitto per una versione attiva perdente. [side] local usa
  /// il DTO locale; remote scarica prima di sovrascrivere; external usa i
  /// byte già in cache dal pre-pass.
  /// Ritorna false se la copia è impossibile (contenuto remoto assente):
  /// il chiamante dichiara il blocco invece di perdere la perdente.
  bool _addConflictCopy({
    required String noteId,
    required WebDavSide side,
    required String title,
    required String? folderId,
    required String hash,
    required int contentUpdatedAt,
    required WebDavWarningCode reason,
  }) {
    if (hash.isEmpty) return true;
    // Dedupe O(1): stessa versione perdente da due strade = una copia sola.
    if (!_copyKeys.add('$noteId\u0000$hash')) return true;
    final copy = _Copy(
      noteId,
      side,
      title,
      folderId,
      hash,
      contentUpdatedAt,
      reason,
    );
    copies.add(copy);
    if (side == WebDavSide.remote && !noteFiles.containsKey(noteId)) {
      copy.contentAvailable = false;
      _warn(
        WebDavWarningCode.conflictCopyUnavailable,
        kind: WebDavMergeEntityKind.note,
        entityId: noteId,
        path: webDavNoteRemotePath(noteId),
      );
      _warn(
        WebDavWarningCode.missingRemoteNoteFile,
        kind: WebDavMergeEntityKind.note,
        entityId: noteId,
        path: webDavNoteRemotePath(noteId),
      );
      return false;
    }
    if (side == WebDavSide.remote) {
      _addNoteDownload(noteId, hash, WebDavDownloadReason.remoteConflictCopy);
    }
    return true;
  }

  void _mergeNotes() {
    final ids = <String>{
      ...localNotes.keys,
      ...remoteNotes.keys,
      ...forcedNotes.keys,
    };
    for (final id in ids) {
      final local = localNotes[id];
      final remote = remoteNotes[id];
      final base = input.base.notes[id];
      final forcedInfo = forcedNotes[id];
      final file = noteFiles[id];

      // Contenuto remoto effettivo: una modifica esterna verificata
      // sostituisce hash/timestamp del manifest (mtime del file) e viene
      // trattata come modifica remota a prescindere dal timestamp (§7:
      // se il locale non diverge vince lei anche con mtime vecchio).
      final externalHash = externalVerified[id];
      final remoteHash = externalHash ?? remote?.sha256 ?? '';
      final remoteCua = externalHash != null
          ? (file?.mtimeMillis ?? remote!.contentUpdatedAt)
          : (remote?.contentUpdatedAt ?? 0);
      final remoteSize = externalHash != null
          ? (input.verifiedExternalContentSizes[id] ??
                file?.sizeBytes ??
                remote!.sizeBytes)
          : (remote?.sizeBytes ?? 0);
      final remoteSource = externalHash != null
          ? WebDavContentSource.externalFile
          : WebDavContentSource.remoteManifest;

      if (forcedInfo != null) {
        _mergeForcedNote(
          id,
          local,
          remote,
          base,
          forcedInfo,
          remoteHash,
          remoteCua,
          remoteSize,
        );
        continue;
      }

      if (remote == null) {
        final l = local!;
        if (l.dto.deletedAt == null &&
            base != null &&
            !base.deleted &&
            l.contentHash == base.contentHash &&
            webDavNoteMetadataFingerprint(l.dto) == base.metadataFingerprint) {
          final ts = _max2(l.dto.updatedAt, input.remoteManifest.generatedAt);
          final outcome = _NoteOutcome(
            _noteDto(l.dto, content: '', updatedAt: ts, deletedAt: ts),
            l.contentHash,
            l.contentUpdatedAt,
            l.contentSizeBytes,
            WebDavContentSource.tombstone,
          )..remoteDrivenDeletion = true;
          noteOutcomes[id] = outcome;
          _warn(
            WebDavWarningCode.remoteDeletionImpliedByAbsence,
            kind: WebDavMergeEntityKind.note,
            entityId: id,
          );
        } else if (l.dto.deletedAt != null) {
          noteOutcomes[id] = _NoteOutcome(
            _noteDto(l.dto, content: ''),
            l.contentHash,
            l.contentUpdatedAt,
            l.contentSizeBytes,
            WebDavContentSource.tombstone,
          );
        } else {
          noteOutcomes[id] = _NoteOutcome(
            l.dto,
            l.contentHash,
            l.contentUpdatedAt,
            l.contentSizeBytes,
            WebDavContentSource.local,
          );
          // File già presente e identico alla base: manifest da riscrivere
          // ma contenuto già remoto, niente upload.
          final knownFile =
              file != null &&
              base != null &&
              l.contentHash == base.contentHash &&
              input.base.files[file.path] != null &&
              !file.fingerprint.differsFrom(input.base.files[file.path]!);
          if (!knownFile) {
            _addNoteUpload(
              l,
              file == null
                  ? WebDavUploadReason.restoreMissingRemoteFile
                  : WebDavUploadReason.localContent,
            );
          }
        }
        continue;
      }

      if (local == null) {
        final r = remote.dto;
        if (r.deletedAt != null) {
          noteOutcomes[id] = _NoteOutcome(
            _noteDto(r, content: ''),
            remoteHash,
            remoteCua,
            remoteSize,
            WebDavContentSource.tombstone,
          );
        } else if (file == null && externalHash == null) {
          // Voce attiva senza file e senza copia locale: errore riparabile,
          // mai cancellazione (§6.7). Manifest invariato, retry al giro dopo.
          final outcome =
              _NoteOutcome(
                  _noteDto(r, content: ''),
                  remoteHash,
                  remoteCua,
                  remoteSize,
                  WebDavContentSource.none,
                )
                ..blocked = true
                ..keepBase = true;
          noteOutcomes[id] = outcome;
          _warn(
            WebDavWarningCode.missingRemoteNoteFile,
            kind: WebDavMergeEntityKind.note,
            entityId: id,
            path: webDavNoteRemotePath(id),
          );
        } else {
          noteOutcomes[id] = _NoteOutcome(
            _noteDto(r, content: ''),
            remoteHash,
            remoteCua,
            remoteSize,
            remoteSource,
          );
          if (externalHash == null) {
            _addNoteDownload(
              id,
              remoteHash,
              WebDavDownloadReason.remoteContent,
            );
          }
        }
        continue;
      }

      // Entrambi presenti.
      final l = local;
      final r = remote.dto;
      final lFp = webDavNoteMetadataFingerprint(l.dto);
      final rFp = webDavNoteMetadataFingerprint(r);
      final lContentDiv = base == null || l.contentHash != base.contentHash;
      final rContentDiv = base == null || remoteHash != base.contentHash;
      final lMetaDiv = base == null || lFp != base.metadataFingerprint;
      final rMetaDiv = base == null || rFp != base.metadataFingerprint;

      if (l.dto.deletedAt != null && r.deletedAt != null) {
        final ts = _max2(l.dto.updatedAt, r.updatedAt);
        noteOutcomes[id] = _NoteOutcome(
          _noteDto(
            l.dto.updatedAt >= r.updatedAt ? l.dto : r,
            content: '',
            updatedAt: ts,
            deletedAt: _max2(l.dto.deletedAt!, r.deletedAt!),
          ),
          remote.sha256.isNotEmpty ? remote.sha256 : l.contentHash,
          _max2(l.contentUpdatedAt, remoteCua),
          remote.sha256.isNotEmpty ? remote.sizeBytes : l.contentSizeBytes,
          WebDavContentSource.tombstone,
        );
        continue;
      }

      if (l.dto.deletedAt != null || r.deletedAt != null) {
        _mergeNoteDeleteVsEdit(
          id,
          l,
          remote,
          base,
          remoteHash,
          remoteCua,
          remoteSize,
          remoteSource,
          lContentDiv: lContentDiv,
          rContentDiv: rContentDiv,
          lMetaDiv: lMetaDiv,
          rMetaDiv: rMetaDiv,
        );
        continue;
      }

      // Entrambi attivi: contenuto e metadati si fondono indipendentemente
      // (§5). Un pin locale + edit testo remoto = entrambi sopravvivono.
      // --- contenuto
      WebDavSide contentWinner;
      var contentConflict = false;
      if (l.contentHash == remoteHash) {
        contentWinner = WebDavSide.remote;
      } else if (lContentDiv && !rContentDiv) {
        contentWinner = WebDavSide.local;
      } else if (rContentDiv && !lContentDiv) {
        contentWinner = externalHash != null
            ? WebDavSide.external
            : WebDavSide.remote;
      } else {
        // Divergenza da entrambi (o nessuna base): vince
        // content_updated_at maggiore; parità con hash diversi = conflitto
        // (§7), vincitore deterministico = hash maggiore, così due
        // dispositivi convergono invece di ribaltarsi il manifest.
        contentConflict = true;
        if (l.contentUpdatedAt != remoteCua) {
          contentWinner = l.contentUpdatedAt > remoteCua
              ? WebDavSide.local
              : (externalHash != null
                    ? WebDavSide.external
                    : WebDavSide.remote);
        } else {
          contentWinner = l.contentHash.compareTo(remoteHash) > 0
              ? WebDavSide.local
              : (externalHash != null
                    ? WebDavSide.external
                    : WebDavSide.remote);
        }
      }

      // Vincitore remoto ma file assente e contenuto locale diverso: non
      // si può applicare né sovrascrivere il manifest con il locale (che
      // revertirebbe in silenzio l'edit remoto). Blocco riparabile.
      if (contentWinner == WebDavSide.remote &&
          file == null &&
          l.contentHash != remoteHash) {
        final outcome =
            _NoteOutcome(
                l.dto,
                l.contentHash,
                l.contentUpdatedAt,
                l.contentSizeBytes,
                WebDavContentSource.local,
              )
              ..blocked = true
              ..keepBase = true
              ..manifestOverride = remote;
        noteOutcomes[id] = outcome;
        _warn(
          WebDavWarningCode.missingRemoteNoteFile,
          kind: WebDavMergeEntityKind.note,
          entityId: id,
          path: webDavNoteRemotePath(id),
        );
        continue;
      }

      if (contentConflict) {
        _warn(
          WebDavWarningCode.contentConflict,
          kind: WebDavMergeEntityKind.note,
          entityId: id,
        );
        if (contentWinner == WebDavSide.local) {
          final copyAvailable = _addConflictCopy(
            noteId: id,
            side: externalHash != null
                ? WebDavSide.external
                : WebDavSide.remote,
            title: r.title,
            folderId: r.folderId,
            hash: remoteHash,
            contentUpdatedAt: remoteCua,
            reason: WebDavWarningCode.contentConflict,
          );
          if (!copyAvailable) {
            // Copia impossibile dichiarata = blocco riparabile: non
            // sovrascrivere il manifest finché il file perdente non
            // ricompare o l'utente non risolve.
            noteOutcomes[id] =
                _NoteOutcome(
                    l.dto,
                    l.contentHash,
                    l.contentUpdatedAt,
                    l.contentSizeBytes,
                    WebDavContentSource.local,
                  )
                  ..blocked = true
                  ..keepBase = true
                  ..manifestOverride = remote;
            continue;
          }
        } else {
          _addConflictCopy(
            noteId: id,
            side: WebDavSide.local,
            title: l.dto.title,
            folderId: l.dto.folderId,
            hash: l.contentHash,
            contentUpdatedAt: l.contentUpdatedAt,
            reason: WebDavWarningCode.contentConflict,
          );
        }
      }

      // --- metadati
      NoteChangeDto metaWinner;
      if (lFp == rFp) {
        metaWinner = l.dto.updatedAt >= r.updatedAt ? l.dto : r;
      } else if (lMetaDiv && !rMetaDiv) {
        metaWinner = l.dto;
      } else if (rMetaDiv && !lMetaDiv) {
        metaWinner = r;
      } else {
        metaWinner = l.dto.updatedAt != r.updatedAt
            ? (l.dto.updatedAt > r.updatedAt ? l.dto : r)
            : (lFp.compareTo(rFp) > 0 ? l.dto : r);
        _warn(
          WebDavWarningCode.metadataConflict,
          kind: WebDavMergeEntityKind.note,
          entityId: id,
        );
      }

      final finalHash = contentWinner == WebDavSide.local
          ? l.contentHash
          : remoteHash;
      final finalCua = l.contentHash == remoteHash
          ? _max2(l.contentUpdatedAt, remoteCua)
          : (contentWinner == WebDavSide.local
                ? l.contentUpdatedAt
                : remoteCua);
      final finalSize = contentWinner == WebDavSide.local
          ? l.contentSizeBytes
          : remoteSize;
      final source = contentWinner == WebDavSide.local
          ? WebDavContentSource.local
          : remoteSource;
      final merged = _noteDto(
        metaWinner,
        content: contentWinner == WebDavSide.local ? l.dto.content : '',
        updatedAt: _max2(l.dto.updatedAt, r.updatedAt),
        clearDeleted: true,
      );
      noteOutcomes[id] = _NoteOutcome(
        merged,
        finalHash,
        finalCua,
        finalSize,
        source,
      );

      // --- trasferimenti contenuto
      if (contentWinner == WebDavSide.local) {
        if (file == null ||
            remote.sha256 != finalHash ||
            externalHash != null) {
          _addNoteUpload(
            l,
            file == null
                ? WebDavUploadReason.restoreMissingRemoteFile
                : WebDavUploadReason.localContent,
          );
        }
      } else if (l.contentHash == remoteHash) {
        if (file == null) {
          // Cancellazione esterna del file ≠ tombstone: ripristina e
          // avvisa (§7). Il contenuto locale è identico al manifest.
          _addNoteUpload(l, WebDavUploadReason.restoreMissingRemoteFile);
          _warn(
            input.base.files.containsKey(webDavNoteRemotePath(id))
                ? WebDavWarningCode.externalNoteDeleted
                : WebDavWarningCode.missingRemoteNoteFile,
            kind: WebDavMergeEntityKind.note,
            entityId: id,
            path: webDavNoteRemotePath(id),
          );
        }
      } else if (externalHash == null) {
        _addNoteDownload(id, remoteHash, WebDavDownloadReason.remoteContent);
      }
    }
  }

  void _mergeForcedNote(
    String id,
    WebDavLocalNote? local,
    WebDavRemoteNote? remote,
    WebDavBaseNote? base,
    ({String folderId, WebDavSide side}) forcedInfo,
    String remoteHash,
    int remoteCua,
    int remoteSize,
  ) {
    final folderOutcome = folderOutcomes[forcedInfo.folderId];
    final tombTime =
        folderOutcome?.dto.deletedAt ??
        folderOutcome?.dto.updatedAt ??
        input.nowMillis;
    final template = local?.dto ?? remote?.dto;
    final updatedAt = _max3(
      folderOutcome?.dto.updatedAt ?? 0,
      local?.dto.updatedAt ?? 0,
      remote?.dto.updatedAt ?? 0,
    );
    final dto = template != null
        ? _noteDto(
            template,
            content: '',
            updatedAt: updatedAt,
            deletedAt: tombTime,
          )
        : NoteChangeDto(
            id: id,
            title: '',
            content: '',
            folderId: forcedInfo.folderId,
            isFavorite: false,
            isPinned: false,
            orderIndex: 0,
            createdAt: tombTime,
            updatedAt: updatedAt,
            deletedAt: tombTime,
          );
    final outcome =
        _NoteOutcome(
            dto,
            remoteHash.isNotEmpty ? remoteHash : (local?.contentHash ?? ''),
            _max2(local?.contentUpdatedAt ?? 0, remoteCua),
            remoteHash.isNotEmpty ? remoteSize : (local?.contentSizeBytes ?? 0),
            WebDavContentSource.tombstone,
          )
          // Provenienza per discendente (vedi cascata cartelle): pulita
          // attiva locale forzata = remote-driven anche con tombstone
          // cartella locale dirty.
          ..remoteDrivenDeletion =
              forcedInfo.side == WebDavSide.remote ||
              (local != null && local.dto.deletedAt == null && !local.dirty);
    noteOutcomes[id] = outcome;

    final wasActive =
        (local != null && local.dto.deletedAt == null) ||
        (remote != null && remote.dto.deletedAt == null) ||
        (local == null && remote == null);
    if (wasActive) {
      forced.add(
        WebDavForcedCascadeTombstone(
          kind: WebDavMergeEntityKind.note,
          entityId: id,
          sourceFolderId: forcedInfo.folderId,
          sourceSide: forcedInfo.side,
        ),
      );
      _warn(
        WebDavWarningCode.cascadeForcedTombstone,
        kind: WebDavMergeEntityKind.note,
        entityId: id,
      );
    }
    // Copia di conflitto per le versioni attive che divergono dalla base
    // (§6.6: note locali dirty che perdono; simmetrico per il remoto
    // editato dopo la cancellazione). Contenuto noto alla base = nessun
    // salvataggio: era già noto a chi ha cancellato.
    if (local != null &&
        local.dto.deletedAt == null &&
        (base == null || local.contentHash != base.contentHash)) {
      _addConflictCopy(
        noteId: id,
        side: WebDavSide.local,
        title: local.dto.title,
        folderId: local.dto.folderId,
        hash: local.contentHash,
        contentUpdatedAt: local.contentUpdatedAt,
        reason: WebDavWarningCode.cascadeForcedTombstone,
      );
    }
    if (remote != null &&
        remote.dto.deletedAt == null &&
        (base == null || remoteHash != base.contentHash)) {
      _addConflictCopy(
        noteId: id,
        side: externalVerified.containsKey(id)
            ? WebDavSide.external
            : WebDavSide.remote,
        title: remote.dto.title,
        folderId: remote.dto.folderId,
        hash: remoteHash,
        contentUpdatedAt: remoteCua,
        reason: WebDavWarningCode.cascadeForcedTombstone,
      );
    }
  }

  void _mergeNoteDeleteVsEdit(
    String id,
    WebDavLocalNote l,
    WebDavRemoteNote remote,
    WebDavBaseNote? base,
    String remoteHash,
    int remoteCua,
    int remoteSize,
    WebDavContentSource remoteSource, {
    required bool lContentDiv,
    required bool rContentDiv,
    required bool lMetaDiv,
    required bool rMetaDiv,
  }) {
    final r = remote.dto;
    final tombIsLocal = l.dto.deletedAt != null;
    final activeDiv = tombIsLocal
        ? (rContentDiv || rMetaDiv)
        : (lContentDiv || lMetaDiv);
    final tombDiv = tombIsLocal
        ? (lContentDiv || lMetaDiv)
        : (rContentDiv || rMetaDiv);
    final tombTime = tombIsLocal
        ? (l.dto.deletedAt ?? l.dto.updatedAt)
        : (r.deletedAt ?? r.updatedAt);
    final activeTime = tombIsLocal
        ? _max2(remoteCua, r.updatedAt)
        : _max2(l.contentUpdatedAt, l.dto.updatedAt);

    final bool activeWins;
    if (!activeDiv) {
      activeWins = false;
    } else if (!tombDiv) {
      activeWins = true;
    } else {
      activeWins = activeTime > tombTime;
      _warn(
        WebDavWarningCode.deleteVsEdit,
        kind: WebDavMergeEntityKind.note,
        entityId: id,
      );
    }

    if (activeWins) {
      if (tombIsLocal) {
        // Edit remoto più recente del tombstone locale: risorge.
        if (noteFiles[id] == null &&
            remoteSource == WebDavContentSource.remoteManifest &&
            l.contentHash != remoteHash) {
          final outcome =
              _NoteOutcome(
                  _noteDto(l.dto, content: ''),
                  l.contentHash,
                  l.contentUpdatedAt,
                  l.contentSizeBytes,
                  WebDavContentSource.tombstone,
                )
                ..blocked = true
                ..keepBase = true
                ..manifestOverride = remote;
          noteOutcomes[id] = outcome;
          _warn(
            WebDavWarningCode.missingRemoteNoteFile,
            kind: WebDavMergeEntityKind.note,
            entityId: id,
            path: webDavNoteRemotePath(id),
          );
          return;
        }
        noteOutcomes[id] = _NoteOutcome(
          _noteDto(r, content: '', clearDeleted: true),
          remoteHash,
          remoteCua,
          remoteSize,
          remoteSource,
        );
        if (remoteSource == WebDavContentSource.remoteManifest &&
            l.contentHash != remoteHash) {
          _addNoteDownload(id, remoteHash, WebDavDownloadReason.remoteContent);
        }
      } else {
        noteOutcomes[id] = _NoteOutcome(
          _noteDto(l.dto, clearDeleted: true),
          l.contentHash,
          l.contentUpdatedAt,
          l.contentSizeBytes,
          WebDavContentSource.local,
        );
        if (noteFiles[id] == null || remote.sha256 != l.contentHash) {
          _addNoteUpload(
            l,
            noteFiles[id] == null
                ? WebDavUploadReason.restoreMissingRemoteFile
                : WebDavUploadReason.localContent,
          );
        }
      }
      return;
    }

    // Vince il tombstone: copia della versione attiva perdente se il suo
    // contenuto diverge dalla base (solo metadati divergenti = niente
    // copia, come DATA-02).
    final activeTemplate = tombIsLocal ? r : l.dto;
    final outcome = _NoteOutcome(
      _noteDto(
        activeTemplate,
        content: '',
        updatedAt: _max2(l.dto.updatedAt, r.updatedAt),
        deletedAt: tombTime,
      ),
      tombIsLocal ? remoteHash : l.contentHash,
      tombIsLocal ? remoteCua : l.contentUpdatedAt,
      tombIsLocal ? remoteSize : l.contentSizeBytes,
      WebDavContentSource.tombstone,
    )..remoteDrivenDeletion = !tombIsLocal;
    noteOutcomes[id] = outcome;
    final activeHash = tombIsLocal ? remoteHash : l.contentHash;
    if (base == null || activeHash != base.contentHash) {
      final copyAvailable = _addConflictCopy(
        noteId: id,
        side: tombIsLocal
            ? (remoteSource == WebDavContentSource.externalFile
                  ? WebDavSide.external
                  : WebDavSide.remote)
            : WebDavSide.local,
        title: activeTemplate.title,
        folderId: activeTemplate.folderId,
        hash: activeHash,
        contentUpdatedAt: tombIsLocal ? remoteCua : l.contentUpdatedAt,
        reason: WebDavWarningCode.deleteVsEdit,
      );
      if (!copyAvailable && tombIsLocal) {
        outcome
          ..blocked = true
          ..keepBase = true
          ..manifestOverride = remote;
      }
    }
  }

  // --- Allegati -----------------------------------------------------------

  AttachmentChangeDto _attachmentDto(
    AttachmentChangeDto t, {
    String? name,
    String? folderId,
    bool clearFolder = false,
    String? kind,
    String? mime,
    int? sizeBytes,
    String? sha256,
    int? updatedAt,
    int? deletedAt,
    bool clearDeleted = false,
  }) => AttachmentChangeDto(
    id: t.id,
    name: name ?? t.name,
    folderId: clearFolder ? null : (folderId ?? t.folderId),
    kind: kind ?? t.kind,
    mime: mime ?? t.mime,
    sizeBytes: sizeBytes ?? t.sizeBytes,
    sha256: sha256 ?? t.sha256,
    isFavorite: t.isFavorite,
    isPinned: t.isPinned,
    createdAt: t.createdAt,
    updatedAt: updatedAt ?? t.updatedAt,
    deletedAt: clearDeleted ? null : (deletedAt ?? t.deletedAt),
  );

  static String? _extensionForMime(String mime) => switch (mime) {
    'application/pdf' => 'pdf',
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    _ => null,
  };

  /// Path upload allegato: esistente solo se estensione coerente col mime
  /// finale; mime cambiato = null, l'integratore deriva la nuova
  /// destinazione dall'allowlist (mai riusare il path con estensione
  /// vecchia).
  String? _attachmentUploadPath(
    String id,
    String mime,
    WebDavRemoteFile? file,
  ) {
    if (file == null) return null;
    final ext = _extensionForMime(mime);
    if (ext == null) return null;
    return file.path == 'attachments/$id.$ext' ? file.path : null;
  }

  /// Copia preservazione blob perdente. Ritorna false se impossibile
  /// (file remoto assente): dichiarata `contentAvailable=false`.
  bool _addAttachmentCopy({
    required String attachmentId,
    required WebDavSide side,
    required AttachmentChangeDto template,
    required String sha256,
    required int sizeBytes,
    required WebDavWarningCode reason,
    bool forceRoot = false,
  }) {
    if (sha256.isEmpty) return true;
    if (!_attachmentCopyKeys.add('$attachmentId\u0000$sha256')) return true;
    final folderId =
        !forceRoot &&
            template.folderId != null &&
            folderOutcomes[template.folderId]?.dto.deletedAt == null
        ? template.folderId
        : null;
    var available = true;
    if (side == WebDavSide.remote) {
      final file = _primaryAttachmentFile(attachmentId);
      if (file == null) {
        available = false;
        _warn(
          WebDavWarningCode.conflictCopyUnavailable,
          kind: WebDavMergeEntityKind.attachment,
          entityId: attachmentId,
        );
        _warn(
          WebDavWarningCode.missingRemoteAttachmentFile,
          kind: WebDavMergeEntityKind.attachment,
          entityId: attachmentId,
        );
      } else {
        downloads.add(
          WebDavDownload(
            kind: WebDavMergeEntityKind.attachment,
            entityId: attachmentId,
            path: file.path,
            expectedSha256: sha256,
            reason: WebDavDownloadReason.remoteConflictCopy,
          ),
        );
      }
    }
    attachmentCopies.add(
      WebDavAttachmentConflictCopy(
        attachmentId: attachmentId,
        loserSide: side,
        name: template.name,
        folderId: folderId,
        kind: template.kind,
        mime: template.mime,
        sha256: sha256,
        sizeBytes: sizeBytes,
        reason: reason,
        contentAvailable: available,
      ),
    );
    return available;
  }

  void _addAttachmentUpload(
    String id,
    String mime,
    WebDavRemoteFile? file,
    String sha256,
    int sizeBytes,
    WebDavUploadReason reason,
  ) {
    // Mai sovrascrivere un blob sospetto esterno non verificato.
    if (attachmentExternalSuspected.contains(id)) return;
    uploads.add(
      WebDavUpload(
        kind: WebDavMergeEntityKind.attachment,
        entityId: id,
        path: _attachmentUploadPath(id, mime, file),
        sha256: sha256,
        sizeBytes: sizeBytes,
        reason: reason,
      ),
    );
  }

  void _mergeAttachments() {
    final ids = <String>{
      ...localAttachments.keys,
      ...remoteAttachments.keys,
      ...forcedAttachments.keys,
    };
    for (final id in ids) {
      final local = localAttachments[id];
      final remote = remoteAttachments[id];
      final base = input.base.attachments[id];
      final forcedInfo = forcedAttachments[id];
      final file = _primaryAttachmentFile(id);
      final externalHash = attachmentExternalVerified[id];
      final remoteBlobSha = externalHash ?? remote?.dto.sha256 ?? '';
      final remoteBlobSize = externalHash != null
          ? (input.verifiedExternalContentSizes[id] ??
                file?.sizeBytes ??
                remote!.dto.sizeBytes)
          : (remote?.dto.sizeBytes ?? 0);
      final remoteBlobSide = externalHash != null
          ? WebDavSide.external
          : WebDavSide.remote;

      if (forcedInfo != null) {
        final folderOutcome = folderOutcomes[forcedInfo.folderId];
        final tombTime =
            folderOutcome?.dto.deletedAt ??
            folderOutcome?.dto.updatedAt ??
            input.nowMillis;
        final template = local?.dto ?? remote?.dto;
        final dto = template != null
            ? _attachmentDto(
                template,
                updatedAt: _max3(
                  folderOutcome?.dto.updatedAt ?? 0,
                  local?.dto.updatedAt ?? 0,
                  remote?.dto.updatedAt ?? 0,
                ),
                deletedAt: tombTime,
              )
            : AttachmentChangeDto(
                id: id,
                name: '',
                folderId: forcedInfo.folderId,
                // kind/mime validi: un tombstone con valori vuoti
                // fallirebbe la validazione in encode del manifest.
                kind: 'pdf',
                mime: 'application/pdf',
                sizeBytes: 0,
                sha256: '',
                isFavorite: false,
                isPinned: false,
                createdAt: tombTime,
                updatedAt: tombTime,
                deletedAt: tombTime,
              );
        attachmentOutcomes[id] = _AttachmentOutcome(dto)
          // Provenienza per discendente: pulito attivo locale forzato =
          // remote-driven per la guardia anche con tombstone cartella
          // locale dirty.
          ..remoteDrivenDeletion =
              forcedInfo.side == WebDavSide.remote ||
              (local != null && local.dto.deletedAt == null && !local.dirty);
        final wasActive =
            (local != null && local.dto.deletedAt == null) ||
            (remote != null && remote.dto.deletedAt == null) ||
            (local == null && remote == null);
        if (wasActive) {
          forced.add(
            WebDavForcedCascadeTombstone(
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
              sourceFolderId: forcedInfo.folderId,
              sourceSide: forcedInfo.side,
            ),
          );
          _warn(
            WebDavWarningCode.cascadeForcedTombstone,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
          );
        }
        // Blob dirty/divergente preservato come copia in radice: la
        // cascata non deve far sparire un blob mai sincronizzato.
        if (local != null &&
            local.dto.deletedAt == null &&
            local.dirty &&
            (base == null || local.dto.sha256 != base.sha256)) {
          if (local.hasLocalBlob) {
            _addAttachmentCopy(
              attachmentId: id,
              side: WebDavSide.local,
              template: local.dto,
              sha256: local.dto.sha256,
              sizeBytes: local.dto.sizeBytes,
              reason: WebDavWarningCode.cascadeForcedTombstone,
              forceRoot: true,
            );
          } else {
            _warn(
              WebDavWarningCode.conflictCopyUnavailable,
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
            );
            attachmentCopies.add(
              WebDavAttachmentConflictCopy(
                attachmentId: id,
                loserSide: WebDavSide.local,
                name: local.dto.name,
                folderId: null,
                kind: local.dto.kind,
                mime: local.dto.mime,
                sha256: local.dto.sha256,
                sizeBytes: local.dto.sizeBytes,
                reason: WebDavWarningCode.cascadeForcedTombstone,
                contentAvailable: false,
              ),
            );
            _attachmentCopyKeys.add('$id\u0000${local.dto.sha256}');
          }
        }
        if (remote != null &&
            remote.dto.deletedAt == null &&
            (base == null || remoteBlobSha != base.sha256)) {
          _addAttachmentCopy(
            attachmentId: id,
            side: remoteBlobSide,
            template: remote.dto,
            sha256: remoteBlobSha,
            sizeBytes: remoteBlobSize,
            reason: WebDavWarningCode.cascadeForcedTombstone,
            forceRoot: true,
          );
        }
        continue;
      }

      if (remote == null) {
        final l = local!;
        if (l.dto.deletedAt == null &&
            base != null &&
            !base.deleted &&
            webDavAttachmentMetadataFingerprint(l.dto) ==
                base.metadataFingerprint) {
          final ts = _max2(l.dto.updatedAt, input.remoteManifest.generatedAt);
          attachmentOutcomes[id] = _AttachmentOutcome(
            _attachmentDto(l.dto, updatedAt: ts, deletedAt: ts),
          )..remoteDrivenDeletion = true;
          _warn(
            WebDavWarningCode.remoteDeletionImpliedByAbsence,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
          );
        } else if (l.dto.deletedAt != null) {
          attachmentOutcomes[id] = _AttachmentOutcome(l.dto);
        } else if (!l.hasLocalBlob) {
          attachmentOutcomes[id] = _AttachmentOutcome(l.dto)
            ..pendingBlob = true
            ..keepBase = true
            ..omitFromManifest = true;
          _warn(
            WebDavWarningCode.attachmentPendingBlob,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
          );
        } else {
          attachmentOutcomes[id] = _AttachmentOutcome(l.dto);
          final knownFile =
              file != null &&
              base != null &&
              l.dto.sha256 == base.sha256 &&
              input.base.files[file.path] != null &&
              !file.fingerprint.differsFrom(input.base.files[file.path]!);
          if (!knownFile) {
            _addAttachmentUpload(
              id,
              l.dto.mime,
              file,
              l.dto.sha256,
              l.dto.sizeBytes,
              file == null
                  ? WebDavUploadReason.restoreMissingRemoteFile
                  : WebDavUploadReason.localAttachment,
            );
          }
        }
        continue;
      }

      if (local == null) {
        final r = remote.dto;
        final finalDto = externalHash != null && r.deletedAt == null
            ? _attachmentDto(r, sha256: externalHash, sizeBytes: remoteBlobSize)
            : r;
        final outcome = _AttachmentOutcome(finalDto);
        attachmentOutcomes[id] = outcome;
        if (r.deletedAt == null && externalHash == null) {
          if (file == null) {
            outcome.blobMissing = true;
            _warn(
              WebDavWarningCode.missingRemoteAttachmentFile,
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
            );
          } else if (!attachmentExternalSuspected.contains(id)) {
            downloads.add(
              WebDavDownload(
                kind: WebDavMergeEntityKind.attachment,
                entityId: id,
                path: file.path,
                expectedSha256: r.sha256,
                reason: WebDavDownloadReason.remoteAttachment,
              ),
            );
          } else {
            outcome.blobMissing = true;
          }
        }
        continue;
      }

      final l = local;
      final r = remote.dto;
      // Divergenza blob separata dai metadati (pin/nome/cartella).
      final lMetaFp = webDavAttachmentMetaFingerprint(l.dto);
      final rMetaFp = webDavAttachmentMetaFingerprint(r);
      final baseMetaFp = (base != null && base.metaFingerprint.isNotEmpty)
          ? base.metaFingerprint
          : null;
      final lFullDiv =
          base == null ||
          webDavAttachmentMetadataFingerprint(l.dto) !=
              base.metadataFingerprint;
      final rFullDiv =
          base == null ||
          webDavAttachmentMetadataFingerprint(r) != base.metadataFingerprint;
      final lMetaDiv =
          base == null ||
          (baseMetaFp != null ? lMetaFp != baseMetaFp : lFullDiv);
      final rMetaDiv =
          base == null ||
          (baseMetaFp != null ? rMetaFp != baseMetaFp : rFullDiv);
      final lBlobDiv = base == null || l.dto.sha256 != base.sha256;
      final rBlobDiv = base == null || remoteBlobSha != base.sha256;
      final lDiv = lMetaDiv || lBlobDiv;
      final rDiv = rMetaDiv || rBlobDiv;

      if (l.dto.deletedAt != null && r.deletedAt != null) {
        attachmentOutcomes[id] = _AttachmentOutcome(
          _attachmentDto(
            l.dto.updatedAt >= r.updatedAt ? l.dto : r,
            updatedAt: _max2(l.dto.updatedAt, r.updatedAt),
            deletedAt: _max2(l.dto.deletedAt!, r.deletedAt!),
          ),
        );
        continue;
      }

      if (l.dto.deletedAt != null || r.deletedAt != null) {
        final tombIsLocal = l.dto.deletedAt != null;
        final activeDiv = tombIsLocal ? rDiv : lDiv;
        final tombDiv = tombIsLocal ? lDiv : rDiv;
        final tombTime = tombIsLocal
            ? (l.dto.deletedAt ?? l.dto.updatedAt)
            : (r.deletedAt ?? r.updatedAt);
        final activeTime = tombIsLocal ? r.updatedAt : l.dto.updatedAt;
        final bool activeWins;
        if (!activeDiv) {
          activeWins = false;
        } else if (!tombDiv) {
          activeWins = true;
        } else {
          activeWins = activeTime > tombTime;
          _warn(
            WebDavWarningCode.deleteVsEdit,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
          );
        }
        if (!activeWins) {
          final outcome = _AttachmentOutcome(
            _attachmentDto(
              tombIsLocal ? r : l.dto,
              updatedAt: _max2(l.dto.updatedAt, r.updatedAt),
              deletedAt: tombTime,
            ),
          )..remoteDrivenDeletion = !tombIsLocal;
          attachmentOutcomes[id] = outcome;
          // Blob attivo perdente divergente: preservato, non scartato.
          final activeBlobDiv = tombIsLocal ? rBlobDiv : lBlobDiv;
          if (activeBlobDiv) {
            final available = _addAttachmentCopy(
              attachmentId: id,
              side: tombIsLocal ? remoteBlobSide : WebDavSide.local,
              template: tombIsLocal ? r : l.dto,
              sha256: tombIsLocal ? remoteBlobSha : l.dto.sha256,
              sizeBytes: tombIsLocal ? remoteBlobSize : l.dto.sizeBytes,
              reason: WebDavWarningCode.deleteVsEdit,
            );
            if (!available && tombIsLocal) {
              outcome
                ..blocked = true
                ..keepBase = true
                ..manifestOverride = remote;
            }
          }
          continue;
        }
        // Attivo risorto: finale dal lato attivo, trasferimenti blob.
        final finalDto = tombIsLocal
            ? _attachmentDto(
                r,
                clearDeleted: true,
                sha256: remoteBlobSha,
                sizeBytes: remoteBlobSize,
              )
            : _attachmentDto(l.dto, clearDeleted: true);
        final outcome = _AttachmentOutcome(finalDto);
        attachmentOutcomes[id] = outcome;
        _attachmentTransfers(
          id,
          l,
          remote,
          finalDto,
          file,
          externalHash,
          blobWinnerIsLocal: !tombIsLocal,
          outcome: outcome,
        );
        continue;
      }

      // Entrambi attivi: blob e metadati si fondono indipendentemente.
      WebDavSide blobWinner;
      var blobConflict = false;
      if (l.dto.sha256 == remoteBlobSha) {
        blobWinner = remoteBlobSide;
      } else if (lBlobDiv && !rBlobDiv) {
        blobWinner = WebDavSide.local;
      } else if (rBlobDiv && !lBlobDiv) {
        blobWinner = remoteBlobSide;
      } else {
        blobConflict = true;
        final remoteTime = externalHash != null
            ? (file?.mtimeMillis ?? r.updatedAt)
            : r.updatedAt;
        if (l.dto.updatedAt != remoteTime) {
          blobWinner = l.dto.updatedAt > remoteTime
              ? WebDavSide.local
              : remoteBlobSide;
        } else {
          blobWinner = l.dto.sha256.compareTo(remoteBlobSha) > 0
              ? WebDavSide.local
              : remoteBlobSide;
        }
      }
      if (blobConflict) {
        _warn(
          WebDavWarningCode.attachmentBlobConflict,
          kind: WebDavMergeEntityKind.attachment,
          entityId: id,
        );
        final available = blobWinner == WebDavSide.local
            ? _addAttachmentCopy(
                attachmentId: id,
                side: remoteBlobSide,
                template: r,
                sha256: remoteBlobSha,
                sizeBytes: remoteBlobSize,
                reason: WebDavWarningCode.attachmentBlobConflict,
              )
            : _addAttachmentCopy(
                attachmentId: id,
                side: WebDavSide.local,
                template: l.dto,
                sha256: l.dto.sha256,
                sizeBytes: l.dto.sizeBytes,
                reason: WebDavWarningCode.attachmentBlobConflict,
              );
        if (!available && blobWinner == WebDavSide.local) {
          // Copia impossibile = blocco: manifest invariato, niente
          // sovrascrittura del blob perdente non preservato.
          attachmentOutcomes[id] = _AttachmentOutcome(l.dto)
            ..blocked = true
            ..keepBase = true
            ..manifestOverride = remote;
          continue;
        }
      }

      AttachmentChangeDto metaWinner;
      if (lMetaFp == rMetaFp) {
        metaWinner = l.dto.updatedAt >= r.updatedAt ? l.dto : r;
      } else if (lMetaDiv && !rMetaDiv) {
        metaWinner = l.dto;
      } else if (rMetaDiv && !lMetaDiv) {
        metaWinner = r;
      } else {
        metaWinner = l.dto.updatedAt != r.updatedAt
            ? (l.dto.updatedAt > r.updatedAt ? l.dto : r)
            : (lMetaFp.compareTo(rMetaFp) > 0 ? l.dto : r);
        _warn(
          WebDavWarningCode.metadataConflict,
          kind: WebDavMergeEntityKind.attachment,
          entityId: id,
        );
      }

      final blobTemplate = blobWinner == WebDavSide.local ? l.dto : r;
      final finalDto = _attachmentDto(
        metaWinner,
        kind: blobTemplate.kind,
        mime: blobTemplate.mime,
        sizeBytes: blobWinner == WebDavSide.local
            ? l.dto.sizeBytes
            : remoteBlobSize,
        sha256: blobWinner == WebDavSide.local ? l.dto.sha256 : remoteBlobSha,
        updatedAt: _max2(l.dto.updatedAt, r.updatedAt),
        clearDeleted: true,
      );
      final outcome = _AttachmentOutcome(finalDto);
      attachmentOutcomes[id] = outcome;
      _attachmentTransfers(
        id,
        l,
        remote,
        finalDto,
        file,
        externalHash,
        blobWinnerIsLocal: blobWinner == WebDavSide.local,
        outcome: outcome,
      );
    }
  }

  void _attachmentTransfers(
    String id,
    WebDavLocalAttachment l,
    WebDavRemoteAttachment remote,
    AttachmentChangeDto finalDto,
    WebDavRemoteFile? file,
    String? externalHash, {
    required bool blobWinnerIsLocal,
    required _AttachmentOutcome outcome,
  }) {
    final localBlobOk = l.hasLocalBlob && l.dto.sha256 == finalDto.sha256;
    if (blobWinnerIsLocal &&
        finalDto.sha256 != remote.dto.sha256 &&
        !localBlobOk) {
      outcome
        ..pendingBlob = true
        ..keepBase = true
        ..manifestOverride = remote;
      _warn(
        WebDavWarningCode.attachmentPendingBlob,
        kind: WebDavMergeEntityKind.attachment,
        entityId: id,
      );
      return;
    }
    if (localBlobOk) {
      if (file == null ||
          finalDto.sha256 != remote.dto.sha256 ||
          externalHash != null) {
        _addAttachmentUpload(
          id,
          finalDto.mime,
          file,
          finalDto.sha256,
          finalDto.sizeBytes,
          file == null
              ? WebDavUploadReason.restoreMissingRemoteFile
              : WebDavUploadReason.localAttachment,
        );
      }
    } else if (externalHash != null && finalDto.sha256 == externalHash) {
      // Byte già in cache dal pre-pass di verifica.
      outcome.blobMissing = false;
    } else if (file != null &&
        finalDto.sha256 == remote.dto.sha256 &&
        !attachmentExternalSuspected.contains(id)) {
      downloads.add(
        WebDavDownload(
          kind: WebDavMergeEntityKind.attachment,
          entityId: id,
          path: file.path,
          expectedSha256: finalDto.sha256,
          reason: WebDavDownloadReason.remoteAttachment,
        ),
      );
    } else {
      outcome.blobMissing = true;
      if (file == null) {
        _warn(
          WebDavWarningCode.missingRemoteAttachmentFile,
          kind: WebDavMergeEntityKind.attachment,
          entityId: id,
        );
      }
    }
  }

  // --- Salvataggio in radice ----------------------------------------------

  /// Timestamp rescue monotono: mai sotto l'orologio locale né sotto il
  /// massimo timestamp remoto visto +1 (guardia skew §7), così il
  /// salvataggio in radice vince LWW su ogni dispositivo.
  int _rescueTimestamp(int dtoUpdatedAt) =>
      _max3(input.nowMillis, dtoUpdatedAt, maxRemoteTimestampSeen + 1);

  Set<String> get _activeFolderIds => {
    for (final e in folderOutcomes.entries)
      if (e.value.dto.deletedAt == null) e.key,
  };

  void _rescueFolders() {
    // Genitori tombstone/inesistenti -> radice. Set calcolato una volta:
    // ricalcolarlo nel loop renderebbe il rescue O(n^2).
    final activeAtStart = _activeFolderIds;
    for (final outcome in folderOutcomes.values) {
      final parent = outcome.dto.parentId;
      if (outcome.dto.deletedAt != null || parent == null) continue;
      if (!activeAtStart.contains(parent)) {
        final reason = folderOutcomes.containsKey(parent)
            ? WebDavRescueReason.folderTombstone
            : WebDavRescueReason.danglingFolder;
        outcome.dto = _folderDto(
          outcome.dto,
          clearParent: true,
          updatedAt: _rescueTimestamp(outcome.dto.updatedAt),
        );
        rescued.add(
          WebDavRescuedToRoot(
            kind: WebDavMergeEntityKind.folder,
            entityId: outcome.dto.id,
            fromFolderId: parent,
            reason: reason,
          ),
        );
        _warn(
          WebDavWarningCode.rescuedToRoot,
          kind: WebDavMergeEntityKind.folder,
          entityId: outcome.dto.id,
        );
      }
    }
    // Cicli: eliminazione topologica O(n) sul grafo funzionale dei parent;
    // i nodi rimasti sono in cicli, si spezza il più piccolo id per ciclo.
    final parentOf = <String, String>{
      for (final e in folderOutcomes.entries)
        if (e.value.dto.deletedAt == null && e.value.dto.parentId != null)
          e.key: e.value.dto.parentId!,
    };
    final indegree = <String, int>{for (final id in parentOf.keys) id: 0};
    for (final parent in parentOf.values) {
      if (indegree.containsKey(parent)) {
        indegree[parent] = indegree[parent]! + 1;
      }
    }
    final queue = <String>[
      for (final e in indegree.entries)
        if (e.value == 0) e.key,
    ];
    final removed = <String>{};
    for (var i = 0; i < queue.length; i++) {
      final id = queue[i];
      if (!removed.add(id)) continue;
      final parent = parentOf[id];
      if (parent != null && indegree.containsKey(parent)) {
        indegree[parent] = indegree[parent]! - 1;
        if (indegree[parent] == 0) queue.add(parent);
      }
    }
    final inCycle = parentOf.keys.where((id) => !removed.contains(id)).toSet();
    while (inCycle.isNotEmpty) {
      // Percorri un ciclo e spezzalo all'id minore (deterministico).
      var current = inCycle.first;
      final cycle = <String>[];
      final cycleSet = <String>{};
      while (inCycle.contains(current) && cycleSet.add(current)) {
        cycle.add(current);
        current = parentOf[current]!;
      }
      cycle.sort();
      final breakId = cycle.first;
      final outcome = folderOutcomes[breakId]!;
      final from = outcome.dto.parentId!;
      outcome.dto = _folderDto(
        outcome.dto,
        clearParent: true,
        updatedAt: _rescueTimestamp(outcome.dto.updatedAt),
      );
      rescued.add(
        WebDavRescuedToRoot(
          kind: WebDavMergeEntityKind.folder,
          entityId: breakId,
          fromFolderId: from,
          reason: WebDavRescueReason.folderCycle,
        ),
      );
      _warn(
        WebDavWarningCode.rescuedToRoot,
        kind: WebDavMergeEntityKind.folder,
        entityId: breakId,
      );
      // Rimuovi tutto il ciclo: gli altri nodi ora puntano (transitivamente)
      // alla radice spezzata.
      inCycle.removeAll(cycle);
    }
  }

  void _rescueChildren() {
    final active = _activeFolderIds;
    for (final outcome in noteOutcomes.values) {
      final folderId = outcome.dto.folderId;
      if (outcome.dto.deletedAt != null || folderId == null) continue;
      if (!active.contains(folderId)) {
        final reason = folderOutcomes.containsKey(folderId)
            ? WebDavRescueReason.folderTombstone
            : WebDavRescueReason.danglingFolder;
        outcome.dto = _noteDto(
          outcome.dto,
          clearFolder: true,
          updatedAt: _rescueTimestamp(outcome.dto.updatedAt),
        );
        final override = outcome.manifestOverride;
        if (override != null && override.dto.folderId == folderId) {
          outcome.manifestOverride = WebDavRemoteNote(
            dto: _noteDto(override.dto, clearFolder: true),
            contentUpdatedAt: override.contentUpdatedAt,
            sha256: override.sha256,
            sizeBytes: override.sizeBytes,
          );
        }
        rescued.add(
          WebDavRescuedToRoot(
            kind: WebDavMergeEntityKind.note,
            entityId: outcome.dto.id,
            fromFolderId: folderId,
            reason: reason,
          ),
        );
        _warn(
          WebDavWarningCode.rescuedToRoot,
          kind: WebDavMergeEntityKind.note,
          entityId: outcome.dto.id,
        );
      }
    }
    for (final outcome in attachmentOutcomes.values) {
      final folderId = outcome.dto.folderId;
      if (outcome.dto.deletedAt != null || folderId == null) continue;
      if (!active.contains(folderId)) {
        final reason = folderOutcomes.containsKey(folderId)
            ? WebDavRescueReason.folderTombstone
            : WebDavRescueReason.danglingFolder;
        outcome.dto = _attachmentDto(
          outcome.dto,
          clearFolder: true,
          updatedAt: _rescueTimestamp(outcome.dto.updatedAt),
        );
        final override = outcome.manifestOverride;
        if (override != null && override.dto.folderId == folderId) {
          outcome.manifestOverride = WebDavRemoteAttachment(
            dto: _attachmentDto(override.dto, clearFolder: true),
          );
        }
        rescued.add(
          WebDavRescuedToRoot(
            kind: WebDavMergeEntityKind.attachment,
            entityId: outcome.dto.id,
            fromFolderId: folderId,
            reason: reason,
          ),
        );
        _warn(
          WebDavWarningCode.rescuedToRoot,
          kind: WebDavMergeEntityKind.attachment,
          entityId: outcome.dto.id,
        );
      }
    }
    for (final copy in copies) {
      if (copy.folderId != null && !active.contains(copy.folderId)) {
        copy.folderId = null;
      }
    }
  }

  // --- Sanitizzazione manifest risultante -----------------------------------
  //
  // Il manifest risultante deve superare il validatore reale
  // (webdav_manifest.dart): riferimenti dangling azzerati anche sui
  // tombstone, cicli parent spezzati anche tra tombstone,
  // deletedAt >= createdAt, testo senza controlli/bidi, kind/mime
  // coerenti. Id/hash restano responsabilità di input validati (UUID e
  // sha256 veri): il planner non inventa identità.

  static String _sanitizeText(String value, int maxRunes) {
    final out = StringBuffer();
    var count = 0;
    for (final rune in value.runes) {
      if (count >= maxRunes) break;
      if ((rune < 0x20 && rune != 0x09 && rune != 0x0a) ||
          rune == 0x7f ||
          (rune >= 0x202a && rune <= 0x202e) ||
          (rune >= 0x2066 && rune <= 0x2069) ||
          rune == 0x200e ||
          rune == 0x200f ||
          rune == 0xfeff) {
        continue;
      }
      out.writeCharCode(rune);
      count++;
    }
    return out.toString();
  }

  void _sanitizeOutcomes() {
    for (final o in folderOutcomes.values) {
      var dto = o.dto;
      final name = _sanitizeText(dto.name, 1000);
      if (name != dto.name) {
        dto = FolderChangeDto(
          id: dto.id,
          name: name,
          parentId: dto.parentId,
          updatedAt: dto.updatedAt < 0 ? 0 : dto.updatedAt,
          deletedAt: dto.deletedAt != null && dto.deletedAt! < 0
              ? 0
              : dto.deletedAt,
        );
        _warn(
          WebDavWarningCode.sanitizedForManifest,
          kind: WebDavMergeEntityKind.folder,
          entityId: dto.id,
        );
      }
      if (dto.parentId != null &&
          (dto.parentId == dto.id ||
              !folderOutcomes.containsKey(dto.parentId))) {
        dto = _folderDto(dto, clearParent: true);
        _warn(
          WebDavWarningCode.sanitizedForManifest,
          kind: WebDavMergeEntityKind.folder,
          entityId: dto.id,
        );
      }
      o.dto = dto;
      if (dto.deletedAt == null &&
          (input.base.folders[dto.id]?.deleted ?? false)) {
        _warn(
          WebDavWarningCode.resurrectedFromTombstone,
          kind: WebDavMergeEntityKind.folder,
          entityId: dto.id,
        );
      }
    }
    // Cicli parent residui (tombstone inclusi): il validatore li rifiuta
    // tutti. Eliminazione topologica O(n), spezza l'id minore per ciclo.
    final parentOf = <String, String>{
      for (final e in folderOutcomes.entries)
        if (e.value.dto.parentId != null) e.key: e.value.dto.parentId!,
    };
    final indegree = <String, int>{for (final id in parentOf.keys) id: 0};
    for (final parent in parentOf.values) {
      if (indegree.containsKey(parent)) {
        indegree[parent] = indegree[parent]! + 1;
      }
    }
    final queue = <String>[
      for (final e in indegree.entries)
        if (e.value == 0) e.key,
    ];
    final removed = <String>{};
    for (var i = 0; i < queue.length; i++) {
      if (!removed.add(queue[i])) continue;
      final parent = parentOf[queue[i]];
      if (parent != null && indegree.containsKey(parent)) {
        indegree[parent] = indegree[parent]! - 1;
        if (indegree[parent] == 0) queue.add(parent);
      }
    }
    final inCycle = parentOf.keys.where((id) => !removed.contains(id)).toSet();
    while (inCycle.isNotEmpty) {
      var current = inCycle.first;
      final cycle = <String>[];
      final cycleSet = <String>{};
      while (inCycle.contains(current) && cycleSet.add(current)) {
        cycle.add(current);
        current = parentOf[current]!;
      }
      cycle.sort();
      final breakId = cycle.first;
      final outcome = folderOutcomes[breakId]!;
      outcome.dto = _folderDto(outcome.dto, clearParent: true);
      _warn(
        WebDavWarningCode.sanitizedForManifest,
        kind: WebDavMergeEntityKind.folder,
        entityId: breakId,
      );
      inCycle.removeAll(cycle);
    }

    for (final o in noteOutcomes.values) {
      var dto = o.dto;
      final title = _sanitizeText(dto.title, 10000);
      final order = dto.orderIndex < 0
          ? 0
          : (dto.orderIndex > 0x7fffffff ? 0x7fffffff : dto.orderIndex);
      var deletedAt = dto.deletedAt;
      if (deletedAt != null && deletedAt < dto.createdAt) {
        deletedAt = dto.createdAt;
      }
      final clearFolder =
          dto.folderId != null && !folderOutcomes.containsKey(dto.folderId);
      if (title != dto.title ||
          order != dto.orderIndex ||
          deletedAt != dto.deletedAt ||
          clearFolder ||
          dto.updatedAt < 0 ||
          dto.createdAt < 0) {
        dto = NoteChangeDto(
          id: dto.id,
          title: title,
          content: dto.content,
          folderId: clearFolder ? null : dto.folderId,
          isFavorite: dto.isFavorite,
          isPinned: dto.isPinned,
          orderIndex: order,
          createdAt: dto.createdAt < 0 ? 0 : dto.createdAt,
          updatedAt: _max2(
            dto.updatedAt < 0 ? 0 : dto.updatedAt,
            deletedAt ?? 0,
          ),
          deletedAt: deletedAt,
        );
        _warn(
          WebDavWarningCode.sanitizedForManifest,
          kind: WebDavMergeEntityKind.note,
          entityId: dto.id,
        );
      }
      o.dto = dto;
      if (o.contentUpdatedAt < 0) o.contentUpdatedAt = 0;
      if (o.sizeBytes < 0) o.sizeBytes = 0;
      final override = o.manifestOverride;
      if (override != null &&
          override.dto.folderId != null &&
          !folderOutcomes.containsKey(override.dto.folderId)) {
        o.manifestOverride = WebDavRemoteNote(
          dto: _noteDto(override.dto, clearFolder: true),
          contentUpdatedAt: override.contentUpdatedAt,
          sha256: override.sha256,
          sizeBytes: override.sizeBytes,
        );
      }
      if (dto.deletedAt == null &&
          (input.base.notes[dto.id]?.deleted ?? false)) {
        _warn(
          WebDavWarningCode.resurrectedFromTombstone,
          kind: WebDavMergeEntityKind.note,
          entityId: dto.id,
        );
      }
    }

    for (final o in attachmentOutcomes.values) {
      var dto = o.dto;
      final name = _sanitizeText(
        dto.name,
        512,
      ).replaceAll('/', '-').replaceAll(r'\', '-');
      var kind = dto.kind;
      var mime = dto.mime;
      final ext = _extensionForMime(mime);
      if (ext != null) {
        kind = mime == 'application/pdf' ? 'pdf' : 'image';
      } else if (dto.deletedAt != null) {
        kind = 'pdf';
        mime = 'application/pdf';
      }
      var deletedAt = dto.deletedAt;
      if (deletedAt != null && deletedAt < dto.createdAt) {
        deletedAt = dto.createdAt;
      }
      final clearFolder =
          dto.folderId != null && !folderOutcomes.containsKey(dto.folderId);
      if (name != dto.name ||
          kind != dto.kind ||
          mime != dto.mime ||
          deletedAt != dto.deletedAt ||
          clearFolder ||
          dto.updatedAt < 0 ||
          dto.createdAt < 0 ||
          dto.sizeBytes < 0) {
        dto = AttachmentChangeDto(
          id: dto.id,
          name: name,
          folderId: clearFolder ? null : dto.folderId,
          kind: kind,
          mime: mime,
          sizeBytes: dto.sizeBytes < 0 ? 0 : dto.sizeBytes,
          sha256: dto.sha256,
          isFavorite: dto.isFavorite,
          isPinned: dto.isPinned,
          createdAt: dto.createdAt < 0 ? 0 : dto.createdAt,
          updatedAt: _max2(
            dto.updatedAt < 0 ? 0 : dto.updatedAt,
            deletedAt ?? 0,
          ),
          deletedAt: deletedAt,
        );
        _warn(
          WebDavWarningCode.sanitizedForManifest,
          kind: WebDavMergeEntityKind.attachment,
          entityId: dto.id,
        );
      }
      o.dto = dto;
      // Attivo non rappresentabile nel manifest (mime fuori allowlist o
      // size 0): pending fuori manifest / voce precedente conservata,
      // mai un manifest che il validatore rifiuta.
      if (dto.deletedAt == null &&
          (_extensionForMime(dto.mime) == null || dto.sizeBytes == 0) &&
          !o.pendingBlob &&
          !o.blocked) {
        o
          ..pendingBlob = true
          ..keepBase = true;
        if (o.manifestOverride == null) {
          final remote = remoteAttachments[dto.id];
          if (remote != null) {
            o.manifestOverride = remote;
          } else {
            o.omitFromManifest = true;
          }
        }
        _warn(
          WebDavWarningCode.attachmentPendingBlob,
          kind: WebDavMergeEntityKind.attachment,
          entityId: dto.id,
        );
      }
      final override = o.manifestOverride;
      if (override != null &&
          override.dto.folderId != null &&
          !folderOutcomes.containsKey(override.dto.folderId)) {
        o.manifestOverride = WebDavRemoteAttachment(
          dto: _attachmentDto(override.dto, clearFolder: true),
        );
      }
      if (dto.deletedAt == null &&
          (input.base.attachments[dto.id]?.deleted ?? false)) {
        _warn(
          WebDavWarningCode.resurrectedFromTombstone,
          kind: WebDavMergeEntityKind.attachment,
          entityId: dto.id,
        );
      }
    }
  }

  // --- Ordering -------------------------------------------------------------

  WebDavOrderingDecision _mergeOrdering() {
    if (!input.syncOrdering) {
      return const WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.disabled,
      );
    }
    final local = input.localOrdering;
    final remote = input.remoteManifest.ordering;
    final base = input.base.ordering;
    if (local == null && remote == null) {
      return const WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.none,
      );
    }
    if (remote == null) {
      // Primo upload del blob: versione incrementata da chi scrive (§5).
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.uploadLocal,
        snapshot: WebDavOrderingSnapshot(
          version: _max2(local!.version, base?.version ?? 0) + 1,
          updatedAt: _max2(local.updatedAt, input.nowMillis),
          deviceId: local.deviceId,
          data: local.data,
          dataHash: local.dataHash,
        ),
      );
    }
    if (local == null) {
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.applyRemote,
        snapshot: remote,
      );
    }
    if (local.dataHash == remote.dataHash) {
      return const WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.none,
      );
    }
    final localDiv = base == null || local.dataHash != base.dataHash;
    final remoteDiv = base == null || remote.dataHash != base.dataHash;
    if (localDiv && !remoteDiv) {
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.uploadLocal,
        snapshot: WebDavOrderingSnapshot(
          version: _max3(local.version, remote.version, base.version) + 1,
          updatedAt: _max2(local.updatedAt, input.nowMillis),
          deviceId: local.deviceId,
          data: local.data,
          dataHash: local.dataHash,
        ),
      );
    }
    if (remoteDiv && !localDiv) {
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.applyRemote,
        snapshot: remote,
      );
    }
    // Entrambi divergenti: versione maggiore, poi updatedAt, poi
    // deviceId, poi dataHash (deterministico anche a parita totale).
    _warn(WebDavWarningCode.orderingConflict);
    final localWins = local.version != remote.version
        ? local.version > remote.version
        : (local.updatedAt != remote.updatedAt
              ? local.updatedAt > remote.updatedAt
              : (local.deviceId != remote.deviceId
                    ? local.deviceId.compareTo(remote.deviceId) > 0
                    : local.dataHash.compareTo(remote.dataHash) > 0));
    if (localWins) {
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.uploadLocal,
        snapshot: WebDavOrderingSnapshot(
          version: _max2(local.version, remote.version) + 1,
          updatedAt: _max2(local.updatedAt, input.nowMillis),
          deviceId: local.deviceId,
          data: local.data,
          dataHash: local.dataHash,
        ),
      );
    }
    return WebDavOrderingDecision(
      kind: WebDavOrderingDecisionKind.applyRemote,
      snapshot: remote,
    );
  }

  // --- Assemblaggio ---------------------------------------------------------

  WebDavMergePlan _assemble(WebDavOrderingDecision ordering) {
    // Manifest risultante. descendant_ids filtrati come il validatore
    // reale: solo entita presenti nel manifest, mai la cartella stessa,
    // mai duplicati tra liste (priorita cartelle > note > allegati).
    final presentIds = <String>{
      ...folderOutcomes.keys,
      ...noteOutcomes.keys,
      for (final o in attachmentOutcomes.values)
        if (!o.omitFromManifest) o.dto.id,
    };
    List<String> filteredDescendants(
      _FolderOutcome o,
      Set<String> ids,
      Set<String> seen,
    ) {
      if (o.dto.deletedAt == null) return const [];
      final out = <String>[
        for (final id in ids)
          if (id != o.dto.id && presentIds.contains(id) && seen.add(id)) id,
      ]..sort();
      return out;
    }

    final resultFolders = <WebDavRemoteFolder>[
      for (final o in folderOutcomes.values)
        () {
          final seen = <String>{};
          return WebDavRemoteFolder(
            dto: o.dto,
            descendantFolderIds: filteredDescendants(o, o.descFolders, seen),
            descendantNoteIds: filteredDescendants(o, o.descNotes, seen),
            descendantAttachmentIds: filteredDescendants(
              o,
              o.descAttachments,
              seen,
            ),
            descendantIds: filteredDescendants(o, o.descUnclassified, seen),
          );
        }(),
    ]..sort((a, b) => a.dto.id.compareTo(b.dto.id));
    final resultNotes = <WebDavRemoteNote>[
      for (final o in noteOutcomes.values)
        o.manifestOverride ??
            WebDavRemoteNote(
              dto: _noteDto(o.dto, content: ''),
              contentUpdatedAt: o.contentUpdatedAt,
              sha256: o.hash,
              sizeBytes: o.sizeBytes,
            ),
    ]..sort((a, b) => a.dto.id.compareTo(b.dto.id));
    final resultAttachments = <WebDavRemoteAttachment>[
      for (final o in attachmentOutcomes.values)
        if (!o.omitFromManifest)
          o.manifestOverride ?? WebDavRemoteAttachment(dto: o.dto),
    ]..sort((a, b) => a.dto.id.compareTo(b.dto.id));
    final resultOrdering = switch (ordering.kind) {
      WebDavOrderingDecisionKind.uploadLocal => ordering.snapshot,
      WebDavOrderingDecisionKind.applyRemote => ordering.snapshot,
      WebDavOrderingDecisionKind.none =>
        input.remoteManifest.ordering ?? input.localOrdering,
      WebDavOrderingDecisionKind.disabled => input.remoteManifest.ordering,
    };

    final manifestWriteNeeded = _manifestDiffers(
      resultFolders,
      resultNotes,
      resultAttachments,
      resultOrdering,
    );
    final resultingManifest = WebDavManifestSnapshot(
      generation: manifestWriteNeeded
          ? input.remoteManifest.generation + 1
          : input.remoteManifest.generation,
      generatedAt: manifestWriteNeeded
          ? input.nowMillis
          : input.remoteManifest.generatedAt,
      folders: resultFolders,
      notes: resultNotes,
      attachments: resultAttachments,
      ordering: resultOrdering,
    );

    // Apply locali: solo righe che cambiano rispetto al locale.
    final applyFolders = <FolderChangeDto>[];
    for (final o in folderOutcomes.values) {
      final local = localFolders[o.dto.id];
      if (local == null) {
        if (o.dto.deletedAt == null) applyFolders.add(o.dto);
      } else if (webDavFolderMetadataFingerprint(o.dto) !=
              webDavFolderMetadataFingerprint(local.dto) ||
          o.dto.updatedAt != local.dto.updatedAt) {
        applyFolders.add(o.dto);
      }
    }
    final applyNotes = <WebDavNoteApply>[];
    for (final o in noteOutcomes.values) {
      if (o.blocked) continue;
      final local = localNotes[o.dto.id];
      if (local == null) {
        if (o.dto.deletedAt == null && o.source != WebDavContentSource.none) {
          applyNotes.add(
            WebDavNoteApply(
              dto: o.dto,
              contentSource: o.source,
              contentHash: o.hash,
              contentUpdatedAt: o.contentUpdatedAt,
            ),
          );
        }
      } else if (webDavNoteMetadataFingerprint(o.dto) !=
              webDavNoteMetadataFingerprint(local.dto) ||
          o.hash != local.contentHash ||
          o.contentUpdatedAt != local.contentUpdatedAt ||
          o.dto.updatedAt != local.dto.updatedAt) {
        applyNotes.add(
          WebDavNoteApply(
            dto: o.dto,
            contentSource: o.source,
            contentHash: o.hash,
            contentUpdatedAt: o.contentUpdatedAt,
          ),
        );
      }
    }
    final applyAttachments = <WebDavAttachmentApply>[];
    for (final o in attachmentOutcomes.values) {
      if (o.pendingBlob || o.blocked) continue;
      final local = localAttachments[o.dto.id];
      if (local == null) {
        if (o.dto.deletedAt == null) {
          applyAttachments.add(
            WebDavAttachmentApply(dto: o.dto, blobMissing: o.blobMissing),
          );
        }
      } else if (webDavAttachmentMetadataFingerprint(o.dto) !=
              webDavAttachmentMetadataFingerprint(local.dto) ||
          o.dto.updatedAt != local.dto.updatedAt) {
        applyAttachments.add(
          WebDavAttachmentApply(dto: o.dto, blobMissing: o.blobMissing),
        );
      }
    }

    // Cancellazioni file post-manifest + orfani + temporanei.
    final postDeletions = <WebDavFileDeletion>[];
    final tempDeletions = <WebDavFileDeletion>[];
    final orphans = <WebDavOrphanFile>[];
    final referencedPaths = <String>{'manifest.json', 'manifest.prev.json'};
    final uploadPaths = <String>{
      for (final u in uploads)
        if (u.path != null) u.path!,
    };

    for (final o in noteOutcomes.values) {
      final path = webDavNoteRemotePath(o.dto.id);
      final file = noteFiles[o.dto.id];
      if (o.dto.deletedAt != null) {
        if (file != null) {
          // Size incoerente col tombstone: potrebbe essere un edit esterno
          // successivo alla cancellazione. Non cancellare alla cieca:
          // segnala e lascia i byte sul server (cestino/versioning §4).
          if (tombExternalPaths.contains(path) ||
              (file.sizeBytes != null &&
                  o.sizeBytes > 0 &&
                  file.sizeBytes != o.sizeBytes)) {
            orphans.add(
              WebDavOrphanFile(
                path: path,
                sizeBytes: file.sizeBytes,
                mtimeMillis: file.mtimeMillis,
                known: true,
              ),
            );
            if (!tombExternalPaths.contains(path)) {
              _warn(
                WebDavWarningCode.externalNoteModifiedSuspected,
                kind: WebDavMergeEntityKind.note,
                entityId: o.dto.id,
                path: path,
              );
            }
          } else {
            postDeletions.add(
              WebDavFileDeletion(
                path: path,
                kind: WebDavMergeEntityKind.note,
                entityId: o.dto.id,
                reason: WebDavFileDeletionReason.tombstone,
              ),
            );
          }
          referencedPaths.add(path);
        }
      } else {
        // Anche bloccata: il file (se ricompare) è referenziato dal
        // manifest, mai orfano cancellabile.
        referencedPaths.add(path);
      }
    }
    for (final o in attachmentOutcomes.values) {
      final primary = _primaryAttachmentFile(o.dto.id);
      if (o.dto.deletedAt != null) {
        if (primary != null) {
          if (tombExternalPaths.contains(primary.path)) {
            orphans.add(
              WebDavOrphanFile(
                path: primary.path,
                sizeBytes: primary.sizeBytes,
                mtimeMillis: primary.mtimeMillis,
                known: true,
              ),
            );
          } else {
            postDeletions.add(
              WebDavFileDeletion(
                path: primary.path,
                kind: WebDavMergeEntityKind.attachment,
                entityId: o.dto.id,
                reason: WebDavFileDeletionReason.tombstone,
              ),
            );
          }
          referencedPaths.add(primary.path);
        }
      } else if (primary != null) {
        // Anche pending: il blob esistente resta referenziato.
        referencedPaths.add(primary.path);
      }
    }

    final tempPaths = {for (final f in tempFiles) f.path};
    for (final file in fileByPath.values) {
      if (referencedPaths.contains(file.path) ||
          uploadPaths.contains(file.path)) {
        continue;
      }
      if (tempPaths.contains(file.path)) {
        final age = file.mtimeMillis == null
            ? null
            : input.nowMillis - file.mtimeMillis!;
        if (file.isOwnTemp ||
            (age != null &&
                age > input.options.tempGraceMillis &&
                !input.manifestCreatedOrRebuilt)) {
          tempDeletions.add(
            WebDavFileDeletion(
              path: file.path,
              kind: null,
              entityId: null,
              reason: file.isOwnTemp
                  ? WebDavFileDeletionReason.ownTemp
                  : WebDavFileDeletionReason.expiredTemp,
            ),
          );
        } else {
          orphans.add(
            WebDavOrphanFile(
              path: file.path,
              sizeBytes: file.sizeBytes,
              mtimeMillis: file.mtimeMillis,
              known: true,
            ),
          );
        }
        continue;
      }
      final known =
          input.previousManifestPaths.contains(file.path) ||
          input.base.files.containsKey(file.path);
      final age = file.mtimeMillis == null
          ? null
          : input.nowMillis - file.mtimeMillis!;
      if (known &&
          age != null &&
          age >= input.options.knownOrphanGraceMillis &&
          !input.manifestCreatedOrRebuilt) {
        postDeletions.add(
          WebDavFileDeletion(
            path: file.path,
            kind: null,
            entityId: null,
            reason: WebDavFileDeletionReason.knownOrphanGraceExpired,
          ),
        );
      } else {
        orphans.add(
          WebDavOrphanFile(
            path: file.path,
            sizeBytes: file.sizeBytes,
            mtimeMillis: file.mtimeMillis,
            known: known,
          ),
        );
        if (!known) {
          _warn(WebDavWarningCode.orphanFileReported, path: file.path);
        }
      }
    }

    // Guardia cancellazione di massa.
    int cleanActive<T>(
      Map<String, T> locals,
      bool Function(T) isActive,
      bool Function(T) isDirty,
    ) => locals.values.where((e) => isActive(e) && !isDirty(e)).length;
    final cleanNotes = cleanActive(
      localNotes,
      (e) => e.dto.deletedAt == null,
      (e) => e.dirty,
    );
    final cleanFolders = cleanActive(
      localFolders,
      (e) => e.dto.deletedAt == null,
      (e) => e.dirty,
    );
    final cleanAttachments = cleanActive(
      localAttachments,
      (e) => e.dto.deletedAt == null,
      (e) => e.dirty,
    );
    final delNotes = noteOutcomes.values
        .where(
          (o) =>
              o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localNotes[o.dto.id]?.dto.deletedAt == null &&
              !(localNotes[o.dto.id]?.dirty ?? true),
        )
        .length;
    final delFolders = folderOutcomes.values
        .where(
          (o) =>
              o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localFolders[o.dto.id]?.dto.deletedAt == null &&
              !(localFolders[o.dto.id]?.dirty ?? true),
        )
        .length;
    final delAttachments = attachmentOutcomes.values
        .where(
          (o) =>
              o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localAttachments[o.dto.id]?.dto.deletedAt == null &&
              !(localAttachments[o.dto.id]?.dirty ?? true),
        )
        .length;
    bool overFraction(int deletions, int clean) =>
        clean > 0 &&
        ((deletions >= input.options.massDeletionFractionMinCount &&
                deletions > clean * input.options.massDeletionFraction) ||
            (clean >= 3 && deletions == clean));
    final totalDel = delNotes + delFolders + delAttachments;
    final guardTriggered =
        overFraction(delNotes, cleanNotes) ||
        overFraction(delFolders, cleanFolders) ||
        overFraction(delAttachments, cleanAttachments) ||
        totalDel > input.options.massDeletionAbsolute;
    if (guardTriggered) {
      _warn(WebDavWarningCode.massDeletionGuard, value: totalDel);
    }
    final guard = WebDavMassDeletionGuard(
      notesToDelete: delNotes,
      cleanActiveNotes: cleanNotes,
      foldersToDelete: delFolders,
      cleanActiveFolders: cleanFolders,
      attachmentsToDelete: delAttachments,
      cleanActiveAttachments: cleanAttachments,
      triggered: guardTriggered,
    );

    // Stato base successivo + fingerprint file.
    final uploadedNoteIds = {
      for (final u in uploads)
        if (u.kind == WebDavMergeEntityKind.note) u.entityId,
    };
    final uploadedAttachmentIds = {
      for (final u in uploads)
        if (u.kind == WebDavMergeEntityKind.attachment) u.entityId,
    };
    final nextFiles = <String, WebDavRemoteFileFingerprint>{};
    final pendingFingerprints = <String>[];
    for (final o in noteOutcomes.values) {
      if (o.dto.deletedAt != null || o.blocked) {
        // Bloccata: conserva il fingerprint base precedente, se esiste.
        final path = webDavNoteRemotePath(o.dto.id);
        final old = input.base.files[path];
        if (o.blocked && old != null) nextFiles[path] = old;
        continue;
      }
      final path = webDavNoteRemotePath(o.dto.id);
      if (uploadedNoteIds.contains(o.dto.id)) {
        pendingFingerprints.add(path);
      } else {
        final file = noteFiles[o.dto.id];
        if (file != null) nextFiles[path] = file.fingerprint;
      }
    }
    for (final o in attachmentOutcomes.values) {
      if (o.dto.deletedAt != null || o.pendingBlob) continue;
      final primary = _primaryAttachmentFile(o.dto.id);
      if (uploadedAttachmentIds.contains(o.dto.id)) {
        // Path noto solo se sostituisce un file esistente; per un blob
        // nuovo l'integratore conosce la destinazione che ha scelto
        // (vedi uploads) e deve riempire il fingerprint da lì.
        if (primary != null) pendingFingerprints.add(primary.path);
      } else if (primary != null) {
        if (attachmentExternalSuspected.contains(o.dto.id)) {
          final old = input.base.files[primary.path];
          if (old != null) nextFiles[primary.path] = old;
        } else {
          nextFiles[primary.path] = primary.fingerprint;
        }
      }
    }

    final nextBase = WebDavBaseState(
      folders: {
        for (final f in resultFolders)
          f.dto.id: WebDavBaseFolder(
            metadataFingerprint: webDavFolderMetadataFingerprint(f.dto),
            updatedAt: f.dto.updatedAt,
            deleted: f.dto.deletedAt != null,
          ),
      },
      notes: {
        for (final n in resultNotes)
          if (!(noteOutcomes[n.dto.id]?.keepBase ?? false))
            n.dto.id: WebDavBaseNote(
              contentHash: n.sha256,
              contentUpdatedAt: n.contentUpdatedAt,
              metadataFingerprint: webDavNoteMetadataFingerprint(n.dto),
              metadataUpdatedAt: n.dto.updatedAt,
              deleted: n.dto.deletedAt != null,
            )
          else if (input.base.notes.containsKey(n.dto.id))
            n.dto.id: input.base.notes[n.dto.id]!,
      },
      attachments: {
        for (final a in resultAttachments)
          if (!(attachmentOutcomes[a.dto.id]?.keepBase ?? false))
            a.dto.id: WebDavBaseAttachment(
              metadataFingerprint: webDavAttachmentMetadataFingerprint(a.dto),
              metaFingerprint: webDavAttachmentMetaFingerprint(a.dto),
              updatedAt: a.dto.updatedAt,
              deleted: a.dto.deletedAt != null,
              sha256: a.dto.sha256,
            )
          else if (input.base.attachments.containsKey(a.dto.id))
            a.dto.id: input.base.attachments[a.dto.id]!,
        // Pending fuori manifest: conserva la base precedente.
        for (final o in attachmentOutcomes.values)
          if (o.omitFromManifest &&
              input.base.attachments.containsKey(o.dto.id))
            o.dto.id: input.base.attachments[o.dto.id]!,
      },
      ordering: input.syncOrdering ? resultOrdering : input.base.ordering,
      files: nextFiles,
    );

    // markClean / purge.
    final markClean = WebDavEntityIds(
      folderIds: [
        for (final e in localFolders.entries)
          if (e.value.dirty && folderOutcomes.containsKey(e.key)) e.key,
      ]..sort(),
      noteIds: [
        for (final e in localNotes.entries)
          if (e.value.dirty &&
              noteOutcomes.containsKey(e.key) &&
              !noteOutcomes[e.key]!.blocked)
            e.key,
      ]..sort(),
      attachmentIds: [
        for (final e in localAttachments.entries)
          if (e.value.dirty &&
              attachmentOutcomes.containsKey(e.key) &&
              !attachmentOutcomes[e.key]!.pendingBlob &&
              !attachmentOutcomes[e.key]!.blocked)
            e.key,
      ]..sort(),
    );
    final purge = WebDavEntityIds(
      folderIds: [
        for (final e in localFolders.entries)
          if (e.value.dto.deletedAt != null &&
              folderOutcomes[e.key]?.dto.deletedAt != null)
            e.key,
      ]..sort(),
      noteIds: [
        for (final e in localNotes.entries)
          if (e.value.dto.deletedAt != null &&
              noteOutcomes[e.key]?.dto.deletedAt != null &&
              !noteOutcomes[e.key]!.blocked)
            e.key,
      ]..sort(),
      attachmentIds: [
        for (final e in localAttachments.entries)
          if (e.value.dto.deletedAt != null &&
              attachmentOutcomes[e.key]?.dto.deletedAt != null &&
              !attachmentOutcomes[e.key]!.blocked)
            e.key,
      ]..sort(),
    );

    // Dedupe + ordinamento deterministico di tutte le liste.
    final dedupDownloads = <String, WebDavDownload>{};
    for (final d in downloads) {
      final key = '${d.kind.name}:${d.entityId}:${d.path}';
      final existing = dedupDownloads[key];
      if (existing == null ||
          d.reason == WebDavDownloadReason.externalVerification) {
        dedupDownloads[key] = d;
      }
    }
    final dedupUploads = <String, WebDavUpload>{};
    for (final u in uploads) {
      dedupUploads.putIfAbsent('${u.kind.name}:${u.entityId}', () => u);
    }

    int byKindId(
      WebDavMergeEntityKind ka,
      String ia,
      WebDavMergeEntityKind kb,
      String ib,
    ) {
      final c = ka.index.compareTo(kb.index);
      return c != 0 ? c : ia.compareTo(ib);
    }

    final sortedDownloads = dedupDownloads.values.toList()
      ..sort((a, b) => byKindId(a.kind, a.entityId, b.kind, b.entityId));
    final sortedUploads = dedupUploads.values.toList()
      ..sort((a, b) => byKindId(a.kind, a.entityId, b.kind, b.entityId));
    applyFolders.sort((a, b) => a.id.compareTo(b.id));
    applyNotes.sort((a, b) => a.dto.id.compareTo(b.dto.id));
    applyAttachments.sort((a, b) => a.dto.id.compareTo(b.dto.id));
    final sortedCopies =
        [
          for (final c in copies)
            WebDavConflictCopy(
              noteId: c.noteId,
              loserSide: c.loserSide,
              title: c.title,
              folderId: c.folderId,
              contentHash: c.contentHash,
              contentUpdatedAt: c.contentUpdatedAt,
              reason: c.reason,
              contentAvailable: c.contentAvailable,
            ),
        ]..sort((a, b) {
          final c = a.noteId.compareTo(b.noteId);
          return c != 0 ? c : a.contentHash.compareTo(b.contentHash);
        });
    attachmentCopies.sort((a, b) {
      final c = a.attachmentId.compareTo(b.attachmentId);
      return c != 0 ? c : a.sha256.compareTo(b.sha256);
    });
    forced.sort((a, b) => byKindId(a.kind, a.entityId, b.kind, b.entityId));
    rescued.sort((a, b) => byKindId(a.kind, a.entityId, b.kind, b.entityId));
    postDeletions.sort((a, b) => a.path.compareTo(b.path));
    tempDeletions.sort((a, b) => a.path.compareTo(b.path));
    orphans.sort((a, b) => a.path.compareTo(b.path));
    warnings.sort((a, b) {
      var c = a.code.index.compareTo(b.code.index);
      if (c != 0) return c;
      c = (a.entityId ?? '').compareTo(b.entityId ?? '');
      if (c != 0) return c;
      return (a.path ?? '').compareTo(b.path ?? '');
    });
    pendingFingerprints.sort();

    return WebDavMergePlan(
      downloads: sortedDownloads,
      uploads: sortedUploads,
      applyFolders: applyFolders,
      applyNotes: applyNotes,
      applyAttachments: applyAttachments,
      conflictCopies: sortedCopies,
      attachmentConflictCopies: attachmentCopies,
      blockedNoteIds: [
        for (final o in noteOutcomes.values)
          if (o.blocked) o.dto.id,
      ]..sort(),
      blockedAttachmentIds: [
        for (final o in attachmentOutcomes.values)
          if (o.blocked) o.dto.id,
      ]..sort(),
      pendingAttachmentIds: [
        for (final o in attachmentOutcomes.values)
          if (o.pendingBlob) o.dto.id,
      ]..sort(),
      forcedCascadeTombstones: forced,
      rescuedToRoot: rescued,
      postManifestFileDeletions: postDeletions,
      tempFileDeletions: tempDeletions,
      orphanFilesToReport: orphans,
      warnings: warnings,
      massDeletionGuard: guard,
      orderingDecision: ordering,
      resultingManifest: resultingManifest,
      manifestWriteNeeded: manifestWriteNeeded,
      nextBaseState: nextBase,
      baseFileFingerprintsPendingUpload: pendingFingerprints,
      markCleanAfterSuccess: markClean,
      purgeLocalTombstonesAfterSuccess: purge,
      maxRemoteTimestampSeen: maxRemoteTimestampSeen,
      requiresExternalVerification:
          externalSuspected.isNotEmpty ||
          attachmentExternalSuspected.isNotEmpty,
      requiresMassDeletionConfirmation:
          guardTriggered && !input.massDeletionConfirmed,
    );
  }

  static String _descendantUnion(WebDavRemoteFolder f) => (<String>{
    ...f.descendantFolderIds,
    ...f.descendantNoteIds,
    ...f.descendantAttachmentIds,
    ...f.descendantIds,
  }.toList()..sort()).join(',');

  bool _manifestDiffers(
    List<WebDavRemoteFolder> folders,
    List<WebDavRemoteNote> notes,
    List<WebDavRemoteAttachment> attachments,
    WebDavOrderingSnapshot? ordering,
  ) {
    final remote = input.remoteManifest;
    if (folders.length != remoteFolders.length ||
        notes.length != remoteNotes.length ||
        attachments.length != remoteAttachments.length) {
      return true;
    }
    for (final f in folders) {
      final r = remoteFolders[f.dto.id];
      if (r == null ||
          webDavFolderMetadataFingerprint(f.dto) !=
              webDavFolderMetadataFingerprint(r.dto) ||
          f.dto.updatedAt != r.dto.updatedAt ||
          _descendantUnion(f) != _descendantUnion(r)) {
        return true;
      }
    }
    for (final n in notes) {
      final r = remoteNotes[n.dto.id];
      if (r == null ||
          webDavNoteMetadataFingerprint(n.dto) !=
              webDavNoteMetadataFingerprint(r.dto) ||
          n.dto.updatedAt != r.dto.updatedAt ||
          n.sha256 != r.sha256 ||
          n.contentUpdatedAt != r.contentUpdatedAt ||
          n.sizeBytes != r.sizeBytes) {
        return true;
      }
    }
    for (final a in attachments) {
      final r = remoteAttachments[a.dto.id];
      if (r == null ||
          webDavAttachmentMetadataFingerprint(a.dto) !=
              webDavAttachmentMetadataFingerprint(r.dto) ||
          a.dto.updatedAt != r.dto.updatedAt) {
        return true;
      }
    }
    final remoteOrdering = remote.ordering;
    if ((ordering == null) != (remoteOrdering == null)) return true;
    if (ordering != null &&
        remoteOrdering != null &&
        (ordering.version != remoteOrdering.version ||
            ordering.dataHash != remoteOrdering.dataHash ||
            ordering.updatedAt != remoteOrdering.updatedAt ||
            ordering.deviceId != remoteOrdering.deviceId)) {
      return true;
    }
    return false;
  }
}
