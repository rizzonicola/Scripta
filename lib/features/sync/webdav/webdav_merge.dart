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
///    contenuto sospetto non verificato, né cancellazioni
///    post-manifest. La verifica scatta anche se la voce è stata rimossa
///    dal manifest ma il file esiste con fingerprint diversa dalla base
///    e la riga locale è attiva dirty: mai sovrascrivere byte ignoti.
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
///    I tombstone non vengono mai potati (v1). Se
///    [WebDavMergePlan.manifestWriteBlocked] è vero il piano NON è
///    eseguibile: un limite del validatore (voci/discendenti totali) non
///    è rispettabile senza perdere forzatura o entità; avviso
///    `manifestLimitExceeded`, niente scrittura né apply.
/// 7. **markClean / purge** ([WebDavMergePlan.markCleanAfterSuccess],
///    [WebDavMergePlan.purgeLocalTombstonesAfterSuccess]) valgono solo dopo
///    upload+manifest riusciti, e solo per righe ancora identiche a quelle
///    pianificate (guardia esistente "markSynced solo su righe identiche").
/// 8. **Snapshot locale non atomico.** L'input locale può mescolare
///    metadati e contenuto di istanti diversi (query separate, modifica
///    utente in mezzo) e [WebDavLocalNote.contentHash] può essere
///    un'impronta salvata ben formata ma stantia: il planner la tratta
///    come verità e non può accorgersene. L'integratore deve verificare
///    il contenuto vero contro l'hash prima di upload/apply/markClean,
///    saltare o abortire ripianificabile (412) le note cambiate e
///    riparare l'impronta in modo protetto col contenuto corrente, così
///    il giro dopo ripianifica sul vero e converge senza aspettare
///    verifiche periodiche.
///
/// Complessità: O(n) con mappe per l'intero merge; l'unico costo
/// super-lineare è l'ordinamento finale delle liste di output (determinismo:
/// stesso input in qualsiasi ordine -> stesso piano).
library;

import '../models/sync_models.dart';
import 'webdav_etag.dart';
import 'webdav_manifest.dart'
    show
        kWebDavAttachmentMaxBytes,
        kWebDavManifestMaxAttachments,
        kWebDavManifestMaxDescendants,
        kWebDavManifestMaxFolders,
        kWebDavManifestMaxNotes,
        kWebDavMaxTimestampMillis,
        kWebDavNoteMaxBytes;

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

  /// Limite del validatore manifest non rispettabile senza perdere
  /// entità/forzatura (voci per categoria o descendant_ids totali dopo
  /// la riduzione a insiemi minimi): piano bloccato, vedi
  /// [WebDavMergePlan.manifestWriteBlocked]. `value` = totale eccedente.
  manifestLimitExceeded,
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

/// Nota locale. [dto.content] può essere VUOTO (percorso metadati +
/// impronta salvata: il contenuto non è stato caricato) e il planner
/// non deve mai decidere su di esso; quando è presente è il contenuto
/// vero, ma resta solo un trasporto per l'integratore.
///
/// [contentHash] è lo sha256 esadecimale dei byte UTF-8 del contenuto,
/// fornito dall'integratore dall'impronta persistita o ricalcolato nel
/// fallback per-nota (il planner non hasha: resta puro e O(n) senza
/// rileggere i contenuti). [contentSizeBytes] è la lunghezza UTF-8.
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

  /// Upload blob escluso dal piano (upload_state = 2: rifiutato in
  /// modo permanente, es. 413, oppure import solo-metadati non
  /// verificato): se servirebbe un upload l'entità resta pending
  /// dichiarata fuori dal manifest finché l'utente non ritenta a
  /// mano. I byte locali restano disponibili per le copie.
  final bool blobUploadExcluded;

  const WebDavLocalAttachment({
    required this.dto,
    required this.dirty,
    required this.hasLocalBlob,
    this.blobUploadExcluded = false,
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
  /// pin non confligge con un cambio blob.
  ///
  /// **Seeding**: chi costruisce la base da un manifest (primo sync,
  /// migrazione, cambio trasporto) DEVE valorizzarlo con
  /// `webDavAttachmentMetaFingerprint(dto)` dello stesso DTO usato per
  /// [metadataFingerprint] (`webDavAttachmentMetadataFingerprint(dto)`);
  /// lasciarlo vuoto è solo compatibilità con basi vecchie. Con vuoto il
  /// planner prova a ricostruire quale lato ha cambiato i metadati dal
  /// fingerprint completo e, se il blob è divergente da un solo lato,
  /// attribuisce la divergenza metadati all'altro lato (pin preservato
  /// quando possibile); se non è attribuibile, conflitto LWW dichiarato.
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
  /// ETag confrontati in forma canonica: base salvata da header
  /// virgolettato e PROPFIND senza virgolette (WsgiDAV) sono lo
  /// stesso ETag, non una modifica esterna.
  bool differsFrom(WebDavRemoteFileFingerprint other) =>
      (normalizeETag(etag) != null &&
          normalizeETag(other.etag) != null &&
          !sameETag(etag, other.etag)) ||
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
    etag: normalizeETag(etag),
    sizeBytes: sizeBytes,
    mtimeMillis: mtimeMillis,
  );
}

class WebDavMergeOptions {
  /// Guardia massa: frazione di righe attive (dirty incluse) di una
  /// categoria oltre la quale serve conferma (>50%).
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

  /// Tetto totale `descendant_ids` nel manifest risultante. Default =
  /// limite del validatore reale; valori maggiori vengono ricondotti a
  /// quel limite, valori minori servono a test/integratori più severi.
  final int manifestDescendantLimit;

  const WebDavMergeOptions({
    this.massDeletionFraction = 0.5,
    this.massDeletionAbsolute = 100,
    this.massDeletionFractionMinCount = 10,
    this.clockSkewWarningMillis = 24 * 60 * 60 * 1000,
    this.knownOrphanGraceMillis = 30 * 24 * 60 * 60 * 1000,
    this.tempGraceMillis = 24 * 60 * 60 * 1000,
    this.manifestDescendantLimit = kWebDavManifestMaxDescendants,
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

  /// Entità con contenuto remoto incoerente verificato dall'integratore
  /// (blob non conservabile/MIME sniffato diverso dall'atteso, nota
  /// non UTF-8): bloccate riparabili — manifest invariato per loro,
  /// base e fingerprint conservati, hash mai adottato — mentre il
  /// resto del giro procede. Default vuoto: input esistenti invariati.
  final Set<String> blockedExternalNoteIds;
  final Set<String> blockedExternalAttachmentIds;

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
    this.blockedExternalNoteIds = const {},
    this.blockedExternalAttachmentIds = const {},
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

/// Esito guardia cancellazione di massa (§6.3/§7): conteggi, per
/// categoria, delle righe locali ATTIVE (dirty o pulite: un pin o un
/// edit dirty non rende la cancellazione "voluta" localmente) che una
/// cancellazione remote-driven — tombstone remoto, assenza dal
/// manifest, cascata forzata — farebbe sparire, sul totale delle righe
/// locali attive della categoria. Escluse solo le righe già tombstone
/// locali dirty (cancellazione iniziata qui) e le cancellazioni
/// remote-only senza riga locale attiva (decisione esplicita: nessuna
/// perdita locale, anche oltre la soglia assoluta non chiedono
/// conferma). L'integratore può mantenere sopra questi conteggi la
/// finestra cumulativa anti-rate-bypass esistente: il planner è per-giro.
class WebDavMassDeletionGuard {
  final int notesToDelete;

  /// Totale note locali attive (denominatore), dirty incluse.
  final int activeNotes;
  final int foldersToDelete;
  final int activeFolders;
  final int attachmentsToDelete;
  final int activeAttachments;
  final bool triggered;

  /// Impronte (id -> fingerprint della versione locale) di OGNI riga che
  /// verrebbe eliminata: una conferma vale solo per queste righe in
  /// questa versione, mai per conteggi uguali con righe diverse o
  /// modificate dopo la conferma (stessa regola full_resync P1-3).
  final Map<String, String> noteDeletions;
  final Map<String, String> folderDeletions;
  final Map<String, String> attachmentDeletions;

  const WebDavMassDeletionGuard({
    required this.notesToDelete,
    required int cleanActiveNotes,
    required this.foldersToDelete,
    required int cleanActiveFolders,
    required this.attachmentsToDelete,
    required int cleanActiveAttachments,
    required this.triggered,
    this.noteDeletions = const {},
    this.folderDeletions = const {},
    this.attachmentDeletions = const {},
  }) : activeNotes = cleanActiveNotes,
       activeFolders = cleanActiveFolders,
       activeAttachments = cleanActiveAttachments;

  /// Alias legacy dei denominatori (nome storico dei parametri del
  /// costruttore): ora sono totali attivi, non solo puliti.
  int get cleanActiveNotes => activeNotes;
  int get cleanActiveFolders => activeFolders;
  int get cleanActiveAttachments => activeAttachments;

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

  /// Limite manifest non rispettabile senza perdere entità/forzatura:
  /// piano non eseguibile, avviso `manifestLimitExceeded` presente.
  final bool manifestWriteBlocked;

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
    this.manifestWriteBlocked = false,
  });

  /// Falso = eseguire solo i download di verifica esterna e/o chiedere
  /// conferma massa, poi ri-pianificare. Non eseguire il resto del piano.
  bool get canExecute =>
      !requiresExternalVerification &&
      !requiresMassDeletionConfirmation &&
      !manifestWriteBlocked;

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
  bool omitFromManifest = false;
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

  /// Edit esterni verificati su file di entità tombstone/assenti dal
  /// manifest (id -> hash reale, diverso dal noto): da preservare come
  /// copia external mentre tombstone/upload vincente procede. Non
  /// sono versioni attive dell'entità: non la risuscitano.
  final noteExternalPreserve = <String, String>{};
  final attachmentExternalPreserve = <String, String>{};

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
    // Duplicati cross-kind: lo stesso id come cartella/nota/allegato
    // renderebbe il manifest risultante invalido (id univoci globali nel
    // validatore). Priorità deterministica cartella > nota > allegato:
    // le entità di rango inferiore con id già usato vengono scartate da
    // entrambi i lati con avviso, mai fuse in silenzio.
    final folderIds = {...localFolders.keys, ...remoteFolders.keys};
    final noteIds = {...localNotes.keys, ...remoteNotes.keys};
    for (final id in noteIds.intersection(folderIds)) {
      localNotes.remove(id);
      remoteNotes.remove(id);
      _warn(
        WebDavWarningCode.duplicateEntityId,
        kind: WebDavMergeEntityKind.note,
        entityId: id,
      );
    }
    final keptNoteIds = {...localNotes.keys, ...remoteNotes.keys};
    for (final id in {
      ...localAttachments.keys,
      ...remoteAttachments.keys,
    }.intersection({...folderIds, ...keptNoteIds})) {
      localAttachments.remove(id);
      remoteAttachments.remove(id);
      _warn(
        WebDavWarningCode.duplicateEntityId,
        kind: WebDavMergeEntityKind.attachment,
        entityId: id,
      );
    }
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
    final limit = input.nowMillis > kWebDavMaxTimestampMillis
        ? kWebDavMaxTimestampMillis + input.options.clockSkewWarningMillis
        : input.nowMillis + input.options.clockSkewWarningMillis;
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
      if (input.blockedExternalNoteIds.contains(remote.dto.id)) {
        if (file != null) tombExternalPaths.add(file.path);
        _warn(
          WebDavWarningCode.incoherentRemoteFile,
          kind: WebDavMergeEntityKind.note,
          entityId: remote.dto.id,
          path: file?.path,
        );
        continue;
      }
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
          // Tombstone con file sospetto: verifica esterna come per le
          // attive (solo sospetti). Hash verificato diverso dal noto
          // = edit esterno post-cancellazione da preservare in copia;
          // uguale = cancellazione normale del file, senza copia.
          final knownHash = remote.sha256.isNotEmpty
              ? remote.sha256
              : input.base.notes[remote.dto.id]?.contentHash;
          final verified = input.verifiedExternalContentHashes[remote.dto.id];
          if (verified != null) {
            if (verified != knownHash) {
              noteExternalPreserve[remote.dto.id] = verified;
              _warn(
                WebDavWarningCode.externalNoteModified,
                kind: WebDavMergeEntityKind.note,
                entityId: remote.dto.id,
                path: file.path,
                value: file.mtimeMillis,
              );
            }
          } else {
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
                expectedSha256: knownHash,
                reason: WebDavDownloadReason.externalVerification,
              ),
            );
          }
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
    // Voce rimossa dal manifest, file ancora presente con fingerprint
    // diversa dalla base: byte ignoti. Se la riga locale è attiva dirty
    // l'upload locale li sovrascriverebbe: verifica obbligatoria prima
    // di qualsiasi scrittura. Se è pulita/tombstone/assente, il file va
    // protetto da cancellazione post-manifest/orfano (byte preservati
    // sul server, segnalati), senza bloccare il giro.
    for (final file in noteFiles.values) {
      final id = file.path.substring(6, file.path.length - 3);
      if (remoteNotes.containsKey(id)) continue;
      if (input.blockedExternalNoteIds.contains(id)) {
        tombExternalPaths.add(file.path);
        _warn(
          WebDavWarningCode.incoherentRemoteFile,
          kind: WebDavMergeEntityKind.note,
          entityId: id,
          path: file.path,
        );
        continue;
      }
      final baseFile = input.base.files[file.path];
      if (baseFile == null || !file.fingerprint.differsFrom(baseFile)) {
        continue;
      }
      final local = localNotes[id];
      if (local == null || local.dto.deletedAt != null || !local.dirty) {
        // Assente dal manifest e locale pulita/tombstone/assente:
        // verifica comunque (solo sospetti). Diverso dal noto =
        // copia external se c'è una riga da cui prendere titolo e
        // cartella, altrimenti file protetto non copiabile; uguale
        // al noto = cancellazione normale senza copia.
        final knownHash = input.base.notes[id]?.contentHash;
        final verified = input.verifiedExternalContentHashes[id];
        if (verified != null) {
          if (verified != knownHash) {
            if (local != null) {
              noteExternalPreserve[id] = verified;
            } else {
              tombExternalPaths.add(file.path);
            }
            _warn(
              WebDavWarningCode.externalNoteModified,
              kind: WebDavMergeEntityKind.note,
              entityId: id,
              path: file.path,
              value: file.mtimeMillis,
            );
          }
        } else {
          externalSuspected.add(id);
          _warn(
            WebDavWarningCode.externalNoteModifiedSuspected,
            kind: WebDavMergeEntityKind.note,
            entityId: id,
            path: file.path,
            value: file.mtimeMillis,
          );
          downloads.add(
            WebDavDownload(
              kind: WebDavMergeEntityKind.note,
              entityId: id,
              path: file.path,
              expectedSha256: (knownHash == null || knownHash.isEmpty)
                  ? null
                  : knownHash,
              reason: WebDavDownloadReason.externalVerification,
            ),
          );
        }
        continue;
      }
      final baseHash = input.base.notes[id]?.contentHash;
      final verified = input.verifiedExternalContentHashes[id];
      if (verified != null) {
        if (verified != baseHash) {
          externalVerified[id] = verified;
          _warn(
            WebDavWarningCode.externalNoteModified,
            kind: WebDavMergeEntityKind.note,
            entityId: id,
            path: file.path,
            value: file.mtimeMillis,
          );
        }
        continue;
      }
      externalSuspected.add(id);
      _warn(
        WebDavWarningCode.externalNoteModifiedSuspected,
        kind: WebDavMergeEntityKind.note,
        entityId: id,
        path: file.path,
        value: file.mtimeMillis,
      );
      downloads.add(
        WebDavDownload(
          kind: WebDavMergeEntityKind.note,
          entityId: id,
          path: file.path,
          expectedSha256: (baseHash == null || baseHash.isEmpty)
              ? null
              : baseHash,
          reason: WebDavDownloadReason.externalVerification,
        ),
      );
    }
  }

  /// Stessa verifica per i blob allegato: fingerprint diversa dalla base
  /// o size incoerente col manifest = download di verifica, mai
  /// sovrascrittura di un blob ignoto. Hash verificato uguale al manifest
  /// = upload legittimo altrui, ri-pianificazione normale.
  void _detectExternalAttachments() {
    for (final remote in remoteAttachments.values) {
      final file = _primaryAttachmentFile(remote.dto.id);
      if (input.blockedExternalAttachmentIds.contains(remote.dto.id)) {
        if (file != null) tombExternalPaths.add(file.path);
        _warn(
          WebDavWarningCode.incoherentRemoteFile,
          kind: WebDavMergeEntityKind.attachment,
          entityId: remote.dto.id,
          path: file?.path,
        );
        continue;
      }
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
          final knownSha = remote.dto.sha256.isNotEmpty
              ? remote.dto.sha256
              : input.base.attachments[remote.dto.id]?.sha256;
          final verified = input.verifiedExternalContentHashes[remote.dto.id];
          if (verified != null) {
            if (verified != knownSha) {
              attachmentExternalPreserve[remote.dto.id] = verified;
              _warn(
                WebDavWarningCode.externalAttachmentModified,
                kind: WebDavMergeEntityKind.attachment,
                entityId: remote.dto.id,
                path: file.path,
                value: file.mtimeMillis,
              );
            }
          } else {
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
                expectedSha256: knownSha,
                reason: WebDavDownloadReason.externalVerification,
              ),
            );
          }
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
    // Come le note: voce allegato rimossa dal manifest + blob con
    // fingerprint diversa dalla base + riga locale attiva dirty =
    // verifica obbligatoria, mai sovrascrittura di byte ignoti.
    for (final entry in attachmentFiles.entries) {
      final id = entry.key;
      if (remoteAttachments.containsKey(id)) continue;
      final file = _primaryAttachmentFile(id);
      if (file == null) continue;
      if (input.blockedExternalAttachmentIds.contains(id)) {
        tombExternalPaths.add(file.path);
        _warn(
          WebDavWarningCode.incoherentRemoteFile,
          kind: WebDavMergeEntityKind.attachment,
          entityId: id,
          path: file.path,
        );
        continue;
      }
      final baseFile = input.base.files[file.path];
      if (baseFile == null || !file.fingerprint.differsFrom(baseFile)) {
        continue;
      }
      final local = localAttachments[id];
      if (local == null || local.dto.deletedAt != null || !local.dirty) {
        final knownSha = input.base.attachments[id]?.sha256;
        final verified = input.verifiedExternalContentHashes[id];
        if (verified != null) {
          if (verified != knownSha) {
            if (local != null) {
              attachmentExternalPreserve[id] = verified;
            } else {
              tombExternalPaths.add(file.path);
            }
            _warn(
              WebDavWarningCode.externalAttachmentModified,
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
              path: file.path,
              value: file.mtimeMillis,
            );
          }
        } else {
          attachmentExternalSuspected.add(id);
          _warn(
            WebDavWarningCode.externalAttachmentModifiedSuspected,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
            path: file.path,
            value: file.mtimeMillis,
          );
          downloads.add(
            WebDavDownload(
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
              path: file.path,
              expectedSha256: (knownSha == null || knownSha.isEmpty)
                  ? null
                  : knownSha,
              reason: WebDavDownloadReason.externalVerification,
            ),
          );
        }
        continue;
      }
      final baseSha = input.base.attachments[id]?.sha256;
      final verified = input.verifiedExternalContentHashes[id];
      if (verified != null) {
        if (verified != baseSha) {
          attachmentExternalVerified[id] = verified;
          _warn(
            WebDavWarningCode.externalAttachmentModified,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
            path: file.path,
            value: file.mtimeMillis,
          );
        }
        continue;
      }
      attachmentExternalSuspected.add(id);
      _warn(
        WebDavWarningCode.externalAttachmentModifiedSuspected,
        kind: WebDavMergeEntityKind.attachment,
        entityId: id,
        path: file.path,
        value: file.mtimeMillis,
      );
      downloads.add(
        WebDavDownload(
          kind: WebDavMergeEntityKind.attachment,
          entityId: id,
          path: file.path,
          expectedSha256: (baseSha == null || baseSha.isEmpty) ? null : baseSha,
          reason: WebDavDownloadReason.externalVerification,
        ),
      );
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
            !input.manifestCreatedOrRebuilt &&
            (webDavFolderMetadataFingerprint(l) == base.metadataFingerprint ||
                l.updatedAt <= input.remoteManifest.generatedAt)) {
          // Nota alla base, assente dal manifest completo: cancellata
          // dall'altro lato (i tombstone non si potano, quindi l'assenza
          // è anomala ma va trattata come cancellazione remota sotto
          // guardia massa, mai come upload che la risuscita). Anche se
          // dirty (rinomina vecchia): delete-vs-edit contro generatedAt;
          // edit più recente del manifest risorge. Manifest
          // creato/ricostruito: l'assenza non implica nulla, si ripopola.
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
          // Provenienza per discendente: una riga locale ATTIVA forzata
          // a tombstone non è stata cancellata dall'utente su questo
          // dispositivo (la cascata locale l'avrebbe resa tombstone
          // dirty; dirty attivo = pin/edit, non cancellazione): conta
          // per la guardia massa dirty o no, anche se il tombstone
          // cartella è locale dirty. Esclusa solo la riga già tombstone
          // locale dirty (non attiva).
          final descLocal = localFolders[descId];
          desc.remoteDrivenDeletion =
              side == WebDavSide.remote ||
              (descLocal != null && descLocal.dto.deletedAt == null);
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
          ? (file?.mtimeMillis ??
                remote?.contentUpdatedAt ??
                local?.contentUpdatedAt ??
                0)
          : (remote?.contentUpdatedAt ?? 0);
      // Size verificata scritta anche se l'hash verificato coincide con
      // manifest/base/locale (convergenza): la size dichiarata poteva
      // essere sbagliata, quella dei byte verificati fa fede.
      final verifiedHash = input.verifiedExternalContentHashes[id];
      final remoteSize = verifiedHash != null
          ? (input.verifiedExternalContentSizes[id] ??
                file?.sizeBytes ??
                remote?.sizeBytes ??
                local?.contentSizeBytes ??
                0)
          : (remote?.sizeBytes ?? 0);
      final remoteSource = externalHash != null
          ? WebDavContentSource.externalFile
          : WebDavContentSource.remoteManifest;

      if (input.blockedExternalNoteIds.contains(id)) {
        // Contenuto incoerente: entità bloccata, manifest invariato
        // (override remoto o omessa se assente), base conservata,
        // hash incoerente mai adottato. Il resto procede.
        final dto = local?.dto ?? remote!.dto;
        noteOutcomes[id] =
            _NoteOutcome(
                dto,
                remote?.sha256 ?? local!.contentHash,
                remote?.contentUpdatedAt ?? local!.contentUpdatedAt,
                remote?.sizeBytes ?? local!.contentSizeBytes,
                dto.deletedAt != null
                    ? WebDavContentSource.tombstone
                    : WebDavContentSource.local,
              )
              ..blocked = true
              ..keepBase = true
              ..manifestOverride = remote
              ..omitFromManifest = remote == null;
        continue;
      }

      // Edit esterno su tombstone/assente: copia external, poi il
      // merge decide tombstone vs locale come sempre.
      final preserveHash = noteExternalPreserve[id];
      if (preserveHash != null) {
        final template = local?.dto ?? remote?.dto;
        if (template != null) {
          _addConflictCopy(
            noteId: id,
            side: WebDavSide.external,
            title: template.title,
            folderId: template.folderId,
            hash: preserveHash,
            contentUpdatedAt: file?.mtimeMillis ?? template.updatedAt,
            reason: WebDavWarningCode.deleteVsEdit,
          );
        }
      }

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
        if (externalHash != null && l.dto.deletedAt == null) {
          // Voce rimossa dal manifest ma file modificato dall'esterno
          // (verificato nel pre-pass) e riga locale dirty: l'esterno è
          // una versione vera, mai sovrascritta alla cieca. Contenuto
          // locale non divergente dalla base (es. solo pin): vince
          // l'esterno, metadati locali preservati, voce ripristinata.
          // Entrambi divergenti: conflitto LWW con copia della perdente.
          if (externalHash == l.contentHash) {
            // Convergenza: byte già sul server, niente upload; size
            // verificata nel manifest ripristinato.
            noteOutcomes[id] = _NoteOutcome(
              l.dto,
              l.contentHash,
              _max2(l.contentUpdatedAt, remoteCua),
              remoteSize,
              WebDavContentSource.local,
            );
          } else if (base != null && l.contentHash == base.contentHash) {
            noteOutcomes[id] = _NoteOutcome(
              _noteDto(
                l.dto,
                content: '',
                updatedAt: _max2(l.dto.updatedAt, remoteCua),
              ),
              externalHash,
              remoteCua,
              remoteSize,
              WebDavContentSource.externalFile,
            );
          } else {
            _warn(
              WebDavWarningCode.contentConflict,
              kind: WebDavMergeEntityKind.note,
              entityId: id,
            );
            final localWins = l.contentUpdatedAt != remoteCua
                ? l.contentUpdatedAt > remoteCua
                : l.contentHash.compareTo(externalHash) > 0;
            if (localWins) {
              _addConflictCopy(
                noteId: id,
                side: WebDavSide.external,
                title: l.dto.title,
                folderId: l.dto.folderId,
                hash: externalHash,
                contentUpdatedAt: remoteCua,
                reason: WebDavWarningCode.contentConflict,
              );
              noteOutcomes[id] = _NoteOutcome(
                l.dto,
                l.contentHash,
                l.contentUpdatedAt,
                l.contentSizeBytes,
                WebDavContentSource.local,
              );
              _addNoteUpload(l, WebDavUploadReason.localContent);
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
              noteOutcomes[id] = _NoteOutcome(
                _noteDto(
                  l.dto,
                  content: '',
                  updatedAt: _max2(l.dto.updatedAt, remoteCua),
                ),
                externalHash,
                remoteCua,
                remoteSize,
                WebDavContentSource.externalFile,
              );
            }
          }
        } else if (l.dto.deletedAt == null &&
            base != null &&
            !base.deleted &&
            !input.manifestCreatedOrRebuilt &&
            ((l.contentHash == base.contentHash &&
                    webDavNoteMetadataFingerprint(l.dto) ==
                        base.metadataFingerprint) ||
                _max2(l.contentUpdatedAt, l.dto.updatedAt) <=
                    input.remoteManifest.generatedAt)) {
          // Assenza dal manifest completo = cancellazione remota
          // implicita, anche con pin/edit dirty più vecchi del manifest
          // (delete-vs-edit contro generatedAt, sotto guardia massa:
          // la riga attiva dirty conta). Edit più recente risorge.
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
          if (l.contentHash != base.contentHash) {
            _warn(
              WebDavWarningCode.deleteVsEdit,
              kind: WebDavMergeEntityKind.note,
              entityId: id,
            );
            _addConflictCopy(
              noteId: id,
              side: WebDavSide.local,
              title: l.dto.title,
              folderId: l.dto.folderId,
              hash: l.contentHash,
              contentUpdatedAt: l.contentUpdatedAt,
              reason: WebDavWarningCode.deleteVsEdit,
            );
          }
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
            // Hash verificato coincidente col locale: size verificata.
            verifiedHash == l.contentHash ? remoteSize : l.contentSizeBytes,
            WebDavContentSource.local,
          );
          // File già presente e identico alla base, o verificato
          // coincidente col locale: manifest da riscrivere ma contenuto
          // già remoto, niente upload.
          final knownFile =
              file != null &&
              ((base != null &&
                      l.contentHash == base.contentHash &&
                      input.base.files[file.path] != null &&
                      !file.fingerprint.differsFrom(
                        input.base.files[file.path]!,
                      )) ||
                  verifiedHash == l.contentHash);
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
          remote.sha256.isNotEmpty ? remoteSize : l.contentSizeBytes,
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
          // Provenienza per discendente (vedi cascata cartelle): attiva
          // locale forzata = conta per la guardia dirty o no, anche con
          // tombstone cartella locale dirty.
          ..remoteDrivenDeletion =
              forcedInfo.side == WebDavSide.remote ||
              (local != null && local.dto.deletedAt == null);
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
    } else if (remote == null &&
        externalVerified.containsKey(id) &&
        (base == null || remoteHash != base.contentHash)) {
      // Voce rimossa + edit esterno verificato + cascata: preserva
      // l'esterno come copia, la cascata non lo cancella in silenzio.
      _addConflictCopy(
        noteId: id,
        side: WebDavSide.external,
        title: local?.dto.title ?? '',
        folderId: local?.dto.folderId,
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
      // Size verificata anche a hash coincidente (convergenza).
      final verifiedHash = input.verifiedExternalContentHashes[id];
      final remoteBlobSize = verifiedHash != null
          ? (input.verifiedExternalContentSizes[id] ??
                file?.sizeBytes ??
                remote?.dto.sizeBytes ??
                local?.dto.sizeBytes ??
                0)
          : (remote?.dto.sizeBytes ?? 0);
      final remoteBlobSide = externalHash != null
          ? WebDavSide.external
          : WebDavSide.remote;

      if (input.blockedExternalAttachmentIds.contains(id)) {
        final dto = local?.dto ?? remote!.dto;
        attachmentOutcomes[id] = _AttachmentOutcome(dto)
          ..blocked = true
          ..keepBase = true
          ..manifestOverride = remote
          ..omitFromManifest = remote == null;
        continue;
      }

      final preserveSha = attachmentExternalPreserve[id];
      if (preserveSha != null) {
        final template = local?.dto ?? remote?.dto;
        if (template != null) {
          _addAttachmentCopy(
            attachmentId: id,
            side: WebDavSide.external,
            template: template,
            sha256: preserveSha,
            sizeBytes:
                input.verifiedExternalContentSizes[id] ??
                file?.sizeBytes ??
                template.sizeBytes,
            reason: WebDavWarningCode.deleteVsEdit,
          );
        }
      }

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
          // Provenienza per discendente: attivo locale forzato = conta
          // per la guardia dirty o no, anche con tombstone cartella
          // locale dirty.
          ..remoteDrivenDeletion =
              forcedInfo.side == WebDavSide.remote ||
              (local != null && local.dto.deletedAt == null);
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
        } else if (remote == null &&
            externalHash != null &&
            local != null &&
            (base == null || remoteBlobSha != base.sha256)) {
          _addAttachmentCopy(
            attachmentId: id,
            side: WebDavSide.external,
            template: local.dto,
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
        if (externalHash != null && l.dto.deletedAt == null) {
          // Voce rimossa + blob esterno verificato + locale dirty: mai
          // sovrascrittura ignota. Blob locale non divergente dalla
          // base (solo pin/nome): vince l'esterno, metadati locali
          // preservati. Entrambi divergenti: conflitto con copia.
          final externalTime = file?.mtimeMillis ?? l.dto.updatedAt;
          if (externalHash == l.dto.sha256) {
            attachmentOutcomes[id] = _AttachmentOutcome(
              _attachmentDto(l.dto, sizeBytes: remoteBlobSize),
            );
          } else if (base != null && l.dto.sha256 == base.sha256) {
            attachmentOutcomes[id] = _AttachmentOutcome(
              _attachmentDto(
                l.dto,
                sha256: externalHash,
                sizeBytes: remoteBlobSize,
                updatedAt: _max2(l.dto.updatedAt, externalTime),
              ),
            )..blobMissing = false;
          } else {
            _warn(
              WebDavWarningCode.attachmentBlobConflict,
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
            );
            final localWins = l.dto.updatedAt != externalTime
                ? l.dto.updatedAt > externalTime
                : l.dto.sha256.compareTo(externalHash) > 0;
            if (localWins) {
              _addAttachmentCopy(
                attachmentId: id,
                side: WebDavSide.external,
                template: l.dto,
                sha256: externalHash,
                sizeBytes: remoteBlobSize,
                reason: WebDavWarningCode.attachmentBlobConflict,
              );
              attachmentOutcomes[id] = _AttachmentOutcome(l.dto);
              if (l.hasLocalBlob && !l.blobUploadExcluded) {
                _addAttachmentUpload(
                  id,
                  l.dto.mime,
                  file,
                  l.dto.sha256,
                  l.dto.sizeBytes,
                  WebDavUploadReason.localAttachment,
                );
              } else {
                attachmentOutcomes[id]!
                  ..pendingBlob = true
                  ..keepBase = true
                  ..omitFromManifest = true;
              }
            } else {
              _addAttachmentCopy(
                attachmentId: id,
                side: WebDavSide.local,
                template: l.dto,
                sha256: l.dto.sha256,
                sizeBytes: l.dto.sizeBytes,
                reason: WebDavWarningCode.attachmentBlobConflict,
              );
              attachmentOutcomes[id] = _AttachmentOutcome(
                _attachmentDto(
                  l.dto,
                  sha256: externalHash,
                  sizeBytes: remoteBlobSize,
                  updatedAt: _max2(l.dto.updatedAt, externalTime),
                ),
              );
            }
          }
        } else if (l.dto.deletedAt == null &&
            base != null &&
            !base.deleted &&
            !input.manifestCreatedOrRebuilt &&
            (webDavAttachmentMetadataFingerprint(l.dto) ==
                    base.metadataFingerprint ||
                l.dto.updatedAt <= input.remoteManifest.generatedAt)) {
          final ts = _max2(l.dto.updatedAt, input.remoteManifest.generatedAt);
          attachmentOutcomes[id] = _AttachmentOutcome(
            _attachmentDto(l.dto, updatedAt: ts, deletedAt: ts),
          )..remoteDrivenDeletion = true;
          _warn(
            WebDavWarningCode.remoteDeletionImpliedByAbsence,
            kind: WebDavMergeEntityKind.attachment,
            entityId: id,
          );
          if (l.dto.sha256 != base.sha256) {
            _warn(
              WebDavWarningCode.deleteVsEdit,
              kind: WebDavMergeEntityKind.attachment,
              entityId: id,
            );
            if (l.hasLocalBlob) {
              _addAttachmentCopy(
                attachmentId: id,
                side: WebDavSide.local,
                template: l.dto,
                sha256: l.dto.sha256,
                sizeBytes: l.dto.sizeBytes,
                reason: WebDavWarningCode.deleteVsEdit,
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
                  name: l.dto.name,
                  folderId: l.dto.folderId,
                  kind: l.dto.kind,
                  mime: l.dto.mime,
                  sha256: l.dto.sha256,
                  sizeBytes: l.dto.sizeBytes,
                  reason: WebDavWarningCode.deleteVsEdit,
                  contentAvailable: false,
                ),
              );
              _attachmentCopyKeys.add('$id\u0000${l.dto.sha256}');
            }
          }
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
          attachmentOutcomes[id] = _AttachmentOutcome(
            verifiedHash == l.dto.sha256
                ? _attachmentDto(l.dto, sizeBytes: remoteBlobSize)
                : l.dto,
          );
          final knownFile =
              file != null &&
              ((base != null &&
                      l.dto.sha256 == base.sha256 &&
                      input.base.files[file.path] != null &&
                      !file.fingerprint.differsFrom(
                        input.base.files[file.path]!,
                      )) ||
                  verifiedHash == l.dto.sha256);
          if (!knownFile) {
            if (l.blobUploadExcluded) {
              // Pending dichiarato fuori manifest: niente retry
              // automatico di un rifiuto permanente/import non
              // verificato, retry manuale resta possibile.
              attachmentOutcomes[id]!
                ..pendingBlob = true
                ..keepBase = true
                ..omitFromManifest = true;
              _warn(
                WebDavWarningCode.attachmentPendingBlob,
                kind: WebDavMergeEntityKind.attachment,
                entityId: id,
              );
            } else {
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
        }
        continue;
      }

      if (local == null) {
        final r = remote.dto;
        final finalDto = externalHash != null && r.deletedAt == null
            ? _attachmentDto(r, sha256: externalHash, sizeBytes: remoteBlobSize)
            : (verifiedHash == r.sha256
                  ? _attachmentDto(r, sizeBytes: remoteBlobSize)
                  : r);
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
      final lBlobDiv = base == null || l.dto.sha256 != base.sha256;
      final rBlobDiv = base == null || remoteBlobSha != base.sha256;
      bool lMetaDiv;
      bool rMetaDiv;
      if (base == null) {
        lMetaDiv = true;
        rMetaDiv = true;
      } else if (baseMetaFp != null) {
        lMetaDiv = lMetaFp != baseMetaFp;
        rMetaDiv = rMetaFp != baseMetaFp;
      } else if (lMetaFp == rMetaFp) {
        // Base vecchia senza metaFingerprint, metadati identici tra i
        // lati: nessuna divergenza metadati da attribuire.
        lMetaDiv = false;
        rMetaDiv = false;
      } else {
        // Fallback seeding mancante: prova a ricostruire dal
        // fingerprint completo quale lato conserva i metadati base
        // (metadati del lato + identità blob base, kind/mime/size da
        // uno dei due DTO). Se un lato combacia, l'altro è divergente.
        bool metaMatchesBase(AttachmentChangeDto metaSide) {
          for (final blobSide in [l.dto, r]) {
            final candidate = _attachmentDto(
              metaSide,
              kind: blobSide.kind,
              mime: blobSide.mime,
              sizeBytes: blobSide.sizeBytes,
              sha256: base.sha256,
            );
            if (webDavAttachmentMetadataFingerprint(candidate) ==
                base.metadataFingerprint) {
              return true;
            }
          }
          return false;
        }

        final lMetaIsBase = metaMatchesBase(l.dto);
        final rMetaIsBase = metaMatchesBase(r);
        if (lMetaIsBase != rMetaIsBase) {
          lMetaDiv = !lMetaIsBase;
          rMetaDiv = !rMetaIsBase;
        } else if (rBlobDiv && !lBlobDiv) {
          // Blob cambiato solo remoto, metadati diversi: attribuisci i
          // metadati al locale (pin preservato se possibile).
          lMetaDiv = true;
          rMetaDiv = false;
        } else if (lBlobDiv && !rBlobDiv) {
          lMetaDiv = false;
          rMetaDiv = true;
        } else {
          lMetaDiv = lFullDiv;
          rMetaDiv = rFullDiv;
        }
      }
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
        if (l.blobUploadExcluded) {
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
  /// salvataggio in radice vince LWW su ogni dispositivo; clampato al
  /// massimo valido del validatore manifest.
  int _rescueTimestamp(int dtoUpdatedAt) {
    // Clamp al massimo timestamp valido del manifest: maxRemote+1 oltre
    // il tetto (o now oltre il tetto) renderebbe il manifest invalido.
    final aboveRemote = maxRemoteTimestampSeen >= kWebDavMaxTimestampMillis
        ? kWebDavMaxTimestampMillis
        : maxRemoteTimestampSeen + 1;
    return _clampTimestamp(_max3(input.nowMillis, dtoUpdatedAt, aboveRemote));
  }

  static int _clampTimestamp(int value) => value < 0
      ? 0
      : (value > kWebDavMaxTimestampMillis ? kWebDavMaxTimestampMillis : value);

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

  /// Sanitizza testo per il validatore: il tetto è in unità UTF-16
  /// (`String.length`), non in rune — una emoji è 1 rune ma 2 unità.
  /// Surrogate spaiate scartate, coppie mai spezzate dal tetto.
  static String _sanitizeText(String value, int maxUnits) {
    final out = StringBuffer();
    var units = 0;
    final codeUnits = value.codeUnits;
    for (var i = 0; i < codeUnits.length; i++) {
      final unit = codeUnits[i];
      final isHigh = unit >= 0xd800 && unit <= 0xdbff;
      final isLow = unit >= 0xdc00 && unit <= 0xdfff;
      if (isLow) continue; // spaiata (le coppie sono consumate sotto)
      if (isHigh) {
        if (i + 1 >= codeUnits.length ||
            codeUnits[i + 1] < 0xdc00 ||
            codeUnits[i + 1] > 0xdfff) {
          continue; // spaiata
        }
        if (units + 2 > maxUnits) break;
        out.writeCharCode(unit);
        out.writeCharCode(codeUnits[i + 1]);
        units += 2;
        i++;
        continue;
      }
      if ((unit < 0x20 && unit != 0x09 && unit != 0x0a) ||
          unit == 0x7f ||
          (unit >= 0x202a && unit <= 0x202e) ||
          (unit >= 0x2066 && unit <= 0x2069) ||
          unit == 0x200e ||
          unit == 0x200f ||
          unit == 0xfeff) {
        continue;
      }
      if (units + 1 > maxUnits) break;
      out.writeCharCode(unit);
      units++;
    }
    return out.toString();
  }

  FolderChangeDto _sanitizeFolderDto(FolderChangeDto dto) {
    final parent =
        dto.parentId != null &&
            (dto.parentId == dto.id ||
                !folderOutcomes.containsKey(dto.parentId))
        ? null
        : dto.parentId;
    return FolderChangeDto(
      id: dto.id,
      name: _sanitizeText(dto.name, 1000),
      parentId: parent,
      updatedAt: _clampTimestamp(dto.updatedAt),
      deletedAt: dto.deletedAt == null ? null : _clampTimestamp(dto.deletedAt!),
    );
  }

  NoteChangeDto _sanitizeNoteDto(NoteChangeDto dto) {
    final createdAt = _clampTimestamp(dto.createdAt);
    var deletedAt = dto.deletedAt == null
        ? null
        : _clampTimestamp(dto.deletedAt!);
    if (deletedAt != null && deletedAt < createdAt) deletedAt = createdAt;
    return NoteChangeDto(
      id: dto.id,
      title: _sanitizeText(dto.title, 10000),
      content: dto.content,
      folderId:
          dto.folderId != null && !folderOutcomes.containsKey(dto.folderId)
          ? null
          : dto.folderId,
      isFavorite: dto.isFavorite,
      isPinned: dto.isPinned,
      orderIndex: dto.orderIndex < 0
          ? 0
          : (dto.orderIndex > 0x7fffffff ? 0x7fffffff : dto.orderIndex),
      createdAt: createdAt,
      updatedAt: _clampTimestamp(dto.updatedAt),
      deletedAt: deletedAt,
    );
  }

  AttachmentChangeDto _sanitizeAttachmentDto(AttachmentChangeDto dto) {
    var kind = dto.kind;
    var mime = dto.mime;
    if (_extensionForMime(mime) != null) {
      kind = mime == 'application/pdf' ? 'pdf' : 'image';
    } else if (dto.deletedAt != null) {
      kind = 'pdf';
      mime = 'application/pdf';
    }
    final createdAt = _clampTimestamp(dto.createdAt);
    var deletedAt = dto.deletedAt == null
        ? null
        : _clampTimestamp(dto.deletedAt!);
    if (deletedAt != null && deletedAt < createdAt) deletedAt = createdAt;
    return AttachmentChangeDto(
      id: dto.id,
      name: _sanitizeText(
        dto.name,
        512,
      ).replaceAll('/', '-').replaceAll(r'\', '-'),
      folderId:
          dto.folderId != null && !folderOutcomes.containsKey(dto.folderId)
          ? null
          : dto.folderId,
      kind: kind,
      mime: mime,
      // Tombstone: clamp; attivo oltre tetto diventa pending sotto,
      // qui il valore resta per la decisione (mai clamp silenzioso di
      // una size attiva: mentirebbe sul blob).
      sizeBytes: dto.sizeBytes < 0
          ? 0
          : (dto.deletedAt != null && dto.sizeBytes > kWebDavAttachmentMaxBytes
                ? kWebDavAttachmentMaxBytes
                : dto.sizeBytes),
      sha256: dto.sha256,
      isFavorite: dto.isFavorite,
      isPinned: dto.isPinned,
      createdAt: createdAt,
      updatedAt: _clampTimestamp(dto.updatedAt),
      deletedAt: deletedAt,
    );
  }

  void _sanitizeOutcomes() {
    for (final o in folderOutcomes.values) {
      final dto = _sanitizeFolderDto(o.dto);
      if (dto.name != o.dto.name ||
          dto.parentId != o.dto.parentId ||
          dto.updatedAt != o.dto.updatedAt ||
          dto.deletedAt != o.dto.deletedAt) {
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
      final dto = _sanitizeNoteDto(o.dto);
      var changed =
          dto.title != o.dto.title ||
          dto.folderId != o.dto.folderId ||
          dto.orderIndex != o.dto.orderIndex ||
          dto.createdAt != o.dto.createdAt ||
          dto.updatedAt != o.dto.updatedAt ||
          dto.deletedAt != o.dto.deletedAt;
      o.dto = dto;
      final clampedCua = _clampTimestamp(o.contentUpdatedAt);
      if (clampedCua != o.contentUpdatedAt) changed = true;
      o.contentUpdatedAt = clampedCua;
      if (o.sizeBytes < 0) {
        o.sizeBytes = 0;
        changed = true;
      }
      if (o.sizeBytes > kWebDavNoteMaxBytes) {
        changed = true;
        if (dto.deletedAt != null) {
          o.sizeBytes = kWebDavNoteMaxBytes;
        } else if (!o.blocked) {
          // Nota attiva oltre il tetto file: non rappresentabile nel
          // manifest. Bloccata riparabile, voce remota precedente
          // conservata o omessa se nuova; mai size clampata in silenzio.
          o
            ..blocked = true
            ..keepBase = true;
          if (o.manifestOverride == null) {
            final remote = remoteNotes[dto.id];
            if (remote != null) {
              o.manifestOverride = remote;
            } else {
              o.omitFromManifest = true;
            }
          }
        }
      }
      if (changed) {
        _warn(
          WebDavWarningCode.sanitizedForManifest,
          kind: WebDavMergeEntityKind.note,
          entityId: dto.id,
        );
      }
      final override = o.manifestOverride;
      if (override != null) {
        o.manifestOverride = WebDavRemoteNote(
          dto: _sanitizeNoteDto(override.dto),
          contentUpdatedAt: _clampTimestamp(override.contentUpdatedAt),
          sha256: override.sha256,
          sizeBytes: override.sizeBytes < 0
              ? 0
              : (override.sizeBytes > kWebDavNoteMaxBytes
                    ? kWebDavNoteMaxBytes
                    : override.sizeBytes),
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
      final dto = _sanitizeAttachmentDto(o.dto);
      if (dto.name != o.dto.name ||
          dto.folderId != o.dto.folderId ||
          dto.kind != o.dto.kind ||
          dto.mime != o.dto.mime ||
          dto.sizeBytes != o.dto.sizeBytes ||
          dto.createdAt != o.dto.createdAt ||
          dto.updatedAt != o.dto.updatedAt ||
          dto.deletedAt != o.dto.deletedAt) {
        _warn(
          WebDavWarningCode.sanitizedForManifest,
          kind: WebDavMergeEntityKind.attachment,
          entityId: dto.id,
        );
      }
      o.dto = dto;
      // Attivo non rappresentabile nel manifest (mime fuori allowlist,
      // size 0/oltre tetto, sha vuota): pending fuori manifest / voce
      // precedente conservata, mai un manifest che il validatore rifiuta
      // né una size clampata che mente sul blob.
      if (dto.deletedAt == null &&
          (_extensionForMime(dto.mime) == null ||
              dto.sizeBytes == 0 ||
              dto.sizeBytes > kWebDavAttachmentMaxBytes ||
              dto.sha256.isEmpty) &&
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
      if (override != null) {
        final sanitized = _sanitizeAttachmentDto(override.dto);
        o.manifestOverride = WebDavRemoteAttachment(
          dto: sanitized.sizeBytes > kWebDavAttachmentMaxBytes
              ? _attachmentDto(sanitized, sizeBytes: kWebDavAttachmentMaxBytes)
              : sanitized,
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

  static int _clampOrderingVersion(int version) =>
      version < 0 ? 0 : (version > 0x7fffffff ? 0x7fffffff : version);

  /// Versione successiva senza overflow oltre il tetto del validatore:
  /// al tetto resta al tetto (avviso), mai wrap né valore invalido.
  int _nextOrderingVersion(int currentMax) {
    final clamped = _clampOrderingVersion(currentMax);
    if (clamped >= 0x7fffffff) {
      _warn(WebDavWarningCode.sanitizedForManifest, value: currentMax);
      return 0x7fffffff;
    }
    return clamped + 1;
  }

  WebDavOrderingSnapshot _sanitizeOrdering(WebDavOrderingSnapshot o) {
    final version = _clampOrderingVersion(o.version);
    final updatedAt = _clampTimestamp(o.updatedAt);
    if (version == o.version && updatedAt == o.updatedAt) return o;
    _warn(WebDavWarningCode.sanitizedForManifest, value: o.version);
    return WebDavOrderingSnapshot(
      version: version,
      updatedAt: updatedAt,
      deviceId: o.deviceId,
      data: o.data,
      dataHash: o.dataHash,
    );
  }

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
          version: _nextOrderingVersion(
            _max2(local!.version, base?.version ?? 0),
          ),
          updatedAt: _clampTimestamp(_max2(local.updatedAt, input.nowMillis)),
          deviceId: local.deviceId,
          data: local.data,
          dataHash: local.dataHash,
        ),
      );
    }
    if (local == null) {
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.applyRemote,
        snapshot: _sanitizeOrdering(remote),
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
          version: _nextOrderingVersion(
            _max3(local.version, remote.version, base.version),
          ),
          updatedAt: _clampTimestamp(_max2(local.updatedAt, input.nowMillis)),
          deviceId: local.deviceId,
          data: local.data,
          dataHash: local.dataHash,
        ),
      );
    }
    if (remoteDiv && !localDiv) {
      return WebDavOrderingDecision(
        kind: WebDavOrderingDecisionKind.applyRemote,
        snapshot: _sanitizeOrdering(remote),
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
          version: _nextOrderingVersion(_max2(local.version, remote.version)),
          updatedAt: _clampTimestamp(_max2(local.updatedAt, input.nowMillis)),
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
    var manifestWriteBlocked = false;

    // Limiti voci del validatore: oltre, il manifest risultante viene
    // troncato deterministicamente (id ordinati) SOLO come segnaposto
    // valido e il piano è bloccato con avviso esplicito: mai scrivere
    // un manifest invalido né perdere entità in silenzio.
    List<String> keptIds(Iterable<String> ids, int cap) {
      final sorted = ids.toList()..sort();
      if (sorted.length > cap) {
        manifestWriteBlocked = true;
        _warn(WebDavWarningCode.manifestLimitExceeded, value: sorted.length);
        return sorted.sublist(0, cap);
      }
      return sorted;
    }

    final keptFolderIds = keptIds(
      folderOutcomes.keys,
      kWebDavManifestMaxFolders,
    ).toSet();
    final keptNoteIds = keptIds([
      for (final o in noteOutcomes.values)
        if (!o.omitFromManifest) o.dto.id,
    ], kWebDavManifestMaxNotes).toSet();
    final keptAttachmentIds = keptIds([
      for (final o in attachmentOutcomes.values)
        if (!o.omitFromManifest) o.dto.id,
    ], kWebDavManifestMaxAttachments).toSet();
    final presentIds = <String>{
      ...keptFolderIds,
      ...keptNoteIds,
      ...keptAttachmentIds,
    };

    // descendant_ids filtrati come il validatore reale: solo entità
    // presenti nel manifest, mai la cartella stessa, mai duplicati tra
    // liste (priorità cartelle > note > allegati > non classificati).
    final descendantSets =
        <
          String,
          ({Set<String> f, Set<String> n, Set<String> a, Set<String> u})
        >{};
    var descendantTotal = 0;
    for (final o in folderOutcomes.values) {
      if (!keptFolderIds.contains(o.dto.id) || o.dto.deletedAt == null) {
        descendantSets[o.dto.id] = (
          f: <String>{},
          n: <String>{},
          a: <String>{},
          u: <String>{},
        );
        continue;
      }
      final seen = <String>{};
      Set<String> filtered(Set<String> ids) => {
        for (final id in ids)
          if (id != o.dto.id && presentIds.contains(id) && seen.add(id)) id,
      };
      final sets = (
        f: filtered(o.descFolders),
        n: filtered(o.descNotes),
        a: filtered(o.descAttachments),
        u: filtered(o.descUnclassified),
      );
      descendantSets[o.dto.id] = sets;
      descendantTotal +=
          sets.f.length + sets.n.length + sets.a.length + sets.u.length;
    }

    final descendantLimit = input.options.manifestDescendantLimit < 0
        ? 0
        : (input.options.manifestDescendantLimit > kWebDavManifestMaxDescendants
              ? kWebDavManifestMaxDescendants
              : input.options.manifestDescendantLimit);
    if (descendantTotal > descendantLimit) {
      // Riduzione a insiemi minimi senza perdere forzatura: un
      // discendente d di F è ridondante se un'altra cartella discendente
      // G di F lo registra a sua volta — la cascata F -> G -> d lo forza
      // comunque (G è tombstone nel risultante). In una catena annidata
      // restano solo i figli diretti. I cicli restano coperti dai
      // tombstone propri delle cartelle coinvolte.
      final unions = <String, Set<String>>{
        for (final e in descendantSets.entries)
          e.key: {...e.value.f, ...e.value.n, ...e.value.a, ...e.value.u},
      };
      for (final entry in descendantSets.entries) {
        final sets = entry.value;
        if (sets.f.isEmpty) continue;
        final covered = <String>{};
        for (final g in sets.f) {
          final union = unions[g];
          if (union == null) continue;
          for (final d in union) {
            if (d != g) covered.add(d);
          }
        }
        if (covered.isEmpty) continue;
        sets.f.removeAll(covered);
        sets.n.removeAll(covered);
        sets.a.removeAll(covered);
        sets.u.removeAll(covered);
      }
      descendantTotal = descendantSets.values.fold(
        0,
        (sum, sets) =>
            sum + sets.f.length + sets.n.length + sets.a.length + sets.u.length,
      );
    }
    if (descendantTotal > descendantLimit) {
      // Impossibile rispettare il tetto senza perdere forzatura (es.
      // tombstone piatto con più discendenti diretti del limite):
      // tronca deterministicamente come segnaposto valido e BLOCCA il
      // piano con avviso esplicito.
      manifestWriteBlocked = true;
      _warn(WebDavWarningCode.manifestLimitExceeded, value: descendantTotal);
      var budget = descendantLimit;
      final folderIdsSorted = descendantSets.keys.toList()..sort();
      for (final folderId in folderIdsSorted) {
        final sets = descendantSets[folderId]!;
        for (final set in [sets.f, sets.n, sets.a, sets.u]) {
          if (set.isEmpty) continue;
          final sorted = set.toList()..sort();
          final keep = budget >= sorted.length ? sorted.length : budget;
          set
            ..clear()
            ..addAll(sorted.sublist(0, keep));
          budget -= keep;
        }
      }
    }

    List<String> sortedSet(Set<String> set) => set.toList()..sort();
    final resultFolders = <WebDavRemoteFolder>[
      for (final id in keptFolderIds.toList()..sort())
        () {
          final o = folderOutcomes[id]!;
          final sets = descendantSets[id]!;
          final dto =
              o.dto.parentId != null && !keptFolderIds.contains(o.dto.parentId)
              ? _folderDto(o.dto, clearParent: true)
              : o.dto;
          return WebDavRemoteFolder(
            dto: dto,
            descendantFolderIds: sortedSet(sets.f),
            descendantNoteIds: sortedSet(sets.n),
            descendantAttachmentIds: sortedSet(sets.a),
            descendantIds: sortedSet(sets.u),
          );
        }(),
    ];
    final resultNotes = <WebDavRemoteNote>[
      for (final o in noteOutcomes.values)
        if (keptNoteIds.contains(o.dto.id))
          () {
            final entry =
                o.manifestOverride ??
                WebDavRemoteNote(
                  dto: _noteDto(o.dto, content: ''),
                  contentUpdatedAt: o.contentUpdatedAt,
                  sha256: o.hash,
                  sizeBytes: o.sizeBytes,
                );
            if (entry.dto.folderId != null &&
                !keptFolderIds.contains(entry.dto.folderId)) {
              return WebDavRemoteNote(
                dto: _noteDto(entry.dto, clearFolder: true),
                contentUpdatedAt: entry.contentUpdatedAt,
                sha256: entry.sha256,
                sizeBytes: entry.sizeBytes,
              );
            }
            return entry;
          }(),
    ]..sort((a, b) => a.dto.id.compareTo(b.dto.id));
    final resultAttachments = <WebDavRemoteAttachment>[
      for (final o in attachmentOutcomes.values)
        if (keptAttachmentIds.contains(o.dto.id))
          () {
            final entry =
                o.manifestOverride ?? WebDavRemoteAttachment(dto: o.dto);
            if (entry.dto.folderId != null &&
                !keptFolderIds.contains(entry.dto.folderId)) {
              return WebDavRemoteAttachment(
                dto: _attachmentDto(entry.dto, clearFolder: true),
              );
            }
            return entry;
          }(),
    ]..sort((a, b) => a.dto.id.compareTo(b.dto.id));
    final rawResultOrdering = switch (ordering.kind) {
      WebDavOrderingDecisionKind.uploadLocal => ordering.snapshot,
      WebDavOrderingDecisionKind.applyRemote => ordering.snapshot,
      WebDavOrderingDecisionKind.none =>
        input.remoteManifest.ordering ?? input.localOrdering,
      WebDavOrderingDecisionKind.disabled => input.remoteManifest.ordering,
    };
    final resultOrdering = rawResultOrdering == null
        ? null
        : _sanitizeOrdering(rawResultOrdering);

    final manifestWriteNeeded = _manifestDiffers(
      resultFolders,
      resultNotes,
      resultAttachments,
      resultOrdering,
    );
    // Generation senza overflow: al massimo intero sicuro del
    // validatore resta lì con avviso, mai wrap/invalida.
    const maxGeneration = 9007199254740991;
    final remoteGeneration = input.remoteManifest.generation;
    final int resultingGeneration;
    if (manifestWriteNeeded) {
      if (remoteGeneration < 1) {
        resultingGeneration = 1;
      } else if (remoteGeneration >= maxGeneration) {
        _warn(WebDavWarningCode.sanitizedForManifest, value: remoteGeneration);
        resultingGeneration = maxGeneration;
      } else {
        resultingGeneration = remoteGeneration + 1;
      }
    } else if (remoteGeneration < 0) {
      resultingGeneration = 0;
    } else if (remoteGeneration > maxGeneration) {
      _warn(WebDavWarningCode.sanitizedForManifest, value: remoteGeneration);
      resultingGeneration = maxGeneration;
    } else {
      resultingGeneration = remoteGeneration;
    }
    final rawGeneratedAt = manifestWriteNeeded
        ? input.nowMillis
        : input.remoteManifest.generatedAt;
    final resultingManifest = WebDavManifestSnapshot(
      generation: resultingGeneration,
      generatedAt: _clampTimestamp(rawGeneratedAt),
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
              // Size incoerente ma byte esterni già preservati in
              // copia: la cancellazione procede.
              (!noteExternalPreserve.containsKey(o.dto.id) &&
                  file.sizeBytes != null &&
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
          !tombExternalPaths.contains(file.path) &&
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

    // Guardia cancellazione di massa: conta OGNI riga locale attiva
    // (dirty o pulita) cancellata da una decisione remote-driven, sul
    // totale attivo della categoria. Escluse solo le righe già
    // tombstone locali dirty (non attive) e le cancellazioni
    // remote-only senza riga locale attiva (nessuna perdita locale:
    // decisione esplicita, anche > soglia assoluta non confermano).
    int activeTotal<T>(Map<String, T> locals, bool Function(T) isActive) =>
        locals.values.where(isActive).length;
    final activeNotes = activeTotal(localNotes, (e) => e.dto.deletedAt == null);
    final activeFolders = activeTotal(
      localFolders,
      (e) => e.dto.deletedAt == null,
    );
    final activeAttachments = activeTotal(
      localAttachments,
      (e) => e.dto.deletedAt == null,
    );
    final delNotes = noteOutcomes.values
        .where(
          (o) =>
              o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localNotes[o.dto.id] != null &&
              localNotes[o.dto.id]!.dto.deletedAt == null,
        )
        .length;
    final delFolders = folderOutcomes.values
        .where(
          (o) =>
              o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localFolders[o.dto.id] != null &&
              localFolders[o.dto.id]!.dto.deletedAt == null,
        )
        .length;
    final delAttachments = attachmentOutcomes.values
        .where(
          (o) =>
              o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localAttachments[o.dto.id] != null &&
              localAttachments[o.dto.id]!.dto.deletedAt == null,
        )
        .length;
    bool overFraction(int deletions, int active) =>
        active > 0 &&
        ((deletions >= input.options.massDeletionFractionMinCount &&
                deletions > active * input.options.massDeletionFraction) ||
            (active >= 3 && deletions == active));
    final totalDel = delNotes + delFolders + delAttachments;
    final guardTriggered =
        overFraction(delNotes, activeNotes) ||
        overFraction(delFolders, activeFolders) ||
        overFraction(delAttachments, activeAttachments) ||
        totalDel > input.options.massDeletionAbsolute;
    if (guardTriggered) {
      _warn(WebDavWarningCode.massDeletionGuard, value: totalDel);
    }
    final guard = WebDavMassDeletionGuard(
      notesToDelete: delNotes,
      cleanActiveNotes: activeNotes,
      foldersToDelete: delFolders,
      cleanActiveFolders: activeFolders,
      attachmentsToDelete: delAttachments,
      cleanActiveAttachments: activeAttachments,
      triggered: guardTriggered,
      noteDeletions: {
        for (final o in noteOutcomes.values)
          if (o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localNotes[o.dto.id] != null &&
              localNotes[o.dto.id]!.dto.deletedAt == null)
            o.dto.id: _fp([
              webDavNoteMetadataFingerprint(localNotes[o.dto.id]!.dto),
              localNotes[o.dto.id]!.contentHash,
              localNotes[o.dto.id]!.contentUpdatedAt,
              localNotes[o.dto.id]!.dto.updatedAt,
              localNotes[o.dto.id]!.dirty,
            ]),
      },
      folderDeletions: {
        for (final o in folderOutcomes.values)
          if (o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localFolders[o.dto.id] != null &&
              localFolders[o.dto.id]!.dto.deletedAt == null)
            o.dto.id: _fp([
              webDavFolderMetadataFingerprint(localFolders[o.dto.id]!.dto),
              localFolders[o.dto.id]!.dto.updatedAt,
              localFolders[o.dto.id]!.dirty,
            ]),
      },
      attachmentDeletions: {
        for (final o in attachmentOutcomes.values)
          if (o.remoteDrivenDeletion &&
              o.dto.deletedAt != null &&
              localAttachments[o.dto.id] != null &&
              localAttachments[o.dto.id]!.dto.deletedAt == null)
            o.dto.id: _fp([
              webDavAttachmentMetadataFingerprint(
                localAttachments[o.dto.id]!.dto,
              ),
              localAttachments[o.dto.id]!.dto.updatedAt,
              localAttachments[o.dto.id]!.dirty,
            ]),
      },
    );

    // Piano provvisorio (verifica esterna pendente, conferma massa
    // pendente o manifest bloccato): NESSUNA cancellazione
    // post-manifest elencata. I file restano segnalati come orfani noti
    // finché il piano definitivo non li cancella davvero.
    final provisional =
        externalSuspected.isNotEmpty ||
        attachmentExternalSuspected.isNotEmpty ||
        (guardTriggered && !input.massDeletionConfirmed) ||
        manifestWriteBlocked;
    if (provisional && postDeletions.isNotEmpty) {
      final orphanPaths = {for (final o in orphans) o.path};
      for (final deletion in postDeletions) {
        if (orphanPaths.add(deletion.path)) {
          final file = fileByPath[deletion.path];
          orphans.add(
            WebDavOrphanFile(
              path: deletion.path,
              sizeBytes: file?.sizeBytes,
              mtimeMillis: file?.mtimeMillis,
              known: true,
            ),
          );
        }
      }
      postDeletions.clear();
    }

    // Entità bloccate/pending/omesse (es. oltre tetto size): niente
    // upload che il manifest non potrà registrare, niente download di
    // contenuto che non verrà applicato. Verifica esterna e copie di
    // conflitto restano: preservano byte.
    bool transferBlocked(WebDavMergeEntityKind kind, String id) =>
        switch (kind) {
          WebDavMergeEntityKind.note =>
            (noteOutcomes[id]?.blocked ?? false) ||
                (noteOutcomes[id]?.omitFromManifest ?? false),
          WebDavMergeEntityKind.attachment =>
            (attachmentOutcomes[id]?.blocked ?? false) ||
                (attachmentOutcomes[id]?.pendingBlob ?? false) ||
                (attachmentOutcomes[id]?.omitFromManifest ?? false),
          WebDavMergeEntityKind.folder => false,
        };
    downloads.removeWhere(
      (d) =>
          transferBlocked(d.kind, d.entityId) &&
          d.reason != WebDavDownloadReason.externalVerification &&
          d.reason != WebDavDownloadReason.remoteConflictCopy,
    );
    uploads.removeWhere((u) => transferBlocked(u.kind, u.entityId));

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
        // Bloccata o tombstone protetto non copiabile: conserva il
        // fingerprint base PRECEDENTE (non quello corrente), così la
        // protezione non evapora al giro dopo a pari dimensione: la
        // divergenza resta rilevabile e il file non viene cancellato
        // alla cieca. Senza base, un fingerprint con la dimensione
        // nota mantiene la sospetta incoerenza di dimensione.
        final path = webDavNoteRemotePath(o.dto.id);
        final old = input.base.files[path];
        if (old != null && (o.blocked || tombExternalPaths.contains(path))) {
          nextFiles[path] = old;
        } else if (tombExternalPaths.contains(path) && o.sizeBytes > 0) {
          nextFiles[path] = WebDavRemoteFileFingerprint(sizeBytes: o.sizeBytes);
        }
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
      final primary = _primaryAttachmentFile(o.dto.id);
      if (o.dto.deletedAt != null || o.pendingBlob || o.blocked) {
        // Bloccato/pending/tombstone protetto: fingerprint base
        // precedente conservato (o corrente per pending non
        // sospetto, è il blob remoto noto), mai caduta a cieco.
        final path = primary?.path;
        if (path != null) {
          final old = input.base.files[path];
          if (o.blocked || tombExternalPaths.contains(path)) {
            if (old != null) nextFiles[path] = old;
          } else if (o.pendingBlob && o.dto.deletedAt == null) {
            nextFiles[path] =
                attachmentExternalSuspected.contains(o.dto.id) && old != null
                ? old
                : primary!.fingerprint;
          }
        } else if (o.blocked) {
          // File assente: conserva il fingerprint noto per id, se c'è.
          for (final e in input.base.files.entries) {
            if (e.key.startsWith('attachments/${o.dto.id}.')) {
              nextFiles[e.key] = e.value;
            }
          }
        }
        continue;
      }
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

    // Orfani noti non cancellati: restano noti anche al giro dopo
    // (fingerprint precedente se c'è, altrimenti quello corrente).
    // Mai sconosciuti, mai temporanei: quelli non entrano in base.
    final postDeletionPaths = {for (final d in postDeletions) d.path};
    for (final orphan in orphans) {
      if (!orphan.known ||
          tempPaths.contains(orphan.path) ||
          postDeletionPaths.contains(orphan.path)) {
        continue;
      }
      nextFiles.putIfAbsent(
        orphan.path,
        () =>
            input.base.files[orphan.path] ??
            fileByPath[orphan.path]!.fingerprint,
      );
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
        // Omessa dal manifest (oltre tetto): conserva la base precedente.
        for (final o in noteOutcomes.values)
          if (o.omitFromManifest && input.base.notes.containsKey(o.dto.id))
            o.dto.id: input.base.notes[o.dto.id]!,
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
      manifestWriteBlocked: manifestWriteBlocked,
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
